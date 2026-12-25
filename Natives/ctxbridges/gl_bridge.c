// gl_bridge.c — pure-C replacement for gl_bridge.m (no Objective-C).
// The only ObjC the original touched was NSLog/NSDebugLog (utils.h
// redefines NSLog to customNSLog), an NSString format for the dlopen
// path, and SurfaceViewController.surface.layer (CALayer bounds /
// drawableSize / contentsScale). Those go through CoreFoundation
// (CFString is toll-free bridged to NSString, so customNSLog's
// initWithFormat:arguments: sees the identical format string) and
// the objc runtime C API. Log strings and exported symbols unchanged.

#include <assert.h>
#include <dlfcn.h>
#include <limits.h>
#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <objc/message.h>
#include <objc/objc.h>
#include <objc/runtime.h>

#include "bridge_tbl.h"
#include "gl_bridge.h"
#include "renderer_info.h"

// utils.h / environ.h are Objective-C headers; declare only what this
// file uses, with the exact types those headers declare.
void customNSLog(const char *file, int lineNumber, const char *functionName,
                 CFStringRef format, ...);
extern BOOL debugLogEnabled;
void pojavWaitForAppForeground(void);

// Same expansion utils.h gave the .m: NSLog -> customNSLog with
// __FILE__/__LINE__/__PRETTY_FUNCTION__, NSDebugLog gated on
// debugLogEnabled. The format literal is a C string here; it is
// wrapped in a CFString for the call and released after, where the
// original passed an immortal NSString literal.
#define NSLog(fmt, ...)                                                        \
    do {                                                                       \
        CFStringRef _ameFmt =                                                  \
            CFStringCreateWithCString(NULL, fmt, kCFStringEncodingUTF8);       \
        customNSLog(__FILE__, __LINE__, __PRETTY_FUNCTION__, _ameFmt,           \
                    ##__VA_ARGS__);                                            \
        CFRelease(_ameFmt);                                                    \
    } while (0)
#define NSDebugLog(...)                                                        \
    do {                                                                       \
        if (debugLogEnabled) {                                                 \
            NSLog(__VA_ARGS__);                                                \
        }                                                                      \
    } while (0)

// SurfaceViewController.surface.layer, via the runtime. +surface is
// @objc on the Swift class (same name as the old ObjC class), -layer
// is UIView's. Messaging nil returns nil/zero, as in the original.
static id ame_surface_layer(void) {
    Class cls = objc_getClass("SurfaceViewController");
    id surface = ((id (*)(id, SEL))objc_msgSend)((id)cls,
                                                 sel_registerName("surface"));
    return ((id (*)(id, SEL))objc_msgSend)(surface, sel_registerName("layer"));
}

static EGLDisplay g_EglDisplay;
static egl_library handle;

// resolved once in set_gl_bridge_tbl, AME_RENDERER is final by then
static ame_renderer_t gl_renderer = AME_RENDERER_UNKNOWN;

static void* load_egl_symbol(void *dl_handle, const char *symbol) {
    dlerror();
    void *addr = dlsym(dl_handle, symbol);
    const char *error = dlerror();
    if (!addr || error) {
        NSLog("EGLBridge: failed to resolve %s: %s", symbol, error ?: "symbol not found");
    }
    return addr;
}

static bool dlsym_EGL() {
    const char *renderer = getenv("AME_RENDERER");
    const char *eglLibrary = ame_renderer_owns_egl(gl_renderer) ? renderer : RENDERER_NAME_MTL_ANGLE;
    char *eglPath = NULL;
    asprintf(&eglPath, "@rpath/%s", eglLibrary ?: "");
    // dlopen(NULL) would load the main program; the NSString path in
    // the original could never be nil, so fail instead if asprintf did
    void* dl_handle = eglPath ? dlopen(eglPath, RTLD_NOW | RTLD_GLOBAL) : NULL;
    if (!dl_handle) {
        // %@ of the NSString path printed the path itself; %s of the
        // same bytes is identical output.
        NSLog("EGLBridge: failed to load %s for renderer %s: %s",
            eglPath ?: "", renderer ?: "<unset>", dlerror() ?: "unknown dlopen error");
        free(eglPath);
        return false;
    }
    free(eglPath);

    memset(&handle, 0, sizeof(handle));
    handle.eglBindAPI = load_egl_symbol(dl_handle, "eglBindAPI");
    handle.eglChooseConfig = load_egl_symbol(dl_handle, "eglChooseConfig");
    handle.eglCreateContext = load_egl_symbol(dl_handle, "eglCreateContext");
    handle.eglCreateWindowSurface = load_egl_symbol(dl_handle, "eglCreateWindowSurface");
    handle.eglDestroyContext = load_egl_symbol(dl_handle, "eglDestroyContext");
    handle.eglDestroySurface = load_egl_symbol(dl_handle, "eglDestroySurface");
    handle.eglGetConfigAttrib = load_egl_symbol(dl_handle, "eglGetConfigAttrib");
    handle.eglGetCurrentContext = load_egl_symbol(dl_handle, "eglGetCurrentContext");
    handle.eglGetDisplay = load_egl_symbol(dl_handle, "eglGetDisplay");
    handle.eglGetError = load_egl_symbol(dl_handle, "eglGetError");
    handle.eglGetPlatformDisplay = load_egl_symbol(dl_handle, "eglGetPlatformDisplay");
    handle.eglInitialize = load_egl_symbol(dl_handle, "eglInitialize");
    handle.eglMakeCurrent = load_egl_symbol(dl_handle, "eglMakeCurrent");
    handle.eglSwapBuffers = load_egl_symbol(dl_handle, "eglSwapBuffers");
    handle.eglReleaseThread = load_egl_symbol(dl_handle, "eglReleaseThread");
    handle.eglSwapInterval = load_egl_symbol(dl_handle, "eglSwapInterval");
    handle.eglTerminate = load_egl_symbol(dl_handle, "eglTerminate");
    handle.eglGetCurrentSurface = load_egl_symbol(dl_handle, "eglGetCurrentSurface");

    return handle.eglBindAPI && handle.eglChooseConfig && handle.eglCreateContext &&
        handle.eglCreateWindowSurface && handle.eglDestroyContext && handle.eglDestroySurface &&
        handle.eglGetConfigAttrib && handle.eglGetDisplay && handle.eglGetError &&
        handle.eglInitialize && handle.eglMakeCurrent && handle.eglSwapBuffers &&
        handle.eglReleaseThread && handle.eglSwapInterval && handle.eglTerminate;
}

static bool gl_init() {
    if (!dlsym_EGL()) {
        return false;
    }

    g_EglDisplay = handle.eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (g_EglDisplay == EGL_NO_DISPLAY) {
        NSLog("EGLBridge: eglGetDisplay(EGL_DEFAULT_DISPLAY) returned EGL_NO_DISPLAY");
        return false;
    }
    if (!handle.eglInitialize(g_EglDisplay, NULL, NULL)) {
        NSLog("EGLBridge: Error eglInitialize() failed: 0x%x", handle.eglGetError());
        return false;
    }
    return true;
}

gl_render_window_t* gl_init_context(gl_render_window_t *share) {
    gl_render_window_t* bundle = calloc(1, sizeof(gl_render_window_t));

    bool mobileGL = gl_renderer == AME_RENDERER_MOBILEGL;
    bool mgEgl = gl_renderer == AME_RENDERER_MOBILEGLUES;
    bool desktopGL = ame_renderer_is_desktop_gl(gl_renderer);

    const EGLint attribs[] = {
        EGL_RED_SIZE, 8,
        EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8,
        EGL_ALPHA_SIZE, 8,
        EGL_DEPTH_SIZE, 24,
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT|EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, desktopGL ? EGL_OPENGL_BIT : EGL_OPENGL_ES3_BIT,
        EGL_NONE
    };

    EGLint num_configs;
    EGLint vid;
    if (!handle.eglChooseConfig(g_EglDisplay, attribs, &bundle->config, 1, &num_configs)) {
        NSLog("EGLBridge: Error couldn't get an EGL visual config: 0x%x", handle.eglGetError());
        free(bundle);
        return NULL;
    }
    assert(bundle->config);
    assert(num_configs > 0);

    if (!handle.eglGetConfigAttrib(g_EglDisplay, bundle->config, EGL_NATIVE_VISUAL_ID, &vid)) {
        NSLog("EGLBridge: Error eglGetConfigAttrib() failed: 0x%x", handle.eglGetError());
        free(bundle);
        return NULL;
    }

    EGLBoolean bindResult;
    if (desktopGL) {
        NSDebugLog("EGLBridge: Binding to desktop OpenGL");
        bindResult = handle.eglBindAPI(EGL_OPENGL_API);
    } else {
        NSDebugLog("EGLBridge: Binding to OpenGL ES");
        bindResult = handle.eglBindAPI(EGL_OPENGL_ES_API);
    }
    if (!bindResult) NSLog("EGLBridge: bind failed: 0x%x", handle.eglGetError());

    id layer = ame_surface_layer();
    CGRect layerBounds = ((CGRect (*)(id, SEL))objc_msgSend)(
        layer, sel_registerName("bounds"));
    CGSize drawableSize = layerBounds.size;
    if (((BOOL (*)(id, SEL, Class))objc_msgSend)(
            layer, sel_registerName("isKindOfClass:"),
            objc_getClass("CAMetalLayer"))) {
        drawableSize = ((CGSize (*)(id, SEL))objc_msgSend)(
            layer, sel_registerName("drawableSize"));
    } else {
        CGFloat contentsScale = ((CGFloat (*)(id, SEL))objc_msgSend)(
            layer, sel_registerName("contentsScale"));
        drawableSize = CGSizeMake(layerBounds.size.width * contentsScale,
                                  layerBounds.size.height * contentsScale);
    }
    const EGLint mobileGLSurfaceAttribs[] = {
        EGL_WIDTH, (EGLint)fmax(1.0, round(drawableSize.width)),
        EGL_HEIGHT, (EGLint)fmax(1.0, round(drawableSize.height)),
        EGL_NONE
    };
    bundle->surface = handle.eglCreateWindowSurface(g_EglDisplay, bundle->config, (EGLNativeWindowType)layer,
        mobileGL ? mobileGLSurfaceAttribs : NULL);
    if (!bundle->surface) {
        NSLog("EGLBridge: eglCreateWindowSurface finished with error: 0x%x", handle.eglGetError());
        free(bundle);
        return NULL;
    }

    const EGLint gles_ctx_attribs[] = {
        EGL_CONTEXT_CLIENT_VERSION, 3,
        EGL_NONE
    };
    // MobileGlues turns down anything above its configured version (4.0 by default), 4.6 is MobileGL only
    const EGLint mg_ctx_attribs[] = {
        EGL_CONTEXT_MAJOR_VERSION, 4,
        EGL_CONTEXT_MINOR_VERSION, 0,
        EGL_CONTEXT_OPENGL_PROFILE_MASK, EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT,
        EGL_NONE
    };
    const EGLint desktop_ctx_attribs[] = {
        EGL_CONTEXT_MAJOR_VERSION, 4,
        EGL_CONTEXT_MINOR_VERSION, 6,
        EGL_CONTEXT_OPENGL_PROFILE_MASK, EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT,
        EGL_NONE
    };
    bundle->context = handle.eglCreateContext(g_EglDisplay, bundle->config, share ? share->context : EGL_NO_CONTEXT,
        mgEgl ? mg_ctx_attribs : (mobileGL ? desktop_ctx_attribs : gles_ctx_attribs));
    if (!bundle->context) {
        NSLog("EGLBridge: Error eglCreateContext finished with error: 0x%x", handle.eglGetError());
        free(bundle);
        return NULL;
    }
    //NSDebugLog("EGLBridge: Created CTX pointer = %p (source = %p)", bundle->context, share?share->context:0);

    return bundle;
}

// last interval handed to the driver, the new surface starts out unknown
static int gl_last_swap_interval = INT_MIN;

void gl_make_current(gl_render_window_t* bundle) {
    // already bound on this thread, nothing for EGL to do
    if (bundle && (basic_render_window_t *)bundle == currentBundle) return;
    if(!bundle) {
        if(handle.eglMakeCurrent(g_EglDisplay, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT)) {
            currentBundle = NULL;
        }
        return;
    }

    if(handle.eglMakeCurrent(g_EglDisplay, bundle->surface, bundle->surface, bundle->context)) {
        currentBundle = (basic_render_window_t *)bundle;
        gl_last_swap_interval = INT_MIN;
    } else {
        NSLog("EGLBridge: eglMakeCurrent returned with error: 0x%x", handle.eglGetError());
    }
}

void gl_swap_buffers() {
    // Same rationale as osm_swap_buffers: block the render loop until the app
    // is active again so eglSwapBuffers (which can trigger Metal command buffer
    // submission) is never called from the background.
    pojavWaitForAppForeground();
    if (!currentBundle) return;
    if (!handle.eglSwapBuffers(g_EglDisplay, currentBundle->gl.surface) && handle.eglGetError() == EGL_BAD_SURFACE) {
        NSLog("eglSwapBuffers error 0x%x", handle.eglGetError());
        //stopSwapBuffers = true;
        //closeGLFWWindow();
    }
}

void gl_swap_interval(int swapInterval) {
    if (swapInterval == gl_last_swap_interval) return;
    gl_last_swap_interval = swapInterval;
    handle.eglSwapInterval(g_EglDisplay, swapInterval);
}

void gl_terminate() {
    handle.eglMakeCurrent(g_EglDisplay, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    if (currentBundle) {
        handle.eglDestroySurface(g_EglDisplay, currentBundle->gl.surface);
        handle.eglDestroyContext(g_EglDisplay, currentBundle->gl.context);
    }
    handle.eglTerminate(g_EglDisplay);
    handle.eglReleaseThread();
    gl_last_swap_interval = INT_MIN;
    free(currentBundle);
    currentBundle = NULL;
}

void set_gl_bridge_tbl() {
    gl_renderer = ame_renderer_from_name(getenv("AME_RENDERER"));
    br_init = gl_init;
    br_init_context = (br_init_context_t) gl_init_context;
    br_make_current = (br_make_current_t) gl_make_current;
    br_swap_buffers = gl_swap_buffers;
    br_swap_interval = gl_swap_interval;
    br_terminate = gl_terminate;
}
