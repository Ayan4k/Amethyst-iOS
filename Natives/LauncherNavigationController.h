#import <UIKit/UIKit.h>

NSMutableArray<NSDictionary *> *localVersionList, *remoteVersionList;

@interface LauncherNavigationController : UINavigationController

@property(nonatomic) UIProgressView *progressViewMain, *progressViewSub;
@property(nonatomic) UILabel* progressText;

- (void)enterModInstallerWithPath:(NSString *)path hitEnterAfterWindowShown:(BOOL)hitEnter;
// Forge/NeoForge: install in the background with no Java GUI window.
// Completion runs on the main queue.
- (void)installForgeHeadlessWithPath:(NSString *)path
                              vendor:(NSString *)vendor
                    minecraftVersion:(NSString *)minecraftVersion
                           presenter:(UIViewController *)presenter
                          completion:(void (^)(BOOL success, NSString *message))completion;
- (void)fetchLocalVersionList;
// Quick Launch: select the last played profile and go through the
// normal Play path, including its pre-launch checks.
- (void)quickLaunchLastProfile;
- (void)setInteractionEnabled:(BOOL)enable forDownloading:(BOOL)downloading;
// Play from a home screen quick action / amethyst:// deep link / widget.
// profileName nil (or unknown) plays the last selected profile; a known
// name is selected first, exactly as if picked in the profile selector.
// Goes through launchMinecraft:, so every pre-launch check the Play button
// respects (Essential+MixinBooter, Iris+Metal, account picker) still runs.
// No-op (foreground only) when the game is already running or a download /
// launch is already in progress -- unlike the Play button it never cancels.
- (void)playProfileFromExternalRequest:(NSString *)profileName;
// Hardware-keyboard Play (Cmd+Return): same path as the Play button,
// but never cancels a running download/launch.
- (void)playFromKeyboardShortcut;
// Esc / controller B in the launcher: dismiss or pop, never in game.
- (BOOL)handleLauncherBack;

@end
