#import "CustomControlsViewController.h"
#import "LauncherPreferences.h"
#import "LauncherPreferencesViewController.h"
#import "PLProfiles.h"
#import "SurfaceViewController.h"
#import "utils.h"

@implementation SurfaceViewController(Navigation)

static UIView *menuSwipeView;
- (void)initCategory_Navigation {
    UIPanGestureRecognizer *menuPanGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleRightEdge:)];
    menuPanGesture.delegate = self;

    UIView *menuSwipeLineView = [[UIView alloc] initWithFrame:CGRectMake(11.0, self.view.frame.size.height/2 - 100.0, 8.0, 200.0)];
    menuSwipeLineView.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    menuSwipeLineView.backgroundColor = UIColor.whiteColor;
    menuSwipeLineView.layer.cornerRadius = 4;
    menuSwipeLineView.userInteractionEnabled = NO;

    UIView *menuSwipeView = [[UIView alloc] initWithFrame:CGRectMake(self.view.frame.size.width, 0, 30.0, self.view.frame.size.height)];
    menuSwipeView.autoresizingMask = UIViewAutoresizingFlexibleHeight | UIViewAutoresizingFlexibleLeftMargin;
    menuSwipeView.backgroundColor = [UIColor colorWithRed:0 green:0 blue:0 alpha:0.1];
    [menuSwipeView addGestureRecognizer:menuPanGesture];
    [menuSwipeView addSubview:menuSwipeLineView];
    [self.rootView addSubview:menuSwipeView];

    self.menuArray = @[@"game.menu.force_close", @"game.menu.log_output", @"game.menu.custom_controls", @"Settings"];

    self.menuView = [[UITableView alloc] initWithFrame:CGRectMake(self.view.frame.size.width + 30.0, 0, 
        self.view.frame.size.width * 0.3 - 36.0 * 0.7, self.view.frame.size.height)];

    //menuView.backgroundColor = [UIColor colorWithRed:240.0/255.0 green:240.0/255.0 blue:240.0/255.0 alpha:1];
    self.menuView.dataSource = self;
    self.menuView.delegate = self;
    self.menuView.hidden = YES;
    self.menuView.layer.cornerRadius = 12;
    self.menuView.scrollEnabled = NO;
    self.menuView.separatorInset = UIEdgeInsetsZero;
    [self.view addSubview:self.menuView];
}

- (void)setupCategory_Navigation {
    self.edgeGesture = [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self action:@selector(handleRightEdge:)];
    self.edgeGesture.edges = UIRectEdgeRight;
    self.edgeGesture.delegate = self;
    [self.touchView addGestureRecognizer:self.edgeGesture];
}

static CGPoint lastCenterPoint;
- (void)animateMenuScale:(CGFloat)scale duration:(CGFloat)duration {
    CGFloat centerX = self.rootView.bounds.size.width / 2;
    CGFloat centerY = self.rootView.bounds.size.height / 2;
    [UIView animateWithDuration:duration delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        lastCenterPoint.x = centerX * scale;
        self.rootView.center = CGPointMake(lastCenterPoint.x, centerY);
        self.rootView.transform = CGAffineTransformScale(CGAffineTransformIdentity, scale, scale);
        self.menuView.transform = CGAffineTransformScale(CGAffineTransformIdentity, (1.1-scale)*2.5, (1.1-scale)*2.5);
        self.menuView.frame = CGRectMake(self.rootView.frame.size.width, self.rootView.frame.origin.y, self.menuView.frame.size.width, self.menuView.contentSize.height);
    } completion:^(BOOL finished) {
        // While the Settings panel occupies the side-menu area, the
        // menu table itself stays hidden behind it; closing the
        // panel brings the menu back (see actionCloseSettingsPanel).
        self.menuView.hidden = scale == 1.0 || self.settingsPanelController != nil;
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
        [self setNeedsUpdateOfScreenEdgesDeferringSystemGestures];
        [self setNeedsStatusBarAppearanceUpdate];
    }];
}

- (void)handleRightEdge:(UIPanGestureRecognizer *)sender {
    // The Settings panel owns the side area while it is open; the
    // edge swipe must not rescale the game or close the menu under
    // it. The panel's Back button returns to the menu first.
    if (self.settingsPanelController != nil) {
        return;
    }
    if (lastCenterPoint.y == 0) {
        lastCenterPoint.x = self.rootView.center.x;
        lastCenterPoint.y = 1;
    }

    CGFloat centerX = self.rootView.bounds.size.width / 2;
    CGFloat centerY = self.rootView.bounds.size.height / 2;

    CGPoint translation = [sender translationInView:sender.view];

    if (sender.state == UIGestureRecognizerStateBegan) {
        self.menuView.hidden = NO;
    } else if (sender.state == UIGestureRecognizerStateChanged) {
        self.rootView.center = CGPointMake(lastCenterPoint.x + translation.x/2, centerY + translation.y/10.0);
        CGFloat scale = MAX(0.7, self.rootView.center.x / centerX);
        self.rootView.transform = CGAffineTransformScale(CGAffineTransformIdentity, scale, scale);

        self.menuView.frame = CGRectMake(self.rootView.frame.size.width, self.rootView.frame.origin.y, self.menuView.frame.size.width,  self.menuView.contentSize.height);
        // scale is in range of 0.7-1
        // 1.1 - scale produces in range of 0.4-0.1
        // result in transform scale range of 1-0.25
        self.menuView.transform = CGAffineTransformScale(CGAffineTransformIdentity, (1.1-scale)*2.5, (1.1-scale)*2.5);
    } else {
        CGPoint velocity = [sender velocityInView:sender.view];
        CGFloat scale = (velocity.x >= 0) ? 1 : 0.7;

        // calculate duration to produce smooth movement
        // FIXME: any better way?
        CGFloat duration = fabs(self.rootView.center.x - centerX * scale) / centerX + 0.1;
        duration = MIN(0.4, duration);
        //(110 - MIN(100, fabs(velocity.x))) / 100

        [self animateMenuScale:scale duration:duration];
    }
}

- (void)actionForceClose {
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:nil
        message:localize(@"game.menu.confirm.force_close", nil)
        preferredStyle:UIAlertControllerStyleAlert];

    UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleDefault handler:nil];
    [alert addAction:cancelAction];

    UIAlertAction* okAction = [UIAlertAction actionWithTitle:localize(@"OK", nil) style:UIAlertActionStyleDestructive handler:^(UIAlertAction * action) {
        [UIView animateWithDuration:0.4 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
            self.rootView.center = CGPointMake(self.rootView.bounds.size.width/-2, self.rootView.center.y);
            self.menuView.frame = CGRectMake(self.view.frame.size.width, 0, 0, 0);
        } completion:^(BOOL finished) {
            if (fatalExitGroup == nil) {
                exit(0);
            } else {
                dispatch_group_leave(fatalExitGroup);
            }
        }];
    }];
    [alert addAction:okAction];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)actionOpenCustomControls {
    [self animateMenuScale:1 duration:0.5];
    [self releaseControlButtons];
    [self.ctrlView removeAllButtons];
    CustomControlsViewController *vc = [[CustomControlsViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    if (self.usesTouchShortcuts) {
        NSString *file = self.currentControlFile;
        vc.getDefaultCtrl = ^{ return file; };
        vc.setDefaultCtrl = ^(NSString *name){ setPrefObject(@"control.touch_layout", name); };
        vc.selectOnSave = YES;
        [self presentViewController:vc animated:NO completion:nil];
        return;
    }
    vc.setDefaultCtrl = ^(NSString *name){
        if (PLProfiles.current.selectedProfile[@"defaultTouchCtrl"]) {
            // Save default to current profile
            PLProfiles.current.selectedProfile[@"defaultTouchCtrl"] = name;
        } else {
            // Save default to preferences
            setPrefObject(@"control.default_ctrl", name);
        }
    };
    vc.getDefaultCtrl = ^{
        return [PLProfiles resolveKeyForCurrentProfile:@"defaultTouchCtrl"];
    };
    [self presentViewController:vc animated:NO completion:nil];
}

// In-game Settings lives in the side-menu area instead of a centred
// sheet: the game stays shrunk beside it and the menu stays where it
// was, so Back returns to the menu and only closing the menu itself
// returns the game to full-screen. The preferences controller is
// embedded as a child without a navigation controller, exactly as
// the old modal presentation had it, so its in-game behaviour
// (disabled not-in-game rows, inline details, search header) is
// unchanged.
- (CGFloat)settingsPanelWidthForSize:(CGSize)size {
    // The menu column alone (30% of the width) is too narrow for
    // Settings rows on iPhone, so widen the panel a little; the
    // game shrinks by the same amount instead of being covered.
    // On iPad this is only slightly wider than the menu column.
    if (size.width < size.height) {
        // Portrait (rare in game): a readable panel matters more
        // than keeping the whole shrunk game visible beside it.
        return MIN(340.0, size.width - 50.0);
    }
    CGFloat width = MIN(360.0, size.width * 0.42);
    return MAX(width, size.width * 0.3);
}

- (CGRect)settingsPanelFrameForSize:(CGSize)size {
    CGFloat width = [self settingsPanelWidthForSize:size];
    return CGRectMake(size.width - width, 0, width, size.height);
}

- (void)layoutSettingsPanel {
    if (self.settingsPanelView == nil) return;
    self.settingsPanelView.frame = [self settingsPanelFrameForSize:self.view.bounds.size];
}

- (void)actionOpenPreferences {
    if (self.settingsPanelController != nil) return;

    LauncherPreferencesViewController *vc = [[LauncherPreferencesViewController alloc] init];
    self.settingsPanelController = vc;

    UIView *panel = [[UIView alloc] initWithFrame:[self settingsPanelFrameForSize:self.view.bounds.size]];
    panel.backgroundColor = UIColor.systemBackgroundColor;
    panel.layer.cornerRadius = 12;
    panel.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMinXMaxYCorner;
    panel.clipsToBounds = YES;
    panel.autoresizingMask = UIViewAutoresizingFlexibleHeight | UIViewAutoresizingFlexibleLeftMargin;
    self.settingsPanelView = panel;

    // Header with a clear way back to the side menu.
    CGFloat headerHeight = 52 + self.view.safeAreaInsets.top;
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, panel.bounds.size.width, headerHeight)];
    header.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    header.backgroundColor = UIColor.systemBackgroundColor;
    UIButton *backButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [backButton setImage:[UIImage systemImageNamed:@"chevron.left"] forState:UIControlStateNormal];
    [backButton setTitle:@" Back" forState:UIControlStateNormal];
    backButton.titleLabel.font = [UIFont systemFontOfSize:17];
    backButton.frame = CGRectMake(8, headerHeight - 46, 90, 40);
    backButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [backButton addTarget:self action:@selector(actionCloseSettingsPanel) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:backButton];
    UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(100, headerHeight - 46, panel.bounds.size.width - 108, 40)];
    titleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    titleLabel.text = localize(@"Settings", nil);
    titleLabel.font = [UIFont boldSystemFontOfSize:17];
    titleLabel.textAlignment = NSTextAlignmentCenter;
    [header addSubview:titleLabel];
    [panel addSubview:header];

    [self addChildViewController:vc];
    vc.view.frame = CGRectMake(0, headerHeight, panel.bounds.size.width, panel.bounds.size.height - headerHeight);
    vc.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [panel addSubview:vc.view];
    [self.view addSubview:panel];
    [vc didMoveToParentViewController:self];

    // Slide the panel in over the menu column and shrink the game
    // just enough to make room for the wider panel. The menu table
    // hides behind the panel; it comes back on Back.
    self.menuView.hidden = YES;
    CGFloat panelWidth = panel.bounds.size.width;
    CGFloat scale = 1.0 - panelWidth / self.view.bounds.size.width;
    scale = MAX(0.55, MIN(0.7, scale));
    panel.transform = CGAffineTransformMakeTranslation(panelWidth, 0);
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        panel.transform = CGAffineTransformIdentity;
    } completion:nil];
    if (fabs(self.rootView.transform.a - scale) > 0.01) {
        [self animateMenuScale:scale duration:0.3];
    }
    NSLog(@"[Surface] opened Settings panel in side menu (width=%.0f scale=%.2f)", panelWidth, scale);
}

- (void)actionCloseSettingsPanel {
    UIViewController *vc = self.settingsPanelController;
    if (vc == nil) return;
    self.settingsPanelController = nil;
    UIView *panel = self.settingsPanelView;
    self.settingsPanelView = nil;

    [vc willMoveToParentViewController:nil];
    [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        panel.transform = CGAffineTransformMakeTranslation(panel.bounds.size.width, 0);
    } completion:^(BOOL finished) {
        [vc.view removeFromSuperview];
        [vc removeFromParentViewController];
        [panel removeFromSuperview];
    }];

    // Back to the side menu exactly as it was: game shrunk to the
    // menu scale, menu visible. Closing the menu (edge swipe) is
    // what returns the game to full-screen.
    self.menuView.hidden = NO;
    [self animateMenuScale:0.7 duration:0.3];
    // The old modal path applied preference changes from
    // viewWillDisappear via the presenting controller; the panel is
    // a child, so apply them explicitly here.
    [self updatePreferenceChanges];
    NSLog(@"[Surface] closed Settings panel, back to side menu");
}

- (void)actionOpenNavigationMenu {
}

- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures {
    if (!self.menuView.hidden) {
        return 0;
    }
    return UIRectEdgeBottom | UIRectEdgeRight;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    return self.menuView.hidden &&
        getPrefBool(@"debug.debug_hide_home_indicator");
}

- (BOOL)prefersStatusBarHidden {
    return self.menuView.hidden;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.menuArray.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];

    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
    }
    cell.backgroundColor = UIColor.systemFillColor;

    cell.textLabel.text = localize(self.menuArray[indexPath.row], nil);

    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    [self didSelectMenuItem:indexPath.row];
}

- (void)didSelectMenuItem:(int)item {
    switch (item) {
        case 0:
            [self actionForceClose];
            break;
        case 1:
            [self.logOutputView actionToggleLogOutput];
            break;
        case 2:
            [self actionOpenCustomControls];
            break;
        case 4:
            [self keyboardGesture:nil];
            break;
        case 3:
            [self actionOpenPreferences];
            break;
    }
}

- (void)viewWillTransitionToSize_Navigation:(CGRect)frame {
    if (self.rootView.transform.a != 0) {
        CGFloat centerX = self.rootView.bounds.size.width / 2;
        CGFloat centerY = self.rootView.bounds.size.height / 2;
        self.rootView.center = lastCenterPoint = CGPointMake(centerX * self.rootView.transform.a, centerY);
    }

    self.menuView.frame = CGRectMake(self.rootView.frame.size.width, self.rootView.frame.origin.y,
        frame.size.width*0.3 - 30.0*0.7, self.menuView.contentSize.height);

    if (self.settingsPanelView != nil) {
        self.settingsPanelView.frame = [self settingsPanelFrameForSize:frame.size];
    }
}

@end
