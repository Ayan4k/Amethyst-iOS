#import "config.h"
#import "renderer_info.h"
#import "utils.h"
#import "LauncherPreferences.h"
#import "PLPreferences.h"
#import "UIKit+hook.h"
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>

static PLPreferences* pref;

void loadPreferences(BOOL reset) {
    assert(getenv("AME_HOME"));
    if (reset) {
        [pref reset];
    } else {
        pref = [[PLPreferences alloc] initWithAutomaticMigrator];
    }
}

void toggleIsolatedPref(BOOL forceEnable) {
    if (!pref.instancePath) {
        pref.instancePath = [NSString stringWithFormat:@"%s/launcher_preferences.plist", getenv("GAME_DIR")];
    }
    [pref toggleIsolationForced:forceEnable];
}

id getPrefObject(NSString *key) {
    return [pref getObject:key];
}
BOOL getPrefBool(NSString *key) {
    return [getPrefObject(key) boolValue];
}
float getPrefFloat(NSString *key) {
    return [getPrefObject(key) floatValue];
}
NSInteger getPrefInt(NSString *key) {
    return [getPrefObject(key) intValue];
}

void setPrefObject(NSString *key, id value) {
    [pref setObject:key value:value];
}
void setPrefBool(NSString *key, BOOL value) {
    setPrefObject(key, @(value));
}
void setPrefFloat(NSString *key, float value) {
    setPrefObject(key, @(value));
}
void setPrefInt(NSString *key, NSInteger value) {
    setPrefObject(key, @(value));
}

void resetWarnings() {
    for (int i = 0; i < pref.globalPref[@"warnings"].count; i++) {
        NSString *key = pref.globalPref[@"warnings"].allKeys[i];
        pref.globalPref[@"warnings"][key] = @YES;
    }
}

#pragma mark Safe area

CGRect getSafeArea(CGRect screenBounds) {
    UIEdgeInsets safeArea = UIEdgeInsetsFromString(getPrefObject(@"control.control_safe_area"));
    if (screenBounds.size.width < screenBounds.size.height) {
        safeArea = UIEdgeInsetsMake(safeArea.right, safeArea.top, safeArea.left, safeArea.bottom);
    }
    return UIEdgeInsetsInsetRect(screenBounds, safeArea);
}

void setSafeArea(CGSize screenSize, CGRect frame) {
    UIEdgeInsets safeArea;
    // TODO: make safe area consistent across opposite orientations?
    if (screenSize.width < screenSize.height) {
        safeArea = UIEdgeInsetsMake(
            frame.origin.x,
            screenSize.height - CGRectGetMaxY(frame),
            screenSize.width - CGRectGetMaxX(frame),
            frame.origin.y);
    } else {
        safeArea = UIEdgeInsetsMake(
            frame.origin.y,
            frame.origin.x,
            screenSize.height - CGRectGetMaxY(frame),
            screenSize.width - CGRectGetMaxX(frame));
    }
    setPrefObject(@"control.control_safe_area", NSStringFromUIEdgeInsets(safeArea));
}

UIEdgeInsets getDefaultSafeArea() {
    UIEdgeInsets safeArea = UIApplication.sharedApplication.windows.firstObject.safeAreaInsets;
    CGSize screenSize = UIScreen.mainScreen.bounds.size;
    if (screenSize.width < screenSize.height) {
        safeArea.left = safeArea.top;
        safeArea.right = safeArea.bottom;
    }
    safeArea.top = safeArea.bottom = 0;
    return safeArea;
}

#pragma mark Java runtime

NSString* getSelectedJavaHome(NSString* defaultJRETag, int minVersion) {
    NSDictionary *pref = getPrefObject(@"java.java_homes");
    NSDictionary<NSString *, NSString *> *selected = pref[@"0"];
    NSString *selectedVer = selected[defaultJRETag];
    if (minVersion > selectedVer.intValue) {
        // Existing profiles may predate a bundled runtime or never have opened
        // Manage Runtimes; supplement the configured map with bundled runtimes.
        NSMutableDictionary *available = [pref mutableCopy] ?: [NSMutableDictionary dictionary];
        NSString *root = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"java_runtimes"];
        NSFileManager *files = NSFileManager.defaultManager;
        for (NSString *name in [files contentsOfDirectoryAtPath:root error:NULL]) {
            if (![name hasPrefix:@"java-"]) continue;
            int version = [name substringFromIndex:5].intValue;
            if (version < minVersion || ![name isEqualToString:[NSString stringWithFormat:@"java-%d-openjdk", version]]) continue;
            NSString *key = @(version).stringValue;
            if (!available[key] && [files fileExistsAtPath:[[root stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"lib/server/libjvm.dylib"]]) {
                available[key] = @"internal";
            }
        }
        pref = available;
        NSArray *sortedVersions = [pref.allKeys valueForKeyPath:@"self.integerValue"];
        sortedVersions = [sortedVersions sortedArrayUsingSelector:@selector(compare:)];
        NSString *foundVer = nil;
        for (NSNumber *version in sortedVersions) {
            if (version.intValue >= minVersion) {
                foundVer = version.stringValue;
                break;
            }
        }
        if (foundVer) {
            selectedVer = foundVer;
        } else {
            // Preferences written before a bundled runtime existed (Java 25)
            // have no entry for it; use the bundled copy directly instead of
            // silently keeping the older selected runtime.
            NSString *bundled = [NSString stringWithFormat:@"%@/java_runtimes/java-%d-openjdk",
                NSBundle.mainBundle.bundlePath, minVersion];
            if ([NSFileManager.defaultManager fileExistsAtPath:bundled]) {
                return bundled;
            }
            NSLog(@"Error: requested Java >= %d was not installed!", minVersion);
            return nil;
        }
    }

    id selectedDir = pref[selectedVer];
    if ([selectedDir isEqualToString:@"internal"]) {
        selectedDir = [NSString stringWithFormat:@"%@/java_runtimes/java-%@-openjdk", NSBundle.mainBundle.bundlePath, selectedVer];
    } else {
        selectedDir = [NSString stringWithFormat:@"%s/java_runtimes/%@", getenv("AME_HOME"), selectedDir];
    }

    if ([NSFileManager.defaultManager fileExistsAtPath:selectedDir]) {
        return selectedDir;
    } else {
        NSLog(@"Error: selected runtime for %@ does not exist: %@", defaultJRETag, selectedDir);
        return nil;
    }
}

#pragma mark Renderer
NSArray* getRendererKeys(BOOL containsDefault) {
    NSMutableArray *array = @[
        @"auto",
        @ RENDERER_NAME_GL4ES,
        @ RENDERER_NAME_MTL_ANGLE,
        @ RENDERER_NAME_MOBILEGLUES,
        @ RENDERER_NAME_MOBILEGL,
        @ RENDERER_NAME_VK_ZINK,
        @ RENDERER_NAME_MOLTENVK,
        @ RENDERER_NAME_KOSMICKRISP,
        @ RENDERER_NAME_METALLUM
    ].mutableCopy;

    if (containsDefault) {
        [array insertObject:@"(default)" atIndex:0];
    }
    
    return array;
}

NSArray* getRendererNames(BOOL containsDefault) {
    NSMutableArray *array;

    array = @[
        localize(@"preference.title.renderer.debug.auto", nil),
        localize(@"preference.title.renderer.debug.gl4es", nil),
        localize(@"preference.title.renderer.debug.angle", nil),
        localize(@"preference.title.renderer.debug.mg", nil),
        localize(@"preference.title.renderer.debug.mobilegl", nil),
        localize(@"preference.title.renderer.debug.zink", nil),
        localize(@"preference.title.renderer.debug.moltenvk", nil),
        localize(@"preference.title.renderer.debug.kosmickrisp", nil),
        @"Metal (metallum, experimental, 26.x)"
    ].mutableCopy;

    if (containsDefault) {
        [array insertObject:@"(default)" atIndex:0];
    }

    return array;
}


#pragma mark Custom background / accent colour

NSString *const LauncherThemeDidChangeNotification = @"LauncherThemeDidChange";

UIColor *getCustomAccentColor(void) {
    NSString *hex = getPrefObject(@"general.custom_color");
    if (![hex isKindOfClass:NSString.class] || hex.length != 7 || ![hex hasPrefix:@"#"]) {
        return nil;
    }
    unsigned int rgb = 0;
    if (![[NSScanner scannerWithString:[hex substringFromIndex:1]] scanHexInt:&rgb]) {
        return nil;
    }
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:1.0];
}

BOOL isChristmasThemeEnabled(void) {
    // Default on (see PLPreferences defaults); the Settings toggle turns
    // the snow fully off. It is the only thing that controls the snow:
    // theme packs set it once when applied, then it is manual again.
    return getPrefBool(@"general.christmas_theme");
}

#pragma mark Theme packs

NSString *getThemePack(void) {
    NSString *pack = getPrefObject(@"general.theme_pack");
    if ([pack isEqualToString:@"Amethyst Purple"] ||
        [pack isEqualToString:@"Midnight"] ||
        [pack isEqualToString:@"Christmas"]) {
        return pack;
    }
    return @"";
}

static UIColor *themePackAccentColor(void) {
    NSString *pack = getThemePack();
    if ([pack isEqualToString:@"Midnight"]) {
        return [UIColor colorWithRed:91/255.0 green:127/255.0 blue:255/255.0 alpha:1.0];
    }
    if ([pack isEqualToString:@"Christmas"]) {
        return [UIColor colorWithRed:198/255.0 green:32/255.0 blue:39/255.0 alpha:1.0];
    }
    if ([pack isEqualToString:@"Amethyst Purple"]) {
        return [UIColor colorWithRed:121/255.0 green:56/255.0 blue:162/255.0 alpha:1.0];
    }
    return nil;
}

NSArray<UIColor *> *getThemeGradientColors(BOOL darkAppearance) {
    // Top-to-bottom background gradient for the pack, kept pale in light
    // appearance and deep in dark so grouped cards and labels stay
    // readable. A custom background image replaces this entirely.
    NSString *pack = getThemePack();
    if ([pack isEqualToString:@"Amethyst Purple"]) {
        return darkAppearance ? @[
            [UIColor colorWithRed:42/255.0 green:21/255.0 blue:64/255.0 alpha:1.0],
            [UIColor colorWithRed:21/255.0 green:10/255.0 blue:36/255.0 alpha:1.0],
        ] : @[
            [UIColor colorWithRed:233/255.0 green:222/255.0 blue:245/255.0 alpha:1.0],
            [UIColor colorWithRed:247/255.0 green:242/255.0 blue:252/255.0 alpha:1.0],
        ];
    }
    if ([pack isEqualToString:@"Midnight"]) {
        return darkAppearance ? @[
            [UIColor colorWithRed:11/255.0 green:16/255.0 blue:38/255.0 alpha:1.0],
            [UIColor colorWithRed:5/255.0 green:7/255.0 blue:15/255.0 alpha:1.0],
        ] : @[
            [UIColor colorWithRed:220/255.0 green:227/255.0 blue:242/255.0 alpha:1.0],
            [UIColor colorWithRed:238/255.0 green:241/255.0 blue:248/255.0 alpha:1.0],
        ];
    }
    if ([pack isEqualToString:@"Christmas"]) {
        return darkAppearance ? @[
            [UIColor colorWithRed:14/255.0 green:42/255.0 blue:26/255.0 alpha:1.0],
            [UIColor colorWithRed:30/255.0 green:14/255.0 blue:18/255.0 alpha:1.0],
        ] : @[
            [UIColor colorWithRed:223/255.0 green:240/255.0 blue:226/255.0 alpha:1.0],
            [UIColor colorWithRed:246/255.0 green:239/255.0 blue:234/255.0 alpha:1.0],
        ];
    }
    return nil;
}

void applyThemePack(NSString *pack) {
    setPrefObject(@"general.theme_pack", pack ?: @"None");
    // One tap sets the snow to match the pack; afterwards the Christmas
    // toggle is manual again and is never fought by the pack (turning
    // snow back on under Midnight gives snow with the Midnight accent).
    // "None" leaves the toggle exactly as the user left it.
    if ([pack isEqualToString:@"Christmas"]) {
        setPrefBool(@"general.christmas_theme", YES);
    } else if ([pack isEqualToString:@"Amethyst Purple"] ||
               [pack isEqualToString:@"Midnight"]) {
        setPrefBool(@"general.christmas_theme", NO);
    }
    applyCustomTheme();
}

UIColor *getAccentColor(void) {
    // Precedence: a user-picked custom colour always wins, then the
    // theme pack, then the Christmas toggle's festive red, then the
    // default Amethyst purple.
    UIColor *custom = getCustomAccentColor();
    if (custom) return custom;
    UIColor *pack = themePackAccentColor();
    if (pack) return pack;
    if (isChristmasThemeEnabled()) {
        return [UIColor colorWithRed:198/255.0 green:32/255.0 blue:39/255.0 alpha:1.0];
    }
    return [UIColor colorWithRed:121/255.0 green:56/255.0 blue:162/255.0 alpha:1.0];
}

#pragma mark Appearance / animated background / tinted glass / battery saver

NSString *getAppearanceSetting(void) {
    NSString *appearance = getPrefObject(@"general.appearance");
    if ([appearance isEqualToString:@"Light"] ||
        [appearance isEqualToString:@"Dark"]) {
        return appearance;
    }
    return @"Auto";
}

BOOL isAnimatedBackgroundEnabled(void) {
    return getPrefBool(@"general.animated_background");
}

BOOL isTintedGlassEnabled(void) {
    return getPrefBool(@"general.tinted_glass");
}

BOOL isBatterySaverEnabled(void) {
    return getPrefBool(@"general.battery_saver");
}

static void registerBatterySaverObservers(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Battery level/state are only reported with monitoring on.
        UIDevice.currentDevice.batteryMonitoringEnabled = YES;
        // Any change may flip the saver on or off; observers (split
        // view) re-read isBatterySaverActive() and pause/resume the
        // snow and star layer, so recovery restores effects by itself.
        void (^notify)(NSNotification *) = ^(NSNotification *note) {
            [NSNotificationCenter.defaultCenter
                postNotificationName:LauncherThemeDidChangeNotification
                              object:nil];
        };
        for (NSString *name in @[UIDeviceBatteryLevelDidChangeNotification,
                                 UIDeviceBatteryStateDidChangeNotification,
                                 NSProcessInfoPowerStateDidChangeNotification]) {
            [NSNotificationCenter.defaultCenter addObserverForName:name
                object:nil queue:NSOperationQueue.mainQueue usingBlock:notify];
        }
    });
}

BOOL isBatterySaverActive(void) {
    registerBatterySaverObservers();
    if (!isBatterySaverEnabled()) return NO; // manual override wins
    if (NSProcessInfo.processInfo.isLowPowerModeEnabled) return YES;
    UIDevice *device = UIDevice.currentDevice;
    float level = device.batteryLevel; // -1 when unknown
    BOOL unplugged = device.batteryState == UIDeviceBatteryStateUnplugged ||
                     device.batteryState == UIDeviceBatteryStateUnknown;
    return level >= 0 && level <= 0.20f && unplugged;
}

static UIColor *customBackgroundAverageColor(void) {
    UIImage *image = getCustomBackgroundImage();
    if (!image) return nil;
    // One-pixel draw = average colour; cached by the image identity,
    // which getCustomBackgroundImage() already caches by file date.
    static UIImage *cachedImage;
    static UIColor *cachedColor;
    if (cachedImage == image) return cachedColor;
    unsigned char pixel[4] = {0, 0, 0, 0};
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(pixel, 1, 1, 8, 4, space,
        kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!ctx) return nil;
    CGContextDrawImage(ctx, CGRectMake(0, 0, 1, 1), image.CGImage);
    CGContextRelease(ctx);
    cachedImage = image;
    cachedColor = [UIColor colorWithRed:pixel[0] / 255.0
                                  green:pixel[1] / 255.0
                                   blue:pixel[2] / 255.0
                                  alpha:1.0];
    return cachedColor;
}

static UIColor *glassTintSourceColor(void) {
    // The chosen background tints the glass when there is one;
    // otherwise the accent colour does.
    return customBackgroundAverageColor() ?: getAccentColor();
}

UIColor *getGlassTintColor(CGFloat alpha) {
    if (!isTintedGlassEnabled()) return nil;
    return [glassTintSourceColor() colorWithAlphaComponent:alpha];
}

UIColor *getPlayGlassTintColor(void) {
    // Play keeps its established accent tint at alpha 0.5 (white title
    // stays readable); with tinted glass on, a custom background blends
    // halfway into it. Turning tinted glass off returns Play to the
    // plain accent and the selector capsule to untinted glass.
    UIColor *accent = getAccentColor();
    UIColor *background = isTintedGlassEnabled() ?
        customBackgroundAverageColor() : nil;
    if (!background) return [accent colorWithAlphaComponent:0.5];
    CGFloat ar, ag, ab, br, bg, bb;
    [accent getRed:&ar green:&ag blue:&ab alpha:NULL];
    [background getRed:&br green:&bg blue:&bb alpha:NULL];
    return [UIColor colorWithRed:(ar + br) / 2 green:(ag + bg) / 2
                            blue:(ab + bb) / 2 alpha:0.5];
}

BOOL hasThemedBackground(void) {
    // Page/table backgrounds are cleared whenever something themed sits
    // behind them: a custom image, a pack gradient, or the star layer
    // (when it is actually running, i.e. not paused by battery saver).
    if (hasCustomBackground()) return YES;
    if (getThemeGradientColors(NO)) return YES;
    return isAnimatedBackgroundEnabled() && !isBatterySaverActive();
}

NSString *getCustomBackgroundPath(void) {
    const char *home = getenv("AME_HOME");
    if (!home) return nil;
    return [NSString stringWithFormat:@"%s/custom_background.jpg", home];
}

BOOL hasCustomBackground(void) {
    NSString *path = getCustomBackgroundPath();
    return getPrefBool(@"general.custom_background") && path &&
        [NSFileManager.defaultManager fileExistsAtPath:path];
}

UIImage *getCustomBackgroundImage(void) {
    if (!hasCustomBackground()) return nil;
    // Cache by file modification date so picking a new image (or removing
    // it) is picked up without restarting, without re-decoding every time.
    static UIImage *cachedImage;
    static NSDate *cachedDate;
    NSString *path = getCustomBackgroundPath();
    NSDate *date = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil][NSFileModificationDate];
    if (cachedImage && [cachedDate isEqualToDate:date]) {
        return cachedImage;
    }
    cachedImage = [UIImage imageWithContentsOfFile:path];
    cachedDate = date;
    return cachedImage;
}

void applyCustomTheme(void) {
    registerBatterySaverObservers();
    // Custom colour wins; a theme pack or the Christmas red tints the
    // window when no custom colour is set; nil restores the system
    // default tint.
    UIColor *accent = getCustomAccentColor() ?:
        (themePackAccentColor() || isChristmasThemeEnabled() ?
            getAccentColor() : nil);
    // Auto follows the system appearance live; Light/Dark force it.
    NSString *appearance = getAppearanceSetting();
    UIUserInterfaceStyle style = [appearance isEqualToString:@"Light"] ?
        UIUserInterfaceStyleLight :
        ([appearance isEqualToString:@"Dark"] ?
            UIUserInterfaceStyleDark : UIUserInterfaceStyleUnspecified);
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            window.tintColor = accent; // nil restores the system default tint
            window.overrideUserInterfaceStyle = style;
        }
    }
    [NSNotificationCenter.defaultCenter postNotificationName:LauncherThemeDidChangeNotification object:nil];
}

static char kThemeOriginalBackgroundKey;

void applyCustomBackgroundToViewTree(UIView *root) {
    if (!root) return;
    BOOL custom = hasThemedBackground();
    // Only page/table backgrounds are cleared so the image shows around the
    // (still opaque) grouped cards; cells and controls keep their colours,
    // which keeps text readable and the Liquid Glass look unchanged.
    BOOL isPageBackground = [root isKindOfClass:UITableView.class] ||
        [root isKindOfClass:UICollectionView.class] ||
        [root.backgroundColor isEqual:UIColor.systemBackgroundColor] ||
        [root.backgroundColor isEqual:UIColor.systemGroupedBackgroundColor];
    if (isPageBackground && ![root isKindOfClass:UITableViewCell.class] &&
        ![root.accessibilityIdentifier isEqualToString:@"custom-background"]) {
        id original = objc_getAssociatedObject(root, &kThemeOriginalBackgroundKey);
        if (!original) {
            original = root.backgroundColor ?: NSNull.null;
            objc_setAssociatedObject(root, &kThemeOriginalBackgroundKey, original,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        root.backgroundColor = custom ? UIColor.clearColor :
            (original == NSNull.null ? nil : original);
    }
    for (UIView *subview in root.subviews) {
        applyCustomBackgroundToViewTree(subview);
    }
}

#pragma mark What's New

// What's New content, keyed by app version. To announce a future release,
// add one entry here with its version string (CFBundleShortVersionString);
// the splash then shows once on the first launch of that version.
static NSDictionary<NSString *, NSDictionary *> *whatsNewContent(void) {
    return @{
        @"6.0": @{
            @"features": @[
                @{@"icon": @"cpu", @"title": @"Metal renderer",
                  @"detail": @"A new experimental Metal renderer for Minecraft 26.x. Pick it in Settings, Video, Renderer."},
                @{@"icon": @"gauge.with.dots.needle.67percent", @"title": @"Faster gameplay",
                  @"detail": @"FPS improvements for smoother gameplay."},
                @{@"icon": @"magnifyingglass", @"title": @"Search in Settings",
                  @"detail": @"Find any setting by name, right from the top of Settings."},
                @{@"icon": @"clock", @"title": @"Playtime per profile",
                  @"detail": @"See how long you have played on each profile."},
                @{@"icon": @"arrow.up.arrow.down", @"title": @"Rearrange profiles",
                  @"detail": @"Long-press a profile and drag it to put your profiles in any order."},
                @{@"icon": @"photo.on.rectangle.angled", @"title": @"Custom background",
                  @"detail": @"Pick a photo from your library to use as the app background."},
                @{@"icon": @"paintpalette", @"title": @"Custom color",
                  @"detail": @"Choose your own accent color for buttons and highlights."},
                @{@"icon": @"snowflake", @"title": @"Christmas theme",
                  @"detail": @"Snow falls over the main menu. You can turn it off in Settings."},
                @{@"icon": @"checkmark.circle", @"title": @"VPN and Memory status",
                  @"detail": @"Setup and the main menu now show a check or cross sign for your VPN and Memory Limit status."},
            ],
            @"fixes": @[
                @{@"icon": @"square.and.arrow.up", @"title": @"Crash log sharing",
                  @"detail": @"Sharing the log after a crash no longer freezes the app."},
                @{@"icon": @"wrench.and.screwdriver", @"title": @"Minecraft 1.20.1 and similar",
                  @"detail": @"Versions like 1.20.1 now launch correctly with OptiFine and shaders."},
                @{@"icon": @"sun.max", @"title": @"Sodium and Iris on Metal",
                  @"detail": @"Fixed a crash when entering a world and a crash when closing the game."},
                @{@"icon": @"doc.text", @"title": @"Better logs",
                  @"detail": @"The log now shows your LiveContainer version, which helps diagnose problems."},
            ],
        },
    };
}

@interface WhatsNewViewController : UIViewController
@property(nonatomic, copy) NSString *version;
@end

@implementation WhatsNewViewController

- (UILabel *)labelWithText:(NSString *)text font:(UIFont *)font color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = font;
    label.textColor = color;
    label.numberOfLines = 0;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

- (UIView *)rowWithIcon:(NSString *)icon title:(NSString *)title detail:(NSString *)detail {
    UIImageView *iconView = [[UIImageView alloc]
        initWithImage:[UIImage systemImageNamed:icon]];
    iconView.tintColor = getAccentColor();
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *textStack = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self labelWithText:title
                       font:[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline]
                      color:UIColor.labelColor],
        [self labelWithText:detail
                       font:[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline]
                      color:UIColor.secondaryLabelColor],
    ]];
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.spacing = 2;
    textStack.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:iconView];
    [row addSubview:textStack];
    [NSLayoutConstraint activateConstraints:@[
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [iconView.topAnchor constraintEqualToAnchor:row.topAnchor constant:2],
        [iconView.widthAnchor constraintEqualToConstant:28],
        [iconView.heightAnchor constraintEqualToConstant:28],
        [textStack.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:12],
        [textStack.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [textStack.topAnchor constraintEqualToAnchor:row.topAnchor],
        [textStack.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
    ]];
    return row;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    NSDictionary *content = whatsNewContent()[self.version];

    UIScrollView *scrollView = [[UIScrollView alloc] init];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scrollView];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 18;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scrollView addSubview:stack];

    UIImage *appIcon = [UIImage imageNamed:@"AppIcon-Light60x60@2x"];
    UIImageView *iconView = [[UIImageView alloc] initWithImage:appIcon];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.layer.cornerRadius = 18;
    iconView.clipsToBounds = YES;
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [iconView.widthAnchor constraintEqualToConstant:80].active = YES;
    [iconView.heightAnchor constraintEqualToConstant:80].active = YES;
    UIStackView *iconRow = [[UIStackView alloc] initWithArrangedSubviews:@[iconView]];
    iconRow.alignment = UIStackViewAlignmentCenter;
    [stack addArrangedSubview:iconRow];

    UILabel *title = [self labelWithText:
        [NSString stringWithFormat:@"What's New in Amethyst %@", self.version]
        font:[UIFont preferredFontForTextStyle:UIFontTextStyleLargeTitle]
        color:UIColor.labelColor];
    title.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:title];

    for (NSString *section in @[@"features", @"fixes"]) {
        NSArray *items = content[section];
        if (!items.count) continue;
        [stack addArrangedSubview:[self labelWithText:
            [section isEqualToString:@"features"] ? @"Features" : @"Fixes"
            font:[UIFont preferredFontForTextStyle:UIFontTextStyleTitle2]
            color:UIColor.labelColor]];
        for (NSDictionary *item in items) {
            [stack addArrangedSubview:[self rowWithIcon:item[@"icon"]
                                                  title:item[@"title"]
                                                 detail:item[@"detail"]]];
        }
    }

    UIButton *continueButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [continueButton setTitle:@"Continue" forState:UIControlStateNormal];
    continueButton.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    continueButton.backgroundColor = getAccentColor();
    [continueButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    continueButton.layer.cornerRadius = 14;
    continueButton.translatesAutoresizingMaskIntoConstraints = NO;
    [continueButton.heightAnchor constraintEqualToConstant:52].active = YES;
    [continueButton addTarget:self action:@selector(dismissWhatsNew)
             forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:continueButton];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scrollView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:continueButton.topAnchor constant:-16],
        [stack.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor constant:24],
        [stack.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor constant:-24],
        [stack.leadingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.trailingAnchor constant:-24],
        [stack.widthAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.widthAnchor constant:-48],
        [continueButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [continueButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
        [continueButton.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
    ]];
}

- (void)dismissWhatsNew {
    // Mark this version as seen so the splash shows only once per version.
    setPrefObject(@"general.whats_new_seen_version", self.version);
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

static NSString *whatsNewCurrentVersion(void) {
    return NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"";
}

void presentWhatsNew(UIViewController *presenter) {
    NSString *version = whatsNewCurrentVersion();
    if (!presenter || !whatsNewContent()[version]) return;
    WhatsNewViewController *vc = [[WhatsNewViewController alloc] init];
    vc.version = version;
    vc.modalPresentationStyle = UIModalPresentationFormSheet;
    [presenter presentViewController:vc animated:YES completion:nil];
}

void presentWhatsNewIfNeeded(UIViewController *presenter) {
    static BOOL checkedThisLaunch = NO;
    if (checkedThisLaunch || !presenter || presenter.presentedViewController) return;
    NSString *version = whatsNewCurrentVersion();
    if (!whatsNewContent()[version]) return;
    // Fresh installs have no seen version, so they get the same splash once
    // as a welcome; updaters see it once for the new version.
    if ([getPrefObject(@"general.whats_new_seen_version") isEqualToString:version]) return;
    checkedThisLaunch = YES;
    presentWhatsNew(presenter);
}
