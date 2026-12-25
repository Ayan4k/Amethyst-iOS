//
//  sdl3_hook.c
//
//  Pure-C replacement for sdl3_hook.m: no Objective-C syntax, no
//  Foundation/UIKit/QuartzCore/GameController headers. UIKit and
//  Foundation objects are reached through the Objective-C runtime C
//  API (objc_getClass / objc_msgSend with a cast per signature shape)
//  and CoreFoundation (toll-free bridged, so CFStringRef is passed
//  wherever the original passed NSString *). Every exported symbol,
//  log string, hook target and behaviour of sdl3_hook.m is preserved.
//
//  Why C and not Swift: this file is JNI entry points, dlopen/dlsym
//  trampolines and dispatch blocks, and it logs through customNSLog,
//  which is C-variadic and therefore not callable from Swift at all.
//  The UIKit work (embedding SDL's view) is a fixed sequence of
//  messages on objects owned by SDL/UIKit, which the runtime C API
//  expresses directly; a Swift half would still need this C half for
//  the logging and would add bridging-header name collisions
//  (sdl3_hook.h is imported there, so @_cdecl names would need
//  renamed Swift twins like utils.swift).
//
//  Headers deliberately NOT included, with the needed declarations
//  repeated below instead:
//   - sdl3_hook.h: contains `@class NSString;`, which is not C. The
//     declarations are repeated verbatim (NSString * becomes id, the
//     same pointer at the ABI level; the Swift bridging header keeps
//     importing the original header unchanged).
//   - utils.h / VulkanSurface.h: #import UIKit. Only the NSLog macro
//     (customNSLog), resolutionScale/windowWidth/windowHeight (via
//     environ.h) and AMUsesVulkanSurfaceGeometry are needed here.
//   - ctxbridges/osm_bridge.h: #imports QuartzCore and EGL/GL
//     headers. osm_render_window_t is only ever an opaque handle in
//     this file, so it is forward-declared and the osm_* entry
//     points are declared with their exact signatures.
//   - GameSurfaceView.h / SurfaceViewController.h: converted to
//     Swift (@objc names unchanged); the classes are looked up by
//     name with objc_getClass, exactly the objects the original
//     messaged.
//

#include <dlfcn.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdio.h>

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dispatch/dispatch.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include "jni.h"
#include "renderer_info.h"
#include "ctxbridges/vk_bridge.h"
#include "RenderSurfaceGeometry.h"

// environ.h needs BOOL (from <objc/runtime.h> above), uint64_t and
// bool; the original got all three from Foundation/UIKit.
#include "environ.h"

// ---- sdl3_hook.h declarations (see header note above) ----
void AmethystSDL3Prepare(void);
void AmethystSDL3Loaded(void);
void AmethystSDL3ApplyResolutionScale(void);
void AmethystSDL3DetachEmbeddedView(void);

enum {
    AM_SDL_INPUT_CURSOR = 0,
    AM_SDL_INPUT_BUTTON = 1,
    AM_SDL_INPUT_KEY    = 2,
    AM_SDL_INPUT_CHAR   = 3,
    AM_SDL_INPUT_SCROLL = 4,
    AM_SDL_INPUT_TOUCH_HINT = 8,
    AM_SDL_INPUT_GUI_TOUCH = 7,
    AM_SDL_INPUT_TOUCH  = 6,
    AM_SDL_INPUT_SCREEN = 5
};
bool AmethystSDL3InputActive(void);
void AmethystSDL3ForwardInput(int kind, int a, int b, int c, int d, float f1, float f2);
void AmethystSDL3ForwardText(id text); // NSString * in sdl3_hook.h

// ---- utils.h / VulkanSurface.h pieces (see header note above) ----
// utils.h redefines NSLog to customNSLog; same macro, with the format
// as a compile-time CFString instead of an NSString literal (the
// strings themselves are unchanged, %@ included: customNSLog feeds
// the format to -[NSString initWithFormat:arguments:]).
void customNSLog(const char *file, int lineNumber, const char *functionName, const void *format, ...);
#define NSLog(fmt, ...) customNSLog(__FILE__, __LINE__, __PRETTY_FUNCTION__, CFSTR(fmt), ##__VA_ARGS__)

BOOL AMUsesVulkanSurfaceGeometry(void);

// ---- ctxbridges/osm_bridge.h pieces (see header note above) ----
typedef struct osm_render_window_s osm_render_window_t;
bool osm_init(void);
osm_render_window_t *osm_init_context(osm_render_window_t *share);
void osm_make_current(osm_render_window_t *bundle);
bool osm_thread_has_current(osm_render_window_t *bundle);
void osm_unbind_thread(void);
void osm_swap_buffers(void);
void osm_destroy_context(osm_render_window_t *bundle);

// Notification names / layer filter constants: NSString * const /
// CFStringRef const globals in UIKit, GameController and QuartzCore.
extern id UIWindowDidBecomeVisibleNotification;
extern id UIWindowDidBecomeKeyNotification;
extern id UIApplicationDidEnterBackgroundNotification;
extern id UIApplicationWillEnterForegroundNotification;
extern id UIApplicationDidBecomeActiveNotification;
extern id GCKeyboardDidConnectNotification;
extern const CFStringRef kCAFilterNearest;

// Foundation function, pure C declaration.
id NSStringFromClass(Class cls);

// ---- objc_msgSend helpers, one cast per signature shape ----
// Messaging nil is safe on arm64 (zeroed return registers), matching
// the original's nil-tolerant message sends.
static id msg_id(id obj, const char *sel) {
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static id msg_id_id(id obj, const char *sel, id arg) {
    return ((id (*)(id, SEL, id))objc_msgSend)(obj, sel_registerName(sel), arg);
}
static id msg_id_ulong(id obj, const char *sel, unsigned long arg) {
    return ((id (*)(id, SEL, unsigned long))objc_msgSend)(obj, sel_registerName(sel), arg);
}
static void msg_void(id obj, const char *sel) {
    ((void (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static void msg_void_id(id obj, const char *sel, id arg) {
    ((void (*)(id, SEL, id))objc_msgSend)(obj, sel_registerName(sel), arg);
}
static void msg_void_bool(id obj, const char *sel, BOOL arg) {
    ((void (*)(id, SEL, BOOL))objc_msgSend)(obj, sel_registerName(sel), arg);
}
static void msg_void_long(id obj, const char *sel, long arg) {
    ((void (*)(id, SEL, long))objc_msgSend)(obj, sel_registerName(sel), arg);
}
static void msg_void_double(id obj, const char *sel, double arg) {
    ((void (*)(id, SEL, double))objc_msgSend)(obj, sel_registerName(sel), arg);
}
static void msg_void_ptr(id obj, const char *sel, const void *arg) {
    ((void (*)(id, SEL, const void *))objc_msgSend)(obj, sel_registerName(sel), arg);
}
static void msg_void_size(id obj, const char *sel, CGSize arg) {
    ((void (*)(id, SEL, CGSize))objc_msgSend)(obj, sel_registerName(sel), arg);
}
static BOOL msg_bool(id obj, const char *sel) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static BOOL msg_bool_id(id obj, const char *sel, id arg) {
    return ((BOOL (*)(id, SEL, id))objc_msgSend)(obj, sel_registerName(sel), arg);
}
static long msg_long(id obj, const char *sel) {
    return ((long (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static unsigned long msg_ulong(id obj, const char *sel) {
    return ((unsigned long (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static double msg_double(id obj, const char *sel) {
    return ((double (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static CGRect msg_rect(id obj, const char *sel) {
    return ((CGRect (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static CGSize msg_size(id obj, const char *sel) {
    return ((CGSize (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static const void *msg_ptr(id obj, const char *sel) {
    return ((const void * (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static const char *msg_utf8(id obj) { // -[NSString UTF8String]
    return ((const char * (*)(id, SEL))objc_msgSend)(obj, sel_registerName("UTF8String"));
}
static id cls_id(const char *className, const char *sel) {
    return msg_id((id)objc_getClass(className), sel);
}

// The original's file-scope globals were ARC-strong; retain/release
// by hand so the SDL window/view stay alive exactly as long.
static void set_retained(id *slot, id value) {
    if (*slot == value) return;
    if (value != nil) msg_id(value, "retain");
    if (*slot != nil) msg_void(*slot, "release");
    *slot = value;
}

// the [SDL3 TRACE] / [SDL3 EMBED] chatter is off by default, AMETHYST_SDL_TRACE=1 in the custom env vars brings it back
static BOOL AMTraceOn(void) {
    static int on = -1;
    if (on < 0) {
        const char *v = getenv("AMETHYST_SDL_TRACE");
        on = (v != NULL && *v != '\0' && *v != '0') ? 1 : 0;
    }
    return on == 1;
}
#define AMTrace(fmt, ...) do { if (AMTraceOn()) NSLog(fmt, ##__VA_ARGS__); } while (0)

static id gSDLWindow = nil; // UIWindow *
static id gSDLView = nil;   // UIView *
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

static void *sZinkLib = NULL;
static bool sZinkUp = false;
// the context that is current process wide, so any other thread can apply it before it draws
static osm_render_window_t *sZinkContext = NULL;

static const char *AMZinkThreadName(void) {
    static char buf[128];
    id name = msg_id(cls_id("NSThread", "currentThread"), "name");
    if (msg_ulong(name, "length") == 0) {
        CFStringRef made = CFStringCreateWithFormat(NULL, NULL, CFSTR("thread-%p"), (void *)pthread_self());
        snprintf(buf, sizeof(buf), "%s", msg_utf8((id)made));
        CFRelease(made);
        return buf;
    }
    snprintf(buf, sizeof(buf), "%s", msg_utf8(name));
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
        CFStringRef path = CFStringCreateWithFormat(NULL, NULL, CFSTR("@rpath/%s"), name);
        sZinkLib = dlopen(msg_utf8((id)path), RTLD_NOW | RTLD_GLOBAL);
        if (sZinkLib == NULL) {
            NSLog("[ZinkBridge] could not load %@: %s", path, dlerror());
        }
        CFRelease(path);
    });
    return sZinkLib;
}

// Mesa picks its driver from GALLIUM_DRIVER, the same value the GLFW path sets
static bool AMZinkStart(void) {
    if (sZinkUp) return true;
    if (!AMZinkSelected()) {
        NSLog("[ZinkBridge] renderer is %s, not zink", getenv("AME_RENDERER") ?: "(unset)");
        return false;
    }
    if (AMZinkLibrary() == NULL) return false;
    setenv("GALLIUM_DRIVER", "zink", 1);
    if (!osm_init()) {
        NSLog("[ZinkBridge] OSMesa did not initialise, no zink context will be made");
        return false;
    }
    sZinkUp = true;
    NSLog("[ZinkBridge] osmesa/zink bridge is up (GL served by zink for a Vulkan renderer: %s)",
          AMGLComesFromZink() ? "yes" : "no");
    return true;
}

// the osmesa bridge sizes its buffer from the surface view, which may not have been laid out yet
static void AMZinkEnsureSize(void) {
    if (windowWidth > 0 && windowHeight > 0) return;

    id host = cls_id("SurfaceViewController", "surface"); // GameSurfaceView *
    CGRect bounds = msg_rect(host, "bounds");
    CGFloat scale = msg_double(msg_id(msg_id(host, "window"), "screen"), "scale");
    if (scale <= 0) scale = msg_double(cls_id("UIScreen", "mainScreen"), "scale");
    int w = (int)lround(bounds.size.width * scale);
    int h = (int)lround(bounds.size.height * scale);
    // a real size lands on the next swap, this only keeps the first make-current from being 0x0
    if (w <= 0) w = 1;
    if (h <= 0) h = 1;
    windowWidth = w;
    windowHeight = h;
    NSLog("[ZinkBridge] window size was unset, using %dx%d until the surface view lays out", w, h);
}

JNIEXPORT jlong JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeZinkCreate(JNIEnv *env, jclass clazz, jlong share) {
    (void)env;
    (void)clazz;

    if (!AMZinkStart()) return 0;

    osm_render_window_t *context = osm_init_context((osm_render_window_t *)(intptr_t)share);
    if (context == NULL) {
        NSLog("[ZinkBridge] OSMesaCreateContext failed");
        return 0;
    }
    NSLog("[ZinkBridge] zink context %p created", (void *)context);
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
    NSLog("[ZinkBridge] applying the zink context on %s", AMZinkThreadName());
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
            NSLog("[SDL3 GL] libOSMesa does not export OSMesaGetProcAddress, there is no dispatcher fallback");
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
        NSLog("[ZinkBridge] applying the zink context on %s", AMZinkThreadName());
        osm_make_current(sZinkContext);
    }
    const char *symbolName = (const char *)(intptr_t)name;
    void *address = dlsym(AMZinkLibrary(), symbolName);
    if (address == NULL) {
        AMZinkGLProc dispatched = AMZinkDispatcherResolve(symbolName);
        if (dispatched != NULL) {
            // one line for the first one and a tally every fifty keeps this readable at ~500 lookups
            // (the original counted under @synchronized on an NSObject; an unfair lock is the same guard)
            static unsigned long fromDispatcher;
            static os_unfair_lock counterLock = OS_UNFAIR_LOCK_INIT;
            os_unfair_lock_lock(&counterLock);
            fromDispatcher++;
            if (fromDispatcher == 1) {
                NSLog("[SDL3 GL] OSMesaGetProcAddress answered for %s (no libOSMesa export, dispatcher supplied it)", symbolName);
            } else if (fromDispatcher % 50 == 0) {
                NSLog("[SDL3 GL] %lu entry points so far came from OSMesaGetProcAddress (last %s)",
                      fromDispatcher, symbolName);
            }
            os_unfair_lock_unlock(&counterLock);
            return (jlong)(intptr_t)dispatched;
        }
        // a missing entry point is what the game reports as "no context is current or a function
        // that is not available", so name the function once instead of leaving it to guesswork
        // (the original kept an NSMutableSet<NSString *> under @synchronized; a plain
        // strdup list under the same kind of lock keeps the once-only logging)
        static char **missing = NULL;
        static size_t missingCount = 0;
        static os_unfair_lock missingLock = OS_UNFAIR_LOCK_INIT;
        os_unfair_lock_lock(&missingLock);
        bool seen = false;
        for (size_t i = 0; i < missingCount; i++) {
            if (strcmp(missing[i], symbolName) == 0) { seen = true; break; }
        }
        if (!seen) {
            missing = realloc(missing, (missingCount + 1) * sizeof(char *));
            missing[missingCount++] = strdup(symbolName);
            NSLog("[SDL3 GL] libOSMesa has no entry point for %s and the dispatcher has none either", symbolName);
        }
        os_unfair_lock_unlock(&missingLock);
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
    CFStringRef info = CFStringCreateWithFormat(NULL, NULL, CFSTR("%s / %s"),
                      version ?: "no GL_VERSION", renderer ?: "no GL_RENDERER");
    jstring result = (*env)->NewStringUTF(env, msg_utf8((id)info));
    CFRelease(info);
    return result;
}

static BOOL AMIsSDLView(id view) {
    if (view == nil) return NO;

    id name = NSStringFromClass(object_getClass(view));
    if (msg_bool_id(name, "containsString:", (id)CFSTR("SDL_uikitmetalview")) ||
        msg_bool_id(name, "containsString:", (id)CFSTR("SDL_uikitopenglview"))) {
        return YES;
    }

    // zink presents through the GameSurfaceView layer, so SDL only owns a plain view for its window
    if (AMZinkSelected() && msg_bool_id(name, "isEqualToString:", (id)CFSTR("SDL_uikitview"))) {
        return YES;
    }

    return NO;
}

// zink blits into the layer underneath, the SDL view only has to stay out of the way of it
static void AMClearSDLViewForZink(id view) {
    if (view == nil || !AMZinkSelected()) return;

    id clear = cls_id("UIColor", "clearColor");
    msg_void_id(view, "setBackgroundColor:", clear);
    msg_void_bool(view, "setOpaque:", NO);
    id layer = msg_id(view, "layer");
    msg_void_bool(layer, "setOpaque:", NO);
    msg_void_ptr(layer, "setBackgroundColor:", msg_ptr(clear, "CGColor"));
}

static id AMFindSDLView(id root) {
    if (root == nil) return nil;

    if (AMIsSDLView(root)) {
        return root;
    }

    id subviews = msg_id(root, "subviews");
    unsigned long count = msg_ulong(subviews, "count");
    for (unsigned long i = 0; i < count; i++) {
        id found = AMFindSDLView(msg_id_ulong(subviews, "objectAtIndex:", i));
        if (found != nil) return found;
    }

    return nil;
}

static BOOL AMViewHasMetalLayer(id view) {
    return view != nil && msg_bool_id(msg_id(view, "layer"), "isKindOfClass:",
                                      (id)objc_getClass("CAMetalLayer"));
}

// games on a Vulkan driver have no GL context behind them, so a leftover GL window is only in the way
static BOOL AMRendererIsVulkanNative(void) {
    return ame_renderer_is_vulkan_native(ame_renderer_from_name(getenv("AME_RENDERER")));
}

static id AMFindSDLWindow(void) {
    id scenes = msg_id(cls_id("UIApplication", "sharedApplication"), "connectedScenes");
    id fallback = nil;
    // a Vulkan run wants the window SDL made for the surface, not the plain one the GL attempt left behind
    BOOL wantMetal = AMRendererIsVulkanNative();

    id sceneList = msg_id(scenes, "allObjects");
    unsigned long sceneCount = msg_ulong(sceneList, "count");
    for (unsigned long i = 0; i < sceneCount; i++) {
        id scene = msg_id_ulong(sceneList, "objectAtIndex:", i);
        if (!msg_bool_id(scene, "isKindOfClass:", (id)objc_getClass("UIWindowScene")))
            continue;

        id windows = msg_id(scene, "windows");
        unsigned long windowCount = msg_ulong(windows, "count");
        for (unsigned long j = 0; j < windowCount; j++) {
            id window = msg_id_ulong(windows, "objectAtIndex:", j);
            id sdlView = AMFindSDLView(msg_id(msg_id(window, "rootViewController"), "view"));

            if (sdlView == nil) continue;
            if (!wantMetal || AMViewHasMetalLayer(sdlView)) return window;
            if (fallback == nil) fallback = window;
        }
    }

    return fallback;
}

static void AMRunSyncOnMain(void (^block)(void)) {
    if (msg_bool((id)objc_getClass("NSThread"), "isMainThread")) {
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


static void AMApplyPixelFilter(id view) {
    id layer = msg_id(view, "layer");
    msg_void_id(layer, "setMagnificationFilter:", (id)kCAFilterNearest);
    msg_void_id(layer, "setMinificationFilter:", (id)kCAFilterNearest);
}

// MoltenVK and ANGLE size their drawable from bounds * contentsScale, so the resolution setting has to live in the scale
void AmethystSDL3ApplyResolutionScale(void) {
    if (AMUsesVulkanSurfaceGeometry()) return;
    id view = gSDLView;
    // MobileGL sizes its own surface
    if (view == nil || isMobileGLRenderer(getenv("AME_RENDERER"))) return;

    CGFloat base = msg_double(msg_id(msg_id(view, "window"), "screen"), "scale");
    if (base <= 0) base = msg_double(cls_id("UIScreen", "mainScreen"), "scale");
    CGFloat scale = base * (resolutionScale > 0 ? resolutionScale : 1.0);
    id layer = msg_id(view, "layer");
    if (fabs(msg_double(layer, "contentsScale") - scale) < 0.001) return;

    msg_void_double(layer, "setContentsScale:", scale);
    // Kosmic Krisp sizes its own drawable, see ame_vulkan_driver_sizes_layer
    BOOL driverSizes = ame_vulkan_driver_sizes_layer(ame_renderer_from_name(getenv("AME_RENDERER")));
    CGRect bounds = msg_rect(view, "bounds");
    if (!driverSizes && msg_bool_id(layer, "isKindOfClass:", (id)objc_getClass("CAMetalLayer")) && bounds.size.width > 0 && bounds.size.height > 0) {
        // same rounding MoltenVK uses, so its swapchain is optimal
        uint32_t w, h;
        ame_vk_drawable_extent(bounds.size.width, bounds.size.height, scale, &w, &h);
        msg_void_size(layer, "setDrawableSize:", CGSizeMake(w, h));
    }
    msg_void(view, "setNeedsLayout");
}


// MoltenVK compares its swapchain size with the layer's bounds * contentsScale. With the
// resolution setting below 100% those differ, so this logs what the layer really looks like.

static void AMLogSDLViewGeometry(const char *when) {
    id view = gSDLView;
    if (view == nil) return;

    id layer = msg_id(view, "layer");
    CGSize drawable = CGSizeZero;
    // the original read drawableSize by KVC inside @try/@catch, which
    // yielded CGSizeZero for layers without that key; only CAMetalLayer
    // has the property, so ask it directly (same value, same fallback)
    if (msg_bool_id(layer, "isKindOfClass:", (id)objc_getClass("CAMetalLayer"))) {
        drawable = msg_size(layer, "drawableSize");
    }

    CGRect bounds = msg_rect(view, "bounds");
    NSLog("[SDL3 EMBED] %s: bounds=%.1fx%.1f contentsScale=%.2f layer=%@ drawableSize=%.0fx%.0f",
          when,
          bounds.size.width, bounds.size.height,
          msg_double(layer, "contentsScale"),
          NSStringFromClass(object_getClass(layer)),
          drawable.width, drawable.height);
}

void AmethystSDL3DetachEmbeddedView(void) {
    msg_void(gSDLView, "removeFromSuperview");
    set_retained(&gSDLView, nil);
    set_retained(&gSDLWindow, nil);
    gSDLInstalled = NO;
}

static void AMEmbedSDLViewOnMain(void) {
    if (AMUsesVulkanSurfaceGeometry()) return;
    id host = cls_id("SurfaceViewController", "surface"); // GameSurfaceView *

    if (host == nil) {
        NSLog("[SDL3 EMBED] GameSurfaceView unavailable");
        return;
    }

    id window = AMFindSDLWindow();

    if (window == nil) {
        AMTrace("[SDL3 EMBED] SDL UIWindow not found yet");
        return;
    }

    id sdlView = AMFindSDLView(msg_id(msg_id(window, "rootViewController"), "view"));

    if (sdlView == nil) {
        AMTrace("[SDL3 EMBED] SDL UIKit view not found yet");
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
            NSLog("[SDL3 EMBED] keeping embedded SDL view %p, ignoring second SDL view %p", gSDLView, sdlView);
            return;
        }
        NSLog("[SDL3 EMBED] replacing non-metal SDL view %p with metal view %p", gSDLView, sdlView);
    }

    set_retained(&gSDLWindow, window);
    set_retained(&gSDLView, sdlView);

    AMTrace("[SDL3 EMBED] Found SDL window=%p class=%@ key=%d hidden=%d interaction=%d",
          window,
          NSStringFromClass(object_getClass(window)),
          msg_bool(window, "isKeyWindow"),
          msg_bool(window, "isHidden"),
          msg_bool(window, "isUserInteractionEnabled"));

    AMTrace("[SDL3 EMBED] SDL view=%p class=%@ superview=%@ interaction=%d",
          sdlView,
          NSStringFromClass(object_getClass(sdlView)),
          NSStringFromClass(object_getClass(msg_id(sdlView, "superview"))),
          msg_bool(sdlView, "isUserInteractionEnabled"));

    /*
     * If SDL has already been embedded, do nothing.
     */
    if (msg_id(sdlView, "superview") == host) {
        msg_void_bool(sdlView, "setHidden:", NO);
        msg_void_bool(sdlView, "setUserInteractionEnabled:", NO); // Interaction stays off so touchView handles inputs
        AMApplyPixelFilter(sdlView);
        AMClearSDLViewForZink(sdlView);
        AmethystSDL3ApplyResolutionScale();
        gSDLInstalled = YES;

        AMTrace("[SDL3 EMBED] SDL view already embedded");
        return;
    }

    /*
     * Preserve SDL's actual UIKit view. Do not create a fake renderer view.
     */
    msg_void(sdlView, "removeFromSuperview");

    msg_void_bool(sdlView, "setTranslatesAutoresizingMaskIntoConstraints:", NO);
    msg_void_bool(sdlView, "setHidden:", NO);
    /*
     * Interaction has to stay OFF. SDL's view handles touches itself and never calls
     * super, so with it enabled Amethyst's touchView never gets touchesBegan/Moved
     * (cursor, camera, hotbar) and the SDL touch->mouse events would double up with the
     * input Amethyst already forwards (see AmethystSDL3ForwardInput).
     */
    msg_void_bool(sdlView, "setUserInteractionEnabled:", NO);

    /*
     * Put SDL behind Amethyst's existing controls.
     *
     * The previous implementation used addSubview:, which put SDL on top
     * of every existing child of GameSurfaceView.
     */
    ((void (*)(id, SEL, id, long))objc_msgSend)(host, sel_registerName("insertSubview:atIndex:"), sdlView, 0);

    id constraints[4] = {
        msg_id_id(msg_id(sdlView, "leadingAnchor"), "constraintEqualToAnchor:", msg_id(host, "leadingAnchor")),
        msg_id_id(msg_id(sdlView, "trailingAnchor"), "constraintEqualToAnchor:", msg_id(host, "trailingAnchor")),
        msg_id_id(msg_id(sdlView, "topAnchor"), "constraintEqualToAnchor:", msg_id(host, "topAnchor")),
        msg_id_id(msg_id(sdlView, "bottomAnchor"), "constraintEqualToAnchor:", msg_id(host, "bottomAnchor"))
    };
    id constraintArray = ((id (*)(id, SEL, const id *, unsigned long))objc_msgSend)(
        (id)objc_getClass("NSArray"), sel_registerName("arrayWithObjects:count:"), constraints, 4);
    msg_void_id((id)objc_getClass("NSLayoutConstraint"), "activateConstraints:", constraintArray);

    /*
     * The SDL UIWindow no longer owns the render view. Hide only that
     * secondary window so it cannot cover the Amethyst window.
     */
    msg_void_bool(window, "setHidden:", YES);
    msg_void_bool(window, "setUserInteractionEnabled:", NO);

    AMApplyPixelFilter(sdlView);
    AMClearSDLViewForZink(sdlView);
    AmethystSDL3ApplyResolutionScale();
    gSDLInstalled = YES;

    NSLog("[SDL3 EMBED] SUCCESS: %@ embedded into GameSurfaceView",
          NSStringFromClass(object_getClass(sdlView)));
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

static void AMUIKitWindowDidBecomeVisible(id note) {
    id window = msg_id(note, "object");

    if (!msg_bool_id(window, "isKindOfClass:", (id)objc_getClass("UIWindow")))
        return;

    AMRunSyncOnMain(^{
        id sdlView = AMFindSDLView(msg_id(msg_id(window, "rootViewController"), "view"));

        if (sdlView == nil)
            return;

        AMTrace("[SDL3 EMBED] SDL window became visible: %p", window);

        /*
         * Delay one main-runloop turn because SDL may still be replacing its
         * generic SDL_uikitview with SDL_uikitmetalview.
         */
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEmbedSDLViewOnMain();
        });
    });
}

static void AMUIKitWindowDidBecomeKey(id note) {
    id window = msg_id(note, "object");

    if (!msg_bool_id(window, "isKindOfClass:", (id)objc_getClass("UIWindow")))
        return;

    id sdlView = AMFindSDLView(msg_id(msg_id(window, "rootViewController"), "view"));

    if (sdlView == nil)
        return;

    AMTrace("[SDL3 EMBED] SDL window became key: %p", window);

    dispatch_async(dispatch_get_main_queue(), ^{
        AMEmbedSDLViewOnMain();
    });
}

static void AMAddObserver(id name, id queue, void (^block)(id)) {
    id center = cls_id("NSNotificationCenter", "defaultCenter");
    // return value (observer token) ignored, exactly as the original
    ((id (*)(id, SEL, id, id, id, void (^)(id)))objc_msgSend)(
        center, sel_registerName("addObserverForName:object:queue:usingBlock:"),
        name, nil, queue, block);
}

static void AMInstallUIKitObservers(void) {
    if (gObserversInstalled)
        return;

    gObserversInstalled = YES;

    id mainQueue = cls_id("NSOperationQueue", "mainQueue");

    AMAddObserver(UIWindowDidBecomeVisibleNotification, mainQueue, ^(id note) {
        AMUIKitWindowDidBecomeVisible(note);
    });

    AMAddObserver(UIWindowDidBecomeKeyNotification, mainQueue, ^(id note) {
        AMUIKitWindowDidBecomeKey(note);
    });

    AMAddObserver(UIApplicationDidEnterBackgroundNotification, mainQueue, ^(id note) {
        (void)note;
        sAppBackground = true;
        NSLog("[SDL3] app entered the background");
    });

    AMAddObserver(UIApplicationWillEnterForegroundNotification, mainQueue, ^(id note) {
        (void)note;
        sAppBackground = false;
        NSLog("[SDL3] app is returning to the foreground");
    });

    AMAddObserver(UIApplicationDidBecomeActiveNotification, mainQueue, ^(id note) {
        (void)note;
        sAppBackground = false;
    });

    AMTrace("[SDL3 EMBED] UIKit window observers installed");
}

// Frameworks subfolder of the LWJGL build JavaLauncher picked, empty when none was
// Returns a +1 CFString the caller releases (the original returned an
// autoreleased NSString; every caller here is local to this file).
static CFStringRef AMLWJGLNativeSubfolder(void) {
    const char *subfolder = getenv("AME_LWJGL_NATIVE_SUBFOLDER");
    return CFStringCreateWithCString(NULL,
        (subfolder != NULL && *subfolder) ? subfolder : "", kCFStringEncodingUTF8);
}

/*
 * SDL_SetMainReady must run before SDL initializes its application state.
 */
static void AMSDL3SetMainReady(void) {
    AMRunSyncOnMain(^{
        CFStringRef subfolder = AMLWJGLNativeSubfolder();
        CFStringRef paths[2] = {
            CFStringCreateWithFormat(NULL, NULL, CFSTR("@executable_path/Frameworks/%@/libSDL3.dylib"), subfolder),
            CFStringCreateWithFormat(NULL, NULL, CFSTR("@loader_path/Frameworks/%@/libSDL3.dylib"), subfolder),
        };
        CFRelease(subfolder);

        for (int i = 0; i < 2; i++) {
            void *handle = dlopen(msg_utf8((id)paths[i]), RTLD_NOW | RTLD_LOCAL);
            CFRelease(paths[i]);

            if (handle == NULL)
                continue;

            void (*setMainReady)(void) =
                (void (*)(void))dlsym(handle, "SDL_SetMainReady");

            if (setMainReady != NULL) {
                setMainReady();
                AMTrace("[SDL3] SDL_SetMainReady called");
                dlclose(handle);
                // the second path string is still owned here; the
                // original's autoreleased strings needed no cleanup
                if (i == 0) CFRelease(paths[1]);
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
                AMTrace("[SDL3] SDL_SetMainReady called");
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
    const char *gameDirC = getenv("GAME_DIR");
    // the original boxed getenv("GAME_DIR") with @(), which throws on
    // NULL; an unset GAME_DIR simply means no mods directory to scan
    if (gameDirC == NULL || *gameDirC == '\0') return NO;
    CFStringRef gameDir = CFStringCreateWithCString(NULL, gameDirC, kCFStringEncodingUTF8);

    id fm = cls_id("NSFileManager", "defaultManager");
    id dirs = cls_id("NSMutableArray", "array");
    msg_void_id(dirs, "addObject:",
        msg_id_id((id)gameDir, "stringByAppendingPathComponent:", (id)CFSTR("mods")));
    id versionsDir = msg_id_id((id)gameDir, "stringByAppendingPathComponent:", (id)CFSTR("versions"));
    id versions = ((id (*)(id, SEL, id, id *))objc_msgSend)(
        fm, sel_registerName("contentsOfDirectoryAtPath:error:"), versionsDir, NULL);
    unsigned long versionCount = msg_ulong(versions, "count");
    for (unsigned long i = 0; i < versionCount; i++) {
        id version = msg_id_ulong(versions, "objectAtIndex:", i);
        id versionDir = msg_id_id(versionsDir, "stringByAppendingPathComponent:", version);
        msg_void_id(dirs, "addObject:", versionDir);
        msg_void_id(dirs, "addObject:",
            msg_id_id(versionDir, "stringByAppendingPathComponent:", (id)CFSTR("mods")));
    }

    BOOL found = NO;
    unsigned long dirCount = msg_ulong(dirs, "count");
    for (unsigned long i = 0; i < dirCount && !found; i++) {
        id dir = msg_id_ulong(dirs, "objectAtIndex:", i);
        id files = ((id (*)(id, SEL, id, id *))objc_msgSend)(
            fm, sel_registerName("contentsOfDirectoryAtPath:error:"), dir, NULL);
        unsigned long fileCount = msg_ulong(files, "count");
        for (unsigned long j = 0; j < fileCount; j++) {
            id file = msg_id_ulong(files, "objectAtIndex:", j);
            if (msg_bool_id(msg_id(file, "lowercaseString"), "containsString:", (id)CFSTR("controlify"))) {
                found = YES;
                break;
            }
        }
    }
    CFRelease(gameDir);
    return found;
}

static void AMSDL3SetMainReadyForControlify(void) {
    AMRunSyncOnMain(^{
        CFStringRef subfolder = AMLWJGLNativeSubfolder();
        CFStringRef controlifyPath = CFStringCreateWithFormat(NULL, NULL,
            CFSTR("@executable_path/Frameworks/%@/libSDL3_controlify.dylib"), subfolder);
        CFRelease(subfolder);
        void *handle = dlopen(msg_utf8((id)controlifyPath), RTLD_NOW | RTLD_LOCAL);
        if (handle == NULL) {
            NSLog("[SDL3] no private SDL copy for Controlify (libSDL3_controlify.dylib), controller mods will not work");
            CFRelease(controlifyPath);
            return;
        }
        CFRelease(controlifyPath);

        void (*setMainReady)(void) = (void (*)(void))dlsym(handle, "SDL_SetMainReady");
        if (setMainReady != NULL) {
            setMainReady();
            AMTrace("[SDL3] SDL_SetMainReady called for the Controlify SDL copy");
        } else {
            NSLog("[SDL3] SDL_SetMainReady missing in the Controlify SDL copy");
        }
    });
}

void AmethystSDL3Prepare(void) {
    AMTrace("[SDL3 TRACE] nativePrepare BEGIN main=%d",
          msg_bool((id)objc_getClass("NSThread"), "isMainThread"));

    AMInstallUIKitObservers();
    AMRunSyncOnMain(^{
        // UIApplicationStateBackground == 2
        sAppBackground = msg_long(cls_id("UIApplication", "sharedApplication"), "applicationState") == 2;
    });
    AMSDL3SetMainReady();
    if (AMControlifyInstalled()) {
        AMSDL3SetMainReadyForControlify();
    } else {
        AMTrace("[SDL3] Controlify is not installed, the private SDL copy stays unloaded");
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
    CFStringRef frameworksFile = CFStringCreateWithFormat(NULL, NULL, CFSTR("Frameworks/%s"),
        ame_vulkan_library_file(sdlKind));
    id vulkanLib = msg_id_id(msg_id(cls_id("NSBundle", "mainBundle"), "bundlePath"),
                             "stringByAppendingPathComponent:", (id)frameworksFile);
    CFRelease(frameworksFile);

    if (msg_bool_id(cls_id("NSFileManager", "defaultManager"), "fileExistsAtPath:", vulkanLib)) {
        setenv("SDL_VULKAN_LIBRARY", msg_utf8(vulkanLib), 1);
        AMTrace("[SDL3] SDL_VULKAN_LIBRARY=%@", vulkanLib);
    } else {
        NSLog("[SDL3] %@ not found", msg_id(vulkanLib, "lastPathComponent"));
    }

    /*
     * SDL may not have created its UIWindow yet. This is intentionally
     * non-fatal; the UIKit notification handlers will catch it later.
     */
    dispatch_async(dispatch_get_main_queue(), ^{
        AMEmbedSDLViewOnMain();
    });

    AMTrace("[SDL3 TRACE] nativePrepare END");
}

void AmethystSDL3Loaded(void) {
    AMTrace("[SDL3 TRACE] nativeLoaded main=%d",
          msg_bool((id)objc_getClass("NSThread"), "isMainThread"));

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
        id input = msg_id(msg_id((id)objc_getClass("GCKeyboard"), "coalescedKeyboard"), "keyboardInput");
        if (input != nil && msg_id(input, "keyChangedHandler") != nil) {
            msg_void_id(input, "setKeyChangedHandler:", nil);
            NSLog("[SDL3] removed SDL's own GCKeyboard handler, Amethyst sends the keys");
        }
    });
}

static void AMInstallSDLNativeKeyboardBlock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        AMAddObserver(GCKeyboardDidConnectNotification, nil, ^(id note) {
            (void)note;
            // SDL's own observer sets its handler first, this runs after it
            AMDisableSDLNativeKeyboard();
        });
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

void AmethystSDL3ForwardText(id text) {
    if (!sSDLInputActive || sSDLInputVM == NULL || sSDLTextMethod == NULL || msg_ulong(text, "length") == 0) return;

    JNIEnv *env = NULL;
    jint status = (*sSDLInputVM)->GetEnv(sSDLInputVM, (void **)&env, JNI_VERSION_1_6);
    if (status == JNI_EDETACHED) {
        if ((*sSDLInputVM)->AttachCurrentThreadAsDaemon(sSDLInputVM, (JNIEnv **)&env, NULL) != JNI_OK) return;
    } else if (status != JNI_OK || env == NULL) {
        return;
    }

    unsigned long length = msg_ulong(text, "length");
    jchar *chars = malloc(length * sizeof(jchar));
    if (chars == NULL) return;
    // -[NSString getCharacters:range:] with NSRange{0, length}
    struct { unsigned long location; unsigned long length; } range = {0, length};
    ((void (*)(id, SEL, jchar *, typeof(range)))objc_msgSend)(
        text, sel_registerName("getCharacters:range:"), chars, range);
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
    (void)context;
    (void)name;
    AmethystSDL3ForwardInput(AM_SDL_INPUT_TOUCH_HINT, !oldValue && value && strcmp(value, "0") == 0, 0, 0, 0, 0, 0);
}

JNIEXPORT jlong JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeMouseTouchCallback(JNIEnv *env, jclass clazz) {
    (void)env;
    (void)clazz;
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
        NSLog("[SDL3] SDL3Bridge.onText not found, whole-text paste disabled");
    }
    if (sSDLInputMethod == NULL) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        NSLog("[SDL3] SDL3Bridge.onInput not found, input bridge disabled");
        return;
    }
    sSDLInputActive = true;
    AMInstallSDLNativeKeyboardBlock();
    NSLog("[SDL3] input bridge active");
}

// defined in input_bridge_v3.c: sets isGrabbing and refreshes controls / virtual mouse
JNIEXPORT void JNICALL
Java_org_lwjgl_glfw_CallbackBridge_nativeSetGrabbing(JNIEnv *env, jclass clazz,
                                                     jboolean grabbing, jfloat xset, jfloat yset);

JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeSetGrabbing(JNIEnv *env, jclass clazz, jboolean grabbing) {
    AMTrace("[SDL3 TRACE] setGrabbing %d", (int)grabbing);
    Java_org_lwjgl_glfw_CallbackBridge_nativeSetGrabbing(env, clazz, grabbing, 0.0f, 0.0f);
}

extern volatile bool AMControllerPassthrough;

JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3Bridge_nativeSetControllerPassthrough(JNIEnv *env, jclass clazz, jboolean passthrough) {
    (void)env;
    (void)clazz;
    AMControllerPassthrough = passthrough;
    AMTrace("[SDL3] controller passthrough %d", (int)passthrough);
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

    if (msg_bool((id)objc_getClass("NSThread"), "isMainThread")) {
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
        NSLog("[SDL3] main thread call to %p did not finish in %ds, giving up on it",
              (void *)(uintptr_t)functionAddress, AM_MAIN_CALL_TIMEOUT_SECONDS);
        // the block may still signal it later; leaking beats freeing
        // it under the block (ARC's block capture retained it here)
        return 0;
    }
    dispatch_release(done); // ARC released it at scope exit in the original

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
    id host = cls_id("SurfaceViewController", "surface");
    return gSDLInstalled && gSDLView != nil && host != nil && msg_id(gSDLView, "superview") == host;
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
