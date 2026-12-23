#import "LauncherSetupViewController.h"
#import "LauncherPrefJITViewController.h"
#import "LauncherPrefMemoryLimitViewController.h"
#import "LauncherPreferences.h"
#import "jit/BuiltinJIT.h"
#import "jit/DirectConnection.h"
#import "jit/LoopbackVPN.h"
#import "utils.h"

typedef NS_ENUM(NSInteger, AMESetupStatus) {
    AMESetupStatusLoading = 0,
    AMESetupStatusEnabled,
    AMESetupStatusDisabled,
};

@interface LauncherSetupViewController ()
@property(nonatomic) LauncherPrefMemoryLimitViewController *memoryLimitViewController;
@property(nonatomic) LauncherPrefJITViewController *jitViewController;
@property(nonatomic) AMESetupStatus memoryLimitStatus;
@property(nonatomic) AMESetupStatus jitStatus;
@property(nonatomic, strong) NSTimer *statusTimer;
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
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(statusDidChange:)
        name:BuiltinJITStatusDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(statusDidChange:)
        name:LoopbackVPNStatusDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(statusDidChange:)
        name:DirectConnectionStatusDidChangeNotification object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Same as the JIT screen: listening lets a WireGuard handshake or a
    // direct-connection probe flip the JIT sign to a check on its own.
    [LoopbackVPN.shared start];
    [DirectConnection.shared refreshStatus];
    self.memoryLimitStatus = AMESetupStatusLoading;
    self.jitStatus = AMESetupStatusLoading;
    [self.tableView reloadData];
    [self refreshStatus];
    [self.statusTimer invalidate];
    __weak LauncherSetupViewController *weakSelf = self;
    self.statusTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
        [LoopbackVPN.shared refreshStatus];
        [DirectConnection.shared refreshStatus];
        [weakSelf refreshStatus];
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.statusTimer invalidate];
    self.statusTimer = nil;
}

- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }

- (void)statusDidChange:(NSNotification *)notification { [self refreshStatus]; }

- (void)refreshStatus {
    // Entitlement and pairing-file (keychain) reads stay off the main
    // thread; the spinner shows until the first result lands.
    __weak LauncherSetupViewController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL memoryEnabled = getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit");
        BuiltinJIT *jit = BuiltinJIT.shared;
        BOOL jitBusy = jit.busy || jit.pairing;
        BOOL jitUnavailable = BuiltinJIT.unavailableReason != nil;
        BOOL hasPairing = jit.hasPairingFile;
        NSString *jitStatusText = jit.status;
        LoopbackVPNStatus vpn = LoopbackVPN.shared.status;
        DirectConnectionStatus direct = DirectConnection.shared.status;
        dispatch_async(dispatch_get_main_queue(), ^{
            LauncherSetupViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.memoryLimitStatus = memoryEnabled ? AMESetupStatusEnabled : AMESetupStatusDisabled;
            if (jitBusy || direct == DirectConnectionStatusUnknown ||
                vpn == LoopbackVPNStatusWireGuardWaiting || vpn == LoopbackVPNStatusUnknown) {
                strongSelf.jitStatus = AMESetupStatusLoading;
            } else if (jitUnavailable || !hasPairing) {
                strongSelf.jitStatus = AMESetupStatusDisabled;
            } else if (direct == DirectConnectionStatusReachable ||
                       vpn == LoopbackVPNStatusWireGuardConnected ||
                       vpn == LoopbackVPNStatusLocalDevVPNConnected ||
                       [jitStatusText isEqualToString:localize(@"jit.status.prepared", nil)] ||
                       [jitStatusText isEqualToString:localize(@"jit.status.attached", nil)]) {
                // Setup is ready; JIT itself attaches when a game launches.
                strongSelf.jitStatus = AMESetupStatusEnabled;
            } else {
                // Pairing exists but neither direct connection nor VPN yet.
                strongSelf.jitStatus = AMESetupStatusDisabled;
            }
            [strongSelf.tableView reloadData];
        });
    });
}

- (UIView *)statusAccessoryViewForStatus:(AMESetupStatus)status {
    // Fixed-size container so the sign never clips in portrait and the
    // disclosure chevron stays where it was.
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 52, 28)];
    UIView *sign;
    NSString *label;
    if (status == AMESetupStatusLoading) {
        UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [spinner startAnimating];
        sign = spinner;
        label = localize(@"setup.status.loading", nil);
    } else {
        BOOL enabled = status == AMESetupStatusEnabled;
        UIImageView *imageView = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:enabled ? @"checkmark.circle.fill" : @"xmark.circle.fill"]];
        imageView.tintColor = enabled ? UIColor.systemGreenColor : UIColor.systemRedColor;
        imageView.contentMode = UIViewContentModeScaleAspectFit;
        sign = imageView;
        label = localize(enabled ? @"setup.status.enabled" : @"setup.status.disabled", nil);
    }
    sign.frame = CGRectMake(0, 2, 24, 24);
    sign.isAccessibilityElement = YES;
    sign.accessibilityLabel = label;
    [container addSubview:sign];

    UIImageView *chevron = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"chevron.forward"]];
    chevron.tintColor = UIColor.tertiaryLabelColor;
    chevron.contentMode = UIViewContentModeScaleAspectFit;
    chevron.frame = CGRectMake(36, 6, 12, 16);
    [container addSubview:chevron];
    return container;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return 2;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    if (indexPath.row == 0) {
        cell.textLabel.text = localize(@"preference.title.memory_limit", nil);
        cell.detailTextLabel.text = localize(@"setup.memory_limit.detail", nil);
        cell.imageView.image = [UIImage systemImageNamed:@"memorychip"];
        cell.accessoryView = [self statusAccessoryViewForStatus:self.memoryLimitStatus];
    } else {
        cell.textLabel.text = localize(@"preference.title.jit_setup", nil);
        cell.detailTextLabel.text = localize(@"setup.jit.detail", nil);
        cell.imageView.image = [UIImage systemImageNamed:@"bolt"];
        cell.accessoryView = [self statusAccessoryViewForStatus:self.jitStatus];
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
