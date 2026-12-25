//
//  SceneDelegate.swift
//
//  Swift port of SceneDelegate.m. Same behaviour and order.
//  Assumes the bridging header imports the Objective-C core headers
//  (ios_uikit_bridge.h, utils.h, jit/LoopbackVPN.h) and declares the
//  C global `mainWindow` (__weak UIWindow *, defined in UIKit+hook.m).
//

import UIKit

@objc(SceneDelegate)
class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    @objc var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        let windowScene = scene as! UIWindowScene
        // LiveContainer keeps the guest process alive and can reconnect
        // this scene every time the app is reopened. Creating a fresh
        // window + split view on every reconnect left the old window in
        // the scene rendering underneath the new one, so the screen drew
        // over itself and repeated with each reopen. Reuse the existing
        // window and hide any duplicate launcher windows instead.
        if let window = self.window, window.rootViewController != nil,
           window.windowScene == windowScene {
            window.frame = windowScene.coordinateSpace.bounds
            mainWindow = window
            for other in windowScene.windows {
                if other !== window,
                   let root = other.rootViewController,
                   root.isKind(of: NSClassFromString("LauncherSplitViewController")!) {
                    other.isHidden = true
                }
            }
            window.makeKeyAndVisible()
        } else {
            self.window = UIWindow(windowScene: windowScene)
            self.window?.frame = windowScene.coordinateSpace.bounds
            mainWindow = self.window
            launchInitialViewController(self.window)
            self.window?.makeKeyAndVisible()
        }
        // Answer WireGuard Loopback from app open, not only from JIT setup:
        // the tunnel is usually switched on before Amethyst, and its first
        // handshake (or data under a previous run's keys) must find a
        // listener on 127.0.0.1:51820 or Play hangs on Preparing.
        LoopbackVPN.shared.start()
        // Cold launch from a home screen quick action or an amethyst:// deep
        // link: the request is stashed and retried until the launcher UI is up,
        // then runs the normal Play flow. Refresh first so the dynamic
        // shortcut/widget data match the profile that is about to play.
        AppDelegate.refreshDynamicShortcutAndWidgetData()
        if let shortcutItem = connectionOptions.shortcutItem {
            AppDelegate.handleShortcutItem(shortcutItem)
        }
        for context in connectionOptions.urlContexts {
            AppDelegate.handleOpenURL(context.url)
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        for context in URLContexts {
            AppDelegate.handleOpenURL(context.url)
        }
    }

    func windowScene(_ windowScene: UIWindowScene,
                     performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(AppDelegate.handleShortcutItem(shortcutItem))
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        // Called as the scene is being released by the system.
        // This occurs shortly after the scene enters the background, or when its session is discarded.
        // Release any resources associated with this scene that can be re-created the next time the scene connects.
        // The scene may re-connect later, as its session was not neccessarily discarded (see `application:didDiscardSceneSessions` instead).
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        // Called when the scene has moved from an inactive state to an active state.
        // Use this method to restart any tasks that were paused (or not yet started) when the scene was inactive.
    }

    func sceneWillResignActive(_ scene: UIScene) {
        // Called when the scene will move from an active state to an inactive state.
        // This may occur due to temporary interruptions (ex. an incoming phone call).
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        // Retry binding in case another loopback app held the port, or iOS
        // took the socket while backgrounded.
        LoopbackVPN.shared.start()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        // Called as the scene transitions from the foreground to the background.
        // Use this method to save data, release shared resources, and store enough scene-specific state information
        // to restore the scene back to its current state.
        // Mirror the latest profile/playtime for the widget before suspending.
        AppDelegate.refreshDynamicShortcutAndWidgetData()
        CallbackBridge_pauseGameIfNeed()
    }
}
