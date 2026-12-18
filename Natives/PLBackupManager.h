#import <UIKit/UIKit.h>

// Backup / restore / share-profile / world-backup reminders.
//
// Export files are plain JSON with an explicit "format" marker:
//   "amethyst-backup"  - settings preferences + launcher_profiles.json
//                        (profiles and their metadata). Worlds, mods and
//                        other game files are NOT included.
//   "amethyst-profile" - one profile's settings plus its mod list
//                        (names/versions/sources). Mod files themselves
//                        are NOT included and are not auto-downloaded on
//                        import; the list is saved for manual install.
//
// Imports are validated defensively before anything is written, always ask
// for confirmation before overwriting, and keep a dated copy of the current
// settings/profiles so a failed restore can be rolled back.
@interface PLBackupManager : NSObject

// Settings rows.
+ (void)exportBackupFromViewController:(UIViewController *)presenter sourceView:(UIView *)sourceView;
+ (void)importFromViewController:(UIViewController *)presenter completion:(void (^)(void))completion;
+ (void)backupWorldsNowFromViewController:(UIViewController *)presenter;

// Profile actions (swipe a profile in the Profiles list to share it).
+ (void)shareProfileNamed:(NSString *)name
       fromViewController:(UIViewController *)presenter
               sourceView:(UIView *)sourceView;

@end
