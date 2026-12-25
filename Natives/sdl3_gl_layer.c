// sdl3_gl_layer.c — pure-C replacement for sdl3_gl_layer.m
// (no Objective-C). ObjC in the original: CAMetalLayer drawableSize
// get/set, [NSThread isMainThread], real NSLog (this file did not
// include utils.h, so NSLog was Foundation's, with timestamp), and a
// dispatch block. Here: the objc runtime C API, NSLog declared with
// a CFStringRef format (toll-free bridged to NSString), and
// dispatch_async_f with a heap context that CFRetains the layer,
// matching the block's ARC capture. Log string and the JNI symbol
// unchanged.

#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dispatch/dispatch.h>
#include <objc/message.h>
#include <objc/objc.h>
#include <objc/runtime.h>

#include "jni.h"

// Foundation's NSLog; the format is an NSString, CFString is
// toll-free bridged to it.
void NSLog(CFStringRef format, ...);
#define NSLog(fmt, ...)                                                        \
    do {                                                                       \
        CFStringRef _ameFmt =                                                  \
            CFStringCreateWithCString(NULL, fmt, kCFStringEncodingUTF8);       \
        (NSLog)(_ameFmt, ##__VA_ARGS__);                                       \
        CFRelease(_ameFmt);                                                    \
    } while (0)

struct ame_drawable_size_context {
    id layer; // retained for the async path, released by the callback
    CGSize want;
    jint width;
    jint height;
};

static void ame_apply_drawable_size(void *context) {
    struct ame_drawable_size_context *ctx = context;
    id layer = ctx->layer;
    CGSize want = ctx->want;
    CGSize current = ((CGSize (*)(id, SEL))objc_msgSend)(
        layer, sel_registerName("drawableSize"));
    if (!CGSizeEqualToSize(current, want)) {
        // SDL puts the size back on every re-layout, so this can come around a lot
        static int logged = 0;
        if (logged++ < 4) {
            NSLog("[SDL3 EMBED] gl layer drawableSize %.0fx%.0f -> %dx%d",
                  current.width, current.height,
                  (int)ctx->width, (int)ctx->height);
        }
        ((void (*)(id, SEL, CGSize))objc_msgSend)(
            layer, sel_registerName("setDrawableSize:"), want);
    }
}

static void ame_apply_drawable_size_async(void *context) {
    struct ame_drawable_size_context *ctx = context;
    ame_apply_drawable_size(ctx);
    CFRelease(ctx->layer);
    free(ctx);
}

JNIEXPORT void JNICALL
Java_org_lwjgl_sdl_SDL3GLContext_nativeSetDrawableSize(JNIEnv *env, jclass clazz,
                                                       jlong layerPtr, jint width, jint height) {
    (void)env;
    (void)clazz;
    if (layerPtr == 0 || width <= 0 || height <= 0) return;

    id layer = (id)(void *)(intptr_t)layerPtr;
    CGSize want = CGSizeMake(width, height);
    CGSize current = ((CGSize (*)(id, SEL))objc_msgSend)(
        layer, sel_registerName("drawableSize"));
    if (CGSizeEqualToSize(current, want)) return;

    BOOL isMainThread = ((BOOL (*)(id, SEL))objc_msgSend)(
        (id)objc_getClass("NSThread"), sel_registerName("isMainThread"));
    if (isMainThread) {
        struct ame_drawable_size_context ctx = {layer, want, width, height};
        ame_apply_drawable_size(&ctx);
    } else {
        struct ame_drawable_size_context *ctx = malloc(sizeof(*ctx));
        if (!ctx) return;
        ctx->layer = (id)CFRetain(layer);
        ctx->want = want;
        ctx->width = width;
        ctx->height = height;
        dispatch_async_f(dispatch_get_main_queue(), ctx,
                         ame_apply_drawable_size_async);
    }
}
