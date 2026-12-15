#import "LauncherSetupViewController.h"
#import "LauncherPrefJITViewController.h"
#import "LauncherPrefMemoryLimitViewController.h"
#import "utils.h"

@interface LauncherSetupViewController ()
@property(nonatomic) LauncherPrefMemoryLimitViewController *memoryLimitViewController;
@property(nonatomic) LauncherPrefJITViewController *jitViewController;
@end

@implementation LauncherSetupViewController

- (id)init {
    self = [super init];
    self.title = localize(@"launcher.menu.setup", nil);
    return self;
}

- (NSString *)imageName {
    return @"wrench.and.screwdriver";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = localize(@"launcher.menu.setup", nil);
    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return 2;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    if (indexPath.row == 0) {
        cell.textLabel.text = localize(@"preference.title.memory_limit", nil);
        cell.detailTextLabel.text = localize(@"setup.memory_limit.detail", nil);
        cell.imageView.image = [UIImage systemImageNamed:@"memorychip"];
    } else {
        cell.textLabel.text = localize(@"preference.title.jit_setup", nil);
        cell.detailTextLabel.text = localize(@"setup.jit.detail", nil);
        cell.imageView.image = [UIImage systemImageNamed:@"bolt"];
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    UIViewController *viewController;
    if (indexPath.row == 0) {
        if (!self.memoryLimitViewController) {
            self.memoryLimitViewController = [LauncherPrefMemoryLimitViewController new];
        }
        viewController = self.memoryLimitViewController;
    } else {
        if (!self.jitViewController) {
            self.jitViewController = [LauncherPrefJITViewController new];
        }
        viewController = self.jitViewController;
    }
    [self.navigationController pushViewController:viewController animated:YES];
}

@end
