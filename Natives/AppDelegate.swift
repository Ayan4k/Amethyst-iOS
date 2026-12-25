//
//  AppDelegate.swift
//
//  Swift port of AppDelegate.m. Same behaviour, strings and constants.
//  Assumes the bridging header imports the Objective-C core headers
//  (PLProfiles.h, SurfaceViewController.h, UIKit+hook.h,
//  ios_uikit_bridge.h, utils.h) and declares the C global
//  `fatalExitGroup` (dispatch_group_t, defined in SurfaceViewController).
//

import UIKit

// Quick action types. The static one is declared in Info.plist
// (UIApplicationShortcutItems); the dynamic one is rebuilt whenever the
// selected profile changes so its title is the last selected profile name.
private let AMShortcutTypePlay = "org.angelauramc.amethyst.play"
private let AMShortcutTypePlayProfile = "org.angelauramc.amethyst.playProfile"

// Shared data for the home screen widget (Widget/AmethystWidget.swift reads
// exactly these keys). The suite only becomes truly shared once both the app
// and the widget extension carry the app-group entitlement; until that
// wiring lands (see Widget/README.md for why it is not in the sideload /
// LiveContainer build yet) the values are also mirrored into the standard
// defaults, so nothing here can break the current install paths.
private let AMWidgetAppGroup = "group.org.angelauramc.amethyst"
private let AMWidgetKeyLastProfileName = "amethyst.widget.lastProfileName"
private let AMWidgetKeyRecentlyPlayedProfileName = "amethyst.widget.recentlyPlayedProfileName"
private let AMWidgetKeyLastProfilePlaytimeSeconds = "amethyst.widget.lastProfilePlaytimeSeconds"
private let AMWidgetKeyTotalPlaytimeSeconds = "amethyst.widget.totalPlaytimeSeconds"
private let AMWidgetKeyPlaytimeEnabled = "amethyst.widget.playtimeEnabled"
private let AMWidgetKeyUpdatedAt = "amethyst.widget.updatedAt"

@objc(AppDelegate)
class AppDelegate: UIResponder, UIApplicationDelegate {

    @objc var window: UIWindow?

    // A cold launch from a quick action/deep link can arrive before the split
    // view has built its detail controller, so keep the request and retry for a
    // few seconds instead of dropping it.
    private static var pendingPlayProfileName: String?
    private static var hasPendingPlayRequest = false
    private static var pendingPlayRetriesLeft: Int32 = 0

    // MARK: - Quick actions / deep links

    private static func launcherNavigationController() -> LauncherNavigationController? {
        let root = UIWindow.mainWindow?.rootViewController
        if let root = root as? LauncherNavigationController {
            return root
        }
        if let split = root as? UISplitViewController {
            for vc in split.viewControllers {
                if let nav = vc as? LauncherNavigationController {
                    return nav
                }
            }
        }
        return nil
    }

    private static func processPendingPlayRequest() {
        if !hasPendingPlayRequest {
            return
        }
        if SurfaceViewController.isRunning {
            NSLog("[ExternalPlay] Game already running, foreground only")
            hasPendingPlayRequest = false
            pendingPlayProfileName = nil
            return
        }
        guard let nav = launcherNavigationController() else {
            if pendingPlayRetriesLeft > 0 {
                pendingPlayRetriesLeft -= 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    AppDelegate.processPendingPlayRequest()
                }
            } else {
                NSLog("[ExternalPlay] Launcher UI never appeared, dropping Play request")
                hasPendingPlayRequest = false
                pendingPlayProfileName = nil
            }
            return
        }
        let profileName = pendingPlayProfileName
        hasPendingPlayRequest = false
        pendingPlayProfileName = nil
        nav.playProfile(fromExternalRequest: profileName)
    }

    private static var lastRequestAt: Date?
    private static var lastRequestKey: String?

    private static func requestPlayProfileNamed(_ profileName: String?) {
        // The same tap can be reported twice on some launch paths (launch
        // options plus scene connection options, app delegate plus scene
        // delegate). One Play per tap: ignore an identical request that lands
        // within two seconds of the previous one.
        let key = profileName ?? ""
        let now = Date()
        if let lastRequestAt = lastRequestAt, key == lastRequestKey,
           now.timeIntervalSince(lastRequestAt) < 2.0 {
            NSLog("[ExternalPlay] Ignoring duplicate Play request for profile %@", key)
            return
        }
        lastRequestAt = now
        lastRequestKey = key

        NSLog("[ExternalPlay] Play requested for profile %@",
              (profileName?.isEmpty == false) ? profileName! : "(last selected)")
        pendingPlayProfileName = profileName
        hasPendingPlayRequest = true
        pendingPlayRetriesLeft = 10
        processPendingPlayRequest()
    }

    // Home screen quick actions and amethyst:// deep links. Both entry points
    // funnel into the same Play flow the Play button uses (pre-launch checks
    // included); when the game is already running they only foreground the app.
    // Return true when the shortcut/URL was recognised.
    @objc(handleShortcutItem:)
    static func handleShortcutItem(_ shortcutItem: UIApplicationShortcutItem?) -> Bool {
        guard let shortcutItem = shortcutItem else {
            return false
        }
        var profileName: String?
        if shortcutItem.type == AMShortcutTypePlayProfile {
            if let value = shortcutItem.userInfo?["profileName"] as? String {
                profileName = value
            }
        } else if shortcutItem.type != AMShortcutTypePlay {
            NSLog("[ExternalPlay] Unknown shortcut type %@", shortcutItem.type)
            return false
        }
        DispatchQueue.main.async {
            AppDelegate.requestPlayProfileNamed(profileName)
        }
        return true
    }

    // amethyst://play                  Play the last selected profile
    // amethyst://play?profile=<name>   Play a named profile
    // amethyst://play/<name>           Same, path form (percent-encoded)
    // amethyst://profiles              Just open the app (widget fallback tap)
    @objc(handleOpenURL:)
    static func handleOpenURL(_ url: URL) -> Bool {
        if url.scheme?.lowercased() != "amethyst" {
            return false
        }
        let host = url.host?.lowercased() ?? ""
        if host == "profiles" || host.isEmpty {
            NSLog("[ExternalPlay] Deep link %@, foreground only", url.absoluteString)
            return true
        }
        if host != "play" {
            NSLog("[ExternalPlay] Unknown deep link %@", url.absoluteString)
            return false
        }
        var profileName: String?
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        for item in components?.queryItems ?? [] {
            if item.name == "profile", let value = item.value, !value.isEmpty {
                profileName = value
                break
            }
        }
        if profileName?.isEmpty != false {
            // Path form: /<profile name>, percent-decoded by NSURL.
            var path = url.path
            if path.hasPrefix("/") {
                path = String(path.dropFirst())
            }
            if !path.isEmpty {
                profileName = path
            }
        }
        DispatchQueue.main.async {
            AppDelegate.requestPlayProfileNamed(profileName)
        }
        return true
    }

    // MARK: - Dynamic shortcut + widget data

    // Rebuild the dynamic quick action (last selected profile name) and mirror
    // last-profile/playtime data into the shared defaults the home screen
    // widget reads (see Widget/README.md). Safe to call from any thread.
    @objc(refreshDynamicShortcutAndWidgetData)
    static func refreshDynamicShortcutAndWidgetData() {
        if !Thread.isMainThread {
            DispatchQueue.main.async {
                AppDelegate.refreshDynamicShortcutAndWidgetData()
            }
            return
        }
        if getenv("GAME_DIR") == nil {
            // PLProfiles reads launcher_profiles.json from GAME_DIR; main.m sets
            // it before UIApplicationMain, so this only guards exotic entries.
            return
        }

        // PLProfiles.current is PLProfiles!; the explicit unwrap keeps
        // the let binding non-optional (a plain let would infer PLProfiles?).
        let profiles = PLProfiles.current!
        var selectedName: String? = profiles.selectedProfileName
        var selectedProfile: [String: Any]? = profiles.selectedProfile as? [String: Any]
        if selectedProfile == nil {
            selectedProfile = nil
            selectedName = nil
        }

        // Dynamic quick action titled with the last selected profile. The
        // static "Play" item from Info.plist stays alongside it.
        if let selectedName = selectedName, !selectedName.isEmpty {
            let icon = UIApplicationShortcutIcon(type: .play)
            let item = UIApplicationShortcutItem(
                type: AMShortcutTypePlayProfile,
                localizedTitle: selectedName,
                localizedSubtitle: "Play",
                icon: icon,
                userInfo: ["profileName": selectedName as NSSecureCoding])
            UIApplication.shared.shortcutItems = [item]
        } else {
            UIApplication.shared.shortcutItems = []
        }

        // Widget data. Playtime totals honour the same on/off switches as the
        // in-app display: a profile with playtime off contributes nothing and
        // reports 0, its stored total is left untouched.
        let playtimeEnabled = selectedProfile != nil &&
            PLProfiles.playtimeEnabled(forProfile: selectedProfile as NSDictionary?)
        var selectedSeconds: TimeInterval = 0
        var totalSeconds: TimeInterval = 0
        for (name, profile) in profiles.profiles {
            guard let profileDict = profile as? [String: Any],
                  PLProfiles.playtimeEnabled(forProfile: profileDict as NSDictionary) else {
                continue
            }
            let value = profileDict["playtimeSeconds"]
            let seconds: TimeInterval = (value as? NSNumber).map { max(0, $0.doubleValue) } ?? 0
            totalSeconds += seconds
            if (name as? String) == selectedName {
                selectedSeconds = seconds
            }
        }

        var recentlyPlayedName: String?
        if profiles.responds(to: Selector(("recentlyPlayedProfileName"))) {
            if let value = profiles.perform(Selector(("recentlyPlayedProfileName")))?
                .takeUnretainedValue() as? String {
                recentlyPlayedName = value
            }
        }

        var values: [String: Any] = [:]
        values[AMWidgetKeyLastProfilePlaytimeSeconds] = selectedSeconds
        values[AMWidgetKeyTotalPlaytimeSeconds] = totalSeconds
        values[AMWidgetKeyPlaytimeEnabled] = playtimeEnabled
        values[AMWidgetKeyUpdatedAt] = Date().timeIntervalSince1970
        if let selectedName = selectedName, !selectedName.isEmpty {
            values[AMWidgetKeyLastProfileName] = selectedName
        }
        if let recentlyPlayedName = recentlyPlayedName, !recentlyPlayedName.isEmpty {
            values[AMWidgetKeyRecentlyPlayedProfileName] = recentlyPlayedName
        }

        let stores: [UserDefaults] = [
            UserDefaults.standard,
            UserDefaults(suiteName: AMWidgetAppGroup) ?? UserDefaults.standard,
        ]
        for defaults in stores {
            for key in [AMWidgetKeyLastProfileName, AMWidgetKeyRecentlyPlayedProfileName] {
                if values[key] == nil {
                    defaults.removeObject(forKey: key)
                }
            }
            for (key, value) in values {
                defaults.set(value, forKey: key)
            }
        }

        // If a widget extension is ever wired in, nudge it to reload. Looked up
        // at runtime so the main app does not link WidgetKit (and this is a
        // no-op while no widget is installed).
        let widgetCenterClass: AnyClass? = NSClassFromString("_TtC9WidgetKit12WidgetCenter")
            ?? NSClassFromString("WidgetCenter")
        var widgetCenter: AnyObject?
        if let widgetCenterClass = widgetCenterClass,
           (widgetCenterClass as AnyObject).responds(to: Selector(("sharedCenter"))) {
            widgetCenter = (widgetCenterClass as AnyObject)
                .perform(Selector(("sharedCenter")))?.takeUnretainedValue() as AnyObject?
        }
        if let widgetCenter = widgetCenter,
           widgetCenter.responds(to: Selector(("reloadAllTimelines"))) {
            _ = widgetCenter.perform(Selector(("reloadAllTimelines")))
        }
    }

    // MARK: - UIApplicationDelegate

    private static var observersInstalled = false

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        if !AppDelegate.observersInstalled {
            AppDelegate.observersInstalled = true
            let center = NotificationCenter.default
            // Profile selection/rename/order changes all post this; it is what
            // keeps the dynamic shortcut title and the widget data current.
            center.addObserver(forName: PLProfilesDidChangeNotification, object: nil,
                               queue: OperationQueue.main) { _ in
                AppDelegate.refreshDynamicShortcutAndWidgetData()
            }
            // Playtime checkpoints land in the profile file while the game
            // runs; re-mirror on the way in and out so the widget is never
            // staler than the last foreground/background transition.
            for name in [UIApplication.didBecomeActiveNotification,
                         UIApplication.didEnterBackgroundNotification] {
                center.addObserver(forName: name, object: nil,
                                   queue: OperationQueue.main) { _ in
                    AppDelegate.refreshDynamicShortcutAndWidgetData()
                }
            }
        }
        AppDelegate.refreshDynamicShortcutAndWidgetData()

        // Non-scene fallbacks. With scenes enabled these normally arrive via
        // SceneDelegate's connection options instead; returning false here stops
        // UIKit from also calling performActionForShortcutItem for the same tap.
        if let shortcutItem = launchOptions?[.shortcutItem] as? UIApplicationShortcutItem {
            AppDelegate.handleShortcutItem(shortcutItem)
            return false
        }
        if let url = launchOptions?[.url] as? URL, AppDelegate.handleOpenURL(url) {
            return false
        }
        return true
    }

    func application(_ application: UIApplication,
                     performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(AppDelegate.handleShortcutItem(shortcutItem))
    }

    func application(_ app: UIApplication, open url: URL,
                     options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        return AppDelegate.handleOpenURL(url)
    }

    // MARK: - UISceneSession lifecycle

    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        // Called when a new scene session is being created.
        // Use this method to select a configuration to create the new scene with.
        return UISceneConfiguration(name: "Default Configuration",
                                    sessionRole: connectingSceneSession.role)
    }

    func application(_ application: UIApplication,
                     didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {
        // Called when the user discards a scene session.
        // If any sessions were discarded while the application was not running, this will be called shortly after application:didFinishLaunchingWithOptions.
        // Use this method to release any resources that were specific to the discarded scenes, as they will not return.
    }

    func applicationWillTerminate(_ application: UIApplication) {
        if fatalExitGroup != nil {
            fatalExitGroup?.leave()
            fatalExitGroup = nil
        }
    }
}
