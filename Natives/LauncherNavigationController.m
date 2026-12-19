#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "authenticator/BaseAuthenticator.h"
#import "AFNetworking.h"
#import "ALTServerConnection.h"
#import "CustomControlsViewController.h"
#import "DownloadProgressViewController.h"
#import "DownloadQueueManager.h"
#import "JavaGUIViewController.h"
#import "JavaLauncher.h"
#import "LauncherMenuViewController.h"
#import "LauncherNavigationController.h"
#import "LauncherPreferences.h"
#import "LauncherWorldsHistory.h"
#import "MinecraftResourceDownloadTask.h"
#import "MinecraftResourceUtils.h"
#import "PickTextField.h"
#import "PLPickerView.h"
#import "PLProfiles.h"
#import "SurfaceViewController.h"
#import "UZKArchive.h"
#import "UIKit+AFNetworking.h"
#import "UIKit+hook.h"
#import "ios_uikit_bridge.h"
#import "utils.h"
#import "jit/BuiltinJIT.h"
#import "jit/LoopbackVPN.h"

#import <objc/runtime.h>
#include <sys/time.h>

#define AUTORESIZE_MASKS UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin

static void *ProgressObserverContext = &ProgressObserverContext;

@interface LauncherNavigationController () <UIDocumentPickerDelegate, UIPickerViewDataSource, PLPickerViewDelegate, UIPopoverPresentationControllerDelegate> {
}

@property(nonatomic) MinecraftResourceDownloadTask* task;
@property(nonatomic) UINavigationController* progressVC;
@property(nonatomic) NSArray* globalToolbarItems;
@property(nonatomic) PLPickerView* versionPickerView;
@property(nonatomic) PickTextField* versionTextField;
@property(nonatomic) UIButton* buttonInstall;
@property(nonatomic) UIBarButtonItem* buttonInstallItem;
@property(nonatomic) NSLayoutConstraint* profileSelectorWidthConstraint;
@property(nonatomic) UIVisualEffectView* playGlassView;
@property(nonatomic) UIVisualEffectView* selectorGlassView;
@property(nonatomic) int profileSelectedAt;
// Pre-launch check + launch loading overlay.
@property(nonatomic) BOOL prelaunchCheckInFlight;
@property(nonatomic) BOOL modWarningBypassOnce;
- (NSArray<NSString *> *)modCompatibilityWarnings;
@property(nonatomic) UIView *launchLoadingView;
@property(nonatomic) UILabel *launchLoadingStatusLabel;
@property(nonatomic) NSInteger launchLoadingGeneration;
@property(nonatomic) NSString *pendingLaunchProfileName;
@property(nonatomic) NSString *pendingLaunchVersionId;
- (void)launchMinecraftWithPrelaunchCheck:(UIButton *)sender;
- (void)showLaunchLoadingOverlayWithStatus:(NSString *)status;
- (void)dismissLaunchLoadingOverlay;
- (void)enqueueVersionDownload:(NSDictionary *)object versionId:(NSString *)versionId;
- (void)enqueueModpackDownloadFromAPI:(id)api detail:(NSDictionary *)detail atIndex:(NSUInteger)index;
- (void)enqueueResourceDownloadWithTitle:(NSString *)title subtitle:(NSString *)subtitle
    kind:(NSString *)kind retry:(void (^)(void))retry
    begin:(void (^)(MinecraftResourceDownloadTask *task))begin;
- (void)refreshDownloadInteractionForTask:(MinecraftResourceDownloadTask *)task;

@end

@implementation LauncherNavigationController

// Width for the profile selector in the bottom toolbar. The old formula
// (80% of the smaller screen dimension) left no room for the Play button
// on narrow phones in portrait, so Play was squeezed off-screen and only
// appeared in landscape. Cap the selector so Play always keeps its space;
// on wide screens the old width is unchanged.
- (CGFloat)profileSelectorWidth {
    CGFloat preferred = MIN(self.view.frame.size.width, self.view.frame.size.height) * 0.8 - 40;
    CGFloat available = self.view.frame.size.width - 140; // Play button + spacing/margins
    return MAX(MIN(preferred, available), 160);
}

// Liquid Glass stretch on touch, like the system bar button items at
// the top: the capsule and its control scale up together with a spring
// while touched and settle back on release. The glass effects are also
// marked interactive, but the controls sit above the capsules and take
// the touches, so the effect alone never sees them.
- (void)setGlassCapsule:(UIView *)capsule control:(UIView *)control stretched:(BOOL)stretched {
    CGAffineTransform transform = stretched ? CGAffineTransformMakeScale(1.05, 1.12) : CGAffineTransformIdentity;
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.55 initialSpringVelocity:0.8
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        capsule.transform = transform;
        control.transform = transform;
    } completion:nil];
}

- (void)playGlassTouchDown {
    playUIPlayHaptic();
    playUITapSound();
    [self setGlassCapsule:self.playGlassView control:self.buttonInstall stretched:YES];
}

- (void)playGlassTouchUp {
    [self setGlassCapsule:self.playGlassView control:self.buttonInstall stretched:NO];
}

- (void)selectorGlassTouchDown {
    [self setGlassCapsule:self.selectorGlassView control:self.versionTextField stretched:YES];
}

- (void)selectorGlassTouchUp {
    [self setGlassCapsule:self.selectorGlassView control:self.versionTextField stretched:NO];
}


- (void)applyAccentColor {
    // Play capsule follows the accent colour live (blended with the
    // custom background when tinted glass is on); the profile-selector
    // capsule takes a subtle tint from the same source, or stays plain
    // glass when tinted glass is off. The two capsules stay separate.
    // Cancel red is re-applied by setInteractionEnabled:forDownloading:
    // when downloading.
    if (self.playGlassView) {
        [self.playGlassView.effect setValue:getPlayGlassTintColor()
                                     forKey:@"tintColor"];
    } else if (self.buttonInstall) {
        self.buttonInstall.backgroundColor = getAccentColor();
    }
    if (self.selectorGlassView) {
        [self.selectorGlassView.effect setValue:getGlassTintColor(0.2)
                                         forKey:@"tintColor"];
    }
}

- (void)viewDidLoad
{
    [super viewDidLoad];

    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(applyAccentColor)
        name:LauncherThemeDidChangeNotification object:nil];
    // Posted by SurfaceViewController when the game surface is on
    // screen; fades the launch loading overlay out.
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(dismissLaunchLoadingOverlay)
        name:@"AmethystGameSurfaceReadyNotification" object:nil];

    if ([self respondsToSelector:@selector(setNeedsUpdateOfScreenEdgesDeferringSystemGestures)]) {
        [self setNeedsUpdateOfScreenEdgesDeferringSystemGestures];
    }
    UIToolbar *targetToolbar = self.toolbar;
    BOOL hasLiquidGlass = _UISolariumEnabled && _UISolariumEnabled();
    
    if(hasLiquidGlass) {
        // No blur/material strip behind the bottom bar: the two glass
        // capsules float over the content like the top bar items do.
        UIToolbarAppearance *toolbarAppearance = [[UIToolbarAppearance alloc] init];
        [toolbarAppearance configureWithTransparentBackground];
        toolbarAppearance.shadowColor = UIColor.clearColor;
        targetToolbar.standardAppearance = toolbarAppearance;
        targetToolbar.scrollEdgeAppearance = toolbarAppearance;
        targetToolbar.compactAppearance = toolbarAppearance;
        targetToolbar.backgroundColor = UIColor.clearColor;
        self.versionTextField = [[PickTextField alloc] initWithFrame:CGRectMake(0, 0, [self profileSelectorWidth], 36)];
        self.progressViewMain = [[UIProgressView alloc] initWithFrame:CGRectMake(20, -5, self.versionTextField.frame.size.width-40, 0)];
    } else {
        self.versionTextField = [[PickTextField alloc] initWithFrame:CGRectMake(4, 4, self.toolbar.frame.size.width * 0.8 - 8, self.toolbar.frame.size.height - 8)];
        self.progressViewMain = [[UIProgressView alloc] initWithFrame:CGRectMake(0, 0, targetToolbar.frame.size.width, 0)];
    }
    [self.versionTextField addTarget:self.versionTextField action:@selector(resignFirstResponder) forControlEvents:UIControlEventEditingDidEndOnExit];
    self.versionTextField.autoresizingMask = AUTORESIZE_MASKS;
    self.versionTextField.placeholder = @"Specify version...";
    self.versionTextField.leftView = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, 40, 40)];
    self.versionTextField.rightView = [[UIImageView alloc] initWithImage:[[UIImage imageNamed:@"SpinnerArrow"] _imageWithSize:CGSizeMake(30, 30)]];
    self.versionTextField.rightView.frame = CGRectMake(0, 0, self.versionTextField.frame.size.height * 0.9, self.versionTextField.frame.size.height * 0.9);
    self.versionTextField.leftViewMode = UITextFieldViewModeAlways;
    self.versionTextField.rightViewMode = UITextFieldViewModeAlways;
    self.versionTextField.textAlignment = NSTextAlignmentCenter;

    self.versionPickerView = [[PLPickerView alloc] init];
    self.versionPickerView.delegate = self;
    self.versionPickerView.dataSource = self;

    [self reloadProfileList];

    self.versionTextField.inputView = self.versionPickerView;
    [self.versionTextField setupDoneButtonWithTarget:self action:@selector(versionClosePicker)];

    UIView *textFieldContainer = nil;
    if(hasLiquidGlass) {
        // One custom view holding BOTH the profile selector and Play.
        // As separate toolbar items on iOS 27.3 the Liquid Glass toolbar
        // stretched the selector item and pushed Play off-screen in
        // portrait (it only showed in landscape, clipped). Inside a
        // single container sized to the bar, our own constraints decide:
        // Play keeps a fixed 84pt at the trailing edge and the selector
        // takes whatever is left, so Play can never be squeezed out.
        // Visually they stay exactly as before this container existed:
        // two separate Liquid Glass capsules with a gap, Play tinted
        // translucent purple like the old bar button item -- not a
        // solid purple button and not one long joined bar. The
        // toolbar's shared glass background is hidden for this item
        // and each control sits on its own glass capsule.
        textFieldContainer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.frame.size.width - 24, 44)];
        textFieldContainer.translatesAutoresizingMaskIntoConstraints = NO;
        self.profileSelectorWidthConstraint = [textFieldContainer.widthAnchor
            constraintEqualToConstant:MAX(self.view.frame.size.width - 24, 240)];
        self.profileSelectorWidthConstraint.priority = UILayoutPriorityRequired;
        [NSLayoutConstraint activateConstraints:@[
            self.profileSelectorWidthConstraint,
            [textFieldContainer.heightAnchor constraintEqualToConstant:44],
        ]];
        self.buttonInstall = [UIButton buttonWithType:UIButtonTypeSystem];
        setButtonPointerInteraction(self.buttonInstall);
        [self.buttonInstall setTitle:localize(@"Play", nil) forState:UIControlStateNormal];
        self.buttonInstall.titleLabel.font = [UIFont boldSystemFontOfSize:17];
        self.buttonInstall.backgroundColor = UIColor.clearColor;
        self.buttonInstall.tintColor = UIColor.whiteColor;
        self.buttonInstall.enabled = YES;
        [self.buttonInstall addTarget:self action:@selector(performInstallOrCancelDownload:) forControlEvents:UIControlEventPrimaryActionTriggered];
        self.buttonInstall.translatesAutoresizingMaskIntoConstraints = NO;
        self.versionTextField.backgroundColor = UIColor.clearColor;
        textFieldContainer.backgroundColor = UIColor.clearColor;
        // Real Liquid Glass capsules behind each control, matching the
        // old separate toolbar items: plain glass for the selector,
        // translucent purple-tinted glass for Play (the old item set
        // this colour on its glass view at alpha 0.5). Via runtime
        // lookup so older SDKs still compile this file; if the class
        // is unavailable the controls simply sit on clear backgrounds.
        Class glassEffectClass = NSClassFromString(@"UIGlassEffect");
        if (glassEffectClass) {
            id selectorEffect = [glassEffectClass effectWithStyle:0];
            [selectorEffect setValue:getGlassTintColor(0.2) forKey:@"tintColor"];
            [selectorEffect setValue:@YES forKey:@"interactive"];
            self.selectorGlassView = [[UIVisualEffectView alloc] initWithEffect:selectorEffect];
            id playEffect = [glassEffectClass effectWithStyle:0];
            [playEffect setValue:getPlayGlassTintColor()
                          forKey:@"tintColor"];
            [playEffect setValue:@YES forKey:@"interactive"];
            self.playGlassView = [[UIVisualEffectView alloc] initWithEffect:playEffect];
            for (UIVisualEffectView *capsule in @[self.selectorGlassView, self.playGlassView]) {
                capsule.layer.cornerRadius = 22;
                capsule.clipsToBounds = YES;
                capsule.userInteractionEnabled = NO;
                capsule.translatesAutoresizingMaskIntoConstraints = NO;
                [textFieldContainer addSubview:capsule];
            }
        }
        [textFieldContainer addSubview:self.buttonInstall];
        [textFieldContainer addSubview:self.versionTextField];
        [textFieldContainer addSubview:self.progressViewMain];
        self.versionTextField.translatesAutoresizingMaskIntoConstraints = NO;
        self.progressViewMain.translatesAutoresizingMaskIntoConstraints = NO;
        [NSLayoutConstraint activateConstraints:@[
            [self.buttonInstall.trailingAnchor constraintEqualToAnchor:textFieldContainer.trailingAnchor],
            [self.buttonInstall.topAnchor constraintEqualToAnchor:textFieldContainer.topAnchor],
            [self.buttonInstall.bottomAnchor constraintEqualToAnchor:textFieldContainer.bottomAnchor],
            [self.buttonInstall.widthAnchor constraintEqualToConstant:84],
            [self.versionTextField.leadingAnchor constraintEqualToAnchor:textFieldContainer.leadingAnchor],
            [self.versionTextField.trailingAnchor constraintEqualToAnchor:self.buttonInstall.leadingAnchor constant:-12],
            [self.versionTextField.topAnchor constraintEqualToAnchor:textFieldContainer.topAnchor],
            [self.versionTextField.bottomAnchor constraintEqualToAnchor:textFieldContainer.bottomAnchor],
            [self.progressViewMain.leadingAnchor constraintEqualToAnchor:self.versionTextField.leadingAnchor constant:20],
            [self.progressViewMain.trailingAnchor constraintEqualToAnchor:self.versionTextField.trailingAnchor constant:-20],
            [self.progressViewMain.centerYAnchor constraintEqualToAnchor:textFieldContainer.centerYAnchor],
        ]];
        if (self.selectorGlassView) {
            [NSLayoutConstraint activateConstraints:@[
                [self.selectorGlassView.leadingAnchor constraintEqualToAnchor:self.versionTextField.leadingAnchor],
                [self.selectorGlassView.trailingAnchor constraintEqualToAnchor:self.versionTextField.trailingAnchor],
                [self.selectorGlassView.topAnchor constraintEqualToAnchor:self.versionTextField.topAnchor],
                [self.selectorGlassView.bottomAnchor constraintEqualToAnchor:self.versionTextField.bottomAnchor],
                [self.playGlassView.leadingAnchor constraintEqualToAnchor:self.buttonInstall.leadingAnchor],
                [self.playGlassView.trailingAnchor constraintEqualToAnchor:self.buttonInstall.trailingAnchor],
                [self.playGlassView.topAnchor constraintEqualToAnchor:self.buttonInstall.topAnchor],
                [self.playGlassView.bottomAnchor constraintEqualToAnchor:self.buttonInstall.bottomAnchor],
            ]];
        }
        UIBarButtonItem *playBarItem = [[UIBarButtonItem alloc] initWithCustomView:textFieldContainer];
        // iOS 26+: without this the toolbar wraps the whole container in
        // one shared glass capsule, joining selector and Play into a
        // single bar. Hiding it lets the two capsules above stand apart.
        // Via KVC so older SDKs still compile this file.
        if ([playBarItem respondsToSelector:NSSelectorFromString(@"setHidesSharedBackground:")]) {
            [playBarItem setValue:@YES forKey:@"hidesSharedBackground"];
        }
        // Stretch both capsules on touch like the top bar items.
        [self.buttonInstall addTarget:self action:@selector(playGlassTouchDown) forControlEvents:UIControlEventTouchDown];
        [self.buttonInstall addTarget:self action:@selector(playGlassTouchUp)
                     forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [self.versionTextField addTarget:self action:@selector(selectorGlassTouchDown) forControlEvents:UIControlEventTouchDown];
        [self.versionTextField addTarget:self action:@selector(selectorGlassTouchUp)
                        forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventEditingDidEnd];
        self.globalToolbarItems = @[playBarItem];
    } else {
        self.buttonInstall = [UIButton buttonWithType:UIButtonTypeSystem];
        setButtonPointerInteraction(self.buttonInstall);
        [self.buttonInstall setTitle:localize(@"Play", nil) forState:UIControlStateNormal];
        self.buttonInstall.autoresizingMask = AUTORESIZE_MASKS;
        self.buttonInstall.backgroundColor = getAccentColor();
        self.buttonInstall.layer.cornerRadius = 5;
        self.buttonInstall.frame = CGRectMake(self.toolbar.frame.size.width * 0.8, 4, self.toolbar.frame.size.width * 0.2, self.toolbar.frame.size.height - 8);
        self.buttonInstall.tintColor = UIColor.whiteColor;
        self.buttonInstall.enabled = YES;
        [self.buttonInstall addTarget:self action:@selector(performInstallOrCancelDownload:) forControlEvents:UIControlEventPrimaryActionTriggered];
        [self.buttonInstall addTarget:self action:@selector(playGlassTouchDown) forControlEvents:UIControlEventTouchDown];
        [self.buttonInstall addTarget:self action:@selector(playGlassTouchUp)
                     forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [targetToolbar addSubview:self.progressViewMain];
        [targetToolbar addSubview:self.versionTextField];
        [targetToolbar addSubview:self.buttonInstall];
    }
    
    self.progressViewMain.autoresizingMask = AUTORESIZE_MASKS;
    self.progressViewMain.hidden = YES;
    self.progressText = [[UILabel alloc] initWithFrame:self.versionTextField.frame];
    self.progressText.adjustsFontSizeToFitWidth = YES;
    self.progressText.autoresizingMask = AUTORESIZE_MASKS;
    // Monospaced digits: the percent/bytes/speed text updates several
    // times a second and must not shift sideways while downloading.
    self.progressText.font = [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightRegular];
    self.progressText.textAlignment = NSTextAlignmentCenter;
    self.progressText.userInteractionEnabled = NO;
    
    if(hasLiquidGlass) {
        [textFieldContainer addSubview:self.progressText];
        self.progressText.translatesAutoresizingMaskIntoConstraints = NO;
        [NSLayoutConstraint activateConstraints:@[
            [self.progressText.leadingAnchor constraintEqualToAnchor:self.versionTextField.leadingAnchor],
            [self.progressText.trailingAnchor constraintEqualToAnchor:self.versionTextField.trailingAnchor],
            [self.progressText.topAnchor constraintEqualToAnchor:self.versionTextField.topAnchor],
            [self.progressText.bottomAnchor constraintEqualToAnchor:self.versionTextField.bottomAnchor],
        ]];
    } else {
        [targetToolbar addSubview:self.progressText];
    }

    [self fetchRemoteVersionList];
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(receiveNotification:) 
        name:@"InstallModpack"
        object:nil];

    if ([BaseAuthenticator.current isKindOfClass:MicrosoftAuthenticator.class]) {
        // Perform token refreshment on startup
        [self setInteractionEnabled:NO forDownloading:NO];
        id callback = ^(id status, BOOL success) {
            status = [status description];
            self.progressText.text = status;
            if (status == nil) {
                [self setInteractionEnabled:YES forDownloading:NO];
            } else if (!success) {
                showDialog(localize(@"Error", nil), status);
                [self setInteractionEnabled:YES forDownloading:NO];
            }
        };
        [BaseAuthenticator.current refreshTokenWithCallback:callback];
    }
}

- (void)setViewControllers:(NSArray<UIViewController *> *)viewControllers animated:(BOOL)animated {
    [super setViewControllers:viewControllers animated:animated];
    if (!viewControllers.firstObject.toolbarItems.count && self.globalToolbarItems) {
        viewControllers.firstObject.toolbarItems = self.globalToolbarItems;
    }
    // The Play bar must never disappear when switching destinations.
    self.toolbarHidden = NO;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.toolbarHidden = NO;
}

- (BOOL)isVersionInstalled:(NSString *)versionId {
    NSString *localPath = [NSString stringWithFormat:@"%s/versions/%@", getenv("GAME_DIR"), versionId];
    BOOL isDirectory;
    [NSFileManager.defaultManager fileExistsAtPath:localPath isDirectory:&isDirectory];
    return isDirectory;
}

- (void)fetchLocalVersionList {
    if (!localVersionList) {
        localVersionList = [NSMutableArray new];
    }
    [localVersionList removeAllObjects];

    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *versionPath = [NSString stringWithFormat:@"%s/versions/", getenv("GAME_DIR")];
    NSArray *list = [fileManager contentsOfDirectoryAtPath:versionPath error:Nil];
    for (NSString *versionId in list) {
        if (![self isVersionInstalled:versionId]) continue;
        [localVersionList addObject:@{
            @"id": versionId,
            @"type": @"custom"
        }];
    }
}

- (void)fetchRemoteVersionList {
    // Play stays enabled while the version list loads: local versions can
    // launch without it, and a disabled Play button is nearly invisible
    // in the Liquid Glass toolbar if this request hangs.
    remoteVersionList = @[
        @{@"id": @"latest-release", @"type": @"release"},
        @{@"id": @"latest-snapshot", @"type": @"snapshot"}
    ].mutableCopy;

    AFHTTPSessionManager *manager = [AFHTTPSessionManager manager];
    [manager GET:@"https://piston-meta.mojang.com/mc/game/version_manifest_v2.json" parameters:nil headers:nil progress:^(NSProgress * _Nonnull progress) {
        self.progressViewMain.progress = progress.fractionCompleted;
    } success:^(NSURLSessionTask *task, NSDictionary *responseObject) {
        [remoteVersionList addObjectsFromArray:responseObject[@"versions"]];
        NSDebugLog(@"[VersionList] Got %d versions", remoteVersionList.count);
        setPrefObject(@"internal.latest_version", responseObject[@"latest"]);
        [(id)(self.buttonInstall ?: self.buttonInstallItem) setEnabled:YES];
    } failure:^(NSURLSessionTask *operation, NSError *error) {
        NSDebugLog(@"[VersionList] Warning: Unable to fetch version list: %@", error.localizedDescription);
        [(id)(self.buttonInstall ?: self.buttonInstallItem) setEnabled:YES];
    }];
}

// Invoked by: startup, instance change event
- (void)reloadProfileList {
    // Reload local version list
    [self fetchLocalVersionList];
    // Reload launcher_profiles.json
    [PLProfiles updateCurrent];
    [self.versionPickerView reloadAllComponents];
    // Reload selected profile info
    self.profileSelectedAt = [PLProfiles.current.orderedProfileNames indexOfObject:PLProfiles.current.selectedProfileName];
    if (self.profileSelectedAt == -1) {
        // This instance has no profiles?
        return;
    }
    [self.versionPickerView selectRow:self.profileSelectedAt inComponent:0 animated:NO];
    [self pickerView:self.versionPickerView didSelectRow:self.profileSelectedAt inComponent:0];
}

#pragma mark - Options
- (void)enterCustomControls {
    CustomControlsViewController *vc = [[CustomControlsViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.setDefaultCtrl = ^(NSString *name){
        setPrefObject(@"control.default_ctrl", name);
    };
    vc.getDefaultCtrl = ^{
        return getPrefObject(@"control.default_ctrl");
    };
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)enterModInstaller {
    UIDocumentPickerViewController *documentPicker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[[UTType typeWithMIMEType:@"application/java-archive"]]
        asCopy:YES];
    documentPicker.delegate = self;
    documentPicker.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:documentPicker animated:YES completion:nil];
}

- (void)enterModInstallerWithPath:(NSString *)path hitEnterAfterWindowShown:(BOOL)hitEnter {
    JavaGUIViewController *vc = [[JavaGUIViewController alloc] init];
    vc.filepath = path;
    vc.hitEnterAfterWindowShown = hitEnter;
    if (!vc.requiredJavaVersion) {
        return;
    }
    [self invokeAfterJITEnabled:^{
        vc.modalPresentationStyle = UIModalPresentationFullScreen;
        NSLog(@"[ModInstaller] launching %@", vc.filepath);
        [self presentViewController:vc animated:YES completion:nil];
    }];
}


// Forge installers for Minecraft 1.12 and older predate the console
// --installClient action (it arrived with the 1.13 installer rewrite):
// SimpleInstaller only knows --installServer, and client install was
// GUI-only, so passing --installClient dies with UnrecognizedOptionException.
// Those jars are self-contained though: install_profile.json carries the
// full versionInfo and the universal jar, so install natively here. The
// launcher downloads the version's libraries itself on first Play.
- (BOOL)isLegacyForgeMinecraftVersion:(NSString *)minecraftVersion {
    NSArray<NSString *> *parts = [minecraftVersion componentsSeparatedByString:@"."];
    if (parts.count < 2 || ![parts[0] isEqualToString:@"1"]) return NO;
    return parts[1].integerValue <= 12;
}

- (void)installLegacyForgeWithPath:(NSString *)path
                            vendor:(NSString *)vendor
                        completion:(void (^)(BOOL success, NSString *message))completion {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *failMessage = nil;
        NSError *error = nil;
        UZKArchive *archive = [[UZKArchive alloc] initWithPath:path error:&error];
        NSData *profileData = archive ? [archive extractDataFromFile:@"install_profile.json" error:&error] : nil;
        NSDictionary *installProfile = profileData ?
            [NSJSONSerialization JSONObjectWithData:profileData options:0 error:&error] : nil;
        NSDictionary *versionInfo = installProfile[@"versionInfo"];
        NSString *versionId = versionInfo[@"id"];
        if (![versionId isKindOfClass:NSString.class] || versionId.length == 0) {
            failMessage = @"Could not read install_profile.json from the Forge installer.";
        }
        NSString *gameDir = @(getenv("GAME_DIR") ?: "");
        if (!failMessage) {
            NSString *jsonPath = [NSString stringWithFormat:@"%@/versions/%@/%@.json",
                gameDir, versionId, versionId];
            [NSFileManager.defaultManager createDirectoryAtPath:jsonPath.stringByDeletingLastPathComponent
                withIntermediateDirectories:YES attributes:nil error:nil];
            NSError *saveError = saveJSONToFile(versionInfo, jsonPath);
            if (saveError) failMessage = saveError.localizedDescription;
        }
        if (!failMessage) {
            // The universal jar ships inside the installer; ClientInstall
            // copies it to its library path, and no download URL serves it.
            NSString *filePath = installProfile[@"install"][@"filePath"];
            NSData *universal = filePath.length ?
                [archive extractDataFromFile:filePath error:&error] : nil;
            NSString *libraryPath = nil;
            for (NSDictionary *library in versionInfo[@"libraries"]) {
                NSString *name = library[@"name"];
                if (![name hasPrefix:@"net.minecraftforge:forge:"]) continue;
                NSArray<NSString *> *coords = [name componentsSeparatedByString:@":"];
                if (coords.count < 3) continue;
                NSString *fileName = coords.count > 3 ?
                    [NSString stringWithFormat:@"%@-%@-%@.jar", coords[1], coords[2], coords[3]] :
                    [NSString stringWithFormat:@"%@-%@.jar", coords[1], coords[2]];
                libraryPath = [NSString stringWithFormat:@"%@/libraries/%@/%@/%@/%@",
                    gameDir, [coords[0] stringByReplacingOccurrencesOfString:@"." withString:@"/"],
                    coords[1], coords[2], fileName];
                break;
            }
            if (!universal || !libraryPath) {
                failMessage = @"Could not extract the Forge universal jar from the installer.";
            } else {
                [NSFileManager.defaultManager createDirectoryAtPath:libraryPath.stringByDeletingLastPathComponent
                    withIntermediateDirectories:YES attributes:nil error:nil];
                if (![universal writeToFile:libraryPath atomically:YES]) {
                    failMessage = @"Could not write the Forge universal jar.";
                }
            }
        }
        if (!failMessage) {
            NSString *profileName = installProfile[@"install"][@"profileName"] ?: versionId;
            PLProfiles *profiles = PLProfiles.current;
            NSMutableDictionary *allProfiles = profiles.profiles;
            if (![allProfiles isKindOfClass:NSMutableDictionary.class]) {
                allProfiles = allProfiles.mutableCopy ?: [NSMutableDictionary dictionary];
                profiles.profileDict[@"profiles"] = allProfiles;
            }
            allProfiles[profileName] = @{
                @"name": profileName,
                @"lastVersionId": versionId,
                @"type": @"custom",
            }.mutableCopy;
            [profiles save];
            NSLog(@"[ForgeInstaller] legacy install wrote version %@ and profile %@", versionId, profileName);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (failMessage) {
                completion(NO, [NSString stringWithFormat:
                    @"%@ installation failed: %@", vendor, failMessage]);
            } else {
                [self reloadProfileList];
                completion(YES, [NSString stringWithFormat:
                    @"%@ was installed successfully.", vendor]);
            }
        });
    });
}

- (void)installForgeHeadlessWithPath:(NSString *)path
                              vendor:(NSString *)vendor
                    minecraftVersion:(NSString *)minecraftVersion
                           presenter:(UIViewController *)presenter
                          completion:(void (^)(BOOL success, NSString *message))completion {
    if (AMHeadlessInstallerIsActive()) {
        completion(NO, @"Another installation is already running. Restart Amethyst before trying again.");
        return;
    }
    if ([vendor isEqualToString:@"Forge"] &&
        [self isLegacyForgeMinecraftVersion:minecraftVersion]) {
        NSLog(@"[ForgeInstaller] Minecraft %@ uses the legacy installer format, installing natively", minecraftVersion);
        [self installLegacyForgeWithPath:path vendor:vendor completion:completion];
        return;
    }
    NSString *errorMessage;
    int jarJavaVersion = AMRequiredJavaVersionForJar(path, &errorMessage);
    if (!jarJavaVersion) {
        completion(NO, errorMessage ?: @"Could not read the installer jar.");
        return;
    }
    // The installer Main-Class is Java 8 even for modern Minecraft, but its
    // processors run against the target game and need that game's Java.
    // Running Forge 26.4's installer on Java 8 died in jni_RegisterNatives.
    int targetJavaVersion = AMRequiredJavaVersionForMinecraftVersion(minecraftVersion);
    int requiredJavaVersion = MAX(jarJavaVersion, targetJavaVersion);
    NSLog(@"[ForgeInstaller] Minecraft %@ needs Java %d, installer jar needs Java %d, using Java %d or later",
        minecraftVersion, targetJavaVersion, jarJavaVersion, requiredJavaVersion);
    NSString *gameDir = @(getenv("GAME_DIR") ?: "");
    [self invokeAfterJITEnabledFromPresenter:presenter handler:^{
        AMBeginHeadlessInstaller(^(int exitCode) {
            if (exitCode == 0) {
                [self reloadProfileList];
                completion(YES, [NSString stringWithFormat:
                    @"%@ was installed successfully. Restart Amethyst before playing so the game starts with a fresh Java runtime.", vendor]);
            } else {
                completion(NO, [NSString stringWithFormat:
                    @"%@ installation failed (exit code %d). Check Send your logs for the installer output, then restart Amethyst before trying again.",
                    vendor, exitCode]);
            }
        });
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            // --installClient is the installer's own console action: it
            // downloads libraries, runs its processors and writes the
            // profile without any Swing window.
            int exitCode = launchHeadlessInstallerJVM(path,
                @[@"--installClient", gameDir], requiredJavaVersion);
            // Reached only when the installer returns without exit();
            // otherwise hooked_exit finishes the install exactly once.
            AMFinishHeadlessInstaller(exitCode);
        });
    } failure:^(NSString *message) {
        completion(NO, message);
    }];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentAtURL:(NSURL *)url {
    [self enterModInstallerWithPath:url.path hitEnterAfterWindowShown:NO];
}

- (void)setInteractionEnabled:(BOOL)enabled forDownloading:(BOOL)downloading {
    self.versionTextField.alpha = enabled ? 1 : 0.2;
    self.versionTextField.enabled = enabled;
    self.progressViewMain.hidden = enabled;
    self.progressText.text = nil;
    if (downloading) {
        // While downloading, the bottom button is a direct Cancel instead
        // of Details: stopping a wrong-version download should not need
        // opening the progress sheet first.
        if(self.buttonInstall) {
            [self.buttonInstall setTitle:localize(enabled ? @"Play" : @"Cancel", nil) forState:UIControlStateNormal];
            if (self.playGlassView) {
                // Liquid Glass capsule: tint the glass, never a solid
                // fill -- translucent purple for Play, red for Cancel,
                // like the old bar button item.
                self.buttonInstall.backgroundColor = UIColor.clearColor;
                [self.playGlassView.effect setValue:enabled ?
                    getPlayGlassTintColor() :
                    [UIColor.systemRedColor colorWithAlphaComponent:0.5]
                    forKey:@"tintColor"];
            } else {
                self.buttonInstall.backgroundColor = enabled ?
                    getAccentColor() :
                    UIColor.systemRedColor;
            }
            self.buttonInstall.enabled = YES;
        } else {
            self.buttonInstallItem.title = localize(enabled ? @"Play" : @"Cancel", nil);
            self.buttonInstallItem.tintColor = enabled ? nil : UIColor.systemRedColor;
            self.buttonInstallItem.enabled = YES;
        }
    } else {
        self.buttonInstall.enabled = enabled;
        self.buttonInstallItem.enabled = enabled;
    }
    UIApplication.sharedApplication.idleTimerDisabled = !enabled;
}


#pragma mark - Mod compatibility check

// Enabled jars in the current profile's mods folder, by lowercase name.
- (NSDictionary<NSString *, NSString *> *)enabledModJarsByToken {
    NSString *modsDir = [NSString stringWithFormat:@"%s/instances/%@/%@/mods",
        getenv("AME_HOME"), getPrefObject(@"general.game_directory"),
        [PLProfiles resolveKeyForCurrentProfile:@"gameDir"]].stringByStandardizingPath;
    // Token -> actual jar file name, so warnings name the real files.
    // Matching is by file name only, the same evidence the existing
    // Essential/MixinBooter and Iris/Metal guards below already use;
    // the Modrinth dependency resolver only runs at install time and
    // needs network metadata, so it cannot be reused offline here.
    NSDictionary<NSString *, NSString *> *tokens = @{
        @"optifine": @"optifine", @"embeddium": @"embeddium",
        @"sodium": @"sodium", @"rubidium": @"rubidium",
        @"iris": @"iris", @"oculus": @"oculus",
    };
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:modsDir error:nil]) {
        NSString *lower = name.lowercaseString;
        if (![lower hasSuffix:@".jar"] || [lower hasSuffix:@".jar.disabled"]) continue;
        for (NSString *token in tokens) {
            BOOL matches = [token isEqualToString:@"iris"]
                ? [lower hasPrefix:@"iris"] : [lower containsString:tokens[token]];
            if (!found[token] && matches) {
                found[token] = name;
            }
        }
    }
    return found;
}

// Known conflicts that are not proven fatal for every version: warn,
// naming both jars, and let the player Launch anyway. Essential +
// MixinBooter 12.7 and Iris + Metal stay blocking in launchMinecraft:
// below -- Mohamed's decision, no Launch anyway for those.
- (NSArray<NSString *> *)modCompatibilityWarnings {
    NSDictionary<NSString *, NSString *> *mods = [self enabledModJarsByToken];
    NSArray<NSArray<NSString *> *> *pairs = @[
        @[@"optifine", @"embeddium"], @[@"optifine", @"sodium"],
        @[@"optifine", @"iris"], @[@"optifine", @"oculus"],
        @[@"embeddium", @"sodium"], @[@"embeddium", @"rubidium"],
        @[@"sodium", @"rubidium"],
    ];
    NSMutableArray<NSString *> *warnings = [NSMutableArray array];
    for (NSArray<NSString *> *pair in pairs) {
        NSString *a = mods[pair[0]], *b = mods[pair[1]];
        if (a && b) {
            [warnings addObject:[NSString stringWithFormat:
                localize(@"modcompat.pair", nil), a, b]];
        }
    }
    return warnings;
}

- (void)launchMinecraft:(UIButton *)sender {
    // Essential + MixinBooter 12.7 crashes on launch (NoSuchMethodError:
    // IMixinTransformer.couldTransformClass, absent from Essential's Mixin
    // fork). Block with a clear message instead of a cryptic crash.
    {
        NSString *modsDir = [NSString stringWithFormat:@"%s/instances/%@/%@/mods",
            getenv("AME_HOME"), getPrefObject(@"general.game_directory"),
            [PLProfiles resolveKeyForCurrentProfile:@"gameDir"]].stringByStandardizingPath;
        BOOL hasEssential = NO, hasMixinBooter127 = NO, hasIris = NO;
        for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:modsDir error:nil]) {
            NSString *lower = name.lowercaseString;
            if (![lower hasSuffix:@".jar"] || [lower hasSuffix:@".jar.disabled"]) continue;
            if ([lower containsString:@"essential"]) hasEssential = YES;
            if ([lower containsString:@"mixinbooter-12.7"]) hasMixinBooter127 = YES;
            if ([lower hasPrefix:@"iris"]) hasIris = YES;
        }
        // Iris rejects the Metal backend itself on 26.3/26.4
        // (IllegalArgumentException: unsupported Iris graphics backend:
        // Metal, from Iris's GraphicsBackend.fromName during renderer
        // init) unless a metallum Iris bridge covers the version: the
        // agent ships a 26.2 class set (classes262iris), and Fabric
        // 26.4.1+ gets the bundled MetalUniversal 1.0.2+mc26.4.1 mod
        // instead of the agent. Every other 26.x has no bridge, so
        // block it with a clear message instead of a cryptic crash.
        // The 26.4.1+ exemption also requires "fabric" in the version
        // id: Iris is a Fabric mod and the bridge is a Fabric mod, so
        // a Vanilla 26.4.1 profile must not slip past this guard.
        if (hasIris && [[PLProfiles resolveKeyForCurrentProfile:@"renderer"]
                isEqualToString:@"metallum-metal"]) {
            NSString *versionId = self.versionTextField.hasText
                ? PLProfiles.current.profiles[self.versionTextField.text][@"lastVersionId"] : nil;
            NSRange r = [versionId ?: @"" rangeOfString:@"26\\.[0-9]+(\\.[0-9]+)?"
                options:NSRegularExpressionSearch];
            NSString *mcVersion = r.location == NSNotFound ? nil
                : [versionId substringWithRange:r];
            NSArray<NSString *> *mcParts = [mcVersion componentsSeparatedByString:@"."];
            BOOL irisBridge2641 = mcParts.count == 3 &&
                [mcParts[0] isEqualToString:@"26"] &&
                [mcParts[1] isEqualToString:@"4"] &&
                mcParts[2].intValue >= 1 &&
                [versionId rangeOfString:@"fabric"
                    options:NSCaseInsensitiveSearch].location != NSNotFound;
            if (mcVersion && ![mcVersion isEqualToString:@"26.2"] && !irisBridge2641) {
                UIAlertController *alert = [UIAlertController
                    alertControllerWithTitle:@"Incompatible mods detected"
                    message:[NSString stringWithFormat:
                        @"Iris does not support the Metal renderer on Minecraft %@ yet, and the game will crash on launch.\n\nPlease remove Iris, switch the renderer to Zink or Vulkan, or play on Minecraft 26.2 or Fabric 26.4.1+.",
                        mcVersion]
                    preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                    style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:alert animated:YES completion:nil];
                return;
            }
        }
        if (hasEssential && hasMixinBooter127) {
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"Incompatible mods detected"
                message:@"Essential and MixinBooter 12.7 cannot run together. The game will crash on launch.\n\nPlease downgrade MixinBooter to 12.0."
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            return;
        }
    }
    // Non-blocking known conflicts: warn once per Play press, naming
    // the jars. Launch anyway re-enters with the bypass set; the
    // blocking checks above run again either way.
    if (!self.modWarningBypassOnce) {
        NSArray<NSString *> *warnings = [self modCompatibilityWarnings];
        if (warnings.count) {
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:localize(@"modcompat.title", nil)
                message:[NSString stringWithFormat:@"%@\n\n%@",
                    localize(@"modcompat.message", nil),
                    [warnings componentsJoinedByString:@"\n"]]
                preferredStyle:UIAlertControllerStyleAlert];
            __weak LauncherNavigationController *weakSelf = self;
            [alert addAction:[UIAlertAction
                actionWithTitle:localize(@"prelaunch.launch_anyway", nil)
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    weakSelf.modWarningBypassOnce = YES;
                    [weakSelf launchMinecraft:sender];
                }]];
            [alert addAction:[UIAlertAction
                actionWithTitle:localize(@"Cancel", nil)
                style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            return;
        }
    }
    self.modWarningBypassOnce = NO;
    if (!self.versionTextField.hasText) {
        [self.versionTextField becomeFirstResponder];
        return;
    }

    if (BaseAuthenticator.current == nil) {
        // Present the account selector if none selected
        UIViewController *view = [(UINavigationController *)self.splitViewController.viewControllers[0]
        viewControllers][0];
        [view performSelector:@selector(selectAccount:) withObject:sender];
        return;
    }

    // Remember this launch for Quick Launch / last played world.
    [AMEWorldsHistory recordLaunchOfProfile:self.versionTextField.text];

    [self setInteractionEnabled:NO forDownloading:YES];

    NSString *versionId = PLProfiles.current.profiles[self.versionTextField.text][@"lastVersionId"];
    self.pendingLaunchProfileName = self.versionTextField.text;
    self.pendingLaunchVersionId = versionId;
    NSDictionary *object = [remoteVersionList filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"(id == %@)", versionId]].firstObject;
    if (!object) {
        object = @{
            @"id": versionId,
            @"type": @"custom"
        };
    }

    [self enqueueVersionDownload:object versionId:versionId];
}

// Version and modpack downloads go through the global queue like mod
// installs: they keep running while the player browses other screens,
// wait their turn behind an active download, and show in the Downloads
// list with cancel/retry. The Play button stays a Cancel for them.
- (void)enqueueVersionDownload:(NSDictionary *)object versionId:(NSString *)versionId {
    __weak LauncherNavigationController *weakSelf = self;
    [self enqueueResourceDownloadWithTitle:versionId ?: object[@"id"]
        subtitle:localize(@"downloads.kind.version", nil) kind:@"version"
        retry:^{ [weakSelf enqueueVersionDownload:object versionId:versionId]; }
        begin:^(MinecraftResourceDownloadTask *task) {
            [task downloadVersion:object];
        }];
}

- (void)enqueueResourceDownloadWithTitle:(NSString *)title subtitle:(NSString *)subtitle
    kind:(NSString *)kind retry:(void (^)(void))retry
    begin:(void (^)(MinecraftResourceDownloadTask *task))begin {
    [self setInteractionEnabled:NO forDownloading:YES];
    MinecraftResourceDownloadTask *task = [MinecraftResourceDownloadTask new];
    self.task = task;
    __weak LauncherNavigationController *weakSelf = self;
    DownloadQueueJob *job = [DownloadQueueManager.sharedManager
        enqueueJobWithTitle:title subtitle:subtitle kind:kind
        start:^(DownloadQueueJob *job) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                task.handleError = ^{
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [weakSelf dismissLaunchLoadingOverlay];
                        [DownloadQueueManager.sharedManager failJob:job message:nil];
                        [weakSelf refreshDownloadInteractionForTask:task];
                    });
                };
                task.handleCancel = ^{
                    dispatch_async(dispatch_get_main_queue(), ^{
                        @try {
                            [task.progress removeObserver:weakSelf forKeyPath:@"fractionCompleted"];
                        } @catch(id anException) {}
                        if (weakSelf.task == task) weakSelf.progressViewMain.observedProgress = nil;
                        // No-op when the queue itself cancelled the job.
                        [DownloadQueueManager.sharedManager cancelJob:job];
                        [weakSelf refreshDownloadInteractionForTask:task];
                    });
                };
                begin(task);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (task.isCancelled || !task.progress) return;
                    objc_setAssociatedObject(task.progress, @"downloadJob", job, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(task.progress, @"downloadTask", task, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    weakSelf.progressViewMain.observedProgress = task.progress;
                    [task.progress addObserver:weakSelf
                        forKeyPath:@"fractionCompleted"
                        options:NSKeyValueObservingOptionInitial
                        context:ProgressObserverContext];
                });
            });
        }
        cancel:^(DownloadQueueJob *job, BOOL wasActive) {
            [weakSelf.progressVC dismissViewControllerAnimated:YES completion:nil];
            [task cancelDownload];
            if (!wasActive) {
                // Never started, so handleCancel was never installed:
                // reset the Play button here.
                [weakSelf refreshDownloadInteractionForTask:task];
            }
        }
        retry:retry
        retryPayload:nil];
    job.detailTask = task;
    job.progressProvider = ^NSProgress *{ return task.textProgress ?: task.progress; };
}

// Play stays Cancel while any version/modpack job is active or queued;
// it only returns to Play when the last one ends.
- (void)refreshDownloadInteractionForTask:(MinecraftResourceDownloadTask *)task {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.task == task) {
            self.task = nil;
            self.progressViewMain.observedProgress = nil;
        }
        self.progressVC = nil;
        DownloadQueueManager *manager = DownloadQueueManager.sharedManager;
        NSArray *pending = @[@(DownloadQueueJobStateActive), @(DownloadQueueJobStateQueued)];
        BOOL stillPending = [manager firstJobWithKind:@"version" states:pending] ||
                            [manager firstJobWithKind:@"modpack" states:pending];
        [self setInteractionEnabled:!stillPending forDownloading:YES];
    });
}

#pragma mark - Pre-launch check

// Before Play: VPN connected, Memory Limit entitlement, JIT readiness
// (same status logic as the Setup signs / menu status bar). All good
// launches immediately with no extra tap; anything not ready shows a
// warning sheet with a check/cross per item and Launch anyway / Cancel.
// Can be turned off in Settings (general.prelaunch_check, searchable).
- (void)launchMinecraftWithPrelaunchCheck:(UIButton *)sender {
    if (!getPrefBool(@"general.prelaunch_check") || self.task) {
        [self launchMinecraft:sender];
        return;
    }
    if (self.prelaunchCheckInFlight) return;
    self.prelaunchCheckInFlight = YES;
    [LoopbackVPN.shared start];
    [LoopbackVPN.shared refreshStatus];
    __weak LauncherNavigationController *weakSelf = self;
    // Entitlement / pairing-file reads stay off the main thread, like
    // the Setup screen; this is a quick read, not a launch delay.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL memoryEnabled = getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit");
        BOOL jitEnabled = isJITEnabled(false);
        BOOL jitUnavailable = BuiltinJIT.unavailableReason != nil;
        BOOL hasPairing = BuiltinJIT.shared.hasPairingFile;
        LoopbackVPNStatus vpn = LoopbackVPN.shared.status;
        dispatch_async(dispatch_get_main_queue(), ^{
            LauncherNavigationController *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.prelaunchCheckInFlight = NO;
            // Where JIT/VPN/memory entitlement do not apply (Mac
            // Catalyst, simulator, TV, debug skip), do not nag.
            BOOL notApplicable = NSProcessInfo.processInfo.macCatalystApp ||
                getenv("SIMULATOR_DEVICE_NAME") != NULL ||
                realUIIdiom == UIUserInterfaceIdiomTV ||
                getPrefBool(@"debug.debug_skip_wait_jit");
            BOOL vpnOK = notApplicable || jitEnabled ||
                vpn == LoopbackVPNStatusWireGuardConnected ||
                vpn == LoopbackVPNStatusLocalDevVPNConnected;
            BOOL memoryOK = notApplicable || memoryEnabled;
            // JIT attaches on launch; ready means already enabled, or
            // set up (pairing file present, helper available) so the
            // launch-time attach can run. The VPN row above covers the
            // tunnel that attach needs.
            BOOL jitOK = notApplicable || jitEnabled ||
                (hasPairing && !jitUnavailable);
            NSArray<NSString *> *modWarnings = [strongSelf modCompatibilityWarnings];
            NSLog(@"[Prelaunch] vpn=%d memory=%d jit=%d mods=%lu (status=%ld pairing=%d unavailable=%d)",
                  vpnOK, memoryOK, jitOK, (unsigned long)modWarnings.count,
                  (long)vpn, hasPairing, jitUnavailable);
            if (vpnOK && memoryOK && jitOK && !modWarnings.count) {
                [strongSelf launchMinecraft:sender];
                return;
            }
            NSString *message = [NSString stringWithFormat:@"%@\n\n%@ %@\n%@ %@\n%@ %@",
                localize(@"prelaunch.message", nil),
                vpnOK ? @"\u2713" : @"\u2717", localize(@"prelaunch.vpn", nil),
                memoryOK ? @"\u2713" : @"\u2717", localize(@"prelaunch.memory", nil),
                jitOK ? @"\u2713" : @"\u2717", localize(@"prelaunch.jit", nil)];
            if (modWarnings.count) {
                message = [message stringByAppendingFormat:@"\n\n%@\n%@",
                    localize(@"modcompat.message", nil),
                    [modWarnings componentsJoinedByString:@"\n"]];
            }
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:localize(@"prelaunch.title", nil)
                message:message
                preferredStyle:UIAlertControllerStyleActionSheet];
            [alert addAction:[UIAlertAction
                actionWithTitle:localize(@"prelaunch.launch_anyway", nil)
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    // The sheet already named the conflicting mods, so
                    // do not warn a second time. Blocking checks
                    // (Essential+MixinBooter 12.7, Iris+Metal) still run.
                    strongSelf.modWarningBypassOnce = YES;
                    [strongSelf launchMinecraft:sender];
                }]];
            [alert addAction:[UIAlertAction
                actionWithTitle:localize(@"Cancel", nil)
                style:UIAlertActionStyleCancel handler:nil]];
            // Action sheets need a popover anchor on iPad; anchor to the
            // Play capsule so portrait layout is untouched.
            UIView *anchor = strongSelf.buttonInstall ?: strongSelf.view;
            alert.popoverPresentationController.sourceView = anchor;
            alert.popoverPresentationController.sourceRect = anchor.bounds;
            [strongSelf presentViewController:alert animated:YES completion:nil];
        });
    });
}

#pragma mark - Launch loading overlay

// Amethyst-branded overlay over the (black) game surface while Minecraft
// starts: app logo, profile + version, spinner and status text. It is
// added to the window, never takes touches, and is removed when the
// game surface appears, when the launch fails/cancels, or after a
// safety timeout -- it can never block the game or the player.
- (void)showLaunchLoadingOverlayWithStatus:(NSString *)status {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showLaunchLoadingOverlayWithStatus:status];
        });
        return;
    }
    if (self.launchLoadingView) {
        self.launchLoadingStatusLabel.text = status;
        [self.launchLoadingView.superview bringSubviewToFront:self.launchLoadingView];
        return;
    }
    UIWindow *window = self.view.window;
    if (!window) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class]) {
                window = ((UIWindowScene *)scene).windows.firstObject;
                if (window) break;
            }
        }
    }
    if (!window) return; // no window: never block the launch on the overlay

    UIView *overlay = [[UIView alloc] initWithFrame:window.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithRed:0.07 green:0.05 blue:0.13 alpha:1];
    overlay.userInteractionEnabled = NO;
    overlay.alpha = 0;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:stack];

    UIImage *logo = [UIImage imageNamed:@"AppLogo"] ?: [UIImage systemImageNamed:@"cube.fill"];
    UIImageView *logoView = [[UIImageView alloc] initWithImage:logo];
    logoView.contentMode = UIViewContentModeScaleAspectFit;
    [logoView.widthAnchor constraintEqualToConstant:96].active = YES;
    [logoView.heightAnchor constraintEqualToConstant:96].active = YES;
    [stack addArrangedSubview:logoView];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"Amethyst";
    title.font = [UIFont systemFontOfSize:28 weight:UIFontWeightBold];
    title.textColor = UIColor.whiteColor;
    [stack addArrangedSubview:title];

    NSMutableArray<NSString *> *detailParts = [NSMutableArray array];
    if (self.pendingLaunchProfileName.length > 0) {
        [detailParts addObject:self.pendingLaunchProfileName];
    }
    if (self.pendingLaunchVersionId.length > 0) {
        [detailParts addObject:self.pendingLaunchVersionId];
    }
    if (detailParts.count > 0) {
        UILabel *detail = [[UILabel alloc] init];
        detail.text = [detailParts componentsJoinedByString:@" \u2022 "];
        detail.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        detail.textColor = [UIColor colorWithWhite:1 alpha:0.75];
        detail.textAlignment = NSTextAlignmentCenter;
        detail.numberOfLines = 2;
        [stack addArrangedSubview:detail];
    }

    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    spinner.color = UIColor.whiteColor;
    [spinner startAnimating];
    [stack addArrangedSubview:spinner];

    UILabel *statusLabel = [[UILabel alloc] init];
    statusLabel.text = status;
    statusLabel.font = [UIFont systemFontOfSize:15];
    statusLabel.textColor = [UIColor colorWithWhite:1 alpha:0.85];
    statusLabel.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:statusLabel];
    self.launchLoadingStatusLabel = statusLabel;

    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:overlay.leadingAnchor constant:24],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:overlay.trailingAnchor constant:-24],
    ]];

    self.launchLoadingView = overlay;
    NSInteger generation = ++self.launchLoadingGeneration;
    [window addSubview:overlay];
    [UIView animateWithDuration:0.2 animations:^{ overlay.alpha = 1; }];
    NSLog(@"[LaunchLoading] overlay shown profile=%@ version=%@",
          self.pendingLaunchProfileName, self.pendingLaunchVersionId);
    // Safety net: even if the surface-ready notification never arrives
    // (failed start, unexpected path), the overlay removes itself.
    __weak LauncherNavigationController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (weakSelf && weakSelf.launchLoadingGeneration == generation) {
            NSLog(@"[LaunchLoading] safety timeout, removing overlay");
            [weakSelf dismissLaunchLoadingOverlay];
        }
    });
}

- (void)dismissLaunchLoadingOverlay {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self dismissLaunchLoadingOverlay];
        });
        return;
    }
    UIView *overlay = self.launchLoadingView;
    if (!overlay) return;
    self.launchLoadingView = nil;
    self.launchLoadingStatusLabel = nil;
    self.launchLoadingGeneration++;
    [UIView animateWithDuration:0.25 animations:^{
        overlay.alpha = 0;
    } completion:^(BOOL finished) {
        [overlay removeFromSuperview];
    }];
}


#pragma mark - Keyboard / controller launcher navigation

- (void)playFromKeyboardShortcut {
    if (SurfaceViewController.isRunning || self.task) return;
    if (self.buttonInstall && !self.buttonInstall.enabled) return;
    [self launchMinecraftWithPrelaunchCheck:self.buttonInstall];
}

- (BOOL)handleLauncherBack {
    if (SurfaceViewController.isRunning) return NO;
    if (self.presentedViewController) {
        [self dismissViewControllerAnimated:YES completion:nil];
        return YES;
    }
    if (self.viewControllers.count > 1) {
        [self popViewControllerAnimated:YES];
        return YES;
    }
    return NO;
}

// Cmd+Return = Play, Esc = back. Plain keys are left to the sidebar /
// list controllers, and nothing here fires while a text field is being
// edited (wantsPriorityOverSystemBehavior stays NO).
- (NSArray<UIKeyCommand *> *)keyCommands {
    UIKeyCommand *play = [UIKeyCommand keyCommandWithInput:@"\r"
        modifierFlags:UIKeyModifierCommand action:@selector(playFromKeyboardShortcut)];
    play.discoverabilityTitle = localize(@"shortcut.play", nil);
    UIKeyCommand *back = [UIKeyCommand keyCommandWithInput:UIKeyInputEscape
        modifierFlags:0 action:@selector(handleLauncherBackKey)];
    back.discoverabilityTitle = localize(@"shortcut.back", nil);
    return @[play, back];
}

- (void)handleLauncherBackKey {
    // Esc first leaves text editing, then navigates back.
    UIView *first = nil;
    for (UIView *v in self.view.window.subviews) {
        if (v.isFirstResponder) first = v;
    }
    if (first) { [first resignFirstResponder]; return; }
    [self.view endEditing:YES];
    [self handleLauncherBack];
}

- (void)quickLaunchLastProfile {
    if (self.task) return; // a download/launch is already running
    NSString *lastProfile = [AMEWorldsHistory lastLaunchedProfileName];
    if (lastProfile && PLProfiles.current.profiles[lastProfile]) {
        PLProfiles.current.selectedProfileName = lastProfile;
        [self reloadProfileList];
    }
    if (BaseAuthenticator.current == nil) {
        // No account yet: open the account switcher (which includes
        // the guest/offline entry) instead of launching.
        LauncherMenuViewController *menu =
            [(UINavigationController *)self.splitViewController.viewControllers[0]
                viewControllers][0];
        [menu selectAccount:menu.accountButton];
        return;
    }
    // Same entry point as the Play button, so the pre-launch check
    // and the Essential/MixinBooter and Iris/Metal checks still apply.
    [self launchMinecraftWithPrelaunchCheck:self.buttonInstall];
}

- (void)performInstallOrCancelDownload:(id)sender {
    BOOL usesBarButtonItem = [sender isKindOfClass:UIBarButtonItem.class];
    DownloadQueueManager *manager = DownloadQueueManager.sharedManager;
    DownloadQueueJob *job =
        [manager firstJobWithKind:@"version" states:@[@(DownloadQueueJobStateActive)]] ?:
        [manager firstJobWithKind:@"modpack" states:@[@(DownloadQueueJobStateActive)]] ?:
        [manager firstJobWithKind:@"version" states:@[@(DownloadQueueJobStateQueued)]] ?:
        [manager firstJobWithKind:@"modpack" states:@[@(DownloadQueueJobStateQueued)]];
    if (job || self.task) {
        if (self.task.isCancelled && !job) return;
        // Disable until the queue resets the toolbar back to Play, so
        // a double tap cannot cancel twice.
        self.buttonInstall.enabled = NO;
        self.buttonInstallItem.enabled = NO;
        [self.progressVC dismissViewControllerAnimated:YES completion:nil];
        if (job) {
            [manager cancelJob:job];
        } else {
            [self.task cancelDownload];
        }
    } else {
        if (usesBarButtonItem) {
            sender = ((UIBarButtonItem *)sender).buttonGlassView;
        }
        [self launchMinecraftWithPrelaunchCheck:sender];
    }
}

// Quick action / deep link / widget Play. Deliberately NOT
// performInstallOrCancelDownload:: that is the Play button, whose second
// tap cancels a running download. An external Play request must never
// cancel anything -- if a download/launch is already in progress, or the
// game is already running, bringing the app to the foreground is enough.
- (void)playProfileFromExternalRequest:(NSString *)profileName {
    [self playProfileFromExternalRequest:profileName retriesLeft:20];
}

- (void)playProfileFromExternalRequest:(NSString *)profileName retriesLeft:(int)retriesLeft {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self playProfileFromExternalRequest:profileName retriesLeft:retriesLeft];
        });
        return;
    }
    if (SurfaceViewController.isRunning) {
        NSLog(@"[ExternalPlay] Game already running, foreground only");
        return;
    }
    if (self.task) {
        NSLog(@"[ExternalPlay] Download/launch already in progress, foreground only");
        return;
    }
    [self loadViewIfNeeded];
    // A Microsoft token refresh on startup disables Play until it finishes;
    // a tap could not get through then either, so wait for it (up to ~10s)
    // instead of launching with a half-refreshed account.
    if (self.buttonInstall && !self.buttonInstall.enabled) {
        if (retriesLeft > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self playProfileFromExternalRequest:profileName retriesLeft:retriesLeft - 1];
            });
        } else {
            NSLog(@"[ExternalPlay] Play stayed disabled, giving up");
        }
        return;
    }
    if (profileName.length && PLProfiles.current.profiles[profileName]) {
        // Select through the picker so the selector text, profile icon and
        // saved selectedProfile all move together, same as a manual pick.
        NSUInteger row = [PLProfiles.current.orderedProfileNames indexOfObject:profileName];
        if (row != NSNotFound && self.versionPickerView) {
            [self.versionPickerView reloadAllComponents];
            [self.versionPickerView selectRow:(NSInteger)row inComponent:0 animated:NO];
            [self pickerView:self.versionPickerView didSelectRow:(NSInteger)row inComponent:0];
        } else {
            PLProfiles.current.selectedProfileName = profileName;
            self.versionTextField.text = profileName;
        }
    } else if (profileName.length) {
        NSLog(@"[ExternalPlay] Profile %@ not found, playing last selected instead", profileName);
    }
    if (!self.versionTextField.hasText) {
        self.versionTextField.text = PLProfiles.current.selectedProfileName;
    }
    NSLog(@"[ExternalPlay] Starting Play for profile %@", self.versionTextField.text);
    // launchMinecraft: presents its pre-launch alerts (and the account
    // picker) from this controller, so clear anything already presented
    // here first or those alerts would never show.
    if (self.presentedViewController) {
        [self dismissViewControllerAnimated:YES completion:^{
            [self launchMinecraftWithPrelaunchCheck:self.buttonInstall];
        }];
    } else {
        [self launchMinecraftWithPrelaunchCheck:self.buttonInstall];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context != ProgressObserverContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    // The progress knows its own task/job: with a queue, self.task may
    // already be a newer download waiting its turn.
    MinecraftResourceDownloadTask *task = objc_getAssociatedObject(object, @"downloadTask") ?: self.task;
    DownloadQueueJob *job = objc_getAssociatedObject(object, @"downloadJob");
    if (!task || task.isCancelled) {
        return;
    }

    // Calculate download speed and ETA
    static CGFloat lastMsTime;
    static NSUInteger lastSecTime, lastCompletedUnitCount;
    static __weak MinecraftResourceDownloadTask *lastTask;
    if (lastTask != task) {
        lastTask = task;
        lastMsTime = 0;
        lastSecTime = 0;
        lastCompletedUnitCount = 0;
    }
    NSProgress *progress = task.textProgress;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    NSInteger completedUnitCount = task.progress.totalUnitCount * task.progress.fractionCompleted;
    progress.completedUnitCount = completedUnitCount;
    if (lastSecTime < tv.tv_sec) {
        CGFloat currentTime = tv.tv_sec + tv.tv_usec / 1000000.0;
        NSInteger throughput = (completedUnitCount - lastCompletedUnitCount) / (currentTime - lastMsTime);
        progress.throughput = @(throughput);
        progress.estimatedTimeRemaining = @((progress.totalUnitCount - completedUnitCount) / throughput);
        lastCompletedUnitCount = completedUnitCount;
        lastSecTime = tv.tv_sec;
        lastMsTime = currentTime;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        // Percent first, then the bytes/speed/ETA description
        // NSProgress builds from throughput + estimatedTimeRemaining.
        NSString *detail = progress.localizedAdditionalDescription;
        int percent = (int)MIN(100.0, MAX(0.0, progress.fractionCompleted * 100));
        self.progressText.text = detail.length
            ? [NSString stringWithFormat:@"%d%% · %@", percent, detail]
            : [NSString stringWithFormat:@"%d%%", percent];

        if (!progress.finished) return;
        if (objc_getAssociatedObject(task.progress, @"downloadFinishedHandled")) return;
        objc_setAssociatedObject(task.progress, @"downloadFinishedHandled", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        @try {
            [task.progress removeObserver:self forKeyPath:@"fractionCompleted"];
        } @catch(id anException) {}
        [self.progressVC dismissModalViewControllerAnimated:NO];

        // A version download that launches the game must not start the
        // next queued download into the game process.
        [DownloadQueueManager.sharedManager finishJob:job suppressPump:task.metadata != nil];
        if (task.metadata) {
            __block NSDictionary *metadata = task.metadata;
            // Branded loading overlay instead of the black game surface
            // while JIT attaches and Minecraft starts. It never takes
            // touches and never delays the launch: the JIT alert (if
            // any) presents above it, and it fades out when the game
            // surface appears, on failure, or after a safety timeout.
            [self showLaunchLoadingOverlayWithStatus:
                localize(@"launch.loading.preparing", nil)];
            __weak LauncherNavigationController *weakSelf = self;
            [self invokeAfterJITEnabledFromPresenter:self handler:^{
                [weakSelf showLaunchLoadingOverlayWithStatus:
                    localize(@"launch.loading.starting", nil)];
                UIKit_launchMinecraftSurfaceVC(weakSelf.view.window, metadata);
            } failure:^(NSString *message) {
                [weakSelf dismissLaunchLoadingOverlay];
                // The JIT cancel path reports a cancellation message;
                // the player just cancelled, so no error dialog for it.
                if (message.length > 0 &&
                    ![message containsString:@"cancelled"]) {
                    showDialog(localize(@"Error", nil), message);
                }
            }];
        } else {
            [self reloadProfileList];
        }
        [self refreshDownloadInteractionForTask:task];
    });
}

- (void)receiveNotification:(NSNotification *)notification {
    if (![notification.name isEqualToString:@"InstallModpack"]) {
        return;
    }
    [self enqueueModpackDownloadFromAPI:notification.object
        detail:notification.userInfo[@"detail"]
        atIndex:[notification.userInfo[@"index"] unsignedLongValue]];
}

- (void)enqueueModpackDownloadFromAPI:(id)api detail:(NSDictionary *)detail atIndex:(NSUInteger)index {
    __weak LauncherNavigationController *weakSelf = self;
    [self enqueueResourceDownloadWithTitle:detail[@"title"] ?: localize(@"downloads.kind.modpack", nil)
        subtitle:localize(@"downloads.kind.modpack", nil) kind:@"modpack"
        retry:^{ [weakSelf enqueueModpackDownloadFromAPI:api detail:detail atIndex:index]; }
        begin:^(MinecraftResourceDownloadTask *task) {
            [task downloadModpackFromAPI:api detail:detail atIndex:index];
        }];
}

- (void)invokeAfterJITEnabled:(void(^)(void))handler {
    [self invokeAfterJITEnabledFromPresenter:self handler:handler];
}

- (void)invokeAfterJITEnabledFromPresenter:(UIViewController *)presenter handler:(void(^)(void))handler {
    [self invokeAfterJITEnabledFromPresenter:presenter handler:handler failure:nil];
}

- (void)invokeAfterJITEnabledFromPresenter:(UIViewController *)presenter
                                   handler:(void(^)(void))handler
                                   failure:(void (^)(NSString *message))failure {
    localVersionList = remoteVersionList = nil;

    if (isJITEnabled(false)) {
        [ALTServerManager.sharedManager stopDiscovering];
        handler();
        return;
    }

    if (getPrefBool(@"debug.debug_skip_wait_jit")) {
        NSLog(@"Debug option skipped waiting for JIT. Java might not work.");
        handler();
        return;
    }

    // Built-in StikJIT is the only JIT method. Any previously saved
    // external/wait selection is migrated to builtin in PLPreferences.
    [self invokeBuiltinJITFromPresenter:presenter handler:handler failure:failure];
}

- (void)invokeBuiltinJITFromPresenter:(UIViewController *)presenter
                              handler:(void(^)(void))handler
                              failure:(void (^)(NSString *message))failure {
    self.progressText.text = localize(@"launcher.wait_jit.title", nil);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"jit.method.builtin", nil)
        message:localize(@"jit.status.working", nil) preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        [BuiltinJIT.shared cancelPendingEnable];
    }]];
    [presenter presentViewController:alert animated:YES completion:^{
        [BuiltinJIT.shared enableWithReadyHandler:^(NSError *error) {
            if ([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSUserCancelledError) {
                // UIAlertController dismisses itself for the Cancel action.
                [self setInteractionEnabled:YES forDownloading:YES];
                if (failure) failure(@"Installation cancelled before JIT was enabled.");
                return;
            }
            void (^finished)(void) = ^{
                if (error) {
                    [self setInteractionEnabled:YES forDownloading:YES];
                    if (failure) failure(error.localizedDescription);
                    else showDialog(localize(@"Error", nil), error.localizedDescription);
                } else {
                    [ALTServerManager.sharedManager stopDiscovering];
                    handler();
                }
            };
            if (alert.presentingViewController) [alert dismissViewControllerAnimated:YES completion:finished];
            else finished();
        }];
    }];
}

#pragma mark - UIPopoverPresentationControllerDelegate
- (UIModalPresentationStyle)adaptivePresentationStyleForPresentationController:(UIPresentationController *)controller traitCollection:(UITraitCollection *)traitCollection {
    return UIModalPresentationNone;
}

#pragma mark - UIPickerView stuff
- (void)pickerView:(PLPickerView *)pickerView didSelectRow:(NSInteger)row inComponent:(NSInteger)component {
    self.profileSelectedAt = row;
    // Load the selected profile's icon straight into the bottom bar.
    // Built-in and custom-photo icons are stored in the profile itself;
    // remote installer icons still load asynchronously through PLProfiles.
    UIImageView *iconView = (UIImageView *)self.versionTextField.leftView;
    iconView.frame = CGRectMake(0, 0, 40, 40);
    [PLProfiles loadIconForProfile:PLProfiles.current.profiles[PLProfiles.current.orderedProfileNames[row]]
                   intoImageView:iconView
                            size:CGSizeMake(40, 40)];
    self.versionTextField.text = [self pickerView:pickerView titleForRow:row forComponent:component];
    PLProfiles.current.selectedProfileName = self.versionTextField.text;
}

- (NSInteger)numberOfComponentsInPickerView:(UIPickerView *)pickerView {
    return 1;
}

- (NSInteger)pickerView:(UIPickerView *)pickerView numberOfRowsInComponent:(NSInteger)component {
    return PLProfiles.current.profiles.count;
}

- (NSString *)pickerView:(UIPickerView *)pickerView titleForRow:(NSInteger)row forComponent:(NSInteger)component {
    return PLProfiles.current.orderedProfileNames[row];
}

- (void)pickerView:(UIPickerView *)pickerView enumerateImageView:(UIImageView *)imageView forRow:(NSInteger)row forComponent:(NSInteger)component {
    [PLProfiles loadIconForProfile:PLProfiles.current.profiles[PLProfiles.current.orderedProfileNames[row]]
                   intoImageView:imageView
                            size:CGSizeMake(40, 40)];
}

- (void)versionClosePicker {
    [self.versionTextField endEditing:YES];
    [self pickerView:self.versionPickerView didSelectRow:[self.versionPickerView selectedRowInComponent:0] inComponent:0];
    playUISelectionHaptic();
    playUITapSound();
}

#pragma mark - View controller UI mode

- (BOOL)prefersHomeIndicatorAutoHidden {
    return YES;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [sidebarViewController updateAccountInfo];
    if (self.globalToolbarItems) {
        // Assign to whichever screen is actually on top (root or a
        // pushed page), not only the root: an empty toolbarItems on
        // the visible screen left the Play bar missing entirely.
        if (!self.topViewController.toolbarItems.count) {
            self.topViewController.toolbarItems = self.globalToolbarItems;
        }
        if (self.toolbarHidden) {
            self.toolbarHidden = NO;
        }
        // The bar container spans the view width (minus margins) in both
        // orientations; Play's fixed width inside it stays visible.
        // Only touch the constraint when it changed to avoid a layout loop.
        CGFloat barWidth = MAX(self.view.frame.size.width - 24, 240);
        if (self.profileSelectorWidthConstraint &&
            fabs(self.profileSelectorWidthConstraint.constant - barWidth) > 0.5) {
            self.profileSelectorWidthConstraint.constant = barWidth;
            NSLog(@"[PlayBar] barWidth=%.0f viewWidth=%.0f items=%lu",
                  barWidth, self.view.frame.size.width,
                  (unsigned long)self.globalToolbarItems.count);
        }
    }
}

@end
