#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <GameController/GameController.h>
#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <os/lock.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdio.h>
#include "jni.h"
#include "sdl3_hook.h"
#include "renderer_info.h"
#include "ctxbridges/osm_bridge.h"
#include "ctxbridges/vk_bridge.h"

#import "GameSurfaceView.h"
#import "SurfaceViewController.h"
#import "utils.h"
#import "VulkanSurface.h"

// the [SDL3 TRACE] / [SDL3 EMBED] chatter is off by default, AMETHYST_SDL_TRACE=1 in the custom env vars brings it back
static BOOL AMTraceOn(void) {
    static int on = -1;
    if (on < 0) {
        const char *v = getenv("AMETHYST_SDL_TRACE");
        on = (v != NULL && *v != '\0' && *v != '0') ? 1 : 0;
    }
    return on == 1;
}
#define AMTrace(...) do { if (AMTraceOn()) NSLog(__VA_ARGS__); } while (0)

static UIWindow *gSDLWindow = nil;
static UIView *gSDLView = nil;
static BOOL gSDLInstalled = NO;
static BOOL gObserversInstalled = NO;

// Forward declaration for window retry helper
static void AMScheduleEmbedRetry(int attempt);

//
// Zink (libOSMesa) has no EGL and no view of its own: it renders into a CPU buffer that amethyst
// blits into the GameSurfaceView layer. The GLFW path reaches that through the ctxbridges table,
// this drives the same osmesa bridge for the SDL3 window system, and does nothing unless the
// selected renderer really is zink, so the Vulkan and the older-game paths are untouched.
//

extern bool osm_init(void);
extern osm_render_window_t *osm_init_context(osm_render_window_t *share);
extern void osm_make_current(osm_render_window_t *bundle);
extern bool osm_thread_has_current(osm_render_window_t *bundle);

static void *sZinkLib = NULL;
static bool sZinkUp = false;
// the context that is current process wide, so any other thread can apply it before it draws
static osm_render_window_t *sZinkContext = NULL;

static const char *AMZinkThreadName(void) {
    static char buf[128];
    NSString *name = NSThread.currentThread.name;
    if (name.length == 0) {
        name = [NSString stringWithFormat:@"thread-%p", (void *)pthread_self()];
    }
    snprintf(buf, sizeof(buf), "%s", name.UTF8String);
    return buf;
}

static bool AMGLComesFromZink(void) {
    const char *v = getenv("AME_GL_FROM_ZINK");
    return v != NULL && *v == '1';
}

static bool AMZinkSelected(void) {
    // the renderer itself is zink, or the launcher asked for the OSMesa bridge because the game
    // wants OpenGL and the app renderer is a Vulkan driver with no GL context of its own
    return ame_renderer_from_name(getenv("AME_RENDERER")) == AME_RENDERER_ZINK || AMGLComesFromZink();
}

static void *AMZinkLibrary(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *name = getenv("AME_RENDERER");
        if (name == NULL || *name == '\0') name = RENDERER_NAME_VK_ZINK;
        // the GL bridge always comes from libOSMesa, whatever the app renders with
        if (AMGLComesFromZink()) name = RENDERER_NAME_VK_ZINK;
        NSString *path = [NSString stringWithFormat:@"@rpath/%s", name];
        sZinkLib = dlopen(path.UTF8String, RTLD_NOW | RTLD_GLOBAL);
        if (sZinkLib == NULL) {
            NSLog(@"[ZinkBridge] could not load %@: %s", path, dlerror());
        }
    });
    return sZinkLib;
}

// Mesa picks its driver from GALLIUM_DRIVER, the same value the GLFW path sets
static bool AMZinkStart(void) {
    if (sZinkUp) return true;
    if (!AMZinkSelected()) {
        NSLog(@"[ZinkBridge] renderer is %s, not zink", getenv("AME_RENDERER") ?: "(unset)");
        return false;
    }
    if (AMZinkLibrary() == NULL) return false;
    setenv("GALLIUM_DRIVER", "zink", 1);
    if (!osm_init()) {
        NSLog(@"[ZinkBridge] OSMesa did not initialise, no zink context will be made");
        return false;
    }
    sZinkUp = true;
    NSLog(@"[ZinkBridge] osmesa/zink bridge is up (GL served by zink for a Vulkan renderer: %s)",
          AMGLComesFromZink() ? "yes" : "no");
    return true;
}

// the osmesa bridge sizes its buffer from the surface view, which may not have been laid out yet
static void AMZinkEnsureSize(void) {
    if (windowWidth > 0 && windowHeight > 0) return;

    UIView *host = [SurfaceViewController surface];
    CGRect bounds = host.bounds;
    CGFloat scale = host.window.screen.scale;
    if (scale <= 0) scale = UIScreen.mainScreen.scale;
    int w = (int)lround(bounds.size.width * scale);
    int h = (int)lround(bounds.size.height * scale);
    // a real size lands on the next swap, this only keeps the first make-current from being 0x0
    if (w <= 0) w = 1;
    if (h <= 0) h = 1;
    windowWidth = w;
    windowHeight = h;
    NSLog(@"[ZinkBridge] window size was unset, using %dx%d until the surface view lays out", w, h);
}

// RenderPearl can replace LWJGL's GL provider with SDL's own proc callback.
// Keep one independent reference while EGL contexts or GL pointers can be live.
static void *AMMobileGLLibrary(void) {
    static dispatch_once_t once;
    static void *library;
    dispatch_once(&once, ^{
        NSString *path = [NSBundle.mainBundle.privateFrameworksPath
                          stringByAppendingPathComponent:@RENDERER_NAME_MOBILEGL];
        library = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
        if (!library) NSLog(@"[MobileGL] Cannot load bundled driver: %s", dlerror());
    });
    return library;
}

JNIEXPORT jboolean JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeLoadMobileGL(JNIEnv *env, jclass clazz) {
    return AMMobileGLLibrary() != NULL;
}

JNIEXPORT jlong JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeMobileGLProc(JNIEnv *env, jclass clazz, jlong name) {
    const char *symbol = (const char *)(uintptr_t)name;
    if (!symbol || (strncmp(symbol, "gl", 2) && strncmp(symbol, "egl", 3))) return 0;
    void *library = AMMobileGLLibrary();
    if (!library) return 0;
    void *address = dlsym(library, symbol);
    if (!address && !strncmp(symbol, "gl", 2)) {
        typedef void *(*GetProc)(const char *);
        GetProc getProc = (GetProc)dlsym(library, "eglGetProcAddress");
        if (getProc) address = getProc(symbol);
    }
    return (jlong)(uintptr_t)address;
}

JNIEXPORT jlong JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeZinkCreate(JNIEnv *env, jclass clazz, jlong share) {
    (void)env;
    (void)clazz;

    if (!AMZinkStart()) return 0;

    osm_render_window_t *context = osm_init_context((osm_render_window_t *)(intptr_t)share);
    if (context == NULL) {
        NSLog(@"[ZinkBridge] OSMesaCreateContext failed");
        return 0;
    }
    NSLog(@"[ZinkBridge] zink context %p created", (void *)context);
    return (jlong)(intptr_t)context;
}

JNIEXPORT jboolean JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeZinkMakeCurrent(JNIEnv *env, jclass clazz, jlong context) {
    (void)env;
    (void)clazz;

    if (!sZinkUp) return JNI_FALSE;
    if (context != 0) AMZinkEnsureSize();
    osm_make_current((osm_render_window_t *)(intptr_t)context);
    sZinkContext = context != 0 ? (osm_render_window_t *)(intptr_t)context : NULL;
    return JNI_TRUE;
}

// minecraft keeps "which context is current" in static fields, so the render thread never calls
// SDL_GL_MakeCurrent itself; the bridge applies the context on whatever thread asks for it
JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeZinkEnsureCurrent(JNIEnv *env, jclass clazz) {
    (void)env;
    (void)clazz;

    if (!sZinkUp || sZinkContext == NULL) return;
    if (osm_thread_has_current(sZinkContext)) return;
    NSLog(@"[ZinkBridge] applying the zink context on %s", AMZinkThreadName());
    osm_make_current(sZinkContext);
}

// unbinding is per thread in osmesa: minecraft clears the context on one thread while the render
// thread keeps drawing on the same one, so this only drops the calling thread's hold on it
JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeZinkReleaseCurrent(JNIEnv *env, jclass clazz) {
    (void)env;
    (void)clazz;

    if (!sZinkUp) return;
    osm_unbind_thread();
}

JNIEXPORT jboolean JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeZinkSwap(JNIEnv *env, jclass clazz) {
    (void)env;
    (void)clazz;

    if (!sZinkUp) return JNI_FALSE;
    osm_swap_buffers();
    return JNI_TRUE;
}

JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeZinkDestroy(JNIEnv *env, jclass clazz, jlong context) {
    (void)env;
    (void)clazz;

    if (!sZinkUp || context == 0) return;
    if (sZinkContext == (osm_render_window_t *)(intptr_t)context) sZinkContext = NULL;
    osm_destroy_context((osm_render_window_t *)(intptr_t)context);
}

// libOSMesa exports only part of the GL entry points: the 4.5 direct state access family and several
// 3.3-4.4 additions are compiled in but not exported as symbols, so dlsym cannot see them. Mesa's own
// resolver reaches them, so a dlsym miss asks it before the lookup is called a failure.
typedef void (*AMZinkGLProc)(void);
typedef AMZinkGLProc (*AMZinkGetProcAddressFn)(const char *);

static AMZinkGLProc AMZinkDispatcherResolve(const char *symbol) {
    static AMZinkGetProcAddressFn getProcAddress = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        getProcAddress = (AMZinkGetProcAddressFn)dlsym(AMZinkLibrary(), "OSMesaGetProcAddress");
        if (getProcAddress == NULL) {
            NSLog(@"[SDL3 GL] libOSMesa does not export OSMesaGetProcAddress, there is no dispatcher fallback");
        }
    });
    return getProcAddress != NULL ? getProcAddress(symbol) : NULL;
}

// SDL can only answer GL lookups for the EAGL context it made itself, zink answers from libOSMesa
JNIEXPORT jlong JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeZinkProc(JNIEnv *env, jclass clazz, jlong name) {
    (void)env;
    (void)clazz;

    if (name == 0 || !AMZinkStart()) return 0;
    if (sZinkContext != NULL && !osm_thread_has_current(sZinkContext)) {
        NSLog(@"[ZinkBridge] applying the zink context on %s", AMZinkThreadName());
        osm_make_current(sZinkContext);
    }
    const char *symbolName = (const char *)(intptr_t)name;
    void *address = dlsym(AMZinkLibrary(), symbolName);
    if (address == NULL) {
        AMZinkGLProc dispatched = AMZinkDispatcherResolve(symbolName);
        if (dispatched != NULL) {
            // one line for the first one and a tally every fifty keeps this readable at ~500 lookups
            static NSUInteger fromDispatcher;
            static NSObject *counterLock;
            static dispatch_once_t counterOnce;
            dispatch_once(&counterOnce, ^{ counterLock = [NSObject new]; });
            @synchronized (counterLock) {
                fromDispatcher++;
                if (fromDispatcher == 1) {
                    NSLog(@"[SDL3 GL] OSMesaGetProcAddress answered for %s (no libOSMesa export, dispatcher supplied it)", symbolName);
                } else if (fromDispatcher % 50 == 0) {
                    NSLog(@"[SDL3 GL] %lu entry points so far came from OSMesaGetProcAddress (last %s)",
                          (unsigned long)fromDispatcher, symbolName);
                }
            }
            return (jlong)(intptr_t)dispatched;
        }
        // a missing entry point is what the game reports as "no context is current or a function
        // that is not available", so name the function once instead of leaving it to guesswork
        static NSMutableSet<NSString *> *missing;
        static dispatch_once_t missingOnce;
        dispatch_once(&missingOnce, ^{ missing = [NSMutableSet set]; });
        NSString *symbol = @(symbolName);
        @synchronized (missing) {
            if (![missing containsObject:symbol]) {
                [missing addObject:symbol];
                NSLog(@"[SDL3 GL] libOSMesa has no entry point for %@ and the dispatcher has none either", symbol);
            }
        }
    }
    return (jlong)(intptr_t)address;
}

JNIEXPORT jboolean JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeZinkExtensionSupported(JNIEnv *env, jclass clazz, jlong name) {
    (void)env;
    (void)clazz;

    if (name == 0 || !AMZinkStart()) return JNI_FALSE;

    const char *(*getString)(unsigned int) =
        (const char *(*)(unsigned int))dlsym(AMZinkLibrary(), "glGetString");
    if (getString == NULL) return JNI_FALSE;
    const char *list = getString(0x1F03 /* GL_EXTENSIONS */);
    if (list == NULL) return JNI_FALSE;

    const char *wanted = (const char *)(intptr_t)name;
    size_t length = strlen(wanted);
    const char *at = list;
    while ((at = strstr(at, wanted)) != NULL) {
        const char *end = at + length;
        BOOL startsToken = (at == list) || (at[-1] == ' ');
        BOOL endsToken = (*end == '\0') || (*end == ' ');
        if (startsToken && endsToken) return JNI_TRUE;
        at = end;
    }
    return JNI_FALSE;
}

// "4.1 Mesa 25.0.7 zink (Apple A18 GPU)" for the log line
JNIEXPORT jstring JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeZinkInfo(JNIEnv *env, jclass clazz) {
    (void)clazz;

    if (!AMZinkStart()) return (*env)->NewStringUTF(env, "unavailable");

    const char *(*getString)(unsigned int) =
        (const char *(*)(unsigned int))dlsym(AMZinkLibrary(), "glGetString");
    const char *version = getString ? getString(0x1F02 /* GL_VERSION */) : NULL;
    const char *renderer = getString ? getString(0x1F01 /* GL_RENDERER */) : NULL;
    NSString *info = [NSString stringWithFormat:@"%s / %s",
                      version ?: "no GL_VERSION", renderer ?: "no GL_RENDERER"];
    return (*env)->NewStringUTF(env, info.UTF8String);
}

static BOOL AMIsSDLView(UIView *view) {
    if (view == nil) return NO;

    NSString *name = NSStringFromClass(view.class);
    if ([name containsString:@"SDL_uikitmetalview"] ||
        [name containsString:@"SDL_uikitopenglview"]) {
        return YES;
    }

    // zink presents through the GameSurfaceView layer, so SDL only owns a plain view for its window
    if (AMZinkSelected() && [name isEqualToString:@"SDL_uikitview"]) {
        return YES;
    }

    return NO;
}

// zink blits into the layer underneath, the SDL view only has to stay out of the way of it
static void AMClearSDLViewForZink(UIView *view) {
    if (view == nil || !AMZinkSelected()) return;

    view.backgroundColor = UIColor.clearColor;
    view.opaque = NO;
    view.layer.opaque = NO;
    view.layer.backgroundColor = UIColor.clearColor.CGColor;
}

static UIView *AMFindSDLView(UIView *root) {
    if (root == nil) return nil;

    if (AMIsSDLView(root)) {
        return root;
    }

    for (UIView *child in root.subviews) {
        UIView *found = AMFindSDLView(child);
        if (found != nil) return found;
    }

    return nil;
}

static BOOL AMViewHasMetalLayer(UIView *view) {
    return view != nil && [view.layer isKindOfClass:NSClassFromString(@"CAMetalLayer")];
}

// games on a Vulkan driver have no GL context behind them, so a leftover GL window is only in the way
static BOOL AMRendererIsVulkanNative(void) {
    return ame_renderer_is_vulkan_native(ame_renderer_from_name(getenv("AME_RENDERER")));
}

static UIWindow *AMFindSDLWindow(void) {
    NSSet<UIScene *> *scenes = UIApplication.sharedApplication.connectedScenes;
    UIWindow *fallback = nil;
    // a Vulkan run wants the window SDL made for the surface, not the plain one the GL attempt left behind
    BOOL wantMetal = AMRendererIsVulkanNative();

    for (UIScene *scene in scenes) {
        if (![scene isKindOfClass:UIWindowScene.class])
            continue;

        UIWindowScene *windowScene = (UIWindowScene *)scene;

        for (UIWindow *window in windowScene.windows) {
            UIView *sdlView = AMFindSDLView(window.rootViewController.view);

            if (sdlView == nil) continue;
            if (!wantMetal || AMViewHasMetalLayer(sdlView)) return window;
            if (fallback == nil) fallback = window;
        }
    }

    return fallback;
}

static void AMRunSyncOnMain(void (^block)(void)) {
    if ([NSThread isMainThread]) {
        block();
        return;
    }

    dispatch_sync(dispatch_get_main_queue(), block);
}

#define AM_MAIN_CALL_TIMEOUT_SECONDS 20

static const char *(*sSDLGetError)(void) = NULL;
static void (*sSDLClearError)(void) = NULL;
static char sMainError[512];
static os_unfair_lock sMainErrorLock = OS_UNFAIR_LOCK_INIT;

static void AMNoteSDLFunction(uint64_t functionAddress) {
    if (sSDLGetError != NULL || functionAddress == 0) return;

    Dl_info info;
    if (dladdr((const void *)(uintptr_t)functionAddress, &info) == 0 || info.dli_fname == NULL) return;

    void *handle = dlopen(info.dli_fname, RTLD_NOW | RTLD_NOLOAD);
    if (handle == NULL) return;

    sSDLClearError = (void (*)(void))dlsym(handle, "SDL_ClearError");
    sSDLGetError = (const char *(*)(void))dlsym(handle, "SDL_GetError");
    dlclose(handle);
}

static void AMBeginMainCall(uint64_t functionAddress) {
    AMNoteSDLFunction(functionAddress);

    os_unfair_lock_lock(&sMainErrorLock);
    sMainError[0] = '\0';
    os_unfair_lock_unlock(&sMainErrorLock);

    if (sSDLClearError != NULL) sSDLClearError();
}

static void AMEndMainCall(void) {
    if (sSDLGetError == NULL) return;

    const char *error = sSDLGetError();
    if (error == NULL || error[0] == '\0') return;

    os_unfair_lock_lock(&sMainErrorLock);
    strlcpy(sMainError, error, sizeof(sMainError));
    os_unfair_lock_unlock(&sMainErrorLock);
}


 // ios stops letting an app submit gpu work in the background, so the Java side holds the game
 // thread while this is set (SDL3Lifecycle).

static volatile bool sAppBackground = false;


static void AMApplyPixelFilter(UIView *view) {
    view.layer.magnificationFilter = kCAFilterNearest;
    view.layer.minificationFilter = kCAFilterNearest;
}

// MoltenVK and ANGLE size their drawable from bounds * contentsScale, so the resolution setting has to live in the scale
void AmethystSDL3ApplyResolutionScale(void) {
    if (AMUsesVulkanSurfaceGeometry()) return;
    UIView *view = gSDLView;
    // MobileGL sizes its own surface
    if (view == nil || isMobileGLRenderer(getenv("AME_RENDERER"))) return;

    CGFloat base = view.window.screen.scale;
    if (base <= 0) base = UIScreen.mainScreen.scale;
    CGFloat scale = base * (resolutionScale > 0 ? resolutionScale : 1.0);
    if (fabs(view.layer.contentsScale - scale) < 0.001) return;

    view.layer.contentsScale = scale;
    // Kosmic Krisp sizes its own drawable, see ame_vulkan_driver_sizes_layer
    BOOL driverSizes = ame_vulkan_driver_sizes_layer(ame_renderer_from_name(getenv("AME_RENDERER")));
    if (!driverSizes && [view.layer isKindOfClass:CAMetalLayer.class] && view.bounds.size.width > 0 && view.bounds.size.height > 0) {
        // same rounding MoltenVK uses, so its swapchain is optimal
        uint32_t w, h;
        ame_vk_drawable_extent(view.bounds.size.width, view.bounds.size.height, scale, &w, &h);
        ((CAMetalLayer *)view.layer).drawableSize = CGSizeMake(w, h);
    }
    [view setNeedsLayout];
}


// MoltenVK compares its swapchain size with the layer's bounds * contentsScale. With the
// resolution setting below 100% those differ, so this logs what the layer really looks like.

static void AMLogSDLViewGeometry(const char *when) {
    UIView *view = gSDLView;
    if (view == nil) return;

    CGSize drawable = CGSizeZero;
    @try {
        NSValue *value = [view.layer valueForKey:@"drawableSize"];
        if ([value isKindOfClass:NSValue.class]) drawable = value.CGSizeValue;
    } @catch (NSException *exception) {
    }

    NSLog(@"[SDL3 EMBED] %s: bounds=%.1fx%.1f contentsScale=%.2f layer=%@ drawableSize=%.0fx%.0f",
          when,
          view.bounds.size.width, view.bounds.size.height,
          view.layer.contentsScale,
          NSStringFromClass([view.layer class]),
          drawable.width, drawable.height);
}

void AmethystSDL3DetachEmbeddedView(void) {
    [gSDLView removeFromSuperview];
    gSDLView = nil;
    gSDLWindow = nil;
    gSDLInstalled = NO;
}

static void AMEmbedSDLViewOnMain(void) {
    if (AMUsesVulkanSurfaceGeometry()) return;
    GameSurfaceView *host = [SurfaceViewController surface];

    if (host == nil) {
        NSLog(@"[SDL3 EMBED] GameSurfaceView unavailable");
        return;
    }

    UIWindow *window = AMFindSDLWindow();

    if (window == nil) {
        AMTrace(@"[SDL3 EMBED] SDL UIWindow not found yet");
        return;
    }

    UIView *sdlView = AMFindSDLView(window.rootViewController.view);

    if (sdlView == nil) {
        AMTrace(@"[SDL3 EMBED] SDL UIKit view not found yet");
        return;
    }

    /*
     * Embed once. When the game tried OpenGL before picking Vulkan there can be a second SDL
     * window, and re-parenting views between them is what left the metal layer without a drawable.
     * A metal view may replace a non-metal one exactly once; anything else is ignored.
     */
    if (gSDLInstalled && gSDLView != nil && sdlView != gSDLView) {
        BOOL embeddedIsMetal = AMViewHasMetalLayer(gSDLView);
        BOOL candidateIsMetal = AMViewHasMetalLayer(sdlView);
        if (embeddedIsMetal || !candidateIsMetal) {
            NSLog(@"[SDL3 EMBED] keeping embedded SDL view %p, ignoring second SDL view %p", gSDLView, sdlView);
            return;
        }
        NSLog(@"[SDL3 EMBED] replacing non-metal SDL view %p with metal view %p", gSDLView, sdlView);
    }

    gSDLWindow = window;
    gSDLView = sdlView;

    AMTrace(@"[SDL3 EMBED] Found SDL window=%p class=%@ key=%d hidden=%d interaction=%d",
          window,
          NSStringFromClass(window.class),
          window.isKeyWindow,
          window.hidden,
          window.userInteractionEnabled);

    AMTrace(@"[SDL3 EMBED] SDL view=%p class=%@ superview=%@ interaction=%d",
          sdlView,
          NSStringFromClass(sdlView.class),
          NSStringFromClass(sdlView.superview.class),
          sdlView.userInteractionEnabled);

    /*
     * If SDL has already been embedded, do nothing.
     */
    if (sdlView.superview == host) {
        sdlView.hidden = NO;
        sdlView.userInteractionEnabled = NO; // Interaction stays off so touchView handles inputs
        AMApplyPixelFilter(sdlView);
        AMClearSDLViewForZink(sdlView);
        AmethystSDL3ApplyResolutionScale();
        gSDLInstalled = YES;

        AMTrace(@"[SDL3 EMBED] SDL view already embedded");
        return;
    }

    /*
     * Preserve SDL's actual UIKit view. Do not create a fake renderer view.
     */
    [sdlView removeFromSuperview];

    sdlView.translatesAutoresizingMaskIntoConstraints = NO;
    sdlView.hidden = NO;
    /*
     * Interaction has to stay OFF. SDL's view handles touches itself and never calls
     * super, so with it enabled Amethyst's touchView never gets touchesBegan/Moved
     * (cursor, camera, hotbar) and the SDL touch->mouse events would double up with the
     * input Amethyst already forwards (see AmethystSDL3ForwardInput).
     */
    sdlView.userInteractionEnabled = NO;

    /*
     * Put SDL behind Amethyst's existing controls.
     *
     * The previous implementation used addSubview:, which put SDL on top
     * of every existing child of GameSurfaceView.
     */
    [host insertSubview:sdlView atIndex:0];

    [NSLayoutConstraint activateConstraints:@[
        [sdlView.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
        [sdlView.trailingAnchor constraintEqualToAnchor:host.trailingAnchor],
        [sdlView.topAnchor constraintEqualToAnchor:host.topAnchor],
        [sdlView.bottomAnchor constraintEqualToAnchor:host.bottomAnchor]
    ]];

    /*
     * The SDL UIWindow no longer owns the render view. Hide only that
     * secondary window so it cannot cover the Amethyst window.
     */
    window.hidden = YES;
    window.userInteractionEnabled = NO;

    AMApplyPixelFilter(sdlView);
    AMClearSDLViewForZink(sdlView);
    AmethystSDL3ApplyResolutionScale();
    gSDLInstalled = YES;

    NSLog(@"[SDL3 EMBED] SUCCESS: %@ embedded into GameSurfaceView",
          NSStringFromClass(sdlView.class));
    AMLogSDLViewGeometry("right after embed");

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        AMLogSDLViewGeometry("1s after embed");
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        AMLogSDLViewGeometry("6s after embed");
    });
}

/*
 * SDL can create its UIKit window asynchronously relative to Java's class
 * initialization. Try immediately and again after UIKit window notifications.
 */
static void AMTryEmbed(void) {
    AMRunSyncOnMain(^{
        AMEmbedSDLViewOnMain();
    });
}

static void AMUIKitWindowDidBecomeVisible(NSNotification *note) {
    UIWindow *window = note.object;

    if (![window isKindOfClass:UIWindow.class])
        return;

    AMRunSyncOnMain(^{
        UIView *sdlView = AMFindSDLView(window.rootViewController.view);

        if (sdlView == nil)
            return;

        AMTrace(@"[SDL3 EMBED] SDL window became visible: %p", window);

        /*
         * Delay one main-runloop turn because SDL may still be replacing its
         * generic SDL_uikitview with SDL_uikitmetalview.
         */
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEmbedSDLViewOnMain();
        });
    });
}

static void AMUIKitWindowDidBecomeKey(NSNotification *note) {
    UIWindow *window = note.object;

    if (![window isKindOfClass:UIWindow.class])
        return;

    UIView *sdlView = AMFindSDLView(window.rootViewController.view);

    if (sdlView == nil)
        return;

    AMTrace(@"[SDL3 EMBED] SDL window became key: %p", window);

    dispatch_async(dispatch_get_main_queue(), ^{
        AMEmbedSDLViewOnMain();
    });
}

static void AMInstallUIKitObservers(void) {
    if (gObserversInstalled)
        return;

    gObserversInstalled = YES;

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];

    [center addObserverForName:UIWindowDidBecomeVisibleNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
        AMUIKitWindowDidBecomeVisible(note);
    }];

    [center addObserverForName:UIWindowDidBecomeKeyNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
        AMUIKitWindowDidBecomeKey(note);
    }];

    [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
        sAppBackground = true;
        NSLog(@"[SDL3] app entered the background");
    }];

    [center addObserverForName:UIApplicationWillEnterForegroundNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
        sAppBackground = false;
        NSLog(@"[SDL3] app is returning to the foreground");
    }];

    [center addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
        sAppBackground = false;
    }];

    AMTrace(@"[SDL3 EMBED] UIKit window observers installed");
}

// Frameworks subfolder of the LWJGL build JavaLauncher picked, empty when none was
static NSString *AMLWJGLNativeSubfolder(void) {
    const char *subfolder = getenv("AME_LWJGL_NATIVE_SUBFOLDER");
    return (subfolder != NULL && *subfolder) ? @(subfolder) : @"";
}

/*
 * SDL_SetMainReady must run before SDL initializes its application state.
 */
static void AMSDL3SetMainReady(void) {
    AMRunSyncOnMain(^{
        NSString *subfolder = AMLWJGLNativeSubfolder();
        NSString *paths[] = {
            [NSString stringWithFormat:@"@executable_path/Frameworks/%@/libSDL3.dylib", subfolder],
            [NSString stringWithFormat:@"@loader_path/Frameworks/%@/libSDL3.dylib", subfolder],
        };

        for (int i = 0; i < 2; i++) {
            void *handle = dlopen(paths[i].UTF8String, RTLD_NOW | RTLD_LOCAL);

            if (handle == NULL)
                continue;

            void (*setMainReady)(void) =
                (void (*)(void))dlsym(handle, "SDL_SetMainReady");

            if (setMainReady != NULL) {
                setMainReady();
                AMTrace(@"[SDL3] SDL_SetMainReady called");
                dlclose(handle);
                return;
            }

            dlclose(handle);
        }

        void *handle =
            dlopen("@rpath/SDL3.framework/SDL3", RTLD_NOW | RTLD_LOCAL);

        if (handle != NULL) {
            void (*setMainReady)(void) =
                (void (*)(void))dlsym(handle, "SDL_SetMainReady");

            if (setMainReady != NULL) {
                setMainReady();
                AMTrace(@"[SDL3] SDL_SetMainReady called");
            }

            dlclose(handle);
        }
    });
}

// Controlify is the only thing that loads the private SDL copy. dlopen'ing it when the mod is not
// installed puts a second copy of SDL3 (and of every SDL Objective-C class) in the process for
// nothing, which is what objc warns about as "implemented in both libSDL3.dylib and
// libSDL3_controlify.dylib". only prepare it when a controlify jar is actually installed.
static BOOL AMControlifyInstalled(void) {
    NSString *gameDir = @(getenv("GAME_DIR"));
    if (gameDir.length == 0) return NO;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    [dirs addObject:[gameDir stringByAppendingPathComponent:@"mods"]];
    NSString *versionsDir = [gameDir stringByAppendingPathComponent:@"versions"];
    for (NSString *version in [fm contentsOfDirectoryAtPath:versionsDir error:nil]) {
        NSString *versionDir = [versionsDir stringByAppendingPathComponent:version];
        [dirs addObject:versionDir];
        [dirs addObject:[versionDir stringByAppendingPathComponent:@"mods"]];
    }

    for (NSString *dir in dirs) {
        for (NSString *file in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if ([file.lowercaseString containsString:@"controlify"]) return YES;
        }
    }
    return NO;
}

static void AMSDL3SetMainReadyForControlify(void) {
    AMRunSyncOnMain(^{
        NSString *controlifyPath = [NSString stringWithFormat:@"@executable_path/Frameworks/%@/libSDL3_controlify.dylib", AMLWJGLNativeSubfolder()];
        void *handle = dlopen(controlifyPath.UTF8String, RTLD_NOW | RTLD_LOCAL);
        if (handle == NULL) {
            NSLog(@"[SDL3] no private SDL copy for Controlify (libSDL3_controlify.dylib), controller mods will not work");
            return;
        }

        void (*setMainReady)(void) = (void (*)(void))dlsym(handle, "SDL_SetMainReady");
        if (setMainReady != NULL) {
            setMainReady();
            AMTrace(@"[SDL3] SDL_SetMainReady called for the Controlify SDL copy");
        } else {
            NSLog(@"[SDL3] SDL_SetMainReady missing in the Controlify SDL copy");
        }
    });
}

void AmethystSDL3Prepare(void) {
    AMTrace(@"[SDL3 TRACE] nativePrepare BEGIN main=%d",
          [NSThread isMainThread]);

    AMInstallUIKitObservers();
    AMRunSyncOnMain(^{
        sAppBackground = UIApplication.sharedApplication.applicationState == UIApplicationStateBackground;
    });
    AMSDL3SetMainReady();
    if (AMControlifyInstalled()) {
        AMSDL3SetMainReadyForControlify();
    } else {
        AMTrace(@"[SDL3] Controlify is not installed, the private SDL copy stays unloaded");
    }

    
    // SDL turns the phone's accelerometer into a fake joystick by default, which controller mods
    // then list as a gamepad and which keeps CoreMotion running for nothing.
    
    setenv("SDL_ACCELEROMETER_AS_JOYSTICK", "0", 0);

    /*
     * Keep SDL from installing its own home-indicator behavior over
     * Amethyst's presentation.
     */
    setenv("SDL_IOS_HIDE_HOME_INDICATOR", "2", 0);

    // same driver the launcher picked for the game. JavaLauncher sets AME_RENDERER first; if it is
    // missing this falls back to MoltenVK, the old behaviour
    ame_renderer_t sdlKind = ame_renderer_from_name(getenv("AME_RENDERER"));
    NSString *vulkanLib =
        [NSBundle.mainBundle.bundlePath
            stringByAppendingPathComponent:
                [@"Frameworks/" stringByAppendingString:
                    [NSString stringWithUTF8String:ame_vulkan_library_file(sdlKind)]]];

    if ([[NSFileManager defaultManager] fileExistsAtPath:vulkanLib]) {
        setenv("SDL_VULKAN_LIBRARY", vulkanLib.UTF8String, 1);
        AMTrace(@"[SDL3] SDL_VULKAN_LIBRARY=%@", vulkanLib);
    } else {
        NSLog(@"[SDL3] %@ not found", vulkanLib.lastPathComponent);
    }

    /*
     * SDL may not have created its UIWindow yet. This is intentionally
     * non-fatal; the UIKit notification handlers will catch it later.
     */
    dispatch_async(dispatch_get_main_queue(), ^{
        AMEmbedSDLViewOnMain();
    });

    AMTrace(@"[SDL3 TRACE] nativePrepare END");
}

void AmethystSDL3Loaded(void) {
    AMTrace(@"[SDL3 TRACE] nativeLoaded main=%d",
          [NSThread isMainThread]);

    /*
     * By nativeLoaded the SDL library is definitely resident. Give SDL one
     * more main-thread opportunity to create its UIKit window.
     */
    dispatch_async(dispatch_get_main_queue(), ^{
        AMEmbedSDLViewOnMain();
    });
}

JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativePrepare(JNIEnv *env, jclass clazz) {
    (void)env;
    (void)clazz;
    AmethystSDL3Prepare();
}

JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeLoaded(JNIEnv *env, jclass clazz) {
    (void)env;
    (void)clazz;
    AmethystSDL3Loaded();
}

/*
 * These functions are retained for compatibility with the existing
 * SDL3Bridge.java. Minecraft 26.3 does not appear to use them for its
 * actual window creation path, but keeping them prevents JNI symbol
 * mismatches if another LWJGL SDL path calls them.
 */
static BOOL AMInvokeBoolOnMain(long long functionAddress, int flags) {
    if (functionAddress == 0)
        return NO;

    __block BOOL result = NO;

    AMRunSyncOnMain(^{
        BOOL (*fn)(int) =
            (BOOL (*)(int))(uintptr_t)functionAddress;

        AMBeginMainCall((uint64_t)functionAddress);
        result = fn(flags);
        AMEndMainCall();
    });

    return result;
}

JNIEXPORT jboolean JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeInit(JNIEnv *env, jclass clazz,
                                         jlong functionAddress, jint flags) {
    (void)env;
    (void)clazz;

    BOOL result =
        AMInvokeBoolOnMain((long long)functionAddress, (int)flags);

    return result ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeInitSubSystem(JNIEnv *env, jclass clazz,
                                                  jlong functionAddress,
                                                  jint flags) {
    (void)env;
    (void)clazz;

    BOOL result =
        AMInvokeBoolOnMain((long long)functionAddress, (int)flags);

    return result ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jlong JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeCreateWindow(JNIEnv *env, jclass clazz,
                                                 jlong functionAddress,
                                                 jlong title,
                                                 jint w, jint h,
                                                 jlong flags) {
    (void)env;
    (void)clazz;

    __block void *window = NULL;

    AMRunSyncOnMain(^{
        void *(*fn)(const char *, int, int, uint64_t) =
            (void *(*)(const char *, int, int, uint64_t))
                (uintptr_t)functionAddress;

        AMBeginMainCall((uint64_t)functionAddress);
        window = fn((const char *)(uintptr_t)title,
                    (int)w,
                    (int)h,
                    (uint64_t)flags);
        AMEndMainCall();
    });

    dispatch_async(dispatch_get_main_queue(), ^{
        AMEmbedSDLViewOnMain();
    });

    return (jlong)(uintptr_t)window;
}

JNIEXPORT jlong JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeCreateWindowWithProperties(
    JNIEnv *env, jclass clazz,
    jlong functionAddress, jint props) {
    (void)env;
    (void)clazz;

    __block void *window = NULL;

    AMRunSyncOnMain(^{
        void *(*fn)(uint32_t) =
            (void *(*)(uint32_t))(uintptr_t)functionAddress;

        AMBeginMainCall((uint64_t)functionAddress);
        window = fn((uint32_t)props);
        AMEndMainCall();
    });

    dispatch_async(dispatch_get_main_queue(), ^{
        AMEmbedSDLViewOnMain();
    });

    return (jlong)(uintptr_t)window;
}

/*
 * Input: Amethyst's touch/keyboard/controls all go through CallbackBridge_nativeSend*, which
 * only ever fed GLFW callbacks. Once SDL3Bridge registers itself those calls are forwarded to
 * SDL3Bridge.onInput() and become SDL events.
 */
static JavaVM *sSDLInputVM = NULL;
static jclass sSDLInputClass = NULL;
static jmethodID sSDLInputMethod = NULL;
static jmethodID sSDLTextMethod = NULL;
static volatile bool sSDLInputActive = false;

static void AMDisableSDLNativeKeyboard(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        GCKeyboardInput *input = GCKeyboard.coalescedKeyboard.keyboardInput;
        if (input != nil && input.keyChangedHandler != nil) {
            input.keyChangedHandler = nil;
            NSLog(@"[SDL3] removed SDL's own GCKeyboard handler, Amethyst sends the keys");
        }
    });
}

static void AMInstallSDLNativeKeyboardBlock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSNotificationCenter.defaultCenter addObserverForName:GCKeyboardDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            // SDL's own observer sets its handler first, this runs after it
            AMDisableSDLNativeKeyboard();
        }];
    });
    AMDisableSDLNativeKeyboard();
    // SDL may still be starting up, catch a handler it installs a moment later
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ AMDisableSDLNativeKeyboard(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ AMDisableSDLNativeKeyboard(); });
}

bool AmethystSDL3InputActive(void) {
    return sSDLInputActive;
}

void AmethystSDL3ForwardInput(int kind, int a, int b, int c, int d, float f1, float f2) {
    if (!sSDLInputActive || sSDLInputVM == NULL) return;

    JNIEnv *env = NULL;
    jint status = (*sSDLInputVM)->GetEnv(sSDLInputVM, (void **)&env, JNI_VERSION_1_6);
    if (status == JNI_EDETACHED) {
        if ((*sSDLInputVM)->AttachCurrentThreadAsDaemon(sSDLInputVM, (JNIEnv **)&env, NULL) != JNI_OK) return;
    } else if (status != JNI_OK || env == NULL) {
        return;
    }

    (*env)->CallStaticVoidMethod(env, sSDLInputClass, sSDLInputMethod,
                                 (jint)kind, (jint)a, (jint)b, (jint)c, (jint)d,
                                 (jfloat)f1, (jfloat)f2);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
    }
}

void AmethystSDL3ForwardText(NSString *text) {
    if (!sSDLInputActive || sSDLInputVM == NULL || sSDLTextMethod == NULL || text.length == 0) return;

    JNIEnv *env = NULL;
    jint status = (*sSDLInputVM)->GetEnv(sSDLInputVM, (void **)&env, JNI_VERSION_1_6);
    if (status == JNI_EDETACHED) {
        if ((*sSDLInputVM)->AttachCurrentThreadAsDaemon(sSDLInputVM, (JNIEnv **)&env, NULL) != JNI_OK) return;
    } else if (status != JNI_OK || env == NULL) {
        return;
    }

    NSUInteger length = text.length;
    jchar *chars = malloc(length * sizeof(jchar));
    if (chars == NULL) return;
    [text getCharacters:chars range:NSMakeRange(0, length)];
    jstring jtext = (*env)->NewString(env, chars, (jsize)length);
    free(chars);
    if (jtext == NULL) {
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        return;
    }
    (*env)->CallStaticVoidMethod(env, sSDLInputClass, sSDLTextMethod, jtext);
    (*env)->DeleteLocalRef(env, jtext);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
    }
}

// Use a static callback on iOS so registering a hint needs no executable Java trampoline.
static void AMMouseTouchHint(void *context, const char *name, const char *oldValue, const char *value) {
    AmethystSDL3ForwardInput(AM_SDL_INPUT_TOUCH_HINT, !oldValue && value && strcmp(value, "0") == 0, 0, 0, 0, 0, 0);
}

JNIEXPORT jlong JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeMouseTouchCallback(JNIEnv *env, jclass clazz) {
    return (jlong)(uintptr_t)AMMouseTouchHint;
}

JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeRegisterInput(JNIEnv *env, jclass clazz) {
    (*env)->GetJavaVM(env, &sSDLInputVM);
    if (sSDLInputClass == NULL) {
        sSDLInputClass = (*env)->NewGlobalRef(env, clazz);
    }
    sSDLInputMethod = (*env)->GetStaticMethodID(env, clazz, "onInput", "(IIIIIFF)V");
    sSDLTextMethod = (*env)->GetStaticMethodID(env, clazz, "onText", "(Ljava/lang/String;)V");
    if (sSDLTextMethod == NULL) {
        // Older SDL3Bridge without onText: paste falls back to per-char.
        (*env)->ExceptionClear(env);
        NSLog(@"[SDL3] SDL3Bridge.onText not found, whole-text paste disabled");
    }
    if (sSDLInputMethod == NULL) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        NSLog(@"[SDL3] SDL3Bridge.onInput not found, input bridge disabled");
        return;
    }
    sSDLInputActive = true;
    AMInstallSDLNativeKeyboardBlock();
    NSLog(@"[SDL3] input bridge active");
}

// defined in input_bridge_v3.m: sets isGrabbing and refreshes controls / virtual mouse
JNIEXPORT void JNICALL
Java_org_lwjgl_glfw_CallbackBridge_nativeSetGrabbing(JNIEnv *env, jclass clazz,
                                                     jboolean grabbing, jfloat xset, jfloat yset);

JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeSetGrabbing(JNIEnv *env, jclass clazz, jboolean grabbing) {
    AMTrace(@"[SDL3 TRACE] setGrabbing %d", (int)grabbing);
    Java_org_lwjgl_glfw_CallbackBridge_nativeSetGrabbing(env, clazz, grabbing, 0.0f, 0.0f);
}

extern volatile bool AMControllerPassthrough;

JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeSetControllerPassthrough(JNIEnv *env, jclass clazz, jboolean passthrough) {
    (void)env;
    (void)clazz;
    AMControllerPassthrough = passthrough;
    AMTrace(@"[SDL3] controller passthrough %d", (int)passthrough);
}

JNIEXPORT jlong JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeInvokeOnMain(JNIEnv *env,
                                                 jclass clazz,
                                                 jlong functionAddress,
                                                 jlong a0,
                                                 jlong a1,
                                                 jlong a2,
                                                 jlong a3) {
    (void)env;
    (void)clazz;

    if (functionAddress == 0)
        return 0;

    uint64_t (*fn)(uint64_t, uint64_t, uint64_t, uint64_t) =
        (uint64_t (*)(uint64_t, uint64_t, uint64_t, uint64_t))
            (uintptr_t)functionAddress;

    if ([NSThread isMainThread]) {
        AMBeginMainCall((uint64_t)functionAddress);
        uint64_t direct = fn((uint64_t)a0, (uint64_t)a1, (uint64_t)a2, (uint64_t)a3);
        AMEndMainCall();
        return (jlong)direct;
    }
    
    __block uint64_t result = 0;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);

    dispatch_async(dispatch_get_main_queue(), ^{
        AMBeginMainCall((uint64_t)functionAddress);
        result = fn((uint64_t)a0, (uint64_t)a1, (uint64_t)a2, (uint64_t)a3);
        AMEndMainCall();
        dispatch_semaphore_signal(done);
    });

    dispatch_time_t limit = dispatch_time(DISPATCH_TIME_NOW,
                                          (int64_t)AM_MAIN_CALL_TIMEOUT_SECONDS * (int64_t)NSEC_PER_SEC);
    if (dispatch_semaphore_wait(done, limit) != 0) {
        NSLog(@"[SDL3] main thread call to %p did not finish in %ds, giving up on it",
              (void *)(uintptr_t)functionAddress, AM_MAIN_CALL_TIMEOUT_SECONDS);
        return 0;
    }

    return (jlong)result;
}

JNIEXPORT jstring JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeLastMainError(JNIEnv *env, jclass clazz) {
    (void)clazz;

    char copy[sizeof(sMainError)];
    os_unfair_lock_lock(&sMainErrorLock);
    strlcpy(copy, sMainError, sizeof(copy));
    os_unfair_lock_unlock(&sMainErrorLock);

    return (*env)->NewStringUTF(env, copy);
}

JNIEXPORT jboolean JNICALL
Java_org_lwjgl_sdl_SDL3Lifecycle_nativeIsBackground(JNIEnv *env, jclass clazz) {
    (void)env;
    (void)clazz;
    return sAppBackground ? JNI_TRUE : JNI_FALSE;
}

/*
 * The metal view only exists once minecraft has made its vulkan surface, which is after
 * SDL_CreateWindow and not necessarily followed by a UIWindow notification. Keep trying.
 */
static BOOL AMSDLViewIsEmbedded(void) {
    GameSurfaceView *host = [SurfaceViewController surface];
    return gSDLInstalled && gSDLView != nil && host != nil && gSDLView.superview == host;
}

static void AMScheduleEmbedRetry(int attempt) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (AMUsesVulkanSurfaceGeometry() || AMSDLViewIsEmbedded()) return;

        AMEmbedSDLViewOnMain();

        if (AMSDLViewIsEmbedded() || attempt >= 100) {
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            AMScheduleEmbedRetry(attempt + 1);
        });
    });
}

JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeAttachWindow(JNIEnv *env,
                                                 jclass clazz,
                                                 jlong sdlWindow,
                                                 jlong uiWindow) {
    (void)env;
    (void)clazz;
    (void)sdlWindow;
    (void)uiWindow;

    /*
     * Do not trust the Java-side uiWindow pointer. The real MC 26.3 path
     * creates SDL's UIKit window internally. Rediscover it from UIKit.
     */
    AMScheduleEmbedRetry(0);
}
