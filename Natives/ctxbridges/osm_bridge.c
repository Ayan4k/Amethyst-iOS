// osm_bridge.c — pure-C replacement for osm_bridge.m (no Objective-C).
// ObjC in the original: NSLog (utils.h -> customNSLog), an NSString
// dlopen path, SurfaceViewController.surface.layer.contents set from
// a dispatch block. Here: CFString-wrapped customNSLog (toll-free
// bridged, identical format handling), asprintf, the objc runtime
// C API for the layer, and dispatch_async_f with a heap context
// instead of a block (the original block captured the bundle struct
// by copy and retained nothing; the context struct is the same copy).
// Log strings and exported symbols unchanged. osmesa_internal.h was
// included by the .m but nothing from it is used, so it is dropped.

#include <dlfcn.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dispatch/dispatch.h>
#include <objc/message.h>
#include <objc/objc.h>
#include <objc/runtime.h>

#include "bridge_tbl.h"
#include "osm_bridge.h"

// utils.h / environ.h are Objective-C headers; declare only what this
// file uses, with the exact types those headers declare.
void customNSLog(const char *file, int lineNumber, const char *functionName,
                 CFStringRef format, ...);
void pojavWaitForAppForeground(void);
extern int windowWidth, windowHeight;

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

static osmesa_library handle;

void dlsym_OSMesa() {
    // the OSMesa entry points always come from libOSMesa, even when the app renders with a Vulkan
    // driver and only the game's GL request is served by zink
    const char *name = getenv("AME_RENDERER");
    const char *fromZink = getenv("AME_GL_FROM_ZINK");
    if (name == NULL || *name == '\0' || (fromZink != NULL && *fromZink == '1')) {
        name = "libOSMesa.8.dylib";
    }
    char *path = NULL;
    asprintf(&path, "@rpath/%s", name);
    void* dl_handle = path ? dlopen(path, RTLD_GLOBAL) : NULL;
    free(path);
    if (!dl_handle) {
        NSLog("[ZinkBridge] could not load @rpath/%s: %s", name, dlerror());
        return;
    }
    NSLog("[ZinkBridge] OSMesa entry points from @rpath/%s", name);
    handle.OSMesaMakeCurrent = dlsym(dl_handle,"OSMesaMakeCurrent");
    handle.OSMesaGetCurrentContext = dlsym(dl_handle,"OSMesaGetCurrentContext");
    handle.OSMesaCreateContext = dlsym(dl_handle, "OSMesaCreateContext");
    handle.OSMesaDestroyContext = dlsym(dl_handle, "OSMesaDestroyContext");
    handle.OSMesaPixelStore = dlsym(dl_handle,"OSMesaPixelStore");
    handle.glGetString = dlsym(dl_handle,"glGetString");
    handle.glClearColor = dlsym(dl_handle, "glClearColor");
    handle.glClear = dlsym(dl_handle,"glClear");
    handle.glFinish = dlsym(dl_handle,"glFinish");

    // name the missing entry points instead of letting a null function pointer segfault later
    struct { const char *name; void *ptr; } table[] = {
        {"OSMesaMakeCurrent", (void *)handle.OSMesaMakeCurrent},
        {"OSMesaGetCurrentContext", (void *)handle.OSMesaGetCurrentContext},
        {"OSMesaCreateContext", (void *)handle.OSMesaCreateContext},
        {"OSMesaDestroyContext", (void *)handle.OSMesaDestroyContext},
        {"OSMesaPixelStore", (void *)handle.OSMesaPixelStore},
        {"glGetString", (void *)handle.glGetString},
        {"glClearColor", (void *)handle.glClearColor},
        {"glClear", (void *)handle.glClear},
        {"glFinish", (void *)handle.glFinish},
    };
    for (size_t i = 0; i < sizeof(table) / sizeof(table[0]); i++) {
        if (table[i].ptr == NULL) NSLog("[ZinkBridge] %s has no %s", name, table[i].name);
    }
}

bool osm_init() {
    dlsym_OSMesa();
    if (!handle.OSMesaCreateContext || !handle.OSMesaMakeCurrent || !handle.OSMesaDestroyContext
        || !handle.OSMesaPixelStore || !handle.glGetString || !handle.glFinish) {
        NSLog("[ZinkBridge] OSMesa is not usable, refusing to create a context");
        return false;
    }
    return true;
}

osm_render_window_t* osm_init_context(osm_render_window_t* share) {
    if (!handle.OSMesaCreateContext) {
        NSLog("[ZinkBridge] OSMesaCreateContext is null, no context can be made");
        return NULL;
    }
    osm_render_window_t* render_window = calloc(1, sizeof(osm_render_window_t));
    OSMesaContext context = handle.OSMesaCreateContext(GL_RGBA, share ? share->context : NULL);
    if(!context) {
        NSLog("OSMBridge: FAILED to create context");
        free(render_window);
        return NULL;
    }
    render_window->context = context;
    return render_window;
}

// OSMesa keeps the current context per thread, so a thread that has never applied this bundle has to
// go through OSMesaMakeCurrent once even when the buffer size has not changed since the last thread.
static __thread basic_render_window_t *tlsAppliedBundle;

bool osm_thread_has_current(osm_render_window_t *bundle) {
    return bundle != NULL && tlsAppliedBundle == (basic_render_window_t *)bundle;
}

void osm_apply_current_ll() {
    bool sizeChanged = currentBundle->osm.width != windowWidth || currentBundle->osm.height != windowHeight;
    if (!sizeChanged && tlsAppliedBundle == currentBundle) {
        return;
    }

    if (sizeChanged) {
        currentBundle->osm.width = windowWidth;
        currentBundle->osm.height = windowHeight;
        currentBundle->osm.buffer = reallocf(currentBundle->osm.buffer, windowWidth * windowHeight * 4);
    }

    handle.OSMesaMakeCurrent(currentBundle->osm.context, currentBundle->osm.buffer, GL_UNSIGNED_BYTE, currentBundle->osm.width, currentBundle->osm.height);
    handle.OSMesaPixelStore(OSMESA_ROW_LENGTH, currentBundle->osm.width);
    handle.OSMesaPixelStore(OSMESA_Y_UP, 0);
    tlsAppliedBundle = currentBundle;
}

// drop the current context for the calling thread only. the shared bundle, its context and its
// frame buffer belong to the process, so a thread that stops drawing must not free them for the
// threads that are still drawing on the same context
void osm_unbind_thread(void) {
    if (!handle.OSMesaMakeCurrent) return;
    tlsAppliedBundle = NULL;
    handle.OSMesaMakeCurrent(NULL, NULL, 0, 0, 0);
}

void osm_make_current(osm_render_window_t* bundle) {
    if(!bundle) {
        if (!currentBundle) return;
        free(currentBundle->osm.buffer);
        CGColorSpaceRelease(currentBundle->osm.color_space);
        currentBundle->osm.buffer = NULL;
        currentBundle->osm.color_space = NULL;
        currentBundle->osm.width = currentBundle->osm.height = 0;
        currentBundle = NULL;
        tlsAppliedBundle = NULL;
        //technically this does nothing as its not possible to unbind a context in OSMesa
        handle.OSMesaMakeCurrent(NULL, NULL, 0, 0, 0);
        return;
    }

    currentBundle = (basic_render_window_t *)bundle;
    if (!currentBundle->osm.color_space) currentBundle->osm.color_space = CGColorSpaceCreateDeviceRGB();
    osm_apply_current_ll();
}

// set while a frame is queued for the main thread, the next swap is dropped instead of stacking up blocks
static _Atomic bool osm_frame_pending;

struct osm_frame_context {
    osm_render_window_t bundle;
};

static void osm_present_frame(void *context) {
    struct osm_frame_context *frame = context;
    osm_render_window_t bundle = frame->bundle;
    free(frame);
    // size comes from the bundle, windowWidth can already be a different value by now
    CGDataProviderRef bitmapProvider = CGDataProviderCreateWithData(NULL, bundle.buffer, bundle.width * bundle.height * 4, NULL);
    CGImageRef bitmap = CGImageCreate(bundle.width, bundle.height, 8, 32, 4 * bundle.width, bundle.color_space, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrderDefault, bitmapProvider, NULL, false, kCGRenderingIntentDefault);
    // layer.contents = (__bridge id)bitmap; setContents: retains the
    // image, the releases below balance the creates, as in the .m.
    ((void (*)(id, SEL, id))objc_msgSend)(ame_surface_layer(),
                                          sel_registerName("setContents:"),
                                          (id)bitmap);
    CGImageRelease(bitmap);
    CGDataProviderRelease(bitmapProvider);
    atomic_store(&osm_frame_pending, false);
}

void osm_swap_buffers() {
    pojavWaitForAppForeground();
    if (!currentBundle) return;
    osm_apply_current_ll();
    if (atomic_exchange(&osm_frame_pending, true)) return;
    handle.glFinish(); // this will force osmesa to write the last rendered image into the buffer
    struct osm_frame_context *frame = malloc(sizeof(*frame));
    if (!frame) {
        atomic_store(&osm_frame_pending, false);
        return;
    }
    frame->bundle = currentBundle->osm;
    dispatch_async_f(dispatch_get_main_queue(), frame, osm_present_frame);
}

void osm_swap_interval(int swapInterval) {
    // Nothing to do here
    (void)swapInterval;
}

void osm_terminate() {
    // Nothing to do here
}

// frees a context made by osm_init_context, the sdl3 path is the only caller that tears one down
void osm_destroy_context(osm_render_window_t *bundle) {
    if (!bundle) return;

    if (currentBundle == (basic_render_window_t *)bundle) {
        osm_make_current(NULL); // frees the buffer and the color space, clears currentBundle
        bundle->buffer = NULL;
        bundle->color_space = NULL;
    }
    if (bundle->context) handle.OSMesaDestroyContext(bundle->context);
    if (bundle->buffer) free(bundle->buffer);
    if (bundle->color_space) CGColorSpaceRelease(bundle->color_space);
    free(bundle);
}

void set_osm_bridge_tbl() {
    br_init = osm_init;
    br_init_context = (br_init_context_t) osm_init_context;
    br_make_current = (br_make_current_t) osm_make_current;
    br_swap_buffers = osm_swap_buffers;
    br_swap_interval = osm_swap_interval;
    br_terminate = osm_terminate;
}
