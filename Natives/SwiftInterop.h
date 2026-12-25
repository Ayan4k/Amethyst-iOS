// SwiftInterop.h
// Declarations the Swift UI needs that used to live inside .m files or
// as preprocessor macros. Implemented in SwiftInterop.m (stays ObjC).
#ifndef SwiftInterop_h
#define SwiftInterop_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <stdbool.h>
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

// TYPE_* macros from the old MinecraftResourceUtils.h, for any remaining
// Objective-C includer (the Swift side has same-named Swift constants).
#ifndef TYPE_INSTALLED
#define TYPE_INSTALLED 0
#define TYPE_RELEASE 1
#define TYPE_SNAPSHOT 2
#define TYPE_OLDBETA 3
#define TYPE_OLDALPHA 4
#endif

// Associated-object keys whose values are the exact string literals the
// old Objective-C UI used, so any remaining ObjC reader finds them.
extern const void * const PLPrefSectionAssociatedKey;
extern const void * const PLPrefKeyAssociatedKey;
extern const void * const PLPrefItemAssociatedKey;

// Defined in input/ControllerInput.m without a header declaration.
extern bool leftShiftHeld;
extern CGFloat lastXValue;
extern CGFloat lastYValue;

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
// The pieces below stay in SwiftInterop.m because Swift cannot express
// them: naked-asm JIT trampolines, C-variadic functions (customNSLog,
// hooked_open), musttail dlopen hooks (the @loader_path caller-address
// semantics in hooked_dlopen_26_ppl depend on the tail call), the
// sysctl/kinfo_proc substrated check (not exposed to Swift), and the
// arm_thread_state64 pc accessors (C macros with pointer-auth masking).
// Everything else from those three files is Swift with @_cdecl keeping
// the exact C symbols declared in utils.h / environ.h.

// Defined in SwiftInterop.m; declared extern in utils.h.
extern bool debugLogEnabled;
extern bool isJailbroken;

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
// SwiftInterop.m; Swift gets their addresses for the rebinding table.
void *amethystHookedOpenPtr(void);
void *amethystHookedDlopenPtr(void);
void **amethystOrigOpenSlot(void);

// Implemented in main_hook.swift (@_cdecl), called by the musttail
// hooked_dlopen trampoline in SwiftInterop.m: returns the bundled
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
// declaration, merged by the linker). environ likewise. jni.h is
// included at the top, before NS_ASSUME_NONNULL_BEGIN, because clang
// forbids #include inside an assume_nonnull region.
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
extern char **environ;


// ---- JavaLauncher.m / ZinkConfig.m conversion (Swift) ----
// pJLI_Launch (declared above) and ZinkPrefSection are C globals, which
// Swift cannot export; both are defined in SwiftInterop.m with their
// exact symbols/values. JavaLauncher.swift assigns pJLI_Launch from
// dlsym, exactly like JavaLauncher.m did.
extern NSString *const ZinkPrefSection;

// task_set_exception_ports / EXC_MASK_* / MACHINE_THREAD_STATE are not
// exposed to Swift. These wrap the two exact calls JavaLauncher.m made
// around the TXM/JIT26 setup.
void amethystSetExceptionPortsBadAccess(void);
void amethystSetExceptionPortsAllExceptBreakpoint(void);

// ---- LauncherPreferences.m / PLProfiles.m / DownloadQueueManager.m /
// PLBackupManager.m conversion (Swift) ----
// The LauncherPreferences C API is implemented in LauncherPreferences.swift
// with @_cdecl under the exact C names; these declarations (verbatim from
// the old LauncherPreferences.h, nullability annotated) are for remaining
// Objective-C/C callers. getEntitlementValue is NOT here: it is Swift in
// utils.swift. The three notification constants are @objc globals in
// LauncherPreferences.swift / PLProfiles.swift / DownloadQueueManager.swift
// with the same symbols and string values as the originals.
void loadPreferences(bool reset);
void toggleIsolatedPref(bool forceEnable);
id _Nullable getPrefObject(NSString *key);
bool getPrefBool(NSString *key);
float getPrefFloat(NSString *key);
NSInteger getPrefInt(NSString *key);
void setPrefObject(NSString *key, id _Nullable value);
void setPrefBool(NSString *key, bool value);
void setPrefFloat(NSString *key, float value);
void setPrefInt(NSString *key, NSInteger value);
void resetWarnings(void);
UIEdgeInsets getDefaultSafeArea(void);
CGRect getSafeArea(CGRect screenBounds);
void setSafeArea(CGSize screenSize, CGRect safeArea);
NSString * _Nullable getSelectedJavaHome(NSString *defaultJRETag, int minVersion);
extern NSNotificationName const LauncherThemeDidChangeNotification;
extern NSNotificationName const PLProfilesDidChangeNotification;
extern NSNotificationName const DownloadQueueDidChangeNotification;
UIColor * _Nullable getCustomAccentColor(void);
UIColor *getAccentColor(void);
NSString * _Nullable getCustomBackgroundPath(void);
bool hasCustomBackground(void);
UIImage * _Nullable getCustomBackgroundImage(void);
void applyCustomTheme(void);
void applyCustomBackgroundToViewTree(UIView * _Nullable root);
bool isChristmasThemeEnabled(void);
NSString *getThemePack(void);
void applyThemePack(NSString * _Nullable pack);
NSArray<UIColor *> * _Nullable getThemeGradientColors(bool darkAppearance);
bool hasThemedBackground(void);
NSString *getAppearanceSetting(void);
bool isAnimatedBackgroundEnabled(void);
bool isBackgroundBlurEnabled(void);
bool isTintedGlassEnabled(void);
UIColor * _Nullable getGlassTintColor(CGFloat alpha);
UIColor *getPlayGlassTintColor(void);
bool isBatterySaverEnabled(void);
bool isBatterySaverActive(void);
void presentWhatsNew(UIViewController * _Nullable presenter);
void presentWhatsNewIfNeeded(UIViewController * _Nullable presenter);
void showIntroAnimationIfNeeded(UIView * _Nullable hostView,
                               void (^ _Nullable completion)(void));
void playUITapSound(void);
void playUISuccessSound(void);
void playUIErrorSound(void);
void playUISelectionHaptic(void);
void playUIPlayHaptic(void);
void playUISuccessHaptic(void);
void playUIErrorHaptic(void);
NSArray<NSDictionary *> *bundledWallpapers(void);
UIImage * _Nullable bundledWallpaperImage(NSString *wallpaperID, CGSize size);
NSString *getBundledWallpaperID(void);
bool applyBundledWallpaper(NSString *wallpaperID);
void clearCustomBackground(void);
void fetchLatestReleaseNews(void (^ _Nullable completion)(NSDictionary *news));
void dismissLatestReleaseNews(NSString *tag);
NSArray *getRendererKeys(bool containsDefault);
NSArray *getRendererNames(bool containsDefault);

NS_ASSUME_NONNULL_END

#endif
