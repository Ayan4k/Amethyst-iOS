#import <UIKit/UIKit.h>

// The downloads list: active + queued jobs (reorderable, cancellable)
// and finished/failed/cancelled jobs (retryable). Reachable from the
// sidebar and by tapping the global download banner.
@interface DownloadQueueViewController : UITableViewController
@end
