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
    // the whole theme, snow included, fully off.
    return getPrefBool(@"general.christmas_theme");
}

UIColor *getAccentColor(void) {
    // A user-picked custom colour always wins. Otherwise the Christmas
    // theme swaps the default Amethyst purple for a festive red.
    UIColor *custom = getCustomAccentColor();
    if (custom) return custom;
    if (isChristmasThemeEnabled()) {
        return [UIColor colorWithRed:198/255.0 green:32/255.0 blue:39/255.0 alpha:1.0];
    }
    return [UIColor colorWithRed:121/255.0 green:56/255.0 blue:162/255.0 alpha:1.0];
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
    // Custom colour wins; Christmas red tints the window when no custom
    // colour is set; nil restores the system default tint.
    UIColor *accent = getCustomAccentColor() ?:
        (isChristmasThemeEnabled() ? getAccentColor() : nil);
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            window.tintColor = accent; // nil restores the system default tint
        }
    }
    [NSNotificationCenter.defaultCenter postNotificationName:LauncherThemeDidChangeNotification object:nil];
}

static char kThemeOriginalBackgroundKey;

void applyCustomBackgroundToViewTree(UIView *root) {
    if (!root) return;
    BOOL custom = hasCustomBackground();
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
