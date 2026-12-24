#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "LauncherMenuViewController.h"
#import "LauncherNavigationController.h"
#import "LauncherPreferences.h"
#import "LauncherPrefGameDirViewController.h"
#import "LauncherPrefManageJREViewController.h"
#import "LauncherProfileEditorViewController.h"
#import "LauncherProfilesViewController.h"
//#import "NSFileManager+NRFileManager.h"
#import "PLBackupManager.h"
#import "PLProfiles.h"
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
#import "UIKit+AFNetworking.h"
#pragma clang diagnostic pop
#import "UIKit+hook.h"
#import "installer/FabricInstallViewController.h"
#import "installer/ForgeInstallViewController.h"
#import "installer/ModpackInstallViewController.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

typedef NS_ENUM(NSUInteger, LauncherProfilesTableSection) {
    kRecentlyPlayed,
    kInstances,
    kProfiles
};

@interface LauncherProfilesViewController () <UITableViewDragDelegate, UITableViewDropDelegate, UISearchBarDelegate, UIDocumentPickerDelegate>

@property(nonatomic) UIBarButtonItem *createButtonItem;
@property(nonatomic) UISearchBar *searchBar;
@property(nonatomic, copy) NSString *searchText;
// Profile folder size strings keyed by folder path, filled in off the main
// thread so a huge instance folder never stalls scrolling.
@property(nonatomic) NSMutableDictionary<NSString *, NSString *> *sizeCache;
@property(nonatomic) NSMutableSet<NSString *> *sizeComputing;
@end

@implementation LauncherProfilesViewController

- (id)init {
    self = [super init];
    self.title = localize(@"Profiles", nil);
    return self;
}

- (NSString *)imageName {
    return @"person.crop.rectangle.stack";
}

- (void)viewDidLoad
{
    [super viewDidLoad];

    UIMenu *createMenu = [UIMenu menuWithTitle:localize(@"profile.title.create", nil) image:nil identifier:nil
    options:UIMenuOptionsDisplayInline
    children:@[
        [UIAction
            actionWithTitle:@"Vanilla" image:nil
            identifier:@"vanilla" handler:^(UIAction *action) {
                [self actionEditProfile:@{
                    @"name": @"",
                    @"lastVersionId": @"latest-release"}];
            }],
#if 0 // TODO
        [UIAction
            actionWithTitle:@"OptiFine" image:nil
            identifier:@"optifine" handler:createHandler],
#endif
        [UIAction
            actionWithTitle:@"Fabric/Quilt" image:nil
            identifier:@"fabric_or_quilt" handler:^(UIAction *action) {
                [self actionCreateFabricProfile];
            }],
        [UIAction
            actionWithTitle:@"Forge" image:nil
            identifier:@"forge" handler:^(UIAction *action) {
                [self actionCreateForgeProfile];
            }],
        [UIAction
            actionWithTitle:@"Modpack" image:nil
            identifier:@"modpack" handler:^(UIAction *action) {
                [self actionCreateModpackProfile];
            }],
        [UIAction
            actionWithTitle:@"Import modpack" image:[UIImage systemImageNamed:@"square.and.arrow.down.on.square"]
            identifier:@"import_modpack" handler:^(UIAction *action) {
                [self actionImportModpack];
            }],
        [UIAction
            actionWithTitle:localize(@"backup.profile.import_action", nil)
            image:[UIImage systemImageNamed:@"square.and.arrow.down"]
            identifier:@"import_shared_profile" handler:^(UIAction *action) {
                [PLBackupManager importFromViewController:self completion:^{
                    [PLProfiles updateCurrent];
                    [self.tableView reloadData];
                    [self.navigationController performSelector:@selector(reloadProfileList)];
                }];
            }]
    ]];
    self.createButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd menu:createMenu];
    if(@available(iOS 19.0, *)) {
        self.createButtonItem.sharesBackground = NO;
    }

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    // Profile rows carry a title plus up to two detail lines; give
    // them room so the text stays inside the row instead of spilling
    // over the rows below (explicit heights in heightForRow below).
    self.tableView.estimatedRowHeight = 84;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    // Long-press a profile to drag it into a new position.
    self.tableView.dragInteractionEnabled = YES;
    self.tableView.dragDelegate = self;
    self.tableView.dropDelegate = self;

    self.sizeCache = [NSMutableDictionary dictionary];
    self.sizeComputing = [NSMutableSet set];

    // Search filters profiles by name or version. While searching, the
    // Recently Played and instance sections hide and drag-reorder is off,
    // because row positions no longer match the saved order.
    self.searchBar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 0, 52)];
    self.searchBar.delegate = self;
    self.searchBar.placeholder = localize(@"Search profiles", nil);
    self.searchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    self.tableView.tableHeaderView = self.searchBar;

    // The selected icon pulse must not keep running in the background.
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(stopSelectedIconAnimations)
        name:UIApplicationWillResignActiveNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(refreshVisibleCells)
        name:UIApplicationDidBecomeActiveNotification object:nil];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (BOOL)isSearching {
    return self.searchText.length > 0;
}

// Profile names in display order: favorites pinned first (PLProfiles),
// filtered by the search text when there is one.
- (NSArray<NSString *> *)displayedProfileNames {
    NSArray<NSString *> *names = PLProfiles.current.orderedProfileNames;
    if (!self.isSearching) {
        return names;
    }
    NSMutableArray<NSString *> *filtered = [NSMutableArray array];
    for (NSString *name in names) {
        NSDictionary *profile = PLProfiles.current.profiles[name];
        NSString *version = [profile[@"lastVersionId"] isKindOfClass:NSString.class]
            ? profile[@"lastVersionId"] : @"";
        if ([name localizedCaseInsensitiveContainsString:self.searchText] ||
            [version localizedCaseInsensitiveContainsString:self.searchText]) {
            [filtered addObject:name];
        }
    }
    return filtered;
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.searchText = [searchText stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceCharacterSet];
    self.searchBar.showsCancelButton = self.isSearching;
    [self.tableView reloadData];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    [self searchBar:searchBar textDidChange:@""];
    [searchBar resignFirstResponder];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];

    // Put navigation buttons back in place, keeping the update status
    // icon the menu installed instead of overwriting it.
    self.navigationItem.rightBarButtonItems = @[[sidebarViewController drawAccountButton], self.createButtonItem, self.editButtonItem, [sidebarViewController drawUpdateButton]];

    // Pickup changes made in the profile editor and switching instance
    [PLProfiles updateCurrent];
    // Folder sizes may have changed while we were away (a game session,
    // a cache cleanup in the editor); recompute lazily per row.
    [self.sizeCache removeAllObjects];
    [self.tableView reloadData];
    [self.navigationController performSelector:@selector(reloadProfileList)];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopSelectedIconAnimations];
}

- (void)actionTogglePrefIsolation:(UISwitch *)sender {
    if (!sender.isOn) {
        setPrefBool(@"internal.isolated", NO);
    }
    toggleIsolatedPref(sender.isOn);
}

- (void)actionCreateFabricProfile {
    FabricInstallViewController *vc = [FabricInstallViewController new];
    [self presentNavigatedViewController:vc];
}

- (void)actionCreateForgeProfile {
    ForgeInstallViewController *vc = [ForgeInstallViewController new];
    [self presentNavigatedViewController:vc];
}

- (void)actionCreateModpackProfile {
    ModpackInstallViewController *vc = [ModpackInstallViewController new];
    [self presentNavigatedViewController:vc];
}

- (void)actionImportModpack {
    // .mrpack has no registered UTI, so accept data and let the
    // installer tell Modrinth and CurseForge packs apart by the
    // manifest inside the zip.
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    // Same entry point as an online modpack install: the navigation
    // controller queues it as a modpack download job with progress,
    // cancel and retry, and creates the profile from the pack index.
    [NSNotificationCenter.defaultCenter postNotificationName:@"InstallLocalModpack"
        object:nil userInfo:@{
            @"path": url.path,
            @"title": url.lastPathComponent.stringByDeletingPathExtension
        }];
}

- (void)actionEditProfile:(NSDictionary *)profile {
    LauncherProfileEditorViewController *vc = [LauncherProfileEditorViewController new];
    vc.profile = profile.mutableCopy;
    [self presentNavigatedViewController:vc];
}

- (void)presentNavigatedViewController:(UIViewController *)vc {
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    //nav.navigationBar.prefersLargeTitles = YES;
    [self presentViewController:nav animated:YES completion:nil];
}

#pragma mark Table view

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case kRecentlyPlayed:
            return (!self.isSearching && PLProfiles.current.recentlyPlayedProfileName)
                ? localize(@"Recently Played", nil) : nil;
        case kInstances:
            return self.isSearching ? nil : localize(@"profile.section.instance", nil);
        case kProfiles:
            return localize(@"profile.section.profiles", nil);
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case kRecentlyPlayed:
            return (!self.isSearching && PLProfiles.current.recentlyPlayedProfileName) ? 1 : 0;
        case kInstances:
            return self.isSearching ? 0 : 2;
        case kProfiles:
            return (NSInteger)self.displayedProfileNames.count;
    }
    return 0;
}

- (void)setupInstanceCell:(UITableViewCell *) cell atRow:(NSInteger)row {
    cell.userInteractionEnabled = !getenv("DEMO_LOCK");
    if (row == 0) {
        cell.imageView.image = [UIImage systemImageNamed:@"folder"];
        cell.textLabel.text = localize(@"preference.title.game_directory", nil);
        cell.detailTextLabel.text = getenv("DEMO_LOCK") ? @".demo" : getPrefObject(@"general.game_directory");
    } else {
        NSString *imageName;
        if (@available(iOS 15.0, *)) {
            imageName = @"folder.badge.gearshape";
        } else {
            imageName = @"folder.badge.gear";
        }
        cell.imageView.image = [UIImage systemImageNamed:imageName];
        cell.textLabel.text = localize(@"profile.title.separate_preference", nil);
        cell.detailTextLabel.text = localize(@"profile.detail.separate_preference", nil);
        UISwitch *view = [UISwitch new];
        [view setOn:getPrefBool(@"internal.isolated") animated:NO];
        [view addTarget:self action:@selector(actionTogglePrefIsolation:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = view;
    }
}

- (NSString *)sizeStringForProfile:(NSDictionary *)profile {
    NSString *gameDir = [PLProfiles gameDirectoryForProfile:profile];
    NSString *cached = self.sizeCache[gameDir];
    if (cached) {
        return cached;
    }
    if (![self.sizeComputing containsObject:gameDir]) {
        [self.sizeComputing addObject:gameDir];
        __weak LauncherProfilesViewController *weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            unsigned long long size = [PLProfiles sizeOfDirectoryAtPath:gameDir];
            dispatch_async(dispatch_get_main_queue(), ^{
                LauncherProfilesViewController *strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf.sizeCache[gameDir] = [PLProfiles formattedSize:size];
                [strongSelf.sizeComputing removeObject:gameDir];
                if (strongSelf.view.window) {
                    [strongSelf.tableView reloadData];
                }
            });
        });
    }
    return nil;
}

// Subtle pulse on the selected profile's icon only. One small layer
// animation, removed when the cell leaves the screen, the screen
// disappears or the app resigns active; skipped entirely in Low Power
// Mode, with Reduce Motion, or when a battery saver setting is on.
- (BOOL)selectedIconAnimationAllowed {
    if (NSProcessInfo.processInfo.lowPowerModeEnabled || UIAccessibilityIsReduceMotionEnabled()) {
        return NO;
    }
    // Battery saver lives in another settings group; read the likely keys
    // defensively -- an unknown key simply reads as off.
    return !getPrefBool(@"general.battery_saver") &&
           !getPrefBool(@"general.batterySaver") &&
           !getPrefBool(@"video.battery_saver");
}

- (void)applySelectedGlowToCell:(UITableViewCell *)cell selected:(BOOL)selected {
    CALayer *layer = cell.imageView.layer;
    [layer removeAnimationForKey:@"amethystSelectedPulse"];
    if (!selected) {
        layer.borderWidth = 0;
        layer.borderColor = nil;
        layer.transform = CATransform3DIdentity;
        return;
    }
    UIColor *accent = [UIColor colorWithRed:0.61 green:0.43 blue:0.84 alpha:1.0];
    layer.borderWidth = 2.0;
    layer.borderColor = [accent colorWithAlphaComponent:0.55].CGColor;
    if (!self.selectedIconAnimationAllowed) {
        return;
    }
    CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    pulse.fromValue = @1.0;
    pulse.toValue = @1.06;
    pulse.duration = 1.4;
    pulse.autoreverses = YES;
    pulse.repeatCount = HUGE_VALF;
    pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [layer addAnimation:pulse forKey:@"amethystSelectedPulse"];
    CABasicAnimation *border = [CABasicAnimation animationWithKeyPath:@"borderColor"];
    border.fromValue = (id)[accent colorWithAlphaComponent:0.35].CGColor;
    border.toValue = (id)[accent colorWithAlphaComponent:0.95].CGColor;
    border.duration = 1.4;
    border.autoreverses = YES;
    border.repeatCount = HUGE_VALF;
    border.timingFunction = pulse.timingFunction;
    [layer addAnimation:border forKey:@"amethystSelectedBorder"];
}

- (void)stopSelectedIconAnimations {
    for (UITableViewCell *cell in self.tableView.visibleCells) {
        [cell.imageView.layer removeAnimationForKey:@"amethystSelectedPulse"];
        [cell.imageView.layer removeAnimationForKey:@"amethystSelectedBorder"];
        cell.imageView.layer.transform = CATransform3DIdentity;
    }
}

- (void)refreshVisibleCells {
    if (self.view.window) {
        [self.tableView reloadData];
    }
}

- (void)tableView:(UITableView *)tableView didEndDisplayingCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    [cell.imageView.layer removeAnimationForKey:@"amethystSelectedPulse"];
    [cell.imageView.layer removeAnimationForKey:@"amethystSelectedBorder"];
    cell.imageView.layer.transform = CATransform3DIdentity;
}

- (void)actionToggleFavorite:(UIButton *)sender {
    NSString *name = sender.accessibilityIdentifier;
    NSDictionary *profile = PLProfiles.current.profiles[name];
    if (!profile) return;
    [PLProfiles.current setFavorite:![PLProfiles isFavoriteForProfile:profile]
                   forProfileName:name];
    [self.navigationController performSelector:@selector(reloadProfileList)];
    [self.tableView reloadData];
}

// Star toggle (+ last world thumbnail when the world has an icon.png, and
// the disclosure chevron the accessory view replaces).
- (UIView *)accessoryViewForProfileNamed:(NSString *)name profile:(NSDictionary *)profile {
    NSDictionary *world = [PLProfiles lastWorldInfoForProfile:profile];
    UIImage *worldIcon = world[@"iconPath"]
        ? [UIImage imageWithContentsOfFile:world[@"iconPath"]] : nil;
    CGFloat width = (worldIcon ? 34 : 0) + 36 + 16;
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 40)];
    CGFloat x = 0;
    if (worldIcon) {
        UIImageView *thumb = [[UIImageView alloc] initWithFrame:CGRectMake(x, 6, 28, 28)];
        thumb.image = worldIcon;
        thumb.contentMode = UIViewContentModeScaleAspectFill;
        thumb.clipsToBounds = YES;
        thumb.layer.cornerRadius = 6;
        thumb.layer.magnificationFilter = kCAFilterNearest;
        [container addSubview:thumb];
        x += 34;
    }
    BOOL favorite = [PLProfiles isFavoriteForProfile:profile];
    UIButton *star = [UIButton buttonWithType:UIButtonTypeSystem];
    star.frame = CGRectMake(x, 2, 36, 36);
    [star setImage:[UIImage systemImageNamed:favorite ? @"star.fill" : @"star"]
          forState:UIControlStateNormal];
    star.tintColor = favorite ? [UIColor systemYellowColor] : [UIColor tertiaryLabelColor];
    star.accessibilityIdentifier = name;
    star.accessibilityLabel = favorite ? localize(@"Remove from favorites", nil)
                                       : localize(@"Add to favorites", nil);
    [star addTarget:self action:@selector(actionToggleFavorite:)
        forControlEvents:UIControlEventTouchUpInside];
    [container addSubview:star];
    x += 36;
    UIImageView *chevron = [[UIImageView alloc] initWithFrame:CGRectMake(x, 12, 16, 16)];
    chevron.image = [UIImage systemImageNamed:@"chevron.right"];
    chevron.tintColor = [UIColor tertiaryLabelColor];
    chevron.contentMode = UIViewContentModeScaleAspectFit;
    [container addSubview:chevron];
    return container;
}

- (NSString *)detailTextForProfile:(NSDictionary *)profile includeSize:(BOOL)includeSize {
    NSMutableArray<NSString *> *firstLine = [NSMutableArray array];
    if ([profile[@"lastVersionId"] length] > 0) {
        [firstLine addObject:profile[@"lastVersionId"]];
    }
    NSString *playtime = [PLProfiles formattedPlaytimeForProfile:profile];
    if (playtime) {
        [firstLine addObject:[NSString stringWithFormat:@"⏱ %@", playtime]];
    }
    NSString *lastPlayed = [PLProfiles formattedLastPlayedForProfile:profile];
    if (lastPlayed) {
        [firstLine addObject:lastPlayed];
    }
    NSMutableArray<NSString *> *secondLine = [NSMutableArray array];
    NSDictionary *world = [PLProfiles lastWorldInfoForProfile:profile];
    if (world[@"name"]) {
        [secondLine addObject:[NSString stringWithFormat:@"🌍 %@", world[@"name"]]];
    }
    if (includeSize) {
        NSString *size = [self sizeStringForProfile:profile];
        if (size) {
            [secondLine addObject:size];
        }
    }
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    if (firstLine.count > 0) [lines addObject:[firstLine componentsJoinedByString:@"  ·  "]];
    if (secondLine.count > 0) [lines addObject:[secondLine componentsJoinedByString:@"  ·  "]];
    return [lines componentsJoinedByString:@"\n"];
}

- (void)setupProfileCell:(UITableViewCell *)cell atRow:(NSInteger)row {
    NSString *name = self.displayedProfileNames[row];
    NSMutableDictionary *profile = PLProfiles.current.profiles[name];

    cell.textLabel.text = profile[@"name"] ?: name;
    cell.detailTextLabel.text = [self detailTextForProfile:profile includeSize:YES];
    cell.imageView.layer.magnificationFilter = kCAFilterNearest;

    [PLProfiles loadIconForProfile:profile intoImageView:cell.imageView size:CGSizeMake(40, 40)];
    [self applySelectedGlowToCell:cell
        selected:[name isEqualToString:PLProfiles.current.selectedProfileName]];
    cell.accessoryView = [self accessoryViewForProfileNamed:name profile:profile];
    cell.accessoryType = UITableViewCellAccessoryNone;
}

- (void)setupRecentlyPlayedCell:(UITableViewCell *)cell {
    NSString *name = PLProfiles.current.recentlyPlayedProfileName;
    NSMutableDictionary *profile = PLProfiles.current.profiles[name];
    cell.textLabel.text = profile[@"name"] ?: name;
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    cell.detailTextLabel.text = [self detailTextForProfile:profile includeSize:NO];
    cell.imageView.layer.magnificationFilter = kCAFilterNearest;

    // Last world's own icon when it has one, the profile icon otherwise --
    // never a broken image.
    NSDictionary *world = [PLProfiles lastWorldInfoForProfile:profile];
    UIImage *worldIcon = world[@"iconPath"]
        ? [UIImage imageWithContentsOfFile:world[@"iconPath"]] : nil;
    if (worldIcon) {
        [cell.imageView cancelImageDownloadTask];
        cell.imageView.image = worldIcon;
        cell.imageView.contentMode = UIViewContentModeScaleAspectFill;
        cell.imageView.clipsToBounds = YES;
        cell.imageView.layer.cornerRadius = 9;
    } else {
        [PLProfiles loadIconForProfile:profile intoImageView:cell.imageView size:CGSizeMake(56, 56)];
    }
    [self applySelectedGlowToCell:cell
        selected:[name isEqualToString:PLProfiles.current.selectedProfileName]];

    BOOL isSelected = [name isEqualToString:PLProfiles.current.selectedProfileName];
    UIButton *selectButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *config = [UIButtonConfiguration filledButtonConfiguration];
    config.title = isSelected ? localize(@"Selected", nil) : localize(@"Select", nil);
    config.image = [UIImage systemImageNamed:isSelected ? @"checkmark" : @"play.fill"];
    config.imagePadding = 6;
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    selectButton.configuration = config;
    selectButton.enabled = !isSelected;
    [selectButton sizeToFit];
    [selectButton addTarget:self action:@selector(actionSelectRecentlyPlayed:)
        forControlEvents:UIControlEventTouchUpInside];
    cell.accessoryView = selectButton;
    cell.accessoryType = UITableViewCellAccessoryNone;
}

- (void)actionSelectRecentlyPlayed:(UIButton *)sender {
    NSString *name = PLProfiles.current.recentlyPlayedProfileName;
    if (!name) return;
    PLProfiles.current.selectedProfileName = name;
    [self.navigationController performSelector:@selector(reloadProfileList)];
    [self.tableView reloadData];
}

- (UITableViewCell *)tableView:(nonnull UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSString *cellID = indexPath.section == kInstances ? @"InstanceCell"
        : indexPath.section == kRecentlyPlayed ? @"RecentlyPlayedCell" : @"ProfileCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellID];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.textLabel.numberOfLines = 1;
        cell.textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.lineBreakMode = NSLineBreakByWordWrapping;
        if (indexPath.section == kProfiles) {
            cell.imageView.frame = CGRectMake(0, 0, 40, 40);
            cell.imageView.isSizeFixed = YES;
        } else if (indexPath.section == kRecentlyPlayed) {
            cell.imageView.frame = CGRectMake(0, 0, 56, 56);
            cell.imageView.isSizeFixed = YES;
        }
    } else {
        cell.imageView.image = nil;
        cell.userInteractionEnabled = YES;
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        [self applySelectedGlowToCell:cell selected:NO];
    }

    if (indexPath.section == kInstances) {
        [self setupInstanceCell:cell atRow:indexPath.row];
    } else if (indexPath.section == kRecentlyPlayed) {
        [self setupRecentlyPlayedCell:cell];
    } else {
        [self setupProfileCell:cell atRow:indexPath.row];
    }

    cell.textLabel.enabled = cell.detailTextLabel.enabled = cell.userInteractionEnabled;
    return cell;
}

// Row heights are measured from the actual title and detail text at
// the width the labels really get (icon and accessory taken out).
// Fixed heights clipped long profile names and the isolate-settings
// explanation: the text wrapped past the row and overlapped the rows
// around it, e.g. "Game directory" over "Isolate settings".
- (CGFloat)rowHeightForTitle:(NSString *)title detail:(NSString *)detail
    titleFont:(UIFont *)titleFont availableWidth:(CGFloat)availableWidth
    minimum:(CGFloat)minimum {
    if (![title isKindOfClass:NSString.class]) title = nil;
    if (![detail isKindOfClass:NSString.class]) detail = nil;
    CGFloat width = MAX(availableWidth, 120);
    CGFloat height = 24; // top and bottom padding inside the row
    if (title.length > 0) {
        height += ceil([title boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
            options:NSStringDrawingUsesLineFragmentOrigin
            attributes:@{NSFontAttributeName: titleFont} context:nil].size.height);
    }
    if (detail.length > 0) {
        UIFont *detailFont = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        height += 2 + ceil([detail boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
            options:NSStringDrawingUsesLineFragmentOrigin
            attributes:@{NSFontAttributeName: detailFont} context:nil].size.height);
    }
    return MAX(minimum, ceil(height));
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat tableWidth = tableView.bounds.size.width > 0
        ? tableView.bounds.size.width : self.view.bounds.size.width;
    UIFont *bodyFont = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    if (indexPath.section == kRecentlyPlayed) {
        NSString *name = PLProfiles.current.recentlyPlayedProfileName;
        NSDictionary *profile = PLProfiles.current.profiles[name];
        return [self rowHeightForTitle:profile[@"name"] ?: name
            detail:[self detailTextForProfile:profile includeSize:NO]
            titleFont:[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline]
            // inset-grouped margins, 56pt icon, Selected button
            availableWidth:tableWidth - 32 - 68 - 124 minimum:80];
    }
    if (indexPath.section == kInstances) {
        if (indexPath.row == 0) {
            return [self rowHeightForTitle:localize(@"preference.title.game_directory", nil)
                detail:getenv("DEMO_LOCK") ? @".demo" : getPrefObject(@"general.game_directory")
                titleFont:bodyFont
                // margins, folder icon, disclosure chevron
                availableWidth:tableWidth - 32 - 40 - 28 minimum:60];
        }
        return [self rowHeightForTitle:localize(@"profile.title.separate_preference", nil)
            detail:localize(@"profile.detail.separate_preference", nil)
            titleFont:bodyFont
            // margins, folder icon, switch
            availableWidth:tableWidth - 32 - 40 - 64 minimum:92];
    }
    NSString *name = self.displayedProfileNames[indexPath.row];
    NSDictionary *profile = PLProfiles.current.profiles[name];
    return [self rowHeightForTitle:profile[@"name"] ?: name
        detail:[self detailTextForProfile:profile includeSize:YES]
        titleFont:bodyFont
        // margins, 40pt icon, star/world/chevron accessory
        availableWidth:tableWidth - 32 - 52 - 92 minimum:68];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];

    if (indexPath.section == kInstances) {
        if (indexPath.row == 0) {
            [self.navigationController pushViewController:[LauncherPrefGameDirViewController new] animated:YES];
        }
        return;
    }
    if (indexPath.section == kRecentlyPlayed) {
        // Tapping the recent card selects it, same as its button.
        [self actionSelectRecentlyPlayed:nil];
        return;
    }

    [self actionEditProfile:PLProfiles.current.profiles[self.displayedProfileNames[indexPath.row]]];
}

#pragma mark Delete, favorite and cache cleanup

// Confirmation cards are anchored to the centre of this screen and
// presented on the next runloop turn. Anchoring to the swipe action's
// source view put the card off the right edge of the screen: that
// view slides away as the swipe closes, taking the anchor with it,
// so "Are you sure?" ended up behind/beside the Profiles screen.
- (void)presentConfirmation:(UIAlertController *)alert {
    alert.popoverPresentationController.sourceView = self.view;
    CGRect bounds = self.view.bounds;
    alert.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds), 1, 1);
    alert.popoverPresentationController.permittedArrowDirections = 0;
    __weak LauncherProfilesViewController *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf presentViewController:alert animated:YES completion:nil];
    });
}

- (void)confirmDeleteProfileNamed:(NSString *)name sourceView:(UIView *)sourceView {
    NSString *title = localize(@"preference.title.confirm", nil);
    // reusing the delete runtime message
    NSString *message = [NSString stringWithFormat:localize(@"preference.title.confirm.delete_runtime", nil), name];
    UIAlertController *confirmAlert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleActionSheet];
    __weak LauncherProfilesViewController *weakSelf = self;
    UIAlertAction *ok = [UIAlertAction actionWithTitle:localize(@"OK", nil) style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        [PLProfiles.current.profiles removeObjectForKey:name];
        if ([PLProfiles.current.selectedProfileName isEqualToString:name]) {
            // The one being deleted is the selected one, switch to the first one now
            PLProfiles.current.selectedProfileName = PLProfiles.current.orderedProfileNames.firstObject;
            [weakSelf.navigationController performSelector:@selector(reloadProfileList)];
        } else {
            [PLProfiles.current save];
        }
        [weakSelf.tableView reloadData];
    }];
    UIAlertAction *cancel = [UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil];
    [confirmAlert addAction:cancel];
    [confirmAlert addAction:ok];
    [self presentConfirmation:confirmAlert];
}

// Only the whitelist of cache/temp folders inside the profile folder is
// removed (see PLProfiles) -- worlds, mods and settings are never touched.
- (void)confirmCleanCacheForProfileNamed:(NSString *)name sourceView:(UIView *)sourceView {
    NSDictionary *profile = PLProfiles.current.profiles[name];
    if (!profile) return;
    __weak LauncherProfilesViewController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        unsigned long long cacheSize = [PLProfiles cacheSizeForProfile:profile];
        dispatch_async(dispatch_get_main_queue(), ^{
            LauncherProfilesViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            if (cacheSize == 0) {
                UIAlertController *alert = [UIAlertController
                    alertControllerWithTitle:localize(@"Clean cache", nil)
                    message:localize(@"There is no cache to clean for this profile.", nil)
                    preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil)
                    style:UIAlertActionStyleDefault handler:nil]];
                [strongSelf presentViewController:alert animated:YES completion:nil];
                return;
            }
            NSString *message = [NSString stringWithFormat:
                localize(@"Free %@ by deleting cache and temporary files for %@? Worlds, mods and settings are not touched.", nil),
                [PLProfiles formattedSize:cacheSize], name];
            UIAlertController *confirmAlert = [UIAlertController
                alertControllerWithTitle:localize(@"Clean cache", nil) message:message
                preferredStyle:UIAlertControllerStyleActionSheet];
            [confirmAlert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
                style:UIAlertActionStyleCancel handler:nil]];
            [confirmAlert addAction:[UIAlertAction
                actionWithTitle:localize(@"Clean cache", nil)
                style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        unsigned long long freed = [PLProfiles cleanCacheForProfile:profile];
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [strongSelf.sizeCache removeObjectForKey:
                                [PLProfiles gameDirectoryForProfile:profile]];
                            [strongSelf.tableView reloadData];
                            UIAlertController *done = [UIAlertController
                                alertControllerWithTitle:localize(@"Clean cache", nil)
                                message:[NSString stringWithFormat:
                                    localize(@"Freed %@.", nil), [PLProfiles formattedSize:freed]]
                                preferredStyle:UIAlertControllerStyleAlert];
                            [done addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil)
                                style:UIAlertActionStyleDefault handler:nil]];
                            [strongSelf presentViewController:done animated:YES completion:nil];
                        });
                    });
                }]];
            [strongSelf presentConfirmation:confirmAlert];
        });
    });
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (editingStyle != UITableViewCellEditingStyleDelete || indexPath.section != kProfiles) return;
    [self confirmDeleteProfileNamed:self.displayedProfileNames[indexPath.row]
        sourceView:[tableView cellForRowAtIndexPath:indexPath]];
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (indexPath.section != kProfiles || PLProfiles.current.profiles.count==1) {
        return UITableViewCellEditingStyleNone;
    }
    return UITableViewCellEditingStyleDelete;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != kProfiles) return nil;
    NSString *name = self.displayedProfileNames[indexPath.row];
    BOOL favorite = [PLProfiles isFavoriteForProfile:PLProfiles.current.profiles[name]];
    __weak LauncherProfilesViewController *weakSelf = self;
    UIContextualAction *star = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
        title:favorite ? localize(@"Unfavorite", nil) : localize(@"Favorite", nil)
        handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
            [PLProfiles.current setFavorite:!favorite forProfileName:name];
            [weakSelf.navigationController performSelector:@selector(reloadProfileList)];
            [weakSelf.tableView reloadData];
            completion(YES);
        }];
    star.image = [UIImage systemImageNamed:favorite ? @"star.slash" : @"star.fill"];
    star.backgroundColor = [UIColor systemYellowColor];
    return [UISwipeActionsConfiguration configurationWithActions:@[star]];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != kProfiles) return nil;
    NSString *name = self.displayedProfileNames[indexPath.row];
    __weak LauncherProfilesViewController *weakSelf = self;
    NSMutableArray<UIContextualAction *> *actions = [NSMutableArray array];
    if (PLProfiles.current.profiles.count > 1) {
        UIContextualAction *delete = [UIContextualAction
            contextualActionWithStyle:UIContextualActionStyleDestructive
            title:localize(@"Delete", nil)
            handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
                [weakSelf confirmDeleteProfileNamed:name sourceView:sourceView];
                completion(YES);
            }];
        delete.image = [UIImage systemImageNamed:@"trash"];
        [actions addObject:delete];
    }
    // Share this profile as one file (settings + mod list).
    UIContextualAction *share = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
        title:localize(@"backup.profile.share_action", nil)
        handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
            [PLBackupManager shareProfileNamed:name
                            fromViewController:weakSelf
                                    sourceView:sourceView];
            completion(YES);
        }];
    share.image = [UIImage systemImageNamed:@"square.and.arrow.up"];
    share.backgroundColor = [UIColor systemBlueColor];
    [actions addObject:share];
    UIContextualAction *clean = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
        title:localize(@"Clean cache", nil)
        handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
            [weakSelf confirmCleanCacheForProfileNamed:name sourceView:sourceView];
            completion(YES);
        }];
    clean.image = [UIImage systemImageNamed:@"sparkles"];
    clean.backgroundColor = [UIColor systemTealColor];
    [actions addObject:clean];
    return [UISwipeActionsConfiguration configurationWithActions:actions];
}

#pragma mark Reordering profiles

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    // No reordering while searching: filtered rows do not map to the
    // saved order. Clear the search to drag profiles again.
    return indexPath.section == kProfiles && !self.isSearching;
}

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)sourceIndexPath toIndexPath:(NSIndexPath *)destinationIndexPath {
    NSMutableArray<NSString *> *names = PLProfiles.current.orderedProfileNames.mutableCopy;
    NSString *name = names[sourceIndexPath.row];
    [names removeObjectAtIndex:sourceIndexPath.row];
    [names insertObject:name atIndex:destinationIndexPath.row];
    // Selected profile is stored by name, so reordering never changes it.
    [PLProfiles.current setProfileOrder:names];
    [self.navigationController performSelector:@selector(reloadProfileList)];
}

- (NSIndexPath *)tableView:(UITableView *)tableView targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)sourceIndexPath toProposedIndexPath:(NSIndexPath *)proposedDestinationIndexPath {
    NSInteger count = (NSInteger)PLProfiles.current.profiles.count;
    NSInteger row = proposedDestinationIndexPath.row;
    if (proposedDestinationIndexPath.section != kProfiles) {
        // Keep profiles inside their own section.
        row = proposedDestinationIndexPath.section < kProfiles ? 0 : count - 1;
    }
    // Favorites stay pinned on top, so a drag cannot cross the boundary
    // between favorites and the rest; reorder inside your own group.
    NSArray<NSString *> *names = PLProfiles.current.orderedProfileNames;
    NSInteger favoriteCount = 0;
    for (NSString *name in names) {
        if ([PLProfiles isFavoriteForProfile:PLProfiles.current.profiles[name]]) {
            favoriteCount++;
        }
    }
    if (sourceIndexPath.row < favoriteCount) {
        row = MIN(MAX(row, 0), favoriteCount - 1);
    } else {
        row = MIN(MAX(row, favoriteCount), count - 1);
    }
    return [NSIndexPath indexPathForRow:row inSection:kProfiles];
}

- (NSArray<UIDragItem *> *)tableView:(UITableView *)tableView itemsForBeginningDragSession:(id<UIDragSession>)session atIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != kProfiles || self.isSearching) return @[];
    NSString *name = PLProfiles.current.orderedProfileNames[indexPath.row];
    UIDragItem *item = [[UIDragItem alloc] initWithItemProvider:[[NSItemProvider alloc] initWithObject:name]];
    item.localObject = name;
    return @[item];
}

- (BOOL)tableView:(UITableView *)tableView canHandleDropSession:(id<UIDropSession>)session {
    return session.localDragSession != nil;
}

- (UITableViewDropProposal *)tableView:(UITableView *)tableView dropSessionDidUpdate:(id<UIDropSession>)session withDestinationIndexPath:(NSIndexPath *)destinationIndexPath {
    if (destinationIndexPath.section != kProfiles || self.isSearching) {
        return [[UITableViewDropProposal alloc] initWithDropOperation:UIDropOperationForbidden];
    }
    return [[UITableViewDropProposal alloc] initWithDropOperation:UIDropOperationMove intent:UITableViewDropIntentInsertAtDestinationIndexPath];
}

- (void)tableView:(UITableView *)tableView performDropWithCoordinator:(id<UITableViewDropCoordinator>)coordinator {
    NSIndexPath *destination = coordinator.destinationIndexPath;
    if (!destination || destination.section != kProfiles) return;
    // Dropping below the last row reports row == count; clamp to the end.
    if (destination.row >= (NSInteger)PLProfiles.current.profiles.count) {
        destination = [NSIndexPath indexPathForRow:(NSInteger)PLProfiles.current.profiles.count - 1 inSection:kProfiles];
    }
    for (id<UITableViewDropItem> dropItem in coordinator.items) {
        NSIndexPath *source = dropItem.sourceIndexPath;
        if (!source) continue;
        destination = [self tableView:tableView
            targetIndexPathForMoveFromRowAtIndexPath:source
            toProposedIndexPath:destination];
        [tableView performBatchUpdates:^{
            [self tableView:tableView moveRowAtIndexPath:source toIndexPath:destination];
            [tableView moveRowAtIndexPath:source toIndexPath:destination];
        } completion:nil];
        [coordinator dropItem:dropItem.dragItem toRowAtIndexPath:destination];
    }
}

@end
