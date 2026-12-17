#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Everything the launcher knows about why the last launches behaved the way
/// they did: the session journal, the log explained in plain words, install
/// checks, and a report that can be shared in one tap.
@interface AMDiagnosticsViewController : UITableViewController
@end

NS_ASSUME_NONNULL_END
