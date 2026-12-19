#import "config.h"
#import "renderer_info.h"
#import "utils.h"
#import "LauncherPreferences.h"
#import "PLPreferences.h"
#import "UIKit+hook.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <math.h>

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
    // theme pack, then the default Amethyst purple. The Christmas
    // snow toggle only controls the snow; it no longer turns the
    // whole app red by default (Mohamed, 2026-12-19). Red remains
    // available by explicitly picking the Christmas theme pack.
    UIColor *custom = getCustomAccentColor();
    if (custom) return custom;
    UIColor *pack = themePackAccentColor();
    if (pack) return pack;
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

BOOL isBackgroundBlurEnabled(void) {
    return getPrefBool(@"general.background_blur");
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
    // The accent (custom colour, theme pack, or the default Amethyst
    // purple) always tints the window, so the default look is purple
    // everywhere instead of the system blue or the old Christmas red.
    UIColor *accent = getAccentColor();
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

// Undo any background this file cleared earlier in the session. Used for
// cell subtrees, which must keep their own card colours (see below).
static void restoreThemeBackgrounds(UIView *root) {
    id original = objc_getAssociatedObject(root, &kThemeOriginalBackgroundKey);
    if (original) {
        root.backgroundColor = (original == NSNull.null ? nil : original);
        objc_setAssociatedObject(root, &kThemeOriginalBackgroundKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIView *subview in root.subviews) {
        restoreThemeBackgrounds(subview);
    }
}

// Every card is glassy with a border, like the Play capsule at the
// bottom: a Liquid Glass (or blur, on older systems) rounded card with
// a hairline light border, inset a few points vertically so each row
// reads as its own card. Installed once per cell as its backgroundView
// (and a stronger tint as selectedBackgroundView); re-applying only
// refreshes the border colour for the current appearance, so reopening
// the app or scrolling never stacks another layer on a card.
static UIView *AMGlassCardBackground(BOOL selected) {
    UIView *container = [[UIView alloc] init];
    container.accessibilityIdentifier = @"amethyst-glass-card";
    container.userInteractionEnabled = NO;
    container.backgroundColor = UIColor.clearColor;
    UIVisualEffect *effect = nil;
    Class glassEffectClass = NSClassFromString(@"UIGlassEffect");
    if (glassEffectClass) {
        effect = [glassEffectClass effectWithStyle:0];
        [(id)effect setValue:[getAccentColor()
            colorWithAlphaComponent:selected ? 0.45 : 0.22]
                      forKey:@"tintColor"];
    } else {
        effect = [UIBlurEffect effectWithStyle:
            UIBlurEffectStyleSystemUltraThinMaterial];
    }
    UIVisualEffectView *glass = [[UIVisualEffectView alloc]
        initWithEffect:effect];
    glass.accessibilityIdentifier = @"amethyst-glass-card-inner";
    glass.userInteractionEnabled = NO;
    glass.layer.cornerRadius = 16;
    glass.layer.cornerCurve = kCACornerCurveContinuous;
    glass.layer.borderWidth = 1.5;
    glass.clipsToBounds = YES;
    glass.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:glass];
    [NSLayoutConstraint activateConstraints:@[
        [glass.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [glass.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [glass.topAnchor constraintEqualToAnchor:container.topAnchor constant:3],
        [glass.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-3],
    ]];
    return container;
}

static void AMStyleGlassCardCell(UIView *cell) {
    // Undo any background an earlier version cleared inside the cell,
    // then give the card itself the glass treatment. Never recurse
    // into the cell beyond this: its content keeps its own colours.
    restoreThemeBackgrounds(cell);
    cell.backgroundColor = UIColor.clearColor;
    UIView *contentView = nil;
    if ([cell isKindOfClass:UITableViewCell.class]) {
        UITableViewCell *tableCell = (UITableViewCell *)cell;
        contentView = tableCell.contentView;
        if (![tableCell.backgroundView.accessibilityIdentifier
                isEqualToString:@"amethyst-glass-card"]) {
            tableCell.backgroundView = AMGlassCardBackground(NO);
        }
        if (![tableCell.selectedBackgroundView.accessibilityIdentifier
                isEqualToString:@"amethyst-glass-card"]) {
            tableCell.selectedBackgroundView = AMGlassCardBackground(YES);
        }
    } else if ([cell isKindOfClass:UICollectionViewCell.class]) {
        UICollectionViewCell *collectionCell = (UICollectionViewCell *)cell;
        contentView = collectionCell.contentView;
        if (![collectionCell.backgroundView.accessibilityIdentifier
                isEqualToString:@"amethyst-glass-card"]) {
            collectionCell.backgroundView = AMGlassCardBackground(NO);
        }
        if (![collectionCell.selectedBackgroundView.accessibilityIdentifier
                isEqualToString:@"amethyst-glass-card"]) {
            collectionCell.selectedBackgroundView = AMGlassCardBackground(YES);
        }
    }
    contentView.backgroundColor = UIColor.clearColor;
    // Border like the Play capsule: light hairline in dark mode,
    // soft dark hairline in light mode. Refreshed on every apply so
    // an appearance flip never leaves the wrong colour behind.
    BOOL dark = cell.traitCollection.userInterfaceStyle ==
        UIUserInterfaceStyleDark;
    // Strongly tinted with the accent colour so the card edge stays
    // visible even over a bright, sharp (unblurred) wallpaper.
    UIColor *border = [getAccentColor()
        colorWithAlphaComponent:dark ? 0.85 : 0.70];
    NSArray<UIView *> *backgrounds = nil;
    if ([cell isKindOfClass:UITableViewCell.class]) {
        UITableViewCell *tableCell = (UITableViewCell *)cell;
        backgrounds = @[tableCell.backgroundView ?: cell,
                        tableCell.selectedBackgroundView ?: cell];
    } else {
        UICollectionViewCell *collectionCell = (UICollectionViewCell *)cell;
        backgrounds = @[collectionCell.backgroundView ?: cell,
                        collectionCell.selectedBackgroundView ?: cell];
    }
    for (UIView *background in backgrounds) {
        for (UIView *inner in background.subviews) {
            if ([inner.accessibilityIdentifier
                    isEqualToString:@"amethyst-glass-card-inner"]) {
                inner.layer.borderColor = border.CGColor;
            }
        }
    }
}

void applyCustomBackgroundToViewTree(UIView *root) {
    if (!root) return;
    BOOL custom = hasThemedBackground();
    if ([root isKindOfClass:UITableViewCell.class] ||
        [root isKindOfClass:UICollectionViewCell.class]) {
        AMStyleGlassCardCell(root);
        return;
    }
    // Glass cards are separated by their own gap and border, so the
    // table separator line between rows is redundant.
    if ([root isKindOfClass:UITableView.class]) {
        ((UITableView *)root).separatorStyle =
            UITableViewCellSeparatorStyleNone;
    }
    // Clear every plain container/page background in the whole split
    // hierarchy (menu, profiles, settings, mods, ...) so the themed
    // background shows across the entire app, not just behind the
    // sidebar. Cells, controls, labels, images, glass/effect views and
    // rounded cards/buttons keep their colours for readability.
    NSString *identifier = root.accessibilityIdentifier;
    BOOL isPageBackground = ![root isKindOfClass:UITableViewCell.class] &&
        ![root isKindOfClass:UICollectionViewCell.class] &&
        ![root isKindOfClass:UIControl.class] &&
        ![root isKindOfClass:UILabel.class] &&
        ![root isKindOfClass:UIImageView.class] &&
        ![root isKindOfClass:UIVisualEffectView.class] &&
        ![root isKindOfClass:UISearchBar.class] &&
        ![root isKindOfClass:UINavigationBar.class] &&
        ![root isKindOfClass:UIToolbar.class] &&
        root.layer.cornerRadius == 0 &&
        ![identifier isEqualToString:@"custom-background"] &&
        ![identifier isEqualToString:@"animated-background"] &&
        ![identifier isEqualToString:@"christmas-snow"] &&
        ![identifier isEqualToString:@"amethyst-intro"];
    if (isPageBackground) {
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

#pragma mark Intro / UI sounds / haptics

// Short animated intro: the Amethyst logo fades/scales in with an accent
// glow ring drawing around it, then fades out. It sits over the already
// loaded menu (nothing waits on it), lasts ~1.1s, any tap dismisses it
// immediately, and it is skipped entirely when the Settings toggle is
// off, Low Power Mode is on, or Reduce Motion is enabled.
@interface AMIntroOverlayView : UIView
@property(nonatomic, copy) void (^onDismiss)(void);
@property(nonatomic) BOOL dismissed;
- (void)dismissIntro;
@end

@implementation AMIntroOverlayView
- (void)dismissIntro {
    if (self.dismissed) return;
    self.dismissed = YES;
    void (^completion)(void) = self.onDismiss;
    self.onDismiss = nil;
    [UIView animateWithDuration:0.22 delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ self.alpha = 0; }
                     completion:^(BOOL finished) {
        [self removeFromSuperview];
        if (completion) completion();
    }];
}
@end

void showIntroAnimationIfNeeded(UIView *hostView, void (^completion)(void)) {
    static BOOL shownThisLaunch = NO;
    if (shownThisLaunch || !hostView ||
        !getPrefBool(@"general.intro_animation") ||
        NSProcessInfo.processInfo.isLowPowerModeEnabled ||
        UIAccessibilityIsReduceMotionEnabled()) {
        if (completion) completion();
        return;
    }
    shownThisLaunch = YES;
    // Never stack a second intro over the first (reopening from
    // LiveContainer can re-fire viewDidAppear in the same process).
    for (UIView *subview in hostView.subviews) {
        if ([subview.accessibilityIdentifier
                isEqualToString:@"amethyst-intro"]) {
            if (completion) completion();
            return;
        }
    }

    AMIntroOverlayView *overlay = [[AMIntroOverlayView alloc] initWithFrame:hostView.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.accessibilityIdentifier = @"amethyst-intro";
    overlay.onDismiss = completion;
    [hostView addSubview:overlay];
    [hostView bringSubviewToFront:overlay];

    // Modern opening screen: deep Amethyst-purple gradient, the app
    // icon as a rounded Liquid Glass-style tile with a soft glow,
    // the name in a rounded font and a small glass version pill.
    // (The old square icon inside a thin ring on flat black is gone.)
    CAGradientLayer *gradient = [CAGradientLayer layer];
    gradient.frame = overlay.bounds;
    gradient.colors = @[
        (id)[UIColor colorWithRed:43/255.0 green:16/255.0 blue:84/255.0 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:18/255.0 green:8/255.0 blue:38/255.0 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:8/255.0 green:4/255.0 blue:20/255.0 alpha:1.0].CGColor,
    ];
    gradient.locations = @[@0.0, @0.55, @1.0];
    gradient.startPoint = CGPointMake(0.5, 0.0);
    gradient.endPoint = CGPointMake(0.5, 1.0);
    [overlay.layer addSublayer:gradient];

    // Soft accent glow behind the icon tile.
    UIView *glow = [[UIView alloc] init];
    glow.backgroundColor = [getAccentColor() colorWithAlphaComponent:0.45];
    glow.layer.cornerRadius = 90;
    glow.layer.shadowColor = getAccentColor().CGColor;
    glow.layer.shadowRadius = 60;
    glow.layer.shadowOpacity = 0.9;
    glow.layer.shadowOffset = CGSizeZero;
    glow.alpha = 0;
    glow.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:glow];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:overlay action:@selector(dismissIntro)];
    [overlay addGestureRecognizer:tap];

    UIImage *logo = [UIImage imageNamed:@"AppLogo"] ?:
        [UIImage imageNamed:@"AppIcon-Light60x60@2x"];
    UIImageView *logoView = [[UIImageView alloc] initWithImage:logo];
    logoView.contentMode = UIViewContentModeScaleAspectFill;
    logoView.layer.cornerRadius = 34;
    logoView.layer.cornerCurve = kCACornerCurveContinuous;
    logoView.clipsToBounds = YES;
    logoView.layer.borderWidth = 1;
    logoView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
    logoView.translatesAutoresizingMaskIntoConstraints = NO;
    logoView.alpha = 0;
    logoView.transform = CGAffineTransformMakeScale(0.8, 0.8);
    [overlay addSubview:logoView];

    UILabel *nameLabel = [[UILabel alloc] init];
    nameLabel.text = @"Amethyst";
    UIFontDescriptor *rounded = [[UIFontDescriptor preferredFontDescriptorWithTextStyle:UIFontTextStyleLargeTitle]
        fontDescriptorWithDesign:UIFontDescriptorSystemDesignRounded];
    nameLabel.font = [UIFont fontWithDescriptor:rounded size:38];
    nameLabel.textColor = UIColor.whiteColor;
    nameLabel.textAlignment = NSTextAlignmentCenter;
    nameLabel.alpha = 0;
    nameLabel.transform = CGAffineTransformMakeTranslation(0, 10);
    nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:nameLabel];

    // Glass version pill under the name.
    UIVisualEffect *pillEffect = nil;
    Class glassEffectClass = NSClassFromString(@"UIGlassEffect");
    if (glassEffectClass) {
        pillEffect = [glassEffectClass effectWithStyle:0];
        [(id)pillEffect setValue:[getAccentColor() colorWithAlphaComponent:0.35]
                           forKey:@"tintColor"];
    } else {
        pillEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    }
    UIVisualEffectView *versionPill = [[UIVisualEffectView alloc] initWithEffect:pillEffect];
    versionPill.layer.cornerRadius = 15;
    versionPill.layer.cornerCurve = kCACornerCurveContinuous;
    versionPill.clipsToBounds = YES;
    versionPill.alpha = 0;
    versionPill.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:versionPill];
    UILabel *versionLabel = [[UILabel alloc] init];
    NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"";
    versionLabel.text = [NSString stringWithFormat:@"Version %@", version];
    versionLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    versionLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.9];
    versionLabel.textAlignment = NSTextAlignmentCenter;
    versionLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [versionPill.contentView addSubview:versionLabel];

    [NSLayoutConstraint activateConstraints:@[
        [glow.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [glow.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor constant:-52],
        [glow.widthAnchor constraintEqualToConstant:180],
        [glow.heightAnchor constraintEqualToConstant:180],
        [logoView.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [logoView.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor constant:-52],
        [logoView.widthAnchor constraintEqualToConstant:136],
        [logoView.heightAnchor constraintEqualToConstant:136],
        [nameLabel.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [nameLabel.topAnchor constraintEqualToAnchor:logoView.bottomAnchor constant:26],
        [versionPill.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [versionPill.topAnchor constraintEqualToAnchor:nameLabel.bottomAnchor constant:14],
        [versionPill.heightAnchor constraintEqualToConstant:30],
        [versionLabel.leadingAnchor constraintEqualToAnchor:versionPill.contentView.leadingAnchor constant:16],
        [versionLabel.trailingAnchor constraintEqualToAnchor:versionPill.contentView.trailingAnchor constant:-16],
        [versionLabel.centerYAnchor constraintEqualToAnchor:versionPill.contentView.centerYAnchor],
    ]];

    [UIView animateWithDuration:0.7 delay:0
         usingSpringWithDamping:0.72 initialSpringVelocity:0.6
                        options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        logoView.alpha = 1;
        logoView.transform = CGAffineTransformIdentity;
        glow.alpha = 0.55;
        nameLabel.alpha = 1;
        nameLabel.transform = CGAffineTransformIdentity;
        versionPill.alpha = 1;
    } completion:nil];

    // Never hold the menu hostage: gone by ~1.3s even without a tap.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.05 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [overlay dismissIntro];
    });
}

// UI sounds are tiny tones generated in code (no bundled audio files),
// played through an ambient, mix-with-others session: the silent switch
// is respected and other audio is never interrupted. If the game has
// already claimed a playback/record session we stay silent rather than
// touching its audio configuration. Default: ON, kept very subtle.
static NSData *AMToneWAVData(NSArray<NSNumber *> *frequencies, NSTimeInterval noteDuration) {
    const int sampleRate = 22050;
    NSUInteger framesPerNote = (NSUInteger)(sampleRate * noteDuration);
    NSUInteger totalFrames = framesPerNote * frequencies.count;
    NSMutableData *data = [NSMutableData dataWithLength:44 + totalFrames * 2];
    uint8_t *bytes = data.mutableBytes;
    memcpy(bytes, "RIFF", 4);
    uint32_t chunkSize = (uint32_t)(36 + totalFrames * 2);
    memcpy(bytes + 4, &chunkSize, 4);
    memcpy(bytes + 8, "WAVEfmt ", 8);
    uint32_t subchunk = 16, byteRate = sampleRate * 2;
    uint16_t audioFormat = 1, channels = 1, blockAlign = 2, bitsPerSample = 16;
    memcpy(bytes + 16, &subchunk, 4);
    memcpy(bytes + 20, &audioFormat, 2);
    memcpy(bytes + 22, &channels, 2);
    memcpy(bytes + 24, &sampleRate, 4);
    memcpy(bytes + 28, &byteRate, 4);
    memcpy(bytes + 32, &blockAlign, 2);
    memcpy(bytes + 34, &bitsPerSample, 2);
    memcpy(bytes + 36, "data", 4);
    uint32_t dataSize = (uint32_t)(totalFrames * 2);
    memcpy(bytes + 40, &dataSize, 4);
    int16_t *samples = (int16_t *)(bytes + 44);
    for (NSUInteger note = 0; note < frequencies.count; note++) {
        double frequency = frequencies[note].doubleValue;
        for (NSUInteger i = 0; i < framesPerNote; i++) {
            double t = (double)i / sampleRate;
            double progress = (double)i / framesPerNote;
            double envelope = sin(M_PI * progress); // soft attack + decay
            samples[note * framesPerNote + i] =
                (int16_t)(sin(2 * M_PI * frequency * t) * envelope * 9000);
        }
    }
    return data;
}

static void AMPlayUISound(NSString *name, NSArray<NSNumber *> *frequencies,
                          NSTimeInterval noteDuration, float volume) {
    if (!getPrefBool(@"general.ui_sounds")) return;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    // Never compete with audio that is already playing (e.g. the game);
    // otherwise the ambient + mix-with-others session below is safe and
    // respects the silent switch.
    if (session.isOtherAudioPlaying) return;
    static NSMutableDictionary<NSString *, AVAudioPlayer *> *players;
    static NSDate *lastPlayed;
    if (lastPlayed && [NSDate.date timeIntervalSinceDate:lastPlayed] < 0.06) return;
    lastPlayed = NSDate.date;
    if (!players) players = [NSMutableDictionary dictionary];
    AVAudioPlayer *player = players[name];
    if (!player) {
        player = [[AVAudioPlayer alloc] initWithData:AMToneWAVData(frequencies, noteDuration)
                                               error:nil];
        if (!player) return;
        player.volume = volume;
        [player prepareToPlay];
        players[name] = player;
    }
    [session setCategory:AVAudioSessionCategoryAmbient
             withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    [session setActive:YES error:nil];
    [player stop];
    player.currentTime = 0;
    [player play];
}

void playUITapSound(void)     { AMPlayUISound(@"tap", @[@880], 0.055, 0.35); }
void playUISuccessSound(void) { AMPlayUISound(@"success", @[@784, @1175], 0.09, 0.45); }
void playUIErrorSound(void)   { AMPlayUISound(@"error", @[@311, @233], 0.11, 0.45); }

// Subtle haptics only: light impact for Play, selection tick for
// selection changes, success/error notification for outcomes. The
// Settings toggle (and the existing in-game disable-haptics option)
// both turn these off.
static BOOL AMHapticsEnabled(void) {
    return getPrefBool(@"general.haptics") && !getPrefBool(@"control.disable_haptics");
}
void playUISelectionHaptic(void) {
    if (!AMHapticsEnabled()) return;
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
}
void playUIPlayHaptic(void) {
    if (!AMHapticsEnabled()) return;
    [[[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
}
void playUISuccessHaptic(void) {
    if (!AMHapticsEnabled()) return;
    [[[UINotificationFeedbackGenerator alloc] init]
        notificationOccurred:UINotificationFeedbackTypeSuccess];
}
void playUIErrorHaptic(void) {
    if (!AMHapticsEnabled()) return;
    [[[UINotificationFeedbackGenerator alloc] init]
        notificationOccurred:UINotificationFeedbackTypeError];
}

#pragma mark Built-in wallpapers

// Minecraft-style blocky landscapes drawn in code at pick time, so the
// library costs zero bundle size. Applying one writes the same
// custom_background.jpg a picked photo uses, so the split-view
// background, blur overlay and remove/reset flow all work unchanged.
static UIColor *AMColor(uint32_t rgb) {
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0 alpha:1.0];
}

static NSDictionary<NSString *, NSDictionary *> *AMWallpaperPalettes(void) {
    static NSDictionary *palettes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        palettes = @{
            @"amethyst_geode": @{@"title": @"Amethyst Geode", @"style": @"geode",
                @"skyTop": @0x1B0F33, @"skyBottom": @0x4B2A85, @"far": @0x2E1B57,
                @"top": @0x7B4BC4, @"ground": @0x3A2566, @"deep": @0x241743,
                @"accent": @0xC39BFF, @"celestial": @0xE8D9FF, @"stars": @YES},
            @"grassy_plains": @{@"title": @"Grassy Plains", @"style": @"plains",
                @"skyTop": @0x5FA8E8, @"skyBottom": @0xBFE3FF, @"far": @0x6FA86B,
                @"top": @0x58B13C, @"ground": @0x8A5A33, @"deep": @0x5E3D22,
                @"accent": @0x2E7D32, @"celestial": @0xFFF3B0, @"stars": @NO},
            @"sunset_mesa": @{@"title": @"Sunset Mesa", @"style": @"mesa",
                @"skyTop": @0x3D2C63, @"skyBottom": @0xF28C4B, @"far": @0x9C4A2F,
                @"top": @0xD97742, @"ground": @0xB85C33, @"deep": @0x7E3B20,
                @"accent": @0xF4C95D, @"celestial": @0xFFD166, @"stars": @NO},
            @"snowy_peaks": @{@"title": @"Snowy Peaks", @"style": @"snow",
                @"skyTop": @0x2C4A73, @"skyBottom": @0xA8C8E8, @"far": @0x7E97B5,
                @"top": @0xF4F8FC, @"ground": @0x8B8F96, @"deep": @0x565B63,
                @"accent": @0x2F5D50, @"celestial": @0xFFFFFF, @"stars": @YES},
            @"the_nether": @{@"title": @"The Nether", @"style": @"nether",
                @"skyTop": @0x2B0605, @"skyBottom": @0x6E1408, @"far": @0x4A0E08,
                @"top": @0x8C2B1B, @"ground": @0x6E1F14, @"deep": @0x471208,
                @"accent": @0xFF8C1A, @"celestial": @0xFFB347, @"stars": @NO},
            @"the_end": @{@"title": @"The End", @"style": @"end",
                @"skyTop": @0x05030F, @"skyBottom": @0x1B1035, @"far": @0x2A1E4A,
                @"top": @0xE3E0A8, @"ground": @0xC9C48A, @"deep": @0x8F8A5E,
                @"accent": @0xB565D8, @"celestial": @0xF5F0FF, @"stars": @YES},
        };
    });
    return palettes;
}

NSArray<NSDictionary *> *bundledWallpapers(void) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *wallpaperID in @[@"amethyst_geode", @"grassy_plains",
                                     @"sunset_mesa", @"snowy_peaks",
                                     @"the_nether", @"the_end"]) {
        [result addObject:@{@"id": wallpaperID,
                            @"title": AMWallpaperPalettes()[wallpaperID][@"title"]}];
    }
    return result;
}

NSString *getBundledWallpaperID(void) {
    NSString *wallpaperID = getPrefObject(@"general.wallpaper_id");
    return [wallpaperID isKindOfClass:NSString.class] ? wallpaperID : @"";
}

UIImage *bundledWallpaperImage(NSString *wallpaperID, CGSize size) {
    NSDictionary *palette = AMWallpaperPalettes()[wallpaperID];
    if (!palette || size.width < 8 || size.height < 8) return nil;
    static NSMutableDictionary<NSString *, UIImage *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *cacheKey = [NSString stringWithFormat:@"%@-%.0fx%.0f",
                          wallpaperID, size.width, size.height];
    UIImage *cached = cache[cacheKey];
    if (cached) return cached;
    if (cache.count > 24) [cache removeAllObjects];

    // Deterministic per-wallpaper randomness so previews match the
    // applied background and re-renders look identical.
    __block uint32_t seed = 2166136261u;
    for (NSUInteger i = 0; i < wallpaperID.length; i++) {
        seed = (seed ^ [wallpaperID characterAtIndex:i]) * 16777619u;
    }
    uint32_t (^nextRandom)(void) = ^{
        seed = seed * 1664525u + 1013904223u;
        return seed >> 8;
    };

    UIGraphicsImageRendererFormat *format =
        [[UIGraphicsImageRendererFormat alloc] init];
    format.scale = 1;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef ctx = context.CGContext;
        CGFloat width = size.width, height = size.height;
        NSString *style = palette[@"style"];

        // Sky gradient.
        CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
        NSArray *skyColors = @[(id)AMColor([palette[@"skyTop"] unsignedIntValue]).CGColor,
                               (id)AMColor([palette[@"skyBottom"] unsignedIntValue]).CGColor];
        CGGradientRef gradient = CGGradientCreateWithColors(colorSpace,
            (__bridge CFArrayRef)skyColors, NULL);
        CGContextDrawLinearGradient(ctx, gradient, CGPointZero,
                                    CGPointMake(0, height), 0);
        CGGradientRelease(gradient);
        CGColorSpaceRelease(colorSpace);

        CGFloat block = width / 24.0;

        if ([palette[@"stars"] boolValue]) {
            [UIColor.whiteColor setFill];
            for (int i = 0; i < 90; i++) {
                CGFloat starSize = MAX(2, block * 0.12) * (1 + nextRandom() % 2);
                CGContextFillRect(ctx, CGRectMake(nextRandom() % (uint32_t)width,
                    nextRandom() % (uint32_t)(height * 0.55), starSize, starSize));
            }
        }

        // Square sun/moon with a soft blocky glow.
        UIColor *celestial = AMColor([palette[@"celestial"] unsignedIntValue]);
        CGRect orb = CGRectMake(width * 0.68, height * 0.10, block * 3, block * 3);
        [[celestial colorWithAlphaComponent:0.25] setFill];
        CGContextFillRect(ctx, CGRectInset(orb, -block * 0.7, -block * 0.7));
        [celestial setFill];
        CGContextFillRect(ctx, orb);

        // Far blocky hills/mountains.
        [AMColor([palette[@"far"] unsignedIntValue]) setFill];
        for (CGFloat x = 0; x < width; x += block) {
            CGFloat hillTop = height * (0.52 + 0.10 * sin(x / width * 5.0 + seed % 7)
                                        + (nextRandom() % 100) / 100.0 * 0.04);
            CGContextFillRect(ctx, CGRectMake(x, hillTop, block + 1, height - hillTop));
        }

        // Main terrain: one top block, then ground, then deep stone,
        // each speckled like Minecraft block textures.
        UIColor *topColor = AMColor([palette[@"top"] unsignedIntValue]);
        UIColor *groundColor = AMColor([palette[@"ground"] unsignedIntValue]);
        UIColor *deepColor = AMColor([palette[@"deep"] unsignedIntValue]);
        NSMutableArray<NSNumber *> *surfaceY = [NSMutableArray array];
        for (CGFloat x = 0; x < width; x += block) {
            CGFloat surface = height * (0.68 + 0.07 * sin(x / width * 4.0 + 1.3)
                                        + (nextRandom() % 100) / 100.0 * 0.03);
            surface = floor(surface / block) * block;
            [surfaceY addObject:@(surface)];
            for (CGFloat y = surface; y < height; y += block) {
                UIColor *base = y < surface + block ? topColor
                    : (y < surface + block * 4 ? groundColor : deepColor);
                [base setFill];
                CGContextFillRect(ctx, CGRectMake(x, y, block + 1, block + 1));
                // Pixel speckles.
                for (int s = 0; s < 7; s++) {
                    CGFloat shade = (nextRandom() % 2) ? 0.82 : 1.14;
                    CGFloat r, g, b, a;
                    if ([base getRed:&r green:&g blue:&b alpha:&a]) {
                        [[UIColor colorWithRed:MIN(1, r * shade)
                                         green:MIN(1, g * shade)
                                          blue:MIN(1, b * shade) alpha:1] setFill];
                    }
                    CGFloat pixel = block / 4;
                    CGContextFillRect(ctx, CGRectMake(
                        x + (nextRandom() % 4) * pixel,
                        y + (nextRandom() % 4) * pixel, pixel, pixel));
                }
            }
        }

        UIColor *accent = AMColor([palette[@"accent"] unsignedIntValue]);
        if ([style isEqualToString:@"plains"] || [style isEqualToString:@"snow"]) {
            // Blocky trees: trunk column + leaf cube cluster.
            for (int tree = 0; tree < 4; tree++) {
                NSUInteger column = 2 + nextRandom() % 20;
                if (column >= surfaceY.count) continue;
                CGFloat x = column * block;
                CGFloat groundY = surfaceY[column].doubleValue;
                [AMColor(0x5E3D22) setFill];
                CGContextFillRect(ctx, CGRectMake(x + block * 0.35, groundY - block * 2,
                                                  block * 0.3, block * 2));
                [accent setFill];
                CGContextFillRect(ctx, CGRectMake(x - block * 0.6, groundY - block * 3.6,
                                                  block * 2.2, block * 1.8));
                if ([style isEqualToString:@"snow"]) {
                    [UIColor.whiteColor setFill];
                    CGContextFillRect(ctx, CGRectMake(x - block * 0.6, groundY - block * 3.6,
                                                      block * 2.2, block * 0.35));
                }
            }
        } else if ([style isEqualToString:@"geode"] || [style isEqualToString:@"end"]) {
            // Amethyst crystals: tall diamonds with a bright core.
            for (int crystal = 0; crystal < 7; crystal++) {
                NSUInteger column = 1 + nextRandom() % 22;
                if (column >= surfaceY.count) continue;
                CGFloat x = column * block + block / 2;
                CGFloat groundY = surfaceY[column].doubleValue;
                CGFloat crystalHeight = block * (1.6 + (nextRandom() % 100) / 45.0);
                CGFloat crystalWidth = block * 0.55;
                UIBezierPath *diamond = [UIBezierPath bezierPath];
                [diamond moveToPoint:CGPointMake(x, groundY - crystalHeight)];
                [diamond addLineToPoint:CGPointMake(x + crystalWidth / 2, groundY - crystalHeight * 0.35)];
                [diamond addLineToPoint:CGPointMake(x, groundY)];
                [diamond addLineToPoint:CGPointMake(x - crystalWidth / 2, groundY - crystalHeight * 0.35)];
                [diamond closePath];
                [accent setFill];
                [diamond fill];
                [[UIColor.whiteColor colorWithAlphaComponent:0.55] setFill];
                CGContextFillRect(ctx, CGRectMake(x - crystalWidth * 0.08,
                    groundY - crystalHeight * 0.8, crystalWidth * 0.16,
                    crystalHeight * 0.5));
            }
        } else if ([style isEqualToString:@"nether"]) {
            // Lava pool along the bottom with bright speckles.
            for (CGFloat x = 0; x < width; x += block) {
                [AMColor(0xE85D04) setFill];
                CGContextFillRect(ctx, CGRectMake(x, height - block * 1.4, block + 1, block * 1.4));
                [AMColor(0xFFC300) setFill];
                for (int s = 0; s < 4; s++) {
                    CGFloat pixel = block / 4;
                    CGContextFillRect(ctx, CGRectMake(x + (nextRandom() % 4) * pixel,
                        height - block * 1.4 + (nextRandom() % 5) * pixel, pixel, pixel));
                }
            }
        } else if ([style isEqualToString:@"mesa"]) {
            // Cacti silhouettes.
            for (int cactus = 0; cactus < 3; cactus++) {
                NSUInteger column = 2 + nextRandom() % 20;
                if (column >= surfaceY.count) continue;
                CGFloat x = column * block;
                CGFloat groundY = surfaceY[column].doubleValue;
                [AMColor(0x2E6B34) setFill];
                CGContextFillRect(ctx, CGRectMake(x + block * 0.3, groundY - block * 2.2,
                                                  block * 0.4, block * 2.2));
                CGContextFillRect(ctx, CGRectMake(x - block * 0.1, groundY - block * 1.7,
                                                  block * 0.4, block * 0.3));
                CGContextFillRect(ctx, CGRectMake(x - block * 0.1, groundY - block * 2.0,
                                                  block * 0.3, block * 0.6));
            }
        }
    }];
    if (image) cache[cacheKey] = image;
    return image;
}

BOOL applyBundledWallpaper(NSString *wallpaperID) {
    UIImage *image = bundledWallpaperImage(wallpaperID, CGSizeMake(1080, 1920));
    NSData *jpeg = image ? UIImageJPEGRepresentation(image, 0.85) : nil;
    NSString *path = getCustomBackgroundPath();
    if (!jpeg || !path ||
        ![jpeg writeToFile:path options:NSDataWritingAtomic error:nil]) {
        playUIErrorSound();
        playUIErrorHaptic();
        return NO;
    }
    setPrefBool(@"general.custom_background", YES);
    setPrefObject(@"general.wallpaper_id", wallpaperID);
    applyCustomTheme();
    playUISuccessSound();
    playUISuccessHaptic();
    return YES;
}

void clearCustomBackground(void) {
    NSString *path = getCustomBackgroundPath();
    if (path) {
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    }
    setPrefBool(@"general.custom_background", NO);
    setPrefObject(@"general.wallpaper_id", @"");
    applyCustomTheme();
}

#pragma mark Latest-release news

static NSString *AMNewsPlainNotes(NSString *body) {
    if (![body isKindOfClass:NSString.class] || !body.length) return @"";
    NSMutableString *text = body.mutableCopy;
    // Drop markdown images/links' targets, headings, emphasis and code.
    NSArray<NSString *> *patterns = @[
        @"!\\[[^\\]]*\\]\\([^)]*\\)",
        @"\\[([^\\]]+)\\]\\([^)]*\\)",
        @"[#>*`_~]+",
        @"https?://\\S+",
    ];
    for (NSString *pattern in patterns) {
        NSRegularExpression *regex =
            [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
        NSString *template = [pattern hasPrefix:@"\\["] ? @"$1" : @" ";
        [regex replaceMatchesInString:text options:0
                                range:NSMakeRange(0, text.length)
                         withTemplate:template];
    }
    NSArray<NSString *> *words = [text componentsSeparatedByCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    words = [words filteredArrayUsingPredicate:
        [NSPredicate predicateWithFormat:@"length > 0"]];
    NSString *joined = [words componentsJoinedByString:@" "];
    if (joined.length > 180) {
        joined = [[joined substringToIndex:177]
            stringByAppendingString:@"…"];
    }
    return joined;
}

void dismissLatestReleaseNews(NSString *tag) {
    if (tag.length) {
        setPrefObject(@"general.news_dismissed_tag", tag);
    }
}

void fetchLatestReleaseNews(void (^completion)(NSDictionary *news)) {
    if (!completion) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSDictionary *cached = [defaults dictionaryForKey:@"amethyst.news.cache"];
    if (cached.count) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(cached); });
    }
    NSDate *fetchedAt = [defaults objectForKey:@"amethyst.news.fetchedAt"];
    if (cached.count && fetchedAt &&
        [NSDate.date timeIntervalSinceDate:fetchedAt] < 3600) {
        return; // cache is fresh enough; never slow startup for news
    }
    static BOOL fetchInFlight = NO;
    if (fetchInFlight) return;
    fetchInFlight = YES;

    NSURL *url = [NSURL URLWithString:
        @"https://api.github.com/repos/Ayan4k/Amethyst-iOS/releases/latest"];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:10];
    [request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"Amethyst-iOS" forHTTPHeaderField:@"User-Agent"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        fetchInFlight = NO;
        if (error || !data) return; // offline: cached card (or none) stays
        NSDictionary *release = [NSJSONSerialization JSONObjectWithData:data
                                                                options:0 error:nil];
        if (![release isKindOfClass:NSDictionary.class]) return;
        NSString *tag = release[@"tag_name"];
        NSString *page = release[@"html_url"];
        if (![tag isKindOfClass:NSString.class] || !tag.length ||
            ![page isKindOfClass:NSString.class] ||
            ![page hasPrefix:@"https://github.com/Ayan4k/Amethyst-iOS/"]) {
            return;
        }
        NSString *title = release[@"name"];
        if (![title isKindOfClass:NSString.class] || !title.length) {
            title = [NSString stringWithFormat:@"Amethyst %@", tag];
        }
        NSString *dateText = @"";
        NSString *published = release[@"published_at"];
        if ([published isKindOfClass:NSString.class]) {
            NSDateFormatter *parser = [[NSDateFormatter alloc] init];
            parser.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            parser.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
            parser.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
            NSDate *date = [parser dateFromString:published];
            if (date) {
                NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
                formatter.dateStyle = NSDateFormatterMediumStyle;
                formatter.timeStyle = NSDateFormatterNoStyle;
                dateText = [formatter stringFromDate:date];
            }
        }
        NSDictionary *news = @{
            @"tag": tag,
            @"title": title,
            @"date": dateText,
            @"notes": AMNewsPlainNotes(release[@"body"]),
            @"url": page,
        };
        [defaults setObject:news forKey:@"amethyst.news.cache"];
        [defaults setObject:NSDate.date forKey:@"amethyst.news.fetchedAt"];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(news); });
    }] resume];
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

// Liquid Glass card (iOS 26+ UIGlassEffect via runtime lookup so older
// SDKs still compile; falls back to a thin material blur).
- (UIVisualEffectView *)glassCardWithTint:(UIColor *)tint cornerRadius:(CGFloat)radius {
    UIVisualEffect *effect = nil;
    Class glassEffectClass = NSClassFromString(@"UIGlassEffect");
    if (glassEffectClass) {
        effect = [glassEffectClass effectWithStyle:0];
        if (tint) [(id)effect setValue:tint forKey:@"tintColor"];
        [(id)effect setValue:@YES forKey:@"interactive"];
    } else {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
    }
    UIVisualEffectView *card = [[UIVisualEffectView alloc] initWithEffect:effect];
    card.layer.cornerRadius = radius;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.clipsToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    return card;
}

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

    UIVisualEffectView *row = [self glassCardWithTint:nil cornerRadius:20];
    UIView *content = row.contentView;
    [content addSubview:iconView];
    [content addSubview:textStack];
    [NSLayoutConstraint activateConstraints:@[
        [iconView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [iconView.topAnchor constraintEqualToAnchor:content.topAnchor constant:16],
        [iconView.widthAnchor constraintEqualToConstant:28],
        [iconView.heightAnchor constraintEqualToConstant:28],
        [textStack.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:12],
        [textStack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [textStack.topAnchor constraintEqualToAnchor:content.topAnchor constant:14],
        [textStack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-14],
    ]];
    return row;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // Liquid Glass sheet: clear background with a full-bleed glass
    // backdrop so the launcher (and the snow) shows through softly.
    self.view.backgroundColor = UIColor.clearColor;
    UIVisualEffectView *backdrop = [self glassCardWithTint:
        [getAccentColor() colorWithAlphaComponent:0.12] cornerRadius:0];
    [self.view addSubview:backdrop];
    [NSLayoutConstraint activateConstraints:@[
        [backdrop.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [backdrop.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [backdrop.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [backdrop.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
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
    iconView.layer.cornerRadius = 22;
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
    continueButton.backgroundColor = UIColor.clearColor;
    [continueButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    continueButton.translatesAutoresizingMaskIntoConstraints = NO;
    [continueButton.heightAnchor constraintEqualToConstant:56].active = YES;
    [continueButton addTarget:self action:@selector(dismissWhatsNew)
             forControlEvents:UIControlEventTouchUpInside];
    UIVisualEffectView *continueGlass = [self glassCardWithTint:
        [getAccentColor() colorWithAlphaComponent:0.65] cornerRadius:28];
    continueGlass.userInteractionEnabled = NO;
    [self.view addSubview:continueGlass];
    [self.view addSubview:continueButton];
    [NSLayoutConstraint activateConstraints:@[
        [continueGlass.leadingAnchor constraintEqualToAnchor:continueButton.leadingAnchor],
        [continueGlass.trailingAnchor constraintEqualToAnchor:continueButton.trailingAnchor],
        [continueGlass.topAnchor constraintEqualToAnchor:continueButton.topAnchor],
        [continueGlass.bottomAnchor constraintEqualToAnchor:continueButton.bottomAnchor],
    ]];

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
