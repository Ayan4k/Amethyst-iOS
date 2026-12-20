#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#import "DBNumberedSlider.h"
#import "LauncherNavigationController.h"
#import "LauncherMenuViewController.h"
#import "LauncherPreferences.h"
#import "PLPrefTableViewController.h"
#import "UIKit+hook.h"

#import "ios_uikit_bridge.h"
#import "utils.h"

@interface PLPrefTableViewController()<UIContextMenuInteractionDelegate, UISearchBarDelegate>{}
@property(nonatomic) UIMenu* currentMenu;
@property(nonatomic) UIBarButtonItem *helpBtn;
@property(nonatomic) UISearchBar *prefSearchBar;
@property(nonatomic) NSString *prefSearchText;
@property(nonatomic) NSArray<NSArray<NSDictionary*>*> *prefFilteredContents;
@property(nonatomic) NSArray<NSNumber*> *prefFilteredSections;
@property(nonatomic) NSIndexPath *prefFocusedIndexPath;

@end

@implementation PLPrefTableViewController

- (id)init {
    self = [super init];
    [self initViewCreation];
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    if (self.prefSections) {
        self.prefSectionsVisibility = [[NSMutableArray<NSNumber *> alloc] initWithCapacity:self.prefSections.count];
        for (int i = 0; i < self.prefSections.count; i++) {
            [self.prefSectionsVisibility addObject:@(self.prefSectionsVisible)];
        }
    } else {
        // Display one singe section if prefSection is unspecified
        self.prefSectionsVisibility = (id)@[@YES];
    }
    if (self.prefSearchEnabled) {
        [self setupPrefSearchBar];
    }
}

#pragma mark Settings search

- (void)setupPrefSearchBar {
    self.prefSearchBar = [UISearchBar new];
    self.prefSearchBar.delegate = self;
    self.prefSearchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.prefSearchBar.placeholder = localize(@"preference.search_placeholder", nil);
    self.prefSearchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    self.prefSearchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.prefSearchBar.accessibilityIdentifier = @"settings-search";
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 52)];
    self.prefSearchBar.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:self.prefSearchBar];
    [NSLayoutConstraint activateConstraints:@[
        [self.prefSearchBar.topAnchor constraintEqualToAnchor:header.topAnchor constant:4],
        [self.prefSearchBar.leadingAnchor constraintEqualToAnchor:header.safeAreaLayoutGuide.leadingAnchor constant:12],
        [self.prefSearchBar.trailingAnchor constraintEqualToAnchor:header.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [self.prefSearchBar.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-4]
    ]];
    self.tableView.tableHeaderView = header;
}

- (BOOL)prefIsSearching {
    return self.prefSearchEnabled &&
        [self.prefSearchText stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length > 0;
}

- (NSInteger)prefOriginalSectionForDisplaySection:(NSInteger)section {
    if (self.prefIsSearching && section >= 0 && section < (NSInteger)self.prefFilteredSections.count) {
        return self.prefFilteredSections[section].integerValue;
    }
    return section;
}

- (NSArray<NSArray<NSDictionary*>*> *)prefDisplayContents {
    return self.prefIsSearching ? self.prefFilteredContents : self.prefContents;
}

- (NSString *)prefSectionKeyForDisplaySection:(NSInteger)section {
    NSInteger original = [self prefOriginalSectionForDisplaySection:section];
    if (original >= 0 && original < (NSInteger)self.prefSections.count) {
        return self.prefSections[original];
    }
    return nil;
}

- (NSDictionary *)prefItemAtDisplayIndexPath:(NSIndexPath *)indexPath {
    return [self prefDisplayContents][indexPath.section][indexPath.row];
}

- (NSString *)prefSearchKeywordsForKey:(NSString *)key {
    // Common synonyms so e.g. "fps" finds the frame rate settings
    static NSDictionary<NSString*, NSString*> *keywords;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @{
            @"max_framerate": @"fps frame rate hz refresh 120",
            @"vsync": @"fps frame sync tearing",
            @"frame_pacing": @"fps frame latency pacing",
            @"renderer": @"zink metal vulkan opengl gl graphics gpu",
            @"resolution": @"scale render size performance fps",
            @"dynamic_resolution": @"scale performance fps",
            @"allocated_memory": @"ram memory heap",
            @"auto_ram": @"ram memory heap",
            @"java_args": @"jvm arguments flags",
            @"env_variables": @"environment variables",
            @"manage_runtime": @"java jre jdk runtime",
            @"mouse_speed": @"cursor sensitivity",
            @"mouse_scale": @"cursor size",
            @"mouse_cursor": @"cursor pointer",
            @"virtmouse_enable": @"virtual mouse cursor",
            @"gesture_mouse": @"touch cursor",
            @"gyroscope_enable": @"gyro motion tilt",
            @"gyroscope_sensitivity": @"gyro motion",
            @"debug_always_attached_jit": @"jit",
            @"debug_skip_wait_jit": @"jit",
            @"appicon": @"icon app icon alternate home screen christmas midnight purple",
            @"custom_background": @"background wallpaper image photo theme appearance",
            @"wallpaper_library": @"wallpaper background built-in library theme appearance geode plains mesa snow nether end",
            @"custom_color": @"color colour accent tint theme appearance purple",
            @"christmas_theme": @"christmas snow theme holiday festive winter xmas",
            @"theme_pack": @"theme pack amethyst purple midnight christmas appearance color background",
            @"appearance": @"appearance dark light mode auto system theme night",
            @"background_blur": @"background blur wallpaper sharp photo theme appearance",
            @"animated_background": @"animated background stars particles motion theme",
            @"tinted_glass": @"tinted glass liquid capsule tint play profile",
            @"battery_saver": @"battery saver low power energy effects snow stars",
            @"whats_new": @"whats new update changelog version features release",
            @"intro_animation": @"intro splash animation logo startup opening launch",
            @"ui_sounds": @"sound sounds tap click audio feedback mute silent",
            @"haptics": @"haptics haptic vibration vibrate feedback tap",
            @"news_card": @"news release update latest github card announcements",
            @"hidden_sidebar": @"sidebar menu hide",
            @"performance_hud": @"fps overlay hud stats",
            @"silence_other_audio": @"sound audio mute",
            @"silence_with_switch": @"sound audio mute silent",
            @"allow_microphone": @"mic voice audio",
            @"fullscreen_airplay": @"airplay external display tv",
            @"curseforge_api_key": @"curseforge mods api key",
            @"reset_settings": @"reset defaults erase",
            @"reset_warnings": @"reset warnings",
            @"backup_export": @"backup restore export import save settings profiles share",
            @"backup_import": @"backup restore export import profile share",
            @"world_backup_reminder": @"backup world worlds reminder save",
            @"world_backup_now": @"backup world worlds save copy",
            @"storage_warning": @"storage space disk free full warning gb",
            @"storage_usage": @"storage space disk free usage size gb worlds",
            @"crash_history": @"crash crashes log logs history error report",
            @"performance_preset": @"performance preset fps quality battery fast smooth profile",
            @"keyboard_shortcuts": @"keyboard shortcuts keys hotkeys command escape arrows play search",
            @"controller_navigation": @"controller gamepad xbox playstation dualsense dpad navigation menu",
            @"prelaunch_check": @"prelaunch pre-launch check vpn memory jit mods compatibility conflict",
        };
    });
    return keywords[key] ?: @"";
}

- (BOOL)prefText:(NSString *)text matchesTokens:(NSArray<NSString*> *)tokens {
    NSString *haystack = text.lowercaseString;
    for (NSString *token in tokens) {
        if (![haystack containsString:token]) {
            return NO;
        }
    }
    return YES;
}

- (void)updatePrefSearchFilter {
    NSString *query = [self.prefSearchText stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    if (!query.length) {
        self.prefFilteredContents = nil;
        self.prefFilteredSections = nil;
        self.tableView.backgroundView = nil;
        [self.tableView reloadData];
        return;
    }
    NSArray<NSString*> *tokens = [query componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    tokens = [tokens filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];

    NSMutableArray *filteredContents = [NSMutableArray array];
    NSMutableArray *filteredSections = [NSMutableArray array];
    for (NSInteger section = 0; section < (NSInteger)self.prefContents.count; section++) {
        NSArray<NSDictionary*> *rows = self.prefContents[section];
        if (!rows.count) continue;
        NSString *sectionKey = section < (NSInteger)self.prefSections.count ? self.prefSections[section] : @"";
        NSString *sectionTitle = localize(([NSString stringWithFormat:@"preference.section.%@", sectionKey]), nil);
        BOOL sectionMatches = [self prefText:[NSString stringWithFormat:@"%@ %@", sectionTitle, sectionKey]
                              matchesTokens:tokens];
        NSMutableArray *matched = [NSMutableArray array];
        for (NSInteger row = 1; row < (NSInteger)rows.count; row++) {
            NSDictionary *item = rows[row];
            NSString *key = item[@"key"] ?: @"";
            if (sectionMatches) {
                [matched addObject:item];
                continue;
            }
            NSString *title = localize((item[@"title"] ? item[@"title"] :
                [NSString stringWithFormat:@"preference.title.%@", key]), nil);
            NSString *detail = localize(([NSString stringWithFormat:@"preference.detail.%@", key]), nil);
            if ([detail hasPrefix:@"preference.detail."]) detail = @"";
            NSString *pickList = [item[@"pickList"] isKindOfClass:NSArray.class] ?
                [item[@"pickList"] componentsJoinedByString:@" "] : @"";
            NSString *haystack = [NSString stringWithFormat:@"%@ %@ %@ %@ %@ %@",
                title, detail, [key stringByReplacingOccurrencesOfString:@"_" withString:@" "],
                sectionTitle, pickList, [self prefSearchKeywordsForKey:key]];
            if ([self prefText:haystack matchesTokens:tokens]) {
                [matched addObject:item];
            }
        }
        if (matched.count) {
            [filteredContents addObject:[@[rows[0]] arrayByAddingObjectsFromArray:matched]];
            [filteredSections addObject:@(section)];
        }
    }
    self.prefFilteredContents = filteredContents;
    self.prefFilteredSections = filteredSections;

    if (filteredContents.count) {
        self.tableView.backgroundView = nil;
    } else {
        UILabel *label = [[UILabel alloc] init];
        label.text = localize(@"preference.search_no_results", nil);
        label.textColor = UIColor.secondaryLabelColor;
        label.textAlignment = NSTextAlignmentCenter;
        label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        self.tableView.backgroundView = label;
    }
    [self.tableView reloadData];
}

- (void)searchBarTextDidBeginEditing:(UISearchBar *)searchBar {
    [searchBar setShowsCancelButton:YES animated:YES];
}

- (void)searchBarTextDidEndEditing:(UISearchBar *)searchBar {
    [searchBar setShowsCancelButton:NO animated:YES];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.prefSearchText = searchText;
    [self updatePrefSearchFilter];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    self.prefSearchText = @"";
    [searchBar resignFirstResponder];
    [self updatePrefSearchFilter];
}


- (UIBarButtonItem *)drawHelpButton {
    if (!self.helpBtn) {
        self.helpBtn = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"questionmark.circle"] style:UIBarButtonItemStyleDone target:self action:@selector(toggleDetailVisibility)];
    }
    return self.helpBtn;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Hardware-keyboard context: arrows/Return/Cmd+F act on this list
    // while Settings is the visible screen.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.view.window && !self.prefSearchBar.isFirstResponder) {
            [self becomeFirstResponder];
        }
    });

    // Put navigation buttons back in place if we're first of the navigation controller
    if (self.hasDetail && self.navigationController) {
        self.navigationItem.rightBarButtonItems = @[[sidebarViewController drawAccountButton], [self drawHelpButton]];
    }

    // Scan for child pane cells and reload them
    // FIXME: any cheaper operations?
    NSMutableArray *indexPaths = [[NSMutableArray alloc] init];
    NSArray *displayContents = [self prefDisplayContents];
    for (int section = 0; section < displayContents.count; section++) {
        NSInteger original = [self prefOriginalSectionForDisplaySection:section];
        if (!self.prefIsSearching && !self.prefSectionsVisibility[original].boolValue) {
            continue;
        }
        for (int row = 0; row < ((NSArray *)displayContents[section]).count; row++) {
            if (displayContents[section][row][@"type"] == self.typeChildPane) {
                [indexPaths addObject:[NSIndexPath indexPathForRow:row inSection:section]];
            }
        }
    }
    [self.tableView reloadRowsAtIndexPaths:indexPaths withRowAnimation:UITableViewRowAnimationNone];
}

#pragma mark UITableView

- (void)toggleDetailVisibility {
    self.prefDetailVisible = !self.prefDetailVisible;
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    if (self.prefIsSearching) {
        return self.prefFilteredContents.count;
    }
    return self.prefSectionsVisibility.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.prefIsSearching) {
        return self.prefFilteredContents[section].count;
    }
    if (self.prefSectionsVisibility[section].boolValue) {
        return self.prefContents[section].count;
    }
    return 1;
}

- (UITableViewCell *)tableView:(nonnull UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = [self prefItemAtDisplayIndexPath:indexPath];

    NSString *cellID;
    UITableViewCellStyle cellStyle;
    if (item[@"type"] == self.typeChildPane || item[@"type"] == self.typePickField) {
        cellID = @"cellValue1";
        cellStyle = UITableViewCellStyleValue1;
    } else {
        cellID = @"cellSubtitle";
        cellStyle = UITableViewCellStyleSubtitle;
    }

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:cellStyle reuseIdentifier:cellID];
        cell.textLabel.adjustsFontSizeToFitWidth = YES;
        cell.textLabel.numberOfLines = 0;
        cell.textLabel.lineBreakMode = NSLineBreakByWordWrapping;
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.lineBreakMode = NSLineBreakByWordWrapping;
    }
    // Reset cell properties, as it could be reused
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.textColor = nil;
    cell.detailTextLabel.text = nil;

    NSString *key = item[@"key"];
    if (indexPath.row == 0 && self.prefSections) {
        key = [self prefSectionKeyForDisplaySection:indexPath.section];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.textLabel.text = localize(([NSString stringWithFormat:@"preference.section.%@", key]), nil);
    } else {
        CreateView createView = item[@"type"];
        // An item may live in a different display section than the
        // section its value is stored under (Customization items still
        // store under general.*), so honour its prefSection if present.
        NSString *itemSection = item[@"prefSection"] ?: [self prefSectionKeyForDisplaySection:indexPath.section];
        createView(cell, itemSection, key, item);
        if (cell.accessoryView) {
            objc_setAssociatedObject(cell.accessoryView, @"section", itemSection, OBJC_ASSOCIATION_ASSIGN);
            objc_setAssociatedObject(cell.accessoryView, @"key", key, OBJC_ASSOCIATION_ASSIGN);
            objc_setAssociatedObject(cell.accessoryView, @"item", item, OBJC_ASSOCIATION_ASSIGN);
        }
        cell.textLabel.text = localize((item[@"title"] ? item[@"title"] :
            [NSString stringWithFormat:@"preference.title.%@", key]), nil);
    }

    // Set general properties
    BOOL destructive = [item[@"destructive"] boolValue];
    cell.imageView.tintColor = destructive ? UIColor.systemRedColor : nil;
    cell.imageView.image = [UIImage systemImageNamed:item[@"icon"]];
    
    if (cellStyle != UITableViewCellStyleValue1) {
        cell.detailTextLabel.text = nil;
        if ([item[@"hasDetail"] boolValue] && self.prefDetailVisible) {
            cell.detailTextLabel.text = localize(([NSString stringWithFormat:@"preference.detail.%@", key]), nil);
        }
    }

    // Check if one has enable condition and call if it does
    BOOL(^checkEnable)(void) = item[@"enableCondition"];
    cell.userInteractionEnabled = !checkEnable || checkEnable();
    cell.textLabel.enabled = cell.detailTextLabel.enabled = cell.userInteractionEnabled;
    [(id)cell.accessoryView setEnabled:cell.userInteractionEnabled];

    // Visible keyboard/controller focus (selection style is None on
    // most rows, so selection alone would be invisible).
    BOOL focused = [indexPath isEqual:self.prefFocusedIndexPath];
    cell.layer.borderWidth = focused ? 2 : 0;
    cell.layer.borderColor = focused ? self.view.tintColor.CGColor : nil;
    cell.layer.cornerRadius = focused ? 10 : 0;

    return cell;
}

#pragma mark initViewCreation, showAlert, checkWarn

- (void)initViewCreation {
    __weak PLPrefTableViewController *weakSelf = self;

    self.typeButton = ^void(UITableViewCell *cell, NSString *section, NSString *key, NSDictionary *item) {
        BOOL destructive = [item[@"destructive"] boolValue];
        cell.selectionStyle = UITableViewCellSelectionStyleGray;
        cell.textLabel.textColor = destructive ? UIColor.systemRedColor : weakSelf.view.tintColor;
    };

    self.typeChildPane = ^void(UITableViewCell *cell, NSString *section, NSString *key, NSDictionary *item) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleGray;
        cell.detailTextLabel.text = weakSelf.getPreference(section, key);
    };

    self.typeTextField = ^void(UITableViewCell *cell, NSString *section, NSString *key, NSDictionary *item) {
        Class cls = item[@"customClass"];
        if (!cls) cls = UITextField.class;
        UITextField *view = [[cls alloc] initWithFrame:CGRectMake(0, 0, cell.bounds.size.width / 2.1, cell.bounds.size.height)];
        [view addTarget:view action:@selector(resignFirstResponder) forControlEvents:UIControlEventEditingDidEndOnExit];
        view.adjustsFontSizeToFitWidth = YES;
        view.autocorrectionType = UITextAutocorrectionTypeNo;
        view.autocapitalizationType = UITextAutocapitalizationTypeNone;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleLeftMargin;
        //view.contentVerticalAlignment = UIControlContentVerticalAlignmentTop;
        view.delegate = weakSelf;
        //view.nonEditingLinebreakMode = NSLineBreakByCharWrapping;
        view.returnKeyType = UIReturnKeyDone;
        view.textAlignment = NSTextAlignmentRight;
        view.placeholder = localize((item[@"placeholder"] ? item[@"placeholder"] :
            [NSString stringWithFormat:@"preference.placeholder.%@", key]), nil);
        view.text = weakSelf.getPreference(section, key);
        cell.accessoryView = view;
    };

    self.typePickField = ^void(UITableViewCell *cell, NSString *section, NSString *key, NSDictionary *item) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleGray;
        cell.detailTextLabel.text = weakSelf.getPreference(section, key);
    };

    self.typeSlider = ^void(UITableViewCell *cell, NSString *section, NSString *key, NSDictionary *item) {
        DBNumberedSlider *view = [[DBNumberedSlider alloc] initWithFrame:CGRectMake(0, 0, cell.bounds.size.width / 2.1, cell.bounds.size.height)];
        [view addTarget:weakSelf action:@selector(sliderMoved:) forControlEvents:UIControlEventValueChanged];
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleLeftMargin;
        view.minimumValue = [item[@"min"] intValue];
        view.maximumValue = [item[@"max"] intValue];
        view.continuous = YES;
        view.value = [weakSelf.getPreference(section, key) intValue];
        cell.accessoryView = view;
    };

    self.typeSwitch = ^void(UITableViewCell *cell, NSString *section, NSString *key, NSDictionary *item) {
        UISwitch *view = [[UISwitch alloc] init];
        NSArray *customSwitchValue = item[@"customSwitchValue"];
        if (customSwitchValue == nil) {
            [view setOn:[weakSelf.getPreference(section, key) boolValue] animated:NO];
        } else {
            [view setOn:[weakSelf.getPreference(section, key) isEqualToString:customSwitchValue[1]] animated:NO];
        }
        [view addTarget:weakSelf action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = view;
    };
}

- (void)showAlertOnView:(UIView *)view title:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleActionSheet];
    alert.popoverPresentationController.sourceView = view;
    alert.popoverPresentationController.sourceRect = view.bounds;
    UIAlertAction *ok = [UIAlertAction actionWithTitle:localize(@"OK", nil) style:UIAlertActionStyleCancel handler:nil];
    [alert addAction:ok];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)checkWarn:(UIView *)view {
    NSDictionary *item = objc_getAssociatedObject(view, @"item");
    NSString *key = item[@"key"];

    BOOL(^isWarnable)(UIView *) = item[@"warnCondition"];
    NSString *warnKey = item[@"warnKey"];
    // Display warning if: warn condition is met and either one of these:
    // - does not have warnKey, always warn
    // - has warnKey and its value is YES, warn once and set it to NO
    if (isWarnable && isWarnable(view) && (!warnKey || [self.getPreference(@"warnings", warnKey) boolValue])) {
        if (warnKey) {
            self.setPreference(@"warnings", warnKey, @NO);
        }

        NSString *message = localize(([NSString stringWithFormat:@"preference.warn.%@", key]), nil);
        [self showAlertOnView:view title:localize(@"Warning", nil) message:message];
    }
}

#pragma mark Control event handlers

- (void)sliderMoved:(DBNumberedSlider *)sender {
    [self checkWarn:sender];
    NSString *section = objc_getAssociatedObject(sender, @"section");
    NSString *key = objc_getAssociatedObject(sender, @"key");

    sender.value = (int)sender.value;
    self.setPreference(section, key, @(sender.value));
}

- (void)switchChanged:(UISwitch *)sender {
    [self checkWarn:sender];
    NSDictionary *item = objc_getAssociatedObject(sender, @"item");
    NSString *section = objc_getAssociatedObject(sender, @"section");
    NSString *key = item[@"key"];

    // Special switches may define custom value instead of NO/YES
    NSArray *customSwitchValue = item[@"customSwitchValue"];
    self.setPreference(section, key, customSwitchValue ?
        customSwitchValue[sender.isOn] : @(sender.isOn));

    // Subtle tap feedback for every settings switch (the ui_sounds /
    // haptics switches preview their own success feedback instead, and
    // turning either off stays silent because the pref is already saved).
    if (![key isEqualToString:@"ui_sounds"] && ![key isEqualToString:@"haptics"]) {
        playUITapSound();
        playUISelectionHaptic();
    }

    void(^invokeAction)(BOOL) = item[@"action"];
    if (invokeAction) {
        invokeAction(sender.isOn);
    }

    // Some settings may affect the availability of other settings
    // In this case, a switch may request to reload to apply user interaction change
    if ([item[@"requestReload"] boolValue]) {
        // TODO: only reload needed rows
        [self.tableView reloadData];
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    if (indexPath.row == 0 && self.prefSections) {
        if (self.prefIsSearching) {
            return;
        }
        self.prefSectionsVisibility[indexPath.section] = @(![self.prefSectionsVisibility[indexPath.section] boolValue]);
        [tableView reloadSections:[NSIndexSet indexSetWithIndex:indexPath.section] withRowAnimation:UITableViewRowAnimationFade];
        return;
    }

    [self.prefSearchBar resignFirstResponder];
    NSDictionary *item = [self prefItemAtDisplayIndexPath:indexPath];

    if (item[@"type"] == self.typeButton) {
        [self tableView:tableView invokeActionWithPromptAtIndexPath:indexPath];
        return;
    } else if (item[@"type"] == self.typeChildPane) {
        [self tableView:tableView openChildPaneAtIndexPath:indexPath];
        return;
    } else if (item[@"type"] == self.typePickField) {
        [self tableView:tableView openPickerAtIndexPath:indexPath];
        return;
    } else if (realUIIdiom != UIUserInterfaceIdiomTV) {
        return;
    }

    // userInterfaceIdiom = tvOS
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    if (item[@"type"] == self.typeSwitch) {
        UISwitch *view = (id)cell.accessoryView;
        view.on = !view.isOn;
        [view sendActionsForControlEvents:UIControlEventValueChanged];
    }
}

#pragma mark External UITableView functions

- (void)tableView:(UITableView *)tableView openChildPaneAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = [self prefItemAtDisplayIndexPath:indexPath];
    UIViewController *vc = [item[@"class"] new];
    if ([item[@"canDismissWithSwipe"] boolValue]) {
        [self.navigationController pushViewController:vc animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
        nav.navigationBar.prefersLargeTitles = YES;
        nav.modalInPresentation = YES;
        [self.navigationController presentViewController:nav animated:YES completion:nil];
    }
}

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction configurationForMenuAtLocation:(CGPoint)location
{
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu * _Nullable(NSArray<UIMenuElement *> * _Nonnull suggestedActions) {
        return self.currentMenu;
    }];
}

- (_UIContextMenuStyle *)_contextMenuInteraction:(UIContextMenuInteraction *)interaction styleForMenuWithConfiguration:(UIContextMenuConfiguration *)configuration
{
    _UIContextMenuStyle *style = [_UIContextMenuStyle defaultStyle];
    style.preferredLayout = 3; // _UIContextMenuLayoutCompactMenu
    return style;
}

- (void)tableView:(UITableView *)tableView openPickerAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    NSDictionary *item = [self prefItemAtDisplayIndexPath:indexPath];

    NSString *message = nil;
    if ([item[@"hasDetail"] boolValue]) {
        message = localize(([NSString stringWithFormat:@"preference.detail.%@", item[@"key"]]), nil);
    }

    NSArray *pickKeys = item[@"pickKeys"];
    NSArray *pickList = item[@"pickList"];
    NSArray *pickImages = item[@"pickImages"];
    NSMutableArray<UIAction *> *menuItems = [[NSMutableArray alloc] init];
    for (int i = 0; i < pickList.count; i++) {
        [menuItems addObject:[UIAction
            actionWithTitle:pickList[i]
            image:(i < (int)pickImages.count ? [UIImage imageNamed:pickImages[i]] : nil)
            identifier:nil
            handler:^(UIAction *action) {
                cell.detailTextLabel.text = pickKeys[i];
                self.setPreference(item[@"prefSection"] ?: [self prefSectionKeyForDisplaySection:indexPath.section], item[@"key"], pickKeys[i]);
                void(^invokeAction)(NSString *) = item[@"action"];
                if (invokeAction) {
                    invokeAction(pickKeys[i]);
                }
            }]];
        if ([cell.detailTextLabel.text isEqualToString:pickKeys[i]]) {
            menuItems.lastObject.state = UIMenuElementStateOn;
        }
    }

    self.currentMenu = [UIMenu menuWithTitle:message children:menuItems];
    UIContextMenuInteraction *interaction = [[UIContextMenuInteraction alloc] initWithDelegate:self];
    cell.detailTextLabel.interactions = @[interaction];
    [interaction _presentMenuAtLocation:CGPointZero];
}

- (void)tableView:(UITableView *)tableView invokeActionWithPromptAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *view = [self.tableView cellForRowAtIndexPath:indexPath];
    NSDictionary *item = [self prefItemAtDisplayIndexPath:indexPath];
    NSString *key = item[@"key"];

    if ([item[@"showConfirmPrompt"] boolValue]) {
        BOOL destructive = [item[@"destructive"] boolValue];
        NSString *title = localize(@"preference.title.confirm", nil);
        NSString *message = localize(([NSString stringWithFormat:@"preference.title.confirm.%@", key]), nil);
        UIAlertController *confirmAlert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleActionSheet];
        confirmAlert.popoverPresentationController.sourceView = view;
        confirmAlert.popoverPresentationController.sourceRect = view.bounds;
        UIAlertAction *ok = [UIAlertAction actionWithTitle:localize(@"OK", nil) style:destructive?UIAlertActionStyleDestructive:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            [self tableView:tableView invokeActionAtIndexPath:indexPath];
        }];
        UIAlertAction *cancel = [UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil];
        [confirmAlert addAction:cancel];
        [confirmAlert addAction:ok];
        [self presentViewController:confirmAlert animated:YES completion:nil];
    } else {
        [self tableView:tableView invokeActionAtIndexPath:indexPath];
    }
}

- (void)tableView:(UITableView *)tableView invokeActionAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = [self prefItemAtDisplayIndexPath:indexPath];
    NSString *key = item[@"key"];

    void(^invokeAction)(void) = item[@"action"];
    if (invokeAction) {
        invokeAction();
    }
    // Rows that present their own sheet/alert (presets, shortcuts)
    // opt out of the generic "done" alert stacking on top of it.
    if ([item[@"suppressDoneAlert"] boolValue]) return;

    UIView *view = [self.tableView cellForRowAtIndexPath:indexPath];
    NSString *title = localize(([NSString stringWithFormat:@"preference.title.done.%@", key]), nil);
    [self showAlertOnView:view title:title message:nil];
}


#pragma mark Keyboard / controller navigation

- (void)focusPrefSearchBar {
    if (self.prefSearchBar) {
        [self.tableView setContentOffset:CGPointZero animated:YES];
        [self.prefSearchBar becomeFirstResponder];
    }
}

- (NSArray<NSIndexPath *> *)prefFocusableIndexPaths {
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
    for (NSInteger section = 0; section < [self numberOfSectionsInTableView:self.tableView]; section++) {
        for (NSInteger row = 0; row < [self tableView:self.tableView numberOfRowsInSection:section]; row++) {
            [paths addObject:[NSIndexPath indexPathForRow:row inSection:section]];
        }
    }
    return paths;
}

- (void)prefMoveFocusBy:(NSInteger)delta {
    NSArray<NSIndexPath *> *paths = [self prefFocusableIndexPaths];
    if (!paths.count) return;
    NSInteger index = [paths indexOfObject:self.prefFocusedIndexPath ?: paths.firstObject];
    if (index == NSNotFound) index = 0;
    else if (self.prefFocusedIndexPath) {
        index = MAX(0, MIN((NSInteger)paths.count - 1, index + delta));
    }
    NSIndexPath *old = self.prefFocusedIndexPath;
    self.prefFocusedIndexPath = paths[index];
    NSMutableArray *reload = [NSMutableArray arrayWithObject:self.prefFocusedIndexPath];
    if (old && ![old isEqual:self.prefFocusedIndexPath]) [reload addObject:old];
    [self.tableView reloadRowsAtIndexPaths:reload withRowAnimation:UITableViewRowAnimationNone];
    [self.tableView scrollToRowAtIndexPath:self.prefFocusedIndexPath
        atScrollPosition:UITableViewScrollPositionMiddle animated:YES];
}

- (void)prefActivateFocused {
    if (!self.prefFocusedIndexPath) { [self prefMoveFocusBy:0]; return; }
    NSIndexPath *path = self.prefFocusedIndexPath;
    NSDictionary *item = [self prefItemAtDisplayIndexPath:path];
    // Switch rows toggle on A/Return too, like tvOS selection does.
    if (path.row > 0 && item[@"type"] == self.typeSwitch) {
        UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:path];
        UISwitch *toggle = (id)cell.accessoryView;
        if ([toggle isKindOfClass:UISwitch.class] && toggle.isEnabled) {
            toggle.on = !toggle.isOn;
            [toggle sendActionsForControlEvents:UIControlEventValueChanged];
            return;
        }
    }
    [self tableView:self.tableView didSelectRowAtIndexPath:path];
}

- (BOOL)canBecomeFirstResponder { return YES; }

// Arrows/Return move and activate the focused row, Cmd+F focuses
// search, Esc leaves search/editing then goes back. Text fields keep
// their keys: wantsPriorityOverSystemBehavior stays NO, and the
// handlers no-op while the search bar or a text field is editing
// (except Esc, which resigns it).
- (NSArray<UIKeyCommand *> *)keyCommands {
    NSMutableArray *commands = [NSMutableArray array];
    NSArray<NSString *> *inputs = @[UIKeyInputUpArrow, UIKeyInputDownArrow,
        @"\r", UIKeyInputEscape];
    NSArray<NSString *> *actions = @[@"prefKeyUp", @"prefKeyDown",
        @"prefActivateFocusedKey", @"prefKeyBack"];
    NSArray<NSString *> *titles = @[@"shortcut.move", @"shortcut.move",
        @"shortcut.activate", @"shortcut.back"];
    for (NSUInteger i = 0; i < inputs.count; i++) {
        UIKeyCommand *cmd = [UIKeyCommand keyCommandWithInput:inputs[i]
            modifierFlags:0 action:NSSelectorFromString(actions[i])];
        cmd.discoverabilityTitle = localize(titles[i], nil);
        [commands addObject:cmd];
    }
    if (self.prefSearchEnabled) {
        UIKeyCommand *search = [UIKeyCommand keyCommandWithInput:@"f"
            modifierFlags:UIKeyModifierCommand action:@selector(focusPrefSearchBar)];
        search.discoverabilityTitle = localize(@"shortcut.search", nil);
        [commands addObject:search];
    }
    return commands;
}

- (BOOL)prefIsEditingText {
    if (self.prefSearchBar.isFirstResponder) return YES;
    for (UITableViewCell *cell in self.tableView.visibleCells) {
        if ([cell.accessoryView isKindOfClass:UITextField.class] &&
            cell.accessoryView.isFirstResponder) return YES;
    }
    return NO;
}
- (void)prefKeyUp { if (![self prefIsEditingText]) [self prefMoveFocusBy:-1]; }
- (void)prefKeyDown { if (![self prefIsEditingText]) [self prefMoveFocusBy:1]; }
- (void)prefActivateFocusedKey { if (![self prefIsEditingText]) [self prefActivateFocused]; }
- (void)prefKeyBack {
    if ([self prefIsEditingText]) { [self.view endEditing:YES]; return; }
    if (self.presentedViewController && self.navigationController.viewControllers.firstObject == self) {
        [self dismissViewControllerAnimated:YES completion:nil];
    } else if (self.navigationController.viewControllers.count > 1) {
        [self.navigationController popViewControllerAnimated:YES];
    }
}

#pragma mark UITextField

- (void)textFieldDidEndEditing:(UITextField *)sender {
    [self checkWarn:sender];
    NSString *section = objc_getAssociatedObject(sender, @"section");
    NSString *key = objc_getAssociatedObject(sender, @"key");

    self.setPreference(section, key, sender.text);
}

@end
