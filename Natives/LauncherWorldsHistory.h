#import <UIKit/UIKit.h>

// Worlds (import/export), crash history, storage warning and the
// last-launch record behind Quick Launch.
//
// Quick Launch honesty note: game arguments are built by the Java
// launcher (PojavLauncher), which has no "open this world" argument
// wired up on the native side, so Quick Launch launches the last
// played *profile* through the normal Play path (including its
// pre-launch checks). The last played world is still tracked and
// shown in the Worlds screen, but it is not opened directly.
@interface AMEWorldsHistory : NSObject

// <AME_HOME>/instances/<game_directory>/<profile gameDir>/saves
+ (NSString *)savesDirectoryForProfileName:(NSString *)profileName;
// Name of the world whose level.dat was modified most recently, or nil.
+ (NSString *)mostRecentWorldNameForProfileName:(NSString *)profileName;

// Called from the normal Play path on every launch.
+ (void)recordLaunchOfProfile:(NSString *)profileName;
+ (NSString *)lastLaunchedProfileName;
+ (NSString *)lastLaunchedWorldName;

// Copies a bounded head+tail of latestlog.txt into the crash history
// (last 10 kept). Safe to call from a background queue.
+ (void)archiveCrashLogWithExitCode:(int)code;

// Warns once per app launch when free space is low (<2 GB or <5%),
// unless the Settings toggle is off or it was dismissed recently.
+ (void)checkStorageAndWarnFromViewController:(UIViewController *)presenter;
// Free/total space plus an Amethyst usage breakdown.
+ (void)presentStorageUsageFromViewController:(UIViewController *)presenter;

+ (void)presentWorldsFromViewController:(UIViewController *)presenter;
+ (void)presentCrashHistoryFromViewController:(UIViewController *)presenter;

@end
