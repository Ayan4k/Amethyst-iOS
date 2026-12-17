#import "LauncherSetupViewController.h"
#import "LauncherPrefJITViewController.h"
#import "LauncherPrefMemoryLimitViewController.h"
#import "ideas/AMIdeas.h"
#import "jit/BuiltinJIT.h"
#import "utils.h"

@interface LauncherSetupViewController ()
@property(nonatomic) LauncherPrefMemoryLimitViewController *memoryLimitViewController;
@property(nonatomic) LauncherPrefJITViewController *jitViewController;
@property(nonatomic) NSArray<NSDictionary<NSString *, id> *> *steps;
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
    [self reloadSteps];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSteps];
}

// Ideas/100 #35: the four things that have to be true before the game runs,
// each with its own state, instead of two rows that never say "done".
- (void)reloadSteps {
    BOOL memory = getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit");
    BOOL jit = BuiltinJIT.shared.hasPairingFile || !getEntitlementValue(@"get-task-allow");
    BOOL instance = AMIdeasInstanceNames().count > 0;
    self.steps = @[
        @{@"title": localize(@"preference.title.memory_limit", nil),
          @"detail": localize(@"setup.memory_limit.detail", nil),
          @"icon": @"memorychip",
          @"done": @(memory),
          @"action": @"memory"},
        @{@"title": localize(@"preference.title.jit_setup", nil),
          @"detail": localize(@"setup.jit.detail", nil),
          @"icon": @"bolt",
          @"done": @(jit),
          @"action": @"jit"},
        @{@"title": localize(@"ideas.setup.instance", nil),
          @"detail": localize(@"ideas.setup.instance.detail", nil),
          @"icon": @"person.crop.rectangle.stack",
          @"done": @(instance),
          @"action": @"none"},
    ];
    [self.tableView reloadData];
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSUInteger done = 0;
    for (NSDictionary *step in self.steps) {
        if ([step[@"done"] boolValue]) done++;
    }
    return [NSString stringWithFormat:localize(@"ideas.setup.progress", nil), (unsigned long)done,
            (unsigned long)self.steps.count];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.steps.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    NSDictionary *step = self.steps[indexPath.row];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    cell.textLabel.text = step[@"title"];
    cell.detailTextLabel.text = step[@"detail"];
    cell.imageView.image = [UIImage systemImageNamed:step[@"icon"]];
    BOOL done = [step[@"done"] boolValue];
    if (done) {
        cell.accessoryView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.circle.fill"]];
        cell.accessoryView.tintColor = UIColor.systemGreenColor;
    } else {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *step = self.steps[indexPath.row];
    NSString *action = step[@"action"];
    UIViewController *viewController;
    if ([action isEqualToString:@"memory"]) {
        if (!self.memoryLimitViewController) {
            self.memoryLimitViewController = [LauncherPrefMemoryLimitViewController new];
        }
        viewController = self.memoryLimitViewController;
    } else if ([action isEqualToString:@"jit"]) {
        if (!self.jitViewController) {
            self.jitViewController = [LauncherPrefJITViewController new];
        }
        viewController = self.jitViewController;
    } else {
        return;
    }
    [self.navigationController pushViewController:viewController animated:YES];
}

@end
