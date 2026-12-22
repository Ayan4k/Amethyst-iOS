#import <AVFoundation/AVFoundation.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>

#import "authenticator/BaseAuthenticator.h"
#import "customcontrols/ControlButton.h"
#import "customcontrols/ControlDrawer.h"
#import "customcontrols/ControlSubButton.h"
#import "customcontrols/CustomControlsUtils.h"

#import "input/ControllerInput.h"
#import "input/GyroInput.h"
#import "input/KeyboardInput.h"
#import "TouchContacts.h"

#import "JavaLauncher.h"
#import "LauncherPreferences.h"
#import "MinecraftResourceUtils.h"
#import "PLProfiles.h"
#import "SurfaceViewController.h"
#import "GameRefreshRate.h"
#include "FPSImprovements.h"
#import "sdl3_hook.h"
#import "VulkanSurface.h"
#import "TrackedTextField.h"
#import "VirtualMouseCursor.h"
#import "UIKit+hook.h"
#import "ios_uikit_bridge.h"
#import "ctxbridges/vk_bridge.h"

#include "glfw_keycodes.h"
#include "renderer_info.h"
#include "utils.h"

#include <dlfcn.h>
#include <stdlib.h>

int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t buffersize);
#define MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT        6

static const int AMShortcutCancel = -100;
static int currentHotbarSlot = -1;
static GameSurfaceView* pojavWindow;
static __weak SurfaceViewController *touchOwner;

// Test build 107 enabled the Metal HUD app-wide (MetalHudEnabled in
// Info.plist plus MetalHUDForceEnabled=1 written unconditionally), and
// only set mode=disabled on the surface and Vulkan drawable layers.
// Mohamed then could not turn the HUD off: any other CAMetalLayer in
// the app (the SDL window's layer, the host surface layer on the
// Vulkan path, menu layers) kept showing it, and the force-enabled
// default persisted across launches. The setting is now the only
// switch: the app-wide defaults follow it, and turning it off walks
// every window's layer tree and disables the HUD on every Metal
// layer, not just the two we knew about.
static void AMHudSyncDefaults(BOOL enabled) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (enabled) {
        [defaults setObject:@1 forKey:@"MetalHUDForceEnabled"];
        [defaults setObject:@1 forKey:@"MetalForceHudEnabled"];
    } else {
        // Also clears the stale =1 Test build 107 wrote, so the next
        // launch starts with the HUD off everywhere, menus included.
        [defaults removeObjectForKey:@"MetalHUDForceEnabled"];
        [defaults removeObjectForKey:@"MetalForceHudEnabled"];
    }
    setenv("MTL_HUD_ENABLED", enabled ? "1" : "0", 1);
}

static void AMHudDisableLayerTree(CALayer *layer) {
    if (@available(iOS 16, tvOS 16, *)) {
        if ([layer isKindOfClass:CAMetalLayer.class]) {
            CAMetalLayer *metalLayer = (CAMetalLayer *)layer;
            if (![metalLayer.developerHUDProperties[@"mode"] isEqualToString:@"disabled"]) {
                metalLayer.developerHUDProperties = @{@"mode": @"disabled",
                                                     @"MTL_HUD_ENABLED": @"0"};
            }
        }
    }
    for (CALayer *sublayer in layer.sublayers) {
        AMHudDisableLayerTree(sublayer);
    }
}

static void AMHudDisableAllMetalLayers(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            AMHudDisableLayerTree(window.layer);
        }
    }
}

@interface SurfaceViewController ()<UITextFieldDelegate, UIGestureRecognizerDelegate> {
    AMContacts contacts;
    BOOL directTouch, directGUI, previousToggle;
    int guiFinger;
    NSMutableSet<ControlButton *> *heldControls;
}

- (void)requestLandscapeGeometry;
@property(nonatomic) NSDictionary* metadata;
@property(nonatomic) CADisplayLink *gameDisplayLink;
@property(nonatomic) ame_dynres_t dynRes;
- (void)fpsDisplayTick;
@property(nonatomic) NSTimeInterval lastDisplayTimestamp;
@property(nonatomic) BOOL gameViewVisible;
@property(nonatomic) BOOL gameAppActive;
@property(nonatomic) BOOL minecraftLaunched;
@property(nonatomic) BOOL landscapeLaunchCheckScheduled;
@property(nonatomic) CGSize lastSurfaceLayoutSize;

@property(nonatomic) TrackedTextField *inputTextField;
@property(nonatomic) CGFloat keyboardInsetHeight;
@property(nonatomic) CGFloat keyboardRawInsetHeight;
@property(nonatomic) BOOL chatKeyboardArmed;
@property(nonatomic) NSTimeInterval chatKeyboardArmTime;
@property(nonatomic) BOOL textAreaKnown;
@property(nonatomic) BOOL textAreaIsChat;
@property(nonatomic) BOOL perfHUDLogged;
@property(nonatomic) UIButton *touchEscapeButton;
@property(nonatomic) UIButton *touchKeyboardButton;
@property(nonatomic) NSMutableArray* swipeableButtons;
@property(nonatomic) ControlButton* swipingButton;
@property(nonatomic) UITouch *primaryTouch, *hotbarTouch;

@property(nonatomic) UILongPressGestureRecognizer* longPressGesture, *longPressTwoGesture;
@property(nonatomic) UITapGestureRecognizer *tapGesture, *doubleTapGesture;

@property(nonatomic) id mouseConnectCallback, mouseDisconnectCallback;
@property(nonatomic) id controllerConnectCallback, controllerDisconnectCallback;

@property(nonatomic) CGFloat screenScale;
@property(nonatomic) CGFloat mouseSpeed;
@property(nonatomic) CGRect clickRange;
@property(nonatomic) BOOL isMacCatalystApp, shouldHideControlsFromRecording,
    shouldTriggerClick, shouldTriggerHaptic, slideableHotbar, toggleHidden;

@property(nonatomic) BOOL enableMouseGestures, enableHotbarGestures;

@property(nonatomic) UIImpactFeedbackGenerator *lightHaptic;
@property(nonatomic) UIImpactFeedbackGenerator *mediumHaptic;

@end

@implementation SurfaceViewController

- (instancetype)initWithMetadata:(NSDictionary *)metadata {
    self = [super init];
    self.metadata = metadata;
    return self;
}

// The game surface is landscape-only. Launching while the launcher is still
// portrait seeds Minecraft/SDL with a portrait window (1320x2868); rotating
// afterwards stretches that portrait drawable over the landscape screen, so
// the GUI renders squashed and cursor/touch mapping lands in the wrong place
// (Metal has no host-geometry override to correct it, unlike Vulkan).
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    if (self.isMacCatalystApp || realUIIdiom == UIUserInterfaceIdiomTV) {
        return UIInterfaceOrientationMaskAll;
    }
    return UIInterfaceOrientationMaskLandscape;
}

- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    return UIInterfaceOrientationLandscapeRight;
}

// The game subviews are framed manually (no autoresizing masks), and
// replacing the window's root view controller does not reliably deliver
// viewWillTransitionToSize: in LiveContainer. The log from build #84
// showed exactly that: view bounds rotated to 956x440, but the surface
// frame stayed 440x956, so Minecraft/Metal launched with a 1320x2868
// portrait window stretched over the landscape screen and the controls
// (framed from the same stale geometry) landed in the wrong place.
// Keep every game view framed from the view's current bounds.
- (void)layoutGameSurfaceViews {
    CGSize size = self.view.bounds.size;
    if (size.width <= 0 || size.height <= 0) return;
    // Setting frame while the swipe-menu scale transform is active
    // corrupts bounds/center (frame is undefined under a transform).
    // With the menu closed the game must be unscaled, so clear any
    // leftover scale before framing; with the menu open, leave the
    // transform and center to the gesture/animation code.
    if (self.menuView.hidden && self.settingsPanelController == nil &&
        !CGAffineTransformIsIdentity(self.rootView.transform)) {
        self.rootView.transform = CGAffineTransformIdentity;
    }
    self.rootView.frame = CGRectMake(0, 0, size.width + 30.0, size.height);
    self.rootView.bounds = CGRectMake(0, 0, size.width + 30.0, size.height);
    self.touchView.frame = CGRectMake(0, 0, size.width, size.height);
    // While the keyboard is up the game surface keeps its full size and
    // slides up by the keyboard + text box height, so its bottom edge
    // (chat, command suggestions, hotbar) sits above them. Minecraft is
    // never told a smaller height: shrinking the window squashed the
    // picture into a wide strip (2868x492 on iPhone, worse on iPad) and
    // shrank the GUI. Sliding keeps the natural aspect; only the top of
    // the picture is cropped off-screen while typing.
    self.surfaceView.frame = CGRectMake(0, -self.keyboardInsetHeight,
                                        size.width, size.height);
    self.ctrlView.frame = getSafeArea(CGRectMake(0, 0, size.width, size.height));
    [self.ctrlView.subviews makeObjectsPerformSelector:@selector(update)];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize size = self.view.bounds.size;
    if (size.width <= 0 || size.height <= 0 ||
        CGSizeEqualToSize(size, self.lastSurfaceLayoutSize)) {
        return;
    }
    self.lastSurfaceLayoutSize = size;
    // Build #85 log: launch went out with a landscape window and a
    // landscape surface frame, yet the Metal drawable stayed portrait
    // (1320x2868 in the HUD) and the GUI/controls were squashed. A
    // layout pass during the rotation animation can still report the
    // old portrait bounds after the landscape one; reframing from it
    // rewrites the surface frame, the CAMetalLayer drawableSize and
    // the screen size sent to SDL back to portrait, and nothing
    // corrected it afterwards. Once the game has launched landscape,
    // a portrait bounds pass is transition noise, not geometry.
    if (self.minecraftLaunched && size.width < size.height &&
        !self.isMacCatalystApp && realUIIdiom != UIUserInterfaceIdiomTV) {
        NSLog(@"[Surface] ignoring portrait layout %.0fx%.0f after landscape launch",
              size.width, size.height);
        return;
    }
    [self layoutGameSurfaceViews];
    if (self.surfaceView) {
        [self updateSavedResolution];
    }
    // Rotation landed (possibly without viewWillTransitionToSize:).
    // Do not launch on this first landscape layout pass: the rotation
    // animation may still deliver stale portrait geometry afterwards
    // (see above). Wait a beat and launch only if the bounds are
    // still landscape, so the final geometry is what seeds the game.
    if (!self.minecraftLaunched && size.width >= size.height &&
        self.surfaceView && !self.landscapeLaunchCheckScheduled &&
        !self.isMacCatalystApp && realUIIdiom != UIUserInterfaceIdiomTV) {
        self.landscapeLaunchCheckScheduled = YES;
        NSLog(@"[Surface] landscape bounds %.0fx%.0f in layout, confirming before launch",
              size.width, size.height);
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            weakSelf.landscapeLaunchCheckScheduled = NO;
            if (!weakSelf || weakSelf.minecraftLaunched) return;
            CGSize settled = weakSelf.view.bounds.size;
            if (settled.width < settled.height) {
                NSLog(@"[Surface] bounds back to portrait %.0fx%.0f, still waiting",
                      settled.width, settled.height);
                return;
            }
            NSLog(@"[Surface] landscape bounds settled %.0fx%.0f, launching",
                  settled.width, settled.height);
            [weakSelf layoutGameSurfaceViews];
            [weakSelf updateSavedResolution];
            [weakSelf launchMinecraft];
        });
    }
}

- (void)launchMinecraftWhenLandscape {
    if (self.minecraftLaunched) return;
    CGSize size = self.view.bounds.size;
    BOOL landscape = size.width >= size.height;
    if (landscape || self.isMacCatalystApp || realUIIdiom == UIUserInterfaceIdiomTV) {
        [self updateSavedResolution];
        [self launchMinecraft];
        return;
    }
    NSLog(@"[Surface] waiting for landscape before launch (bounds %.0fx%.0f)",
          size.width, size.height);
    [self requestLandscapeGeometry];
    // Poll the bounds instead of one blind timeout: viewDidLayoutSubviews
    // and viewWillTransitionToSize: are not reliably delivered for a root
    // view controller swap inside LiveContainer, and launching portrait
    // seeds a portrait drawable that stretches over the landscape screen
    // (squashed GUI, controls landing in the wrong place). Rotation can
    // still be locked or refused, so after ~10s launch anyway; the SDL
    // bridge then corrects the window size when rotation lands.
    __weak typeof(self) weakSelf = self;
    __block int attempts = 0;
    __block void (^check)(void);
    check = ^{
        if (!weakSelf || weakSelf.minecraftLaunched) return;
        CGSize bounds = weakSelf.view.bounds.size;
        if (bounds.width >= bounds.height) {
            NSLog(@"[Surface] landscape bounds %.0fx%.0f while waiting, launching",
                  bounds.width, bounds.height);
            [weakSelf layoutGameSurfaceViews];
            [weakSelf updateSavedResolution];
            [weakSelf launchMinecraft];
            return;
        }
        if (++attempts >= 20) {
            NSLog(@"[Surface] landscape wait ended, launching (bounds %.0fx%.0f)",
                  bounds.width, bounds.height);
            [weakSelf updateSavedResolution];
            [weakSelf launchMinecraft];
            return;
        }
        [weakSelf requestLandscapeGeometry];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), check);
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), check);
}

// viewDidLoad can run before the view is in a window, so the geometry
// request has to be repeatable once the surface is actually on screen.
- (void)requestLandscapeGeometry {
#if TARGET_OS_IOS
    if (@available(iOS 16.0, *)) {
        UIWindowScene *scene = self.view.window.windowScene;
        if (scene) {
            UIWindowSceneGeometryPreferencesIOS *prefs =
                [[UIWindowSceneGeometryPreferencesIOS alloc]
                    initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape];
            [scene requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError *error) {
                NSLog(@"[Surface] landscape geometry request failed: %@", error);
            }];
        }
    }
#endif
    [self setNeedsUpdateOfSupportedInterfaceOrientations];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    touchOwner = self;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(touchWillResignActive:)
        name:UIApplicationWillResignActiveNotification object:nil];
    isControlModifiable = NO;
    self.isMacCatalystApp = NSProcessInfo.processInfo.isMacCatalystApp;
    // developerHUDProperties only shows/hides the HUD; it does not
    // enable it. Apple documents enabling via the MetalHudEnabled
    // Info.plist key or the MetalHUDForceEnabled user default, and on
    // iOS the Developer settings route only covers Xcode/TestFlight
    // installs, so on the friend's iPad mini the properties were set
    // yet nothing appeared. Test build 107 therefore enabled it
    // app-wide unconditionally, which made it impossible to turn
    // off. Now the app-wide enablement follows the setting: on means
    // the defaults are set before any game Metal layer exists and
    // the HUD library is loaded; off means the defaults are cleared
    // (including the stale =1 107 wrote) and the library is not
    // loaded at all.
    BOOL hudEnabled = getPrefBool(@"video.performance_hud");
    AMHudSyncDefaults(hudEnabled);
    void *hudLib = hudEnabled ? dlopen("/usr/lib/libMTLHud.dylib", RTLD_NOW | RTLD_GLOBAL) : NULL;
    NSLog(@"[Surface] Metal HUD enabled=%d library %s",
          hudEnabled, hudEnabled ? (hudLib ? "loaded" : dlerror()) : "not loaded");

    self.lightHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:(UIImpactFeedbackStyleLight)];
    self.mediumHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:(UIImpactFeedbackStyleMedium)];

    //setPrefBool(@"internal.internal_launch_on_boot", NO);

    UIApplication.sharedApplication.idleTimerDisabled = YES;
    BOOL isTVOS = realUIIdiom == UIUserInterfaceIdiomTV;
    if (!isTVOS) {
        [self setNeedsUpdateOfScreenEdgesDeferringSystemGestures];
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }

    __weak typeof(self) weakSelf = self;
    id tickInput = ^{
        [GyroInput tick];
        [ControllerInput tick];
        [weakSelf fpsDisplayTick];
    };
    self.gameDisplayLink = [CADisplayLink displayLinkWithTarget:tickInput selector:@selector(invoke)];
    self.gameDisplayLink.paused = YES;
    self.gameAppActive = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    [self.gameDisplayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    for (NSNotificationName name in @[
        UIApplicationWillResignActiveNotification, UIApplicationDidBecomeActiveNotification,
        NSProcessInfoPowerStateDidChangeNotification, NSProcessInfoThermalStateDidChangeNotification
    ]) {
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(gameDisplayEnvironmentChanged:)
            name:name object:nil];
    }

    CGFloat screenScale = UIScreen.mainScreen.scale;
    self.dynRes = ame_dynres_init();

    [self updateSavedResolution];

    self.rootView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.frame.size.width + 30.0, self.view.frame.size.height)];
    [self.view addSubview:self.rootView];

    heldControls = [NSMutableSet set];
    self.ctrlView = [[ControlLayout alloc] initWithFrame:getSafeArea(self.view.frame)];

    [self performSelector:@selector(initCategory_Navigation)];
    
    self.surfaceView = [[GameSurfaceView alloc] initWithFrame:self.view.frame];
    self.surfaceView.layer.contentsScale = screenScale;
    self.surfaceView.layer.magnificationFilter = self.surfaceView.layer.minificationFilter = kCAFilterNearest;
    self.surfaceView.multipleTouchEnabled = YES;
    pojavWindow = self.surfaceView;

    self.touchView = [[UIView alloc] initWithFrame:self.view.frame];
    self.touchView.backgroundColor = [UIColor colorWithRed:0 green:0 blue:0 alpha:1];
    self.touchView.multipleTouchEnabled = YES;
    [self.touchView addSubview:self.surfaceView];

    [self.rootView addSubview:self.touchView];
    [self.rootView addSubview:self.ctrlView];

    [self performSelector:@selector(setupCategory_Navigation)];

    
    UIHoverGestureRecognizer *hoverGesture = [[NSClassFromString(@"UIHoverGestureRecognizer") alloc] initWithTarget:self action:@selector(surfaceOnHover:)];
    [self.touchView addGestureRecognizer:hoverGesture];

    self.tapGesture = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(surfaceOnClick:)];
    self.tapGesture.allowedTouchTypes = @[@(UITouchTypeDirect)];
    self.tapGesture.delegate = self;
    self.tapGesture.numberOfTapsRequired = 1;
    self.tapGesture.numberOfTouchesRequired = 1;
    self.tapGesture.cancelsTouchesInView = NO;
    [self.touchView addGestureRecognizer:self.tapGesture];

    self.doubleTapGesture = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(surfaceOnDoubleClick:)];
    self.doubleTapGesture.allowedTouchTypes = @[@(UITouchTypeDirect)];
    self.doubleTapGesture.delegate = self;
    self.doubleTapGesture.numberOfTapsRequired = 2;
    self.doubleTapGesture.numberOfTouchesRequired = 1;
    self.doubleTapGesture.cancelsTouchesInView = NO;
    [self.touchView addGestureRecognizer:self.doubleTapGesture];

    self.longPressGesture = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(surfaceOnLongpress:)];
    self.longPressGesture.allowedTouchTypes = @[@(UITouchTypeDirect)];
    self.longPressGesture.cancelsTouchesInView = NO;
    self.longPressGesture.delegate = self;
    [self.touchView addGestureRecognizer:self.longPressGesture];
    
    self.longPressTwoGesture = [[UILongPressGestureRecognizer alloc]initWithTarget:self action:@selector(keyboardGesture:)];
    self.longPressTwoGesture.numberOfTouchesRequired = 2;
    self.longPressTwoGesture.allowedTouchTypes = @[@(UITouchTypeDirect)];
    self.longPressTwoGesture.cancelsTouchesInView = NO;
    self.longPressTwoGesture.delegate = self;
    [self.touchView addGestureRecognizer:self.longPressTwoGesture];

    self.scrollPanGesture = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(surfaceOnTouchesScroll:)];
    self.scrollPanGesture.allowedTouchTypes = @[@(UITouchTypeDirect)];
    self.scrollPanGesture.delegate = self;
    self.scrollPanGesture.minimumNumberOfTouches = 2;
    self.scrollPanGesture.maximumNumberOfTouches = 2;
    [self.touchView addGestureRecognizer:self.scrollPanGesture];

    // Virtual mouse
    virtualMouseEnabled = getPrefBool(@"control.virtmouse_enable");
    CGSize cursorSize = [VirtualMouseCursor currentCursorSize];
    virtualMouseFrame = CGRectMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2, cursorSize.width, cursorSize.height);
    self.mousePointerView = [[UIImageView alloc] initWithFrame:virtualMouseFrame];
    self.mousePointerView.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleRightMargin |UIViewAutoresizingFlexibleBottomMargin;
    self.mousePointerView.hidden = !virtualMouseEnabled;
    [VirtualMouseCursor applyCurrentCursorToImageView:self.mousePointerView];
    NSLog(@"[Amethyst] Virtual mouse cursor: shape=%@ color=%@ size=%.0fx%.0f", [VirtualMouseCursor currentShape], [VirtualMouseCursor currentColorName], cursorSize.width, cursorSize.height);
    self.mousePointerView.userInteractionEnabled = NO;
    [self.touchView addSubview:self.mousePointerView];

    self.inputTextField = [[TrackedTextField alloc] initWithFrame:CGRectZero];
    self.inputTextField.delegate = self;
    self.inputTextField.clearsOnBeginEditing = YES;
    self.inputTextField.sendChar = ^(jchar keychar){
        if (keychar == '/') [weakSelf armChatKeyboard];
        CallbackBridge_nativeSendChar(keychar);
    };
    self.inputTextField.sendCharMods = ^(jchar keychar, int mods){
        CallbackBridge_nativeSendCharMods(keychar, mods);
    };
    self.inputTextField.sendWholeText = ^(NSString *text){
        CallbackBridge_nativeSendText(text);
    };
    self.inputTextField.sendKey = ^(int key, int scancode, int action, int mods) {
        CallbackBridge_nativeSendKey(key, scancode, action, mods);
    };

    self.swipeableButtons = [[NSMutableArray alloc] init];

    [KeyboardInput initKeycodeTable];
    self.mouseConnectCallback = [[NSNotificationCenter defaultCenter] addObserverForName:GCMouseDidConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        NSLog(@"Input: Mouse connected!");
        GCMouse* mouse = note.object;
        [self registerMouseCallbacks:mouse];
        self.mousePointerView.hidden = directTouch || isGrabbing || !virtualMouseEnabled;
        [self setNeedsUpdateOfPrefersPointerLocked];
    }];
    self.mouseDisconnectCallback = [[NSNotificationCenter defaultCenter] addObserverForName:GCMouseDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        NSLog(@"Input: Mouse disconnected!");
        GCMouse* mouse = note.object;
        mouse.mouseInput.mouseMovedHandler = nil;
        mouse.mouseInput.leftButton.pressedChangedHandler = nil;
        mouse.mouseInput.middleButton.pressedChangedHandler = nil;
        mouse.mouseInput.rightButton.pressedChangedHandler = nil;
        [mouse.mouseInput.auxiliaryButtons makeObjectsPerformSelector:@selector(setPressedChangedHandler:) withObject:nil];
        [self setNeedsUpdateOfPrefersPointerLocked];
        if (getPrefBool(@"controll.hardware_hide")) {
            self.ctrlView.hidden = NO;
        }
    }];
    if (GCMouse.current != nil) {
        [self registerMouseCallbacks:GCMouse.current];
    }
    

    // TODO: deal with multiple controllers by letting users decide which one to use?
    self.controllerConnectCallback = [[NSNotificationCenter defaultCenter] addObserverForName:GCControllerDidConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        NSLog(@"Input: Controller connected!");
        GCController* controller = note.object;
        [ControllerInput initKeycodeTable];
        [ControllerInput registerControllerCallbacks:controller];
        self.mousePointerView.hidden = self->directTouch || isGrabbing;
        virtualMouseEnabled = YES;
        if (getPrefBool(@"control.hardware_hide")) {
            self.ctrlView.hidden = YES;
        }
    }];
    self.controllerDisconnectCallback = [[NSNotificationCenter defaultCenter] addObserverForName:GCControllerDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        NSLog(@"Input: Controller disconnected!");
        GCController* controller = note.object;
        [ControllerInput unregisterControllerCallbacks:controller];
        if (getPrefBool(@"control.hardware_hide")) {
            self.ctrlView.hidden = NO;
        }
    }];
    if (GCController.controllers.count == 1) {
        [ControllerInput initKeycodeTable];
        [ControllerInput registerControllerCallbacks:GCController.controllers.firstObject];
    }

    [self.inputTextField installAboveKeyboardInView:self.view];
    NSNotificationCenter *kbCenter = NSNotificationCenter.defaultCenter;
    [kbCenter addObserver:self selector:@selector(gameKeyboardFrameChanged:)
                     name:UIKeyboardWillChangeFrameNotification object:nil];
    [kbCenter addObserver:self selector:@selector(gameKeyboardFrameChanged:)
                     name:UIKeyboardWillHideNotification object:nil];

    [self performSelector:@selector(initCategory_LogView)];

    // [self setPreferredFramesPerSecond:1000];
    [self updateJetsamControl];
    [self updatePreferenceChanges];
    [self loadCustomControls];

    if (UIApplication.sharedApplication.connectedScenes.count > 1 &&
      getPrefBool(@"video.fullscreen_airplay")) {
        [self switchToExternalDisplay];
    }

    [self launchMinecraftWhenLandscape];
}

- (void)armChatKeyboard {
    self.chatKeyboardArmed = YES;
    self.chatKeyboardArmTime = NSDate.timeIntervalSinceReferenceDate;
    [self applyKeyboardInsetAnimated:YES];
}

- (void)disarmChatKeyboard {
    self.chatKeyboardArmed = NO;
    [self applyKeyboardInsetAnimated:YES];
}

// The slide-up exists for chat only: its input sits at the bottom edge, so
// sliding the full-size surface up puts chat/suggestions/hotbar above the
// keyboard. Everywhere else (creative search at the top, signs, books) the
// old behaviour stays: the keyboard covers the game and nothing moves.
// How the launcher knows: SDL_SetTextInputArea reports where the focused
// edit box is (bottom edge = chat), and the Chat touch button / slash arm
// it for paths that never report an area (older versions, manual keyboard).
- (BOOL)keyboardShouldSlideForChat {
    if (self.textAreaKnown) return self.textAreaIsChat;
    return self.chatKeyboardArmed &&
        NSDate.timeIntervalSinceReferenceDate - self.chatKeyboardArmTime < 60.0;
}

- (void)applyKeyboardInsetAnimated:(BOOL)animated {
    CGFloat inset = [self keyboardShouldSlideForChat] ? self.keyboardRawInsetHeight : 0;
    if (fabs(inset - self.keyboardInsetHeight) < 1.0) return;
    self.keyboardInsetHeight = inset;
    NSLog(@"[Surface] keyboard inset %.0f (raw %.0f, chat=%d areaKnown=%d areaChat=%d armed=%d)",
          inset, self.keyboardRawInsetHeight, [self keyboardShouldSlideForChat],
          self.textAreaKnown, self.textAreaIsChat, self.chatKeyboardArmed);
    // No resolution update: the game keeps its full window size, only
    // the surface origin moves, so nothing re-renders squashed.
    void (^apply)(void) = ^{
        [self layoutGameSurfaceViews];
        [self positionVirtualMouse];
    };
    if (animated) [UIView animateWithDuration:0.25 animations:apply];
    else apply();
}

- (void)setTextAreaKnown:(BOOL)known isChat:(BOOL)isChat {
    if (self.textAreaKnown == known && self.textAreaIsChat == isChat) return;
    self.textAreaKnown = known;
    self.textAreaIsChat = isChat;
    NSLog(@"[Surface] text input area known=%d chat=%d", known, isChat);
    [self applyKeyboardInsetAnimated:YES];
}

- (void)gameKeyboardFrameChanged:(NSNotification *)note {
    if (!self.view.window) return;
    CGFloat inset = 0;
    if (![note.name isEqual:UIKeyboardWillHideNotification]) {
        CGRect end = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
        CGRect local = [self.view convertRect:end fromCoordinateSpace:self.view.window.screen.coordinateSpace];
        CGRect overlap = CGRectIntersection(self.view.bounds, local);
        // Only a docked keyboard (touching the bottom edge) can slide the
        // game up; a floating keyboard leaves it alone. +52 keeps the
        // chat clear of the text box that sits above the keyboard.
        if (!CGRectIsEmpty(overlap) &&
            CGRectGetMaxY(overlap) >= CGRectGetMaxY(self.view.bounds) - 1.0) {
            inset = CGRectGetHeight(overlap) + 52.0;
        }
    }
    self.keyboardRawInsetHeight = inset;
    if (inset <= 0) {
        // Keyboard closed: everything returns, chat intent expires.
        self.chatKeyboardArmed = NO;
    }
    [self applyKeyboardInsetAnimated:YES];
}

// Returning from a modal (Settings, Custom Controls) must land on the
// full-screen game. Test build 104 only animated the swipe-menu scale
// back to 1 before presenting Settings, and the friend's iPad mini
// still came back to the shrunk game with the menu beside it, so do
// not trust that animation: if the menu scale or the menu itself is
// still hanging around when this view (re)appears, reset both
// synchronously and reframe. No-op at launch and whenever the menu is
// already closed at full size; the swipe menu itself never triggers
// appearance callbacks.
- (void)restoreFullScreenGameSurfaceIfNeeded {
    if (!self.rootView || !self.menuView) return;
    // Settings now opens as a panel in the side-menu area with the
    // game intentionally shrunk beside it. Alerts/pickers presented
    // from that panel still trigger appearance callbacks here, and
    // they must not unshrink the game or hide the menu under the
    // panel. Closing the panel returns to the menu; closing the
    // menu returns to full-screen.
    if (self.settingsPanelController != nil) return;
    BOOL scaled = fabs(self.rootView.transform.a - 1.0) > 0.01 ||
                  fabs(self.rootView.transform.d - 1.0) > 0.01;
    if (!scaled && self.menuView.hidden) return;
    NSLog(@"[Surface] restoring full-screen game (scale=%.2f menuHidden=%d)",
          self.rootView.transform.a, self.menuView.hidden);
    [self.rootView.layer removeAllAnimations];
    [self.menuView.layer removeAllAnimations];
    self.rootView.transform = CGAffineTransformIdentity;
    self.menuView.hidden = YES;
    [self layoutGameSurfaceViews];
    self.rootView.center = CGPointMake(self.rootView.bounds.size.width / 2,
                                       self.rootView.bounds.size.height / 2);
    if (self.surfaceView) {
        [self updateSavedResolution];
    }
    [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    [self setNeedsUpdateOfScreenEdgesDeferringSystemGestures];
    [self setNeedsStatusBarAppearanceUpdate];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Start of the dismissal transition: restore now so the game is
    // already full-size while Settings slides away, not after it.
    [self restoreFullScreenGameSurfaceIfNeeded];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // Catch anything that re-shrank the game during the transition.
    [self restoreFullScreenGameSurfaceIfNeeded];
    // Game surface is on screen: the launcher's loading overlay (shown
    // by LauncherNavigationController) listens for this and fades out.
    [NSNotificationCenter.defaultCenter
        postNotificationName:@"AmethystGameSurfaceReadyNotification" object:self];
    self.gameViewVisible = YES;
    [self gameDisplayEnvironmentChanged:nil];
    [self setNeedsUpdateOfPrefersPointerLocked];
    // The view is in its window now, so the landscape geometry request
    // can actually reach the scene (it may have had no window in
    // viewDidLoad).
    if (!self.minecraftLaunched &&
        self.view.bounds.size.width < self.view.bounds.size.height &&
        !self.isMacCatalystApp && realUIIdiom != UIUserInterfaceIdiomTV) {
        [self requestLandscapeGeometry];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    self.gameViewVisible = NO;
    [self gameDisplayEnvironmentChanged:nil];
    [super viewWillDisappear:animated];
}

- (void)gameDisplayEnvironmentChanged:(NSNotification *)notification {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self gameDisplayEnvironmentChanged:notification]; });
        return;
    }
    if ([notification.name isEqualToString:UIApplicationWillResignActiveNotification]) self.gameAppActive = NO;
    if ([notification.name isEqualToString:UIApplicationDidBecomeActiveNotification]) self.gameAppActive = YES;
    UIScreen *screen = self.surfaceView.window.screen ?: self.viewIfLoaded.window.screen;
    CADisplayLink *link = self.gameDisplayLink;
    if (!link) return;
    link.paused = !self.gameViewVisible || !self.gameAppActive || !screen;
    if (link.paused) return;

    NSProcessInfo *info = NSProcessInfo.processInfo;
    int setting = getPrefBool(@"video.max_framerate") ? AMGameRefresh120 : AMGameRefresh60;
    int target = AMGameRefreshRate(setting, (int)screen.maximumFramesPerSecond,
        info.lowPowerModeEnabled, (int)info.thermalState);
    // Frame pacing: stable pins the display link to the target (FIFO-style);
    // low_latency lets it float below the target (mailbox-style) so a missed
    // frame does not force a full extra vsync wait.
    BOOL lowLatency = [getPrefObject(@"video.frame_pacing") isEqualToString:@"low_latency"];
    if (@available(iOS 15.0, tvOS 15.0, *)) {
        CAFrameRateRange range = link.preferredFrameRateRange;
        float rangeMin = lowLatency ? MIN(30, target) : target;
        if (range.minimum != rangeMin || range.maximum != target || range.preferred != target) {
            link.preferredFrameRateRange = CAFrameRateRangeMake(rangeMin, target, target);
            NSLog(@"[FPS] frame pacing=%@ target=%dHz vsync=%@ swapInterval=%d",
                  lowLatency ? @"low_latency" : @"stable", target,
                  getPrefBool(@"video.vsync") ? @"on" : @"off",
                  ame_swap_interval(getPrefBool(@"video.vsync")));
        }
    } else if (link.preferredFramesPerSecond != target) {
        link.preferredFramesPerSecond = target;
    }
}

- (void)dealloc {
    [self.gameDisplayLink invalidate];
}

// Dynamic resolution feedback from display-link cadence (plus thermal
// pressure as a slow-frame signal). Default off; see FPSImprovements.h for
// the hysteresis/cooldown/clamp policy.
- (void)fpsDisplayTick {
    if (!getPrefBool(@"video.dynamic_resolution")) return;
    NSTimeInterval now = self.gameDisplayLink.timestamp;
    NSTimeInterval last = self.lastDisplayTimestamp;
    self.lastDisplayTimestamp = now;
    if (last <= 0 || now <= last) return;
    double frameMs = (now - last) * 1000.0;
    int target = (int)getPrefInt(@"video.dynamic_resolution_target");
    if (target <= 0) target = 60;
    if (NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious) {
        frameMs = MAX(frameMs, (1000.0 / target) * 1.3);
    }
    ame_dynres_t state = self.dynRes;
    float changed = ame_dynres_update(&state, frameMs, target, now);
    self.dynRes = state;
    if (changed > 0) {
        NSLog(@"[FPS] dynamic resolution scale=%.0f%% of ceiling (target %d fps, frame %.1fms)",
              changed * 100, target, frameMs);
        [self updateSavedResolution];
    }
}

- (void)updateAudioSettings {
    NSError *sessionError = nil;
    AVAudioSessionCategory category;
    AVAudioSessionCategoryOptions options = 0;
    if(getPrefBool(@"video.allow_microphone")) {
        category = AVAudioSessionCategoryPlayAndRecord;
        options |= AVAudioSessionCategoryOptionAllowAirPlay | AVAudioSessionCategoryOptionAllowBluetoothA2DP | AVAudioSessionCategoryOptionDefaultToSpeaker;
    } else if(getPrefBool(@"video.silence_with_switch")) {
        category = AVAudioSessionCategorySoloAmbient;
    } else {
        category = AVAudioSessionCategoryPlayback;
    }
    if(!getPrefBool(@"video.silence_other_audio")) {
        options |= AVAudioSessionCategoryOptionMixWithOthers;
    }
    AVAudioSession *session = AVAudioSession.sharedInstance;
    [session setCategory:category withOptions:options error:&sessionError];
    [session setActive:YES error:&sessionError];
}

- (void)updateJetsamControl {
    if (!getEntitlementValue(@"com.apple.private.memorystatus")) {
        return;
    }
    // More 1024MB is necessary for other memory regions (native, Java GC, etc.)
    int limit = getPrefInt(@"java.allocated_memory") + 1024;
    if (memorystatus_control(MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT, getpid(), limit, NULL, 0) == -1) {
        NSLog(@"Failed to set Jetsam task limit: error: %s", strerror(errno));
    } else {
        NSLog(@"Successfully set Jetsam task limit");
    }
}

// developerHUDProperties was only set once in updatePreferenceChanges,
// before the Metal layer had a device/drawable; on the friend's iPad it
// never appeared while the toggle was on (no HUD line in the log at all).
// Re-apply it whenever the surface geometry is (re)written, like the
// Vulkan drawable path already does, and log the state once so a log
// proves whether the HUD was requested and on what layer.
- (void)applyPerformanceHUD {
    if (!self.surfaceView) return;
    BOOL enabled = getPrefBool(@"video.performance_hud");
    // Keep the app-wide enablement in step with the setting, so a
    // toggle in the in-game settings panel also decides the next
    // launch, and load the HUD library if it was just turned on.
    AMHudSyncDefaults(enabled);
    if (enabled) {
        dlopen("/usr/lib/libMTLHud.dylib", RTLD_NOW | RTLD_GLOBAL);
    }
    if (@available(iOS 16, tvOS 16, *)) {
        if (!enabled) {
            // Off means off everywhere: every CAMetalLayer in every
            // window gets mode=disabled, including the SDL window's
            // layer and the host surface layer that the Vulkan path
            // below used to skip. The Vulkan drawable is covered by
            // the walk when it is in the hierarchy, and by
            // AMUpdateVulkanSurfaceGeometry when it is not yet.
            if (AMUsesVulkanSurfaceGeometry()) {
                AMUpdateVulkanSurfaceGeometry(self.surfaceView);
            }
            AMHudDisableAllMetalLayers();
            if (!self.perfHUDLogged) {
                self.perfHUDLogged = YES;
                NSLog(@"[Surface] performance HUD disabled on all Metal layers");
            }
            return;
        }
        // On the Vulkan path the presenting CAMetalLayer is the drawable
        // subview VulkanSurface owns, not this view's layer: with the
        // Zink renderer selected the host layer is a plain CALayer (the
        // game still boots on Vulkan from options.txt), so checking only
        // surfaceView.layer logged "not CAMetalLayer" and never applied
        // the HUD where frames are presented. VulkanSurface applies it
        // to its drawable layer, retrying until MoltenVK sets a device.
        if (AMUsesVulkanSurfaceGeometry()) {
            AMUpdateVulkanSurfaceGeometry(self.surfaceView);
            if (!self.perfHUDLogged) {
                self.perfHUDLogged = YES;
                NSLog(@"[Surface] performance HUD enabled=%d on Vulkan drawable layer", enabled);
            }
            return;
        }
        if ([self.surfaceView.layer isKindOfClass:CAMetalLayer.class]) {
            CAMetalLayer *layer = (CAMetalLayer *)self.surfaceView.layer;
            // "main" designates this as the presenting layer whose
            // present interval drives the metrics when several Metal
            // layers exist. MTL_HUD_ENABLED in the dictionary asks
            // for the overlay on this layer even if the app was
            // launched with the setting off and it was just toggled
            // on in game.
            NSDictionary *want = @{@"mode": @"main",
                                   @"MTL_HUD_ENABLED": @"1"};
            if (![layer.developerHUDProperties[@"mode"] isEqualToString:want[@"mode"]])
                layer.developerHUDProperties = want;
            if (!self.perfHUDLogged) {
                self.perfHUDLogged = YES;
                NSLog(@"[Surface] performance HUD enabled=%d layer=%@ device=%@ drawable=%.0fx%.0f contentsScale=%.2f",
                      enabled, NSStringFromClass(layer.class),
                      layer.device ? layer.device.name : @"(nil)",
                      layer.drawableSize.width, layer.drawableSize.height,
                      layer.contentsScale);
            }
        } else if (!self.perfHUDLogged) {
            self.perfHUDLogged = YES;
            NSLog(@"[Surface] performance HUD enabled=%d but layer is %@, not CAMetalLayer",
                  enabled, NSStringFromClass(self.surfaceView.layer.class));
        }
    }
}

- (void)updatePreferenceChanges {
    // Update UITextField auto correction
    if (getPrefBool(@"debug.debug_auto_correction")) {
        self.inputTextField.autocorrectionType = UITextAutocorrectionTypeDefault;
    } else {
        self.inputTextField.autocorrectionType = UITextAutocorrectionTypeNo;
    }

    BOOL gyroEnabled = getPrefBool(@"control.gyroscope_enable");
    BOOL gyroInvertX = getPrefBool(@"control.gyroscope_invert_x_axis");
    int gyroSensitivity = getPrefInt(@"control.gyroscope_sensitivity");
    [GyroInput updateSensitivity:gyroEnabled?gyroSensitivity:0 invertXAxis:gyroInvertX];

    self.mouseSpeed = getPrefFloat(@"control.mouse_speed") / 100.0;

    virtualMouseEnabled = getPrefBool(@"control.virtmouse_enable");
    self.mousePointerView.hidden = directTouch || isGrabbing || !virtualMouseEnabled;

    // Update virtual mouse appearance (shape, color, custom image, scale)
    virtualMouseFrame.size = [VirtualMouseCursor currentCursorSize];
    self.mousePointerView.bounds = (CGRect){CGPointZero, virtualMouseFrame.size};
    [self positionVirtualMouse];
    [VirtualMouseCursor applyCurrentCursorToImageView:self.mousePointerView];

    self.shouldHideControlsFromRecording = getPrefFloat(@"control.recording_hide");
    [self.ctrlView hideViewFromCapture:self.shouldHideControlsFromRecording];
    self.ctrlView.frame = getSafeArea(self.view.frame);

    if (directTouch) {
        if (!getPrefBool(@"control.touch_shortcuts")) [self releaseControlButtons];
        self.ctrlView.alpha = getPrefBool(@"control.touch_shortcuts") ? 1 : 0;
    }

    // Update gestures state
    self.slideableHotbar = getPrefBool(@"control.slideable_hotbar");
    self.enableMouseGestures = getPrefBool(@"control.gesture_mouse");
    self.enableHotbarGestures = getPrefBool(@"control.gesture_hotbar");
    self.shouldTriggerHaptic = !getPrefBool(@"control.disable_haptics");

    self.scrollPanGesture.enabled = !directTouch && self.enableMouseGestures;
    self.doubleTapGesture.enabled = !directTouch && self.enableHotbarGestures;
    self.longPressGesture.minimumPressDuration = getPrefFloat(@"control.press_duration") / 1000.0;

    // Update audio settings
    [self updateAudioSettings];
    // Update resolution
    [self updateSavedResolution];
    // Update performance HUD visibility
    self.perfHUDLogged = NO;
    [self applyPerformanceHUD];
    // Update pointer lock state
    [self setNeedsUpdateOfPrefersPointerLocked];
}

- (void)updateSavedResolution {
    // After a landscape launch, a portrait bounds pass is rotation
    // animation noise: reseeding from it rewrites the drawableSize
    // and the SDL screen size to portrait (build #85 squashed GUI).
    CGSize bounds = self.view.bounds.size;
    if (self.minecraftLaunched && bounds.width > 0 &&
        bounds.width < bounds.height &&
        !self.isMacCatalystApp && realUIIdiom != UIUserInterfaceIdiomTV) {
        NSLog(@"[Surface] ignoring portrait resolution update %.0fx%.0f after landscape launch",
              bounds.width, bounds.height);
        return;
    }
    [self gameDisplayEnvironmentChanged:nil];
    for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes.allObjects) {
        self.screenScale = scene.screen.scale;
        if (scene.session.role != UIWindowSceneSessionRoleApplication) {
            break;
        }
    }

    if (self.surfaceView.superview != nil) {
        // Never trust the superview's frame: it can still be the portrait
        // frame from viewDidLoad after the bounds have rotated.
        [self layoutGameSurfaceViews];
        if (AMUsesVulkanSurfaceGeometry()) {
            // Full-size surface, slid up while the keyboard is up; the
            // Vulkan drawable is a subview and moves with its host.
            CGRect hostBounds = self.surfaceView.superview.bounds;
            hostBounds.origin.y = -self.keyboardInsetHeight;
            self.surfaceView.frame = hostBounds;
        }
    }

    resolutionScale = getPrefFloat(@"video.resolution") / 100.0;
    if (getPrefBool(@"video.dynamic_resolution")) {
        // manual slider is the ceiling; dynamic scale only goes below it
        resolutionScale *= self.dynRes.scale > 0 ? self.dynRes.scale : 1.0;
    }
    if (AMUsesVulkanSurfaceGeometry()) {
        // Keep the touch bridge in window points. Only VulkanSurface writes
        // the Metal layer while the SDL MoltenVK path is active.
        self.screenScale = self.surfaceView.window.screen.scale ?: UIScreen.mainScreen.scale;
        physicalWidth = round(self.surfaceView.bounds.size.width * self.screenScale);
        physicalHeight = round(self.surfaceView.bounds.size.height * self.screenScale);
        AMUpdateVulkanSurfaceGeometry(self.surfaceView);
        [self applyPerformanceHUD];
        return;
    }
    // ANGLE sizes its drawable from bounds * contentsScale and ignores drawableSize, MoltenVK compares the two
    ame_renderer_t renderer = ame_renderer_from_name(getenv("AME_RENDERER"));
    BOOL vulkanNative = ame_renderer_is_vulkan_native(renderer) || AMVulkanNativeActive();
    BOOL scaledByLayer = ame_renderer_uses_angle(renderer) || vulkanNative;
    self.surfaceView.layer.contentsScale = scaledByLayer ? self.screenScale * resolutionScale : self.screenScale;

    physicalWidth = roundf(self.surfaceView.frame.size.width * self.screenScale);
    physicalHeight = roundf(self.surfaceView.frame.size.height * self.screenScale);

    // Minecraft's internal render resolution.
    windowWidth = roundf(physicalWidth * resolutionScale);
    windowHeight = roundf(physicalHeight * resolutionScale);

    // Resolution should not be odd.
    if ((windowWidth % 2) != 0) {
        --windowWidth;
    }
    if ((windowHeight % 2) != 0) {
        --windowHeight;
    }

    if (vulkanNative) {
        // must match what MoltenVK derives from the layer, see ame_vk_drawable_extent
        uint32_t w, h;
        ame_vk_drawable_extent(self.surfaceView.bounds.size.width, self.surfaceView.bounds.size.height,
                               self.surfaceView.layer.contentsScale, &w, &h);
        windowWidth = w;
        windowHeight = h;
    }

    // the Vulkan driver owns drawableSize for Kosmic Krisp, only MoltenVK and ANGLE get it from here
    if ([self.surfaceView.layer isKindOfClass:CAMetalLayer.class] && !ame_vulkan_driver_sizes_layer(renderer)) {
        ((CAMetalLayer *)self.surfaceView.layer).drawableSize =
            CGSizeMake(MAX(windowWidth, 1), MAX(windowHeight, 1));
    }

    AmethystSDL3ApplyResolutionScale();
    [self applyPerformanceHUD];

    // Tell Minecraft/MobileGL about the internal render resolution.
    CallbackBridge_nativeSendScreenSize(windowWidth, windowHeight);
}

- (void)updateControlHiddenState:(BOOL)hide {
    BOOL playing = directTouch ? !directGUI : isGrabbing;
    for (UIView *view in self.ctrlView.subviews) {
        ControlButton *button = (ControlButton *)view;
        if (!button.canBeHidden) continue;
        BOOL hidden = hide || !(
            (playing && [button.properties[@"displayInGame"] boolValue]) ||
            (!playing && [button.properties[@"displayInMenu"] boolValue]));
        if (!hidden && ![button isKindOfClass:ControlSubButton.class]) {
            button.hidden = hidden;
            if ([button isKindOfClass:ControlDrawer.class]) {
                [(ControlDrawer *)button restoreButtonVisibility];
            }
        } else if (hidden) {
            button.hidden = hidden;
        }
    }
}

- (void)updateGrabState {
    // Update cursor position
    if (isGrabbing == JNI_TRUE) {
        CGPoint pos = [self cursorPosForSurfacePoint:lastVirtualMousePoint];
        CallbackBridge_nativeSendCursorPos(ACTION_DOWN, pos.x, pos.y);
        virtualMouseFrame.origin.x = self.view.frame.size.width / 2;
        virtualMouseFrame.origin.y = self.view.frame.size.height / 2;
        [self positionVirtualMouse];
    }
    self.scrollPanGesture.enabled = !directTouch && !isGrabbing;
    self.mousePointerView.hidden = directTouch || isGrabbing || !virtualMouseEnabled;
    [self setNeedsUpdateOfPrefersPointerLocked];

    // Update buttons visibility
    [self updateControlHiddenState:directTouch && self.toggleHidden];
}

- (void)launchMinecraft {
    if (self.minecraftLaunched) return;
    self.minecraftLaunched = YES;
    CGSize drawable = CGSizeZero;
    if ([self.surfaceView.layer isKindOfClass:CAMetalLayer.class]) {
        drawable = ((CAMetalLayer *)self.surfaceView.layer).drawableSize;
    }
    NSLog(@"[Surface] launching Minecraft with window %dx%d bounds %.0fx%.0f surface %.0fx%.0f drawable %.0fx%.0f",
          windowWidth, windowHeight,
          self.view.bounds.size.width, self.view.bounds.size.height,
          self.surfaceView.frame.size.width, self.surfaceView.frame.size.height,
          drawable.width, drawable.height);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int minVersion = [self.metadata[@"javaVersion"][@"majorVersion"] intValue];
        if (minVersion == 0) {
            minVersion = [self.metadata[@"javaVersion"][@"version"] intValue];
        }
        [PLProfiles beginPlaytimeSessionForSelectedProfile];
        launchJVM(
            BaseAuthenticator.current.authData[@"username"],
            self.metadata,
            windowWidth, windowHeight,
            minVersion
        );
        [PLProfiles endPlaytimeSession];
    });
}

- (BOOL)usesTouchShortcuts {
    return directTouch;
}

- (NSString *)currentControlFile {
    if (!directTouch) return [PLProfiles resolveKeyForCurrentProfile:@"defaultTouchCtrl"];
    NSString *name = getPrefObject(@"control.touch_layout");
    NSString *folder = [@(getenv("AME_HOME")) stringByAppendingPathComponent:@"controlmap"];
    if (!name.length || ![NSFileManager.defaultManager fileExistsAtPath:[folder stringByAppendingPathComponent:name]]) {
        return @"TouchController.json";
    }
    return name;
}

- (void)releaseControlButtons {
    for (ControlButton *button in heldControls.allObjects) {
        [self executebtn:button withAction:AMShortcutCancel];
        if (button.isToggleOn) {
            button.isToggleOn = NO;
            button.backgroundColor = button.savedBackgroundColor;
        }
    }
    self.swipingButton = nil;
}

- (void)loadCustomControls {
    [self releaseControlButtons];
    self.ctrlView.alpha = (!directTouch || getPrefBool(@"control.touch_shortcuts")) ? 1 : 0;
    self.edgeGesture.enabled = YES;
    [self.swipeableButtons removeAllObjects];
    [self.ctrlView loadControlFile:self.currentControlFile];

    ControlButton *menuButton;
    for (ControlButton *button in self.ctrlView.subviews) {
        // Only an actual button hit consumes the touch. Blank space passes through ControlLayout.
        if (directTouch) button.properties[@"passThruEnabled"] = @NO;
        BOOL isSwipeable = [button.properties[@"isSwipeable"] boolValue];

        button.canBeHidden = YES;
        BOOL isMenuButton = NO;
        for (int i = 0; i < 4; i++) {
            int keycodeInt = [button.properties[@"keycodes"][i] intValue];
            button.canBeHidden &= keycodeInt != SPECIALBTN_TOGGLECTRL && keycodeInt != SPECIALBTN_VIRTUALMOUSE;
            if (keycodeInt == SPECIALBTN_MENU) {
                menuButton = button;
            }
        }

        [button addTarget:self action:@selector(executebtn_down:) forControlEvents:UIControlEventTouchDown];
        [button addTarget:self action:@selector(executebtn_up_inside:) forControlEvents:UIControlEventTouchUpInside];
        [button addTarget:self action:@selector(executebtn_up_outside:) forControlEvents:UIControlEventTouchUpOutside];
        if (directTouch && !isSwipeable) {
            [button addTarget:self action:@selector(cancelShortcut:) forControlEvents:UIControlEventTouchCancel];
        }

        if (isSwipeable) {
            UIPanGestureRecognizer *panRecognizerButton = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(executebtn_swipe:)];
            panRecognizerButton.delegate = self;
            [button addGestureRecognizer:panRecognizerButton];
            [self.swipeableButtons addObject:button];
        }
    }

    [self updateControlHiddenState:self.toggleHidden];

    if (menuButton) {
        NSMutableArray *items = [NSMutableArray new];
        for (int i = 0; i < self.menuArray.count; i++) {
            UIAction *item = [UIAction actionWithTitle:localize(self.menuArray[i], nil) image:nil identifier:nil
                handler:^(id action) {[self didSelectMenuItem:i];}];
            [items addObject:item];
        }
        menuButton.menu = [UIMenu menuWithTitle:@"" image:nil identifier:nil
            options:UIMenuOptionsDisplayInline children:items];
        menuButton.showsMenuAsPrimaryAction = YES;
        self.edgeGesture.enabled = directTouch;
    }
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator
{
    [self cancelDirectTouches];
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext>  _Nonnull context) {
        self.rootView.bounds = CGRectMake(0, 0, size.width + 30.0, size.height);

        CGRect frame = self.view.frame;
        frame.size = size;
        self.touchView.frame = frame;
        [self viewWillTransitionToSize_Navigation:frame];

        // Update custom controls button position
        self.ctrlView.frame = getSafeArea(self.view.frame);
        [self.ctrlView.subviews makeObjectsPerformSelector:@selector(update)];

        // Update game resolution
        [self updateSavedResolution];
        [GyroInput updateOrientation];
    } completion:^(id<UIViewControllerTransitionCoordinatorContext>  _Nonnull context) {
        virtualMouseFrame = CGRectMake(self.mousePointerView.center.x - self.mousePointerView.bounds.size.width / 2, self.mousePointerView.center.y - self.mousePointerView.bounds.size.height / 2, self.mousePointerView.bounds.size.width, self.mousePointerView.bounds.size.height);
        // Rotation finished: the bounds are final now. Always re-seed
        // the surface frame, drawableSize and SDL screen size from
        // them, even if the game already launched -- a layout pass
        // mid-animation can leave portrait geometry behind (build #85:
        // landscape launch, portrait 1320x2868 drawable, squashed GUI
        // and controls), and this is the last word on geometry.
        if (size.width >= size.height) {
            [self layoutGameSurfaceViews];
            [self updateSavedResolution];
            if (!self.minecraftLaunched) {
                [self launchMinecraft];
            }
        }
    }];
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
}

#pragma mark - Input: send touch utilities

- (BOOL)isTouchInactive:(UITouch *)touch {
    return touch == nil || touch.phase == UITouchPhaseEnded || touch.phase == UITouchPhaseCancelled;
}

// The cursor layer translates centered shapes by half their size. Setting
// the view's frame with that transform active would move the hotspot.
- (void)positionVirtualMouse {
    // virtualMouseFrame is in game coordinates; the surface (and so the
    // picture) slides up by keyboardInsetHeight while typing.
    self.mousePointerView.center = CGPointMake(CGRectGetMidX(virtualMouseFrame),
                                               CGRectGetMidY(virtualMouseFrame) - self.keyboardInsetHeight);
}

// Touch points arrive in rootView (screen) coordinates; the game picture
// is slid up by keyboardInsetHeight while the keyboard is up, so shift
// back into game coordinates before sending or hit-testing the hotbar.
- (CGPoint)gamePointFromRootPoint:(CGPoint)point {
    point.y += self.keyboardInsetHeight;
    return point;
}

// Absolute cursor positions go out as a fraction of the surface times the
// game window size, never as points * screenScale * resolutionScale.
// The bridge divides by windowWidth/windowHeight to recover the fraction,
// so the old form only landed right while windowWidth exactly matched
// bounds * screenScale * resolutionScale. On the friend's iPad dynamic
// resolution kept shrinking resolutionScale (log: 90% -> 50%) while the
// reported window size lagged, so the game cursor drifted toward the
// top-left of the visual cursor (Singleplayer highlighted, arrow at the
// bottom right). A fraction cannot drift that way.
- (CGPoint)cursorPosForSurfacePoint:(CGPoint)point {
    CGSize size = self.surfaceView.bounds.size;
    if (size.width > 0 && size.height > 0 && windowWidth > 0 && windowHeight > 0) {
        return CGPointMake(clamp(point.x / size.width, 0, 1) * windowWidth,
                           clamp(point.y / size.height, 0, 1) * windowHeight);
    }
    CGFloat scale = self.screenScale * (resolutionScale > 0 ? resolutionScale : 1.0);
    return CGPointMake(point.x * scale, point.y * scale);
}

// Hotbar hit-testing takes the same fraction-of-surface position as the
// cursor (fraction * game window size), never points * screenScale. The
// old form fed physical pixels into a bar sized with resolutionScale,
// which on the friend's iPad (Vulkan window fixed at the profile
// resolution while dynamic resolution shrank resolutionScale 90% -> 50%)
// made the bar wider than the one on screen, so tapping the sword
// selected a different slot. A fraction cannot drift that way.
- (int)hotbarSlotForSurfacePoint:(CGPoint)point {
    if (!self.enableHotbarGestures) return -1;
    CGPoint pos = [self cursorPosForSurfacePoint:point];
    return callback_SurfaceViewController_touchHotbar(pos.x, pos.y);
}

- (void)sendTouchPoint:(CGPoint)location withEvent:(int)event
{
    CGFloat screenScale = self.screenScale;
    if (!isGrabbing) {
        if (virtualMouseEnabled) {
            if (event == ACTION_MOVE) {
                virtualMouseFrame.origin.x += (location.x - lastVirtualMousePoint.x) * self.mouseSpeed;
                virtualMouseFrame.origin.y += (location.y - lastVirtualMousePoint.y) * self.mouseSpeed;
            } else if (event == ACTION_MOVE_MOTION) {
                event = ACTION_MOVE;
                virtualMouseFrame.origin.x += location.x * self.mouseSpeed;
                virtualMouseFrame.origin.y += location.y * self.mouseSpeed;
            }
            virtualMouseFrame.origin.x = clamp(virtualMouseFrame.origin.x, 0, self.surfaceView.frame.size.width);
            virtualMouseFrame.origin.y = clamp(virtualMouseFrame.origin.y, 0, self.surfaceView.frame.size.height);
            lastVirtualMousePoint = location;
            [self positionVirtualMouse];
            CGPoint pos = [self cursorPosForSurfacePoint:virtualMouseFrame.origin];
            CallbackBridge_nativeSendCursorPos(event, pos.x, pos.y);
            return;
        }
        lastVirtualMousePoint = location;
        CGPoint pos = [self cursorPosForSurfacePoint:location];
        CallbackBridge_nativeSendCursorPos(event, pos.x, pos.y);
        return;
    }
    CallbackBridge_nativeSendCursorPos(event, location.x * screenScale, location.y * screenScale);
}

#pragma mark - Input: on-surface functions

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (void)keyboardGesture:(UIGestureRecognizer*)gestureRecognizer {
    if (!gestureRecognizer || gestureRecognizer.state == UIGestureRecognizerStateBegan) {
        if (self.inputTextField.isFirstResponder) {
            [self.inputTextField resignFirstResponder];
            self.inputTextField.alpha = 1.0f;
        } else {
            [self.inputTextField becomeFirstResponder];
            // Insert an undeletable space
            self.inputTextField.text = @" ";
        }
    }
}

- (void)sendTouchEvent:(UITouch *)touchEvent withUIEvent:(UIEvent *)uievent withEvent:(int)event
{
    CGPoint locationInView = [self gamePointFromRootPoint:[touchEvent locationInView:self.rootView]];

    //if (touchEvent.view == self.surfaceView) {
        switch (event) {
            case ACTION_DOWN:
                self.clickRange = CGRectMake(locationInView.x - 2, locationInView.y - 2, 5, 5);
                self.shouldTriggerClick = YES;
                break;

            case ACTION_MOVE:
                if (self.shouldTriggerClick && !CGRectContainsPoint(self.clickRange, locationInView)) {
                    self.shouldTriggerClick = NO;
                }
                break;
        }

        if (touchEvent == self.hotbarTouch && self.slideableHotbar && ![self isTouchInactive:self.hotbarTouch]) {
            int slot = [self hotbarSlotForSurfacePoint:locationInView];
            if (slot != -1 && currentHotbarSlot != slot && (event == ACTION_DOWN || currentHotbarSlot != -1)) {
                currentHotbarSlot = slot;
                CallbackBridge_nativeSendKey(slot, 0, 1, 0);
                CallbackBridge_nativeSendKey(slot, 0, 0, 0);
                return;
            } /* else if ((event == ACTION_MOVE || event == ACTION_UP) && slot == -1 && currentHotbarSlot != -1) {
                return;
            } */
            
            if (event == ACTION_DOWN && slot == -1) {
                currentHotbarSlot = -1;
            }
            /*
            if (currentHotbarSlot != -1) {
                return;
            }
            */
            return;
        }

        if (touchEvent == self.primaryTouch) {
            if ([self isTouchInactive:self.primaryTouch]) return; // FIXME: should be? ACTION_UP will never be sent
            if (event == ACTION_MOVE && isGrabbing) {
                event = ACTION_MOVE_MOTION;
                CGPoint prevLocationInView = [self gamePointFromRootPoint:[touchEvent previousLocationInView:self.rootView]];
                locationInView.x -= prevLocationInView.x;
                locationInView.y -= prevLocationInView.y;
            }
            [self sendTouchPoint:locationInView withEvent:event];
        }
    //}
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL handled = NO;

    for (UIPress *press in presses) {
        if (press.key != nil && [KeyboardInput sendKeyEvent:press.key down:YES textFieldActive:self.inputTextField.isFirstResponder]) {
            handled = YES;
        }
    }
    

    if (!handled) {
        [super pressesBegan:presses withEvent:event];
    }
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL handled = NO;

    for (UIPress *press in presses) {
        if (press.key != nil && [KeyboardInput sendKeyEvent:press.key down:NO textFieldActive:self.inputTextField.isFirstResponder]) {
            handled = YES;
        }
    }
    

    if (!handled) {
        [super pressesEnded:presses withEvent:event];
    }
}

- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    // a cancelled press never gets a pressesEnded, release the key or it stays down
    BOOL handled = NO;

    for (UIPress *press in presses) {
        if (press.key != nil && [KeyboardInput sendKeyEvent:press.key down:NO textFieldActive:self.inputTextField.isFirstResponder]) {
            handled = YES;
        }
    }

    if (!handled) {
        [super pressesCancelled:presses withEvent:event];
    }
}

- (BOOL)prefersPointerLocked {
    return isGrabbing && GCMouse.mice.count > 0;
}

- (void)registerMouseCallbacks:(GCMouse *)mouse {
    NSLog(@"Input: Got mouse %@", mouse);
    mouse.mouseInput.mouseMovedHandler = ^(GCMouseInput * _Nonnull mouse, float deltaX, float deltaY) {
        if (!isGrabbing || !self.view.window.windowScene.pointerLockState.locked) {
            return;
        }
        [self sendTouchPoint:CGPointMake(deltaX, -deltaY) withEvent:ACTION_MOVE_MOTION];
    };

    mouse.mouseInput.leftButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
        CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_LEFT, pressed, 0);
    };
    mouse.mouseInput.middleButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
        CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_MIDDLE, pressed, 0);
    };
    mouse.mouseInput.rightButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
        CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_RIGHT, pressed, 0);
    };
    // GLFW can handle up to 8 mouse buttons, the first 3 buttons are reserved for left,middle,right
    for (int i = 0; i < MIN(mouse.mouseInput.auxiliaryButtons.count, 5); i++) {
        mouse.mouseInput.auxiliaryButtons[i].pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
            CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_4 + i, pressed, 0);
        };
    }

    // Physical wheel: send each axis on its own. The old MC-121772
    // workaround sent (value, value) / (-value, -value), so a vertical
    // notch arrived as both x and y; SDL-era Minecraft (26.2+) counts
    // both and the hotbar skipped a slot. GCMouse values are also
    // fractional and speed-scaled: a small scroll rounded to nothing
    // downstream and a normal one could round to two slots. Accumulate
    // the raw delta and emit whole notches only, carrying the remainder
    // so small scrolls still add up. yAxis is positive scrolling up,
    // which is a positive GLFW/SDL yoffset (previous hotbar slot), so
    // no sign flip: iOS was reporting it reversed through the old code.
    mouse.mouseInput.scroll.xAxis.valueChangedHandler = ^(GCControllerAxisInput * _Nonnull axis, float value) {
        static float pendingX;
        pendingX += value;
        while (pendingX >= 0.5f) {
            CallbackBridge_nativeSendScroll(1, 0);
            pendingX -= 1;
        }
        while (pendingX <= -0.5f) {
            CallbackBridge_nativeSendScroll(-1, 0);
            pendingX += 1;
        }
        NSLog(@"[Input] mouse scroll x raw=%.3f pending=%.3f", value, pendingX);
    };
    mouse.mouseInput.scroll.yAxis.valueChangedHandler = ^(GCControllerAxisInput * _Nonnull axis, float value) {
        static float pendingY;
        pendingY += value;
        while (pendingY >= 0.5f) {
            CallbackBridge_nativeSendScroll(0, 1);
            pendingY -= 1;
        }
        while (pendingY <= -0.5f) {
            CallbackBridge_nativeSendScroll(0, -1);
            pendingY += 1;
        }
        NSLog(@"[Input] mouse scroll y raw=%.3f pending=%.3f", value, pendingY);
    };

    if (getPrefBool(@"control.hardware_hide")) {
        self.ctrlView.hidden = YES;
    }
}

- (void)surfaceOnClick:(UITapGestureRecognizer *)sender {
    if (sender.state == UIGestureRecognizerStateBegan || sender.state == UIGestureRecognizerStateEnded){
        if(self.shouldTriggerHaptic) {
            [self.lightHaptic impactOccurred];
        }
    }
    
    if (!self.shouldTriggerClick) return;

    if (sender.state == UIGestureRecognizerStateRecognized) {
        if (currentHotbarSlot == -1) {
            if (!self.enableMouseGestures) return;
            CallbackBridge_nativeSendMouseButton(isGrabbing == JNI_TRUE ?
                GLFW_MOUSE_BUTTON_RIGHT : GLFW_MOUSE_BUTTON_LEFT, 1, 0);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 33 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                CallbackBridge_nativeSendMouseButton(isGrabbing == JNI_TRUE ?
                    GLFW_MOUSE_BUTTON_RIGHT : GLFW_MOUSE_BUTTON_LEFT, 0, 0);
            });
        } else {
            CallbackBridge_nativeSendKey(currentHotbarSlot, 0, 1, 0);
            CallbackBridge_nativeSendKey(currentHotbarSlot, 0, 0, 0);
        }
    }
}

- (void)surfaceOnDoubleClick:(UITapGestureRecognizer *)sender {
    if (sender.state == UIGestureRecognizerStateBegan || sender.state == UIGestureRecognizerStateEnded){
        if(self.shouldTriggerHaptic) {
            [self.lightHaptic impactOccurred];
        }
    }
    
    if (sender.state == UIGestureRecognizerStateRecognized && isGrabbing) {
        CGPoint point = [self gamePointFromRootPoint:[sender locationInView:self.rootView]];
        int hotbarSlot = [self hotbarSlotForSurfacePoint:point];
        if (hotbarSlot != -1 && currentHotbarSlot == hotbarSlot) {
            CallbackBridge_nativeSendKey(GLFW_KEY_F, 0, 1, 0);
            CallbackBridge_nativeSendKey(GLFW_KEY_F, 0, 0, 0);
        }
    }
}

// UIKit already applied pointer acceleration. Keep these absolute positions
// separate from finger deltas, mouseSpeed and the controller's relative motion.
- (void)syncSystemPointer:(CGPoint)point event:(int)event {
    if (isGrabbing) return;
    CGRect bounds = self.touchView.bounds;
    CGSize size = self.surfaceView.bounds.size;
    if (CGRectIsEmpty(bounds) || size.width <= 0 || size.height <= 0 ||
        !isfinite(point.x) || !isfinite(point.y)) return;

    // The touch view stays on the device even when the game is on AirPlay.
    CGFloat x = clamp((point.x - bounds.origin.x) / bounds.size.width, 0, 1);
    // The picture is slid up by keyboardInsetHeight while typing.
    CGFloat y = clamp((point.y + self.keyboardInsetHeight - bounds.origin.y) / bounds.size.height, 0, 1);
    virtualMouseFrame.origin = CGPointMake(x * size.width, y * size.height);
    [self positionVirtualMouse];

    // Match the units used by CallbackBridge_nativeSendCursorPos. Vulkan
    // normalizes by its logical size and input scale, other paths by window size.
    RenderSurfaceGeometry geometry;
    if (AmethystSDL3InputActive() && AMReadVulkanGeometry(&geometry)) {
        CGFloat scale = geometry.screenScale * geometry.resolutionScale;
        CallbackBridge_nativeSendCursorPos(event, x * geometry.logicalWidth * scale,
                                           y * geometry.logicalHeight * scale);
    } else if (windowWidth > 0 && windowHeight > 0) {
        CallbackBridge_nativeSendCursorPos(event, x * windowWidth, y * windowHeight);
    }
}

- (void)surfaceOnHover:(UIGestureRecognizer *)sender {
    // A hover can end when a drag begins. Its final location may be invalid.
    if (sender.state == UIGestureRecognizerStateBegan || sender.state == UIGestureRecognizerStateChanged) {
        [self syncSystemPointer:[sender locationInView:self.touchView]
                          event:sender.state == UIGestureRecognizerStateBegan ? ACTION_DOWN : ACTION_MOVE];
    }
}

-(void)surfaceOnLongpress:(UILongPressGestureRecognizer *)sender
{
    if (sender.state == UIGestureRecognizerStateBegan || sender.state == UIGestureRecognizerStateEnded){
        if(self.shouldTriggerHaptic) {
            [self.mediumHaptic impactOccurred];
        }
    }
    
    if (!self.slideableHotbar) {
        CGPoint location = [self gamePointFromRootPoint:[sender locationInView:self.rootView]];
        currentHotbarSlot = [self hotbarSlotForSurfacePoint:location];
    }
    if (sender.state == UIGestureRecognizerStateBegan) {
        self.shouldTriggerClick = NO;
        if (currentHotbarSlot == -1) {

            if (self.enableMouseGestures)
                CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_LEFT, 1, 0);
        } else {
            CallbackBridge_nativeSendKey(GLFW_KEY_Q, 0, 1, 0);
        }
    } else if (sender.state == UIGestureRecognizerStateChanged) {
        // Nothing to do here, already handled in touchesMoved
    } else if (sender.state == UIGestureRecognizerStateCancelled
        || sender.state == UIGestureRecognizerStateFailed
            || sender.state == UIGestureRecognizerStateEnded)
    {
        if (currentHotbarSlot == -1) {
            if (self.enableMouseGestures)
                CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_LEFT, 0, 0);
        } else {
            CallbackBridge_nativeSendKey(GLFW_KEY_Q, 0, 0, 0);
        }
    }
}

- (void)surfaceOnTouchesScroll:(UIPanGestureRecognizer *)sender {
    if (sender.state == UIGestureRecognizerStateBegan || sender.state == UIGestureRecognizerStateEnded){
        if(self.shouldTriggerHaptic) {
            [self.lightHaptic impactOccurred];
        }
    }
    
    if (isGrabbing) return;
    if (sender.state == UIGestureRecognizerStateBegan ||
        sender.state == UIGestureRecognizerStateChanged ||
        sender.state == UIGestureRecognizerStateEnded) {
        CGPoint velocity = [sender velocityInView:self.rootView];
        if (velocity.x != 0.0f || velocity.y != 0.0f) {
            CallbackBridge_nativeSendScroll(velocity.x/self.view.frame.size.width, velocity.y/self.view.frame.size.height);
        }
    }
}

#pragma mark - Input view stuff

-(BOOL)textFieldShouldReturn:(UITextField *)textField {
    CallbackBridge_nativeSendKey(GLFW_KEY_ENTER, 0, 1, 0);
    CallbackBridge_nativeSendKey(GLFW_KEY_ENTER, 0, 0, 0);
    textField.text = @" ";
    return YES;
}

#pragma mark - On-screen button functions

- (void)executebtn:(ControlButton *)sender withAction:(int)action {
    if (!sender) return;
    int held = action == ACTION_DOWN;
    if (held) [heldControls addObject:sender];
    else {
        if (directTouch && ![heldControls containsObject:sender]) return;
        [heldControls removeObject:sender];
    }
    // Release the chord in reverse order so the debug modifier is released last.
    for (int slot = 0; slot < 4; slot++) {
        int i = directTouch && !held ? 3 - slot : slot;
        int keycode = ((NSNumber *)sender.properties[@"keycodes"][i]).intValue;
        // Interrupted shortcuts should release physical keys, never trigger an up-only action.
        if (action == AMShortcutCancel && keycode < 0 && keycode != SPECIALBTN_MOUSEPRI &&
            keycode != SPECIALBTN_MOUSESEC && keycode != SPECIALBTN_MOUSEMID) continue;
        if (keycode < 0) {
            switch (keycode) {
                case SPECIALBTN_KEYBOARD:
                    if (held == 0) {
                        if (self.inputTextField.isFirstResponder) {
                            [self.inputTextField resignFirstResponder];
                            self.inputTextField.alpha = 1.0f;
                        } else {
                            [self.inputTextField becomeFirstResponder];
                            // Insert an undeletable space
                            self.inputTextField.text = @" ";
                        }
                    }
                    break;

                case SPECIALBTN_MOUSEPRI:
                    CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_LEFT, held, 0);
                    break;

                case SPECIALBTN_MOUSESEC:
                    CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_RIGHT, held, 0);
                    break;

                case SPECIALBTN_MOUSEMID:
                    CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_MIDDLE, held, 0);
                    break;

                case SPECIALBTN_TOGGLECTRL:
                    [self executebtn_special_togglebtn:held];
                    break;

                case SPECIALBTN_SCROLLDOWN:
                    if (!held) {
                        CallbackBridge_nativeSendScroll(0.0, 1.0);
                    }
                    break;

                case SPECIALBTN_SCROLLUP:
                    if (!held) {
                        CallbackBridge_nativeSendScroll(0.0, -1.0);
                    }
                    break;

                case SPECIALBTN_VIRTUALMOUSE:
                    if (!isGrabbing && !held) {
                        virtualMouseEnabled = !virtualMouseEnabled;
                        self.mousePointerView.hidden = !virtualMouseEnabled;
                        setPrefBool(@"control.virtmouse_enable", virtualMouseEnabled);
                        [self setNeedsUpdateOfPrefersPointerLocked];
                    }
                    break;

                case SPECIALBTN_MENU:
                    if (!held) {
                        [self actionOpenNavigationMenu];
                    }
                    break;

                default:
                    NSLog(@"Warning: button %@ sent unknown special keycode: %d", sender.titleLabel.text, keycode);
                    break;
            }
        } else if (keycode > 0) {
            if (held && (keycode == GLFW_KEY_T || keycode == GLFW_KEY_SLASH)) {
                [self armChatKeyboard];
            } else if (held && (keycode == GLFW_KEY_E || keycode == GLFW_KEY_ESCAPE)) {
                [self disarmChatKeyboard];
            }
            // there's no key id 0, but we accidentally used -1 as a special key id, so we had to do that
            // if (keycode == 0) { keycode = -1; }
            // at the moment, send unknown keycode does nothing, may even cause performance issue, so ignore it
            CallbackBridge_nativeSendKey(keycode, 0, held, 0);
        }
    }
}

- (void)cancelShortcut:(ControlButton *)sender {
    if (!sender.isToggleOn) [self executebtn:sender withAction:AMShortcutCancel];
}

- (void)executebtn_down:(ControlButton *)sender
{
    if(self.shouldTriggerHaptic) {
        [self.lightHaptic impactOccurred];
    }
    
    if (sender.savedBackgroundColor == nil) {
        [self executebtn:sender withAction:ACTION_DOWN];
    }
    if ([self.swipeableButtons containsObject:sender]) {
        self.swipingButton = sender;
    }
}

- (void)executebtn_swipe:(UIPanGestureRecognizer *)sender
{
    if (sender.state == UIGestureRecognizerStateCancelled || sender.state == UIGestureRecognizerStateEnded) {
        [self executebtn_up:self.swipingButton isOutside:NO];
        return;
    }
    CGPoint location = [sender locationInView:self.ctrlView];
    for (ControlButton *button in self.swipeableButtons) {
        if (CGRectContainsPoint(button.frame, location) && (ControlButton *)self.swipingButton != button) {
            [self executebtn_up:self.swipingButton isOutside:NO];
            self.swipingButton = (ControlButton *)button;
            [self executebtn:self.swipingButton withAction:ACTION_DOWN];
            break;
        }
    }
}

- (void)executebtn_up:(ControlButton *)sender isOutside:(BOOL)isOutside
{
    if (self.swipingButton == sender) {
        [self executebtn:self.swipingButton withAction:ACTION_UP];
        self.swipingButton = nil;
    } else if (sender.savedBackgroundColor == nil) {
        [self executebtn:sender withAction:ACTION_UP];
        return;
    }

    if (isOutside || sender.savedBackgroundColor == nil) {
        return;
    }

    sender.isToggleOn = !sender.isToggleOn;
    if (sender.isToggleOn) {
        sender.backgroundColor = [self.view.tintColor colorWithAlphaComponent:CGColorGetAlpha(sender.savedBackgroundColor.CGColor)];
        [self executebtn:sender withAction:ACTION_DOWN];
    } else {
        sender.backgroundColor = sender.savedBackgroundColor;
        [self executebtn:sender withAction:ACTION_UP];
    }

    if(self.shouldTriggerHaptic) {
        [self.lightHaptic impactOccurred];
    }
}

- (void)executebtn_up_inside:(ControlButton *)sender {
    [self executebtn_up:sender isOutside:NO];
}

- (void)executebtn_up_outside:(ControlButton *)sender {
    [self executebtn_up:sender isOutside:YES];
}

- (void)executebtn_special_togglebtn:(int)held {
    if (held) return;
    self.toggleHidden = !self.toggleHidden;
    [self updateControlHiddenState:self.toggleHidden];
}

#pragma mark - Input: On-screen touch events

// Activated only after the mod has installed its SDL event handler.
JNIEXPORT void JNICALL Java_org_lwjgl_sdl_AmethystTouch_nativeEnable(JNIEnv *env, jclass cls, jboolean enabled, jboolean gui) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [touchOwner setDirectTouchEnabled:enabled gui:gui];
    });
}

- (void)forwardContact:(AMContact)c action:(int)action {
    if (directGUI) {
        // The mod clears gameplay pointers in screens. Use one absolute SDL
        // pointer for menus and inventory drags, with no parallel finger event.
        if (action == AMDown && !guiFinger) guiFinger = c.id;
        if (guiFinger != c.id) return;
        AmethystSDL3ForwardInput(AM_SDL_INPUT_GUI_TOUCH, action, c.id, 0, 0, c.x, c.y);
        if (action == AMUp || action == AMCancel) guiFinger = 0;
    } else {
        AmethystSDL3ForwardInput(AM_SDL_INPUT_TOUCH, action, c.id, 0, 0, c.x, c.y);
    }
}

- (void)touchWillResignActive:(NSNotification *)note {
    [self cancelDirectTouches];
    if (directTouch) [self releaseControlButtons];
}

- (void)viewDidDisappear:(BOOL)animated {
    [self cancelDirectTouches];
    if (directTouch) [self releaseControlButtons];
    [super viewDidDisappear:animated];
}

- (void)cancelDirectTouches {
    if (!directTouch) return;
    for (unsigned i = 0; i < sizeof(contacts.slots)/sizeof(AMContact); ++i) {
        AMContact *c = &contacts.slots[i];
        if (!c->key) continue;
        [self forwardContact:*c action:AMCancel];
        c->key = 0;
    }
}

- (void)sendTouchEscape {
    if (!directTouch || !directGUI || !self.view.window || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    // End any inventory drag before the screen disappears.
    [self cancelDirectTouches];
    [self.inputTextField resignFirstResponder];
    CallbackBridge_nativeSendKey(GLFW_KEY_ESCAPE, 0, 1, 0);
    CallbackBridge_nativeSendKey(GLFW_KEY_ESCAPE, 0, 0, 0);
}

- (void)toggleTouchKeyboard {
    if (directTouch && directGUI && self.view.window && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        [self keyboardGesture:nil];
    }
}

JNIEXPORT void JNICALL Java_org_lwjgl_sdl_AmethystTouch_nativeKeyboard(JNIEnv *env, jclass cls, jboolean visible) {
    dispatch_async(dispatch_get_main_queue(), ^{
        SurfaceViewController *owner = touchOwner;
        if (owner && owner.inputTextField.isFirstResponder != (BOOL)visible) {
            [owner toggleTouchKeyboard];
        }
    });
}

JNIEXPORT void JNICALL Java_org_lwjgl_sdl_AmethystTouch_nativeTextAreaChat(JNIEnv *env, jclass cls, jboolean known, jboolean chat) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [touchOwner setTextAreaKnown:(BOOL)known isChat:(BOOL)chat];
    });
}

// In-game copy/paste (chat Ctrl+C/Ctrl+V) goes through SDL's clipboard,
// which never reached UIPasteboard here. Bridge it directly so text copied
// in the game lands on the system pasteboard and paste reads it back.
JNIEXPORT void JNICALL Java_org_lwjgl_sdl_AmethystTouch_nativeSetClipboard(JNIEnv *env, jclass cls, jstring text) {
    NSString *value = nil;
    if (text) {
        const char *utf8 = (*env)->GetStringUTFChars(env, text, NULL);
        if (utf8) {
            value = [NSString stringWithUTF8String:utf8];
            (*env)->ReleaseStringUTFChars(env, text, utf8);
        }
    }
    void (^apply)(void) = ^{ UIPasteboard.generalPasteboard.string = value ?: @""; };
    if (NSThread.isMainThread) apply();
    else dispatch_sync(dispatch_get_main_queue(), apply);
}

JNIEXPORT jstring JNICALL Java_org_lwjgl_sdl_AmethystTouch_nativeGetClipboard(JNIEnv *env, jclass cls) {
    __block NSString *value = nil;
    void (^read)(void) = ^{ value = UIPasteboard.generalPasteboard.string; };
    if (NSThread.isMainThread) read();
    else dispatch_sync(dispatch_get_main_queue(), read);
    return (*env)->NewStringUTF(env, (value ?: @"").UTF8String);
}

- (void)showTouchEscape:(BOOL)visible {
    if (visible && !self.touchEscapeButton) {
        // A sibling of touchView keeps the button out of the game's touch recognizers.
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.translatesAutoresizingMaskIntoConstraints = NO;
        button.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.65];
        button.layer.cornerRadius = 14;
        button.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        [button setTitle:@"Esc" forState:UIControlStateNormal];
        [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [button addTarget:self action:@selector(sendTouchEscape) forControlEvents:UIControlEventTouchUpInside];
        [self.rootView addSubview:button];
        UILayoutGuide *safe = self.touchView.safeAreaLayoutGuide;
        [NSLayoutConstraint activateConstraints:@[
            [button.leftAnchor constraintEqualToAnchor:safe.leftAnchor constant:8],
            [button.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
            [button.widthAnchor constraintEqualToConstant:56],
            [button.heightAnchor constraintEqualToConstant:44]
        ]];
        self.touchEscapeButton = button;

        UIButton *keyboard = [UIButton buttonWithType:UIButtonTypeSystem];
        keyboard.translatesAutoresizingMaskIntoConstraints = NO;
        keyboard.backgroundColor = button.backgroundColor;
        keyboard.layer.cornerRadius = button.layer.cornerRadius;
        keyboard.tintColor = UIColor.whiteColor;
        keyboard.accessibilityLabel = localize(@"game.menu.touch_keyboard", nil);
        [keyboard setImage:[UIImage systemImageNamed:@"keyboard"] forState:UIControlStateNormal];
        [keyboard addTarget:self action:@selector(toggleTouchKeyboard) forControlEvents:UIControlEventTouchUpInside];
        [self.rootView addSubview:keyboard];
        [NSLayoutConstraint activateConstraints:@[
            [keyboard.leftAnchor constraintEqualToAnchor:button.rightAnchor constant:6],
            [keyboard.topAnchor constraintEqualToAnchor:button.topAnchor],
            [keyboard.widthAnchor constraintEqualToAnchor:button.widthAnchor],
            [keyboard.heightAnchor constraintEqualToAnchor:button.heightAnchor]
        ]];
        self.touchKeyboardButton = keyboard;
    }
    self.touchEscapeButton.hidden = !visible;
    self.touchKeyboardButton.hidden = !visible;
}

- (void)setDirectTouchEnabled:(BOOL)enabled gui:(BOOL)gui {
    if (directTouch && directGUI && (!enabled || !gui)) {
        [self.inputTextField resignFirstResponder];
    }
    if (gui != directGUI) {
        [self cancelDirectTouches];
        if (directTouch) [self releaseControlButtons];
        directGUI = gui;
        if (enabled == directTouch) [self updateControlHiddenState:self.toggleHidden];
    }
    [self showTouchEscape:enabled && gui];
    if (enabled == directTouch) return;
    if (enabled) {
        previousToggle = self.toggleHidden;
        self.toggleHidden = NO;
        if (self.primaryTouch) [self sendTouchEvent:self.primaryTouch withUIEvent:nil withEvent:ACTION_UP];
        if (self.hotbarTouch) [self sendTouchEvent:self.hotbarTouch withUIEvent:nil withEvent:ACTION_UP];
        self.primaryTouch = self.hotbarTouch = nil;
    } else {
        [self cancelDirectTouches];
        self.toggleHidden = previousToggle;
    }
    [self releaseControlButtons];
    directTouch = enabled;
    NSMutableArray *items = self.menuArray.mutableCopy;
    items[2] = enabled ? @"game.menu.touch_shortcuts" : @"game.menu.custom_controls";
    self.menuArray = items;
    if (enabled) self.menuArray = [self.menuArray arrayByAddingObject:@"game.menu.touch_keyboard"];
    else self.menuArray = [self.menuArray subarrayWithRange:NSMakeRange(0, self.menuArray.count - 1)];
    [self.menuView reloadData];
    [self loadCustomControls];
    self.mousePointerView.hidden = enabled || isGrabbing || !virtualMouseEnabled;
    for (UIGestureRecognizer *g in @[self.tapGesture, self.doubleTapGesture, self.longPressGesture,
                                    self.longPressTwoGesture]) g.enabled = !enabled;
    self.doubleTapGesture.enabled = !enabled && self.enableHotbarGestures;
    self.scrollPanGesture.enabled = !enabled && !isGrabbing && self.enableMouseGestures;
}

- (BOOL)routeDirectTouch:(UITouch *)touch action:(int)action {
    if (!directTouch || touch.type != UITouchTypeDirect) return NO;
    if (!self.view.window || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return YES;
    // Coordinates are relative to the rendered content, not the controls' safe-area inset.
    UIView *view = self.surfaceView.window == self.touchView.window ? self.surfaceView : self.touchView;
    CGRect bounds = view.bounds;
    CGPoint point = [touch locationInView:view];
    AMContact c;
    if (AMContactUpdate(&contacts, (uintptr_t)(__bridge void *)touch, action,
                        point.x - bounds.origin.x, point.y - bounds.origin.y,
                        bounds.size.width, bounds.size.height, &c)) {
        [self forwardContact:c action:action];
    }
    return YES;
}

int touchesMovedCount;
// Equals to Android ACTION_DOWN
- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event
{
    [super touchesBegan:touches withEvent:event];
    for (UITouch *touch in touches) {
        if ([self routeDirectTouch:touch action:AMDown]) continue;
        if (touch.type == UITouchTypeIndirectPointer) {
            // GCMouse delivers button events. Only synchronize the location here.
            [self syncSystemPointer:[touch locationInView:self.touchView] event:ACTION_DOWN];
            continue;
        }
        CGPoint locationInView = [self gamePointFromRootPoint:[touch locationInView:self.rootView]];
        currentHotbarSlot = [self hotbarSlotForSurfacePoint:locationInView];
        if ([self isTouchInactive:self.hotbarTouch] && currentHotbarSlot != -1) {
            self.hotbarTouch = touch;
        }
        if ([self isTouchInactive:self.primaryTouch] && currentHotbarSlot == -1) {
            self.primaryTouch = touch;
        }
        [self sendTouchEvent:touch withUIEvent:event withEvent:ACTION_DOWN];
        break;
    }
}

// Equals to Android ACTION_MOVE
- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event
{
    [super touchesMoved:touches withEvent:event];

    for (UITouch *touch in touches) {
        if ([self routeDirectTouch:touch action:AMMotion]) continue;
        if (touch.type == UITouchTypeIndirectPointer) {
            [self syncSystemPointer:[touch locationInView:self.touchView] event:ACTION_MOVE];
            continue;
        }
        if (self.hotbarTouch != touch && [self isTouchInactive:self.primaryTouch]) {
            // Replace the inactive touch with the current active touch
            self.primaryTouch = touch;
            [self sendTouchEvent:touch withUIEvent:event withEvent:ACTION_DOWN];
        }
        [self sendTouchEvent:touch withUIEvent:event withEvent:ACTION_MOVE];
    }
}

// For ACTION_UP and ACTION_CANCEL
- (void)touchesEndedGlobal:(NSSet *)touches withEvent:(UIEvent *)event
{
    for (UITouch *touch in touches) {
        if ([self routeDirectTouch:touch action:touch.phase == UITouchPhaseCancelled ? AMCancel : AMUp]) continue;
        if (touch.type == UITouchTypeIndirectPointer) {
            if (touch.phase == UITouchPhaseEnded) {
                [self syncSystemPointer:[touch locationInView:self.touchView] event:ACTION_UP];
            }
            continue;
        }
        [self sendTouchEvent:touch withUIEvent:event withEvent:ACTION_UP];
    }
}

// Equals to Android ACTION_UP
- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event
{
    [super touchesEnded:touches withEvent:event];
    [self touchesEndedGlobal:touches withEvent:event];
}

// Equals to Android ACTION_CANCEL
- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event
{
    [super touchesCancelled:touches withEvent:event];
    [self touchesEndedGlobal:touches withEvent:event];
}

+ (BOOL)isRunning {
    return [UIWindow.mainWindow.rootViewController isKindOfClass:SurfaceViewController.class];
}

+ (GameSurfaceView *)surface {
    return pojavWindow;
}

@end
