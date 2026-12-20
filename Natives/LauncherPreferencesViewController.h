#import <UIKit/UIKit.h>
#import "PLPrefTableViewController.h"

@interface LauncherPreferencesViewController : PLPrefTableViewController

// YES when this instance is the sidebar Customization destination: it
// shows only the appearance options. The Settings instance leaves it NO
// and no longer carries a Customization section (Mohamed, 2026-12-20).
@property(nonatomic) BOOL customizationOnly;

@end
