import Foundation
import PhotosUI
import QuartzCore
import UIKit

// Swift conversion of LauncherPreferencesViewController.h/.m (UIKit, no
// redesign): same sections, same row order, same preference keys, icons,
// pick lists, constants and strings. AMWallpaperLibraryViewController,
// which was private to the .m, is at the bottom of this file under the
// same Objective-C class name.
//
// Bridging header assumptions (existing core, called as-is):
// LauncherPreferences.h (getPrefObject/setPrefObject/getPrefBool/
// setPrefBool/loadPreferences/resetWarnings/getRendererKeys/
// getRendererNames/applyThemePack/applyCustomTheme/presentWhatsNew/
// hasCustomBackground/clearCustomBackground/getCustomBackgroundPath/
// getAccentColor/getCustomAccentColor/bundledWallpapers/
// bundledWallpaperImage/getBundledWallpaperID/applyBundledWallpaper and
// the playUI* feedback functions), utils.h (localize, debugLogEnabled,
// isJailbroken, DeviceHasJITFlags + JIT_FLAG_*), ios_uikit_bridge.h
// (showDialog), UIKit+hook.h (UIDevice.completeOSVersion),
// PLBackupManager, AMEWorldsHistory (LauncherWorldsHistory.h),
// LauncherNavigationController, LauncherPrefContCfgViewController,
// LauncherPrefMouseCursorViewController,
// LauncherPrefManageJREViewController, HostManager (HostManagerBridge.h),
// CurseForgeAPI, DBNumberedSlider (via PLPrefTableViewController), and
// AMConfigType / AMConfigBranch / AMConfigCommit as NSString constants
// wrapping the CONFIG_TYPE / CONFIG_BRANCH / CONFIG_COMMIT macros from
// the generated config.h, which Swift cannot see as macros.

@objc(LauncherPreferencesViewController)
open class LauncherPreferencesViewController: PLPrefTableViewController, PHPickerViewControllerDelegate, UIColorPickerViewControllerDelegate {

    // YES when this instance is the sidebar Customization destination: it
    // shows only the appearance options. The Settings instance leaves it NO
    // and no longer carries a Customization section (Mohamed, 2026-12-20).
    @objc public var customizationOnly: Bool = false

    private var rendererKeys: [String] = []
    private var rendererList: [String] = []

    // No init() here: PLPrefTableViewController's convenience init()
    // is inherited (all designated inits are defined below), so
    // LauncherPreferencesViewController() still runs initViewCreation().
    public override init(style: UITableView.Style) {
        super.init(style: style)
    }

    public override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        title = localize("Settings", nil)
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    @objc public func imageName() -> String {
        return "gearshape"
    }

    open override func viewDidLoad() {
        if customizationOnly {
            title = localize("preference.section.customization", nil)
        }
        getPreference = { section, key in
            let keyFull = "\(section ?? "(null)").\(key ?? "(null)")"
            return getPrefObject(keyFull)
        }
        setPreference = { section, key, value in
            let keyFull = "\(section ?? "(null)").\(key ?? "(null)")"
            setPrefObject(keyFull, value)
        }

        hasDetail = true
        prefSearchEnabled = true
        prefDetailVisible = navigationController == nil

        prefSections = ["general", "customization", "video", "control", "java", "debug"]

        rendererKeys = (getRendererKeys(false) as? [String]) ?? []
        rendererList = (getRendererNames(false) as? [String]) ?? []

        let whenNotInGame: PrefEnableCondition = { [weak self] in
            return self?.navigationController != nil
        }
        // Typed as [[NSDictionary]] from the start (the property's
        // type, with each section annotated) so the solver never
        // infers the rows as [AnyHashable: Any] and then rejects the
        // NSDictionary elements.
        prefContents = [
            [
                // General settings
                NSDictionary(dictionary: ["icon": "cube"] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "curseforge_api_key", "icon": "key", "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in self?.editCurseForgeKey() } as PrefAction] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "check_sha",
                 "hasDetail": true,
                 "icon": "lock.shield",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "cosmetica",
                 "hasDetail": true,
                 "icon": "eyeglasses",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "playtime",
                 "hasDetail": true,
                 "icon": "clock",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "backup_export",
                 "hasDetail": true,
                 "icon": "archivebox",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in
                     guard let self else { return }
                     PLBackupManager.exportBackup(from: self, sourceView: self.view)
                 } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "backup_import",
                 "hasDetail": true,
                 "icon": "square.and.arrow.down",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in
                     guard let self else { return }
                     PLBackupManager.`import`(from: self) { [weak self] in
                         self?.tableView.reloadData()
                     }
                 } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "world_backup_reminder",
                 "hasDetail": true,
                 "icon": "bell.badge",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "world_backup_now",
                 "hasDetail": true,
                 "icon": "externaldrive.badge.timemachine",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in
                     guard let self else { return }
                     PLBackupManager.backupWorldsNow(from: self)
                 } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "prelaunch_check",
                 "hasDetail": true,
                 "icon": "checklist",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "debug_logging",
                 "hasDetail": true,
                 "icon": "doc.badge.gearshape",
                 "type": value(forKey: "typeSwitch") as Any,
                 "action": { enabled in
                     debugLogEnabled = enabled
                     NSLog("[Debugging] Debug log enabled: %@", enabled ? "YES" : "NO")
                 } as PrefBoolAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "whats_new",
                 "hasDetail": true,
                 "icon": "sparkles",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in
                     guard let self else { return }
                     presentWhatsNew(self)
                 } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "storage_warning",
                 "hasDetail": true,
                 "icon": "internaldrive",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "storage_usage",
                 "hasDetail": true,
                 "icon": "chart.bar",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in
                     guard let self else { return }
                     AMEWorldsHistory.presentStorageUsage(from: self)
                 } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "crash_history",
                 "hasDetail": true,
                 "icon": "exclamationmark.triangle",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in
                     guard let self else { return }
                     AMEWorldsHistory.presentCrashHistory(from: self)
                 } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "reset_warnings",
                 "icon": "exclamationmark.triangle",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "action": {
                     resetWarnings()
                 } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "reset_settings",
                 "icon": "trash",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "requestReload": true,
                 "showConfirmPrompt": true,
                 "destructive": true,
                 "action": { [weak self] in
                     loadPreferences(true)
                     self?.tableView.reloadData()
                 } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "erase_demo_data",
                 "icon": "trash",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": { [weak self] in
                     let demoPath = "\(Self.environmentValue("AME_HOME"))/.demo"
                     let count = (try? FileManager.default.contentsOfDirectory(atPath: demoPath))?.count ?? 0
                     return self?.navigationController != nil && count > 0
                 } as PrefEnableCondition,
                 "showConfirmPrompt": true,
                 "destructive": true,
                 "action": { [weak self] in
                     let demoPath = "\(Self.environmentValue("AME_HOME"))/.demo"
                     do {
                         try FileManager.default.removeItem(atPath: demoPath)
                         try? FileManager.default.createDirectory(atPath: demoPath,
                                                                  withIntermediateDirectories: true, attributes: nil)
                         FileManager.default.changeCurrentDirectoryPath(demoPath)
                         if getenv("DEMO_LOCK") != nil {
                             (self?.navigationController as? LauncherNavigationController)?.fetchLocalVersionList()
                         }
                     } catch {
                         NSLog("Error in erase_demo_data: %@", error.localizedDescription)
                         showDialog(localize("Error", nil), error.localizedDescription)
                     }
                 } as PrefAction
                ] as [AnyHashable: Any])
            ] as [NSDictionary], [
                // Customization (Mohamed, 2026-12-20): every appearance
                // option that used to crowd General Settings lives here now.
                // Items keep prefSection general so their stored keys
                // (general.appicon, general.christmas_theme, ...) do not
                // change and nobody loses their current setup.
                NSDictionary(dictionary: ["icon": "paintpalette"] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "appicon",
                 "hasDetail": true,
                 "icon": "paintbrush",
                 "type": value(forKey: "typePickField") as Any,
                 "enableCondition": {
                     return UIApplication.shared.supportsAlternateIcons
                 } as PrefEnableCondition,
                 "action": { iconName in
                     var iconName: String? = iconName
                     if iconName == "AppIcon-Light" {
                         iconName = nil
                     }
                     UIApplication.shared.setAlternateIconName(iconName) { error in
                         guard let error else { return }
                         NSLog("Error in appicon: %@", error.localizedDescription)
                         showDialog(localize("Error", nil), error.localizedDescription)
                     }
                 } as PrefStringAction,
                 "pickKeys": [
                     "AppIcon-Light",
                     "AppIcon-Dark",
                     "AppIcon-Amethyst",
                     "AppIcon-Midnight",
                     "AppIcon-Christmas",
                     "AppIcon-Prism",
                     "AppIcon-PrismDark",
                     "AppIcon-PrismClearLight",
                     "AppIcon-PrismClearDark",
                     "AppIcon-Minecraft",
                     "AppIcon-Development"
                 ],
                 "pickList": [
                     localize("preference.title.appicon-default", nil),
                     localize("preference.title.appicon-dark", nil),
                     localize("preference.title.appicon-amethyst", nil),
                     localize("preference.title.appicon-midnight", nil),
                     localize("preference.title.appicon-christmas", nil),
                     localize("preference.title.appicon-prism", nil),
                     localize("preference.title.appicon-prism-dark", nil),
                     localize("preference.title.appicon-prism-clear-light", nil),
                     localize("preference.title.appicon-prism-clear-dark", nil),
                     localize("preference.title.appicon-minecraft", nil),
                     localize("preference.title.appicon-development", nil)
                 ],
                 "pickImages": [
                     "AppIcon-Light60x60@2x",
                     "AppIcon-Dark60x60@2x",
                     "AppIcon-Amethyst60x60@2x",
                     "AppIcon-Midnight60x60@2x",
                     "AppIcon-Christmas60x60@2x",
                     "AppIcon-Prism60x60@2x",
                     "AppIcon-PrismDark60x60@2x",
                     "AppIcon-PrismClearLight60x60@2x",
                     "AppIcon-PrismClearDark60x60@2x",
                     "AppIcon-Minecraft60x60@2x",
                     "AppIcon-Development60x60@2x"
                 ]
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "theme_pack",
                 "hasDetail": true,
                 "icon": "paintbrush.pointed",
                 "type": value(forKey: "typePickField") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] pack in
                     applyThemePack(pack)
                     self?.tableView.reloadData() // Christmas switch follows
                 } as PrefStringAction,
                 "pickKeys": ["None", "Amethyst Purple", "Midnight", "Christmas"],
                 "pickList": [
                     localize("preference.title.theme_pack-none", nil),
                     localize("preference.title.theme_pack-amethyst", nil),
                     localize("preference.title.theme_pack-midnight", nil),
                     localize("preference.title.theme_pack-christmas", nil)
                 ]
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "appearance",
                 "hasDetail": true,
                 "icon": "circle.lefthalf.filled",
                 "type": value(forKey: "typePickField") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { _ in
                     applyCustomTheme() // applies live, Auto follows system
                 } as PrefStringAction,
                 "pickKeys": ["Auto", "Light", "Dark"],
                 "pickList": [
                     localize("preference.title.appearance-auto", nil),
                     localize("preference.title.appearance-light", nil),
                     localize("preference.title.appearance-dark", nil)
                 ]
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "custom_background",
                 "hasDetail": true,
                 "icon": "photo.on.rectangle.angled",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in self?.editCustomBackground() } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "wallpaper_library",
                 "hasDetail": true,
                 "icon": "photo.stack",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in self?.openWallpaperLibrary() } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "background_blur",
                 "hasDetail": true,
                 "icon": "drop.halffull",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { _ in
                     applyCustomTheme() // blur overlay updates live
                 } as PrefBoolAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "custom_color",
                 "hasDetail": true,
                 "icon": "paintpalette",
                 "type": value(forKey: "typeButton") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in self?.editCustomColor() } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "christmas_theme",
                 "hasDetail": true,
                 "icon": "snowflake",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { _ in
                     applyCustomTheme() // snow + accent update live
                 } as PrefBoolAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "animated_background",
                 "hasDetail": true,
                 "icon": "wand.and.stars",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { _ in
                     applyCustomTheme() // star layer updates live
                 } as PrefBoolAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "tinted_glass",
                 "hasDetail": true,
                 "icon": "eyedropper.halffull",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { _ in
                     applyCustomTheme() // glass capsules update live
                 } as PrefBoolAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "battery_saver",
                 "hasDetail": true,
                 "icon": "leaf",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { _ in
                     applyCustomTheme() // pause/resume effects immediately
                 } as PrefBoolAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "intro_animation",
                 "hasDetail": true,
                 "icon": "play.circle",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "ui_sounds",
                 "hasDetail": true,
                 "icon": "speaker.wave.2",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { enabled in
                     if enabled { playUISuccessSound() }
                 } as PrefBoolAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "haptics",
                 "hasDetail": true,
                 "icon": "hand.tap",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { enabled in
                     if enabled { playUISuccessHaptic() }
                 } as PrefBoolAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "news_card",
                 "hasDetail": true,
                 "icon": "newspaper",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame,
                 "action": { _ in
                     applyCustomTheme() // main-menu news card shows/hides live
                 } as PrefBoolAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["prefSection": "general", "key": "hidden_sidebar",
                 "hasDetail": true,
                 "icon": "sidebar.leading",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any])
            ] as [NSDictionary], [
                // Video and renderer settings
                NSDictionary(dictionary: ["icon": "video"] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "renderer",
                 "hasDetail": true,
                 "icon": "cpu",
                 "type": value(forKey: "typePickField") as Any,
                 "enableCondition": whenNotInGame,
                 "pickKeys": rendererKeys,
                 "pickList": rendererList
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "performance_preset",
                 "hasDetail": true,
                 "icon": "gauge.with.needle",
                 "type": value(forKey: "typeButton") as Any,
                 "suppressDoneAlert": true,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in self?.showPerformancePresets() } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "resolution",
                 "hasDetail": true,
                 "icon": "viewfinder",
                 "type": value(forKey: "typeSlider") as Any,
                 "min": 25,
                 "max": 150
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "max_framerate",
                 "hasDetail": true,
                 "icon": "timelapse",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": {
                     return whenNotInGame() && (UIScreen.main.maximumFramesPerSecond > 60)
                 } as PrefEnableCondition
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "dynamic_resolution",
                 "hasDetail": true,
                 "icon": "arrow.up.left.and.arrow.down.right",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "dynamic_resolution_target",
                 "hasDetail": true,
                 "icon": "gauge",
                 "type": value(forKey: "typeSlider") as Any,
                 "min": 30,
                 "max": 120
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "vsync",
                 "hasDetail": true,
                 "icon": "rectangle.on.rectangle",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "frame_pacing",
                 "hasDetail": true,
                 "icon": "metronome",
                 "type": value(forKey: "typePickField") as Any,
                 "enableCondition": whenNotInGame,
                 "pickKeys": ["stable", "low_latency"],
                 "pickList": ["Stable (FIFO)", "Low latency (mailbox-style)"]
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "zink_descriptors_lazy",
                 "hasDetail": true,
                 "icon": "flask",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "mvk_sync_submits_off",
                 "hasDetail": true,
                 "icon": "flask",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "performance_hud",
                 "hasDetail": true,
                 "icon": "waveform.path.ecg",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": {
                     return CAMetalLayer.instancesRespond(to: Selector(("developerHUDProperties")))
                 } as PrefEnableCondition
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "mobilegl_fast_shader_load",
                 "hasDetail": true,
                 "icon": "hare",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "mobilegl_buffer_compat",
                 "hasDetail": true,
                 "icon": "square.stack.3d.up",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "mobilegl_relaxed",
                 "hasDetail": true,
                 "icon": "slider.horizontal.3",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "moltenvk_fast_math",
                 "hasDetail": true,
                 "icon": "bolt",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "moltenvk_argument_buffers",
                 "hasDetail": true,
                 "icon": "square.grid.3x3",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "moltenvk_smooth_scaling",
                 "hasDetail": true,
                 "icon": "arrow.up.left.and.arrow.down.right",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "fullscreen_airplay",
                 "hasDetail": true,
                 "icon": "airplayvideo",
                 "type": value(forKey: "typeSwitch") as Any,
                 "action": { [weak self] enabled in
                     guard let self else { return }
                     if self.navigationController != nil { return }
                     if UIApplication.shared.connectedScenes.count < 2 { return }
                     if enabled {
                         _ = self.presentingViewController?.perform(Selector(("switchToExternalDisplay")))
                     } else {
                         _ = self.presentingViewController?.perform(Selector(("switchToInternalDisplay")))
                     }
                 } as PrefBoolAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "silence_other_audio",
                 "hasDetail": true,
                 "icon": "speaker.slash",
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "silence_with_switch",
                 "hasDetail": true,
                 "icon": "speaker.zzz",
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "allow_microphone",
                 "hasDetail": true,
                 "icon": "mic",
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any])
            ] as [NSDictionary], [
                // Control settings
                NSDictionary(dictionary: ["icon": "gamecontroller"] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "default_gamepad_ctrl",
                 "icon": "hammer",
                 "type": value(forKey: "typeChildPane") as Any,
                 "enableCondition": whenNotInGame,
                 "canDismissWithSwipe": false,
                 "class": LauncherPrefContCfgViewController.self
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "controller_navigation",
                 "icon": "gamecontroller",
                 "hasDetail": true,
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "keyboard_shortcuts",
                 "icon": "keyboard",
                 "hasDetail": true,
                 "type": value(forKey: "typeButton") as Any,
                 "suppressDoneAlert": true,
                 "enableCondition": whenNotInGame,
                 "action": { [weak self] in self?.showKeyboardShortcuts() } as PrefAction
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "hardware_hide",
                 "icon": "eye.slash",
                 "hasDetail": true,
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "recording_hide",
                 "icon": "eye.slash",
                 "hasDetail": true,
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "touch_input_mode",
                 "hasDetail": true,
                 "icon": "hand.point.up.left",
                 "type": value(forKey: "typePickField") as Any,
                 "pickKeys": ["auto", "original"],
                 "pickList": [localize("preference.touch_input_mode.auto", nil),
                              localize("preference.touch_input_mode.original", nil)],
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "touch_shortcuts",
                 "hasDetail": true,
                 "icon": "rectangle.and.hand.point.up.left",
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "gesture_mouse",
                 "icon": "cursorarrow.click",
                 "hasDetail": true,
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "gesture_hotbar",
                 "icon": "hand.tap",
                 "hasDetail": true,
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "disable_haptics",
                 "icon": "wave.3.left",
                 "hasDetail": false,
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "slideable_hotbar",
                 "hasDetail": true,
                 "icon": "slider.horizontal.below.rectangle",
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "press_duration",
                 "hasDetail": true,
                 "icon": "cursorarrow.click.badge.clock",
                 "type": value(forKey: "typeSlider") as Any,
                 "min": 100,
                 "max": 1000
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "button_scale",
                 "hasDetail": true,
                 "icon": "aspectratio",
                 "type": value(forKey: "typeSlider") as Any,
                 "min": 50, // 80?
                 "max": 500
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "mouse_scale",
                 "hasDetail": true,
                 "icon": "arrow.up.left.and.arrow.down.right.circle",
                 "type": value(forKey: "typeSlider") as Any,
                 "min": 25,
                 "max": 300
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "mouse_speed",
                 "hasDetail": true,
                 "icon": "cursorarrow.motionlines",
                 "type": value(forKey: "typeSlider") as Any,
                 "min": 25,
                 "max": 300
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "virtmouse_enable",
                 "hasDetail": true,
                 "icon": "cursorarrow.rays",
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "mouse_cursor",
                 "hasDetail": true,
                 "icon": "cursorarrow",
                 "type": value(forKey: "typeChildPane") as Any,
                 "canDismissWithSwipe": true,
                 "class": LauncherPrefMouseCursorViewController.self
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "gyroscope_enable",
                 "hasDetail": true,
                 "icon": "gyroscope",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": {
                     return UIDevice.current.userInterfaceIdiom != .tv
                 } as PrefEnableCondition
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "gyroscope_invert_x_axis",
                 "hasDetail": true,
                 "icon": "arrow.left.and.right",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": {
                     return UIDevice.current.userInterfaceIdiom != .tv
                 } as PrefEnableCondition
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "gyroscope_sensitivity",
                 "hasDetail": true,
                 "icon": "move.3d",
                 "type": value(forKey: "typeSlider") as Any,
                 "min": 50,
                 "max": 300,
                 "enableCondition": {
                     return UIDevice.current.userInterfaceIdiom != .tv
                 } as PrefEnableCondition
                ] as [AnyHashable: Any])
            ] as [NSDictionary], [
                // Java tweaks
                NSDictionary(dictionary: ["icon": "sparkles"] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "manage_runtime",
                 "hasDetail": true,
                 "icon": "cube",
                 "type": value(forKey: "typeChildPane") as Any,
                 "canDismissWithSwipe": true,
                 "class": LauncherPrefManageJREViewController.self,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "java_args",
                 "hasDetail": true,
                 "icon": "slider.vertical.3",
                 "type": value(forKey: "typeTextField") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "env_variables",
                 "hasDetail": true,
                 "icon": "terminal",
                 "type": value(forKey: "typeTextField") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "auto_ram",
                 "hasDetail": true,
                 "icon": "slider.horizontal.3",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame,
                 "warnCondition": { _ in
                     return !isJailbroken
                 } as PrefWarnCondition,
                 "warnKey": "auto_ram_warn",
                 "requestReload": true
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "allocated_memory",
                 "hasDetail": true,
                 "icon": "memorychip",
                 "type": value(forKey: "typeSlider") as Any,
                 "min": 250,
                 "max": Double(ProcessInfo.processInfo.physicalMemory / 1048576) * 0.85,
                 "enableCondition": {
                     return !getPrefBool("java.auto_ram") && whenNotInGame()
                 } as PrefEnableCondition,
                 "warnCondition": { view in
                     guard let slider = view as? DBNumberedSlider else { return false }
                     return Double(slider.value) >= Double(ProcessInfo.processInfo.physicalMemory / 1048576) * 0.37
                 } as PrefWarnCondition,
                 "warnKey": "mem_warn"
                ] as [AnyHashable: Any])
            ] as [NSDictionary], [
                // Debug settings - only recommended for developer use
                NSDictionary(dictionary: ["icon": "ladybug"] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "debug_always_attached_jit",
                 "hasDetail": true,
                 "icon": "app.connected.to.app.below.fill",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": {
                     return DeviceHasJITFlags(JITFlags(rawValue: JIT_FLAG_FORCE_MIRRORED.rawValue | JIT_FLAG_HAS_TXM.rawValue)) && whenNotInGame()
                 } as PrefEnableCondition
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "debug_skip_wait_jit",
                 "hasDetail": true,
                 "icon": "forward",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "debug_hide_home_indicator",
                 "hasDetail": true,
                 "icon": "iphone.and.arrow.forward",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": { [weak self] in
                     return
                         (self?.splitViewController?.view.safeAreaInsets.bottom ?? 0) > 0 ||
                         (self?.view.safeAreaInsets.bottom ?? 0) > 0
                 } as PrefEnableCondition
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "debug_ipad_ui",
                 "hasDetail": true,
                 "icon": "ipad",
                 "type": value(forKey: "typeSwitch") as Any,
                 "enableCondition": whenNotInGame
                ] as [AnyHashable: Any]),
                NSDictionary(dictionary: ["key": "debug_auto_correction",
                 "hasDetail": true,
                 "icon": "textformat.abc.dottedunderline",
                 "type": value(forKey: "typeSwitch") as Any
                ] as [AnyHashable: Any])
            ] as [NSDictionary]
        ]

        // Customization lives in the sidebar, above Share Log, not as a
        // section inside Settings (Mohamed, 2026-12-20). The appearance
        // rows above stay defined once, at index 1; the sidebar instance
        // shows only them, Settings shows everything else. Stored keys are
        // untouched either way (the rows keep prefSection general).
        if customizationOnly {
            prefSectionsVisible = true
            prefSections = ["customization"]
            prefContents = [prefContents![1]]
        } else {
            var sections = prefSections!
            sections.removeAll { $0 == "customization" }
            prefSections = sections
            var contents = prefContents!
            contents.remove(at: 1)
            prefContents = contents
        }

        super.viewDidLoad()
        if navigationController == nil {
            tableView.alpha = 0.9
        }
        if ProcessInfo.processInfo.isMacCatalystApp {
            let closeButton = UIButton(type: .close)
            closeButton.frame = closeButton.frame.offsetBy(dx: 10, dy: 10)
            closeButton.addTarget(self, action: #selector(actionClose), for: .touchUpInside)
            view.addSubview(closeButton)
        }
    }

    open override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if navigationController == nil {
            _ = presentingViewController?.perform(Selector(("updatePreferenceChanges")))
        }
    }

    @objc private func actionClose() {
        dismiss(animated: true, completion: nil)
    }

    // getenv() as the "%s" format argument it was: "(null)" when unset.
    private static func environmentValue(_ name: String) -> String {
        guard let value = getenv(name) else { return "(null)" }
        return String(cString: value)
    }

    // MARK: - UITableView

    open override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if prefIsSearching() {
            return nil
        }
        let section = prefOriginalSectionForDisplaySection(section)
        if section == 0, !customizationOnly { // Add to general section
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "(null)"
            return "Angel Aura Amethyst \(version)-\(AMConfigType) (\(AMConfigBranch)/\(AMConfigCommit))\n\(UIDevice.current.completeOSVersion) on \(HostManager.GetModelName() ?? "(null)") (\(Self.environmentValue("AME_DETECTEDINST")))\nPID: \(getpid())"
        }

        let footer = NSLocalizedString("preference.section.footer.\(prefSections![section])",
                                       tableName: "Localizable", bundle: .main, value: " ", comment: "")
        if footer == " " {
            return nil
        }
        return footer
    }

    // MARK: - Performance presets / keyboard shortcuts

    // Presets only set preference keys that already exist (PLPreferences
    // defaults / the rows in this screen). The renderer is deliberately
    // untouched: the right renderer depends on the Minecraft version.
    // Values stay NSNumber/String exactly as the Objective-C literals
    // were, so the applied-preset message prints 1/0, not true/false.
    private func performancePresets() -> [String: [String: Any]] {
        return [
            "fps": [
                "video.resolution": NSNumber(value: 75), "video.max_framerate": NSNumber(value: true),
                "video.dynamic_resolution": NSNumber(value: true),
                "video.dynamic_resolution_target": NSNumber(value: 120),
                "video.vsync": NSNumber(value: false), "video.frame_pacing": "low_latency",
                "video.moltenvk_fast_math": NSNumber(value: true),
                "video.moltenvk_argument_buffers": NSNumber(value: true)
            ],
            "quality": [
                "video.resolution": NSNumber(value: 100), "video.max_framerate": NSNumber(value: true),
                "video.dynamic_resolution": NSNumber(value: false),
                "video.vsync": NSNumber(value: true), "video.frame_pacing": "stable",
                "video.moltenvk_fast_math": NSNumber(value: true),
                "video.moltenvk_argument_buffers": NSNumber(value: true),
                "video.moltenvk_smooth_scaling": NSNumber(value: true)
            ],
            "battery": [
                "video.resolution": NSNumber(value: 50), "video.max_framerate": NSNumber(value: false),
                "video.dynamic_resolution": NSNumber(value: true),
                "video.dynamic_resolution_target": NSNumber(value: 30),
                "video.vsync": NSNumber(value: true), "video.frame_pacing": "stable",
                "general.battery_saver": NSNumber(value: true)
            ]
        ]
    }

    private func describePreset(_ preset: [String: Any]) -> String {
        var lines: [String] = []
        for key in preset.keys.sorted() {
            let value = preset[key]!
            let boolKeys: Set<String> = [
                "video.max_framerate", "video.dynamic_resolution",
                "video.vsync", "video.moltenvk_fast_math",
                "video.moltenvk_argument_buffers",
                "video.moltenvk_smooth_scaling", "general.battery_saver"]
            let shown = boolKeys.contains(key)
                ? (((value as? NSNumber)?.boolValue ?? false) ? "On" : "Off")
                : "\(value)"
            lines.append("\(key) = \(shown)")
        }
        return lines.joined(separator: "\n")
    }

    private func applyPerformancePreset(_ name: String) {
        let preset = performancePresets()[name]!
        var changed: [String] = []
        for key in preset.keys.sorted() {
            let old = getPrefObject(key)
            if !((old as? NSObject)?.isEqual(preset[key]) ?? false) {
                changed.append("\(key): \(old ?? "-") -> \(preset[key]!)")
            }
            setPrefObject(key, preset[key])
        }
        tableView.reloadData()
        playUISuccessSound()
        playUISuccessHaptic()
        let message = !changed.isEmpty
            ? changed.joined(separator: "\n")
            : localize("preset.already_set", nil)
        let alert = UIAlertController(
            title: localize("preset.applied.\(name)", nil),
            message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: localize("OK", nil),
                                      style: .default, handler: nil))
        present(alert, animated: true, completion: nil)
    }

    @objc private func showPerformancePresets() {
        let presets = performancePresets()
        let message = "\(localize("preset.message", nil))\n\n\(localize("preset.fps", nil))\n\(describePreset(presets["fps"]!))\n\n\(localize("preset.quality", nil))\n\(describePreset(presets["quality"]!))\n\n\(localize("preset.battery", nil))\n\(describePreset(presets["battery"]!))"
        let alert = UIAlertController(
            title: localize("preference.title.performance_preset", nil),
            message: message, preferredStyle: .alert)
        for name in ["fps", "quality", "battery"] {
            alert.addAction(UIAlertAction(
                title: localize("preset.\(name)", nil),
                style: .default,
                handler: { [weak self] _ in self?.applyPerformancePreset(name) }))
        }
        alert.addAction(UIAlertAction(title: localize("Cancel", nil),
                                      style: .cancel, handler: nil))
        present(alert, animated: true, completion: nil)
    }

    @objc private func showKeyboardShortcuts() {
        let alert = UIAlertController(
            title: localize("preference.title.keyboard_shortcuts", nil),
            message: localize("shortcut.list", nil),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: localize("OK", nil),
                                      style: .default, handler: nil))
        present(alert, animated: true, completion: nil)
    }

    // MARK: - Custom background / colour

    @objc private func editCustomBackground() {
        let sheet = UIAlertController(
            title: localize("preference.title.custom_background", nil),
            message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: localize("preference.title.wallpaper_library", nil),
                                      style: .default, handler: { [weak self] _ in
            self?.openWallpaperLibrary()
        }))
        sheet.addAction(UIAlertAction(title: localize("Choose from Photos", nil),
                                      style: .default, handler: { [weak self] _ in
            guard let self else { return }
            var configuration = PHPickerConfiguration()
            configuration.filter = .images
            configuration.selectionLimit = 1
            let picker = PHPickerViewController(configuration: configuration)
            picker.delegate = self
            self.present(picker, animated: true, completion: nil)
        }))
        if hasCustomBackground() {
            sheet.addAction(UIAlertAction(title: localize("Remove background", nil),
                                          style: .destructive, handler: { _ in
                clearCustomBackground()
                playUITapSound()
                playUISelectionHaptic()
            }))
        }
        sheet.addAction(UIAlertAction(title: localize("Cancel", nil),
                                      style: .cancel, handler: nil))
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(
            x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        present(sheet, animated: true, completion: nil)
    }

    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true, completion: nil)
        guard let provider = results.first?.itemProvider else { return }
        if !provider.canLoadObject(ofClass: UIImage.self) { return }
        provider.loadObject(ofClass: UIImage.self) { object, _ in
            guard let source = object as? UIImage else { return }
            // Downscale before saving: a full-resolution photo as a background
            // wastes memory and disk for no visible gain.
            let maxDimension: CGFloat = 2048
            let scale = min(1.0, maxDimension / max(source.size.width, source.size.height))
            let target = CGSize(width: round(source.size.width * scale), height: round(source.size.height * scale))
            let renderer = UIGraphicsImageRenderer(size: target)
            let resized = renderer.image { _ in
                source.draw(in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
            }
            let jpeg = resized.jpegData(compressionQuality: 0.85)
            DispatchQueue.main.async {
                var writeError: Error?
                var written = false
                if let jpeg {
                    do {
                        try jpeg.write(to: URL(fileURLWithPath: getCustomBackgroundPath()), options: .atomic)
                        written = true
                    } catch {
                        writeError = error
                    }
                }
                if !written {
                    playUIErrorSound()
                    playUIErrorHaptic()
                    showDialog(localize("Error", nil),
                               writeError?.localizedDescription ?? localize("Could not save the background image.", nil))
                    return
                }
                setPrefBool("general.custom_background", true)
                setPrefObject("general.wallpaper_id", "") // a photo, not a bundled wallpaper
                applyCustomTheme()
                playUISuccessSound()
                playUISuccessHaptic()
            }
        }
    }

    @objc private func editCustomColor() {
        let sheet = UIAlertController(
            title: localize("preference.title.custom_color", nil),
            message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: localize("Pick a color", nil),
                                      style: .default, handler: { [weak self] _ in
            guard let self else { return }
            let picker = UIColorPickerViewController()
            picker.delegate = self
            picker.supportsAlpha = false
            picker.selectedColor = getAccentColor()
            self.present(picker, animated: true, completion: nil)
        }))
        if getCustomAccentColor() != nil {
            sheet.addAction(UIAlertAction(title: localize("Reset to default", nil),
                                          style: .destructive, handler: { [weak self] _ in
                setPrefObject("general.custom_color", "")
                applyCustomTheme()
                self?.tableView.reloadData()
            }))
        }
        sheet.addAction(UIAlertAction(title: localize("Cancel", nil),
                                      style: .cancel, handler: nil))
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(
            x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        present(sheet, animated: true, completion: nil)
    }

    public func colorPickerViewControllerDidSelectColor(_ viewController: UIColorPickerViewController) {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        if !viewController.selectedColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha) { return }
        let hex = String(format: "#%02X%02X%02X",
                         Int(round(red * 255)), Int(round(green * 255)), Int(round(blue * 255)))
        setPrefObject("general.custom_color", hex)
        applyCustomTheme() // live: window tint + Play capsule update immediately
    }

    @objc private func editCurseForgeKey() {
        // Optional by design: CurseForge works with no key through the public mirror.
        // A key only makes it faster, so nothing here is required or nagged for.
        let alert = UIAlertController(title: localize("preference.title.curseforge_api_key", nil),
                                      message: localize("preference.description.curseforge_api_key", nil),
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.isSecureTextEntry = true
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.textContentType = UITextContentType(rawValue: "")
            field.placeholder = !(CurseForgeAPI.apiKey() ?? "").isEmpty
                ? localize("content.curseforge.key_present", nil)
                : localize("content.curseforge.key_placeholder", nil)
        }
        alert.addAction(UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: localize("Save", nil), style: .default, handler: { _ in
            let key = (alert.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty { return }
            do {
                try CurseForgeAPI.setAPIKey(key)
            } catch {
                showDialog(localize("Error", nil), error.localizedDescription)
            }
        }))
        if !(CurseForgeAPI.apiKey() ?? "").isEmpty {
            alert.addAction(UIAlertAction(title: localize("content.curseforge.remove_key", nil),
                                          style: .destructive, handler: { _ in
                do {
                    try CurseForgeAPI.setAPIKey("")
                } catch {
                    showDialog(localize("Error", nil), error.localizedDescription)
                }
            }))
        }
        present(alert, animated: true, completion: nil)
    }

    @objc private func openWallpaperLibrary() {
        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 14
        layout.minimumLineSpacing = 14
        layout.sectionInset = UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        let library = AMWallpaperLibraryViewController(collectionViewLayout: layout)
        let nav = UINavigationController(rootViewController: library)
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true, completion: nil)
    }
}

// Built-in wallpaper picker: previews are generated in code, tapping one
// applies it instantly through the custom-background mechanism (the
// picker stays open so the checkmark and live background confirm it).
// The first cell is the default/no-background reset; a custom photo
// picked from Photos keeps working and simply leaves every bundled
// wallpaper unchecked.
@objc(AMWallpaperLibraryViewController)
class AMWallpaperLibraryViewController: UICollectionViewController, UICollectionViewDelegateFlowLayout {

    private var items: [NSDictionary] {
        return [NSDictionary(dictionary: ["id": "", "title": localize("Default", nil)] as [AnyHashable: Any])]
            + ((bundledWallpapers() as? [NSDictionary]) ?? [])
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = localize("preference.title.wallpaper_library", nil)
        collectionView.backgroundColor = .systemGroupedBackground
        collectionView.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "wallpaper")
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self, action: #selector(closeLibrary))
        if hasCustomBackground() {
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: localize("Remove background", nil),
                style: .plain, target: self, action: #selector(removeBackground))
            navigationItem.leftBarButtonItem?.tintColor = .systemRed
        }
    }

    @objc private func closeLibrary() {
        dismiss(animated: true, completion: nil)
    }

    @objc private func removeBackground() {
        clearCustomBackground()
        playUITapSound()
        playUISelectionHaptic()
        navigationItem.leftBarButtonItem = nil
        collectionView.reloadData()
    }

    override func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        return items.count
    }

    func collectionView(_ collectionView: UICollectionView,
                        layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        let available = collectionView.bounds.size.width - 46
        let columns: CGFloat = available > 560 ? 3 : 2
        let itemWidth = floor((available - (columns - 1) * 14) / columns)
        return CGSize(width: itemWidth, height: itemWidth * 1.45)
    }

    override func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "wallpaper", for: indexPath)
        for subview in cell.contentView.subviews {
            subview.removeFromSuperview()
        }
        let item = items[indexPath.item]
        let wallpaperID = item["id"] as? String ?? ""
        let isDefault = wallpaperID.isEmpty
        let selected = isDefault ? !hasCustomBackground()
            : getBundledWallpaperID() == wallpaperID && hasCustomBackground()

        cell.contentView.layer.cornerRadius = 16
        cell.contentView.layer.cornerCurve = .continuous
        cell.contentView.clipsToBounds = true
        cell.contentView.layer.borderWidth = selected ? 3 : 0
        cell.contentView.layer.borderColor = getAccentColor().cgColor
        cell.contentView.backgroundColor = .secondarySystemGroupedBackground

        let preview = UIImageView()
        preview.contentMode = .scaleAspectFill
        preview.clipsToBounds = true
        preview.translatesAutoresizingMaskIntoConstraints = false
        if isDefault {
            preview.image = UIImage(systemName: "slash.circle")
            preview.tintColor = .secondaryLabel
            preview.contentMode = .center
        } else {
            preview.image = bundledWallpaperImage(wallpaperID, CGSize(width: 360, height: 640))
        }
        cell.contentView.addSubview(preview)

        let nameLabel = UILabel()
        nameLabel.text = item["title"] as? String
        nameLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        nameLabel.textColor = isDefault ? .label : .white
        nameLabel.backgroundColor = isDefault ? .clear
            : UIColor.black.withAlphaComponent(0.45)
        nameLabel.textAlignment = .center
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(nameLabel)

        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor),
            preview.topAnchor.constraint(equalTo: cell.contentView.topAnchor),
            preview.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor),
            nameLabel.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor),
            nameLabel.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor),
            nameLabel.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor),
            nameLabel.heightAnchor.constraint(equalToConstant: 32)
        ])

        if selected {
            let checkmark = UIImageView(image: UIImage(systemName: "checkmark.circle.fill"))
            checkmark.tintColor = getAccentColor()
            checkmark.backgroundColor = .white
            checkmark.layer.cornerRadius = 13
            checkmark.clipsToBounds = true
            checkmark.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(checkmark)
            NSLayoutConstraint.activate([
                checkmark.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 8),
                checkmark.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -8),
                checkmark.widthAnchor.constraint(equalToConstant: 26),
                checkmark.heightAnchor.constraint(equalToConstant: 26)
            ])
        }
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = item["title"] as? String
        cell.accessibilityTraits = selected ? [.button, .selected] : [.button]
        return cell
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        let item = items[indexPath.item]
        let wallpaperID = item["id"] as? String ?? ""
        if wallpaperID.isEmpty {
            removeBackground()
            return
        }
        if applyBundledWallpaper(wallpaperID) {
            if navigationItem.leftBarButtonItem == nil {
                navigationItem.leftBarButtonItem = UIBarButtonItem(
                    title: localize("Remove background", nil),
                    style: .plain, target: self, action: #selector(removeBackground))
                navigationItem.leftBarButtonItem?.tintColor = .systemRed
            }
            collectionView.reloadData()
        }
    }
}
