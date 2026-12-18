#import "LauncherSplitViewController.h"
#import <QuartzCore/QuartzCore.h>
#import "LauncherMenuViewController.h"
#import "LauncherProfilesViewController.h"
#import "LauncherNavigationController.h"
#import "LauncherPreferences.h"
#import "utils.h"

extern NSMutableDictionary *prefDict;

@interface LauncherSplitViewController ()<UISplitViewControllerDelegate>
@property(nonatomic) UIImageView *customBackgroundView;
@property(nonatomic) UIVisualEffectView *customBackgroundOverlay;
@property(nonatomic) UIView *snowView;
@property(nonatomic) CAEmitterLayer *snowEmitter;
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

    // Christmas snow: a non-interactive particle layer above everything
    // (including the custom background), cheap enough to leave running
    // in the launcher and paused whenever it is not on screen.
    self.snowView = [[UIView alloc] init];
    self.snowView.accessibilityIdentifier = @"christmas-snow";
    self.snowView.userInteractionEnabled = NO;
    self.snowView.backgroundColor = UIColor.clearColor;
    self.snowView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.snowView];
    [NSLayoutConstraint activateConstraints:@[
        [self.snowView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.snowView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.snowView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.snowView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    self.snowEmitter = [CAEmitterLayer layer];
    self.snowEmitter.emitterShape = kCAEmitterLayerLine;
    self.snowEmitter.emitterCells = @[
        [self snowCellWithBirthRate:7 scale:0.5 velocity:38],
        [self snowCellWithBirthRate:4 scale:0.9 velocity:55],
    ];
    [self.snowView.layer addSublayer:self.snowEmitter];
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(refreshChristmasSnow)
        name:LauncherThemeDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(refreshChristmasSnow)
        name:UIApplicationDidBecomeActiveNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(pauseChristmasSnow)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
    [self refreshChristmasSnow];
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

- (CAEmitterCell *)snowCellWithBirthRate:(float)birthRate scale:(CGFloat)scale velocity:(CGFloat)velocity {
    // One soft round flake drawn once and reused by every particle.
    static CGImageRef flakeImage;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(12, 12), NO, 0);
        CGContextRef ctx = UIGraphicsGetCurrentContext();
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.9].CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(1, 1, 10, 10));
        flakeImage = CGImageRetain(UIGraphicsGetImageFromCurrentImageContext().CGImage);
        UIGraphicsEndImageContext();
    });
    CAEmitterCell *cell = [CAEmitterCell emitterCell];
    cell.contents = (__bridge id)flakeImage;
    cell.birthRate = birthRate;
    cell.lifetime = 14;
    cell.velocity = velocity;
    cell.velocityRange = velocity * 0.4;
    cell.emissionLongitude = M_PI_2; // straight down
    cell.emissionRange = 0.12;
    cell.xAcceleration = 6; // gentle sideways drift
    cell.scale = scale;
    cell.scaleRange = scale * 0.4;
    cell.alphaRange = 0.35;
    cell.spinRange = 0.6;
    return cell;
}

- (void)refreshChristmasSnow {
    BOOL enabled = isChristmasThemeEnabled() &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive &&
        self.view.window != nil;
    self.snowView.hidden = !enabled;
    self.snowEmitter.birthRate = enabled ? 1 : 0;
    if (enabled) {
        [self.view bringSubviewToFront:self.snowView];
    }
}

- (void)pauseChristmasSnow {
    self.snowEmitter.birthRate = 0;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.snowEmitter.emitterPosition = CGPointMake(self.view.bounds.size.width / 2, -12);
    self.snowEmitter.emitterSize = CGSizeMake(self.view.bounds.size.width, 1);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    applyCustomTheme();
    [self refreshCustomBackground];
    [self refreshChristmasSnow];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self refreshChristmasSnow];
    // What's New splash, once per version, after the main UI is on screen.
    dispatch_async(dispatch_get_main_queue(), ^{
        presentWhatsNewIfNeeded(self);
    });
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // Game launching (or any cover) pauses the snow; it resumes on return.
    [self pauseChristmasSnow];
}

- (void)dismissViewController {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end
