#import <Foundation/Foundation.h>
#import "SurfaceViewController.h"

#include <dlfcn.h>
#include <stdatomic.h>
#include "environ.h"
#include "utils.h"

#include "bridge_tbl.h"
#include "osm_bridge.h"
#include "osmesa_internal.h"

static osmesa_library handle;

void dlsym_OSMesa() {
    // the OSMesa entry points always come from libOSMesa, even when the app renders with a Vulkan
    // driver and only the game's GL request is served by zink
    const char *name = getenv("AME_RENDERER");
    const char *fromZink = getenv("AME_GL_FROM_ZINK");
    if (name == NULL || *name == '\0' || (fromZink != NULL && *fromZink == '1')) {
        name = "libOSMesa.8.dylib";
    }
    void* dl_handle = dlopen([NSString stringWithFormat:@"@rpath/%s", name].UTF8String, RTLD_GLOBAL);
    if (!dl_handle) {
        NSLog(@"[ZinkBridge] could not load @rpath/%s: %s", name, dlerror());
        return;
    }
    NSLog(@"[ZinkBridge] OSMesa entry points from @rpath/%s", name);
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
        if (table[i].ptr == NULL) NSLog(@"[ZinkBridge] %s has no %s", name, table[i].name);
    }
}

bool osm_init() {
    dlsym_OSMesa();
    if (!handle.OSMesaCreateContext || !handle.OSMesaMakeCurrent || !handle.OSMesaDestroyContext
        || !handle.OSMesaPixelStore || !handle.glGetString || !handle.glFinish) {
        NSLog(@"[ZinkBridge] OSMesa is not usable, refusing to create a context");
        return false;
    }
    return true;
}

osm_render_window_t* osm_init_context(osm_render_window_t* share) {
    if (!handle.OSMesaCreateContext) {
        NSLog(@"[ZinkBridge] OSMesaCreateContext is null, no context can be made");
        return NULL;
    }
    osm_render_window_t* render_window = calloc(1, sizeof(osm_render_window_t));
    OSMesaContext context = handle.OSMesaCreateContext(GL_RGBA, share ? share->context : NULL);
    if(!context) {
        NSLog(@"OSMBridge: FAILED to create context");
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

void osm_swap_buffers() {
    pojavWaitForAppForeground();
    if (!currentBundle) return;
    osm_apply_current_ll();
    if (atomic_exchange(&osm_frame_pending, true)) return;
    handle.glFinish(); // this will force osmesa to write the last rendered image into the buffer
    osm_render_window_t bundle = currentBundle->osm;
    dispatch_async(dispatch_get_main_queue(), ^{
    // size comes from the bundle, windowWidth can already be a different value by now
    CGDataProviderRef bitmapProvider = CGDataProviderCreateWithData(NULL, bundle.buffer, bundle.width * bundle.height * 4, NULL);
    CGImageRef bitmap = CGImageCreate(bundle.width, bundle.height, 8, 32, 4 * bundle.width, bundle.color_space, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrderDefault, bitmapProvider, NULL, FALSE, kCGRenderingIntentDefault);
    SurfaceViewController.surface.layer.contents = (__bridge id)bitmap;
    CGImageRelease(bitmap);
    CGDataProviderRelease(bitmapProvider);
    atomic_store(&osm_frame_pending, false);
    });
}

void osm_swap_interval(int swapInterval) {
    // Nothing to do here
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
