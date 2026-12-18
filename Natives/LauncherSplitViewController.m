#import "LauncherSplitViewController.h"
#import "LauncherMenuViewController.h"
#import "LauncherProfilesViewController.h"
#import "LauncherNavigationController.h"
#import "LauncherPreferences.h"
#import "utils.h"

extern NSMutableDictionary *prefDict;

@interface LauncherSplitViewController ()<UISplitViewControllerDelegate>
@property(nonatomic) UIImageView *customBackgroundView;
@property(nonatomic) UIVisualEffectView *customBackgroundOverlay;
@end

@implementation LauncherSplitViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    if ([getPrefObject(@"control.control_safe_area") length] == 0) {
        setPrefObject(@"control.control_safe_area", NSStringFromUIEdgeInsets(getDefaultSafeArea()));
    }

    self.delegate = self;

    UINavigationController *masterVc = [[UINavigationController alloc] initWithRootViewController:[[LauncherMenuViewController alloc] init]];
    LauncherNavigationController *detailVc = [[LauncherNavigationController alloc] initWithRootViewController:[[LauncherProfilesViewController alloc] init]];
    detailVc.toolbarHidden = NO;

    self.viewControllers = @[masterVc, detailVc];

    // Custom background sits behind everything; the blur overlay keeps
    // sidebar/settings text readable over any photo. Both stay hidden
    // until the user picks an image, so the default look is unchanged.
    self.customBackgroundView = [[UIImageView alloc] init];
    self.customBackgroundView.accessibilityIdentifier = @"custom-background";
    self.customBackgroundView.contentMode = UIViewContentModeScaleAspectFill;
    self.customBackgroundView.clipsToBounds = YES;
    self.customBackgroundView.userInteractionEnabled = NO;
    self.customBackgroundView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view insertSubview:self.customBackgroundView atIndex:0];
    self.customBackgroundOverlay = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
    self.customBackgroundOverlay.accessibilityIdentifier = @"custom-background";
    self.customBackgroundOverlay.userInteractionEnabled = NO;
    self.customBackgroundOverlay.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view insertSubview:self.customBackgroundOverlay aboveSubview:self.customBackgroundView];
    for (UIView *background in @[self.customBackgroundView, self.customBackgroundOverlay]) {
        [NSLayoutConstraint activateConstraints:@[
            [background.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [background.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
            [background.topAnchor constraintEqualToAnchor:self.view.topAnchor],
            [background.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        ]];
    }
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(refreshCustomBackground)
        name:LauncherThemeDidChangeNotification object:nil];
    [self refreshCustomBackground];
    [self changeDisplayModeForSize:self.view.frame.size];
    
    self.maximumPrimaryColumnWidth = self.view.bounds.size.width * 0.95;
}

- (void)splitViewController:(UISplitViewController *)svc willChangeToDisplayMode:(UISplitViewControllerDisplayMode)displayMode {
    if (self.preferredDisplayMode != displayMode && self.displayMode != UISplitViewControllerDisplayModeSecondaryOnly) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.preferredDisplayMode = UISplitViewControllerDisplayModeSecondaryOnly;
        });
    }
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator
{
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [self changeDisplayModeForSize:size];
}

- (void)changeDisplayModeForSize:(CGSize)size {
    BOOL isPortrait = size.height > size.width;
    if (self.preferredDisplayMode == 0 || self.displayMode != UISplitViewControllerDisplayModeSecondaryOnly) {
        if(!getPrefBool(@"general.hidden_sidebar")) {
            self.preferredDisplayMode = isPortrait ?
                UISplitViewControllerDisplayModeOneOverSecondary :
                UISplitViewControllerDisplayModeOneBesideSecondary;
        } else {
            self.preferredDisplayMode = UISplitViewControllerDisplayModeSecondaryOnly;
        }
    }
    self.preferredSplitBehavior = isPortrait ?
        UISplitViewControllerSplitBehaviorOverlay :
        UISplitViewControllerSplitBehaviorTile;
}

- (void)refreshCustomBackground {
    UIImage *image = getCustomBackgroundImage();
    self.customBackgroundView.image = image;
    self.customBackgroundView.hidden = image == nil;
    self.customBackgroundOverlay.hidden = image == nil;
    self.view.backgroundColor = image ? UIColor.clearColor : UIColor.systemBackgroundColor;
    // Clear (or restore) the page/table backgrounds above the image.
    applyCustomBackgroundToViewTree(self.view);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    applyCustomTheme();
    [self refreshCustomBackground];
}

- (void)dismissViewController {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end
