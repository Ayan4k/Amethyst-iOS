#import <UIKit/UIKit.h>
#import "MinecraftResourceDownloadTask.h"

// Turns raw byte counts into a stable "42% · 12 MB of 30 MB · 3.2 MB/s · ~6s"
// line. Speed is smoothed (exponential average) and the text is only
// recomputed a few times per second, so progress labels do not flicker
// or jump around while a download runs. Shared by every download UI:
// version/modpack sheet, mod/resource/shader installs, Forge installer.
@interface DownloadSpeedTracker : NSObject
- (void)reset;
// Feed the latest counts; returns the line to display. Segments whose
// value is not known yet (no total, no speed sample) are left out.
- (NSString *)detailForCompleted:(int64_t)completed total:(int64_t)total;
@end

@interface DownloadProgressViewController : UITableViewController
@property MinecraftResourceDownloadTask* task;

- (instancetype)initWithTask:(MinecraftResourceDownloadTask *)task;

@end
