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
- (void)setInteractionEnabled:(BOOL)enable forDownloading:(BOOL)downloading;

@end
