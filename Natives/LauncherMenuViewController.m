#import "authenticator/BaseAuthenticator.h"
#import "AccountListViewController.h"
#import "AFNetworking.h"
#import "ALTServerConnection.h"
#import "HostManagerBridge.h"
#import "LauncherNavigationController.h"
#import "LauncherMenuViewController.h"
#import "DownloadQueueViewController.h"
#import "LauncherPreferences.h"
#import "LauncherPreferencesViewController.h"
#import "LauncherSetupViewController.h"
#import "LauncherWorldsHistory.h"
#import "LauncherProfilesViewController.h"
#import "jit/BuiltinJIT.h"
#import "jit/DirectConnection.h"
#import "jit/LoopbackVPN.h"
#import "installer/ModrinthModsViewController.h"
#import "PLLogOutputView.h"
#import "PLProfiles.h"
#import "PLPrefTableViewController.h"
#import "SurfaceViewController.h"
#import <GameController/GameController.h>
#import "UIButton+AFNetworking.h"
#import "UIImageView+AFNetworking.h"
#import "UIKit+hook.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

#include "config.h"
#import <objc/runtime.h>
#include <dlfcn.h>


// MARK: - Statistics screen (main menu)
//
// Reads the playtime data already stored per profile in
// launcher_profiles.json ("playtimeSeconds", plus "sessionCount" and
// "lastPlayedAt" stamped when a session starts). Stored totals are shown
// as-is: opening this screen is the explicit request to see them, even
// for a profile whose playtime display is turned off elsewhere.
static NSString *AMEStatsFormattedDuration(NSTimeInterval seconds) {
    long long total = (long long)MAX(0, seconds);
    long long days = total / 86400;
    long long hours = (total % 86400) / 3600;
    long long minutes = (total % 3600) / 60;
    if (days > 0) return [NSString stringWithFormat:@"%lldd %lldh", days, hours];
    if (hours > 0) return [NSString stringWithFormat:@"%lldh %lldm", hours, minutes];
    if (minutes > 0) return [NSString stringWithFormat:@"%lldm", minutes];
    return [NSString stringWithFormat:@"%llds", total];
}

@interface AMEStatisticsViewController : UITableViewController
@property(nonatomic) NSArray<NSArray<NSString *> *> *summaryRows;
@property(nonatomic) NSArray<NSArray<NSString *> *> *profileRows;
@end

@implementation AMEStatisticsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = localize(@"statistics.title", nil);
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
        target:self action:@selector(dismissStatistics)];
    [self reloadStatistics];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadStatistics];
    [self.tableView reloadData];
}

- (void)dismissStatistics {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)reloadStatistics {
    PLProfiles *profiles = PLProfiles.current;
    NSTimeInterval totalSeconds = 0;
    long long totalSessions = 0;
    NSString *mostPlayedName = nil;
    NSTimeInterval mostPlayedSeconds = -1;
    NSString *lastPlayedName = nil;
    NSTimeInterval lastPlayedAt = 0;
    NSMutableArray<NSDictionary *> *perProfile = [NSMutableArray array];

    for (NSString *name in profiles.orderedProfileNames) {
        NSDictionary *profile = profiles.profiles[name];
        if (![profile isKindOfClass:NSDictionary.class]) continue;
        NSTimeInterval seconds = MAX(0, [profile[@"playtimeSeconds"] doubleValue]);
        long long sessions = MAX(0, [profile[@"sessionCount"] longLongValue]);
        NSTimeInterval playedAt = [profile[@"lastPlayedAt"] doubleValue];
        totalSeconds += seconds;
        totalSessions += sessions;
        if (seconds > mostPlayedSeconds) {
            mostPlayedSeconds = seconds;
            mostPlayedName = name;
        }
        if (playedAt > lastPlayedAt) {
            lastPlayedAt = playedAt;
            lastPlayedName = name;
        }
        [perProfile addObject:@{@"name": name, @"seconds": @(seconds),
                                @"sessions": @(sessions), @"lastPlayedAt": @(playedAt)}];
    }
    [perProfile sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"seconds"] compare:a[@"seconds"]];
    }];

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    NSString *lastPlayedValue = localize(@"statistics.never", nil);
    if (lastPlayedName && lastPlayedAt > 0) {
        lastPlayedValue = [NSString stringWithFormat:@"%@ - %@",
            lastPlayedName,
            [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:lastPlayedAt]]];
    }
    self.summaryRows = @[
        @[localize(@"statistics.total_playtime", nil), AMEStatsFormattedDuration(totalSeconds)],
        @[localize(@"statistics.most_played", nil),
          mostPlayedName && mostPlayedSeconds > 0
              ? [NSString stringWithFormat:@"%@ - %@", mostPlayedName,
                    AMEStatsFormattedDuration(mostPlayedSeconds)]
              : localize(@"statistics.never", nil)],
        @[localize(@"statistics.last_played", nil), lastPlayedValue],
        @[localize(@"statistics.sessions", nil),
          [NSString stringWithFormat:@"%lld", totalSessions]],
    ];

    NSMutableArray<NSArray<NSString *> *> *rows = [NSMutableArray array];
    for (NSDictionary *entry in perProfile) {
        NSMutableString *detail = [NSMutableString stringWithString:
            AMEStatsFormattedDuration([entry[@"seconds"] doubleValue])];
        long long sessions = [entry[@"sessions"] longLongValue];
        if (sessions > 0) {
            [detail appendFormat:@" - %lld %@", sessions,
                localize(@"statistics.sessions", nil).lowercaseString];
        }
        NSTimeInterval playedAt = [entry[@"lastPlayedAt"] doubleValue];
        if (playedAt > 0) {
            [detail appendFormat:@" - %@",
                [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:playedAt]]];
        }
        [rows addObject:@[entry[@"name"], detail]];
    }
    if (rows.count == 0 || totalSeconds <= 0) {
        [rows insertObject:@[localize(@"statistics.none_yet", nil), @""] atIndex:0];
    }
    self.profileRows = rows;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 1 ? localize(@"statistics.profiles", nil) : nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? self.summaryRows.count : self.profileRows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    NSArray<NSString *> *row = indexPath.section == 0
        ? self.summaryRows[indexPath.row] : self.profileRows[indexPath.row];
    cell.textLabel.text = row[0];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.text = row[1];
    cell.detailTextLabel.numberOfLines = 0;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

@end


static char kNewsEyebrowKey;

@implementation LauncherMenuCustomItem

+ (LauncherMenuCustomItem *)title:(NSString *)title imageName:(NSString *)imageName imageColor:(UIColor *)imageColor action:(id)action {
    LauncherMenuCustomItem *item = [[LauncherMenuCustomItem alloc] init];
    item.title = title;
    item.imageName = imageName;
    item.imageColor = imageColor;
    item.action = action;
    return item;
}

+ (LauncherMenuCustomItem *)vcClass:(Class)class {
    id vc = [class new];
    LauncherMenuCustomItem *item = [[LauncherMenuCustomItem alloc] init];
    item.title = [vc title];
    // Sidebar icons: one clear SF Symbol per destination, each with its own
    // color; size and style are unified where the cells are drawn.
    NSDictionary *icons = @{
        NSStringFromClass(LauncherSetupViewController.class): @[@"wrench.and.screwdriver", UIColor.systemOrangeColor],
        NSStringFromClass(LauncherProfilesViewController.class): @[@"person.crop.rectangle.stack", UIColor.systemBlueColor],
        NSStringFromClass(LauncherPreferencesViewController.class): @[@"gearshape", UIColor.systemGrayColor],
        NSStringFromClass(ModrinthModsViewController.class): @[@"puzzlepiece.extension", UIColor.systemPurpleColor],
        NSStringFromClass(LauncherResourcePacksViewController.class): @[@"paintpalette", UIColor.systemPinkColor],
        NSStringFromClass(LauncherShaderPacksViewController.class): @[@"sun.max", UIColor.systemYellowColor],
        NSStringFromClass(DownloadQueueViewController.class): @[@"arrow.down.circle.fill", UIColor.systemGreenColor],
    };
    NSArray *icon = icons[NSStringFromClass(class)];
    item.imageName = icon[0] ?: [vc imageName];
    item.imageColor = icon[1];
    // View controllers are put into an array to keep its state
    item.vcArray = @[vc];
    return item;
}

@end

typedef NS_ENUM(NSInteger, AMEMenuStatus) {
    AMEMenuStatusLoading = 0,
    AMEMenuStatusEnabled,
    AMEMenuStatusDisabled,
};

@interface LauncherMenuViewController()
@property(nonatomic) NSMutableArray<LauncherMenuCustomItem*> *options;
// Connection / Memory Limit status bar at the bottom of the main menu.
// The leading label reads "VPN" while a loopback VPN is connected and
// "Connection" otherwise, so it is kept to swap the word.
@property(nonatomic) UIView *vpnSignContainer;
@property(nonatomic) UILabel *connectionSignLabel;
@property(nonatomic) UIView *memorySignContainer;
// Latest-release news card above the status bar in the menu footer.
@property(nonatomic) UIView *menuFooterView;
@property(nonatomic) UIVisualEffectView *newsCardView;
@property(nonatomic) UILabel *newsTitleLabel;
@property(nonatomic) UILabel *newsDetailLabel;
@property(nonatomic) NSDictionary *newsInfo;
@property(nonatomic) BOOL newsCardVisible;
@property(nonatomic) AMEMenuStatus vpnMenuStatus;
@property(nonatomic) AMEMenuStatus memoryMenuStatus;
@property(nonatomic, strong) NSTimer *menuStatusTimer;
@property(nonatomic) UILabel *statusLabel;
@property(nonatomic) UIActivityIndicatorView *statusIndicator;
@property(nonatomic) UIBarButtonItem *statusIndicatorItem;
@property(nonatomic) UIBarButtonItem *statusLabelItem;
@property(nonatomic) NSInteger statusGeneration;
@property(nonatomic) LauncherMenuCustomItem *quickLaunchItem;
@property(nonatomic) NSMutableArray<LauncherMenuCustomItem*> *moreOptions;
@property(nonatomic) LauncherMenuCustomItem *moreItem;
@property(nonatomic) BOOL moreExpanded;
@property(nonatomic) int lastSelectedIndex;
@property(nonatomic) NSInteger focusedMenuIndex;
@property(nonatomic) BOOL menuFocusVisible;
@property(nonatomic) BOOL controllerStickLatched;
@property(nonatomic) BOOL controllerInSettingsList;
@property(nonatomic) BOOL controllerObserverInstalled;
- (void)setupControllerNavigation;
// Update status icon in the top bar: 0 checking, 1 up to date,
// 2 update available, 3 check failed/unknown.
@property(nonatomic) UIBarButtonItem *updateBtnItem;
// Every update icon ever handed out, weakly held, so a state change can
// mutate the exact instances already sitting in navigation bars.
@property(nonatomic) NSHashTable<UIBarButtonItem *> *updateBtnItems;
@property(nonatomic) NSInteger updateState;
@property(nonatomic) NSString *availableUpdateVersion;
@property(nonatomic) NSString *availableUpdatePage;
@property(nonatomic) BOOL updateCheckInFlight;
@property(nonatomic) BOOL manualUpdateCheck;
@property(nonatomic) NSDate *lastUpdateCheckDate;
// Dismissible update banner in the menu (table header), shown for the
// available version until dismissed for that exact version.
@property(nonatomic) NSString *updateBannerShownVersion;
- (void)refreshUpdateBanner;
- (UIBarButtonItem *)drawUpdateButton;
- (void)refreshUpdateButton;
- (UIViewController *)amethystTopViewController;
- (void)selectAccount:(UIButton *)sender;
- (void)checkForAmethystUpdateManual:(BOOL)manual;
@end

@implementation LauncherMenuViewController

#define contentNavigationController ((LauncherNavigationController *)self.splitViewController.viewControllers[1])

- (void)viewDidLoad {
    [super viewDidLoad];
    
    self.isInitialVc = YES;
    
    UIImageView *titleView = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"AppLogo"]];
    [titleView setContentMode:UIViewContentModeScaleAspectFit];
    self.navigationItem.titleView = titleView;
    [titleView sizeToFit];
    
    self.options = @[
        [LauncherMenuCustomItem vcClass:LauncherSetupViewController.class],
        [LauncherMenuCustomItem vcClass:LauncherProfilesViewController.class],
        [LauncherMenuCustomItem vcClass:LauncherPreferencesViewController.class],
        [LauncherMenuCustomItem vcClass:ModrinthModsViewController.class],
        [LauncherMenuCustomItem vcClass:LauncherResourcePacksViewController.class],
        [LauncherMenuCustomItem vcClass:LauncherShaderPacksViewController.class],
        [LauncherMenuCustomItem vcClass:DownloadQueueViewController.class],
    ].mutableCopy;
    if (realUIIdiom != UIUserInterfaceIdiomTV) {
        [self.options addObject:(id)[LauncherMenuCustomItem
                                     title:localize(@"launcher.menu.custom_controls", nil)
                                     imageName:@"gamecontroller" imageColor:[UIColor colorWithRed:0.19 green:0.69 blue:0.78 alpha:1] action:^{
            [contentNavigationController performSelector:@selector(enterCustomControls)];
        }]];
    }
    // Old sidebar look (Mohamed, 2026-12-19), with every secondary
    // destination/action below a single More row. Tapping More expands
    // them inline in exactly the old order, with the old coloured
    // icons -- no action sheet and no blue pill buttons.
    self.moreOptions = [NSMutableArray array];
    __weak LauncherMenuViewController *weakMoreSelf = self;
    self.moreItem = (id)[LauncherMenuCustomItem
                                 title:@"More"
                                 imageName:@"ellipsis.circle.fill"
                                 imageColor:[UIColor colorWithRed:0.55 green:0.55 blue:0.60 alpha:1]
                                 action:^{
        [weakMoreSelf toggleMoreOptions];
    }];
    // Sidebar order (Mohamed, 2026-12-20): Customization, then Share
    // Log, then More. Customization is its own destination here, not a
    // section inside Settings; Share Log stays outside More, always
    // visible, because it is the button people need when something just
    // broke. Everything else stays under More in the old order.
    LauncherPreferencesViewController *customizationVC =
        [LauncherPreferencesViewController new];
    customizationVC.customizationOnly = YES;
    LauncherMenuCustomItem *customizationItem = [LauncherMenuCustomItem new];
    customizationItem.title = localize(@"preference.section.customization", nil);
    customizationItem.imageName = @"paintbrush.pointed.fill";
    customizationItem.imageColor = UIColor.systemPurpleColor;
    customizationItem.vcArray = @[customizationVC];
    [self.options addObject:customizationItem];
    [self.options addObject:(id)[LauncherMenuCustomItem
                                 title:localize(@"launcher.menu.share_log", nil)
                                 imageName:@"square.and.arrow.up"
                                 imageColor:[UIColor colorWithRed:0.20 green:0.68 blue:0.90 alpha:1]
                                 action:^{
        UIViewController *presenter = [self amethystTopViewController];
        [PLLogOutputView shareLatestlogFromPresenter:presenter
                                          sourceView:presenter.view];
    }]];
    [self.options addObject:self.moreItem];
    [self.moreOptions addObject:(id)[LauncherMenuCustomItem
                                 title:localize(@"launcher.menu.execute_jar", nil)
                                 imageName:@"terminal"
                                 imageColor:[UIColor colorWithRed:0.35 green:0.34 blue:0.84 alpha:1]
                                 action:^{
        [contentNavigationController performSelector:@selector(enterModInstaller)];
    }]];
    [self.moreOptions addObject:(id)[LauncherMenuCustomItem
                                 title:localize(@"launcher.menu.join_discord", nil)
                                 imageName:@"bubble.left.and.bubble.right.fill"
                                 imageColor:[UIColor colorWithRed:0.35 green:0.40 blue:0.95 alpha:1]
                                 action:^{
        openLink(self, [NSURL URLWithString:
            @"https://discord.gg/angelauramc-discord-1359064958872195143"]);
    }]];
    [self.moreOptions addObject:(id)[LauncherMenuCustomItem
                                 title:localize(@"launcher.menu.github", nil)
                                 imageName:@"arrow.triangle.branch"
                                 imageColor:[UIColor colorWithRed:0.55 green:0.55 blue:0.60 alpha:1]
                                 action:^{
        openLink(self, [NSURL URLWithString:
            @"https://github.com/Ayan4k/Amethyst-iOS"]);
    }]];
    [self.moreOptions addObject:(id)[LauncherMenuCustomItem
                                 title:localize(@"preference.title.whats_new", nil)
                                 imageName:@"sparkles"
                                 imageColor:[UIColor colorWithRed:0.95 green:0.55 blue:0.15 alpha:1]
                                 action:^{
        presentWhatsNew([self amethystTopViewController]);
    }]];
    [self.moreOptions addObject:(id)[LauncherMenuCustomItem
                                 title:localize(@"launcher.menu.statistics", nil)
                                 imageName:@"chart.bar.fill"
                                 imageColor:[UIColor colorWithRed:0.20 green:0.78 blue:0.35 alpha:1]
                                 action:^{
        AMEStatisticsViewController *statistics =
            [[AMEStatisticsViewController alloc] init];
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:statistics];
        UIViewController *presenter = [self amethystTopViewController];
        if (presenter.view.window) {
            [presenter presentViewController:nav animated:YES completion:nil];
        }
    }]];
    // Quick Launch goes through the normal Play path with the last
    // played profile; viewWillAppear keeps the title naming it.
    self.quickLaunchItem = (id)[LauncherMenuCustomItem
                                 title:localize(@"launcher.menu.quick_launch", nil)
                                 imageName:@"bolt.fill"
                                 imageColor:[UIColor colorWithRed:0.98 green:0.75 blue:0.14 alpha:1]
                                 action:^{
        if (![AMEWorldsHistory lastLaunchedProfileName]) {
            showDialog(localize(@"launcher.menu.quick_launch", nil),
                       localize(@"launcher.menu.quick_launch.empty", nil));
            return;
        }
        [contentNavigationController quickLaunchLastProfile];
    }];
    [self.moreOptions addObject:self.quickLaunchItem];
    [self.moreOptions addObject:(id)[LauncherMenuCustomItem
                                 title:localize(@"worlds.title", nil)
                                 imageName:@"globe"
                                 imageColor:[UIColor colorWithRed:0.16 green:0.65 blue:0.45 alpha:1]
                                 action:^{
        [AMEWorldsHistory presentWorldsFromViewController:self];
    }]];
    [self.moreOptions addObject:(id)[LauncherMenuCustomItem
                                 title:localize(@"launcher.menu.switch_account", nil)
                                 imageName:@"person.2.fill"
                                 imageColor:[UIColor colorWithRed:0.55 green:0.35 blue:0.90 alpha:1]
                                 action:^{
        [self selectAccount:self.accountButton];
    }]];
    [self.moreOptions addObject:(id)[LauncherMenuCustomItem
                                 title:localize(@"crash_history.title", nil)
                                 imageName:@"exclamationmark.triangle.fill"
                                 imageColor:[UIColor colorWithRed:0.90 green:0.35 blue:0.25 alpha:1]
                                 action:^{
        [AMEWorldsHistory presentCrashHistoryFromViewController:self];
    }]];

    NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
    dateFormatter.dateFormat = @"MM-dd";
    NSString* date = [dateFormatter stringFromDate:NSDate.date];
    if([date isEqualToString:@"06-29"] || [date isEqualToString:@"06-30"] || [date isEqualToString:@"07-01"]) {
        [self.moreOptions addObject:(id)[LauncherMenuCustomItem
                                     title:@"Technoblade never dies!"
                                     imageName:@"" imageColor:nil action:^{
            openLink(self, [NSURL URLWithString:@"https://youtu.be/DPMluEVUqS0"]);
        }]];
    }
    
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.focusedMenuIndex = 1;
    [self setupControllerNavigation];
    [self installMenuStatusBar];
    // News card: cached copy shows instantly, fresh data replaces it
    // when it lands; offline it simply stays cached or hidden. The
    // theme notification doubles as the Settings-toggle refresh.
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(refreshNewsCard)
            name:LauncherThemeDidChangeNotification object:nil];
    __weak LauncherMenuViewController *weakMenuSelf = self;
    fetchLatestReleaseNews(^(NSDictionary *news) {
        LauncherMenuViewController *strongSelf = weakMenuSelf;
        if (!strongSelf) return;
        strongSelf.newsInfo = news;
        [strongSelf refreshNewsCard];
    });
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(menuStatusDidChange:)
        name:LoopbackVPNStatusDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(menuStatusDidChange:)
        name:DirectConnectionStatusDidChangeNotification object:nil];
    // Importing or removing the classic pairing file flips whether a
    // direct connection can be green, so refresh on JIT status too.
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(menuStatusDidChange:)
        name:BuiltinJITStatusDidChangeNotification object:nil];
    
    self.navigationController.toolbarHidden = NO;
    // JIT status toast in the toolbar. The text lives in a label that
    // shrinks its font to fit instead of truncating, and the spinner item
    // is removed from the toolbar as soon as it stops: a stopped
    // UIActivityIndicatorView still reserves its bar item, which Liquid
    // Glass renders as an empty circle next to the text.
    self.statusIndicator = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.statusIndicatorItem = [[UIBarButtonItem alloc] initWithCustomView:self.statusIndicator];
    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 260, 36)];
    self.statusLabel.font = [UIFont systemFontOfSize:13];
    self.statusLabel.textColor = UIColor.labelColor;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.numberOfLines = 1;
    self.statusLabel.adjustsFontSizeToFitWidth = YES;
    self.statusLabel.minimumScaleFactor = 0.55;
    self.statusLabelItem = [[UIBarButtonItem alloc] initWithCustomView:self.statusLabel];
    self.toolbarItems = @[];
    
    // Setup the account button and the update status icon next to it
    self.accountBtnItem = [self drawAccountButton];
    self.updateBtnItem = [self drawUpdateButton];
    self.navigationItem.rightBarButtonItem = self.updateBtnItem;
    
    [self updateAccountInfo];
    
    // Setup is first in the sidebar; Profiles (the initial screen) is row 1.
    NSIndexPath *indexPath = [NSIndexPath indexPathForRow:1 inSection:0];
    [self.tableView selectRowAtIndexPath:indexPath animated:YES scrollPosition:UITableViewScrollPositionNone];
    [self tableView:self.tableView didSelectRowAtIndexPath:indexPath];
    self.lastSelectedIndex = 1;
    
    if (getEntitlementValue(@"get-task-allow")) {
        [self displayProgress:localize(@"login.jit.checking", nil)];
        if (isJITEnabled(false)) {
            [self displayProgress:localize(@"login.jit.enabled", nil)];
            [self displayProgress:nil];
        } else if (@available(iOS 17.0, *)) {
            // enabling JIT for 17.0+ is done when we actually launch the
            // game; no status capsule for that (Mohamed, 2026-12-20)
            [self displayProgress:nil];
        } else {
            [self enableJITWithAltKit];
        }
    } else if (!NSProcessInfo.processInfo.macCatalystApp && !getenv("SIMULATOR_DEVICE_NAME")) {
        [self displayProgress:localize(@"login.jit.fail", nil)];
        [self displayProgress:nil];
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:localize(@"login.jit.fail.title", nil)
            message:localize(@"login.jit.fail.description_unsupported", nil)
            preferredStyle:UIAlertControllerStyleAlert];
        UIAlertAction* okAction = [UIAlertAction actionWithTitle:localize(@"OK", nil) style:UIAlertActionStyleDefault handler:^(id action){
            exit(-1);
        }];
        [alert addAction:okAction];
        [self presentViewController:alert animated:YES completion:nil];
    }

    // Check for updates automatically as soon as the app opens, and again
    // whenever it returns to the foreground. The top-bar icon updates on its
    // own; tapping it is only a manual re-check (or the download shortcut
    // when an update is already known to be available).
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(applicationDidBecomeActive:)
                                               name:UIApplicationDidBecomeActiveNotification
                                             object:nil];
    [self checkForAmethystUpdateManual:NO];
    [AMEWorldsHistory checkStorageAndWarnFromViewController:self];
}

// The Amethyst release this build belongs to. Bump this in the same commit
// that prepares a new release, or that release will announce itself as an
// update to its own users. Keep this in step with CFBundleShortVersionString
// in Natives/Info.plist and VERSION in the Makefile.
#define AMETHYST_CURRENT_RELEASE @"7.0"

static NSComparisonResult AMCompareReleaseVersions(NSString *a, NSString *b) {
    NSArray<NSString *> *aParts = [a componentsSeparatedByString:@"."];
    NSArray<NSString *> *bParts = [b componentsSeparatedByString:@"."];
    NSUInteger count = MAX(aParts.count, bParts.count);
    for (NSUInteger i = 0; i < count; i++) {
        int aValue = i < aParts.count ? aParts[i].intValue : 0;
        int bValue = i < bParts.count ? bParts[i].intValue : 0;
        if (aValue != bValue) return aValue < bValue ? NSOrderedAscending : NSOrderedDescending;
    }
    return NSOrderedSame;
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    [self checkForAmethystUpdateManual:NO];
    [LoopbackVPN.shared refreshStatus];
    [self refreshMenuStatus];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (UIBarButtonItem *)makeUpdateButtonItem {
    NSString *symbol;
    UIColor *color;
    NSString *label;
    switch (self.updateState) {
        case 1:
            symbol = @"checkmark.circle.fill";
            color = UIColor.systemGreenColor;
            label = [NSString stringWithFormat:@"Amethyst %@ is the latest version", AMETHYST_CURRENT_RELEASE];
            break;
        case 2:
            symbol = @"arrow.down.circle.fill";
            color = UIColor.systemOrangeColor;
            label = [NSString stringWithFormat:@"Amethyst %@ available, tap to download", self.availableUpdateVersion ?: @""];
            break;
        case 3:
            symbol = @"arrow.triangle.2.circlepath";
            color = UIColor.secondaryLabelColor;
            label = @"Update check failed, tap to retry";
            break;
        default:
            symbol = @"arrow.triangle.2.circlepath";
            color = UIColor.secondaryLabelColor;
            label = @"Checking for updates";
            break;
    }
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
    UIImage *image = [UIImage systemImageNamed:symbol withConfiguration:config];
    if (!image) image = [UIImage systemImageNamed:@"arrow.down.circle" withConfiguration:config];
    UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithImage:image
                                                              style:UIBarButtonItemStylePlain
                                                             target:self
                                                             action:@selector(updateButtonTapped:)];
    item.tintColor = color;
    item.accessibilityLabel = label;
    item.tag = 0x414D5550; // 'AMUP': identifies update icons for replacement
    if (!self.updateBtnItems) {
        self.updateBtnItems = [NSHashTable weakObjectsHashTable];
    }
    [self.updateBtnItems addObject:item];
    return item;
}

- (UIBarButtonItem *)drawUpdateButton {
    // A fresh registered instance in the current state. Registering it is
    // what lets the next state change reach whichever screen shows it,
    // including the initial Profiles screen, which is not the instance
    // stored in self.options and may not be in the content stack yet when
    // the automatic check finishes.
    self.updateBtnItem = [self makeUpdateButtonItem];
    return self.updateBtnItem;
}

- (void)collectViewControllersFrom:(UIViewController *)vc into:(NSMutableSet<UIViewController *> *)set {
    if (!vc || [set containsObject:vc]) return;
    [set addObject:vc];
    for (UIViewController *child in vc.childViewControllers) {
        [self collectViewControllersFrom:child into:set];
    }
    if ([vc isKindOfClass:UINavigationController.class]) {
        for (UIViewController *child in ((UINavigationController *)vc).viewControllers) {
            [self collectViewControllersFrom:child into:set];
        }
    }
    if ([vc isKindOfClass:UISplitViewController.class]) {
        for (UIViewController *child in ((UISplitViewController *)vc).viewControllers) {
            [self collectViewControllersFrom:child into:set];
        }
    }
    [self collectViewControllersFrom:vc.presentedViewController into:set];
}

- (void)refreshUpdateButton {
    // Build #11 proved in-place mutation is not enough: the log showed
    // state=1 updated=4, yet the visible Profiles bar stayed grey until
    // tapped. Liquid Glass snapshots bar button items, so changing
    // image/tint on an item already in the bar does not redraw it.
    // Replace the item itself in every reachable screen, including the
    // actually visible top view controller (which the earlier swap in
    // build #81 missed because it only enumerated options/content).
    NSMutableSet<UIViewController *> *screens = [NSMutableSet set];
    [self collectViewControllersFrom:self.splitViewController ?: self into:screens];
    [self collectViewControllersFrom:self into:screens];
    UIViewController *top = [self amethystTopViewController];
    [self collectViewControllersFrom:top into:screens];
    for (LauncherMenuCustomItem *option in self.options) {
        for (UIViewController *vc in option.vcArray) {
            [self collectViewControllersFrom:vc into:screens];
        }
    }

    NSUInteger replaced = 0;
    BOOL visibleReplaced = NO;
    for (UIViewController *vc in screens) {
        for (int side = 0; side < 2; side++) {
            NSArray<UIBarButtonItem *> *items = side == 0
                ? vc.navigationItem.rightBarButtonItems
                : vc.navigationItem.leftBarButtonItems;
            if (!items.count) continue;
            NSMutableArray<UIBarButtonItem *> *next = [NSMutableArray arrayWithCapacity:items.count];
            BOOL changed = NO;
            for (UIBarButtonItem *item in items) {
                if (item.tag == 0x414D5550) {
                    [next addObject:[self makeUpdateButtonItem]];
                    changed = YES;
                    replaced++;
                    if (vc == top) visibleReplaced = YES;
                } else {
                    [next addObject:item];
                }
            }
            if (changed) {
                if (side == 0) vc.navigationItem.rightBarButtonItems = next;
                else vc.navigationItem.leftBarButtonItems = next;
            }
        }
    }
    // Keep any registered item we could not reach consistent too.
    UIBarButtonItem *probe = [self makeUpdateButtonItem];
    for (UIBarButtonItem *item in self.updateBtnItems.allObjects) {
        if (item == probe) continue;
        item.image = probe.image;
        item.tintColor = probe.tintColor;
        item.accessibilityLabel = probe.accessibilityLabel;
    }
    [self.updateBtnItems removeObject:probe];
    NSLog(@"[UpdateCheck] icon refreshed state=%ld replaced=%lu visible=%@ screens=%lu",
          (long)self.updateState, (unsigned long)replaced,
          visibleReplaced ? @"YES" : @"NO", (unsigned long)screens.count);
    [self refreshUpdateBanner];
}

// Smarter update banner: when the existing update check finds a newer
// release, the main menu shows a banner with the version and a Download
// button instead of nagging with an alert on every launch. Dismissing
// hides it for that exact version only; a newer version shows it again.
// The top-bar icon keeps working exactly as before.
- (void)refreshUpdateBanner {
    if (!self.isViewLoaded) return;
    NSString *version = self.availableUpdateVersion;
    NSString *dismissed = [NSUserDefaults.standardUserDefaults
        stringForKey:@"amethyst.updateBanner.dismissedVersion"];
    BOOL shouldShow = self.updateState == 2 && version.length > 0 &&
        ![dismissed isEqualToString:version];
    if (!shouldShow) {
        if (self.updateBannerShownVersion) {
            self.updateBannerShownVersion = nil;
            self.tableView.tableHeaderView = nil;
        }
        return;
    }
    if ([self.updateBannerShownVersion isEqualToString:version] &&
        self.tableView.tableHeaderView) {
        return; // already showing this version; do not rebuild/flicker
    }
    self.updateBannerShownVersion = version;

    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 68)];
    UIVisualEffectView *bar = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
    bar.layer.cornerRadius = 14;
    bar.layer.cornerCurve = kCACornerCurveContinuous;
    bar.clipsToBounds = YES;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:bar];

    UIImageView *icon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"arrow.down.circle.fill"]];
    icon.tintColor = UIColor.systemOrangeColor;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    [bar.contentView addSubview:icon];

    UILabel *label = [[UILabel alloc] init];
    label.text = [NSString stringWithFormat:
        localize(@"update.banner.available", nil), version];
    label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    label.textColor = UIColor.labelColor;
    label.numberOfLines = 2;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [bar.contentView addSubview:label];

    UIButton *download = [UIButton buttonWithType:UIButtonTypeSystem];
    [download setTitle:localize(@"update.banner.download", nil)
              forState:UIControlStateNormal];
    download.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    [download addTarget:self action:@selector(updateBannerDownloadTapped)
       forControlEvents:UIControlEventTouchUpInside];
    download.translatesAutoresizingMaskIntoConstraints = NO;
    [bar.contentView addSubview:download];

    UIButton *dismiss = [UIButton buttonWithType:UIButtonTypeSystem];
    [dismiss setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
             forState:UIControlStateNormal];
    dismiss.tintColor = UIColor.secondaryLabelColor;
    dismiss.accessibilityLabel = localize(@"Cancel", nil);
    [dismiss addTarget:self action:@selector(updateBannerDismissTapped)
      forControlEvents:UIControlEventTouchUpInside];
    dismiss.translatesAutoresizingMaskIntoConstraints = NO;
    [bar.contentView addSubview:dismiss];

    [NSLayoutConstraint activateConstraints:@[
        [bar.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [bar.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-16],
        [bar.topAnchor constraintEqualToAnchor:header.topAnchor constant:8],
        [bar.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-4],
        [icon.leadingAnchor constraintEqualToAnchor:bar.contentView.leadingAnchor constant:12],
        [icon.centerYAnchor constraintEqualToAnchor:bar.contentView.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:24],
        [icon.heightAnchor constraintEqualToConstant:24],
        [label.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:10],
        [label.centerYAnchor constraintEqualToAnchor:bar.contentView.centerYAnchor],
        [download.leadingAnchor constraintGreaterThanOrEqualToAnchor:label.trailingAnchor constant:8],
        [download.centerYAnchor constraintEqualToAnchor:bar.contentView.centerYAnchor],
        [dismiss.leadingAnchor constraintEqualToAnchor:download.trailingAnchor constant:4],
        [dismiss.trailingAnchor constraintEqualToAnchor:bar.contentView.trailingAnchor constant:-10],
        [dismiss.centerYAnchor constraintEqualToAnchor:bar.contentView.centerYAnchor],
        [dismiss.widthAnchor constraintEqualToConstant:28],
        [dismiss.heightAnchor constraintEqualToConstant:28],
    ]];
    self.tableView.tableHeaderView = header;
}

- (void)updateBannerDownloadTapped {
    NSURL *pageURL = [NSURL URLWithString:self.availableUpdatePage ?: @"https://github.com/Ayan4k/Amethyst-iOS/releases"];
    if (pageURL) [UIApplication.sharedApplication openURL:pageURL options:@{} completionHandler:nil];
}

- (void)updateBannerDismissTapped {
    if (self.availableUpdateVersion.length > 0) {
        [NSUserDefaults.standardUserDefaults
            setObject:self.availableUpdateVersion
               forKey:@"amethyst.updateBanner.dismissedVersion"];
    }
    [self refreshUpdateBanner];
}

// The menu itself is not on screen in portrait/collapsed split view, so
// presenting an alert from self silently does nothing (top.view.window is
// nil). Always present from the actually visible view controller.
- (UIViewController *)amethystTopViewController {
    UIViewController *top = self.splitViewController ?: self;
    while (YES) {
        if (top.presentedViewController) {
            top = top.presentedViewController;
        } else if ([top isKindOfClass:UINavigationController.class] &&
                   ((UINavigationController *)top).visibleViewController) {
            top = ((UINavigationController *)top).visibleViewController;
        } else if ([top isKindOfClass:UITabBarController.class] &&
                   ((UITabBarController *)top).selectedViewController) {
            top = ((UITabBarController *)top).selectedViewController;
        } else {
            break;
        }
    }
    return top;
}

- (void)presentUpdateAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIViewController *top = [self amethystTopViewController];
    if (!top.view.window) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [top presentViewController:alert animated:YES completion:nil];
}

- (void)updateButtonTapped:(id)sender {
    NSLog(@"[UpdateCheck] icon tapped state=%ld", (long)self.updateState);
    if (self.updateState == 2) {
        NSURL *pageURL = [NSURL URLWithString:self.availableUpdatePage ?: @"https://github.com/Ayan4k/Amethyst-iOS/releases"];
        if (pageURL) [UIApplication.sharedApplication openURL:pageURL options:@{} completionHandler:nil];
        return;
    }
    // Up to date, failed, or still unknown: tapping the icon re-checks now.
    // (While a check is already running this is a no-op, so the automatic
    // check is never restarted by an impatient tap.)
    [self checkForAmethystUpdateManual:YES];
}

// Asks GitHub for the latest Amethyst release and offers it when it is newer
// than this build. Runs automatically on app open and on every return to the
// foreground (throttled to once a minute so quick app switches do not spam
// GitHub); tapping the top-bar icon forces a manual re-check. Silent on any
// failure (no network, bad JSON, rate limit): an update check must never
// block or nag. The same new version is announced at most once a day, unless
// the player asked manually.
- (void)checkForAmethystUpdateManual:(BOOL)manual {
    if (self.updateCheckInFlight) return;
    if (!manual && self.lastUpdateCheckDate &&
        [NSDate.date timeIntervalSinceDate:self.lastUpdateCheckDate] < 60) {
        return;
    }
    self.updateCheckInFlight = YES;
    self.manualUpdateCheck = manual;
    self.lastUpdateCheckDate = NSDate.date;
    NSLog(@"[UpdateCheck] %@ check started", manual ? @"manual" : @"automatic");
    self.updateState = 0;
    [self refreshUpdateButton];
    NSURL *url = [NSURL URLWithString:@"https://api.github.com/repos/Ayan4k/Amethyst-iOS/releases/latest"];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:15];
    [request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
                                   completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || !data) {
            NSLog(@"[UpdateCheck] check failed silently: %@", error.localizedDescription);
            dispatch_async(dispatch_get_main_queue(), ^{
                BOOL wasManual = self.manualUpdateCheck;
                self.updateCheckInFlight = NO;
                self.manualUpdateCheck = NO;
                self.updateState = 3;
                [self refreshUpdateButton];
                if (wasManual) {
                    [self presentUpdateAlertWithTitle:@"Couldn't check for updates"
                                              message:@"Check your connection and try again."];
                }
            });
            return;
        }
        NSDictionary *release = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![release isKindOfClass:NSDictionary.class]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                BOOL wasManual = self.manualUpdateCheck;
                self.updateCheckInFlight = NO;
                self.manualUpdateCheck = NO;
                self.updateState = 3;
                [self refreshUpdateButton];
                if (wasManual) {
                    [self presentUpdateAlertWithTitle:@"Couldn't check for updates"
                                              message:@"Check your connection and try again."];
                }
            });
            return;
        }
        NSString *tag = release[@"tag_name"];
        NSString *page = release[@"html_url"];
        if (![tag isKindOfClass:NSString.class] || tag.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                BOOL wasManual = self.manualUpdateCheck;
                self.updateCheckInFlight = NO;
                self.manualUpdateCheck = NO;
                self.updateState = 3;
                [self refreshUpdateButton];
                if (wasManual) {
                    [self presentUpdateAlertWithTitle:@"Couldn't check for updates"
                                              message:@"Check your connection and try again."];
                }
            });
            return;
        }
        NSString *latest = [tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag;
        NSLog(@"[UpdateCheck] current %@, latest %@", AMETHYST_CURRENT_RELEASE, latest);
        if (AMCompareReleaseVersions(latest, AMETHYST_CURRENT_RELEASE) != NSOrderedDescending) {
            dispatch_async(dispatch_get_main_queue(), ^{
                BOOL wasManual = self.manualUpdateCheck;
                self.updateCheckInFlight = NO;
                self.manualUpdateCheck = NO;
                self.updateState = 1;
                [self refreshUpdateButton];
                if (wasManual) {
                    NSString *message = [NSString stringWithFormat:@"Amethyst %@ is the latest version.", AMETHYST_CURRENT_RELEASE];
                    [self presentUpdateAlertWithTitle:@"You're up to date" message:message];
                }
            });
            return;
        }

        // Light up the top-bar icon even when today's alert was already shown.
        dispatch_async(dispatch_get_main_queue(), ^{
            self.updateCheckInFlight = NO;
            self.updateState = 2;
            self.availableUpdateVersion = latest;
            self.availableUpdatePage = page;
            [self refreshUpdateButton];
        });

        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSString *lastTag = [defaults stringForKey:@"amethyst.updateCheck.lastTag"];
        NSDate *lastDate = [defaults objectForKey:@"amethyst.updateCheck.lastDate"];
        BOOL wasManual = self.manualUpdateCheck;
        self.manualUpdateCheck = NO;
        if (!wasManual && [lastTag isEqualToString:latest] && lastDate &&
            [NSDate.date timeIntervalSinceDate:lastDate] < 24 * 60 * 60) {
            NSLog(@"[UpdateCheck] %@ already announced today, staying quiet", latest);
            return;
        }
        [defaults setObject:latest forKey:@"amethyst.updateCheck.lastTag"];
        [defaults setObject:NSDate.date forKey:@"amethyst.updateCheck.lastDate"];
        if (!wasManual) {
            // Automatic check: the menu banner (refreshed above with the
            // icon) is the announcement. No alert nag on every launch
            // for the same version.
            NSLog(@"[UpdateCheck] %@ shown in menu banner, no alert", latest);
            return;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *top = [self amethystTopViewController];
            if (!top.view.window) return;
            NSString *message = [NSString stringWithFormat:@"Amethyst %@ is available. You are on %@.", latest, AMETHYST_CURRENT_RELEASE];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Update available"
                                                                             message:message
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"Download" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                NSURL *pageURL = [NSURL URLWithString:page ?: @"https://github.com/Ayan4k/Amethyst-iOS/releases"];
                if (pageURL) [UIApplication.sharedApplication openURL:pageURL options:@{} completionHandler:nil];
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"Later" style:UIAlertActionStyleCancel handler:nil]];
            [top presentViewController:alert animated:YES completion:nil];
        });
    }] resume];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    NSString *lastProfile = [AMEWorldsHistory lastLaunchedProfileName];
    if (self.quickLaunchItem) {
        self.quickLaunchItem.title = lastProfile
            ? [NSString stringWithFormat:localize(@"launcher.menu.quick_launch.profile", nil), lastProfile]
            : localize(@"launcher.menu.quick_launch", nil);
        NSUInteger quickIndex = [self.options indexOfObject:self.quickLaunchItem];
        if (quickIndex != NSNotFound) {
            [self.tableView reloadRowsAtIndexPaths:
                @[[NSIndexPath indexPathForRow:(NSInteger)quickIndex inSection:0]]
                withRowAnimation:UITableViewRowAnimationNone];
        }
    }
    [self restoreHighlightedSelection];
    [self setupControllerNavigation]; // restore after a game session
    [self refreshUpdateBanner];
    // Same as the Setup screen: listening lets a WireGuard handshake or
    // a direct-connection probe flip the Connection sign on its own.
    [LoopbackVPN.shared start];
    [DirectConnection.shared refreshStatus];
    [self refreshMenuStatus];
    [self.menuStatusTimer invalidate];
    __weak LauncherMenuViewController *weakSelf = self;
    self.menuStatusTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
        [LoopbackVPN.shared refreshStatus];
        [DirectConnection.shared refreshStatus];
        [weakSelf refreshMenuStatus];
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.menuStatusTimer invalidate];
    self.menuStatusTimer = nil;
}

// Compact status bar under the menu items: Connection and Memory, each
// with the same check / cross / spinner signs as the Setup screen, so
// both can be seen without opening Setup.
- (void)installMenuStatusBar {
    UIView *footer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 60)];
    self.menuFooterView = footer;
    // Latest-release news card above the status bar, as in the old menu.
    [self installNewsCardInFooter:footer];
    UIVisualEffectView *bar = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
    bar.layer.cornerRadius = 14;
    bar.layer.cornerCurve = kCACornerCurveContinuous;
    bar.clipsToBounds = YES;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    [footer addSubview:bar];
    [NSLayoutConstraint activateConstraints:@[
        [bar.leadingAnchor constraintEqualToAnchor:footer.leadingAnchor constant:16],
        [bar.trailingAnchor constraintEqualToAnchor:footer.trailingAnchor constant:-16],
        [bar.heightAnchor constraintEqualToConstant:44],
        [bar.bottomAnchor constraintEqualToAnchor:footer.bottomAnchor constant:-6],
    ]];

    self.vpnSignContainer = [self menuStatusItemWithTitle:localize(@"Connection", nil) inBar:bar leading:YES];
    self.memorySignContainer = [self menuStatusItemWithTitle:@"Memory" inBar:bar leading:NO];
    self.vpnMenuStatus = AMEMenuStatusLoading;
    self.memoryMenuStatus = AMEMenuStatusLoading;
    [self updateMenuStatusSigns];
    self.tableView.tableFooterView = footer;
    [self refreshNewsCard];
}

// Latest-release news card above the status bar. Data comes from the
// GitHub releases API (cached, async, silent offline — see
// fetchLatestReleaseNews); tapping opens the release page, the X
// dismisses that release, and Settings > News card hides it entirely.
- (void)installNewsCardInFooter:(UIView *)footer {
    UIVisualEffectView *card = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
    card.layer.cornerRadius = 14;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.clipsToBounds = YES;
    card.hidden = YES;
    card.accessibilityIdentifier = @"news-card";
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [footer addSubview:card];
    self.newsCardView = card;
    [NSLayoutConstraint activateConstraints:@[
        [card.leadingAnchor constraintEqualToAnchor:footer.leadingAnchor constant:16],
        [card.trailingAnchor constraintEqualToAnchor:footer.trailingAnchor constant:-16],
        [card.topAnchor constraintEqualToAnchor:footer.topAnchor constant:10],
        [card.heightAnchor constraintEqualToConstant:108],
    ]];
    [card addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(newsCardTapped)]];

    UIImageView *icon = [[UIImageView alloc]
        initWithImage:[UIImage systemImageNamed:@"newspaper.fill"]];
    icon.tintColor = getAccentColor();
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    [card.contentView addSubview:icon];

    UILabel *eyebrow = [[UILabel alloc] init];
    eyebrow.text = localize(@"Latest release", nil);
    eyebrow.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    eyebrow.textColor = getAccentColor();
    eyebrow.translatesAutoresizingMaskIntoConstraints = NO;
    [card.contentView addSubview:eyebrow];
    objc_setAssociatedObject(card, &kNewsEyebrowKey, eyebrow,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    self.newsTitleLabel = [[UILabel alloc] init];
    self.newsTitleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.newsTitleLabel.textColor = UIColor.labelColor;
    self.newsTitleLabel.numberOfLines = 2;
    self.newsTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [card.contentView addSubview:self.newsTitleLabel];

    self.newsDetailLabel = [[UILabel alloc] init];
    self.newsDetailLabel.font = [UIFont systemFontOfSize:12];
    self.newsDetailLabel.textColor = UIColor.secondaryLabelColor;
    self.newsDetailLabel.numberOfLines = 3;
    self.newsDetailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [card.contentView addSubview:self.newsDetailLabel];

    UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [closeButton setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
                 forState:UIControlStateNormal];
    closeButton.tintColor = UIColor.tertiaryLabelColor;
    closeButton.accessibilityLabel = localize(@"Dismiss", nil);
    closeButton.translatesAutoresizingMaskIntoConstraints = NO;
    [closeButton addTarget:self action:@selector(newsCardDismissed)
          forControlEvents:UIControlEventTouchUpInside];
    [card.contentView addSubview:closeButton];

    [NSLayoutConstraint activateConstraints:@[
        [icon.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor constant:12],
        [icon.topAnchor constraintEqualToAnchor:card.contentView.topAnchor constant:12],
        [icon.widthAnchor constraintEqualToConstant:20],
        [icon.heightAnchor constraintEqualToConstant:20],
        [eyebrow.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:8],
        [eyebrow.centerYAnchor constraintEqualToAnchor:icon.centerYAnchor],
        [eyebrow.trailingAnchor constraintLessThanOrEqualToAnchor:closeButton.leadingAnchor constant:-4],
        [closeButton.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor constant:-8],
        [closeButton.topAnchor constraintEqualToAnchor:card.contentView.topAnchor constant:6],
        [closeButton.widthAnchor constraintEqualToConstant:28],
        [closeButton.heightAnchor constraintEqualToConstant:28],
        [self.newsTitleLabel.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor constant:12],
        [self.newsTitleLabel.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor constant:-12],
        [self.newsTitleLabel.topAnchor constraintEqualToAnchor:icon.bottomAnchor constant:6],
        [self.newsDetailLabel.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor constant:12],
        [self.newsDetailLabel.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor constant:-12],
        [self.newsDetailLabel.topAnchor constraintEqualToAnchor:self.newsTitleLabel.bottomAnchor constant:3],
        [self.newsDetailLabel.bottomAnchor constraintLessThanOrEqualToAnchor:card.contentView.bottomAnchor constant:-8],
    ]];
}

- (void)refreshNewsCard {
    if (!self.newsCardView) return;
    NSDictionary *news = self.newsInfo;
    BOOL visible = news.count > 0 && getPrefBool(@"general.news_card") &&
        ![news[@"tag"] isEqualToString:getPrefObject(@"general.news_dismissed_tag")];
    if (visible) {
        UILabel *eyebrow = objc_getAssociatedObject(self.newsCardView, &kNewsEyebrowKey);
        NSString *date = news[@"date"];
        eyebrow.text = date.length
            ? [NSString stringWithFormat:@"%@ · %@", localize(@"Latest release", nil), date]
            : localize(@"Latest release", nil);
        eyebrow.textColor = getAccentColor();
        self.newsTitleLabel.text = news[@"title"];
        self.newsDetailLabel.text = news[@"notes"];
        self.newsCardView.accessibilityLabel = news[@"title"];
    }
    if (visible == self.newsCardVisible && self.newsCardView.hidden == !visible) {
        return;
    }
    self.newsCardVisible = visible;
    self.newsCardView.hidden = !visible;
    // Footer grows by the card (108) + spacing (10) when it is shown;
    // the status bar stays pinned to the bottom either way.
    CGRect frame = self.menuFooterView.frame;
    frame.size.height = visible ? 178 : 60;
    self.menuFooterView.frame = frame;
    self.tableView.tableFooterView = self.menuFooterView;
}

- (void)newsCardTapped {
    NSString *urlString = self.newsInfo[@"url"];
    NSURL *url = urlString.length ? [NSURL URLWithString:urlString] : nil;
    if (!url) return;
    playUITapSound();
    playUISelectionHaptic();
    openLink(self, url);
}

- (void)newsCardDismissed {
    dismissLatestReleaseNews(self.newsInfo[@"tag"]);
    playUITapSound();
    playUISelectionHaptic();
    [self refreshNewsCard];
}

// One "label + sign" item pinned to one half of the bar; returns the
// fixed-size sign container whose contents swap with the status.
- (UIView *)menuStatusItemWithTitle:(NSString *)title inBar:(UIVisualEffectView *)bar leading:(BOOL)leading {
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = UIColor.labelColor;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *sign = [[UIView alloc] init];
    sign.translatesAutoresizingMaskIntoConstraints = NO;
    [bar.contentView addSubview:label];
    [bar.contentView addSubview:sign];
    NSMutableArray<NSLayoutConstraint *> *constraints = @[
        [label.centerYAnchor constraintEqualToAnchor:bar.contentView.centerYAnchor],
        [sign.centerYAnchor constraintEqualToAnchor:bar.contentView.centerYAnchor],
        [sign.widthAnchor constraintEqualToConstant:22],
        [sign.heightAnchor constraintEqualToConstant:22],
        [sign.leadingAnchor constraintEqualToAnchor:label.trailingAnchor constant:6],
    ].mutableCopy;
    if (leading) {
        self.connectionSignLabel = label;
        [constraints addObject:[label.leadingAnchor constraintEqualToAnchor:bar.contentView.leadingAnchor constant:16]];
        [constraints addObject:[sign.trailingAnchor constraintLessThanOrEqualToAnchor:bar.contentView.centerXAnchor constant:-8]];
    } else {
        [constraints addObject:[label.leadingAnchor constraintEqualToAnchor:bar.contentView.centerXAnchor constant:8]];
        [constraints addObject:[sign.trailingAnchor constraintLessThanOrEqualToAnchor:bar.contentView.trailingAnchor constant:-12]];
    }
    [NSLayoutConstraint activateConstraints:constraints];
    return sign;
}

- (void)menuStatusDidChange:(NSNotification *)notification { [self refreshMenuStatus]; }

- (void)refreshMenuStatus {
    // Entitlement read stays off the main thread, like the Setup screen;
    // the spinner shows until the first result lands.
    __weak LauncherMenuViewController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL memoryEnabled = getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit");
        LoopbackVPNStatus vpn = LoopbackVPN.shared.status;
        DirectConnectionStatus direct = DirectConnection.shared.status;
        BOOL hasClassicPairingFile = BuiltinJIT.shared.hasClassicPairingFile;
        dispatch_async(dispatch_get_main_queue(), ^{
            LauncherMenuViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.memoryMenuStatus = memoryEnabled ? AMEMenuStatusEnabled : AMEMenuStatusDisabled;
            BOOL vpnConnected = vpn == LoopbackVPNStatusWireGuardConnected ||
                vpn == LoopbackVPNStatusLocalDevVPNConnected;
            // The word names the transport that is actually up:
            // "VPN" while a loopback VPN is connected, "Connection"
            // otherwise. Green needs a transport that can really
            // reach the device: a connected VPN, or a direct
            // Wi-Fi / Personal Hotspot connection together with the
            // classic pairing file. Wi-Fi alone, with no classic
            // file and no VPN, is a red cross — direct reachability
            // by itself cannot enable JIT.
            strongSelf.connectionSignLabel.text =
                localize(vpnConnected ? @"VPN" : @"Connection", nil);
            if (vpnConnected ||
                (hasClassicPairingFile &&
                 direct == DirectConnectionStatusReachable)) {
                strongSelf.vpnMenuStatus = AMEMenuStatusEnabled;
            } else if (vpn == LoopbackVPNStatusWireGuardWaiting ||
                       vpn == LoopbackVPNStatusUnknown ||
                       (hasClassicPairingFile &&
                        direct == DirectConnectionStatusUnknown)) {
                strongSelf.vpnMenuStatus = AMEMenuStatusLoading;
            } else {
                strongSelf.vpnMenuStatus = AMEMenuStatusDisabled;
            }
            [strongSelf updateMenuStatusSigns];
        });
    });
}

- (void)updateMenuStatusSigns {
    [self setMenuStatus:self.vpnMenuStatus inContainer:self.vpnSignContainer];
    [self setMenuStatus:self.memoryMenuStatus inContainer:self.memorySignContainer];
}

- (void)setMenuStatus:(AMEMenuStatus)status inContainer:(UIView *)container {
    if (!container) return;
    for (UIView *subview in container.subviews) [subview removeFromSuperview];
    UIView *sign;
    NSString *label;
    if (status == AMEMenuStatusLoading) {
        UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [spinner startAnimating];
        sign = spinner;
        label = localize(@"setup.status.loading", nil);
    } else {
        BOOL enabled = status == AMEMenuStatusEnabled;
        UIImageView *imageView = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:enabled ? @"checkmark.circle.fill" : @"xmark.circle.fill"]];
        imageView.tintColor = enabled ? UIColor.systemGreenColor : UIColor.systemRedColor;
        imageView.contentMode = UIViewContentModeScaleAspectFit;
        sign = imageView;
        label = localize(enabled ? @"setup.status.enabled" : @"setup.status.disabled", nil);
    }
    sign.isAccessibilityElement = YES;
    sign.accessibilityLabel = label;
    sign.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:sign];
    [NSLayoutConstraint activateConstraints:@[
        [sign.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [sign.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [sign.topAnchor constraintEqualToAnchor:container.topAnchor],
        [sign.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
    ]];
}

- (UIBarButtonItem *)drawAccountButton {
    if (!self.accountBtnItem) {
        self.accountButton = [UIButton buttonWithType:UIButtonTypeCustom];
        [self.accountButton addTarget:self action:@selector(selectAccount:) forControlEvents:UIControlEventPrimaryActionTriggered];
        self.accountButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;

        self.accountButton.titleEdgeInsets = UIEdgeInsetsMake(0, 4, 0, -4);
        self.accountButton.imageView.contentMode = UIViewContentModeScaleAspectFit;
        self.accountButton.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
        self.accountBtnItem = [[UIBarButtonItem alloc] initWithCustomView:self.accountButton];
    }

    [self updateAccountInfo];
    
    return self.accountBtnItem;
}

- (void)toggleMoreOptions {
    NSUInteger moreIndex = [self.options indexOfObject:self.moreItem];
    if (moreIndex == NSNotFound || self.moreOptions.count == 0) return;
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
    for (NSUInteger i = 0; i < self.moreOptions.count; i++) {
        [paths addObject:[NSIndexPath indexPathForRow:(NSInteger)(moreIndex + 1 + i)
                                            inSection:0]];
    }
    [self.tableView beginUpdates];
    if (self.moreExpanded) {
        [self.options removeObjectsInArray:self.moreOptions];
        [self.tableView deleteRowsAtIndexPaths:paths
                              withRowAnimation:UITableViewRowAnimationFade];
        self.moreExpanded = NO;
    } else {
        NSIndexSet *indexes = [NSIndexSet indexSetWithIndexesInRange:
            NSMakeRange(moreIndex + 1, self.moreOptions.count)];
        [self.options insertObjects:self.moreOptions atIndexes:indexes];
        [self.tableView insertRowsAtIndexPaths:paths
                              withRowAnimation:UITableViewRowAnimationFade];
        self.moreExpanded = YES;
    }
    [self.tableView endUpdates];
    [self.tableView reloadRowsAtIndexPaths:
        @[[NSIndexPath indexPathForRow:(NSInteger)moreIndex inSection:0]]
        withRowAnimation:UITableViewRowAnimationNone];
    [self restoreHighlightedSelection];
}

- (void)restoreHighlightedSelection {
    // Restore the selected row when the view appears again
    NSIndexPath *indexPath = [NSIndexPath indexPathForRow:self.lastSelectedIndex inSection:0];
    [self.tableView selectRowAtIndexPath:indexPath animated:NO scrollPosition:UITableViewScrollPositionNone];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return self.options.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"cell"];
    }

    // Sidebar rows sit directly on the custom background when one is set.
    cell.backgroundColor = hasCustomBackground() ? UIColor.clearColor : nil;
    cell.textLabel.text = [self.options[indexPath.row] title];
    
    LauncherMenuCustomItem *item = self.options[indexPath.row];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold scale:UIImageSymbolScaleMedium];
    UIImage *origImage = [UIImage systemImageNamed:item.imageName withConfiguration:config];
    if (!origImage) {
        NSDictionary *fallbacks = @{
            @"puzzlepiece.extension": @"puzzlepiece",
            @"person.crop.rectangle.stack": @"person.crop.rectangle",
            @"paintpalette": @"photo.on.rectangle.angled",
            @"newspaper": @"doc.text",
            @"gearshape": @"gear",
            @"wrench.and.screwdriver": @"wrench",
            @"paperplane": @"square.and.arrow.up",
            @"chart.bar.fill": @"chart.bar",
        };
        NSString *fallback = fallbacks[item.imageName];
        if (fallback) origImage = [UIImage systemImageNamed:fallback withConfiguration:config];
    }
    cell.imageView.tintColor = item.imageColor;
    cell.imageView.contentMode = UIViewContentModeCenter;
    if (origImage) {
        // One canvas and glyph size for every sidebar icon; only the symbol
        // and its color differ per destination.
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(40, 40)];
        UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext*_Nonnull myContext) {
            [origImage drawInRect:CGRectMake((40 - origImage.size.width) / 2, (40 - origImage.size.height) / 2, origImage.size.width, origImage.size.height)];
        }];
        cell.imageView.image = [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    } else {
        cell.imageView.layer.magnificationFilter = kCAFilterNearest;
        cell.imageView.layer.minificationFilter = kCAFilterNearest;
        cell.imageView.image = [[UIImage imageNamed:item.imageName] _imageWithSize:CGSizeMake(40, 40)];
    }
    // Visible keyboard/controller focus, distinct from the selected
    // destination highlight. Only shown after arrows/D-pad are used,
    // so the untouched sidebar look is unchanged.
    if (item == self.moreItem) {
        UIImageSymbolConfiguration *chevronConfig =
            [UIImageSymbolConfiguration configurationWithPointSize:13
                weight:UIImageSymbolWeightSemibold];
        UIImageView *chevron = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:(self.moreExpanded ? @"chevron.up" : @"chevron.down")
                    withConfiguration:chevronConfig]];
        chevron.tintColor = UIColor.secondaryLabelColor;
        cell.accessoryView = chevron;
        cell.accessibilityTraits |= UIAccessibilityTraitButton;
        cell.accessibilityValue = self.moreExpanded ? @"Expanded" : @"Collapsed";
    } else {
        cell.accessoryView = nil;
        cell.accessibilityValue = nil;
    }
    BOOL focused = self.menuFocusVisible && indexPath.row == self.focusedMenuIndex;
    cell.layer.borderWidth = focused ? 2 : 0;
    cell.layer.borderColor = focused ? self.view.tintColor.CGColor : nil;
    cell.layer.cornerRadius = focused ? 10 : 0;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    // Selection feedback for real taps only: the initial programmatic
    // selection in viewDidLoad (isInitialVc) stays silent.
    if (!self.isInitialVc) {
        playUITapSound();
        playUISelectionHaptic();
    }
    LauncherMenuCustomItem *selected = self.options[indexPath.row];
    
    if (selected.action != nil) {
        [self restoreHighlightedSelection];
        ((LauncherMenuCustomItem *)selected).action();
    } else {
        if(self.isInitialVc) {
            self.isInitialVc = NO;
        } else {
            self.options[self.lastSelectedIndex].vcArray = contentNavigationController.viewControllers;
            [contentNavigationController setViewControllers:selected.vcArray animated:NO];
            self.lastSelectedIndex = indexPath.row;
        }
        selected.vcArray[0].navigationItem.rightBarButtonItems = @[self.accountBtnItem, [self drawUpdateButton]];
        if (@available(iOS 26.0, *)) {
            // iOS 26 split view adds its own sidebar toggle to the detail
            // navigation bar. Assigning displayModeButtonItem as well left
            // a second, empty glass circle next to it, so only the system
            // toggle (and the normal back button) should show.
            selected.vcArray[0].navigationItem.leftBarButtonItem = nil;
            selected.vcArray[0].navigationItem.leftItemsSupplementBackButton = false;
        } else {
            selected.vcArray[0].navigationItem.leftBarButtonItem = self.splitViewController.displayModeButtonItem;
            selected.vcArray[0].navigationItem.leftItemsSupplementBackButton = true;
        }
    }
}


#pragma mark Keyboard / controller launcher navigation

- (BOOL)launcherNavigationAllowed {
    // Never in game, never over a presented sheet/alert, never while
    // typing. In-game controller/keyboard handling stays untouched.
    if (SurfaceViewController.isRunning) return NO;
    if (!self.view.window) return NO;
    if (self.presentedViewController || self.splitViewController.presentedViewController) return NO;
    UIViewController *top = contentNavigationController.topViewController;
    if (top.presentedViewController) return NO;
    return YES;
}

- (PLPrefTableViewController *)visiblePrefController {
    UIViewController *top = contentNavigationController.topViewController;
    return [top isKindOfClass:PLPrefTableViewController.class]
        ? (PLPrefTableViewController *)top : nil;
}

- (void)moveMenuFocusBy:(NSInteger)delta {
    if (![self launcherNavigationAllowed] || !self.options.count) return;
    NSInteger old = self.focusedMenuIndex;
    if (!self.menuFocusVisible) {
        self.menuFocusVisible = YES;
        self.focusedMenuIndex = self.lastSelectedIndex;
    } else {
        self.focusedMenuIndex = MAX(0, MIN((NSInteger)self.options.count - 1,
                                           self.focusedMenuIndex + delta));
    }
    NSMutableArray *reload = [NSMutableArray arrayWithObject:
        [NSIndexPath indexPathForRow:self.focusedMenuIndex inSection:0]];
    if (old != self.focusedMenuIndex) {
        [reload addObject:[NSIndexPath indexPathForRow:old inSection:0]];
    }
    [self.tableView reloadRowsAtIndexPaths:reload withRowAnimation:UITableViewRowAnimationNone];
    [self.tableView scrollToRowAtIndexPath:reload.firstObject
        atScrollPosition:UITableViewScrollPositionMiddle animated:YES];
    playUISelectionHaptic();
}

- (void)activateMenuFocus {
    if (![self launcherNavigationAllowed]) return;
    if (!self.menuFocusVisible) { [self moveMenuFocusBy:0]; return; }
    NSIndexPath *path = [NSIndexPath indexPathForRow:self.focusedMenuIndex inSection:0];
    [self.tableView selectRowAtIndexPath:path animated:YES
        scrollPosition:UITableViewScrollPositionNone];
    [self tableView:self.tableView didSelectRowAtIndexPath:path];
}

- (void)launcherBack {
    if (![self launcherNavigationAllowed]) return;
    if (self.controllerInSettingsList) {
        self.controllerInSettingsList = NO;
        return;
    }
    [self.view.window endEditing:YES];
    if (![contentNavigationController handleLauncherBack]) {
        self.menuFocusVisible = NO;
        [self.tableView reloadData];
    }
}

- (void)focusSettingsSearch {
    if (![self launcherNavigationAllowed]) return;
    // Settings is sidebar row 2 (Setup, Profiles, Settings, ...).
    self.focusedMenuIndex = 2;
    self.menuFocusVisible = YES;
    [self activateMenuFocus];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[self visiblePrefController] focusPrefSearchBar];
    });
}

- (BOOL)canBecomeFirstResponder { return YES; }

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // Become first responder so hardware-keyboard commands arrive,
    // unless something (a text field) already is.
    if (!SurfaceViewController.isRunning) [self becomeFirstResponder];
}

// Up/Down move, Return activates, Cmd+Return plays, Cmd+F focuses
// Settings search, Esc goes back. Plain keys keep
// wantsPriorityOverSystemBehavior = NO so text fields keep theirs.
- (NSArray<UIKeyCommand *> *)keyCommands {
    NSMutableArray *commands = [NSMutableArray array];
    NSArray<NSString *> *inputs = @[UIKeyInputUpArrow, UIKeyInputDownArrow,
        @"\r", UIKeyInputEscape];
    NSArray<NSString *> *actions = @[@"menuKeyUp", @"menuKeyDown",
        @"activateMenuFocus", @"launcherBack"];
    NSArray<NSString *> *titles = @[@"shortcut.move", @"shortcut.move",
        @"shortcut.activate", @"shortcut.back"];
    for (NSUInteger i = 0; i < inputs.count; i++) {
        UIKeyCommand *cmd = [UIKeyCommand keyCommandWithInput:inputs[i]
            modifierFlags:0 action:NSSelectorFromString(actions[i])];
        cmd.discoverabilityTitle = localize(titles[i], nil);
        [commands addObject:cmd];
    }
    UIKeyCommand *play = [UIKeyCommand keyCommandWithInput:@"\r"
        modifierFlags:UIKeyModifierCommand action:@selector(menuKeyPlay)];
    play.discoverabilityTitle = localize(@"shortcut.play", nil);
    [commands addObject:play];
    UIKeyCommand *search = [UIKeyCommand keyCommandWithInput:@"f"
        modifierFlags:UIKeyModifierCommand action:@selector(focusSettingsSearch)];
    search.discoverabilityTitle = localize(@"shortcut.search", nil);
    [commands addObject:search];
    return commands;
}
- (void)menuKeyUp { [self moveMenuFocusBy:-1]; }
- (void)menuKeyDown { [self moveMenuFocusBy:1]; }
- (void)menuKeyPlay {
    if ([self launcherNavigationAllowed]) {
        [contentNavigationController playFromKeyboardShortcut];
    }
}

// D-pad / left stick move, A activates, B goes back. In Settings the
// same inputs drive the settings list. Toggle: Settings > Control >
// Controller navigation (control.controller_navigation, default on).
- (void)setupControllerNavigation {
    __weak LauncherMenuViewController *weakSelf = self;
    void (^configure)(GCController *) = ^(GCController *controller) {
        GCExtendedGamepad *pad = controller.extendedGamepad;
        if (!pad) return;
        // Already ours (menu re-appeared): do not wrap ourselves again.
        id ours = objc_getAssociatedObject(pad, @"ameLauncherPadHandler");
        if (ours && pad.valueChangedHandler == (GCExtendedGamepadValueChangedHandler)ours) return;
        // Chain any handler the game installed instead of replacing
        // it: while the game runs, inputs go to that handler only.
        GCExtendedGamepadValueChangedHandler previous = pad.valueChangedHandler;
        pad.valueChangedHandler = ^(GCExtendedGamepad *gamepad, GCControllerElement *element) {
            if (SurfaceViewController.isRunning) {
                if (previous) previous(gamepad, element);
                return;
            }
            LauncherMenuViewController *strongSelf = weakSelf;
            if (!strongSelf || !getPrefBool(@"control.controller_navigation")) return;
            if (![strongSelf launcherNavigationAllowed]) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (element == gamepad.dpad.up && gamepad.dpad.up.isPressed) {
                    [strongSelf controllerMoveBy:-1];
                } else if (element == gamepad.dpad.down && gamepad.dpad.down.isPressed) {
                    [strongSelf controllerMoveBy:1];
                } else if (element == gamepad.buttonA && gamepad.buttonA.isPressed) {
                    [strongSelf controllerActivate];
                } else if (element == gamepad.buttonB && gamepad.buttonB.isPressed) {
                    [strongSelf launcherBack];
                } else if (element == gamepad.leftThumbstick) {
                    float y = gamepad.leftThumbstick.yAxis.value;
                    if (fabsf(y) < 0.3) {
                        strongSelf.controllerStickLatched = NO;
                    } else if (!strongSelf.controllerStickLatched && fabsf(y) > 0.6) {
                        strongSelf.controllerStickLatched = YES;
                        [strongSelf controllerMoveBy:(y > 0 ? -1 : 1)];
                    }
                }
            });
        };
        objc_setAssociatedObject(pad, @"ameLauncherPadHandler",
            pad.valueChangedHandler, OBJC_ASSOCIATION_COPY_NONATOMIC);
    };
    for (GCController *controller in GCController.controllers) configure(controller);
    if (self.controllerObserverInstalled) return;
    self.controllerObserverInstalled = YES;
    [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification
        object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) { configure(note.object); }];
}

- (void)controllerMoveBy:(NSInteger)delta {
    PLPrefTableViewController *pref = [self visiblePrefController];
    if (self.controllerInSettingsList && pref) {
        [pref prefMoveFocusBy:delta];
        return;
    }
    self.controllerInSettingsList = NO;
    [self moveMenuFocusBy:delta];
}

- (void)controllerActivate {
    PLPrefTableViewController *pref = [self visiblePrefController];
    if (self.controllerInSettingsList && pref) {
        [pref prefActivateFocused];
        return;
    }
    // A on the already-open Settings destination enters its list;
    // A anywhere else opens the focused sidebar destination.
    if (pref && self.menuFocusVisible && self.focusedMenuIndex == 2) {
        self.controllerInSettingsList = YES;
        [pref prefMoveFocusBy:0];
        return;
    }
    [self activateMenuFocus];
}

- (void)selectAccount:(UIButton *)sender {
    AccountListViewController *vc = [[AccountListViewController alloc] init];
    vc.whenDelete = ^void(NSString* name) {
        if ([name isEqualToString:getPrefObject(@"internal.selected_account")]) {
            BaseAuthenticator.current = nil;
            setPrefObject(@"internal.selected_account", @"");
            [self updateAccountInfo];
        }
    };
    vc.whenItemSelected = ^void() {
        setPrefObject(@"internal.selected_account", BaseAuthenticator.current.authData[@"username"]);
        [self updateAccountInfo];
        if (sender != self.accountButton) {
            // Called from the play button, so call back to continue
            [sender sendActionsForControlEvents:UIControlEventPrimaryActionTriggered];
        }
    };
    vc.modalPresentationStyle = UIModalPresentationPopover;
    vc.preferredContentSize = CGSizeMake(350, 250);

    UIPopoverPresentationController *popoverController = vc.popoverPresentationController;
    popoverController.sourceView = sender;
    popoverController.sourceRect = sender.bounds;
    popoverController.permittedArrowDirections = UIPopoverArrowDirectionAny;
    popoverController.delegate = vc;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)updateAccountInfo {
    NSDictionary *selected = BaseAuthenticator.current.authData;
    CGSize size = CGSizeMake(contentNavigationController.view.frame.size.width, contentNavigationController.view.frame.size.height);
    
    if (selected == nil) {
        if((size.width / 3) > 200) {
            [self.accountButton setAttributedTitle:[[NSAttributedString alloc] initWithString:localize(@"login.option.select", nil)] forState:UIControlStateNormal];
        } else {
            [self.accountButton setAttributedTitle:(NSAttributedString *)@"" forState:UIControlStateNormal];
        }
        [self.accountButton setImage:[UIImage imageNamed:@"DefaultAccount"] forState:UIControlStateNormal];
        [self.accountButton sizeToFit];
        return;
    }

    // Remove the prefix "Demo." if there is
    BOOL isDemo = [selected[@"username"] hasPrefix:@"Demo."];
    NSMutableAttributedString *title = [[NSMutableAttributedString alloc] initWithString:[selected[@"username"] substringFromIndex:(isDemo?5:0)]];

    // Check if we're switching between demo and full mode
    BOOL shouldUpdateProfiles = (getenv("DEMO_LOCK")!=NULL) != isDemo;

    // Reset states
    unsetenv("DEMO_LOCK");
    setenv("GAME_DIR", [NSString stringWithFormat:@"%s/Library/Application Support/minecraft", getenv("AME_HOME")].UTF8String, 1);

    id subtitle;
    if (isDemo) {
        subtitle = localize(@"login.option.demo", nil);
        setenv("DEMO_LOCK", "1", 1);
        setenv("GAME_DIR", [NSString stringWithFormat:@"%s/.demo", getenv("AME_HOME")].UTF8String, 1);
    } else if (selected[@"xboxGamertag"] == nil) {
        subtitle = localize(@"login.option.local", nil);
    } else {
        // Display the Xbox gamertag for online accounts
        subtitle = selected[@"xboxGamertag"];
    }

    subtitle = [[NSAttributedString alloc] initWithString:subtitle attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:12]}];
    [title appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:nil]];
    [title appendAttributedString:subtitle];
    
    if((size.width / 3) > 200) {
        [self.accountButton setAttributedTitle:title forState:UIControlStateNormal];
    } else {
        [self.accountButton setAttributedTitle:(NSAttributedString *)@"" forState:UIControlStateNormal];
    }
    
    // TODO: Add caching mechanism for profile pictures
    NSURL *url = [NSURL URLWithString:[selected[@"profilePicURL"] stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"]];
    UIImage *placeholder = [UIImage imageNamed:@"DefaultAccount"];
    [self.accountButton setImageForState:UIControlStateNormal withURL:url placeholderImage:placeholder];
    [self.accountButton.imageView setImageWithURL:url placeholderImage:placeholder];
    [self.accountButton sizeToFit];

    // Update profiles and local version list if needed
    if (shouldUpdateProfiles) {
        [contentNavigationController fetchLocalVersionList];
        [contentNavigationController performSelector:@selector(reloadProfileList)];
    }

    // Update tableView whenever we have
    UITableViewController *tableVC = contentNavigationController.viewControllers.lastObject;
    if ([tableVC isKindOfClass:UITableViewController.class]) {
        [tableVC.tableView reloadData];
    }
}

- (void)displayProgress:(NSString *)status {
    self.statusGeneration++;
    NSInteger generation = self.statusGeneration;
    if (status == nil) {
        // Finished: drop the spinner item entirely (no empty circle) and
        // clear the status text after a few seconds so it does not sit
        // clipped in the bottom bar for the whole session.
        [self.statusIndicator stopAnimating];
        self.toolbarItems = self.statusLabel.text.length ? @[self.statusLabelItem] : @[];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (generation != self.statusGeneration) return;
            self.statusLabel.text = nil;
            self.toolbarItems = @[];
        });
    } else {
        CGFloat maxWidth = MIN(260.0, MAX(140.0, self.view.bounds.size.width - 140.0));
        self.statusLabel.frame = CGRectMake(0, 0, maxWidth, 36);
        self.statusLabel.text = status;
        [self.statusIndicator startAnimating];
        self.toolbarItems = @[self.statusIndicatorItem, self.statusLabelItem];
    }
}

- (void)enableJITWithAltKit {
    [ALTServerManager.sharedManager startDiscovering];
    [ALTServerManager.sharedManager autoconnectWithCompletionHandler:^(ALTServerConnection *connection, NSError *error) {
        if (error) {
            NSLog(@"[AltKit] Could not auto-connect to server. %@", error.localizedRecoverySuggestion);
            [self displayProgress:localize(@"login.jit.fail", nil)];
            [self displayProgress:nil];
        }
        [connection enableUnsignedCodeExecutionWithCompletionHandler:^(BOOL success, NSError *error) {
            if (success) {
                NSLog(@"[AltKit] Successfully enabled JIT compilation!");
                [ALTServerManager.sharedManager stopDiscovering];
                [self displayProgress:localize(@"login.jit.enabled", nil)];
                [self displayProgress:nil];
            } else {
                NSLog(@"[AltKit] Error enabling JIT: %@", error.localizedRecoverySuggestion);
                [self displayProgress:localize(@"login.jit.fail", nil)];
                [self displayProgress:nil];
            }
            [connection disconnect];
        }];
    }];
}

- (NSArray<NSURL *> *)collectDiagnosticReportItems {
    NSFileManager *fm = NSFileManager.defaultManager;
    const char *homeEnv = getenv("AME_HOME");
    if (!homeEnv || !*homeEnv) return @[];
    NSString *home = @(homeEnv);
    NSMutableArray<NSURL *> *items = [NSMutableArray array];

    for (NSString *name in @[@"latestlog.txt", @"latestlog.old.txt", @"mobilegl.log"]) {
        NSString *path = [home stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:path]) {
            [items addObject:[NSURL fileURLWithPath:path]];
        }
    }

    NSDirectoryEnumerator *enumerator =
        [fm enumeratorAtURL:[NSURL fileURLWithPath:home]
  includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                     options:NSDirectoryEnumerationSkipsHiddenFiles
                errorHandler:nil];
    NSUInteger hsErrFound = 0;
    static NSSet<NSString *> *skipDirNames;
    if (!skipDirNames) {
        skipDirNames = [NSSet setWithArray:@[@"versions", @"libraries", @"assets", @"java_runtimes"]];
    }
    for (NSURL *url in enumerator) {
        NSNumber *isDir = nil;
        [url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
        NSString *name = url.lastPathComponent;
        if (isDir.boolValue && [skipDirNames containsObject:name]) {
            [enumerator skipDescendants];
            continue;
        }
        if (!isDir.boolValue && [name hasPrefix:@"hs_err_pid"] && [url.pathExtension isEqualToString:@"log"]) {
            [items addObject:url];
            hsErrFound++;
            if (hsErrFound >= 3) break; // don't attach an unbounded number
        }
    }

    NSMutableString *info = [NSMutableString string];
    [info appendFormat:@"Amethyst version: %@-%s\n", NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"], CONFIG_TYPE];
    [info appendFormat:@"Commit: %s (%s)\n", CONFIG_COMMIT, CONFIG_BRANCH];
    [info appendFormat:@"Device: %@\n", [HostManager GetModelName]];
    [info appendFormat:@"OS: %@\n", UIDevice.currentDevice.completeOSVersion];
    const char *installType = getenv("AME_DETECTEDINST");
    [info appendFormat:@"Install type: %s\n", installType ? installType : "unknown"];
    [info appendFormat:@"Renderer: %@\n", [PLProfiles resolveKeyForCurrentProfile:@"renderer"]];

    NSString *infoPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"amethyst_diagnostic_info.txt"];
    NSError *writeError = nil;
    if ([info writeToFile:infoPath atomically:YES encoding:NSUTF8StringEncoding error:&writeError]) {
        [items addObject:[NSURL fileURLWithPath:infoPath]];
    } else {
        NSLog(@"[LauncherMenuViewController] Failed to write diagnostic info file: %@", writeError);
    }

    return items;
}

@end
