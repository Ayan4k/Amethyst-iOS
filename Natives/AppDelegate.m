#import "AppDelegate.h"
#import "SceneDelegate.h"
#import "LauncherNavigationController.h"
#import "LauncherSplitViewController.h"
#import "PLProfiles.h"
#import "SurfaceViewController.h"
#import "UIKit+hook.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

// SurfaceViewController
extern dispatch_group_t fatalExitGroup;

// Quick action types. The static one is declared in Info.plist
// (UIApplicationShortcutItems); the dynamic one is rebuilt whenever the
// selected profile changes so its title is the last selected profile name.
static NSString *const AMShortcutTypePlay = @"org.angelauramc.amethyst.play";
static NSString *const AMShortcutTypePlayProfile = @"org.angelauramc.amethyst.playProfile";

// Shared data for the home screen widget (Widget/AmethystWidget.swift reads
// exactly these keys). The suite only becomes truly shared once both the app
// and the widget extension carry the app-group entitlement; until that
// wiring lands (see Widget/README.md for why it is not in the sideload /
// LiveContainer build yet) the values are also mirrored into the standard
// defaults, so nothing here can break the current install paths.
static NSString *const AMWidgetAppGroup = @"group.org.angelauramc.amethyst";
static NSString *const AMWidgetKeyLastProfileName = @"amethyst.widget.lastProfileName";
static NSString *const AMWidgetKeyRecentlyPlayedProfileName = @"amethyst.widget.recentlyPlayedProfileName";
static NSString *const AMWidgetKeyLastProfilePlaytimeSeconds = @"amethyst.widget.lastProfilePlaytimeSeconds";
static NSString *const AMWidgetKeyTotalPlaytimeSeconds = @"amethyst.widget.totalPlaytimeSeconds";
static NSString *const AMWidgetKeyPlaytimeEnabled = @"amethyst.widget.playtimeEnabled";
static NSString *const AMWidgetKeyUpdatedAt = @"amethyst.widget.updatedAt";

@implementation AppDelegate

#pragma mark - Quick actions / deep links

+ (LauncherNavigationController *)launcherNavigationController {
    UIViewController *root = UIWindow.mainWindow.rootViewController;
    if ([root isKindOfClass:LauncherNavigationController.class]) {
        return (LauncherNavigationController *)root;
    }
    if ([root isKindOfClass:UISplitViewController.class]) {
        for (UIViewController *vc in ((UISplitViewController *)root).viewControllers) {
            if ([vc isKindOfClass:LauncherNavigationController.class]) {
                return (LauncherNavigationController *)vc;
            }
        }
    }
    return nil;
}

// A cold launch from a quick action/deep link can arrive before the split
// view has built its detail controller, so keep the request and retry for a
// few seconds instead of dropping it.
static NSString *pendingPlayProfileName;
static BOOL hasPendingPlayRequest;
static int pendingPlayRetriesLeft;

+ (void)processPendingPlayRequest {
    if (!hasPendingPlayRequest) {
        return;
    }
    if (SurfaceViewController.isRunning) {
        NSLog(@"[ExternalPlay] Game already running, foreground only");
        hasPendingPlayRequest = NO;
        pendingPlayProfileName = nil;
        return;
    }
    LauncherNavigationController *nav = [self launcherNavigationController];
    if (!nav) {
        if (pendingPlayRetriesLeft-- > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [AppDelegate processPendingPlayRequest];
            });
        } else {
            NSLog(@"[ExternalPlay] Launcher UI never appeared, dropping Play request");
            hasPendingPlayRequest = NO;
            pendingPlayProfileName = nil;
        }
        return;
    }
    NSString *profileName = pendingPlayProfileName;
    hasPendingPlayRequest = NO;
    pendingPlayProfileName = nil;
    [nav playProfileFromExternalRequest:profileName];
}

+ (void)requestPlayProfileNamed:(NSString *)profileName {
    // The same tap can be reported twice on some launch paths (launch
    // options plus scene connection options, app delegate plus scene
    // delegate). One Play per tap: ignore an identical request that lands
    // within two seconds of the previous one.
    static NSDate *lastRequestAt;
    static NSString *lastRequestKey;
    NSString *key = profileName ?: @"";
    NSDate *now = [NSDate date];
    if (lastRequestAt && [key isEqualToString:lastRequestKey] &&
        [now timeIntervalSinceDate:lastRequestAt] < 2.0) {
        NSLog(@"[ExternalPlay] Ignoring duplicate Play request for profile %@", key);
        return;
    }
    lastRequestAt = now;
    lastRequestKey = key;

    NSLog(@"[ExternalPlay] Play requested for profile %@",
          profileName.length ? profileName : @"(last selected)");
    pendingPlayProfileName = profileName;
    hasPendingPlayRequest = YES;
    pendingPlayRetriesLeft = 10;
    [self processPendingPlayRequest];
}

+ (BOOL)handleShortcutItem:(UIApplicationShortcutItem *)shortcutItem {
    if (!shortcutItem) {
        return NO;
    }
    NSString *profileName = nil;
    if ([shortcutItem.type isEqualToString:AMShortcutTypePlayProfile]) {
        id value = shortcutItem.userInfo[@"profileName"];
        if ([value isKindOfClass:NSString.class]) {
            profileName = value;
        }
    } else if (![shortcutItem.type isEqualToString:AMShortcutTypePlay]) {
        NSLog(@"[ExternalPlay] Unknown shortcut type %@", shortcutItem.type);
        return NO;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [AppDelegate requestPlayProfileNamed:profileName];
    });
    return YES;
}

// amethyst://play                  Play the last selected profile
// amethyst://play?profile=<name>   Play a named profile
// amethyst://play/<name>           Same, path form (percent-encoded)
// amethyst://profiles              Just open the app (widget fallback tap)
+ (BOOL)handleOpenURL:(NSURL *)url {
    if (![url.scheme.lowercaseString isEqualToString:@"amethyst"]) {
        return NO;
    }
    NSString *host = url.host.lowercaseString ?: @"";
    if ([host isEqualToString:@"profiles"] || host.length == 0) {
        NSLog(@"[ExternalPlay] Deep link %@, foreground only", url.absoluteString);
        return YES;
    }
    if (![host isEqualToString:@"play"]) {
        NSLog(@"[ExternalPlay] Unknown deep link %@", url.absoluteString);
        return NO;
    }
    NSString *profileName = nil;
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    for (NSURLQueryItem *item in components.queryItems) {
        if ([item.name isEqualToString:@"profile"] && item.value.length) {
            profileName = item.value;
            break;
        }
    }
    if (!profileName.length) {
        // Path form: /<profile name>, percent-decoded by NSURL.
        NSString *path = url.path;
        if ([path hasPrefix:@"/"]) {
            path = [path substringFromIndex:1];
        }
        if (path.length) {
            profileName = path;
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [AppDelegate requestPlayProfileNamed:profileName];
    });
    return YES;
}

#pragma mark - Dynamic shortcut + widget data

+ (void)refreshDynamicShortcutAndWidgetData {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [AppDelegate refreshDynamicShortcutAndWidgetData];
        });
        return;
    }
    if (!getenv("GAME_DIR")) {
        // PLProfiles reads launcher_profiles.json from GAME_DIR; main.m sets
        // it before UIApplicationMain, so this only guards exotic entries.
        return;
    }

    PLProfiles *profiles = PLProfiles.current;
    NSString *selectedName = profiles.selectedProfileName;
    NSDictionary *selectedProfile = profiles.selectedProfile;
    if (![selectedProfile isKindOfClass:NSDictionary.class]) {
        selectedProfile = nil;
        selectedName = nil;
    }

    // Dynamic quick action titled with the last selected profile. The
    // static "Play" item from Info.plist stays alongside it.
    if (selectedName.length) {
        UIApplicationShortcutIcon *icon =
            [UIApplicationShortcutIcon iconWithType:UIApplicationShortcutIconTypePlay];
        UIApplicationShortcutItem *item = [[UIApplicationShortcutItem alloc]
            initWithType:AMShortcutTypePlayProfile
            localizedTitle:selectedName
            localizedSubtitle:@"Play"
            icon:icon
            userInfo:@{@"profileName": selectedName}];
        UIApplication.sharedApplication.shortcutItems = @[item];
    } else {
        UIApplication.sharedApplication.shortcutItems = @[];
    }

    // Widget data. Playtime totals honour the same on/off switches as the
    // in-app display: a profile with playtime off contributes nothing and
    // reports 0, its stored total is left untouched.
    BOOL playtimeEnabled = selectedProfile && [PLProfiles playtimeEnabledForProfile:selectedProfile];
    NSTimeInterval selectedSeconds = 0;
    NSTimeInterval totalSeconds = 0;
    for (NSString *name in profiles.profiles) {
        NSDictionary *profile = profiles.profiles[name];
        if (![profile isKindOfClass:NSDictionary.class] ||
            ![PLProfiles playtimeEnabledForProfile:profile]) {
            continue;
        }
        id value = profile[@"playtimeSeconds"];
        NSTimeInterval seconds = [value respondsToSelector:@selector(doubleValue)]
            ? MAX(0, [value doubleValue]) : 0;
        totalSeconds += seconds;
        if ([name isEqualToString:selectedName]) {
            selectedSeconds = seconds;
        }
    }

    NSString *recentlyPlayedName = nil;
    if ([profiles respondsToSelector:@selector(recentlyPlayedProfileName)]) {
        id value = [profiles performSelector:@selector(recentlyPlayedProfileName)];
        if ([value isKindOfClass:NSString.class]) {
            recentlyPlayedName = value;
        }
    }

    NSMutableDictionary<NSString *, id> *values = [NSMutableDictionary dictionary];
    values[AMWidgetKeyLastProfilePlaytimeSeconds] = @(selectedSeconds);
    values[AMWidgetKeyTotalPlaytimeSeconds] = @(totalSeconds);
    values[AMWidgetKeyPlaytimeEnabled] = @(playtimeEnabled);
    values[AMWidgetKeyUpdatedAt] = @([NSDate date].timeIntervalSince1970);
    if (selectedName.length) {
        values[AMWidgetKeyLastProfileName] = selectedName;
    }
    if (recentlyPlayedName.length) {
        values[AMWidgetKeyRecentlyPlayedProfileName] = recentlyPlayedName;
    }

    NSArray<NSUserDefaults *> *stores = @[
        NSUserDefaults.standardUserDefaults,
        [[NSUserDefaults alloc] initWithSuiteName:AMWidgetAppGroup] ?: NSUserDefaults.standardUserDefaults,
    ];
    for (NSUserDefaults *defaults in stores) {
        for (NSString *key in @[AMWidgetKeyLastProfileName, AMWidgetKeyRecentlyPlayedProfileName]) {
            if (!values[key]) {
                [defaults removeObjectForKey:key];
            }
        }
        for (NSString *key in values) {
            [defaults setObject:values[key] forKey:key];
        }
    }

    // If a widget extension is ever wired in, nudge it to reload. Looked up
    // at runtime so the main app does not link WidgetKit (and this is a
    // no-op while no widget is installed).
    Class widgetCenterClass = NSClassFromString(@"_TtC9WidgetKit12WidgetCenter")
        ?: NSClassFromString(@"WidgetCenter");
    id widgetCenter = [widgetCenterClass respondsToSelector:@selector(sharedCenter)]
        ? [widgetCenterClass performSelector:@selector(sharedCenter)] : nil;
    if ([widgetCenter respondsToSelector:@selector(reloadAllTimelines)]) {
        [widgetCenter performSelector:@selector(reloadAllTimelines)];
    }
}

#pragma mark - UIApplicationDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    static BOOL observersInstalled;
    if (!observersInstalled) {
        observersInstalled = YES;
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        // Profile selection/rename/order changes all post this; it is what
        // keeps the dynamic shortcut title and the widget data current.
        [center addObserverForName:PLProfilesDidChangeNotification object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
            [AppDelegate refreshDynamicShortcutAndWidgetData];
        }];
        // Playtime checkpoints land in the profile file while the game
        // runs; re-mirror on the way in and out so the widget is never
        // staler than the last foreground/background transition.
        for (NSNotificationName name in @[UIApplicationDidBecomeActiveNotification,
                                          UIApplicationDidEnterBackgroundNotification]) {
            [center addObserverForName:name object:nil
                                 queue:NSOperationQueue.mainQueue
                            usingBlock:^(NSNotification *note) {
                [AppDelegate refreshDynamicShortcutAndWidgetData];
            }];
        }
    }
    [AppDelegate refreshDynamicShortcutAndWidgetData];

    // Non-scene fallbacks. With scenes enabled these normally arrive via
    // SceneDelegate's connection options instead; returning NO here stops
    // UIKit from also calling performActionForShortcutItem for the same tap.
    UIApplicationShortcutItem *shortcutItem =
        launchOptions[UIApplicationLaunchOptionsShortcutItemKey];
    if (shortcutItem) {
        [AppDelegate handleShortcutItem:shortcutItem];
        return NO;
    }
    NSURL *url = launchOptions[UIApplicationLaunchOptionsURLKey];
    if (url && [AppDelegate handleOpenURL:url]) {
        return NO;
    }
    return YES;
}

- (void)application:(UIApplication *)application
    performActionForShortcutItem:(UIApplicationShortcutItem *)shortcutItem
               completionHandler:(void (^)(BOOL succeeded))completionHandler {
    completionHandler([AppDelegate handleShortcutItem:shortcutItem]);
}

- (BOOL)application:(UIApplication *)application openURL:(NSURL *)url
            options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    return [AppDelegate handleOpenURL:url];
}

#pragma mark - UISceneSession lifecycle


- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession options:(UISceneConnectionOptions *)options {
    // Called when a new scene session is being created.
    // Use this method to select a configuration to create the new scene with.
    return [[UISceneConfiguration alloc] initWithName:@"Default Configuration" sessionRole:connectingSceneSession.role];
}


- (void)application:(UIApplication *)application didDiscardSceneSessions:(NSSet<UISceneSession *> *)sceneSessions {
    // Called when the user discards a scene session.
    // If any sessions were discarded while the application was not running, this will be called shortly after application:didFinishLaunchingWithOptions.
    // Use this method to release any resources that were specific to the discarded scenes, as they will not return.
}

- (void)applicationWillTerminate:(UIApplication *)application {
    if (fatalExitGroup != nil) {
        dispatch_group_leave(fatalExitGroup);
        fatalExitGroup = nil;
    }
}

@end
