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
@property(nonatomic) UIView *themeGradientView;
@property(nonatomic) CAGradientLayer *themeGradientLayer;
@property(nonatomic) UIView *starsView;
@property(nonatomic) CAEmitterLayer *starsEmitter;
@property(nonatomic) UIColor *starsTint;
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
    // Theme-pack gradient sits behind the custom background image (a
    // chosen photo always wins over the pack) and stays hidden when no
    // pack is selected, so the default look is unchanged.
    self.themeGradientView = [[UIView alloc] init];
    self.themeGradientView.accessibilityIdentifier = @"custom-background";
    self.themeGradientView.userInteractionEnabled = NO;
    self.themeGradientView.backgroundColor = UIColor.clearColor;
    self.themeGradientView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view insertSubview:self.themeGradientView atIndex:0];
    self.themeGradientLayer = [CAGradientLayer layer];
    [self.themeGradientView.layer addSublayer:self.themeGradientLayer];
    [NSLayoutConstraint activateConstraints:@[
        [self.themeGradientView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.themeGradientView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.themeGradientView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.themeGradientView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    // Calm animated stars behind the menu: a cheap, non-interactive
    // particle layer above the background (image/gradient) but below
    // the split content, whose page backgrounds are cleared while it
    // runs. Coexists with the snow, which falls above everything.
    self.starsView = [[UIView alloc] init];
    self.starsView.accessibilityIdentifier = @"animated-background";
    self.starsView.userInteractionEnabled = NO;
    self.starsView.backgroundColor = UIColor.clearColor;
    self.starsView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view insertSubview:self.starsView aboveSubview:self.customBackgroundOverlay];
    [NSLayoutConstraint activateConstraints:@[
        [self.starsView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.starsView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.starsView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.starsView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    self.starsEmitter = [CAEmitterLayer layer];
    self.starsEmitter.emitterShape = kCAEmitterLayerRectangle;
    [self.starsView.layer addSublayer:self.starsEmitter];

    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(refreshCustomBackground)
        name:LauncherThemeDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(refreshAnimatedBackground)
        name:LauncherThemeDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(refreshAnimatedBackground)
        name:UIApplicationDidBecomeActiveNotification object:nil];
    [self refreshCustomBackground];
    [self refreshAnimatedBackground];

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
    // Spawn across the whole screen (rectangle), not only from a line
    // at the top: flakes are everywhere from the first frame and fall
    // down through the full height, instead of clustering at the top.
    self.snowEmitter.emitterShape = kCAEmitterLayerRectangle;
    self.snowEmitter.emitterCells = @[
        // Far, mid and near layers: small slow flakes behind, bigger
        // faster ones in front, like real snowfall depth.
        [self snowCellWithBirthRate:18 scale:0.10 velocity:34 drift:-4],
        [self snowCellWithBirthRate:14 scale:0.16 velocity:52 drift:3],
        [self snowCellWithBirthRate:8 scale:0.24 velocity:74 drift:6],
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
    self.customBackgroundOverlay.hidden = image == nil || !isBackgroundBlurEnabled();
    // A custom photo wins over the theme-pack gradient.
    BOOL dark = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    NSArray<UIColor *> *gradient = image ? nil : getThemeGradientColors(dark);
    self.themeGradientView.hidden = gradient == nil;
    if (gradient) {
        NSMutableArray *colors = [NSMutableArray array];
        for (UIColor *color in gradient) {
            [colors addObject:(id)color.CGColor];
        }
        self.themeGradientLayer.colors = colors;
    }
    self.view.backgroundColor = (image || gradient) ?
        UIColor.clearColor : UIColor.systemBackgroundColor;
    // Clear (or restore) the page/table backgrounds above the themed
    // background (photo, gradient, or star layer).
    applyCustomBackgroundToViewTree(self.view);
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection.userInterfaceStyle !=
        self.traitCollection.userInterfaceStyle) {
        // Light/dark flip (system, or the Appearance setting): the pack
        // gradient has a palette per appearance.
        [self refreshCustomBackground];
    }
}

- (CAEmitterCell *)starCellWithTint:(UIColor *)tint {
    // One soft round star drawn once and reused by every particle;
    // the cell colour tints it towards the accent colour.
    static CGImageRef starImage;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(8, 8), NO, 0);
        CGContextRef ctx = UIGraphicsGetCurrentContext();
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.9].CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(1, 1, 6, 6));
        starImage = CGImageRetain(UIGraphicsGetImageFromCurrentImageContext().CGImage);
        UIGraphicsEndImageContext();
    });
    CAEmitterCell *cell = [CAEmitterCell emitterCell];
    cell.contents = (__bridge id)starImage;
    cell.color = tint.CGColor;
    cell.birthRate = 5;
    cell.lifetime = 7;
    cell.velocity = 7; // slow upward drift
    cell.velocityRange = 4;
    cell.emissionLongitude = -M_PI_2; // straight up
    cell.emissionRange = 0.35;
    cell.scale = 0.35;
    cell.scaleRange = 0.2;
    cell.alphaRange = 0.3;
    cell.alphaSpeed = -0.06; // gentle fade, twinkle-like
    return cell;
}

- (void)refreshAnimatedBackground {
    BOOL enabled = isAnimatedBackgroundEnabled() &&
        !isBatterySaverActive() &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive &&
        self.view.window != nil;
    self.starsView.hidden = !enabled;
    self.starsEmitter.birthRate = enabled ? 1 : 0;
    if (enabled) {
        // Recreate the cell only when the tint actually changes, so
        // battery-level notifications do not restart the particles.
        UIColor *tint = [getAccentColor() colorWithAlphaComponent:0.55];
        if (![tint isEqual:self.starsTint]) {
            self.starsTint = tint;
            self.starsEmitter.emitterCells = @[[self starCellWithTint:tint]];
        }
    }
}

- (CAEmitterCell *)snowCellWithBirthRate:(float)birthRate scale:(CGFloat)scale velocity:(CGFloat)velocity drift:(CGFloat)drift {
    // One soft round flake drawn once and reused by every particle:
    // a radial gradient, bright core fading to a transparent edge,
    // like a real out-of-focus snowflake instead of a hard disc.
    static CGImageRef flakeImage;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(24, 24), NO, 0);
        CGContextRef ctx = UIGraphicsGetCurrentContext();
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        NSArray *colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.95].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.55].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        ];
        CGFloat locations[3] = {0.0, 0.55, 1.0};
        CGGradientRef gradient = CGGradientCreateWithColors(
            space, (__bridge CFArrayRef)colors, locations);
        CGContextDrawRadialGradient(ctx, gradient,
            CGPointMake(12, 12), 0, CGPointMake(12, 12), 12, 0);
        CGGradientRelease(gradient);
        CGColorSpaceRelease(space);
        flakeImage = CGImageRetain(UIGraphicsGetImageFromCurrentImageContext().CGImage);
        UIGraphicsEndImageContext();
    });
    CAEmitterCell *cell = [CAEmitterCell emitterCell];
    cell.contents = (__bridge id)flakeImage;
    // Without contentsScale the flake renders at pixel size (3x too
    // big on Retina) as a huge blob; with it, scale is in points.
    cell.contentsScale = UIScreen.mainScreen.scale;
    cell.birthRate = birthRate;
    cell.lifetime = 18;
    cell.lifetimeRange = 6;
    cell.velocity = velocity;
    cell.velocityRange = velocity * 0.35;
    cell.emissionLongitude = M_PI_2; // straight down
    cell.emissionRange = 0.18; // slight sideways wander while falling
    cell.xAcceleration = drift;
    cell.scale = scale;
    cell.scaleRange = scale * 0.45;
    cell.alphaRange = 0.25;
    cell.alphaSpeed = -0.015; // fade gently as it falls
    cell.spinRange = 0.4;
    return cell;
}

- (void)refreshChristmasSnow {
    BOOL enabled = isChristmasThemeEnabled() &&
        !isBatterySaverActive() &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive &&
        self.view.window != nil;
    self.snowView.hidden = !enabled;
    self.snowEmitter.birthRate = enabled ? 1 : 0;
    if (enabled) {
        [self.view bringSubviewToFront:self.snowView];
    }
}

- (void)pauseChristmasSnow {
    // Background / in game: pause snow and stars together; both resume
    // through their refresh methods when the launcher returns.
    self.snowEmitter.birthRate = 0;
    self.starsEmitter.birthRate = 0;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.snowEmitter.frame = self.snowView.bounds;
    self.snowEmitter.emitterPosition = CGPointMake(
        self.view.bounds.size.width / 2, self.view.bounds.size.height / 2);
    self.snowEmitter.emitterSize = self.view.bounds.size;
    self.themeGradientLayer.frame = self.themeGradientView.bounds;
    self.starsEmitter.emitterPosition = CGPointMake(
        self.view.bounds.size.width / 2, self.view.bounds.size.height / 2);
    self.starsEmitter.emitterSize = self.view.bounds.size;
    // Screens pushed after the theme was applied arrive with opaque
    // page backgrounds; re-clear on layout so the background covers
    // every screen in the app, not only the first one shown. Applied
    // unconditionally so every card keeps its glass border even
    // without a wallpaper; page backgrounds restore themselves when
    // no themed background is set.
    applyCustomBackgroundToViewTree(self.view);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    applyCustomTheme();
    [self refreshCustomBackground];
    [self refreshAnimatedBackground];
    [self refreshChristmasSnow];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self refreshAnimatedBackground];
    [self refreshChristmasSnow];
    // Brief logo intro over the already-loaded menu (tap to skip, ~1.1s
    // max, skipped in Low Power Mode / Reduce Motion / when toggled
    // off), then the What's New splash once per version.
    __weak LauncherSplitViewController *weakSelf = self;
    showIntroAnimationIfNeeded(self.view, ^{
        LauncherSplitViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf refreshChristmasSnow];
        dispatch_async(dispatch_get_main_queue(), ^{
            presentWhatsNewIfNeeded(strongSelf);
        });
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
