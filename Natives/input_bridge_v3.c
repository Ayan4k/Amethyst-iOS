/*
 * V3 input bridge implementation.
 *
 * Status:
 * - Active development
 * - Works with some bugs:
 *  + Modded versions gives broken stuff..
 *
 * Pure-C replacement for input_bridge_v3.m: no Objective-C syntax, no
 * UIKit/Foundation headers. The few UIKit/Foundation objects this
 * file touches (NSString paths, UIApplication openURL, the surface
 * view controller) are reached through the Objective-C runtime C API
 * (objc_getClass / objc_msgSend with a cast per signature shape) and
 * CoreFoundation (toll-free bridged, so CFStringRef is passed
 * wherever the original passed NSString *). Every exported symbol,
 * log string, hook target and behaviour of input_bridge_v3.m is
 * preserved.
 *
 * Why C and not Swift: this file is JNI_OnLoad, RegisterNatives hook
 * trampolines (forkAndExec/isAlive0), GLFW callback setters and the
 * event queue, and it logs through customNSLog, which is C-variadic
 * and therefore not callable from Swift at all. Its UIKit surface is
 * a handful of messages; a Swift half would still need this C half
 * for the logging/JNI and would add bridging-header name collisions
 * (utils.h is imported there, so @_cdecl names would need renamed
 * Swift twins like utils.swift).
 *
 * Headers deliberately NOT included, with the needed declarations
 * repeated below instead:
 *  - utils.h / ios_uikit_bridge.h / VulkanSurface.h: #import UIKit.
 *    Only the NSLog/NSDebugLog macros, the ACTION_ and EVENT_TYPE_
 *    constants, openLink, MathUtils_map, DeviceHasJITFlags,
 *    pojavWaitForAppForeground, UIKit_accessClipboard and
 *    AMReadVulkanGeometry are needed here.
 *  - sdl3_hook.h: contains `@class NSString;`, which is not C. The
 *    three declarations used here are repeated verbatim (NSString *
 *    becomes id, the same pointer at the ABI level; the Swift
 *    bridging header keeps importing the original header unchanged).
 *  - AppDelegate.h / SurfaceViewController.h / MinecraftOptionUtils.h
 *    / JavaLauncher.h: converted to Swift (@objc names unchanged) or
 *    not needed; classes are looked up by name with objc_getClass,
 *    exactly the objects the original messaged. (JavaLauncher.h was
 *    included by the original but nothing from it is used here.)
 */

#include <assert.h>
// Darwin's assert() expands to __assert_rtn, but its declaration in
// <assert.h> is not visible in every include order/feature-test
// combination this file is compiled with (Test build 139: implicit
// declaration at the assert in hackFix18LWJGL). Redeclaring it with
// the exact Darwin signature is compatible where <assert.h> already
// declared it, and supplies it where it did not.
void __assert_rtn(const char *, const char *, int, const char *)
    __attribute__((__noreturn__));
#include <dlfcn.h>
#include <libgen.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <os/lock.h>
#include <sys/mman.h>
#include <unistd.h>

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include "jni.h"
#include "renderer_info.h"
#include "glfw_keycodes.h"
#include "ctxbridges/vk_bridge.h"
#include "RenderSurfaceGeometry.h"

// environ.h needs BOOL (from <objc/runtime.h> above), uint64_t and
// bool; the original got all three from Foundation/UIKit.
#include "environ.h"

// ---- utils.h pieces (see header note above) ----
// utils.h redefines NSLog to customNSLog; same macros, with the
// format as a compile-time CFString instead of an NSString literal
// (the strings themselves are unchanged, %@ included: customNSLog
// feeds the format to -[NSString initWithFormat:arguments:]).
void customNSLog(const char *file, int lineNumber, const char *functionName, const void *format, ...);
#define NSLog(fmt, ...) customNSLog(__FILE__, __LINE__, __PRETTY_FUNCTION__, CFSTR(fmt), ##__VA_ARGS__)
extern BOOL debugLogEnabled;
#define NSDebugLog(fmt, ...) if (debugLogEnabled) { NSLog(fmt, ##__VA_ARGS__); }

#define ACTION_DOWN 0
#define ACTION_UP 1
#define ACTION_MOVE 2
#define ACTION_MOVE_MOTION 3

#define EVENT_TYPE_CHAR 1000
#define EVENT_TYPE_CHAR_MODS 1001
#define EVENT_TYPE_CURSOR_ENTER 1002
#define EVENT_TYPE_CURSOR_POS 1003
#define EVENT_TYPE_FRAMEBUFFER_SIZE 1004
#define EVENT_TYPE_KEY 1005
#define EVENT_TYPE_MOUSE_BUTTON 1006
#define EVENT_TYPE_SCROLL 1007
#define EVENT_TYPE_WINDOW_POS 1008
#define EVENT_TYPE_WINDOW_SIZE 1009

typedef enum {
    JIT_FLAG_IS_IOS_26 = 1 << 0,
    JIT_FLAG_FORCE_MIRRORED = 1 << 1,
    JIT_FLAG_HAS_TXM = 1 << 2,
} JITFlags;
BOOL DeviceHasJITFlags(JITFlags flags);

void pojavWaitForAppForeground(void);
void openLink(id sender, id link); // (UIViewController *, NSURL *) in utils.h
CGFloat MathUtils_map(CGFloat x, CGFloat in_min, CGFloat in_max, CGFloat out_min, CGFloat out_max);

#ifndef MAX
#define MAX(a, b) ((a) > (b) ? (a) : (b))
#endif

// ---- ios_uikit_bridge.h pieces (see header note above) ----
#define CLIPBOARD_COPY 2000
#define CLIPBOARD_PASTE 2001
// Declared jstring here as in the original header this file compiled
// against; note the upload folder's ios_uikit_bridge.h now says
// jbyteArray and ios_uikit_bridge.swift treats the copy source as a
// byte array, while CTCClipboard_nPutClipboardData below passes the
// jstring it was given. That mismatch predates this conversion and
// is preserved as-is.
jstring UIKit_accessClipboard(JNIEnv *env, jint action, jstring copySrc);

// ---- VulkanSurface.h piece (see header note above) ----
BOOL AMReadVulkanGeometry(RenderSurfaceGeometry *geometry);

// ---- sdl3_hook.h pieces (see header note above) ----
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
static BOOL msg_bool_id(id obj, const char *sel, id arg) {
    return ((BOOL (*)(id, SEL, id))objc_msgSend)(obj, sel_registerName(sel), arg);
}
static unsigned long msg_ulong(id obj, const char *sel) {
    return ((unsigned long (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static unsigned short msg_ushort_ulong(id obj, const char *sel, unsigned long arg) {
    return ((unsigned short (*)(id, SEL, unsigned long))objc_msgSend)(obj, sel_registerName(sel), arg);
}
static id cls_id(const char *className, const char *sel) {
    return msg_id((id)objc_getClass(className), sel);
}
// Blocks handed to dispatch do not retain captured objects in plain
// C the way ARC blocks did; retain/release by hand where a block
// outlives the call (openURLGlobal below).
static void retain_obj(id obj) { if (obj != nil) msg_id(obj, "retain"); }
static void release_obj(id obj) { if (obj != nil) msg_void(obj, "release"); }

jint (*orig_ProcessImpl_forkAndExec)(JNIEnv *env, jobject process, jint mode, jbyteArray helperpath, jbyteArray prog, jbyteArray argBlock, jint argc, jbyteArray envBlock, jint envc, jbyteArray dir, jintArray std_fds, jboolean redirectErrorStream);
jlong (*orig_ProcessHandleImpl_isAlive0)(JNIEnv *env, jclass clazz, jlong jpid);

id processPath(id path) { // NSString * in the original
    if (msg_bool_id(path, "hasPrefix:", (id)CFSTR("file:"))) {
        path = msg_id(msg_id_ulong(path, "substringFromIndex:", 5),
                      "stringByRemovingPercentEncoding");
    }
    path = msg_id(path, "stringByResolvingSymlinksInPath");

    id prefix = (id)CFSTR("file");
    id app = cls_id("UIApplication", "sharedApplication");
    id urlClass = (id)objc_getClass("NSURL");
    if (msg_bool_id(app, "canOpenURL:", msg_id_id(urlClass, "URLWithString:", (id)CFSTR("shareddocuments://"))) &&
      !msg_bool_id(path, "hasPrefix:", (id)CFSTR("/var/mobile/Documents"))) {
        // Prefer opening in Files if containerized
        prefix = (id)CFSTR("shareddocuments");
    } else if (msg_bool_id(app, "canOpenURL:", msg_id_id(urlClass, "URLWithString:", (id)CFSTR("filza://")))) {
        // Open in Filza if installed
        prefix = (id)CFSTR("filza");
    } else if (msg_bool_id(app, "canOpenURL:", msg_id_id(urlClass, "URLWithString:", (id)CFSTR("santander://")))) {
        // Open in Santander if installed
        prefix = (id)CFSTR("santander");
    }

    // +1 from CF, autoreleased to match the original's return ownership
    CFStringRef result = CFStringCreateWithFormat(NULL, NULL, CFSTR("%@://%@"), prefix, path);
    return msg_id((id)result, "autorelease");
}

void openURLGlobal(id path) { // NSString * in the original
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_enter(group);

    retain_obj(path); // released at the end of the block below
    dispatch_async(dispatch_get_main_queue(), ^{
        if (msg_bool_id(path, "hasPrefix:", (id)CFSTR("http"))) {
            // UIWindow.mainWindow is the UIKit+hook category property
            id mainWindow = msg_id((id)objc_getClass("UIWindow"), "mainWindow");
            openLink(msg_id(mainWindow, "rootViewController"),
                     msg_id_id((id)objc_getClass("NSURL"), "URLWithString:", path));
            dispatch_group_leave(group);
            release_obj(path);
            return;
        }
        id realPath = processPath(path);
        retain_obj(realPath); // released in the completion handler
        id app = cls_id("UIApplication", "sharedApplication");
        id url = msg_id_id((id)objc_getClass("NSURL"), "URLWithString:", realPath);
        id options = cls_id("NSDictionary", "dictionary");
        ((void (*)(id, SEL, id, id, void (^)(BOOL)))objc_msgSend)(
            app, sel_registerName("openURL:options:completionHandler:"),
            url, options, ^(BOOL success) {
                if (success) {
                    NSLog("Opened \"%@\"", realPath);
                } else {
                    NSLog("Failed to open \"%@\"", realPath);
                }
                dispatch_group_leave(group);
                release_obj(realPath);
            });
        release_obj(path);
    });

    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    dispatch_release(group); // ARC released it at scope exit in the original
}

/**
 * Hooked version of java.lang.UNIXProcess.forkAndExec()
 * which is used to handle the "open" command.
 */
jint
hooked_ProcessImpl_forkAndExec(JNIEnv *env, jobject process, jint mode, jbyteArray helperpath, jbyteArray prog, jbyteArray argBlock, jint argc, jbyteArray envBlock, jint envc, jbyteArray dir, jintArray std_fds, jboolean redirectErrorStream) {
    char *pProg = (char *)((*env)->GetByteArrayElements(env, prog, NULL));

    // Here we only handle the "open" command
    if (strcmp(basename(pProg), "open")) {
        (*env)->ReleaseByteArrayElements(env, prog, (jbyte *)pProg, 0);
        return orig_ProcessImpl_forkAndExec(env, process, mode, helperpath, prog, argBlock, argc, envBlock, envc, dir, std_fds, redirectErrorStream);
    }

    char *path = (char *)((*env)->GetByteArrayElements(env, argBlock, NULL));
    CFStringRef pathString = CFStringCreateWithCString(NULL, path, kCFStringEncodingUTF8);
    openURLGlobal((id)pathString); // retains what it needs
    CFRelease(pathString);

    (*env)->ReleaseByteArrayElements(env, prog, (jbyte *)pProg, 0);
    (*env)->ReleaseByteArrayElements(env, argBlock, (jbyte *)path, 0);
    return 0;
}

/**
 * Hooked version of java.lang.ProcessHandleImpl.isAlive0()
 * which is used to ignore "Operation not permitted"
 */
jlong hooked_ProcessHandleImpl_isAlive0(JNIEnv *env, jclass clazz, jlong jpid) {
    jlong result = orig_ProcessHandleImpl_isAlive0(env, clazz, jpid);
    if ((*env)->ExceptionOccurred(env)) {
        (*env)->ExceptionClear(env);
    }
    return result;
}

// Part of awt_bridge
void CTCClipboard_nQuerySystemClipboard(JNIEnv *env, jclass clazz) {
    if(method_SystemClipboardDataReceived == NULL) {
        class_CTCClipboard = (*env)->NewGlobalRef(env, clazz);
        method_SystemClipboardDataReceived = (*env)->GetStaticMethodID(env, clazz, "systemClipboardDataReceived", "(Ljava/lang/String;Ljava/lang/String;)V");
    }
    // From Java_net_kdt_pojavlaunch_AWTInputBridge_nativeClipboardReceived
    // Note: we cannot use main_queue here as it will cause deadlock
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        JNIEnv *env;
        (*runtimeJavaVMPtr)->AttachCurrentThread(runtimeJavaVMPtr, &env, NULL);
        const char* mimeChars = "text/plain";
        (*env)->CallStaticVoidMethod(env, class_CTCClipboard, method_SystemClipboardDataReceived,
            UIKit_accessClipboard(env, CLIPBOARD_PASTE, NULL),
            (*env)->NewStringUTF(env, mimeChars));
        (*runtimeJavaVMPtr)->DetachCurrentThread(runtimeJavaVMPtr);
    });
}

void CTCClipboard_nPutClipboardData(JNIEnv* env, jclass clazz, jstring clipboardData, jstring clipboardDataMime) {
    (void)clazz;
    (void)clipboardDataMime;
    // TODO: handle non-text data(?)
    UIKit_accessClipboard(env, CLIPBOARD_COPY, clipboardData);
}

void CTCDesktopPeer_openGlobal(JNIEnv *env, jclass clazz, jstring path) {
    (void)clazz;
    const char* stringChars = (*env)->GetStringUTFChars(env, path, NULL);
    CFStringRef pathString = CFStringCreateWithCString(NULL, stringChars, kCFStringEncodingUTF8);
    openURLGlobal((id)pathString); // retains what it needs
    CFRelease(pathString);
    (*env)->ReleaseStringUTFChars(env, path, stringChars);
}

void hackFix18LWJGL(void *addr) {
    // vm_page_size is PAGE_SIZE/PAGE_MASK from the original's Foundation import
    addr = (void *)((uintptr_t)addr & ~(uintptr_t)(vm_page_size - 1));
    if(DeviceHasJITFlags(JIT_FLAG_FORCE_MIRRORED)) return;
    if(!mprotect(addr, vm_page_size, PROT_READ | PROT_EXEC)) return;
    // FIXME: For some reason the one page in liblwjgl.dylib is mapped as r-x/rwx (COW), and recent builds on iOS 18 switches it to r--/rw- causing codesign failure. Here we hack it to map anon page to get r-x back
    char tempPage[vm_page_size];
    memcpy(tempPage, addr, vm_page_size);
    void *result = mmap(addr, vm_page_size, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(result != MAP_FAILED);
    memcpy(addr, tempPage, vm_page_size);
    mprotect(addr, vm_page_size, PROT_READ | PROT_EXEC);
}

void registerOpenHandler(JNIEnv *env) {
    jclass cls;

    // Hook forkAndExec
    orig_ProcessImpl_forkAndExec = dlsym(RTLD_DEFAULT, "Java_java_lang_UNIXProcess_forkAndExec");
    if (!orig_ProcessImpl_forkAndExec) {
        orig_ProcessImpl_forkAndExec = dlsym(RTLD_DEFAULT, "Java_java_lang_ProcessImpl_forkAndExec");
        cls = (*env)->FindClass(env, "java/lang/ProcessImpl");
    } else {
        cls = (*env)->FindClass(env, "java/lang/UNIXProcess");
    }
    JNINativeMethod forkAndExecMethod[] = {
        {"forkAndExec", "(I[B[B[BI[BI[B[IZ)I", (void *)&hooked_ProcessImpl_forkAndExec}
    };
    (*env)->RegisterNatives(env, cls, forkAndExecMethod, 1);

    // (Java 17 only) Hook isAlive0
    cls = (*env)->FindClass(env, "java/lang/ProcessHandleImpl");
    if ((*env)->ExceptionOccurred(env)) {
        // Java 8
        (*env)->ExceptionClear(env);
    } else {
        orig_ProcessHandleImpl_isAlive0 = dlsym(RTLD_DEFAULT, "Java_java_lang_ProcessHandleImpl_isAlive0");
        JNINativeMethod isAlive0Method[] = {
            {"isAlive0", "(J)J", (void *)&hooked_ProcessHandleImpl_isAlive0}
        };
        (*env)->RegisterNatives(env, cls, isAlive0Method, 1);
    }

    // Register CTCClipboard natives
    cls = (*env)->FindClass(env, "net/java/openjdk/cacio/ctc/CTCClipboard");
    if ((*env)->ExceptionOccurred(env)) {
        // Java 17
        (*env)->ExceptionClear(env);
        cls = (*env)->FindClass(env, "com/github/caciocavallosilano/cacio/ctc/CTCClipboard");
    }
    JNINativeMethod clipboardMethods[] = {
        {"nQuerySystemClipboard", "()V", (void *)&CTCClipboard_nQuerySystemClipboard},
        {"nPutClipboardData", "(Ljava/lang/String;Ljava/lang/String;)V", (void *)&CTCClipboard_nPutClipboardData}
    };
    (*env)->RegisterNatives(env, cls, clipboardMethods, 2);

    // Register CTCDesktopPeer natives
    cls = (*env)->FindClass(env, "net/java/openjdk/cacio/ctc/CTCDesktopPeer");
    if ((*env)->ExceptionOccurred(env)) {
        // Java 17, not available
        //(*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        return;
    }
    JNINativeMethod peerOpenMethods[] = {
        {"openFile", "(Ljava/lang/String;)V", (void *)&CTCDesktopPeer_openGlobal},
        {"openUri", "(Ljava/lang/String;)V", (void *)&CTCDesktopPeer_openGlobal}
    };
    (*env)->RegisterNatives(env, cls, peerOpenMethods, 2);
}

// JNI_OnLoad
static void logPendingException(JNIEnv *env, const char *ctx) {
    jthrowable exc = (*env)->ExceptionOccurred(env);
    if (exc == NULL) return;
    (*env)->ExceptionClear(env);
    jclass throwableCls = (*env)->FindClass(env, "java/lang/Throwable");
    if (throwableCls == NULL) { (*env)->ExceptionClear(env); return; }
    jmethodID mToString = (*env)->GetMethodID(env, throwableCls, "toString", "()Ljava/lang/String;");
    jmethodID mGetCause = (*env)->GetMethodID(env, throwableCls, "getCause", "()Ljava/lang/Throwable;");
    jthrowable cur = exc;
    for (int depth = 0; cur != NULL && depth < 5; depth++) {
        jstring s = (jstring)(*env)->CallObjectMethod(env, cur, mToString);
        if ((*env)->ExceptionOccurred(env)) { (*env)->ExceptionClear(env); break; }
        if (s != NULL) {
            const char *cs = (*env)->GetStringUTFChars(env, s, NULL);
            NSLog("%s: %s%s", ctx, depth ? "caused by: " : "", cs);
            (*env)->ReleaseStringUTFChars(env, s, cs);
        }
        cur = (jthrowable)(*env)->CallObjectMethod(env, cur, mGetCause);
        if ((*env)->ExceptionOccurred(env)) { (*env)->ExceptionClear(env); break; }
    }
}

// JNIEnv is thread-local: callbacks arrive on the UIKit main thread while
// runtimeJNIEnvPtr belongs to whichever thread loaded the library. Always
// resolve an env for the calling thread, attaching it to the VM if needed.
static JNIEnv* getThreadJNIEnv(void) {
    if (runtimeJavaVMPtr == NULL) return NULL;
    JNIEnv *env = NULL;
    (*runtimeJavaVMPtr)->GetEnv(runtimeJavaVMPtr, (void **)&env, JNI_VERSION_1_4);
    if (env == NULL) {
        (*runtimeJavaVMPtr)->AttachCurrentThreadAsDaemon(runtimeJavaVMPtr, (JNIEnv **)&env, NULL);
    }
    return env;
}

void ensureGLFWBridge(void) {
    if (vmGlfwClass != NULL) return;
    static int attempts = 0;
    if (attempts >= 8) return;
    attempts++;
    JNIEnv *env = getThreadJNIEnv();
    if (env == NULL) return;
    jclass localGlfwClass = (*env)->FindClass(env, "org/lwjgl/glfw/GLFW");
    logPendingException(env, "JNI_OnLoadGLFW: FindClass(GLFW) threw");
    if (localGlfwClass == NULL) {
        // FindClass in JNI_OnLoad resolves against the classloader of whichever
        // class triggered the library load. MC 26.x's native bootstrap can do that
        // from a loader that cannot see org.lwjgl, so retry via the system
        // classloader - the LWJGL jar is always on the launch classpath.
        NSLog("JNI_OnLoadGLFW: FindClass failed, retrying via system classloader");
        jclass clCls = (*env)->FindClass(env, "java/lang/ClassLoader");
        jclass classCls = (*env)->FindClass(env, "java/lang/Class");
        if (clCls != NULL && classCls != NULL) {
            jmethodID mSysCl = (*env)->GetStaticMethodID(env, clCls, "getSystemClassLoader", "()Ljava/lang/ClassLoader;");
            jobject sysCl = (*env)->CallStaticObjectMethod(env, clCls, mSysCl);
            jmethodID mForName = (*env)->GetStaticMethodID(env, classCls, "forName", "(Ljava/lang/String;ZLjava/lang/ClassLoader;)Ljava/lang/Class;");
            jstring name = (*env)->NewStringUTF(env, "org.lwjgl.glfw.GLFW");
            if (mSysCl != NULL && sysCl != NULL && mForName != NULL && name != NULL) {
                localGlfwClass = (jclass)(*env)->CallStaticObjectMethod(env, classCls, mForName, name, JNI_FALSE, sysCl);
            }
            logPendingException(env, "JNI_OnLoadGLFW: system classloader fallback threw");
        } else {
            (*env)->ExceptionClear(env);
        }
    }
    if (localGlfwClass == NULL) {
        NSLog("JNI_OnLoadGLFW: FindClass(org/lwjgl/glfw/GLFW) failed, aborting GLFW native init");
        return;
    }
    vmGlfwClass = (*env)->NewGlobalRef(env, localGlfwClass);

    method_internalWindowSizeChanged = (*env)->GetStaticMethodID(env, vmGlfwClass, "internalWindowSizeChanged", "(JII)V");
    if (method_internalWindowSizeChanged == NULL) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        NSLog("JNI_OnLoadGLFW: GetStaticMethodID(internalWindowSizeChanged) failed");
    }

    jfieldID field_keyDownBuffer = (*env)->GetStaticFieldID(env, vmGlfwClass, "keyDownBuffer", "Ljava/nio/ByteBuffer;");
    if (field_keyDownBuffer == NULL) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        NSLog("JNI_OnLoadGLFW: GetStaticFieldID(keyDownBuffer) failed, aborting GLFW native init");
        return;
    }
    jobject keyDownBufferJ = (*env)->GetStaticObjectField(env, vmGlfwClass, field_keyDownBuffer);
    keyDownBuffer = (*env)->GetDirectBufferAddress(env, keyDownBufferJ);
}

jint JNI_OnLoad(JavaVM* vm, void* reserved) {
    (void)reserved;
    runtimeJavaVMPtr = vm;

    JNIEnv *env;
    (*runtimeJavaVMPtr)->GetEnv(runtimeJavaVMPtr, (void **)&env, JNI_VERSION_1_4);
    registerOpenHandler(env);
    if (!getenv("AME_SKIP_JNI_GLFW")) {
        runtimeJNIEnvPtr = env;
        // GLFW bridge setup is deferred to first use (ensureGLFWBridge).
        // Doing it here can force org.lwjgl.glfw.GLFW.<clinit> while
        // org.lwjgl.system.MemoryUtil is itself mid-init on this thread
        // (MC 26.x native bootstrap), leaving MemoryUtil.UNSAFE null and
        // permanently poisoning the GLFW class.
    }

    return JNI_VERSION_1_4;
}

// Should be?
void JNI_OnUnload(JavaVM* vm, void* reserved) {
    (void)vm;
    (void)reserved;
    runtimeJNIEnvPtr = NULL;
}

#define ADD_CALLBACK_WWIN(NAME) \
JNIEXPORT jlong JNICALL Java_org_lwjgl_glfw_GLFW_nglfwSet##NAME##Callback(JNIEnv * env, jclass cls, jlong window, jlong callbackptr) { \
    (void)env; (void)cls; (void)window; \
    void** oldCallback = (void**) &GLFW_invoke_##NAME; \
    GLFW_invoke_##NAME = (GLFW_invoke_##NAME##_func*) (uintptr_t) callbackptr; \
    return (jlong) (uintptr_t) *oldCallback; \
}

ADD_CALLBACK_WWIN(Char)
ADD_CALLBACK_WWIN(CharMods)
ADD_CALLBACK_WWIN(CursorEnter)
ADD_CALLBACK_WWIN(CursorPos)
ADD_CALLBACK_WWIN(FramebufferSize)
ADD_CALLBACK_WWIN(Key)
ADD_CALLBACK_WWIN(MouseButton)
ADD_CALLBACK_WWIN(Scroll)
ADD_CALLBACK_WWIN(WindowPos)
ADD_CALLBACK_WWIN(WindowSize)

#undef ADD_CALLBACK_WWIN

void handleFramebufferSizeJava(void* window, int w, int h) {
    if(GLFW_invoke_CursorEnter)GLFW_invoke_CursorEnter(window, 1);
    if(GLFW_invoke_WindowPos)GLFW_invoke_WindowPos(window, 0, 0);
    ensureGLFWBridge();
    if (vmGlfwClass == NULL || method_internalWindowSizeChanged == NULL) return;
    JNIEnv *env = getThreadJNIEnv();
    if (env == NULL) return;
    (*env)->CallStaticVoidMethod(env, vmGlfwClass, method_internalWindowSizeChanged, (long)window, w, h);
}

// producers run on the UIKit threads, glfwPollEvents on the render thread
static os_unfair_lock eventLock = OS_UNFAIR_LOCK_INIT;
// events taken for the current poll, every window gets the same list until rewind
static GLFWInputEvent pollEvents[8000];
static size_t pollCount;
static BOOL pollTaken;

// defined below; pojavPumpEvents calls it before its definition point
void CallbackBridge_nativeSetInputReady(BOOL inputReady);

void pojavPumpEvents(void* window) {
    static BOOL setInputReady = NO;
    if(!setInputReady) {
        setInputReady = YES;
        CallbackBridge_nativeSetInputReady(YES);
    }
    // Vulkan games submit on their own, so this is the only place to stop them while the app is inactive
    if (AMVulkanNativeActive()) pojavWaitForAppForeground();
    if (!pollTaken) {
        // draining here keeps events that land between pump and rewind for the next poll
        os_unfair_lock_lock(&eventLock);
        pollCount = atomic_load_explicit(&eventCounter, memory_order_acquire);
        memcpy(pollEvents, events, pollCount * sizeof(GLFWInputEvent));
        atomic_store_explicit(&eventCounter, 0, memory_order_release);
        os_unfair_lock_unlock(&eventLock);
        pollTaken = YES;
    }
    size_t counter = pollCount;
    if((cLastX != cursorX || cLastY != cursorY) && GLFW_invoke_CursorPos) {
        cLastX = cursorX;
        cLastY = cursorY;
        if (isUseStackQueueCall)
            GLFW_invoke_CursorPos(window, cursorX, cursorY);
    }
    for(size_t i = 0; i < counter; i++) {
        GLFWInputEvent event = pollEvents[i];
        switch(event.type) {
            case EVENT_TYPE_CHAR:
                if(GLFW_invoke_Char) GLFW_invoke_Char(window, event.i1);
                break;
            case EVENT_TYPE_CHAR_MODS:
                if (GLFW_invoke_CharMods) {
                    GLFW_invoke_CharMods(window, event.i1, event.i2);
                } else if (GLFW_invoke_Char) {
                    // Fallback to plain char callback when CharMods isn't available
                    GLFW_invoke_Char(window, event.i1);
                }
                break;
            case EVENT_TYPE_KEY:
                if(GLFW_invoke_Key) GLFW_invoke_Key(window, event.i1, event.i2, event.i3, event.i4);
                break;
            case EVENT_TYPE_MOUSE_BUTTON:
                if(GLFW_invoke_MouseButton) GLFW_invoke_MouseButton(window, event.i1, event.i2, event.i3);
                break;
            case EVENT_TYPE_SCROLL:
                if(GLFW_invoke_Scroll) GLFW_invoke_Scroll(window, event.f1, event.f2);
                break;
            case EVENT_TYPE_FRAMEBUFFER_SIZE:
                handleFramebufferSizeJava(window, event.i1, event.i2);
                if(GLFW_invoke_FramebufferSize) GLFW_invoke_FramebufferSize(window, event.i1, event.i2);
                break;
            case EVENT_TYPE_WINDOW_SIZE:
                handleFramebufferSizeJava(window, event.i1, event.i2);
                if(GLFW_invoke_WindowSize) GLFW_invoke_WindowSize(window, event.i1, event.i2);
                break;
        }
    }
}
void pojavRewindEvents(void) {
    pollTaken = NO;
    pollCount = 0;
}

JNIEXPORT void JNICALL
Java_org_lwjgl_glfw_GLFW_nglfwGetCursorPos(JNIEnv *env, jclass clazz, jlong window, jobject xpos,
                                          jobject ypos) {
    (void)clazz;
    (void)window;
    *(double*)(*env)->GetDirectBufferAddress(env, xpos) = cursorX;
    *(double*)(*env)->GetDirectBufferAddress(env, ypos) = cursorY;
}

JNIEXPORT void JNICALL
Java_org_lwjgl_glfw_GLFW_nglfwGetCursorPosA(JNIEnv *env, jclass clazz, jlong window,
                                            jdoubleArray xpos, jdoubleArray ypos) {
    (void)clazz;
    (void)window;
    (*env)->SetDoubleArrayRegion(env, xpos, 0,1, &cursorX);
    (*env)->SetDoubleArrayRegion(env, ypos, 0,1, &cursorY);
}

JNIEXPORT void JNICALL
Java_org_lwjgl_glfw_GLFW_glfwSetCursorPos(JNIEnv *env, jclass clazz, jlong window, jdouble xpos,
                                          jdouble ypos) {
    (void)env;
    (void)clazz;
    (void)window;
    cLastX = cursorX = xpos;
    cLastY = cursorY = ypos;
}

void sendData(short type, int i1, int i2, short i3, short i4) {
    os_unfair_lock_lock(&eventLock);
    size_t counter = atomic_load_explicit(&eventCounter, memory_order_relaxed);
    if (counter < 7999) {
        GLFWInputEvent *event = &events[counter++];
        event->type = type;
        event->i1 = i1;
        event->i2 = i2;
        event->i3 = i3;
        event->i4 = i4;
    }
    atomic_store_explicit(&eventCounter, counter, memory_order_release);
    os_unfair_lock_unlock(&eventLock);
}

void sendDataFloat(short type, float i1, float i2, short i3, short i4) {
    os_unfair_lock_lock(&eventLock);
    size_t counter = atomic_load_explicit(&eventCounter, memory_order_relaxed);
    if (counter < 7999) {
        GLFWInputEvent *event = &events[counter++];
        event->type = type;
        event->f1 = i1;
        event->f2 = i2;
        event->i3 = i3;
        event->i4 = i4;
    }
    atomic_store_explicit(&eventCounter, counter, memory_order_release);
    os_unfair_lock_unlock(&eventLock);
}

void closeGLFWWindow(void) {
    NSLog("Closing GLFW window");
    exit(-1);
}

const int hotbarKeys[9] = {
    GLFW_KEY_1, GLFW_KEY_2, GLFW_KEY_3,
    GLFW_KEY_4, GLFW_KEY_5, GLFW_KEY_6,
    GLFW_KEY_7, GLFW_KEY_8, GLFW_KEY_9
};
int mcscale(CGFloat input) {
    return (int)(guiScale * input);
}
// x/y arrive as a fraction of the surface times the game window size,
// the same units Minecraft draws its GUI in (see cursorPosForSurfacePoint
// in SurfaceViewController). resolutionScale must not enter here: it
// carries the dynamic-resolution scale, while the Vulkan window stays at
// the profile resolution, so on iPad the bar came out wider than the one
// on screen and taps landed on the wrong slot.
int callback_SurfaceViewController_touchHotbar(CGFloat x, CGFloat y) {
    if (isGrabbing == JNI_FALSE || windowWidth <= 0 || windowHeight <= 0 || guiScale <= 0) {
        return -1;
    }

    int barHeight = mcscale(20);
    int barY = windowHeight - barHeight;
    if (y < barY) return -1;

    int barWidth = mcscale(180);
    int barX = (windowWidth / 2) - (barWidth / 2);
    if (x < barX || x >= barX + barWidth) return -1;

    return hotbarKeys[(int) MathUtils_map(x, barX, barX + barWidth, 0, 9)];
}

JNIEXPORT jstring JNICALL Java_org_lwjgl_glfw_CallbackBridge_nativeClipboard(JNIEnv* env, jclass clazz, jint action, jstring copySrc) {
    (void)clazz;
    NSDebugLog("Debug: Clipboard access is going on\n");
    return UIKit_accessClipboard(env, action, copySrc);
}

JNIEXPORT void JNICALL Java_org_lwjgl_glfw_CallbackBridge_nativeSetGrabbing(JNIEnv* env, jclass clazz, jboolean grabbing, jfloat xset, jfloat yset) {
    (void)env;
    (void)clazz;
    (void)xset;
    (void)yset;
    isGrabbing = grabbing;

    if (grabbing) {
        msg_void(cls_id("MinecraftOptionUtils", "sharedInstance"), "updateMCGuiScale");
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        // UIWindow.mainWindow is the UIKit+hook category property;
        // its rootViewController is the SurfaceViewController
        id vc = msg_id(msg_id((id)objc_getClass("UIWindow"), "mainWindow"), "rootViewController");
        msg_void(vc, "updateGrabState");
    });
}

JNIEXPORT jlong JNICALL Java_org_lwjgl_glfw_CallbackBridge_nativeGetCocoaView(
    JNIEnv* env,
    jclass clazz,
    jlong window
) {
    (void)env;
    (void)clazz;
    (void)window;
    id surface = cls_id("SurfaceViewController", "surface"); // GameSurfaceView *

    if (surface == nil) {
        return (jlong)0;
    }

    return (jlong)(uintptr_t)surface;
}

JNIEXPORT jboolean JNICALL Java_org_lwjgl_glfw_CallbackBridge_nativeIsGrabbing(JNIEnv* env, jclass clazz) {
    (void)env;
    (void)clazz;
    return isGrabbing;
}

void CallbackBridge_nativeSetInputReady(BOOL inputReady) {
    isInputReady = inputReady;
    if (inputReady) {
        if (GLFW_invoke_FramebufferSize) {
            hackFix18LWJGL(GLFW_invoke_FramebufferSize);
            GLFW_invoke_FramebufferSize((void*) showingWindow, windowWidth, windowHeight);
        }
        if (GLFW_invoke_WindowSize) {
            GLFW_invoke_WindowSize((void*) showingWindow, windowWidth, windowHeight);
        }
    }
}

BOOL CallbackBridge_nativeSendChar(jchar codepoint /* jint codepoint */) {
    if (AmethystSDL3InputActive()) {
        AmethystSDL3ForwardInput(AM_SDL_INPUT_CHAR, codepoint, 0, 0, 0, 0, 0);
        return YES;
    }
    if (GLFW_invoke_Char && isInputReady) {
        if (isUseStackQueueCall) {
            sendData(EVENT_TYPE_CHAR, codepoint, 0, 0, 0);
        } else {
            GLFW_invoke_Char((void*) showingWindow, (unsigned int) codepoint);
        }
        return YES;
    }
    return NO;
}

BOOL CallbackBridge_nativeSendCharMods(jchar codepoint, int mods) {
    if (AmethystSDL3InputActive()) {
        AmethystSDL3ForwardInput(AM_SDL_INPUT_CHAR, codepoint, 0, 0, 0, 0, 0);
        return YES;
    }
    // Accept either CharMods or Char as targets — fall back to Char when necessary
    if ((GLFW_invoke_CharMods || GLFW_invoke_Char) && isInputReady) {
        if (isUseStackQueueCall) {
            sendData(EVENT_TYPE_CHAR_MODS, (unsigned int) codepoint, mods, 0, 0);
        } else {
            if (GLFW_invoke_CharMods) {
                GLFW_invoke_CharMods((void*) showingWindow, codepoint, mods);
            } else {
                GLFW_invoke_Char((void*) showingWindow, (unsigned int) codepoint);
            }
        }
        return YES;
    }
    return NO;
}
BOOL CallbackBridge_nativeSendText(id text) { // NSString * in utils.h
    unsigned long length = msg_ulong(text, "length");
    if (length == 0) return NO;
    if (AmethystSDL3InputActive()) {
        // One SDL_EVENT_TEXT_INPUT carrying the whole string.
        AmethystSDL3ForwardText(text);
        return YES;
    }
    // GLFW path: the event queue holds 8000 entries and drains every poll,
    // so feed it in slices the queue can absorb between frames is not
    // possible from here (this runs synchronously); chars past the queue
    // are dropped by sendData as before. Normal pastes fit easily.
    BOOL sent = NO;
    for (unsigned long i = 0; i < length; i++) {
        unsigned short theChar = msg_ushort_ulong(text, "characterAtIndex:", i);
        if (isUseStackQueueCall) {
            sent = CallbackBridge_nativeSendCharMods(theChar, 0) || sent;
        } else {
            sent = CallbackBridge_nativeSendChar(theChar) || sent;
        }
    }
    return sent;
}

void CallbackBridge_nativeSendCursorPos(char event, CGFloat x, CGFloat y) {
    if (AmethystSDL3InputActive()) {
        RenderSurfaceGeometry geometry;
        if (!isGrabbing && AMReadVulkanGeometry(&geometry)) {
            // Absolute UIKit positions arrive in UIKit scale * resolution units.
            // Use the same point size as the SDL window for the input fraction.
            double inputScale = geometry.screenScale * geometry.resolutionScale;
            AmethystSDL3ForwardInput(AM_SDL_INPUT_CURSOR, event, 1, 0, 0,
                (float)(x / (geometry.logicalWidth * inputScale)),
                (float)(y / (geometry.logicalHeight * inputScale)));
            return;
        }
        if (!isGrabbing && windowWidth > 0 && windowHeight > 0) {
            // absolute position: send it as a 0..1 fraction of the game window, java scales it to
            // whatever size SDL reports for its window (b=1 means normalized)
            AmethystSDL3ForwardInput(AM_SDL_INPUT_CURSOR, event, 1, 0, 0, (float)(x / windowWidth), (float)(y / windowHeight));
            return;
        }
        // grabbed (camera): send the raw pixel deltas, same units the old GLFW path gave minecraft.
        // dividing by the screen scale made the camera ~3x slower than before
        AmethystSDL3ForwardInput(AM_SDL_INPUT_CURSOR, event, 0, 0, 0, (float)x, (float)y);
        return;
    }
    if (!GLFW_invoke_CursorPos || !isInputReady) return;

    switch (event) {
        case ACTION_DOWN:
        case ACTION_UP:
            if (!isGrabbing) {
                cursorX = x;
                cursorY = y;
            }
            break;

        case ACTION_MOVE:
            if (isGrabbing) {
                cursorX += x - cLastX;
                cursorY += y - cLastY;
            } else {
                cursorX = x;
                cursorY = y;
            }
            break;

        case ACTION_MOVE_MOTION:
            cursorX += x;
            cursorY += y;
            break;
    }

    if (!isUseStackQueueCall) {
        GLFW_invoke_CursorPos((void*) showingWindow, (double) cursorX, (double) cursorY);
    }
}

// Tracked modifier state is authoritative. Callers used to pass UIKey
// modifierFlags and, when nonzero, this state was never updated, so a
// Shift release whose flags still carried Shift left the game thinking
// Shift stayed held (stuck shift-click/sneak in 26.2+). Left and right
// keys are tracked separately so releasing one does not clear the other.
// For ordinary keys the caller's flags are still trusted and synced in,
// which covers a modifier pressed before the game started listening.
static int updateKeyModifiers(int key, int action, int passedMods) {
    static int heldMods; // private bits: L/R shift, ctrl, alt, super
    int bit = 0;
    switch (key) {
        case GLFW_KEY_LEFT_SHIFT:    bit = 1 << 0; break;
        case GLFW_KEY_RIGHT_SHIFT:   bit = 1 << 1; break;
        case GLFW_KEY_LEFT_CONTROL:  bit = 1 << 2; break;
        case GLFW_KEY_RIGHT_CONTROL: bit = 1 << 3; break;
        case GLFW_KEY_LEFT_ALT:      bit = 1 << 4; break;
        case GLFW_KEY_RIGHT_ALT:     bit = 1 << 5; break;
        case GLFW_KEY_LEFT_SUPER:    bit = 1 << 6; break;
        case GLFW_KEY_RIGHT_SUPER:   bit = 1 << 7; break;
        default: break;
    }
    if (bit != 0) {
        if (action) {
            heldMods |= bit;
        } else {
            heldMods &= ~bit;
        }
    } else if (key != 0) {
        // Ordinary key: sync shift/ctrl/alt from the caller's flags.
        // A zero passedMods from on-screen controls must not clear a
        // physically held modifier, so only sync when flags were given
        // or on release of a key that was pressed with flags.
        if (passedMods != 0) {
            // Keep whichever side is already tracked; only add the left
            // bit when neither side is known, and clear both sides when
            // the flags say the modifier is not held.
            if (passedMods & GLFW_MOD_SHIFT) {
                if (!(heldMods & 0x03)) heldMods |= 1 << 0;
            } else {
                heldMods &= ~0x03;
            }
            if (passedMods & GLFW_MOD_CONTROL) {
                if (!(heldMods & 0x0C)) heldMods |= 1 << 2;
            } else {
                heldMods &= ~0x0C;
            }
            if (passedMods & GLFW_MOD_ALT) {
                if (!(heldMods & 0x30)) heldMods |= 1 << 4;
            } else {
                heldMods &= ~0x30;
            }
        }
    }
    int mods = 0;
    if (heldMods & 0x03) mods |= GLFW_MOD_SHIFT;
    if (heldMods & 0x0C) mods |= GLFW_MOD_CONTROL;
    if (heldMods & 0x30) mods |= GLFW_MOD_ALT;
    if (heldMods & 0xC0) mods |= GLFW_MOD_SUPER;
    // Lock keys come from the caller's flags; they are states, not holds.
    mods |= passedMods & (GLFW_MOD_CAPS_LOCK | GLFW_MOD_NUM_LOCK);
    return mods;
}

void CallbackBridge_nativeSendKey(int key, int scancode, int action, int mods) {
    mods = updateKeyModifiers(key, action, mods);
    if (AmethystSDL3InputActive()) {
        // no return: the ctrl -> super duplication below still applies
        AmethystSDL3ForwardInput(AM_SDL_INPUT_KEY, key, scancode, action, mods, 0, 0);
    }
    if (GLFW_invoke_Key && isInputReady) {
        if (keyDownBuffer == NULL) ensureGLFWBridge();
        if (keyDownBuffer != NULL) keyDownBuffer[MAX(0, key-31)]=(jbyte)action;

        if (isUseStackQueueCall) {
            sendData(EVENT_TYPE_KEY, key, scancode, action, mods);
        } else {
            GLFW_invoke_Key((void*) showingWindow, key, scancode, action, mods);
        }
    }

    // On macOS, Minecraft expects the Command key
    if (key == GLFW_KEY_LEFT_CONTROL) {
        CallbackBridge_nativeSendKey(GLFW_KEY_LEFT_SUPER, 0, action, mods);
    } else if (key == GLFW_KEY_RIGHT_CONTROL) {
        CallbackBridge_nativeSendKey(GLFW_KEY_RIGHT_SUPER, 0, action, mods);
    }
}

void CallbackBridge_nativeSendMouseButton(int button, int action, int mods) {
    if (AmethystSDL3InputActive()) {
        AmethystSDL3ForwardInput(AM_SDL_INPUT_BUTTON, button, action, 0, 0, 0, 0);
        return;
    }
    if (isInputReady) {
        if (button == -1) {
        } else if (GLFW_invoke_MouseButton) {
            if (mods == 0) {
                mods = updateKeyModifiers(0, action, 0);
            }

            if (isUseStackQueueCall) {
                sendData(EVENT_TYPE_MOUSE_BUTTON, button, action, mods, 0);
            } else {
                GLFW_invoke_MouseButton((void*) showingWindow, button, action, mods);
            }
        }
    }
}

void CallbackBridge_nativeSendScreenSize(int width, int height) {
    windowWidth = width;
    windowHeight = height;

    // SDL path: lets java pick up a resolution change made while the game is running
    AmethystSDL3ForwardInput(AM_SDL_INPUT_SCREEN, width, height, 0, 0, 0, 0);

    if (isInputReady) {
        if (GLFW_invoke_FramebufferSize) {
            if (isUseStackQueueCall) {
                sendData(EVENT_TYPE_FRAMEBUFFER_SIZE, width, height, 0, 0);
            } else {
                GLFW_invoke_FramebufferSize((void*) showingWindow, width, height);
            }
        }
        if (GLFW_invoke_WindowSize) {
            if (isUseStackQueueCall) {
                sendData(EVENT_TYPE_WINDOW_SIZE, width, height, 0, 0);
            } else {
                GLFW_invoke_WindowSize((void*) showingWindow, width, height);
            }
        }
    }
}

void CallbackBridge_nativeSendScroll(CGFloat xoffset, CGFloat yoffset) {
    if (AmethystSDL3InputActive()) {
        AmethystSDL3ForwardInput(AM_SDL_INPUT_SCROLL, 0, 0, 0, 0, (float)xoffset, (float)yoffset);
        return;
    }
    if (GLFW_invoke_Scroll && isInputReady) {
        if (isUseStackQueueCall) {
            sendDataFloat(EVENT_TYPE_SCROLL, xoffset, yoffset, 0, 0);
        } else {
            GLFW_invoke_Scroll((void*) showingWindow, (double) xoffset, (double) yoffset);
        }
    }
}

JNIEXPORT void JNICALL Java_org_lwjgl_glfw_GLFW_nglfwSetShowingWindow(JNIEnv* env, jclass clazz, jlong window) {
    (void)env;
    (void)clazz;
    showingWindow = (long) window;
}

void CallbackBridge_pauseGameIfNeed(void) {
    if (isGrabbing) {
        CallbackBridge_nativeSendKey(GLFW_KEY_ESCAPE, 0, 1, 0);
        CallbackBridge_nativeSendKey(GLFW_KEY_ESCAPE, 0, 0, 0);
    }
}
