//
//  SceneExternalDelegate.swift
//
//  Swift port of SceneExternalDelegate.m. Same behaviour and order.
//  Assumes the bridging header imports the Objective-C core headers
//  (LauncherPreferences.h, SurfaceViewController.h, UIKit+hook.h) and
//  declares the C global `externalWindow`
//  (__weak UIWindow *, defined in UIKit+hook.m).
//

import UIKit

@objc(SceneExternalDelegate)
class SceneExternalDelegate: UIResponder, UIWindowSceneDelegate {

    @objc var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        let windowScene = scene as! UIWindowScene
        self.window = UIWindow(windowScene: windowScene)
        self.window?.frame = windowScene.coordinateSpace.bounds
        externalWindow = self.window
        if SurfaceViewController.isRunning && getPrefBool("video.fullscreen_airplay") {
            _ = UIWindow.mainWindow?.rootViewController?
                .perform(Selector(("switchToExternalDisplay")))
        }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        // Called as the scene is being released by the system.
        // This occurs shortly after the scene enters the background, or when its session is discarded.
        // Release any resources associated with this scene that can be re-created the next time the scene connects.
        // The scene may re-connect later, as its session was not neccessarily discarded (see `application:didDiscardSceneSessions` instead).
        if SurfaceViewController.isRunning && getPrefBool("video.fullscreen_airplay") {
            _ = UIWindow.mainWindow?.rootViewController?
                .perform(Selector(("switchToInternalDisplay")))
        }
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
        // Called as the scene transitions from the background to the foreground.
        // Use this method to undo the changes made on entering the background.
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        // Called as the scene transitions from the foreground to the background.
        // Use this method to save data, release shared resources, and store enough scene-specific state information
        // to restore the scene back to its current state.
    }
}
