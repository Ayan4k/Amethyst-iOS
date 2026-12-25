// SwiftInterop.c — pure C replacement for SwiftInterop.m.
// Declarations for Swift callers stay in SwiftInterop.h (bridging header);
// this file deliberately does NOT include SwiftInterop.h or utils.h:
// both import Foundation/UIKit and use Objective-C syntax (@interface,
// NSString *, blocks), which a C compiler cannot parse. The types below
// are the exact C ABI equivalents (BOOL is signed char, NSString * /
// NSException * are object pointers, a block is a pointer whose invoke
// function sits at offset 16), so every symbol keeps its name, type size
// and behaviour. Bodies are verbatim from SwiftInterop.m wherever the
// original was already C; the Objective-C pieces are translated as noted
// per function.
//
// Build note: the project-wide CMAKE_C_FLAGS contain "-fobjc-arc -ObjC",
// which would compile this file as Objective-C despite the .c suffix.
// It must be overridden per-file (e.g. COMPILE_OPTIONS "-x;c;-fno-objc-arc")
// for this to actually be C. See the integration notes handed to the parent.

#include <assert.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <libgen.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/types.h>
#include <unistd.h>

#include <CoreFoundation/CoreFoundation.h>
#include <objc/message.h> // objc_msgSend (UIKit+hook constructor below)
#include <objc/objc.h>
#include <objc/runtime.h>

#include <mach/arm/thread_status.h>
#include <mach/exception_types.h>
#include <mach/mach.h>
#include <mach/thread_status.h>

#include "config.h"
#include "jni.h" // jint/jboolean for the JLI_Launch_func typedef below
// environ.h is pure C once BOOL/bool/uint64_t are defined (above). Keeping
// the include preserves this translation unit's tentative definitions of
// the environ globals (appIsForeground, hwRedirectOrig/Target, events, ...)
// exactly as SwiftInterop.m provided them via utils.h; they merge with the
// other includers via -fcommon, as before.
#include "environ.h"
#include "external/mach/mach_excServer.h"

// C ABI stand-ins for the Foundation types used in SwiftInterop.h.
typedef struct objc_object NSString;
typedef struct objc_object NSException;
typedef struct objc_object UIViewController;

// Pieces of utils.h / SwiftInterop.h this file needs, repeated in C form
// (utils.h itself imports UIKit and cannot be included from C).
typedef enum {
    JIT_FLAG_IS_IOS_26 = 1 << 0,
    JIT_FLAG_FORCE_MIRRORED = 1 << 1,
    JIT_FLAG_HAS_TXM = 1 << 2,
} JITFlags;
bool DeviceHasJITFlags(JITFlags flags); // utils.h / Swift Bool
bool PLPatchMachOPlatformForFile(const char *path); // utils.h (definition returns BOOL; same 1-byte ABI)
const char *amethystMcmetalPath(const char *path);

// JavaLauncher.h / SwiftInterop.h typedef, verbatim (jni.h types).
typedef jint JLI_Launch_func(int argc, const char **argv,
        int jargc, const char **jargv,
        int appclassc, const char **appclassv,
        const char *fullversion,
        const char *dotversion,
        const char *pname,
        const char *lname,
        jboolean javaargs,
        jboolean cpwildcard,
        jboolean javaw,
        jint ergo);

// ---- amethystTryCatch ----
// Swift cannot catch NSException, and neither can plain C through any
// public API: objc_exception_try_enter/exit (the setjmp-based runtime
// entry points) exist only for the fragile/x86 ABI and are not exported
// for arm64, where Objective-C exceptions are zero-cost and driven by
// __objc_personality_v0 + an LSDA landing pad. So this one function is
// hand-written arm64 assembly replicating exactly what clang emitted for
// the original
//     @try { block(); return nil; } @catch (NSException *e) { return e; }
// including the NSException type-table entry (other thrown objects still
// propagate; the entry is _OBJC_EHTYPE_$_NSException@GOT minus a label
// at the entry itself, exactly as clang emits it -- subtracting the
// ttbase label after the entry is an unsupported relocation, which is
// what failed Test build 138), objc_begin_catch/objc_end_catch, and
// the ARC ownership of
// the return value (retain inside the catch, autorelease-return after
// objc_end_catch, i.e. the +0 result Swift/ARC callers expect).
// The block argument is invoked through its invoke pointer at offset 16,
// which is what block() compiled to. This is the one piece that must be
// exercised with a throwing block on device before it is trusted.
#if defined(__arm64__)
__asm__(
    "	.section	__TEXT,__text,regular,pure_instructions\n"
    "	.globl	_amethystTryCatch\n"
    "	.p2align	2\n"
    "_amethystTryCatch:\n"
    "L_amethystTryCatch_begin:\n"
    "	.cfi_startproc\n"
    "	.cfi_personality 155, ___objc_personality_v0\n"
    "	.cfi_lsda 16, L_amethystTryCatch_exception\n"
    "	stp	x29, x30, [sp, #-32]!\n"
    "	.cfi_def_cfa_offset 32\n"
    "	.cfi_offset w30, -24\n"
    "	.cfi_offset w29, -32\n"
    "	mov	x29, sp\n"
    "	.cfi_def_cfa w29, 32\n"
    "L_amethystTryCatch_try_begin:\n"
    "	ldr	x8, [x0, #16]\n"
    "	blr	x8\n"
    "L_amethystTryCatch_try_end:\n"
    "	mov	x0, #0\n"
    "	ldp	x29, x30, [sp], #32\n"
    "	ret\n"
    "L_amethystTryCatch_catch:\n"
    "	bl	_objc_begin_catch\n"
    "	str	x0, [x29, #16]\n"
    "	bl	_objc_retain\n"
    "	bl	_objc_end_catch\n"
    "	ldr	x0, [x29, #16]\n"
    "	bl	_objc_autoreleaseReturnValue\n"
    "	mov	sp, x29\n"
    "	ldp	x29, x30, [sp], #32\n"
    "	ret\n"
    "	.cfi_endproc\n"
    "	.section	__TEXT,__gcc_except_tab\n"
    "	.p2align	2\n"
    "L_amethystTryCatch_exception:\n"
    "	.byte	255\n"	/* LPStart encoding: omit (function start) */
    "	.byte	155\n"	/* TType encoding: indirect pcrel sdata4 */
    "	.uleb128 L_amethystTryCatch_ttbase-L_amethystTryCatch_exception-3\n"
    "	.byte	1\n"	/* call-site encoding: uleb128 */
    "	.uleb128 L_amethystTryCatch_cst_end-L_amethystTryCatch_cst_begin\n"
    "L_amethystTryCatch_cst_begin:\n"
    "	.uleb128 L_amethystTryCatch_try_begin-L_amethystTryCatch_begin\n"
    "	.uleb128 L_amethystTryCatch_try_end-L_amethystTryCatch_try_begin\n"
    "	.uleb128 L_amethystTryCatch_catch-L_amethystTryCatch_begin\n"
    "	.uleb128 1\n"	/* action record 1 */
    "L_amethystTryCatch_cst_end:\n"
    "	.byte	1\n"	/* type index 1: NSException */
    "	.byte	0\n"	/* no further action records */
    "	.p2align	2\n"
    "L_amethystTryCatch_ttentry:\n"
    "	.long	_OBJC_EHTYPE_$_NSException@GOT-L_amethystTryCatch_ttentry\n"
    "L_amethystTryCatch_ttbase:\n"
    // Weak definition of the NSException ehtype, byte-for-byte what
    // clang emits in a TU that catches NSException (no .m file is
    // left to emit it, and Foundation does not export it). It
    // coalesces with any other definition at link time.
    "	.section	__TEXT,__objc_classname,cstring_literals\n"
    "L_amethystTryCatch_classname:\n"
    "	.asciz	\"NSException\"\n"
    "	.section	__DATA,__data\n"
    "	.globl	_OBJC_EHTYPE_$_NSException\n"
    "	.weak_definition	_OBJC_EHTYPE_$_NSException\n"
    "	.p2align	3\n"
    "_OBJC_EHTYPE_$_NSException:\n"
    "	.quad	_objc_ehtype_vtable+16\n"
    "	.quad	L_amethystTryCatch_classname\n"
    "	.quad	_OBJC_CLASS_$_NSException\n"
    "	.section	__TEXT,__text,regular,pure_instructions\n");
#else
#error "amethystTryCatch landing pad is arm64-only (the app target is arm64-apple-ios)"
#endif
// Declaration only; the definition is the assembly above. The Swift-facing
// declaration in SwiftInterop.h is NSException *amethystTryCatch(void (^)(void)).
NSException *amethystTryCatch(void *block);

// config.h macros wrapped as constants. CFSTR constant strings are
// toll-free bridged to NSString and immortal, like the @"..." literals
// they replace.
NSString *const AMConfigType = (NSString *)CFSTR(CONFIG_TYPE);
NSString *const AMConfigBranch = (NSString *)CFSTR(CONFIG_BRANCH);
NSString *const AMConfigCommit = (NSString *)CFSTR(CONFIG_COMMIT);

const void *const PLPrefSectionAssociatedKey = (const void *)CFSTR("section");
const void *const PLPrefKeyAssociatedKey = (const void *)CFSTR("key");
const void *const PLPrefItemAssociatedKey = (const void *)CFSTR("item");

const bool AMConfigRelease = CONFIG_RELEASE; // SwiftInterop.h: extern const bool

// ---- utils.m / main.m / main_hook.m pieces ----
// Bodies verbatim from SwiftInterop.m (which took them verbatim from
// utils.m / main.m / main_hook.m at 83c3d0d); symbols and log strings
// unchanged. utils.h redefines NSLog to customNSLog for its includers;
// this file does not include utils.h and does not use NSLog.

// Tentative definitions used to live in utils.h (merged via -fcommon);
// utils.h now declares them extern and this is the one definition.
bool debugLogEnabled, isJailbroken; // utils.h/Swift: bool/Bool, not BOOL

// C globals Swift cannot define, declared for Swift in SwiftInterop.h
// (and, for tmpRootVC, in ios_uikit_bridge.h). Types are the exact C
// ABI equivalents of the SwiftInterop.h declarations: CGFloat is
// double on arm64, UIViewController * is an object pointer (Swift
// retains/releases it on assignment through the imported global,
// as the original ARC __strong global did).
bool leftShiftHeld;
double lastXValue; // CGFloat in SwiftInterop.h
double lastYValue; // CGFloat in SwiftInterop.h
volatile bool AMControllerPassthrough; // sdl3_hook.c: extern volatile bool
UIViewController *tmpRootVC;

bool amethystAppIsForeground(void) {
    return __atomic_load_n(&appIsForeground, __ATOMIC_ACQUIRE);
}

void amethystSetAppIsForeground(bool foreground) {
    __atomic_store_n(&appIsForeground, foreground, __ATOMIC_RELEASE);
}

uint64_t amethystHWRedirectOrig(int index) {
    return hwRedirectOrig[index];
}

uint64_t amethystHWRedirectTarget(int index) {
    return hwRedirectTarget[index];
}

// customNSLog (utils.m): C-variadic. NSString initWithFormat:arguments:
// is CFStringCreateWithFormatAndArguments underneath; %@ and the other
// format specifiers behave identically, and the result is printed with
// the same trailing-newline rule.
void customNSLog(const char *file, int lineNumber, const char *functionName, NSString *format, ...)
{
    (void)file;
    (void)lineNumber;
    (void)functionName;
    va_list ap;
    va_start(ap, format);
    CFStringRef body = format
        ? CFStringCreateWithFormatAndArguments(NULL, NULL, (CFStringRef)format, ap)
        : NULL;
    va_end(ap);
    if (body) {
        CFIndex maxSize = CFStringGetMaximumSizeForEncoding(
                              CFStringGetLength(body), kCFStringEncodingUTF8) + 1;
        char *utf8 = malloc((size_t)maxSize);
        if (utf8 && CFStringGetCString(body, utf8, maxSize, kCFStringEncodingUTF8)) {
            printf("%s", utf8);
        }
        free(utf8);
        CFRelease(body);
    }
    if (!format || !CFStringHasSuffix((CFStringRef)format, CFSTR("\n"))) {
        printf("\n");
    }
}

// Naked-asm JIT trampolines (utils.m): Swift has no naked functions or
// inline asm. The brk immediates / x16 selectors are the JIT protocol;
// do not change them.
__attribute__((noinline,optnone,naked))
void* JIT26CreateRegionLegacy(size_t len) {
    asm("brk #0x69 \n"
        "ret");
}
__attribute__((noinline,optnone,naked))
void* JIT26PrepareRegion(void *addr, size_t len) {
    asm("mov x16, #1 \n"
        "brk #0xf00d \n"
        "ret");
}
__attribute__((noinline,optnone,naked))
void BreakSendJITScript(char* script, size_t len) {
   asm("mov x16, #2 \n"
       "brk #0xf00d \n"
       "ret");
}
__attribute__((noinline,optnone,naked))
void JIT26SetDetachAfterFirstBr(bool value) { // utils.h: bool
   asm("mov x16, #3 \n"
       "brk #0xf00d \n"
       "ret");
}
__attribute__((noinline,optnone,naked))
void JIT26PrepareRegionForPatching(void *addr, size_t size) {
   asm("mov x16, #4 \n"
       "brk #0xf00d \n"
       "ret");
}

// hooked_open (main_hook.m): C-variadic. The NSString stringWithFormat:
// path becomes a snprintf into a PATH_MAX buffer (a longer path would
// fail open() with ENAMETOOLONG either way).
int (*orig_open)(const char *path, int oflag, ...);

int hooked_open(const char *path, int oflag, ...) {
    va_list args;
    va_start(args, oflag);
    mode_t mode = va_arg(args, int);
    va_end(args);
    if (path && !strcmp(path, "/etc/resolv.conf")) {
        const char *home = getenv("AME_HOME");
        char resolvPath[PATH_MAX];
        // NSString stringWithFormat: prints a NULL %s as "(null)".
        snprintf(resolvPath, sizeof(resolvPath), "%s/resolv.conf",
                 home ? home : "(null)");
        return orig_open(resolvPath, oflag, mode);
    }

    return orig_open(path, oflag, mode);
}

void *amethystHookedOpenPtr(void) {
    return (void *)hooked_open;
}

void *hooked_dlopen(const char *path, int mode);
void *amethystHookedDlopenPtr(void) {
    return (void *)hooked_dlopen;
}

void **amethystOrigOpenSlot(void) {
    return (void **)&orig_open;
}

// hooked_dlopen / hooked_dlopen_26_ppl (main_hook.m): the musttail
// calls preserve the original caller's return address, which dyld uses
// for @loader_path resolution and which hooked_dlopen_26_ppl reads via
// __builtin_return_address(0). Swift cannot express musttail, so these
// two stay here verbatim; the libmcmetal decision is Swift
// (amethystMcmetalPath in main_hook.swift). orig_dlopen and excPort
// are defined here (declared for Swift in SwiftInterop.h;
// main_hook.swift passes &orig_dlopen to fishhook).
void* (*orig_dlopen)(const char* path, int mode);
mach_port_t excPort;
void *hooked_dlopen_26_ppl(const char *path, int mode);

void* hooked_dlopen(const char* path, int mode) {
    const char *mc = amethystMcmetalPath(path);
    if (mc) return orig_dlopen(mc, mode);
    BOOL shouldUseDyldBypass26PPL = NO;
    if (DeviceHasJITFlags(JIT_FLAG_FORCE_MIRRORED)) {
        shouldUseDyldBypass26PPL = hwRedirectOrig[0] && !DeviceHasJITFlags(JIT_FLAG_HAS_TXM);
    }
    // Only patch Mach-O and use dyld bypass dylib is in the home dir
    // or tmp dir: LiveContainer makes a symlink to its own tmp dir so checking home dir alone would fail
    const char *home = getenv("HOME");
    const char *tmp = getenv("TMPDIR");
    char fullpath[PATH_MAX];
    BOOL shouldUseDyldBypass = path && realpath(path, fullpath) && (strstr(fullpath, home) || strstr(fullpath, tmp));
    shouldUseDyldBypass26PPL &= shouldUseDyldBypass;
    if (shouldUseDyldBypass) {
        PLPatchMachOPlatformForFile(path);
    }
    if (shouldUseDyldBypass26PPL) {
        __attribute__((musttail)) return hooked_dlopen_26_ppl(path, mode);
    } else if (shouldUseDyldBypass) {
        /// Special case for LiveContainer multitask mode where it hooks dlopen to hook mmap, which will break this dyld bypass, so we redirect calls to the original dlopen.
        static void *(*sys_dlopen)(const char *, int);
        if(!sys_dlopen) sys_dlopen = dlsym(RTLD_NEXT, "dlopen");
        __attribute__((musttail)) return sys_dlopen(path, mode);
    } else {
        __attribute__((musttail)) return orig_dlopen(path, mode);
    }
}
// hack dlopen for non-TXM 26.x
void *exception_handler(void *unused) {
    mach_msg_server(mach_exc_server, sizeof(union __RequestUnion__catch_mach_exc_subsystem), excPort, MACH_MSG_OPTION_NONE);
    abort();
}
void *hooked_dlopen_26_ppl(const char *path, int mode) {
    if (!excPort) {
        mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &excPort);
        mach_port_insert_right(mach_task_self(), excPort, excPort, MACH_MSG_TYPE_MAKE_SEND);
        pthread_t thread;
        pthread_create(&thread, NULL, exception_handler, NULL);
    }

    // save old thread states
    exception_mask_t mask = EXC_MASK_BREAKPOINT;
    mach_msg_type_number_t masksCnt = 1;
    exception_handler_t handler = excPort;
    exception_behavior_t behavior = EXCEPTION_STATE | MACH_EXCEPTION_CODES;
    thread_state_flavor_t flavor = ARM_THREAD_STATE64;
    arm_debug_state64_t origDebugState;
    mach_port_t thread = mach_thread_self();
    thread_get_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origDebugState, &(mach_msg_type_number_t){ARM_DEBUG_STATE64_COUNT});
    thread_swap_exception_ports(thread, mask, handler, behavior, flavor, &mask, &masksCnt, &handler, &behavior, &flavor);
    assert(masksCnt == 1);

    // hook stuff. this will overwrite LiveContainer private container multitask's hook, we will load __TEXT using JIT inside
    arm_debug_state64_t hookDebugState = {0};
    for(int i = 0; i < 6 && hwRedirectOrig[i]; i++) {
        hookDebugState.__bvr[i] = (uint64_t)hwRedirectOrig[i];
        hookDebugState.__bcr[i] = 0x1e5;
    }
    thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&hookDebugState, ARM_DEBUG_STATE64_COUNT);

    // fixup @loader_path since we cannot use musttail here
    void *result;
    void *callerAddr = __builtin_return_address(0);
    struct dl_info info;
    if (path && !strncmp(path, "@loader_path/", 13) && dladdr(callerAddr, &info)) {
        char resolvedPath[PATH_MAX];
        snprintf(resolvedPath, sizeof(resolvedPath), "%s/%s", dirname((char *)info.dli_fname), path + 13);
        result = orig_dlopen(resolvedPath, mode);
    } else {
        result = orig_dlopen(path, mode);
    }

    // restore old thread states
    thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origDebugState, ARM_DEBUG_STATE64_COUNT);
    thread_swap_exception_ports(thread, mask, handler, behavior, flavor, &mask, &masksCnt, &handler, &behavior, &flavor);

    return result;
}

uint64_t amethystThreadState64GetPC(const void *state) {
    return arm_thread_state64_get_pc(*(const arm_thread_state64_t *)state);
}

void amethystThreadState64SetPCFPtr(void *state, uint64_t pc) {
    arm_thread_state64_set_pc_fptr(*(arm_thread_state64_t *)state, pc);
}

// init_checkForsubstrated (main.m): sysctl/kinfo_proc are not exposed
// to Swift. Verbatim body (return nil becomes return NO).
bool amethystCheckForSubstrated(void) {
    // Please kindly tell pwn20wnd that he sucks
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t miblen = 4;
    size_t size = 0;
    int st = sysctl(mib, miblen, NULL, &size, NULL, 0);
    if (st != 0) {
        // size is not valid when the sizing call fails; the loop
        // below would grow an uninitialized value.
        return false;
    }
    struct kinfo_proc * process = NULL;
    struct kinfo_proc * newprocess = NULL;
    do {
        size += size / 10;
        newprocess = realloc(process, size);
        if (!newprocess){
            if (process){
                free(process);
            }
            return false;
        }
        process = newprocess;
        st = sysctl(mib, miblen, process, &size, NULL, 0);
    } while (st == -1 && errno == ENOMEM);
    if (st == 0){
        if (size % sizeof(struct kinfo_proc) == 0){
            int nprocess = size / sizeof(struct kinfo_proc);
            if (nprocess){
                for (int i = nprocess - 1; i >= 0; i--){
                    if(strcmp(process[i].kp_proc.p_comm,"substrated") == 0) {
                        free(process);
                        return true;
                    }
                }
            }
        }
    }
    free(process);
    return false;
}

int ptrace(int, pid_t, caddr_t, int);

int amethystPtrace(int request, pid_t pid) {
    return ptrace(request, pid, 0, 0);
}

// ---- JavaLauncher.m / ZinkConfig.m pieces ----
// C globals Swift cannot export. pJLI_Launch was a tentative definition
// via JavaLauncher.h (merged via -fcommon; main reads/calls it, and
// JavaLauncher.swift assigns it from dlsym). ZinkPrefSection keeps its
// exact symbol and value from ZinkConfig.m (CFSTR toll-free bridged).
JLI_Launch_func *pJLI_Launch;
NSString *const ZinkPrefSection = (NSString *)CFSTR("zink");

// Mach exception-port calls from JavaLauncher.m, verbatim; the mach
// headers/constants are not exposed to Swift.
void amethystSetExceptionPortsBadAccess(void) {
    task_set_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS, 0,
                             EXCEPTION_DEFAULT, MACHINE_THREAD_STATE);
}

void amethystSetExceptionPortsAllExceptBreakpoint(void) {
    task_set_exception_ports(mach_task_self(), EXC_MASK_ALL & ~EXC_MASK_BREAKPOINT, 0,
                             EXCEPTION_DEFAULT, THREAD_STATE_NONE);
}

// ---- PLBackupManager.m +load (Swift cannot express +load) ----
// The original registered the world-backup reminder observer from
// +[PLBackupManager load]. Swift has no +load, so this constructor hops
// to the main queue (by then the Swift class is registered) and calls
// +[PLBackupManager registerWorldBackupReminder], which does the exact
// same one-time observer registration. dispatch_async_f is the C form of
// dispatch_async with a block; objc_getClass / sel_registerName /
// class_respondsToSelector on the metaclass are NSClassFromString /
// NSSelectorFromString / -[Class respondsToSelector:] underneath.
static void AMERegisterWorldBackupReminderOnMainQueue(void *context) {
    (void)context;
    Class backupManager = objc_getClass("PLBackupManager");
    SEL selector = sel_registerName("registerWorldBackupReminder");
    if (backupManager &&
        class_respondsToSelector(object_getClass((id)backupManager), selector)) {
        // performSelector on a class method returning void.
        IMP implementation =
            class_getMethodImplementation(object_getClass((id)backupManager), selector);
        ((void (*)(id, SEL))implementation)((id)backupManager, selector);
    }
}

__attribute__((constructor))
static void AMERegisterWorldBackupReminder(void) {
    dispatch_async_f(dispatch_get_main_queue(), NULL,
                     AMERegisterWorldBackupReminderOnMainQueue);
}

// ---- UIKit+hook.m constructor (moved from UIKit+hook.swift) ----
// Test build 135: swift-frontend crashed (signal 11, IRGen) emitting
// amInitHookUIKitConstructor; splitting it into small steps only moved
// the crash to amHookSetIdiom in Test build 136. The whole constructor
// (setIdiom + every swizzle) therefore lives here in plain C through
// the Objective-C runtime, with the exact same C symbols
// (init_hookUIKitConstructor, swizzle, swizzleClass,
// swizzleUIImageMethod), the same calls in the same order, and the
// same conditions. The hook_* methods themselves stay in
// UIKit+hook.swift; only the swizzling moved. No
// @_silgen_name("objc_msgSend") declaration and no @convention(c) IMP
// cast remain in UIKit+hook.swift: -[UIImage _imageWithSize:] is
// reached through ameImageWithSize below instead.
//
// UIUserInterfaceIdiom values (UIKit): unspecified -1, phone 0,
// pad 1, tv 2. userInterfaceIdiom returns NSInteger (long on arm64);
// the private setters take NSInteger too.
typedef struct objc_object UIImage;
typedef struct { double width; double height; } AMECGSize; // CGSize ABI

// LauncherPreferences.swift @_cdecl("getPrefBool"): takes an NSString *
// (borrowed, takeUnretainedValue) and returns Bool (1-byte ABI).
bool getPrefBool(NSString *key);

// Foundation's NSLog; the format is an NSString * like every other
// object pointer in this file. Declared here because Foundation.h
// cannot be included from C (see the top of this file).
void NSLog(NSString *format, ...);

static id AMECurrentDevice(void) {
    return ((id (*)(id, SEL))objc_msgSend)(
        (id)objc_getClass("UIDevice"), sel_registerName("currentDevice"));
}

static long AMEUserInterfaceIdiom(void) {
    return ((long (*)(id, SEL))objc_msgSend)(
        AMECurrentDevice(), sel_registerName("userInterfaceIdiom"));
}

void swizzle(Class cls, SEL originalAction, SEL swizzledAction) {
    Method originalMethod = class_getInstanceMethod(cls, originalAction);
    Method swizzledMethod = class_getInstanceMethod(cls, swizzledAction);
    // The Swift version force-unwrapped both methods; every pair
    // swizzled below exists, so the guard only avoids exchanging
    // NULL implementations if a future iOS removes one.
    if (originalMethod && swizzledMethod) {
        method_exchangeImplementations(originalMethod, swizzledMethod);
    }
}

void swizzleClass(Class cls, SEL originalAction, SEL swizzledAction) {
    Method originalMethod = class_getClassMethod(cls, originalAction);
    Method swizzledMethod = class_getClassMethod(cls, swizzledAction);
    if (originalMethod && swizzledMethod) {
        method_exchangeImplementations(originalMethod, swizzledMethod);
    }
}

void swizzleUIImageMethod(SEL originalAction, SEL swizzledAction) {
    Class cls = objc_getClass("UIImage");
    Method originalMethod = class_getInstanceMethod(cls, originalAction);
    Method swizzledMethod = class_getInstanceMethod(cls, swizzledAction);

    if (originalMethod && swizzledMethod) {
        method_exchangeImplementations(originalMethod, swizzledMethod);
    } else {
        CFStringRef originalName = CFStringCreateWithCString(
            NULL, sel_getName(originalAction), kCFStringEncodingUTF8);
        CFStringRef swizzledName = CFStringCreateWithCString(
            NULL, sel_getName(swizzledAction), kCFStringEncodingUTF8);
        NSLog((NSString *)CFSTR("[UIKit+hook] Warning: Could not swizzle UIImage methods (%@ and %@)"),
              (NSString *)originalName, (NSString *)swizzledName);
        CFRelease(originalName);
        CFRelease(swizzledName);
    }
}

// -[UIImage _imageWithSize:] for UIImageView.hook_setImage, with the
// same responds-to-selector guard the Swift IMP call had. The result
// follows the non-Create/Copy/New convention (autoreleased), exactly
// like the private method itself.
UIImage *ameImageWithSize(UIImage *image, AMECGSize size) {
    SEL selector = sel_registerName("_imageWithSize:");
    BOOL responds = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(
        (id)image, sel_registerName("respondsToSelector:"), selector);
    if (!responds) {
        return NULL;
    }
    return ((UIImage * (*)(id, SEL, AMECGSize))objc_msgSend)(
        (id)image, selector, size);
}

static void AMEHookSetIdiom(void) {
    long idiom = AMEUserInterfaceIdiom();
    CFStringRef key = CFStringCreateWithCString(NULL, "debug.debug_ipad_ui",
                                                kCFStringEncodingUTF8);
    bool debugIPadUI = getPrefBool((NSString *)key);
    CFRelease(key);
    if (debugIPadUI) {
        idiom = 1; // UIUserInterfaceIdiomPad
    }
    ((void (*)(id, SEL, long))objc_msgSend)(
        AMECurrentDevice(), sel_registerName("_setActiveUserInterfaceIdiom:"), idiom);
    id mainScreen = ((id (*)(id, SEL))objc_msgSend)(
        (id)objc_getClass("UIScreen"), sel_registerName("mainScreen"));
    ((void (*)(id, SEL, long))objc_msgSend)(
        mainScreen, sel_registerName("_setUserInterfaceIdiom:"), idiom);
}

static void AMEHookSwizzleImageView(void) {
    swizzle(objc_getClass("UIImageView"), sel_registerName("setImage:"),
            sel_registerName("hook_setImage:"));
}

static void AMEHookSwizzlePointer(void) {
    // Read after AMEHookSetIdiom, exactly like the Swift version: with
    // debug.debug_ipad_ui on, the idiom is pad here and this is skipped.
    if (AMEUserInterfaceIdiom() == 0) { // UIUserInterfaceIdiomPhone
        swizzle(objc_getClass("UIPointerInteraction"),
                sel_registerName("_updateInteractionIsEnabled"),
                sel_registerName("hook__updateInteractionIsEnabled"));
    }
}

static void AMEHookSwizzleImage(void) {
    // Add this line to swizzle the _imageWithSize: method
    swizzleUIImageMethod(sel_registerName("_imageWithSize:"),
                         sel_registerName("hook_imageWithSize:"));
}

static void AMEHookSwizzleTraitCollection(void) {
    // Category overrides in the original; see UIKit+hook.swift.
    swizzle(objc_getClass("UITraitCollection"),
            sel_registerName("horizontalSizeClass"),
            sel_registerName("hook_horizontalSizeClass"));
    swizzle(objc_getClass("UITraitCollection"),
            sel_registerName("verticalSizeClass"),
            sel_registerName("hook_verticalSizeClass"));
}

static void AMEHookSwizzleTV(void) {
    long idiom = AMEUserInterfaceIdiom();
    if (idiom != 2) { // UIUserInterfaceIdiomTV
        return;
    }
    if (idiom == 1) { // UIUserInterfaceIdiomPad; unreachable, as before
        // If you are about to test iPadOS idiom on tvOS, there's no better way for this
        // class_setSuperclass is deprecated; resolve it at runtime
        // instead of declaring it (the Swift version used a silgen_name
        // declaration for the same reason).
        Class (*setSuperclass)(Class, Class) =
            (Class (*)(Class, Class))dlsym(RTLD_DEFAULT, "class_setSuperclass");
        if (setSuperclass) {
            setSuperclass(objc_getClass("UITableConstants_Pad"),
                          objc_getClass("UITableConstants_TV"));
        }
    }
    swizzle(objc_getClass("UINavigationController"),
            sel_registerName("toolbar"), sel_registerName("hook_toolbar"));
    swizzle(objc_getClass("UINavigationController"),
            sel_registerName("setToolbar:"), sel_registerName("hook_setToolbar:"));
    swizzleClass(objc_getClass("UISwitch"),
                 sel_registerName("visualElementForTraitCollection:"),
                 sel_registerName("hook_visualElementForTraitCollection:"));
}

// utils.h declares init_hookUIKitConstructor(void); main.swift calls
// it during pre-init, after loadPreferences, exactly as before.
void init_hookUIKitConstructor(void) {
    AMEHookSetIdiom();
    AMEHookSwizzleImageView();
    AMEHookSwizzlePointer();
    AMEHookSwizzleImage();
    AMEHookSwizzleTraitCollection();
    AMEHookSwizzleTV();
}
