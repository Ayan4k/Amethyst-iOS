// vk_bridge.c — pure-C replacement for vk_bridge.m (no Objective-C).
// ObjC in the original: NSLog (utils.h -> customNSLog),
// SurfaceViewController.surface.layer, CAMetalLayer class check,
// UIWindow.mainWindow.rootViewController + updateSavedResolution,
// and two dispatch blocks. Here: CFString-wrapped customNSLog
// (toll-free bridged, identical format handling, %@ still receives
// the Class object), the objc runtime C API, dispatch_async_f /
// dispatch_once_f instead of blocks. ios_uikit_bridge.h was imported
// by the .m but nothing from it is used, so it is dropped.
// Log strings and exported symbols unchanged.

#include "vk_bridge.h"

#include <stdatomic.h>
#include <stdlib.h>

#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <objc/message.h>
#include <objc/objc.h>
#include <objc/runtime.h>

// utils.h is an Objective-C header; declare only what this file uses.
void customNSLog(const char *file, int lineNumber, const char *functionName,
                 CFStringRef format, ...);

#define NSLog(fmt, ...)                                                        \
    do {                                                                       \
        CFStringRef _ameFmt =                                                  \
            CFStringCreateWithCString(NULL, fmt, kCFStringEncodingUTF8);       \
        customNSLog(__FILE__, __LINE__, __PRETTY_FUNCTION__, _ameFmt,           \
                    ##__VA_ARGS__);                                            \
        CFRelease(_ameFmt);                                                    \
    } while (0)

// SurfaceViewController.surface.layer, via the runtime (+surface is
// @objc on the Swift class, -layer is UIView's; nil in, nil out).
static id ame_surface_layer(void) {
    Class cls = objc_getClass("SurfaceViewController");
    id surface = ((id (*)(id, SEL))objc_msgSend)((id)cls,
                                                 sel_registerName("surface"));
    return ((id (*)(id, SEL))objc_msgSend)(surface, sel_registerName("layer"));
}

static _Atomic bool vulkanNative;

bool AMVulkanNativeActive(void) {
    return atomic_load_explicit(&vulkanNative, memory_order_acquire);
}

static void ame_sync_geometry_on_main(void *context) {
    dispatch_semaphore_t done = context;
    // UIWindow.mainWindow is the @objc class property in
    // UIKit+hook.swift; rootViewController is UIKit's.
    id window = ((id (*)(id, SEL))objc_msgSend)(
        (id)objc_getClass("UIWindow"), sel_registerName("mainWindow"));
    id vc = ((id (*)(id, SEL))objc_msgSend)(
        window, sel_registerName("rootViewController"));
    if (((BOOL (*)(id, SEL, Class))objc_msgSend)(
            vc, sel_registerName("isKindOfClass:"),
            objc_getClass("SurfaceViewController"))) {
        ((void (*)(id, SEL))objc_msgSend)(
            vc, sel_registerName("updateSavedResolution"));
    }
    dispatch_semaphore_signal(done);
    // balances the retain in syncGeometry; the block in the .m
    // retained the semaphore the same way
    dispatch_release(done);
}

// resolution handling differs once the game renders through Vulkan, redo it on the main thread
static void syncGeometry(void) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_retain(done);
    dispatch_async_f(dispatch_get_main_queue(), done,
                     ame_sync_geometry_on_main);
    // never wedge the render thread if the main thread is busy
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    dispatch_release(done);
}

void *AMVulkanSurfaceLayer(void) {
    id layer = ame_surface_layer();
    if (!((BOOL (*)(id, SEL, Class))objc_msgSend)(
            layer, sel_registerName("isKindOfClass:"),
            objc_getClass("CAMetalLayer"))) {
        // layer.class, still passed as the %@ object argument
        id layerClass = ((id (*)(id, SEL))objc_msgSend)(
            layer, sel_registerName("class"));
        NSLog("[VulkanBridge] surface layer is %@, vkCreateMetalSurfaceEXT needs a CAMetalLayer", layerClass);
    }
    if (!atomic_exchange_explicit(&vulkanNative, true, memory_order_acq_rel)) {
        NSLog("[VulkanBridge] game renders through Vulkan, syncing drawable size");
        syncGeometry();
    }
    return (void *)layer;
}

static void ame_log_gl_fallback(void *context) {
    (void)context;
    NSLog("[VulkanBridge] game asked for an OpenGL context, falling back to ANGLE");
}

void AMVulkanNoteGLFallback(void) {
    static dispatch_once_t once;
    dispatch_once_f(&once, NULL, ame_log_gl_fallback);
}
