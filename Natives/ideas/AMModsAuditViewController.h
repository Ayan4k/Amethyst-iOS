#pragma once

#import <UIKit/UIKit.h>

#import "AMModsAudit.h"

NS_ASSUME_NONNULL_BEGIN

/// Checks the selected instance's mods folder and offers the fixes that do not
/// need a file manager: disable a jar, safe mode, named mod sets.
@interface AMModsAuditViewController : UITableViewController

@property(nonatomic, strong) AMModsAuditResult *result;

@end

NS_ASSUME_NONNULL_END
