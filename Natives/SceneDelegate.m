#import "SceneDelegate.h"
#import "AppDelegate.h"
#import "ios_uikit_bridge.h"
#import "utils.h"
#import "jit/LoopbackVPN.h"

extern UIWindow *mainWindow;

@interface SceneDelegate ()

@end

@implementation SceneDelegate


- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    // LiveContainer keeps the guest process alive and can reconnect
    // this scene every time the app is reopened. Creating a fresh
    // window + split view on every reconnect left the old window in
    // the scene rendering underneath the new one, so the screen drew
    // over itself and repeated with each reopen. Reuse the existing
    // window and hide any duplicate launcher windows instead.
    if (self.window && self.window.rootViewController &&
        self.window.windowScene == windowScene) {
        self.window.frame = windowScene.coordinateSpace.bounds;
        mainWindow = self.window;
        for (UIWindow *other in windowScene.windows) {
            if (other != self.window &&
                [other.rootViewController isKindOfClass:
                    NSClassFromString(@"LauncherSplitViewController")]) {
                other.hidden = YES;
            }
        }
        [self.window makeKeyAndVisible];
    } else {
        self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
        self.window.frame = windowScene.coordinateSpace.bounds;
        mainWindow = self.window;
        launchInitialViewController(self.window);
        [self.window makeKeyAndVisible];
    }
    // Answer WireGuard Loopback from app open, not only from JIT setup:
    // the tunnel is usually switched on before Amethyst, and its first
    // handshake (or data under a previous run's keys) must find a
    // listener on 127.0.0.1:51820 or Play hangs on Preparing.
    [LoopbackVPN.shared start];
    // Cold launch from a home screen quick action or an amethyst:// deep
    // link: the request is stashed and retried until the launcher UI is up,
    // then runs the normal Play flow. Refresh first so the dynamic
    // shortcut/widget data match the profile that is about to play.
    [AppDelegate refreshDynamicShortcutAndWidgetData];
    if (connectionOptions.shortcutItem) {
        [AppDelegate handleShortcutItem:connectionOptions.shortcutItem];
    }
    for (UIOpenURLContext *context in connectionOptions.URLContexts) {
        [AppDelegate handleOpenURL:context.URL];
    }
}

- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)URLContexts {
    for (UIOpenURLContext *context in URLContexts) {
        [AppDelegate handleOpenURL:context.URL];
    }
}

- (void)windowScene:(UIWindowScene *)windowScene
    performActionForShortcutItem:(UIApplicationShortcutItem *)shortcutItem
               completionHandler:(void (^)(BOOL succeeded))completionHandler {
    completionHandler([AppDelegate handleShortcutItem:shortcutItem]);
}


- (void)sceneDidDisconnect:(UIScene *)scene {
    // Called as the scene is being released by the system.
    // This occurs shortly after the scene enters the background, or when its session is discarded.
    // Release any resources associated with this scene that can be re-created the next time the scene connects.
    // The scene may re-connect later, as its session was not neccessarily discarded (see `application:didDiscardSceneSessions` instead).
}


- (void)sceneDidBecomeActive:(UIScene *)scene {
    // Called when the scene has moved from an inactive state to an active state.
    // Use this method to restart any tasks that were paused (or not yet started) when the scene was inactive.
}


- (void)sceneWillResignActive:(UIScene *)scene {
    // Called when the scene will move from an active state to an inactive state.
    // This may occur due to temporary interruptions (ex. an incoming phone call).
}


- (void)sceneWillEnterForeground:(UIScene *)scene {
    // Retry binding in case another loopback app held the port, or iOS
    // took the socket while backgrounded.
    [LoopbackVPN.shared start];
}


- (void)sceneDidEnterBackground:(UIScene *)scene {
    // Called as the scene transitions from the foreground to the background.
    // Use this method to save data, release shared resources, and store enough scene-specific state information
    // to restore the scene back to its current state.
    // Mirror the latest profile/playtime for the widget before suspending.
    [AppDelegate refreshDynamicShortcutAndWidgetData];
    CallbackBridge_pauseGameIfNeed();
}

@end
