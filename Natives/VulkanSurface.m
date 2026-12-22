#import "VulkanSurface.h"
#import "LauncherPreferences.h"
#import "SurfaceViewController.h"
#import <QuartzCore/CAMetalLayer.h>
#import <os/lock.h>
#import <stdatomic.h>
#import "jni.h"
#import "utils.h"
#import "sdl3_hook.h"
#include <dlfcn.h>
#import "external/mesa/vulkan/vulkan_core.h"
#import "external/mesa/vulkan/vulkan_metal.h"

typedef struct {
    uintptr_t window;
    RenderSurfaceGeometry geometry;
} SurfaceSnapshot;

static atomic_bool sAllowed, sEnabled;
static os_unfair_lock sSnapshotLock = OS_UNFAIR_LOCK_INIT;
static SurfaceSnapshot sSnapshot;
// The remaining state is owned by the UIKit main thread.
static uintptr_t sWindow;
static uint64_t sGeneration;
@interface AMVulkanDrawableView : UIView
@end

@implementation AMVulkanDrawableView
+ (Class)layerClass { return CAMetalLayer.class; }
@end

static AMVulkanDrawableView *sDrawableView;
static __weak UIWindow *sSDLWindow;
static BOOL sHasGeometry;
static BOOL sHighDensity;
// The Metal performance HUD only sticks when developerHUDProperties is
// (re)set after the layer has a device. MoltenVK assigns the device when
// it creates the swapchain, which is after this file first sizes the
// layer, so remember whether the HUD was applied with a device present
// and retry until it was. Setting the properties before the device
// arrives leaves them non-nil but no HUD on screen (iPad mini log,
// 26.3 Fabric Vulkan: HUD enabled, layer CALayer on the Zink host view,
// nothing shown).
static BOOL sHUDAppliedWithDevice;
static BOOL sHUDRetryScheduled;
static int sHUDRetryCount;
static BOOL sHUDApplyScheduled;
static CGSize sHUDAppliedDrawableSize;

void AMConfigureVulkanSurface(BOOL enabled) {
    atomic_store_explicit(&sAllowed, enabled, memory_order_release);
}

BOOL AMUsesVulkanSurfaceGeometry(void) {
    return atomic_load_explicit(&sEnabled, memory_order_acquire);
}

BOOL AMReadVulkanGeometry(RenderSurfaceGeometry *geometry) {
    if (!AMUsesVulkanSurfaceGeometry()) return NO;
    os_unfair_lock_lock(&sSnapshotLock);
    *geometry = sSnapshot.geometry;
    os_unfair_lock_unlock(&sSnapshotLock);
    return geometry->pixelWidth != 0;
}

void AMUpdateVulkanSurfaceGeometry(UIView *host) {
    if (!AMUsesVulkanSurfaceGeometry() || !sWindow || !host.window) return;

    UIScreen *screen = host.window.screen;
#if TARGET_OS_VISION
    CGFloat nativeScale = screen.scale;
#else
    CGFloat nativeScale = screen.nativeScale;
#endif
    RenderSurfaceGeometry state;
    double resolution = getPrefFloat(@"video.resolution");
    if (!AMCalculateRenderGeometry(host.bounds.size.width, host.bounds.size.height, screen.scale,
                                   nativeScale, resolution / 100.0,
                                   sHighDensity, sGeneration, &state)) return;

    // A temporary zero-size host layout must not zero the Metal layer. Keep the
    // same view and last valid drawable until UIKit provides a usable layout.
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!sDrawableView) {
        sDrawableView = [[AMVulkanDrawableView alloc] initWithFrame:host.bounds];
        sDrawableView.userInteractionEnabled = NO;
        sDrawableView.opaque = YES;
        sDrawableView.layer.magnificationFilter = host.layer.magnificationFilter;
        sDrawableView.layer.minificationFilter = host.layer.minificationFilter;
        sHUDAppliedWithDevice = NO;
        sHUDAppliedDrawableSize = CGSizeZero;
        sHUDRetryCount = 0;
        state.surfaceGeneration = ++sGeneration;
    }
    UIView *view = sDrawableView;
    if (view.superview != host) [host insertSubview:view atIndex:0];
    if (!CGRectEqualToRect(view.frame, host.bounds)) view.frame = host.bounds;
    CAMetalLayer *layer = (CAMetalLayer *)view.layer;
    CGSize drawable = CGSizeMake(state.pixelWidth, state.pixelHeight);
    if (view.contentScaleFactor != state.layerScale) view.contentScaleFactor = state.layerScale;
    if (layer.contentsScale != state.layerScale) layer.contentsScale = state.layerScale;
    if (!CGSizeEqualToSize(layer.drawableSize, drawable)) layer.drawableSize = drawable;
    // Decide the HUD work here, but do it after the transaction
    // commits (below). Test build 104 set developerHUDProperties to
    // nil and back to the dictionary inside this CATransaction; the
    // log proved the code ran with a device present, yet no HUD
    // appeared on the friend's iPad mini. CoreAnimation can coalesce
    // nil -> same dictionary within one transaction into no change at
    // all, so the HUD is never (re)created. Apply it in separate
    // runloop turns instead, and re-apply if the drawable size
    // changes or the properties were cleared underneath us.
    BOOL hudEnabled = NO;
    BOOL hudNeedsApply = NO;
    if (@available(iOS 16.0, tvOS 16.0, *)) {
        hudEnabled = getPrefBool(@"video.performance_hud");
        if (!hudEnabled) {
            // Explicit disabled mode plus MTL_HUD_ENABLED=0 keeps
            // the HUD off this layer even if it was enabled app-wide
            // earlier in this process.
            if (![layer.developerHUDProperties[@"mode"] isEqualToString:@"disabled"])
                layer.developerHUDProperties = @{@"mode": @"disabled",
                                                 @"MTL_HUD_ENABLED": @"0"};
            sHUDAppliedWithDevice = NO;
            sHUDAppliedDrawableSize = CGSizeZero;
            sHUDRetryCount = 0;
        } else if (layer.device) {
            hudNeedsApply = !sHUDAppliedWithDevice ||
                !CGSizeEqualToSize(sHUDAppliedDrawableSize, drawable) ||
                ![layer.developerHUDProperties[@"mode"] isEqualToString:@"main"];
        } else {
            if (![layer.developerHUDProperties[@"mode"] isEqualToString:@"main"])
                layer.developerHUDProperties = @{@"mode": @"main",
                                                 @"MTL_HUD_ENABLED": @"1"};
            // No layout pass is guaranteed after the swapchain assigns
            // the device, so keep retrying for a few seconds.
            if (!sHUDRetryScheduled && sHUDRetryCount < 20) {
                sHUDRetryScheduled = YES;
                sHUDRetryCount++;
                UIView *retryHost = host;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    sHUDRetryScheduled = NO;
                    AMUpdateVulkanSurfaceGeometry(retryHost);
                });
            }
        }
    }
    [CATransaction commit];

    if (@available(iOS 16.0, tvOS 16.0, *)) {
        if (hudEnabled && hudNeedsApply && !sHUDApplyScheduled) {
            sHUDApplyScheduled = YES;
            CAMetalLayer *hudLayer = layer;
            CGSize hudDrawable = drawable;
            dispatch_async(dispatch_get_main_queue(), ^{
                // Clear first, in its own transaction, then set the
                // properties on the next turn so the system sees a
                // real change and creates the HUD on the presenting
                // layer.
                hudLayer.developerHUDProperties = nil;
                dispatch_async(dispatch_get_main_queue(), ^{
                    sHUDApplyScheduled = NO;
                    if (!getPrefBool(@"video.performance_hud")) {
                        // Toggled off between the clear above and this
                        // turn: leaving the properties nil would let
                        // an app-wide enablement show the HUD again,
                        // so say disabled explicitly.
                        hudLayer.developerHUDProperties = @{@"mode": @"disabled",
                                                            @"MTL_HUD_ENABLED": @"0"};
                        return;
                    }
                    // "main": this drawable layer is the one
                    // MoltenVK presents on, so its present interval
                    // must drive the HUD metrics even if another
                    // Metal layer was created first.
                    hudLayer.developerHUDProperties = @{@"mode": @"main",
                                                        @"MTL_HUD_ENABLED": @"1"};
                    sHUDAppliedWithDevice = hudLayer.device != nil;
                    sHUDAppliedDrawableSize = hudDrawable;
                    sHUDRetryCount = 0;
                    NSLog(@"[Vulkan] performance HUD applied device=%@ drawable=%.0fx%.0f properties=%@",
                          hudLayer.device ? hudLayer.device.name : @"(nil)",
                          hudDrawable.width, hudDrawable.height,
                          hudLayer.developerHUDProperties);
                });
            });
        }
    }

    windowWidth = state.pixelWidth;
    windowHeight = state.pixelHeight;
    os_unfair_lock_lock(&sSnapshotLock);
    sSnapshot = (SurfaceSnapshot){sWindow, state};
    os_unfair_lock_unlock(&sSnapshotLock);

    sHasGeometry = YES;
}

static void AMOnMain(void (^work)(void)) {
    if (NSThread.isMainThread) work();
    else dispatch_sync(dispatch_get_main_queue(), work);
}

JNIEXPORT jboolean JNICALL Java_org_lwjgl_sdl_SDL3Bridge_nativeBindVulkanWindow(
    JNIEnv *env, jclass cls, jlong window, jlong uiWindow, jboolean highDensity, jlong resolver) {
    if (!atomic_load_explicit(&sAllowed, memory_order_acquire) || !window || !uiWindow) return JNI_FALSE;
    Dl_info symbol;
    if (!resolver || !dladdr((void *)(uintptr_t)resolver, &symbol) || !symbol.dli_fname) return JNI_FALSE;
    const char *name = strrchr(symbol.dli_fname, '/');
    name = name ? name + 1 : symbol.dli_fname;
    if (strcmp(name, "libMoltenVK.dylib") != 0) {
        NSLog(@"[Vulkan WSI] old path: SDL resolver owner is %s", name);
        return JNI_FALSE;
    }

    __block BOOL bound = NO;
    AMOnMain(^{
        UIView *host = [SurfaceViewController surface];
        if (!host.window || (sWindow && sWindow != (uintptr_t)window)) return;
        [host.superview layoutIfNeeded];
        CGSize size = host.bounds.size;
        if (size.width < 1 || size.height < 1) return;
        if (!sWindow) {
            AmethystSDL3DetachEmbeddedView();
            sWindow = (uintptr_t)window;
            ++sGeneration;
        }
        sHighDensity = highDensity;
        sSDLWindow = (__bridge UIWindow *)(void *)(uintptr_t)uiWindow;
        if (sSDLWindow != host.window) {
            sSDLWindow.windowLevel = UIWindowLevelNormal - 1;
            sSDLWindow.userInteractionEnabled = NO;
        }
        atomic_store_explicit(&sEnabled, true, memory_order_release);
        AMUpdateVulkanSurfaceGeometry(host);
        bound = sHasGeometry;
        if (!bound) AMClearVulkanWindow((uintptr_t)window);
    });
    return bound ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_lwjgl_sdl_SDL3Bridge_nativeShowVulkanWindow(
    JNIEnv *env, jclass cls, jlong fn, jlong window) {
    __block bool result;
    AMOnMain(^{
        UIWindow *host = [SurfaceViewController surface].window;
        bool (*show)(void *) = (void *)(uintptr_t)fn;
        result = show((void *)(uintptr_t)window);
        if (host && sSDLWindow.isKeyWindow) [host makeKeyWindow];
    });
    return result;
}

void AMClearVulkanWindow(uintptr_t window) {
    AMOnMain(^{
        if (sWindow != window) return;
        sWindow = 0;
        atomic_store_explicit(&sEnabled, false, memory_order_release);
        sSDLWindow = nil;
        [sDrawableView removeFromSuperview];
        sDrawableView = nil;
        sHUDAppliedWithDevice = NO;
        sHUDAppliedDrawableSize = CGSizeZero;
        sHUDRetryCount = 0;
        sHasGeometry = NO;
        os_unfair_lock_lock(&sSnapshotLock);
        sSnapshot = (SurfaceSnapshot){0};
        os_unfair_lock_unlock(&sSnapshotLock);
    });
}

JNIEXPORT jlong JNICALL Java_org_lwjgl_sdl_SDL3Bridge_nativeVulkanSize(
    JNIEnv *env, jclass cls, jlong window, jboolean pixels) {
    os_unfair_lock_lock(&sSnapshotLock);
    SurfaceSnapshot snapshot = sSnapshot;
    os_unfair_lock_unlock(&sSnapshotLock);
    if (snapshot.window != (uintptr_t)window || !snapshot.geometry.pixelWidth) return 0;
    RenderSurfaceGeometry g = snapshot.geometry;
    uint32_t w = pixels ? g.pixelWidth : (uint32_t)g.logicalWidth;
    uint32_t h = pixels ? g.pixelHeight : (uint32_t)g.logicalHeight;
    return (jlong)(((uint64_t)w << 32) | h);
}

JNIEXPORT jint JNICALL Java_org_lwjgl_sdl_SDLVulkan_nativeCreateHostSurface(
    JNIEnv *env, jclass cls, jlong getProcAddr, jlong instance, jlong allocator, jlong surface) {
    __block VkResult result = VK_ERROR_INITIALIZATION_FAILED;
    AMOnMain(^{
        UIView *view = [SurfaceViewController surface];
        AMUpdateVulkanSurfaceGeometry(view);
        if (!view.window || sDrawableView.superview != view || !sHasGeometry) return;
        PFN_vkGetInstanceProcAddr resolve = (PFN_vkGetInstanceProcAddr)(uintptr_t)getProcAddr;
        if (!resolve) return;
        VkInstance vkInstance = (VkInstance)(uintptr_t)instance;
        PFN_vkCreateMetalSurfaceEXT create =
            (PFN_vkCreateMetalSurfaceEXT)resolve(vkInstance, "vkCreateMetalSurfaceEXT");
        if (!create) {
            result = VK_ERROR_EXTENSION_NOT_PRESENT;
            return;
        }
        VkMetalSurfaceCreateInfoEXT info = {
            .sType = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT,
            .pLayer = (CAMetalLayer *)sDrawableView.layer
        };
        result = create(vkInstance, &info, (const void *)(uintptr_t)allocator,
                        (VkSurfaceKHR *)(uintptr_t)surface);
        if (result == VK_SUCCESS) {
            ++sGeneration;
            AMUpdateVulkanSurfaceGeometry(view);
        }
    });
    return result;
}

JNIEXPORT void JNICALL Java_org_lwjgl_sdl_SDL3Bridge_nativeClearVulkanWindow(
    JNIEnv *env, jclass cls, jlong window) {
    AMClearVulkanWindow((uintptr_t)window);
}
