//
//  LauncherPreferences.swift
//  Amethyst-iOS
//
//  Swift conversion of LauncherPreferences.h/.m. Same behaviour,
//  strings, keys and constants. The public API was plain C functions,
//  so each one is exported with @_cdecl under its exact C name:
//  remaining Objective-C/C code links against the same symbols, and
//  Swift callers use them exactly as they used the imported C
//  functions. getEntitlementValue stays in utils.m (declared in
//  SwiftInterop.h now that LauncherPreferences.h is gone).
//
//  Bridging header is assumed to expose utils.h (localize).
//  RENDERER_NAME_* (renderer_info.h) are inlined at their macro values.
//

import AVFoundation
import Foundation
import QuartzCore
import UIKit

private var pref: PLPreferences?

public func loadPreferences(_ reset: Bool) {
    assert(getenv("AME_HOME") != nil)
    if reset {
        pref?.reset()
    } else {
        pref = PLPreferences(automaticMigrator: true)
    }
}

public func toggleIsolatedPref(_ forceEnable: Bool) {
    if pref?.instancePath == nil {
        let gameDir = getenv("GAME_DIR").map { String(cString: $0) }
            ?? "(null)"
        pref?.instancePath = "\(gameDir)/launcher_preferences.plist"
    }
    pref?.toggleIsolationForced(forceEnable)
}

public func getPrefObject(_ key: String) -> Any? {
    return pref?.getObject(key)
}

public func getPrefBool(_ key: String) -> Bool {
    return (getPrefObject(key) as? NSNumber)?.boolValue
        ?? (getPrefObject(key) as? NSString)?.boolValue ?? false
}

public func getPrefFloat(_ key: String) -> Float {
    return (getPrefObject(key) as? NSNumber)?.floatValue
        ?? (getPrefObject(key) as? NSString)?.floatValue ?? 0
}

public func getPrefInt(_ key: String) -> Int {
    return Int((getPrefObject(key) as? NSNumber)?.int32Value
        ?? (getPrefObject(key) as? NSString)?.intValue ?? 0)
}

public func setPrefObject(_ key: String, _ value: Any?) {
    _ = pref?.setObject(key, value: value)
}

public func setPrefBool(_ key: String, _ value: Bool) {
    setPrefObject(key, NSNumber(value: value))
}

public func setPrefFloat(_ key: String, _ value: Float) {
    setPrefObject(key, NSNumber(value: value))
}

public func setPrefInt(_ key: String, _ value: Int) {
    setPrefObject(key, NSNumber(value: value))
}

public func resetWarnings() {
    guard let globalPref = pref?.globalPref else { return }
    var warnings = globalPref.object(forKey: "warnings")
        as? NSMutableDictionary
    if warnings == nil,
       let immutable = globalPref.object(forKey: "warnings")
        as? NSDictionary {
        warnings = NSMutableDictionary(
            dictionary: immutable as [AnyHashable: Any])
        globalPref.setObject(warnings!, forKey: "warnings" as NSString)
    }
    guard let warnings else { return }
    for case let key as String in warnings.allKeys {
        warnings.setObject(true, forKey: key as NSString)
    }
}

// MARK: Safe area

public func getSafeArea(_ screenBounds: CGRect) -> CGRect {
    var safeArea = (getPrefObject("control.control_safe_area") as? String)
        .map { NSCoder.uiEdgeInsets(for: $0) } ?? .zero
    if screenBounds.size.width < screenBounds.size.height {
        safeArea = UIEdgeInsets(top: safeArea.right, left: safeArea.top,
                                bottom: safeArea.left, right: safeArea.bottom)
    }
    return screenBounds.inset(by: safeArea)
}

public func setSafeArea(_ screenSize: CGSize, _ frame: CGRect) {
    let safeArea: UIEdgeInsets
    // TODO: make safe area consistent across opposite orientations?
    if screenSize.width < screenSize.height {
        safeArea = UIEdgeInsets(
            top: frame.origin.x,
            left: screenSize.height - frame.maxY,
            bottom: screenSize.width - frame.maxX,
            right: frame.origin.y)
    } else {
        safeArea = UIEdgeInsets(
            top: frame.origin.y,
            left: frame.origin.x,
            bottom: screenSize.height - frame.maxY,
            right: screenSize.width - frame.maxX)
    }
    setPrefObject("control.control_safe_area",
                  NSCoder.string(for: safeArea))
}

public func getDefaultSafeArea() -> UIEdgeInsets {
    var safeArea = UIApplication.shared.windows.first?.safeAreaInsets
        ?? .zero
    let screenSize = UIScreen.main.bounds.size
    if screenSize.width < screenSize.height {
        safeArea.left = safeArea.top
        safeArea.right = safeArea.bottom
    }
    safeArea.top = 0
    safeArea.bottom = 0
    return safeArea
}

// MARK: Java runtime

public func getSelectedJavaHome(_ defaultJRETag: String,
                                _ minVersion: Int32) -> String? {
    var pref = getPrefObject("java.java_homes") as? NSDictionary
    let selected = pref?.object(forKey: "0") as? NSDictionary
    var selectedVer = selected?.object(forKey: defaultJRETag) as? String
    if minVersion > Int32((selectedVer as NSString?)?.intValue ?? 0) {
        // Existing profiles may predate a bundled runtime or never have opened
        // Manage Runtimes; supplement the configured map with bundled runtimes.
        let available = pref.map {
            NSMutableDictionary(dictionary: $0 as [AnyHashable: Any])
        } ?? NSMutableDictionary()
        let root = (Bundle.main.bundlePath as NSString)
            .appendingPathComponent("java_runtimes")
        let files = FileManager.default
        for name in (try? files.contentsOfDirectory(atPath: root)) ?? [] {
            if !name.hasPrefix("java-") { continue }
            let version = Int32((String(name.dropFirst(5)) as NSString)
                .intValue)
            if version < minVersion
                || name != "java-\(version)-openjdk" { continue }
            let key = "\(version)"
            if available.object(forKey: key) == nil
                && files.fileExists(atPath:
                    ((root as NSString).appendingPathComponent(name)
                        as NSString)
                        .appendingPathComponent("lib/server/libjvm.dylib")) {
                available.setObject("internal", forKey: key as NSString)
            }
        }
        pref = available
        let sortedVersions = ((pref?.allKeys as? [String]) ?? [])
            .map { NSNumber(value: ($0 as NSString).integerValue) }
            .sorted { $0.compare($1) == .orderedAscending }
        var foundVer: String?
        for version in sortedVersions {
            if version.int32Value >= minVersion {
                foundVer = version.stringValue
                break
            }
        }
        if let foundVer {
            selectedVer = foundVer
        } else {
            // Preferences written before a bundled runtime existed (Java 25)
            // have no entry for it; use the bundled copy directly instead of
            // silently keeping the older selected runtime.
            let bundled = "\(Bundle.main.bundlePath)/java_runtimes/java-\(minVersion)-openjdk"
            if FileManager.default.fileExists(atPath: bundled) {
                return bundled
            }
            NSLog("Error: requested Java >= %d was not installed!",
                  minVersion)
            return nil
        }
    }

    var selectedDir = selectedVer.flatMap {
        pref?.object(forKey: $0) as? String
    }
    if selectedDir == "internal" {
        selectedDir = "\(Bundle.main.bundlePath)/java_runtimes/java-\(selectedVer ?? "(null)")-openjdk"
    } else {
        let ameHome = getenv("AME_HOME").map { String(cString: $0) }
            ?? "(null)"
        selectedDir = "\(ameHome)/java_runtimes/\(selectedDir ?? "(null)")"
    }

    if let selectedDir,
       FileManager.default.fileExists(atPath: selectedDir) {
        return selectedDir
    } else {
        NSLog("Error: selected runtime for %@ does not exist: %@",
              defaultJRETag, selectedDir ?? "(null)")
        return nil
    }
}

// MARK: Renderer

public func getRendererKeys(_ containsDefault: Bool) -> NSMutableArray {
    // RENDERER_NAME_* values from renderer_info.h, in the original order.
    let array = NSMutableArray(array: [
        "auto",
        "libgl4es_114.dylib",     // RENDERER_NAME_GL4ES
        "libtinygl4angle.dylib",  // RENDERER_NAME_MTL_ANGLE
        "libmobileglues.dylib",   // RENDERER_NAME_MOBILEGLUES
        "libMobileGL.dylib",      // RENDERER_NAME_MOBILEGL
        "libOSMesa.8.dylib",      // RENDERER_NAME_VK_ZINK
        "libMoltenVK.dylib",      // RENDERER_NAME_MOLTENVK
        "libvulkan.dylib",        // RENDERER_NAME_KOSMICKRISP
        "metallum-metal",         // RENDERER_NAME_METALLUM
    ])

    if containsDefault {
        array.insert("(default)", at: 0)
    }

    return array
}

public func getRendererNames(_ containsDefault: Bool) -> NSMutableArray {
    let array = NSMutableArray(array: [
        localize("preference.title.renderer.debug.auto", nil),
        localize("preference.title.renderer.debug.gl4es", nil),
        localize("preference.title.renderer.debug.angle", nil),
        localize("preference.title.renderer.debug.mg", nil),
        localize("preference.title.renderer.debug.mobilegl", nil),
        localize("preference.title.renderer.debug.zink", nil),
        localize("preference.title.renderer.debug.moltenvk", nil),
        localize("preference.title.renderer.debug.kosmickrisp", nil),
        "Metal (metallum, experimental, 26.x)",
    ])

    if containsDefault {
        array.insert("(default)", at: 0)
    }

    return array
}

// MARK: Custom background / accent colour

public let LauncherThemeDidChangeNotification =
    Notification.Name(rawValue: "LauncherThemeDidChange")

public func getCustomAccentColor() -> UIColor? {
    // nil when the default Amethyst purple is used
    guard let hex = getPrefObject("general.custom_color") as? String,
          hex.count == 7, hex.hasPrefix("#") else {
        return nil
    }
    var rgb: UInt32 = 0
    let scanner = Scanner(string: String(hex.dropFirst()))
    guard scanner.scanHexInt32(&rgb) else {
        return nil
    }
    return UIColor(red: CGFloat((rgb >> 16) & 0xFF) / 255.0,
                   green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
                   blue: CGFloat(rgb & 0xFF) / 255.0,
                   alpha: 1.0)
}

public func isChristmasThemeEnabled() -> Bool {
    // Default on (see PLPreferences defaults); the Settings toggle turns
    // the snow fully off. It is the only thing that controls the snow:
    // theme packs set it once when applied, then it is manual again.
    return getPrefBool("general.christmas_theme")
}

// MARK: Theme packs

// Ready-made theme packs (Settings > General): one tap sets the accent
// colour and the background gradient together. A manual custom colour or
// custom background image still wins over the pack. The Christmas pack
// also turns the Christmas snow toggle on (and the other packs turn it
// off) at apply time only; after that the snow toggle is manual again.
public func getThemePack() -> String {
    // "", "Amethyst Purple", "Midnight", "Christmas"
    let pack = getPrefObject("general.theme_pack") as? String
    if pack == "Amethyst Purple" || pack == "Midnight"
        || pack == "Christmas" {
        return pack!
    }
    return ""
}

private func themePackAccentColor() -> UIColor? {
    let pack = getThemePack()
    if pack == "Midnight" {
        return UIColor(red: 91 / 255.0, green: 127 / 255.0,
                       blue: 255 / 255.0, alpha: 1.0)
    }
    if pack == "Christmas" {
        return UIColor(red: 198 / 255.0, green: 32 / 255.0,
                       blue: 39 / 255.0, alpha: 1.0)
    }
    if pack == "Amethyst Purple" {
        return UIColor(red: 121 / 255.0, green: 56 / 255.0,
                       blue: 162 / 255.0, alpha: 1.0)
    }
    return nil
}

public func getThemeGradientColors(_ darkAppearance: Bool) -> [UIColor]? {
    // nil: no pack. Top-to-bottom background gradient for the pack, kept
    // pale in light appearance and deep in dark so grouped cards and
    // labels stay readable. A custom background image replaces this
    // entirely.
    let pack = getThemePack()
    if pack == "Amethyst Purple" {
        return darkAppearance ? [
            UIColor(red: 42 / 255.0, green: 21 / 255.0, blue: 64 / 255.0, alpha: 1.0),
            UIColor(red: 21 / 255.0, green: 10 / 255.0, blue: 36 / 255.0, alpha: 1.0),
        ] : [
            UIColor(red: 233 / 255.0, green: 222 / 255.0, blue: 245 / 255.0, alpha: 1.0),
            UIColor(red: 247 / 255.0, green: 242 / 255.0, blue: 252 / 255.0, alpha: 1.0),
        ]
    }
    if pack == "Midnight" {
        return darkAppearance ? [
            UIColor(red: 11 / 255.0, green: 16 / 255.0, blue: 38 / 255.0, alpha: 1.0),
            UIColor(red: 5 / 255.0, green: 7 / 255.0, blue: 15 / 255.0, alpha: 1.0),
        ] : [
            UIColor(red: 220 / 255.0, green: 227 / 255.0, blue: 242 / 255.0, alpha: 1.0),
            UIColor(red: 238 / 255.0, green: 241 / 255.0, blue: 248 / 255.0, alpha: 1.0),
        ]
    }
    if pack == "Christmas" {
        return darkAppearance ? [
            UIColor(red: 14 / 255.0, green: 42 / 255.0, blue: 26 / 255.0, alpha: 1.0),
            UIColor(red: 30 / 255.0, green: 14 / 255.0, blue: 18 / 255.0, alpha: 1.0),
        ] : [
            UIColor(red: 223 / 255.0, green: 240 / 255.0, blue: 226 / 255.0, alpha: 1.0),
            UIColor(red: 246 / 255.0, green: 239 / 255.0, blue: 234 / 255.0, alpha: 1.0),
        ]
    }
    return nil
}

public func applyThemePack(_ pack: String?) {
    setPrefObject("general.theme_pack", pack ?? "None")
    // One tap sets the snow to match the pack; afterwards the Christmas
    // toggle is manual again and is never fought by the pack (turning
    // snow back on under Midnight gives snow with the Midnight accent).
    // "None" leaves the toggle exactly as the user left it.
    if pack == "Christmas" {
        setPrefBool("general.christmas_theme", true)
    } else if pack == "Amethyst Purple" || pack == "Midnight" {
        setPrefBool("general.christmas_theme", false)
    }
    applyCustomTheme()
}

public func getAccentColor() -> UIColor {
    // custom colour, or the default purple. Precedence: a user-picked
    // custom colour always wins, then the theme pack, then the default
    // Amethyst purple. The Christmas snow toggle only controls the
    // snow; it no longer turns the whole app red by default (Mohamed,
    // 2026-12-19). Red remains available by explicitly picking the
    // Christmas theme pack.
    if let custom = getCustomAccentColor() { return custom }
    if let pack = themePackAccentColor() { return pack }
    return UIColor(red: 121 / 255.0, green: 56 / 255.0,
                   blue: 162 / 255.0, alpha: 1.0)
}

// MARK: Appearance / animated background / tinted glass / battery saver

// Appearance (Settings > General): "Auto" follows the system, or the
// user forces "Light" / "Dark". Applied live by applyCustomTheme().
public func getAppearanceSetting() -> String {
    let appearance = getPrefObject("general.appearance") as? String
    if appearance == "Light" || appearance == "Dark" {
        return appearance!
    }
    return "Auto"
}

// Calm animated star layer behind the menu (Settings > General, default
// on, subtle). Paused in the background, in game, and by battery saver.
public func isAnimatedBackgroundEnabled() -> Bool {
    return getPrefBool("general.animated_background")
}

// Blur overlay over the custom background / wallpaper (Settings >
// General, default on for readability). Off shows the image sharp.
public func isBackgroundBlurEnabled() -> Bool {
    return getPrefBool("general.background_blur")
}

// Liquid Glass capsules take a subtle tint from the accent / custom
// background (Settings > General, default on). The Play capsule keeps
// its established accent tint either way; the toggle controls the
// profile-selector capsule (and the background-derived part of Play).
public func isTintedGlassEnabled() -> Bool {
    return getPrefBool("general.tinted_glass")
}

// Battery saver (Settings > General, default on): at <=20% battery
// (unplugged) or in Low Power Mode, snow and the star layer pause until
// the battery recovers. Turning the toggle off is a manual override.
public func isBatterySaverEnabled() -> Bool {
    return getPrefBool("general.battery_saver")
}

private var batterySaverObserversRegistered = false

private func registerBatterySaverObservers() {
    if batterySaverObserversRegistered { return }
    batterySaverObserversRegistered = true
    // Battery level/state are only reported with monitoring on.
    UIDevice.current.isBatteryMonitoringEnabled = true
    // Any change may flip the saver on or off; observers (split
    // view) re-read isBatterySaverActive() and pause/resume the
    // snow and star layer, so recovery restores effects by itself.
    let notify: (Notification) -> Void = { _ in
        NotificationCenter.default.post(
            name: LauncherThemeDidChangeNotification, object: nil)
    }
    for name in [UIDevice.batteryLevelDidChangeNotification,
                 UIDevice.batteryStateDidChangeNotification,
                 NSNotification.Name.NSProcessInfoPowerStateDidChange] {
        NotificationCenter.default.addObserver(
            forName: name, object: nil, queue: .main, using: notify)
    }
}

public func isBatterySaverActive() -> Bool {
    registerBatterySaverObservers()
    if !isBatterySaverEnabled() { return false } // manual override wins
    if ProcessInfo.processInfo.isLowPowerModeEnabled { return true }
    let device = UIDevice.current
    let level = device.batteryLevel // -1 when unknown
    let unplugged = device.batteryState == .unplugged
        || device.batteryState == .unknown
    return level >= 0 && level <= 0.20 && unplugged
}

private var cachedAverageImage: UIImage?
private var cachedAverageColor: UIColor?

private func customBackgroundAverageColor() -> UIColor? {
    guard let image = getCustomBackgroundImage() else { return nil }
    // One-pixel draw = average colour; cached by the image identity,
    // which getCustomBackgroundImage() already caches by file date.
    if cachedAverageImage === image { return cachedAverageColor }
    var pixel: [UInt8] = [0, 0, 0, 0]
    let space = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: &pixel, width: 1, height: 1, bitsPerComponent: 8,
        bytesPerRow: 4, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    if let cgImage = image.cgImage {
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    }
    cachedAverageImage = image
    cachedAverageColor = UIColor(red: CGFloat(pixel[0]) / 255.0,
                                 green: CGFloat(pixel[1]) / 255.0,
                                 blue: CGFloat(pixel[2]) / 255.0,
                                 alpha: 1.0)
    return cachedAverageColor
}

private func glassTintSourceColor() -> UIColor {
    // The chosen background tints the glass when there is one;
    // otherwise the accent colour does.
    return customBackgroundAverageColor() ?? getAccentColor()
}

// nil when tinted glass is off
public func getGlassTintColor(_ alpha: CGFloat) -> UIColor? {
    if !isTintedGlassEnabled() { return nil }
    return glassTintSourceColor().withAlphaComponent(alpha)
}

public func getPlayGlassTintColor() -> UIColor {
    // Play keeps its established accent tint at alpha 0.5 (white title
    // stays readable); with tinted glass on, a custom background blends
    // halfway into it. Turning tinted glass off returns Play to the
    // plain accent and the selector capsule to untinted glass.
    let accent = getAccentColor()
    let background = isTintedGlassEnabled()
        ? customBackgroundAverageColor() : nil
    guard let background else {
        return accent.withAlphaComponent(0.5)
    }
    var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0
    var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0
    accent.getRed(&ar, green: &ag, blue: &ab, alpha: nil)
    background.getRed(&br, green: &bg, blue: &bb, alpha: nil)
    return UIColor(red: (ar + br) / 2, green: (ag + bg) / 2,
                   blue: (ab + bb) / 2, alpha: 0.5)
}

public func hasThemedBackground() -> Bool {
    // custom image, pack gradient, or star layer. Page/table
    // backgrounds are cleared whenever something themed sits behind
    // them: a custom image, a pack gradient, or the star layer (when
    // it is actually running, i.e. not paused by battery saver).
    if hasCustomBackground() { return true }
    if getThemeGradientColors(false) != nil { return true }
    return isAnimatedBackgroundEnabled() && !isBatterySaverActive()
}

public func getCustomBackgroundPath() -> String! {
    guard let home = getenv("AME_HOME") else { return nil }
    return "\(String(cString: home))/custom_background.jpg"
}

private var attemptedWallpaperID: String?

public func hasCustomBackground() -> Bool {
    let path = getCustomBackgroundPath()
    if !getPrefBool("general.custom_background") || path == nil {
        return false
    }
    if FileManager.default.fileExists(atPath: path!) {
        return true
    }
    // A built-in wallpaper is selected but its image file does not
    // exist yet: this is a new user starting on the default Amethyst
    // Geode wallpaper, whose preference defaults are set before any
    // image has been generated. Draw and save it once, through the
    // same file a picked wallpaper uses. Removing the background
    // clears both preferences, so this never brings a removed
    // wallpaper back; a photo background has no wallpaper ID and is
    // left alone if its file goes missing.
    let wallpaperID = getBundledWallpaperID()
    if wallpaperID.isEmpty {
        return false
    }
    if attemptedWallpaperID == wallpaperID {
        return false
    }
    attemptedWallpaperID = wallpaperID
    let image = bundledWallpaperImage(
        wallpaperID, CGSize(width: 1080, height: 1920))
    let jpeg = image?.jpegData(compressionQuality: 0.85)
    guard let jpeg else {
        return false
    }
    try? FileManager.default.createDirectory(
        atPath: (path! as NSString).deletingLastPathComponent,
        withIntermediateDirectories: true, attributes: nil)
    if (try? jpeg.write(to: URL(fileURLWithPath: path!),
                        options: .atomic)) == nil {
        return false
    }
    NSLog("[LauncherPreferences] Generated default wallpaper %@",
          wallpaperID)
    return true
}

private var cachedBackgroundImage: UIImage?
private var cachedBackgroundDate: Date?

public func getCustomBackgroundImage() -> UIImage? {
    // nil when unset/unreadable
    if !hasCustomBackground() { return nil }
    // Cache by file modification date so picking a new image (or removing
    // it) is picked up without restarting, without re-decoding every time.
    let path = getCustomBackgroundPath()!
    let date = (try? FileManager.default
        .attributesOfItem(atPath: path))?[.modificationDate] as? Date
    if let cachedBackgroundImage, cachedBackgroundDate == date {
        return cachedBackgroundImage
    }
    cachedBackgroundImage = UIImage(contentsOfFile: path)
    cachedBackgroundDate = date
    return cachedBackgroundImage
}

// window tint + notify observers (split view, Play capsule)
public func applyCustomTheme() {
    registerBatterySaverObservers()
    // The accent (custom colour, theme pack, or the default Amethyst
    // purple) always tints the window, so the default look is purple
    // everywhere instead of the system blue or the old Christmas red.
    let accent = getAccentColor()
    // Auto follows the system appearance live; Light/Dark force it.
    let appearance = getAppearanceSetting()
    let style: UIUserInterfaceStyle = appearance == "Light" ? .light
        : (appearance == "Dark" ? .dark : .unspecified)
    for scene in UIApplication.shared.connectedScenes {
        guard let scene = scene as? UIWindowScene else { continue }
        for window in scene.windows {
            window.tintColor = accent // nil restores the system default tint
            window.overrideUserInterfaceStyle = style
        }
    }
    NotificationCenter.default.post(
        name: LauncherThemeDidChangeNotification, object: nil)
}

private var kThemeOriginalBackgroundKeyStorage: UInt8 = 0
private var kThemeOriginalBackgroundKey: UnsafeRawPointer {
    return UnsafeRawPointer(&kThemeOriginalBackgroundKeyStorage)
}

// Undo any background this file cleared earlier in the session. Used for
// cell subtrees, which must keep their own card colours (see below).
private func restoreThemeBackgrounds(_ root: UIView) {
    if let original = objc_getAssociatedObject(
        root, kThemeOriginalBackgroundKey) {
        root.backgroundColor = (original as? NSNull) != nil
            ? nil : original as? UIColor
        objc_setAssociatedObject(
            root, kThemeOriginalBackgroundKey, nil,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    for subview in root.subviews {
        restoreThemeBackgrounds(subview)
    }
}

// Cards keep the old system look (Mohamed, 2026-12-19): no accent-
// tinted glass background and no coloured border on cells. The
// themed background/wallpaper and the snow behind the table are
// untouched; only the cell itself goes back to its own colours.
// This also strips the glass background an earlier build in the
// same session may have installed on a reused cell.
private func AMRestoreOldCardCell(_ cell: UIView) {
    restoreThemeBackgrounds(cell)
    if let tableCell = cell as? UITableViewCell {
        if tableCell.backgroundView?.accessibilityIdentifier
            == "amethyst-glass-card" {
            tableCell.backgroundView = nil
        }
        if tableCell.selectedBackgroundView?.accessibilityIdentifier
            == "amethyst-glass-card" {
            tableCell.selectedBackgroundView = nil
        }
    } else if let collectionCell = cell as? UICollectionViewCell {
        if collectionCell.backgroundView?.accessibilityIdentifier
            == "amethyst-glass-card" {
            collectionCell.backgroundView = nil
        }
        if collectionCell.selectedBackgroundView?.accessibilityIdentifier
            == "amethyst-glass-card" {
            collectionCell.selectedBackgroundView = nil
        }
    }
}

// clear/restore table & page backgrounds
public func applyCustomBackgroundToViewTree(_ root: UIView?) {
    guard let root else { return }
    let custom = hasThemedBackground()
    if root is UITableViewCell || root is UICollectionViewCell {
        AMRestoreOldCardCell(root)
        return
    }
    // Clear every plain container/page background in the whole split
    // hierarchy (menu, profiles, settings, mods, ...) so the themed
    // background shows across the entire app, not just behind the
    // sidebar. Cells, controls, labels, images, glass/effect views and
    // rounded cards/buttons keep their colours for readability.
    let identifier = root.accessibilityIdentifier
    let isPageBackground = !(root is UITableViewCell)
        && !(root is UICollectionViewCell)
        && !(root is UIControl)
        && !(root is UILabel)
        && !(root is UIImageView)
        && !(root is UIVisualEffectView)
        && !(root is UISearchBar)
        && !(root is UINavigationBar)
        && !(root is UIToolbar)
        && root.layer.cornerRadius == 0
        && identifier != "custom-background"
        && identifier != "animated-background"
        && identifier != "christmas-snow"
        && identifier != "amethyst-intro"
    if isPageBackground {
        var original = objc_getAssociatedObject(
            root, kThemeOriginalBackgroundKey)
        if original == nil {
            original = root.backgroundColor ?? NSNull()
            objc_setAssociatedObject(
                root, kThemeOriginalBackgroundKey, original,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        root.backgroundColor = custom ? UIColor.clear
            : ((original as? NSNull) != nil
                ? nil : original as? UIColor)
    }
    for subview in root.subviews {
        applyCustomBackgroundToViewTree(subview)
    }
}

// MARK: Intro / UI sounds / haptics

// Short animated intro: the Amethyst logo fades/scales in with an accent
// glow ring drawing around it, then fades out. It sits over the already
// loaded menu (nothing waits on it), lasts ~1.1s, any tap dismisses it
// immediately, and it is skipped entirely when the Settings toggle is
// off, Low Power Mode is on, or Reduce Motion is enabled.
@objc(AMIntroOverlayView)
final class AMIntroOverlayView: UIView {
    var onDismiss: (() -> Void)?
    var dismissed = false

    @objc func dismissIntro() {
        if dismissed { return }
        dismissed = true
        let completion = onDismiss
        onDismiss = nil
        UIView.animate(withDuration: 0.22, delay: 0,
                       options: .beginFromCurrentState,
                       animations: { self.alpha = 0 },
                       completion: { _ in
            self.removeFromSuperview()
            completion?()
        })
    }
}

private var introShownThisLaunch = false

public func showIntroAnimationIfNeeded(
    _ hostView: UIView?,
    _ completion: (@convention(block) () -> Void)?) {
    if introShownThisLaunch || hostView == nil
        || !getPrefBool("general.intro_animation")
        || ProcessInfo.processInfo.isLowPowerModeEnabled
        || UIAccessibility.isReduceMotionEnabled {
        completion?()
        return
    }
    introShownThisLaunch = true
    let hostView = hostView!
    // Never stack a second intro over the first (reopening from
    // LiveContainer can re-fire viewDidAppear in the same process).
    for subview in hostView.subviews {
        if subview.accessibilityIdentifier == "amethyst-intro" {
            completion?()
            return
        }
    }

    let overlay = AMIntroOverlayView(frame: hostView.bounds)
    overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    overlay.accessibilityIdentifier = "amethyst-intro"
    overlay.onDismiss = completion
    hostView.addSubview(overlay)
    hostView.bringSubviewToFront(overlay)

    // Modern opening screen: deep Amethyst-purple gradient, the app
    // icon as a rounded Liquid Glass-style tile with a soft glow,
    // the name in a rounded font and a small glass version pill.
    // (The old square icon inside a thin ring on flat black is gone.)
    let gradient = CAGradientLayer()
    gradient.frame = overlay.bounds
    gradient.colors = [
        UIColor(red: 43 / 255.0, green: 16 / 255.0, blue: 84 / 255.0, alpha: 1.0).cgColor,
        UIColor(red: 18 / 255.0, green: 8 / 255.0, blue: 38 / 255.0, alpha: 1.0).cgColor,
        UIColor(red: 8 / 255.0, green: 4 / 255.0, blue: 20 / 255.0, alpha: 1.0).cgColor,
    ]
    gradient.locations = [0.0, 0.55, 1.0]
    gradient.startPoint = CGPoint(x: 0.5, y: 0.0)
    gradient.endPoint = CGPoint(x: 0.5, y: 1.0)
    overlay.layer.addSublayer(gradient)

    // Soft accent glow behind the icon tile.
    let glow = UIView()
    glow.backgroundColor = getAccentColor().withAlphaComponent(0.45)
    glow.layer.cornerRadius = 90
    glow.layer.shadowColor = getAccentColor().cgColor
    glow.layer.shadowRadius = 60
    glow.layer.shadowOpacity = 0.9
    glow.layer.shadowOffset = .zero
    glow.alpha = 0
    glow.translatesAutoresizingMaskIntoConstraints = false
    overlay.addSubview(glow)

    let tap = UITapGestureRecognizer(
        target: overlay, action: #selector(AMIntroOverlayView.dismissIntro))
    overlay.addGestureRecognizer(tap)

    let logo = UIImage(named: "AppLogo")
        ?? UIImage(named: "AppIcon-Light60x60@2x")
    let logoView = UIImageView(image: logo)
    logoView.contentMode = .scaleAspectFill
    logoView.layer.cornerRadius = 34
    logoView.layer.cornerCurve = .continuous
    logoView.clipsToBounds = true
    logoView.layer.borderWidth = 1
    logoView.layer.borderColor = UIColor(white: 1.0, alpha: 0.25).cgColor
    logoView.translatesAutoresizingMaskIntoConstraints = false
    logoView.alpha = 0
    logoView.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
    overlay.addSubview(logoView)

    let nameLabel = UILabel()
    nameLabel.text = "Amethyst"
    let rounded = UIFontDescriptor
        .preferredFontDescriptor(withTextStyle: .largeTitle)
        .withDesign(.rounded)
    nameLabel.font = rounded.map { UIFont(descriptor: $0, size: 38) }
    nameLabel.textColor = UIColor.white
    nameLabel.textAlignment = .center
    nameLabel.alpha = 0
    nameLabel.transform = CGAffineTransform(translationX: 0, y: 10)
    nameLabel.translatesAutoresizingMaskIntoConstraints = false
    overlay.addSubview(nameLabel)

    // Glass version pill under the name.
    let pillEffect: UIVisualEffect
    if let glassEffectClass = NSClassFromString("UIGlassEffect")
        as? UIVisualEffect.Type {
        // +[UIGlassEffect effectWithStyle:] via the runtime, as before.
        let selector = Selector(("effectWithStyle:"))
        typealias EffectWithStyle =
            @convention(c) (AnyObject, Selector, Int) -> UIVisualEffect?
        if let rawImp = glassEffectClass.method(for: selector) {
            let imp = unsafeBitCast(rawImp, to: EffectWithStyle.self)
            pillEffect = imp(glassEffectClass, selector, 0)
                ?? UIBlurEffect(style: .systemUltraThinMaterialDark)
        } else {
            pillEffect = UIBlurEffect(style: .systemUltraThinMaterialDark)
        }
        pillEffect.setValue(getAccentColor().withAlphaComponent(0.35),
                            forKey: "tintColor")
    } else {
        pillEffect = UIBlurEffect(style: .systemUltraThinMaterialDark)
    }
    let versionPill = UIVisualEffectView(effect: pillEffect)
    versionPill.layer.cornerRadius = 15
    versionPill.layer.cornerCurve = .continuous
    versionPill.clipsToBounds = true
    versionPill.alpha = 0
    versionPill.translatesAutoresizingMaskIntoConstraints = false
    overlay.addSubview(versionPill)
    let versionLabel = UILabel()
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"]
        as? String ?? ""
    versionLabel.text = "Version \(version)"
    versionLabel.font = UIFont.systemFont(ofSize: 14, weight: .semibold)
    versionLabel.textColor = UIColor(white: 1.0, alpha: 0.9)
    versionLabel.textAlignment = .center
    versionLabel.translatesAutoresizingMaskIntoConstraints = false
    versionPill.contentView.addSubview(versionLabel)

    NSLayoutConstraint.activate([
        glow.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
        glow.centerYAnchor.constraint(equalTo: overlay.centerYAnchor,
                                      constant: -52),
        glow.widthAnchor.constraint(equalToConstant: 180),
        glow.heightAnchor.constraint(equalToConstant: 180),
        logoView.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
        logoView.centerYAnchor.constraint(equalTo: overlay.centerYAnchor,
                                          constant: -52),
        logoView.widthAnchor.constraint(equalToConstant: 136),
        logoView.heightAnchor.constraint(equalToConstant: 136),
        nameLabel.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
        nameLabel.topAnchor.constraint(equalTo: logoView.bottomAnchor,
                                       constant: 26),
        versionPill.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
        versionPill.topAnchor.constraint(equalTo: nameLabel.bottomAnchor,
                                         constant: 14),
        versionPill.heightAnchor.constraint(equalToConstant: 30),
        versionLabel.leadingAnchor.constraint(
            equalTo: versionPill.contentView.leadingAnchor, constant: 16),
        versionLabel.trailingAnchor.constraint(
            equalTo: versionPill.contentView.trailingAnchor, constant: -16),
        versionLabel.centerYAnchor.constraint(
            equalTo: versionPill.contentView.centerYAnchor),
    ])

    UIView.animate(withDuration: 0.7, delay: 0,
                   usingSpringWithDamping: 0.72,
                   initialSpringVelocity: 0.6,
                   options: .allowUserInteraction,
                   animations: {
        logoView.alpha = 1
        logoView.transform = .identity
        glow.alpha = 0.55
        nameLabel.alpha = 1
        nameLabel.transform = .identity
        versionPill.alpha = 1
    }, completion: nil)

    // Never hold the menu hostage: gone by ~1.3s even without a tap.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) {
        overlay.dismissIntro()
    }
}

// UI sounds are tiny tones generated in code (no bundled audio files),
// played through an ambient, mix-with-others session: the silent switch
// is respected and other audio is never interrupted. If the game has
// already claimed a playback/record session we stay silent rather than
// touching its audio configuration. Default: ON, kept very subtle.
private func AMToneWAVData(_ frequencies: [Double],
                           _ noteDuration: TimeInterval) -> Data {
    let sampleRate = 22050
    let framesPerNote = Int(Double(sampleRate) * noteDuration)
    let totalFrames = framesPerNote * frequencies.count
    var data = Data(count: 44 + totalFrames * 2)
    data.withUnsafeMutableBytes { rawBuffer in
        let bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress!
        "RIFF".withCString { memcpy(bytes, $0, 4) }
        var chunkSize = UInt32(36 + totalFrames * 2)
        memcpy(bytes + 4, &chunkSize, 4)
        "WAVEfmt ".withCString { memcpy(bytes + 8, $0, 8) }
        var subchunk: UInt32 = 16
        var byteRate = UInt32(sampleRate * 2)
        var audioFormat: UInt16 = 1
        var channels: UInt16 = 1
        var blockAlign: UInt16 = 2
        var bitsPerSample: UInt16 = 16
        memcpy(bytes + 16, &subchunk, 4)
        memcpy(bytes + 20, &audioFormat, 2)
        memcpy(bytes + 22, &channels, 2)
        var sampleRateValue = UInt32(sampleRate)
        memcpy(bytes + 24, &sampleRateValue, 4)
        memcpy(bytes + 28, &byteRate, 4)
        memcpy(bytes + 32, &blockAlign, 2)
        memcpy(bytes + 34, &bitsPerSample, 2)
        "data".withCString { memcpy(bytes + 36, $0, 4) }
        var dataSize = UInt32(totalFrames * 2)
        memcpy(bytes + 40, &dataSize, 4)
        let samples = UnsafeMutableRawPointer(bytes + 44)
            .bindMemory(to: Int16.self, capacity: totalFrames)
        for note in 0..<frequencies.count {
            let frequency = frequencies[note]
            for i in 0..<framesPerNote {
                let t = Double(i) / Double(sampleRate)
                let progress = Double(i) / Double(framesPerNote)
                let envelope = sin(Double.pi * progress) // soft attack + decay
                samples[note * framesPerNote + i] = Int16(
                    sin(2 * Double.pi * frequency * t) * envelope * 9000)
            }
        }
    }
    return data
}

private var uiSoundPlayers: [String: AVAudioPlayer] = [:]
private var uiSoundLastPlayed: Date?

private func AMPlayUISound(_ name: String, _ frequencies: [Double],
                           _ noteDuration: TimeInterval, _ volume: Float) {
    if !getPrefBool("general.ui_sounds") { return }
    let session = AVAudioSession.sharedInstance()
    // Never compete with audio that is already playing (e.g. the game);
    // otherwise the ambient + mix-with-others session below is safe and
    // respects the silent switch.
    if session.isOtherAudioPlaying { return }
    if let uiSoundLastPlayed,
       Date().timeIntervalSince(uiSoundLastPlayed) < 0.06 { return }
    uiSoundLastPlayed = Date()
    var player = uiSoundPlayers[name]
    if player == nil {
        player = try? AVAudioPlayer(
            data: AMToneWAVData(frequencies, noteDuration))
        guard let player else { return }
        player.volume = volume
        player.prepareToPlay()
        uiSoundPlayers[name] = player
    }
    guard let player else { return }
    try? session.setCategory(.ambient, options: .mixWithOthers)
    try? session.setActive(true)
    player.stop()
    player.currentTime = 0
    player.play()
}

public func playUITapSound() { AMPlayUISound("tap", [880], 0.055, 0.35) }

public func playUISuccessSound() {
    AMPlayUISound("success", [784, 1175], 0.09, 0.45)
}

public func playUIErrorSound() {
    AMPlayUISound("error", [311, 233], 0.11, 0.45)
}

// Subtle haptics only: light impact for Play, selection tick for
// selection changes, success/error notification for outcomes. The
// Settings toggle (and the existing in-game disable-haptics option)
// both turn these off.
private func AMHapticsEnabled() -> Bool {
    return getPrefBool("general.haptics")
        && !getPrefBool("control.disable_haptics")
}

public func playUISelectionHaptic() {
    if !AMHapticsEnabled() { return }
    UISelectionFeedbackGenerator().selectionChanged()
}

public func playUIPlayHaptic() {
    if !AMHapticsEnabled() { return }
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
}

public func playUISuccessHaptic() {
    if !AMHapticsEnabled() { return }
    UINotificationFeedbackGenerator().notificationOccurred(.success)
}

public func playUIErrorHaptic() {
    if !AMHapticsEnabled() { return }
    UINotificationFeedbackGenerator().notificationOccurred(.error)
}

// MARK: Built-in wallpapers

// Minecraft-style blocky landscapes drawn in code at pick time, so the
// library costs zero bundle size. Applying one writes the same
// custom_background.jpg a picked photo uses, so the split-view
// background, blur overlay and remove/reset flow all work unchanged.
private func AMColor(_ rgb: UInt32) -> UIColor {
    return UIColor(red: CGFloat((rgb >> 16) & 0xFF) / 255.0,
                   green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
                   blue: CGFloat(rgb & 0xFF) / 255.0, alpha: 1.0)
}

private struct AMWallpaperPalette {
    let title: String
    let style: String
    let skyTop: UInt32
    let skyBottom: UInt32
    let far: UInt32
    let top: UInt32
    let ground: UInt32
    let deep: UInt32
    let accent: UInt32
    let celestial: UInt32
    let stars: Bool
}

private let AMWallpaperPalettes: [String: AMWallpaperPalette] = [
    "amethyst_geode": AMWallpaperPalette(
        title: "Amethyst Geode", style: "geode",
        skyTop: 0x1B0F33, skyBottom: 0x4B2A85, far: 0x2E1B57,
        top: 0x7B4BC4, ground: 0x3A2566, deep: 0x241743,
        accent: 0xC39BFF, celestial: 0xE8D9FF, stars: true),
    "grassy_plains": AMWallpaperPalette(
        title: "Grassy Plains", style: "plains",
        skyTop: 0x5FA8E8, skyBottom: 0xBFE3FF, far: 0x6FA86B,
        top: 0x58B13C, ground: 0x8A5A33, deep: 0x5E3D22,
        accent: 0x2E7D32, celestial: 0xFFF3B0, stars: false),
    "sunset_mesa": AMWallpaperPalette(
        title: "Sunset Mesa", style: "mesa",
        skyTop: 0x3D2C63, skyBottom: 0xF28C4B, far: 0x9C4A2F,
        top: 0xD97742, ground: 0xB85C33, deep: 0x7E3B20,
        accent: 0xF4C95D, celestial: 0xFFD166, stars: false),
    "snowy_peaks": AMWallpaperPalette(
        title: "Snowy Peaks", style: "snow",
        skyTop: 0x2C4A73, skyBottom: 0xA8C8E8, far: 0x7E97B5,
        top: 0xF4F8FC, ground: 0x8B8F96, deep: 0x565B63,
        accent: 0x2F5D50, celestial: 0xFFFFFF, stars: true),
    "the_nether": AMWallpaperPalette(
        title: "The Nether", style: "nether",
        skyTop: 0x2B0605, skyBottom: 0x6E1408, far: 0x4A0E08,
        top: 0x8C2B1B, ground: 0x6E1F14, deep: 0x471208,
        accent: 0xFF8C1A, celestial: 0xFFB347, stars: false),
    "the_end": AMWallpaperPalette(
        title: "The End", style: "end",
        skyTop: 0x05030F, skyBottom: 0x1B1035, far: 0x2A1E4A,
        top: 0xE3E0A8, ground: 0xC9C48A, deep: 0x8F8A5E,
        accent: 0xB565D8, celestial: 0xF5F0FF, stars: true),
]

// @{id, title}
public func bundledWallpapers() -> NSMutableArray {
    let result = NSMutableArray()
    for wallpaperID in ["amethyst_geode", "grassy_plains",
                        "sunset_mesa", "snowy_peaks",
                        "the_nether", "the_end"] {
        result.add(NSDictionary(dictionary: [
            "id": wallpaperID,
            "title": AMWallpaperPalettes[wallpaperID]!.title,
        ]))
    }
    return result
}

// "" when a photo/none is in use
public func getBundledWallpaperID() -> String {
    return getPrefObject("general.wallpaper_id") as? String ?? ""
}

private var bundledWallpaperCache: [String: UIImage] = [:]

public func bundledWallpaperImage(_ wallpaperID: String,
                                  _ size: CGSize) -> UIImage? {
    guard let palette = AMWallpaperPalettes[wallpaperID],
          size.width >= 8, size.height >= 8 else { return nil }
    let cacheKey = String(format: "%@-%.0fx%.0f", wallpaperID,
                          size.width, size.height)
    if let cached = bundledWallpaperCache[cacheKey] { return cached }
    if bundledWallpaperCache.count > 24 {
        bundledWallpaperCache.removeAll()
    }

    // Deterministic per-wallpaper randomness so previews match the
    // applied background and re-renders look identical.
    var seed: UInt32 = 2166136261
    for character in wallpaperID.utf16 {
        seed = (seed ^ UInt32(character)) &* 16777619
    }
    func nextRandom() -> UInt32 {
        seed = seed &* 1664525 &+ 1013904223
        return seed >> 8
    }

    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let renderer = UIGraphicsImageRenderer(size: size, format: format)
    let image = renderer.image { context in
        let ctx = context.cgContext
        let width = size.width
        let height = size.height
        let style = palette.style

        // Sky gradient.
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let skyColors = [AMColor(palette.skyTop).cgColor,
                         AMColor(palette.skyBottom).cgColor]
        if let gradient = CGGradient(
            colorsSpace: colorSpace, colors: skyColors as CFArray,
            locations: nil) {
            ctx.drawLinearGradient(gradient, start: .zero,
                                   end: CGPoint(x: 0, y: height),
                                   options: [])
        }

        let block = width / 24.0

        if palette.stars {
            UIColor.white.setFill()
            for _ in 0..<90 {
                let starSize = max(2, block * 0.12)
                    * CGFloat(1 + nextRandom() % 2)
                ctx.fill(CGRect(
                    x: CGFloat(nextRandom() % UInt32(width)),
                    y: CGFloat(nextRandom() % UInt32(height * 0.55)),
                    width: starSize, height: starSize))
            }
        }

        // Square sun/moon with a soft blocky glow.
        let celestial = AMColor(palette.celestial)
        let orb = CGRect(x: width * 0.68, y: height * 0.10,
                         width: block * 3, height: block * 3)
        celestial.withAlphaComponent(0.25).setFill()
        ctx.fill(orb.insetBy(dx: -block * 0.7, dy: -block * 0.7))
        celestial.setFill()
        ctx.fill(orb)

        // Far blocky hills/mountains.
        AMColor(palette.far).setFill()
        var hillX: CGFloat = 0
        while hillX < width {
            let hillTop = height * (0.52
                + 0.10 * sin(hillX / width * 5.0 + CGFloat(seed % 7))
                + CGFloat(nextRandom() % 100) / 100.0 * 0.04)
            ctx.fill(CGRect(x: hillX, y: hillTop, width: block + 1,
                            height: height - hillTop))
            hillX += block
        }

        // Main terrain: one top block, then ground, then deep stone,
        // each speckled like Minecraft block textures.
        let topColor = AMColor(palette.top)
        let groundColor = AMColor(palette.ground)
        let deepColor = AMColor(palette.deep)
        var surfaceY: [CGFloat] = []
        var terrainX: CGFloat = 0
        while terrainX < width {
            var surface = height * (0.68
                + 0.07 * sin(terrainX / width * 4.0 + 1.3)
                + CGFloat(nextRandom() % 100) / 100.0 * 0.03)
            surface = floor(surface / block) * block
            surfaceY.append(surface)
            var y = surface
            while y < height {
                let base = y < surface + block ? topColor
                    : (y < surface + block * 4 ? groundColor : deepColor)
                base.setFill()
                ctx.fill(CGRect(x: terrainX, y: y, width: block + 1,
                                height: block + 1))
                // Pixel speckles.
                for _ in 0..<7 {
                    let shade: CGFloat = (nextRandom() % 2) != 0
                        ? 0.82 : 1.14
                    var r: CGFloat = 0, g: CGFloat = 0
                    var b: CGFloat = 0, a: CGFloat = 0
                    if base.getRed(&r, green: &g, blue: &b, alpha: &a) {
                        UIColor(red: min(1, r * shade),
                                green: min(1, g * shade),
                                blue: min(1, b * shade),
                                alpha: 1).setFill()
                    }
                    let pixel = block / 4
                    ctx.fill(CGRect(
                        x: terrainX + CGFloat(nextRandom() % 4) * pixel,
                        y: y + CGFloat(nextRandom() % 4) * pixel,
                        width: pixel, height: pixel))
                }
                y += block
            }
            terrainX += block
        }

        let accent = AMColor(palette.accent)
        if style == "plains" || style == "snow" {
            // Blocky trees: trunk column + leaf cube cluster.
            for _ in 0..<4 {
                let column = 2 + Int(nextRandom() % 20)
                if column >= surfaceY.count { continue }
                let x = CGFloat(column) * block
                let groundY = surfaceY[column]
                AMColor(0x5E3D22).setFill()
                ctx.fill(CGRect(x: x + block * 0.35,
                                y: groundY - block * 2,
                                width: block * 0.3, height: block * 2))
                accent.setFill()
                ctx.fill(CGRect(x: x - block * 0.6,
                                y: groundY - block * 3.6,
                                width: block * 2.2, height: block * 1.8))
                if style == "snow" {
                    UIColor.white.setFill()
                    ctx.fill(CGRect(x: x - block * 0.6,
                                    y: groundY - block * 3.6,
                                    width: block * 2.2,
                                    height: block * 0.35))
                }
            }
        } else if style == "geode" || style == "end" {
            // Amethyst crystals: tall diamonds with a bright core.
            for _ in 0..<7 {
                let column = 1 + Int(nextRandom() % 22)
                if column >= surfaceY.count { continue }
                let x = CGFloat(column) * block + block / 2
                let groundY = surfaceY[column]
                let crystalHeight = block
                    * (1.6 + CGFloat(nextRandom() % 100) / 45.0)
                let crystalWidth = block * 0.55
                let diamond = UIBezierPath()
                diamond.move(to: CGPoint(x: x,
                                         y: groundY - crystalHeight))
                diamond.addLine(to: CGPoint(
                    x: x + crystalWidth / 2,
                    y: groundY - crystalHeight * 0.35))
                diamond.addLine(to: CGPoint(x: x, y: groundY))
                diamond.addLine(to: CGPoint(
                    x: x - crystalWidth / 2,
                    y: groundY - crystalHeight * 0.35))
                diamond.close()
                accent.setFill()
                diamond.fill()
                UIColor.white.withAlphaComponent(0.55).setFill()
                ctx.fill(CGRect(x: x - crystalWidth * 0.08,
                                y: groundY - crystalHeight * 0.8,
                                width: crystalWidth * 0.16,
                                height: crystalHeight * 0.5))
            }
        } else if style == "nether" {
            // Lava pool along the bottom with bright speckles.
            var lavaX: CGFloat = 0
            while lavaX < width {
                AMColor(0xE85D04).setFill()
                ctx.fill(CGRect(x: lavaX, y: height - block * 1.4,
                                width: block + 1, height: block * 1.4))
                AMColor(0xFFC300).setFill()
                for _ in 0..<4 {
                    let pixel = block / 4
                    ctx.fill(CGRect(
                        x: lavaX + CGFloat(nextRandom() % 4) * pixel,
                        y: height - block * 1.4
                            + CGFloat(nextRandom() % 5) * pixel,
                        width: pixel, height: pixel))
                }
                lavaX += block
            }
        } else if style == "mesa" {
            // Cacti silhouettes.
            for _ in 0..<3 {
                let column = 2 + Int(nextRandom() % 20)
                if column >= surfaceY.count { continue }
                let x = CGFloat(column) * block
                let groundY = surfaceY[column]
                AMColor(0x2E6B34).setFill()
                ctx.fill(CGRect(x: x + block * 0.3,
                                y: groundY - block * 2.2,
                                width: block * 0.4, height: block * 2.2))
                ctx.fill(CGRect(x: x - block * 0.1,
                                y: groundY - block * 1.7,
                                width: block * 0.4, height: block * 0.3))
                ctx.fill(CGRect(x: x - block * 0.1,
                                y: groundY - block * 2.0,
                                width: block * 0.3, height: block * 0.6))
            }
        }
    }
    bundledWallpaperCache[cacheKey] = image
    return image
}

public func applyBundledWallpaper(_ wallpaperID: String) -> Bool {
    let image = bundledWallpaperImage(
        wallpaperID, CGSize(width: 1080, height: 1920))
    let jpeg = image?.jpegData(compressionQuality: 0.85)
    let path = getCustomBackgroundPath()
    guard let jpeg, let path,
          (try? jpeg.write(to: URL(fileURLWithPath: path),
                           options: .atomic)) != nil else {
        playUIErrorSound()
        playUIErrorHaptic()
        return false
    }
    setPrefBool("general.custom_background", true)
    setPrefObject("general.wallpaper_id", wallpaperID)
    applyCustomTheme()
    playUISuccessSound()
    playUISuccessHaptic()
    return true
}

// removes photo/bundled background + state
public func clearCustomBackground() {
    if let path = getCustomBackgroundPath() {
        try? FileManager.default.removeItem(atPath: path)
    }
    setPrefBool("general.custom_background", false)
    setPrefObject("general.wallpaper_id", "")
    applyCustomTheme()
}

// MARK: Latest-release news

private func AMNewsPlainNotes(_ body: Any?) -> String {
    guard let body = body as? String, !body.isEmpty else { return "" }
    let text = NSMutableString(string: body)
    // Drop markdown images/links' targets, headings, emphasis and code.
    let patterns = [
        "!\\[[^\\]]*\\]\\([^)]*\\)",
        "\\[([^\\]]+)\\]\\([^)]*\\)",
        "[#>*`_~]+",
        "https?://\\S+",
    ]
    for pattern in patterns {
        guard let regex = try? NSRegularExpression(pattern: pattern)
        else { continue }
        let template = pattern.hasPrefix("\\[") ? "$1" : " "
        regex.replaceMatches(
            in: text, range: NSRange(location: 0, length: text.length),
            withTemplate: template)
    }
    let words = (text as String).components(
        separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
    var joined = words.joined(separator: " ")
    if joined.count > 180 {
        joined = String(joined.prefix(177)) + "…"
    }
    return joined
}

public func dismissLatestReleaseNews(_ tag: String) {
    if !tag.isEmpty {
        setPrefObject("general.news_dismissed_tag", tag)
    }
}

private var newsFetchInFlight = false

// Latest-release news card data (GitHub releases API, cached, async,
// fails silently). Completion runs on the main queue, possibly twice:
// first with the cached copy (if any), then with fresh data. It is not
// called at all when there is nothing cached and the fetch fails.
public func fetchLatestReleaseNews(
    _ completion: (@convention(block) (NSDictionary) -> Void)?) {
    guard let completion else { return }
    let defaults = UserDefaults.standard
    let cached = defaults.dictionary(forKey: "amethyst.news.cache")
    if let cached, !cached.isEmpty {
        let cachedDict = NSDictionary(dictionary: cached)
        DispatchQueue.main.async { completion(cachedDict) }
    }
    let fetchedAt = defaults.object(forKey: "amethyst.news.fetchedAt")
        as? Date
    if let cached, !cached.isEmpty, let fetchedAt,
       Date().timeIntervalSince(fetchedAt) < 3600 {
        return // cache is fresh enough; never slow startup for news
    }
    if newsFetchInFlight { return }
    newsFetchInFlight = true

    let url = URL(string:
        "https://api.github.com/repos/Ayan4k/Amethyst-iOS/releases/latest")!
    var request = URLRequest(
        url: url, cachePolicy: .reloadIgnoringLocalCacheData,
        timeoutInterval: 10)
    request.setValue("application/vnd.github+json",
                     forHTTPHeaderField: "Accept")
    request.setValue("Amethyst-iOS", forHTTPHeaderField: "User-Agent")
    URLSession.shared.dataTask(with: request) { data, _, error in
        newsFetchInFlight = false
        guard error == nil, let data else {
            return // offline: cached card (or none) stays
        }
        let release = (try? JSONSerialization.jsonObject(with: data))
            as? NSDictionary
        guard let release,
              let tag = release.object(forKey: "tag_name") as? String,
              !tag.isEmpty,
              let page = release.object(forKey: "html_url") as? String,
              page.hasPrefix("https://github.com/Ayan4k/Amethyst-iOS/")
        else {
            return
        }
        var title = release.object(forKey: "name") as? String
        if title?.isEmpty ?? true {
            title = "Amethyst \(tag)"
        }
        var dateText = ""
        if let published = release.object(forKey: "published_at")
            as? String {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
            parser.timeZone = TimeZone(abbreviation: "UTC")
            if let date = parser.date(from: published) {
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                formatter.timeStyle = .none
                dateText = formatter.string(from: date)
            }
        }
        let news = NSDictionary(dictionary: [
            "tag": tag,
            "title": title!,
            "date": dateText,
            "notes": AMNewsPlainNotes(release.object(forKey: "body")),
            "url": page,
        ])
        defaults.set(news, forKey: "amethyst.news.cache")
        defaults.set(Date(), forKey: "amethyst.news.fetchedAt")
        DispatchQueue.main.async { completion(news) }
    }.resume()
}

// MARK: What's New

// What's New content, keyed by app version. To announce a future release,
// add one entry here with its version string (CFBundleShortVersionString);
// the splash then shows once on the first launch of that version.
private func whatsNewContent()
    -> [String: [String: [[String: String]]]] {
    return [
        "6.0": [
            "features": [
                ["icon": "cpu", "title": "Metal renderer",
                 "detail": "A new experimental Metal renderer for Minecraft 26.x. Pick it in Settings, Video, Renderer."],
                ["icon": "gauge.with.dots.needle.67percent", "title": "Faster gameplay",
                 "detail": "FPS improvements for smoother gameplay."],
                ["icon": "magnifyingglass", "title": "Search in Settings",
                 "detail": "Find any setting by name, right from the top of Settings."],
                ["icon": "clock", "title": "Playtime per profile",
                 "detail": "See how long you have played on each profile."],
                ["icon": "arrow.up.arrow.down", "title": "Rearrange profiles",
                 "detail": "Long-press a profile and drag it to put your profiles in any order."],
                ["icon": "photo.on.rectangle.angled", "title": "Custom background",
                 "detail": "Pick a photo from your library to use as the app background."],
                ["icon": "paintpalette", "title": "Custom color",
                 "detail": "Choose your own accent color for buttons and highlights."],
                ["icon": "snowflake", "title": "Christmas theme",
                 "detail": "Snow falls over the main menu. You can turn it off in Settings."],
                ["icon": "checkmark.circle", "title": "VPN and Memory status",
                 "detail": "Setup and the main menu now show a check or cross sign for your VPN and Memory Limit status."],
            ],
            "fixes": [
                ["icon": "square.and.arrow.up", "title": "Crash log sharing",
                 "detail": "Sharing the log after a crash no longer freezes the app."],
                ["icon": "wrench.and.screwdriver", "title": "Minecraft 1.20.1 and similar",
                 "detail": "Versions like 1.20.1 now launch correctly with OptiFine and shaders."],
                ["icon": "sun.max", "title": "Sodium and Iris on Metal",
                 "detail": "Fixed a crash when entering a world and a crash when closing the game."],
                ["icon": "doc.text", "title": "Better logs",
                 "detail": "The log now shows your LiveContainer version, which helps diagnose problems."],
            ],
        ],
    ]
}

@objc(WhatsNewViewController)
final class WhatsNewViewController: UIViewController {
    @objc var version: String?

    // Liquid Glass card (iOS 26+ UIGlassEffect via runtime lookup so older
    // SDKs still compile; falls back to a thin material blur).
    private func glassCard(tint: UIColor?,
                           cornerRadius radius: CGFloat)
        -> UIVisualEffectView {
        let effect: UIVisualEffect
        if let glassEffectClass = NSClassFromString("UIGlassEffect")
            as? UIVisualEffect.Type {
            let selector = Selector(("effectWithStyle:"))
            typealias EffectWithStyle =
                @convention(c) (AnyObject, Selector, Int) -> UIVisualEffect?
            if let rawImp = glassEffectClass.method(for: selector) {
                let imp = unsafeBitCast(rawImp, to: EffectWithStyle.self)
                effect = imp(glassEffectClass, selector, 0)
                    ?? UIBlurEffect(style: .systemUltraThinMaterial)
            } else {
                effect = UIBlurEffect(style: .systemUltraThinMaterial)
            }
            if let tint {
                effect.setValue(tint, forKey: "tintColor")
            }
            effect.setValue(true, forKey: "interactive")
        } else {
            effect = UIBlurEffect(style: .systemUltraThinMaterial)
        }
        let card = UIVisualEffectView(effect: effect)
        card.layer.cornerRadius = radius
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        return card
    }

    private func label(text: String, font: UIFont,
                       color: UIColor) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = font
        label.textColor = color
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func row(icon: String, title: String,
                     detail: String) -> UIView {
        let iconView = UIImageView(image: UIImage(systemName: icon))
        iconView.tintColor = getAccentColor()
        iconView.contentMode = .scaleAspectFit
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let textStack = UIStackView(arrangedSubviews: [
            label(text: title,
                  font: UIFont.preferredFont(forTextStyle: .headline),
                  color: UIColor.label),
            label(text: detail,
                  font: UIFont.preferredFont(forTextStyle: .subheadline),
                  color: UIColor.secondaryLabel),
        ])
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let row = glassCard(tint: nil, cornerRadius: 20)
        let content = row.contentView
        content.addSubview(iconView)
        content.addSubview(textStack)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(
                equalTo: content.leadingAnchor, constant: 16),
            iconView.topAnchor.constraint(
                equalTo: content.topAnchor, constant: 16),
            iconView.widthAnchor.constraint(equalToConstant: 28),
            iconView.heightAnchor.constraint(equalToConstant: 28),
            textStack.leadingAnchor.constraint(
                equalTo: iconView.trailingAnchor, constant: 12),
            textStack.trailingAnchor.constraint(
                equalTo: content.trailingAnchor, constant: -16),
            textStack.topAnchor.constraint(
                equalTo: content.topAnchor, constant: 14),
            textStack.bottomAnchor.constraint(
                equalTo: content.bottomAnchor, constant: -14),
        ])
        return row
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Liquid Glass sheet: clear background with a full-bleed glass
        // backdrop so the launcher (and the snow) shows through softly.
        view.backgroundColor = UIColor.clear
        let backdrop = glassCard(
            tint: getAccentColor().withAlphaComponent(0.12),
            cornerRadius: 0)
        view.addSubview(backdrop)
        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: view.topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        let content = version.flatMap { whatsNewContent()[$0] }

        let scrollView = UIScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        let appIcon = UIImage(named: "AppIcon-Light60x60@2x")
        let iconView = UIImageView(image: appIcon)
        iconView.contentMode = .scaleAspectFit
        iconView.layer.cornerRadius = 22
        iconView.clipsToBounds = true
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 80).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 80).isActive = true
        let iconRow = UIStackView(arrangedSubviews: [iconView])
        iconRow.alignment = .center
        stack.addArrangedSubview(iconRow)

        let title = label(
            text: "What's New in Amethyst \(version ?? "(null)")",
            font: UIFont.preferredFont(forTextStyle: .largeTitle),
            color: UIColor.label)
        title.textAlignment = .center
        stack.addArrangedSubview(title)

        for section in ["features", "fixes"] {
            let items = content?[section] ?? []
            if items.isEmpty { continue }
            stack.addArrangedSubview(label(
                text: section == "features" ? "Features" : "Fixes",
                font: UIFont.preferredFont(forTextStyle: .title2),
                color: UIColor.label))
            for item in items {
                stack.addArrangedSubview(row(
                    icon: item["icon"] ?? "", title: item["title"] ?? "",
                    detail: item["detail"] ?? ""))
            }
        }

        let continueButton = UIButton(type: .system)
        continueButton.setTitle("Continue", for: .normal)
        continueButton.titleLabel?.font =
            UIFont.preferredFont(forTextStyle: .headline)
        continueButton.backgroundColor = UIColor.clear
        continueButton.setTitleColor(UIColor.white, for: .normal)
        continueButton.translatesAutoresizingMaskIntoConstraints = false
        continueButton.heightAnchor
            .constraint(equalToConstant: 56).isActive = true
        continueButton.addTarget(
            self, action: #selector(dismissWhatsNew),
            for: .touchUpInside)
        let continueGlass = glassCard(
            tint: getAccentColor().withAlphaComponent(0.65),
            cornerRadius: 28)
        continueGlass.isUserInteractionEnabled = false
        view.addSubview(continueGlass)
        view.addSubview(continueButton)
        NSLayoutConstraint.activate([
            continueGlass.leadingAnchor.constraint(
                equalTo: continueButton.leadingAnchor),
            continueGlass.trailingAnchor.constraint(
                equalTo: continueButton.trailingAnchor),
            continueGlass.topAnchor.constraint(
                equalTo: continueButton.topAnchor),
            continueGlass.bottomAnchor.constraint(
                equalTo: continueButton.bottomAnchor),
        ])

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: safe.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            scrollView.trailingAnchor.constraint(
                equalTo: safe.trailingAnchor),
            scrollView.bottomAnchor.constraint(
                equalTo: continueButton.topAnchor, constant: -16),
            stack.topAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.topAnchor,
                constant: 24),
            stack.bottomAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.bottomAnchor,
                constant: -24),
            stack.leadingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.leadingAnchor,
                constant: 24),
            stack.trailingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.trailingAnchor,
                constant: -24),
            stack.widthAnchor.constraint(
                equalTo: scrollView.frameLayoutGuide.widthAnchor,
                constant: -48),
            continueButton.leadingAnchor.constraint(
                equalTo: safe.leadingAnchor, constant: 24),
            continueButton.trailingAnchor.constraint(
                equalTo: safe.trailingAnchor, constant: -24),
            continueButton.bottomAnchor.constraint(
                equalTo: safe.bottomAnchor, constant: -16),
        ])
    }

    @objc private func dismissWhatsNew() {
        // Mark this version as seen so the splash shows only once per version.
        setPrefObject("general.whats_new_seen_version", version)
        dismiss(animated: true, completion: nil)
    }
}

private func whatsNewCurrentVersion() -> String {
    return Bundle.main.infoDictionary?["CFBundleShortVersionString"]
        as? String ?? ""
}

// What's New splash (shown once per version; reopenable from Settings)
public func presentWhatsNew(_ presenter: UIViewController?) {
    let version = whatsNewCurrentVersion()
    guard let presenter, whatsNewContent()[version] != nil else { return }
    let vc = WhatsNewViewController()
    vc.version = version
    vc.modalPresentationStyle = .formSheet
    presenter.present(vc, animated: true, completion: nil)
}

private var whatsNewCheckedThisLaunch = false

public func presentWhatsNewIfNeeded(_ presenter: UIViewController?) {
    if whatsNewCheckedThisLaunch || presenter == nil
        || presenter?.presentedViewController != nil { return }
    let version = whatsNewCurrentVersion()
    if whatsNewContent()[version] == nil { return }
    // Fresh installs have no seen version, so they get the same splash once
    // as a welcome; updaters see it once for the new version.
    if (getPrefObject("general.whats_new_seen_version") as? String)
        == version { return }
    whatsNewCheckedThisLaunch = true
    presentWhatsNew(presenter)
}

// C entry points: @_cdecl functions cannot be called from Swift in the
// same file (wrong linkage), so the implementations above stay plain
// Swift and these wrappers export the C symbols.

// @_cdecl signatures must be C-representable, so Objective-C objects
// cross as Unmanaged<T> (identical pointer ABI). Parameters keep the
// original ARC convention: borrowed (+0), taken unretained. Returns
// keep the original +0 convention too: the retained reference is
// autoreleased, exactly as the ARC originals returned it, so callers
// must not release it (and it stays alive until the pool drains).
@_silgen_name("objc_autorelease")
private func amObjcAutorelease(_ value: UnsafeMutableRawPointer?)
    -> UnsafeMutableRawPointer?

private func amAutoreleased<T: AnyObject>(_ object: T?) -> Unmanaged<T>? {
    guard let object else { return nil }
    let ptr = Unmanaged.passRetained(object).toOpaque()
    _ = amObjcAutorelease(ptr)
    return Unmanaged<T>.fromOpaque(ptr)
}

private func amAutoreleasedNonNil<T: AnyObject>(_ object: T)
    -> Unmanaged<T> {
    let ptr = Unmanaged.passRetained(object).toOpaque()
    _ = amObjcAutorelease(ptr)
    return Unmanaged<T>.fromOpaque(ptr)
}

@_cdecl("loadPreferences")
public func loadPreferencesC(_ reset: Bool) {
    loadPreferences(reset)
}

@_cdecl("toggleIsolatedPref")
public func toggleIsolatedPrefC(_ forceEnable: Bool) {
    toggleIsolatedPref(forceEnable)
}

@_cdecl("getPrefObject")
public func getPrefObjectC(_ key: Unmanaged<NSString>)
    -> Unmanaged<AnyObject>? {
    return amAutoreleased(
        getPrefObject(key.takeUnretainedValue() as String) as AnyObject?)
}

@_cdecl("getPrefBool")
public func getPrefBoolC(_ key: Unmanaged<NSString>) -> Bool {
    return getPrefBool(key.takeUnretainedValue() as String)
}

@_cdecl("getPrefFloat")
public func getPrefFloatC(_ key: Unmanaged<NSString>) -> Float {
    return getPrefFloat(key.takeUnretainedValue() as String)
}

@_cdecl("getPrefInt")
public func getPrefIntC(_ key: Unmanaged<NSString>) -> Int {
    return getPrefInt(key.takeUnretainedValue() as String)
}

@_cdecl("setPrefObject")
public func setPrefObjectC(_ key: Unmanaged<NSString>,
                           _ value: Unmanaged<AnyObject>?) {
    setPrefObject(key.takeUnretainedValue() as String,
                  value?.takeUnretainedValue())
}

@_cdecl("setPrefBool")
public func setPrefBoolC(_ key: Unmanaged<NSString>, _ value: Bool) {
    setPrefBool(key.takeUnretainedValue() as String, value)
}

@_cdecl("setPrefFloat")
public func setPrefFloatC(_ key: Unmanaged<NSString>, _ value: Float) {
    setPrefFloat(key.takeUnretainedValue() as String, value)
}

@_cdecl("setPrefInt")
public func setPrefIntC(_ key: Unmanaged<NSString>, _ value: Int) {
    setPrefInt(key.takeUnretainedValue() as String, value)
}

@_cdecl("resetWarnings")
public func resetWarningsC() {
    resetWarnings()
}

@_cdecl("getSafeArea")
public func getSafeAreaC(_ screenBounds: CGRect) -> CGRect {
    return getSafeArea(screenBounds)
}

@_cdecl("setSafeArea")
public func setSafeAreaC(_ screenSize: CGSize, _ frame: CGRect) {
    setSafeArea(screenSize, frame)
}

@_cdecl("getDefaultSafeArea")
public func getDefaultSafeAreaC() -> UIEdgeInsets {
    return getDefaultSafeArea()
}

@_cdecl("getSelectedJavaHome")
public func getSelectedJavaHomeC(_ defaultJRETag: Unmanaged<NSString>,
                                _ minVersion: Int32)
    -> Unmanaged<NSString>? {
    return amAutoreleased(getSelectedJavaHome(
        defaultJRETag.takeUnretainedValue() as String,
        minVersion) as NSString?)
}

@_cdecl("getRendererKeys")
public func getRendererKeysC(_ containsDefault: Bool)
    -> Unmanaged<NSMutableArray> {
    return amAutoreleasedNonNil(getRendererKeys(containsDefault))
}

@_cdecl("getRendererNames")
public func getRendererNamesC(_ containsDefault: Bool)
    -> Unmanaged<NSMutableArray> {
    return amAutoreleasedNonNil(getRendererNames(containsDefault))
}

@_cdecl("getCustomAccentColor")
public func getCustomAccentColorC() -> Unmanaged<UIColor>? {
    return amAutoreleased(getCustomAccentColor())
}

@_cdecl("isChristmasThemeEnabled")
public func isChristmasThemeEnabledC() -> Bool {
    return isChristmasThemeEnabled()
}

@_cdecl("getThemePack")
public func getThemePackC() -> Unmanaged<NSString> {
    return amAutoreleasedNonNil(getThemePack() as NSString)
}

@_cdecl("getThemeGradientColors")
public func getThemeGradientColorsC(_ darkAppearance: Bool)
    -> Unmanaged<NSArray>? {
    return amAutoreleased(getThemeGradientColors(darkAppearance) as NSArray?)
}

@_cdecl("applyThemePack")
public func applyThemePackC(_ pack: Unmanaged<NSString>?) {
    applyThemePack(pack.map { $0.takeUnretainedValue() as String })
}

@_cdecl("getAccentColor")
public func getAccentColorC() -> Unmanaged<UIColor> {
    return amAutoreleasedNonNil(getAccentColor())
}

@_cdecl("getAppearanceSetting")
public func getAppearanceSettingC() -> Unmanaged<NSString> {
    return amAutoreleasedNonNil(getAppearanceSetting() as NSString)
}

@_cdecl("isAnimatedBackgroundEnabled")
public func isAnimatedBackgroundEnabledC() -> Bool {
    return isAnimatedBackgroundEnabled()
}

@_cdecl("isBackgroundBlurEnabled")
public func isBackgroundBlurEnabledC() -> Bool {
    return isBackgroundBlurEnabled()
}

@_cdecl("isTintedGlassEnabled")
public func isTintedGlassEnabledC() -> Bool {
    return isTintedGlassEnabled()
}

@_cdecl("isBatterySaverEnabled")
public func isBatterySaverEnabledC() -> Bool {
    return isBatterySaverEnabled()
}

@_cdecl("isBatterySaverActive")
public func isBatterySaverActiveC() -> Bool {
    return isBatterySaverActive()
}

@_cdecl("getGlassTintColor")
public func getGlassTintColorC(_ alpha: CGFloat) -> Unmanaged<UIColor>? {
    return amAutoreleased(getGlassTintColor(alpha))
}

@_cdecl("getPlayGlassTintColor")
public func getPlayGlassTintColorC() -> Unmanaged<UIColor> {
    return amAutoreleasedNonNil(getPlayGlassTintColor())
}

@_cdecl("hasThemedBackground")
public func hasThemedBackgroundC() -> Bool {
    return hasThemedBackground()
}

@_cdecl("getCustomBackgroundPath")
public func getCustomBackgroundPathC() -> Unmanaged<NSString>? {
    guard let path = getCustomBackgroundPath() else { return nil }
    return amAutoreleased(path as NSString)
}

@_cdecl("hasCustomBackground")
public func hasCustomBackgroundC() -> Bool {
    return hasCustomBackground()
}

@_cdecl("getCustomBackgroundImage")
public func getCustomBackgroundImageC() -> Unmanaged<UIImage>? {
    return amAutoreleased(getCustomBackgroundImage())
}

@_cdecl("applyCustomTheme")
public func applyCustomThemeC() {
    applyCustomTheme()
}

@_cdecl("applyCustomBackgroundToViewTree")
public func applyCustomBackgroundToViewTreeC(_ root: Unmanaged<UIView>?) {
    applyCustomBackgroundToViewTree(root?.takeUnretainedValue())
}

@_cdecl("showIntroAnimationIfNeeded")
public func showIntroAnimationIfNeededC(
    _ hostView: Unmanaged<UIView>?,
    _ completion: (@convention(block) () -> Void)?) {
    showIntroAnimationIfNeeded(hostView?.takeUnretainedValue(), completion)
}

@_cdecl("playUITapSound")
public func playUITapSoundC() {
    playUITapSound()
}

@_cdecl("playUISuccessSound")
public func playUISuccessSoundC() {
    playUISuccessSound()
}

@_cdecl("playUIErrorSound")
public func playUIErrorSoundC() {
    playUIErrorSound()
}

@_cdecl("playUISelectionHaptic")
public func playUISelectionHapticC() {
    playUISelectionHaptic()
}

@_cdecl("playUIPlayHaptic")
public func playUIPlayHapticC() {
    playUIPlayHaptic()
}

@_cdecl("playUISuccessHaptic")
public func playUISuccessHapticC() {
    playUISuccessHaptic()
}

@_cdecl("playUIErrorHaptic")
public func playUIErrorHapticC() {
    playUIErrorHaptic()
}

@_cdecl("bundledWallpapers")
public func bundledWallpapersC() -> Unmanaged<NSMutableArray> {
    return amAutoreleasedNonNil(bundledWallpapers())
}

@_cdecl("getBundledWallpaperID")
public func getBundledWallpaperIDC() -> Unmanaged<NSString> {
    return amAutoreleasedNonNil(getBundledWallpaperID() as NSString)
}

@_cdecl("bundledWallpaperImage")
public func bundledWallpaperImageC(_ wallpaperID: Unmanaged<NSString>,
                                  _ size: CGSize) -> Unmanaged<UIImage>? {
    return amAutoreleased(bundledWallpaperImage(
        wallpaperID.takeUnretainedValue() as String, size))
}

@_cdecl("applyBundledWallpaper")
public func applyBundledWallpaperC(_ wallpaperID: Unmanaged<NSString>)
    -> Bool {
    return applyBundledWallpaper(wallpaperID.takeUnretainedValue() as String)
}

@_cdecl("clearCustomBackground")
public func clearCustomBackgroundC() {
    clearCustomBackground()
}

@_cdecl("dismissLatestReleaseNews")
public func dismissLatestReleaseNewsC(_ tag: Unmanaged<NSString>) {
    dismissLatestReleaseNews(tag.takeUnretainedValue() as String)
}

@_cdecl("fetchLatestReleaseNews")
public func fetchLatestReleaseNewsC(
    _ completion: (@convention(block) (Unmanaged<NSDictionary>) -> Void)?) {
    guard let completion else { return }
    let adapter: @convention(block) (NSDictionary) -> Void = { dict in
        // +0 argument, kept alive for the call by `dict`, as in the
        // original block signature.
        completion(Unmanaged.passUnretained(dict))
    }
    fetchLatestReleaseNews(adapter)
}

@_cdecl("presentWhatsNew")
public func presentWhatsNewC(_ presenter: Unmanaged<UIViewController>?) {
    presentWhatsNew(presenter?.takeUnretainedValue())
}

@_cdecl("presentWhatsNewIfNeeded")
public func presentWhatsNewIfNeededC(
    _ presenter: Unmanaged<UIViewController>?) {
    presentWhatsNewIfNeeded(presenter?.takeUnretainedValue())
}
