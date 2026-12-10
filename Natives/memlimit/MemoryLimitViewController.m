#import "MemoryLimitViewController.h"
#import "MemoryLimitAccount.h"
#import "LauncherPreferences.h"
#import "utils.h"

@implementation MemoryLimitViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = @"Increased Memory Limit";
    }
    return self;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 3 : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"Status" : @"What this will do";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"iOS only gives a game more memory when the app carries the Increased Memory Limit entitlement and the App ID it was signed for allows it.";
    }
    return @"Sign in with an Apple ID, add Increased Memory Limit to this app's App ID, then reinstall the app. Not wired up yet: this build only reports the state above.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.numberOfLines = 0;

    if (indexPath.section == 1) {
        cell.textLabel.text = @"Coming in the next builds";
        return cell;
    }

    if (indexPath.row == 0) {
        BOOL granted = getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit");
        cell.textLabel.text = @"Entitlement";
        cell.detailTextLabel.text = granted ? @"Enabled" : @"Not granted";
        cell.detailTextLabel.textColor = granted ? UIColor.secondaryLabelColor : UIColor.systemOrangeColor;
    } else if (indexPath.row == 1) {
        BOOL autoRam = getPrefBool(@"java.auto_ram");
        NSInteger mb = autoRam
            ? (NSInteger)roundf((NSProcessInfo.processInfo.physicalMemory >> 20) * 0.25)
            : getPrefInt(@"java.allocated_memory");
        cell.textLabel.text = @"Memory given to Java";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld MB%@", (long)mb, autoRam ? @" (auto)" : @""];
    } else {
        NSString *version = MemoryLimitAccount.frameworkVersion;
        cell.textLabel.text = @"Account support";
        cell.detailTextLabel.text = version.length > 0
            ? [NSString stringWithFormat:@"Loaded %@", version]
            : @"Not loaded";
        cell.detailTextLabel.textColor = version.length > 0 ? UIColor.secondaryLabelColor : UIColor.systemOrangeColor;
    }
    return cell;
}

@end
