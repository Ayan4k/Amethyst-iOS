#import <UIKit/UIKit.h>

@interface PLLogOutputView : UIView
@property(nonatomic) UINavigationController *navController;
- (void)actionStartStopLogOutput;
- (void)actionToggleLogOutput;
// Shares latestlog.txt from anywhere (main menu or crash screen). The
// bounded head+tail preparation runs off the main thread; presenter and
// sourceView are only used to present/popover-anchor the share sheet.
+ (void)shareLatestlogFromPresenter:(UIViewController *)presenter sourceView:(UIView *)sourceView;
+ (void)appendToLog:(NSString *)line;
+ (BOOL)handleExitCode:(int)code;
@end
