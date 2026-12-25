// SwiftInterop.h
// Declarations the Swift UI needs that used to live inside .m files or
// as preprocessor macros. Implemented in SwiftInterop.c (pure C).
#ifndef SwiftInterop_h
#define SwiftInterop_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <mach/mach.h> // mach_port_t for excPort below
#include "jni.h"

NS_ASSUME_NONNULL_BEGIN

// Swift cannot catch NSException. Runs the block and returns the
// exception it raised, or nil. Used by CustomControlsUtils.
NSException * _Nullable amethystTryCatch(void (^block)(void));

// config.h macros (CONFIG_TYPE/CONFIG_BRANCH/CONFIG_COMMIT) are not
// visible to Swift; these wrap them as constants.
extern NSString * const AMConfigType;
extern NSString * const AMConfigBranch;
extern NSString * const AMConfigCommit;
extern const bool AMConfigRelease;

// TYPE_* (installed/release/snapshot/...) are Swift constants in
// MinecraftResourceUtils.swift. They must not be macros here: object-like
// integer macros import into Swift as constants of the same name and
// collide with the Swift definitions.

// Associated-object keys whose values are the exact string literals the
// old Objective-C UI used, so any remaining ObjC reader finds them.
extern const void * const PLPrefSectionAssociatedKey;
extern const void * const PLPrefKeyAssociatedKey;
extern const void * const PLPrefItemAssociatedKey;

// C globals Swift cannot define (@_silgen_name does not apply to a
// var), defined once in SwiftInterop.c. leftShiftHeld/lastXValue/
// lastYValue were defined in input/ControllerInput.m and are shared
// by ControllerInput.swift and ControlJoystick.swift.
// AMControllerPassthrough is written by sdl3_hook.c, which declares
// it `extern volatile bool`; the definition in SwiftInterop.c is
// volatile too. It is declared non-volatile here because Swift has
// no volatile (the ABI is the same one byte); no C file includes
// this header, so the two declarations never meet in one TU.
extern bool leftShiftHeld;
extern CGFloat lastXValue;
extern CGFloat lastYValue;
extern bool AMControllerPassthrough;

// Declared `extern UIViewController* tmpRootVC;` in
// ios_uikit_bridge.h for C/ObjC callers; defined in SwiftInterop.c.
// Repeated here because ios_uikit_bridge.h is not in the bridging
// header (its function declarations would collide with the Swift
// @_cdecl definitions), while Swift still needs the global.
extern UIViewController * _Nullable tmpRootVC;

// main_hook.m globals used by the hooked_dlopen code in
// SwiftInterop.c, defined there. main_hook.swift passes
// &orig_dlopen to fishhook as the replaced-function slot.
extern mach_port_t excPort;
extern void * _Nullable (* _Nullable orig_dlopen)(const char * _Nullable path, int mode);

// The MemoryLimit bridge interface used to be declared inside
// LauncherPrefMemoryLimitViewController.m; the implementation is in
// the MemoryLimitBridge framework.
@interface AMEMemoryLimitBridge : NSObject
+ (instancetype)shared;
- (void)signInWithAppleID:(NSString *)appleID
                 password:(NSString *)password
  verificationCodeHandler:(void (^)(void (^reply)(NSString * _Nullable code)))handler
               completion:(void (^)(NSArray<NSDictionary<NSString *, NSString *> *> * _Nullable teams,
                                    NSString * _Nullable error))completion;
- (void)fetchAppIDsWithTeamIdentifier:(NSString *)teamIdentifier
                           completion:(void (^)(NSArray<NSDictionary<NSString *, NSString *> *> * _Nullable appIDs,
                                                NSString * _Nullable error))completion;
- (void)enableMemoryLimitWithAppIDIdentifier:(NSString *)appIDIdentifier
                                  completion:(void (^)(NSDictionary * _Nullable result,
                                                       NSString * _Nullable error))completion;
- (void)signOut;
@property(nonatomic) BOOL anisetteServerAuto;
@property(nonatomic, copy) NSString *anisetteServerURL;
@property(nonatomic, readonly, copy) NSString *anisetteAutoStartServerName;
- (NSArray<NSDictionary<NSString *, NSString *> *> *)anisetteServers;
- (void)refreshAnisetteServersWithCompletion:
    (void (^)(NSArray<NSDictionary<NSString *, NSString *> *> *servers))completion;
@end

// ---- utils.m / main.m / main_hook.m conversion (Swift) ----
// The pieces below stay in SwiftInterop.c because Swift cannot express
// them: naked-asm JIT trampolines, C-variadic functions (customNSLog,
// hooked_open), musttail dlopen hooks (the @loader_path caller-address
// semantics in hooked_dlopen_26_ppl depend on the tail call), the
// sysctl/kinfo_proc substrated check (not exposed to Swift), and the
// arm_thread_state64 pc accessors (C macros with pointer-auth masking).
// Everything else from those three files is Swift with @_cdecl keeping
// the exact C symbols declared in utils.h / environ.h.

// debugLogEnabled/isJailbroken are defined in SwiftInterop.c and
// declared extern in utils.h (imported before this header); do not
// redeclare them here.

// environ.h appIsForeground atomic access (render bridges read it with
// __atomic_load_n; Swift has no __atomic builtins).
bool amethystAppIsForeground(void);
void amethystSetAppIsForeground(bool foreground);

// environ.h hwRedirectOrig/hwRedirectTarget element access (C arrays
// import into Swift as tuples; main_hook.swift needs indexed reads).
uint64_t amethystHWRedirectOrig(int index);
uint64_t amethystHWRedirectTarget(int index);

// Naked-asm helper used by JIT26SendJITScript (utils.swift). The other
// naked trampolines keep their utils.h declarations and symbols.
void BreakSendJITScript(char *script, size_t len);

// fishhook (external/fishhook/fishhook.h is an empty submodule locally;
// layout is identical to struct rebinding there). Declared here so
// main_hook.swift can build the rebinding table without that header.
struct AMRebinding {
    const char *name;
    void *replacement;
    void **replaced;
};
int rebind_symbols(struct AMRebinding rebindings[], size_t rebindings_nel);

// hooked_open is C-variadic and orig_open is a variadic function
// pointer; neither is expressible in Swift. Both live in
// SwiftInterop.c; Swift gets their addresses for the rebinding table.
void *amethystHookedOpenPtr(void);
void *amethystHookedDlopenPtr(void);
void **amethystOrigOpenSlot(void);

// Implemented in main_hook.swift (@_cdecl), called by the musttail
// hooked_dlopen trampoline in SwiftInterop.c: returns the bundled
// libmcmetal path to substitute, or NULL to keep the requested path.
const char * _Nullable amethystMcmetalPath(const char * _Nullable path);

// main.m substrated check (sysctl KERN_PROC_ALL + kinfo_proc).
bool amethystCheckForSubstrated(void);

// ptrace is not declared in the iOS SDK headers Swift sees.
// request is PT_TRACE_ME (0) or PT_DETACH (11); pid 0 for PT_TRACE_ME.
int amethystPtrace(int request, pid_t pid);

// mach exception state pc accessors (arm_thread_state64_get_pc /
// arm_thread_state64_set_pc_fptr macros) for catch_mach_exception_*
// in main_hook.swift.
uint64_t amethystThreadState64GetPC(const void *state);
void amethystThreadState64SetPCFPtr(void *state, uint64_t pc);

// JavaLauncher.h declares pJLI_Launch with jni.h types; repeat the exact
// declaration so main.swift can call it (identical typedef + tentative
// declaration, merged by the linker). jni.h is included at the top,
// before NS_ASSUME_NONNULL_BEGIN, because clang forbids #include inside
// an assume_nonnull region. environ is NOT declared here: Darwin already
// exports it to Swift, and a second bridging declaration makes every
// unqualified use ambiguous (main.swift uses Darwin.environ; the config
// files use the Darwin one unqualified).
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
extern JLI_Launch_func * _Nullable pJLI_Launch;
static inline void ame_set_pJLI_Launch(void * _Nullable sym) { pJLI_Launch = (JLI_Launch_func *)sym; }


// ---- JavaLauncher.m / ZinkConfig.m conversion (Swift) ----
// pJLI_Launch (declared above) and ZinkPrefSection are C globals, which
// Swift cannot export; both are defined in SwiftInterop.c with their
// exact symbols/values. JavaLauncher.swift assigns pJLI_Launch from
// dlsym, exactly like JavaLauncher.m did.
extern NSString *const ZinkPrefSection;

// task_set_exception_ports / EXC_MASK_* / MACHINE_THREAD_STATE are not
// exposed to Swift. These wrap the two exact calls JavaLauncher.m made
// around the TXM/JIT26 setup.
void amethystSetExceptionPortsBadAccess(void);
void amethystSetExceptionPortsAllExceptBreakpoint(void);

// ---- UIKit+hook conversion (Swift) ----
// swizzle/swizzleClass/swizzleUIImageMethod and
// init_hookUIKitConstructor are defined in SwiftInterop.c with their
// exact C symbols (init_hookUIKitConstructor is declared in utils.h,
// which the bridging header imports, so it is not redeclared here).
// They moved to C because swift-frontend crashed in IRGen on the
// Swift versions (Test builds 135/136). Only ameImageWithSize needs
// a declaration here: UIImageView.hook_setImage calls it instead of
// the private -[UIImage _imageWithSize:], with the same
// responds-to-selector guard the Swift IMP call had.
UIImage * _Nullable ameImageWithSize(UIImage *image, CGSize size);

// ---- LauncherPreferences / PLProfiles / DownloadQueueManager ----
// Their C API (loadPreferences, getPrefBool, applyCustomTheme, ...) and
// the three *DidChangeNotification constants are defined in Swift
// (LauncherPreferences.swift / PLProfiles.swift /
// DownloadQueueManager.swift) under those exact names via @_cdecl/@objc,
// in the same module as every caller. They must NOT be redeclared here:
// a bridging declaration of the same name collides with the Swift
// definition (invalid redeclaration / ambiguous use), and no Objective-C
// or C caller remains (the pure-C bridges do not include this header).
// getEntitlementValue is likewise Swift-only (utils.swift wrapper over
// the @_cdecl ObjCBool original); declaring it here would duplicate it.

NS_ASSUME_NONNULL_END

#endif
