//
//  AppDelegate.h
//

#import <UIKit/UIKit.h>

@interface AppDelegate : UIResponder <UIApplicationDelegate>

@property (strong, nonatomic) UIWindow *window;

// Home screen quick actions and amethyst:// deep links. Both entry points
// funnel into the same Play flow the Play button uses (pre-launch checks
// included); when the game is already running they only foreground the app.
// Return YES when the shortcut/URL was recognised.
+ (BOOL)handleShortcutItem:(UIApplicationShortcutItem *)shortcutItem;
+ (BOOL)handleOpenURL:(NSURL *)url;

// Rebuild the dynamic quick action (last selected profile name) and mirror
// last-profile/playtime data into the shared defaults the home screen
// widget reads (see Widget/README.md). Safe to call from any thread.
+ (void)refreshDynamicShortcutAndWidgetData;

@end
