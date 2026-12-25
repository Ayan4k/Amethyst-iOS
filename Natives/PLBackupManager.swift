//
//  PLBackupManager.swift
//  Amethyst-iOS
//
//  Swift conversion of PLBackupManager.h/.m. Same behaviour, strings
//  and constants; the Objective-C class name and selectors are
//  preserved via @objc. The original +load (world-backup reminder
//  registration) cannot be expressed in Swift, so
//  registerWorldBackupReminder() is called from a +load in
//  SwiftInterop.m.
//
//  Bridging header is assumed to expose ios_uikit_bridge.h
//  (showDialog), installer/modpack/InstalledModsManager.h and utils.h
//  (localize, saveJSONToFile).
//

import Foundation
import UIKit
import UniformTypeIdentifiers

// One JSON file per export. The format marker inside the file (not the file
// name) decides what an import does, so renaming a file cannot turn a shared
// profile into a full restore or the other way round.
private let PLBackupFormat = "amethyst-backup"
private let PLProfileFormat = "amethyst-profile"
private let PLBackupFormatVersion = 1
// Settings + profiles are small; anything bigger is not one of our files
// (a custom profile icon data URI is the largest legitimate value).
private let PLBackupMaxImportBytes: UInt64 = 10 * 1024 * 1024
private let PLBackupMaxStringLength = 2 * 1024 * 1024

private let PLWorldReminderLastShownKey = "amethyst.worldBackup.lastReminder"
private let PLWorldReminderLastBackupKey = "amethyst.worldBackup.lastBackup"
private let PLWorldReminderInterval: TimeInterval = 7 * 24 * 60 * 60
private let PLWorldReminderSnooze: TimeInterval = 3 * 24 * 60 * 60
private let PLWorldReminderRecentPlay: TimeInterval = 14 * 24 * 60 * 60

private func PLString(_ value: Any?) -> String? {
    return value as? String
}

private func PLBackupError(_ message: String?) -> NSError {
    return NSError(domain: "PLBackupManager", code: 1,
                   userInfo: [NSLocalizedDescriptionKey: message ?? ""])
}

private func PLAMEHome() -> String? {
    return getenv("AME_HOME").map { String(cString: $0) }
}

private func PLGameDir() -> String? {
    return getenv("GAME_DIR").map { String(cString: $0) }
}

private func PLGlobalPreferencesPath() -> String? {
    return PLAMEHome().map {
        ($0 as NSString)
            .appendingPathComponent("launcher_preferences_v2.plist")
    }
}

private func PLInstancePreferencesPath() -> String? {
    return PLGameDir().map {
        ($0 as NSString)
            .appendingPathComponent("launcher_preferences.plist")
    }
}

private func PLProfilesPath() -> String? {
    return PLProfiles.current.profilePath
        ?? PLGameDir().map {
            ($0 as NSString)
                .appendingPathComponent("launcher_profiles.json")
        }
}

private func PLDateStamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd-HHmm"
    return formatter.string(from: date)
}

private func PLISODate(_ date: Date) -> String {
    return ISO8601DateFormatter().string(from: date)
}

// A profile's game folder: GAME_DIR/<gameDir>, "." (or empty) is GAME_DIR
// itself. Imported gameDir values are sanitised before they ever reach here.
private func PLProfileGamePath(_ profile: NSDictionary?) -> String {
    let root = (PLProfilesPath() as NSString?)?.deletingLastPathComponent
        ?? ""
    var gameDir = PLString(profile?.object(forKey: "gameDir"))
    if gameDir?.isEmpty ?? true { gameDir = "." }
    return ((root as NSString).appendingPathComponent(gameDir!)
        as NSString).standardizingPath
}

private func PLTopViewController() -> UIViewController? {
    var window: UIWindow?
    for scene in UIApplication.shared.connectedScenes {
        guard let scene = scene as? UIWindowScene else { continue }
        for candidate in scene.windows {
            if candidate.isKeyWindow { window = candidate; break }
            if window == nil { window = candidate }
        }
        if window?.isKeyWindow ?? false { break }
    }
    var top = window?.rootViewController
    while let presented = top?.presentedViewController {
        top = presented
    }
    return top
}

private func PLPresentShareSheet(_ presenter: UIViewController,
                                 _ file: URL, _ sourceView: UIView?) {
    let share = UIActivityViewController(
        activityItems: [file], applicationActivities: nil)
    share.popoverPresentationController?.sourceView =
        sourceView ?? presenter.view
    share.popoverPresentationController?.sourceRect =
        sourceView?.bounds
        ?? CGRect(x: presenter.view.bounds.midX,
                  y: presenter.view.bounds.midY, width: 1, height: 1)
    presenter.present(share, animated: true, completion: nil)
}

private func PLShowError(_ error: NSError?) {
    showDialog(localize("Error", nil),
               error?.localizedDescription
                   ?? localize("backup.error.generic", nil))
}

// MARK: - JSON-safe conversion and validation

// Preferences live in a plist, which can hold NSData/NSDate. Convert those
// to tagged dictionaries so the backup stays plain JSON, and convert back
// on restore. Anything else unrecognised is dropped, never guessed at.
private func PLJSONSafeValue(_ value: Any?, _ depth: Int) -> Any? {
    if depth > 8 { return nil }
    if value is NSString || value is NSNumber {
        return value
    }
    if let data = value as? Data {
        return NSDictionary(dictionary: [
            "__amethyst_data": data.base64EncodedString(options: []),
        ])
    }
    if let date = value as? Date {
        return NSDictionary(dictionary: [
            "__amethyst_date": PLISODate(date),
        ])
    }
    if let array = value as? NSArray {
        let result = NSMutableArray(capacity: array.count)
        for item in array {
            if let converted = PLJSONSafeValue(item, depth + 1) {
                result.add(converted)
            }
        }
        return result
    }
    if let dictionary = value as? NSDictionary {
        let result = NSMutableDictionary(capacity: dictionary.count)
        for key in dictionary.allKeys {
            guard let key = key as? NSString else { continue }
            if let converted = PLJSONSafeValue(
                dictionary.object(forKey: key), depth + 1) {
                result.setObject(converted, forKey: key)
            }
        }
        return result
    }
    return nil
}

private func PLPlistValue(_ value: Any?, _ depth: Int) -> Any? {
    if depth > 8 { return nil }
    if let string = value as? NSString {
        return string.length <= PLBackupMaxStringLength ? string : nil
    }
    if value is NSNumber { return value }
    if let array = value as? NSArray {
        if array.count > 10000 { return nil }
        let result = NSMutableArray(capacity: array.count)
        for item in array {
            guard let converted = PLPlistValue(item, depth + 1)
            else { return nil }
            result.add(converted)
        }
        return result
    }
    if let dictionary = value as? NSDictionary {
        if dictionary.count > 10000 { return nil }
        if let data = PLString(
            dictionary.object(forKey: "__amethyst_data")) {
            return Data(base64Encoded: data,
                        options: .ignoreUnknownCharacters)
        }
        if let date = PLString(
            dictionary.object(forKey: "__amethyst_date")) {
            return ISO8601DateFormatter().date(from: date)
        }
        let result = NSMutableDictionary(capacity: dictionary.count)
        for key in dictionary.allKeys {
            guard let key = key as? NSString, key.length <= 256
            else { return nil }
            guard let converted = PLPlistValue(
                dictionary.object(forKey: key), depth + 1)
            else { return nil }
            result.setObject(converted, forKey: key)
        }
        return result
    }
    return nil
}

// gameDir comes from the imported file, so it must never escape the game
// folder: relative paths only, no ".." or empty components, no backslashes.
private func PLIsSafeRelativePath(_ path: String) -> Bool {
    if path.isEmpty || path.count > 512 { return false }
    if path.hasPrefix("/") || path.contains("\\")
        || path.contains("\0") { return false }
    for component in path.components(separatedBy: "/") {
        if component == ".." || component.isEmpty { return false }
    }
    return true
}

// Returns a cleaned copy of one profile, or nil when it is not usable.
// Every value in launcher_profiles.json is a string; anything else is
// dropped rather than trusted, and playtime is personal, so it never
// travels in a shared profile.
private func PLSanitisedProfile(_ value: Any?,
                                _ keepPlaytime: Bool)
    -> NSMutableDictionary? {
    guard let value = value as? NSDictionary else { return nil }
    let profile = NSMutableDictionary()
    for key in value.allKeys {
        guard let key = key as? String, key.count <= 128 else { continue }
        guard let string = PLString(value.object(forKey: key)),
              string.count <= PLBackupMaxStringLength else { continue }
        if !keepPlaytime && (key == "playtimeSeconds"
                             || key == "playtimeEnabled") { continue }
        profile.setObject(string, forKey: key as NSString)
    }
    if PLString(profile.object(forKey: "name"))?.isEmpty ?? true {
        return nil
    }
    let gameDir = PLString(profile.object(forKey: "gameDir"))
    if let gameDir, !gameDir.isEmpty, gameDir != ".",
       !PLIsSafeRelativePath(gameDir) {
        profile.setObject(".", forKey: "gameDir" as NSString)
    }
    return profile
}

// Validates a whole launcher_profiles.json dictionary. Returns a cleaned,
// mutable copy, or nil with an error. Nothing is written by this function.
private func PLValidatedProfiles(_ value: Any?,
                                 _ error: inout NSError?)
    -> NSMutableDictionary? {
    let root = value as? NSDictionary
    let profiles = root?.object(forKey: "profiles") as? NSDictionary
    if (profiles?.count ?? 0) == 0 || (profiles?.count ?? 0) > 500 {
        error = PLBackupError(localize("backup.error.no_profiles", nil))
        return nil
    }
    let cleaned = NSMutableDictionary()
    for key in profiles!.allKeys {
        guard let name = PLString(key),
              !name.isEmpty, name.count <= 128 else { continue }
        guard let profile = PLSanitisedProfile(
            profiles!.object(forKey: key), true) else { continue }
        profile.setObject(name, forKey: "name" as NSString)
        cleaned.setObject(profile, forKey: name as NSString)
    }
    if cleaned.count == 0 {
        error = PLBackupError(localize("backup.error.no_profiles", nil))
        return nil
    }
    let result = NSMutableDictionary()
    result.setObject(cleaned, forKey: "profiles" as NSString)
    let selected = PLString(root?.object(forKey: "selectedProfile"))
    let fallback = ((cleaned.allKeys as? [String]) ?? [])
        .sorted { ($0 as NSString).localizedStandardCompare($1)
            == .orderedAscending }.first
    result.setObject(
        (selected.flatMap { cleaned.object(forKey: $0) } != nil
            ? selected : fallback) ?? "",
        forKey: "selectedProfile" as NSString)
    if let savedOrder = root?.object(forKey: "profileOrder") as? NSArray {
        let order = NSMutableArray()
        for name in savedOrder {
            if let name = name as? String,
               cleaned.object(forKey: name) != nil,
               !order.contains(name) {
                order.add(name)
            }
        }
        if order.count > 0 {
            result.setObject(order, forKey: "profileOrder" as NSString)
        }
    }
    return result
}

// Validates a preferences dictionary (section -> key -> value). Returns a
// plist-ready mutable copy, or nil with an error.
private func PLValidatedPreferences(_ value: Any?,
                                    _ error: inout NSError?)
    -> NSMutableDictionary? {
    guard let value = value as? NSDictionary, value.count <= 64 else {
        error = PLBackupError(
            localize("backup.error.bad_preferences", nil))
        return nil
    }
    let result = NSMutableDictionary()
    for section in value.allKeys {
        guard let section = section as? String,
              value.object(forKey: section) is NSDictionary else {
            error = PLBackupError(
                localize("backup.error.bad_preferences", nil))
            return nil
        }
        let converted = PLPlistValue(value.object(forKey: section), 0)
        guard let converted = converted as? NSMutableDictionary else {
            error = PLBackupError(
                localize("backup.error.bad_preferences", nil))
            return nil
        }
        result.setObject(converted, forKey: section as NSString)
    }
    // Account selection and the cached latest-version lookup belong to this
    // device/install, not to a backup. The CurseForge API key is in the
    // Keychain and is never part of a backup at all.
    (result.object(forKey: "internal") as? NSMutableDictionary)?
        .removeObject(forKey: "selected_account")
    (result.object(forKey: "internal") as? NSMutableDictionary)?
        .removeObject(forKey: "latest_version")
    return result
}

// MARK: - Export

private func PLWriteExportFile(_ payload: NSDictionary,
                               _ fileName: String,
                               _ error: inout NSError?) -> URL? {
    let data: Data
    do {
        data = try JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys])
    } catch let serializationError as NSError {
        error = serializationError
        return nil
    }
    let directory = (NSTemporaryDirectory() as NSString)
        .appendingPathComponent("AmethystExports")
    do {
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true,
            attributes: nil)
    } catch let directoryError as NSError {
        error = directoryError
        return nil
    }
    let path = (directory as NSString).appendingPathComponent(fileName)
    do {
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    } catch let writeError as NSError {
        error = writeError
        return nil
    }
    return URL(fileURLWithPath: path)
}

private func PLExportHeader(_ format: String) -> NSMutableDictionary {
    return NSMutableDictionary(dictionary: [
        "format": format,
        "formatVersion": NSNumber(value: PLBackupFormatVersion),
        "exportedAt": PLISODate(Date()),
        "appVersion": Bundle.main
            .infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
    ])
}

private func PLLoaderForVersionID(_ versionID: String?) -> String {
    let lower = versionID?.lowercased() ?? ""
    if lower.contains("fabric") { return "fabric" }
    if lower.contains("quilt") { return "quilt" }
    if lower.contains("neoforge") { return "neoforge" }
    if lower.contains("forge") { return "forge" }
    if lower.contains("liteloader") { return "liteloader" }
    return "vanilla"
}

// Best-effort Minecraft version from a version id such as
// "fabric-loader-0.16.9-1.21.1" or "1.12.2-forge-14.23.5.2860". The full
// lastVersionId is exported as well, so nothing depends on this guess.
private func PLGameVersionForVersionID(_ versionID: String?) -> String {
    guard let versionID,
          let regex = try? NSRegularExpression(
            pattern: "\\b(\\d+\\.\\d+(?:\\.\\d+)?)\\b") else {
        return ""
    }
    let matches = regex.matches(
        in: versionID,
        range: NSRange(location: 0, length: (versionID as NSString).length))
    // Loader ids put the game version last; Forge ids put it first.
    let loader = PLLoaderForVersionID(versionID)
    let loaderFirst = loader == "fabric" || loader == "quilt"
    let match = loaderFirst ? matches.last : matches.first
    guard let match else { return "" }
    return (versionID as NSString).substring(with: match.range(at: 1))
}

// Mod list for a profile, from the installed-mods index (no network: a mod
// the launcher cannot identify is still listed by file name).
private func PLModListForProfile(_ profile: NSDictionary?)
    -> [NSDictionary] {
    let modsDirectory = (PLProfileGamePath(profile) as NSString)
        .appendingPathComponent("mods")
    let entries: [NSDictionary]
    do {
        entries = try InstalledModsManager.entries(
            inDirectory: modsDirectory, identify: false)
            as? [NSDictionary] ?? []
    } catch {
        NSLog("[Backup] Could not list mods in %@: %@",
              modsDirectory, error as NSError)
        return []
    }
    var mods: [NSDictionary] = []
    mods.reserveCapacity(entries.count)
    for entry in entries {
        let version = entry.object(forKey: "version") as? NSDictionary
            ?? NSDictionary()
        let project = entry.object(forKey: "project") as? NSDictionary
            ?? NSDictionary()
        let mod = NSMutableDictionary()
        mod.setObject(PLString(entry.object(forKey: "filename")) ?? "",
                      forKey: "filename" as NSString)
        mod.setObject(NSNumber(value:
            (entry.object(forKey: "enabled") as? NSNumber)?.boolValue
                ?? false),
                      forKey: "enabled" as NSString)
        mod.setObject(PLString(entry.object(forKey: "provider")) ?? "",
                      forKey: "source" as NSString)
        mod.setObject(PLString(project.object(forKey: "title"))
                        ?? (mod.object(forKey: "filename") as? String ?? ""),
                      forKey: "name" as NSString)
        mod.setObject(PLString(version.object(forKey: "project_id"))
                        ?? PLString(project.object(forKey: "id")) ?? "",
                      forKey: "projectId" as NSString)
        mod.setObject(PLString(version.object(forKey: "id")) ?? "",
                      forKey: "versionId" as NSString)
        mod.setObject(PLString(version.object(forKey: "version_number"))
                        ?? PLString(version.object(forKey: "name")) ?? "",
                      forKey: "version" as NSString)
        mods.append(mod)
    }
    return mods
}

// Backup / restore / share-profile / world-backup reminders.
//
// Export files are plain JSON with an explicit "format" marker:
//   "amethyst-backup"  - settings preferences + launcher_profiles.json
//                        (profiles and their metadata). Worlds, mods and
//                        other game files are NOT included.
//   "amethyst-profile" - one profile's settings plus its mod list
//                        (names/versions/sources). Mod files themselves
//                        are NOT included and are not auto-downloaded on
//                        import; the list is saved for manual install.
//
// Imports are validated defensively before anything is written, always ask
// for confirmation before overwriting, and keep a dated copy of the current
// settings/profiles so a failed restore can be rolled back.
@objc(PLBackupManager)
final class PLBackupManager: NSObject, UIDocumentPickerDelegate {

    private weak var importPresenter: UIViewController?
    private var importCompletion: (() -> Void)?
    private var worldBackupCancelled = false

    @objc class var shared: PLBackupManager {
        return sharedInstance
    }

    private static let sharedInstance = PLBackupManager()

    // Settings rows.
    @objc class func exportBackup(from presenter: UIViewController,
                                  sourceView: UIView?) {
        var error: NSError?
        let globalPreferences = PLGlobalPreferencesPath().flatMap {
            NSDictionary(contentsOfFile: $0)
        }
        guard let globalPreferences else {
            PLShowError(PLBackupError(
                localize("backup.error.no_preferences", nil)))
            return
        }
        guard let profiles = PLValidatedProfiles(
            PLProfiles.current.profileDict, &error) else {
            PLShowError(error)
            return
        }

        let preferences = NSMutableDictionary()
        if let global = PLJSONSafeValue(globalPreferences, 0) {
            preferences.setObject(global, forKey: "global" as NSString)
        }
        if let instancePath = PLInstancePreferencesPath(),
           let instancePreferences = NSDictionary(
            contentsOfFile: instancePath),
           let instance = PLJSONSafeValue(instancePreferences, 0) {
            preferences.setObject(instance, forKey: "instance" as NSString)
        }
        // Same exclusions as on restore, applied at export time too so the file
        // itself never carries them.
        let globalInternal = (preferences.object(forKey: "global")
            as? NSDictionary)?.object(forKey: "internal")
            as? NSMutableDictionary
        globalInternal?.removeObject(forKey: "selected_account")
        globalInternal?.removeObject(forKey: "latest_version")

        let metadata = NSMutableArray()
        let profileDicts = profiles.object(forKey: "profiles")
            as? NSDictionary
        for case let name as String in profileDicts?.allKeys ?? [] {
            let profile = profileDicts?.object(forKey: name)
                as? NSDictionary
            metadata.add(NSDictionary(dictionary: [
                "name": name,
                "lastVersionId": PLString(
                    profile?.object(forKey: "lastVersionId")) ?? "",
                "gameVersion": PLGameVersionForVersionID(
                    profile?.object(forKey: "lastVersionId") as? String),
                "loader": PLLoaderForVersionID(
                    profile?.object(forKey: "lastVersionId") as? String),
                "gameDir": PLString(profile?.object(forKey: "gameDir"))
                    ?? ".",
            ]))
        }

        let payload = PLExportHeader(PLBackupFormat)
        payload.setObject(
            "Settings and profiles only. Worlds, mods, resource packs, "
                + "shader packs and game files are not included.",
            forKey: "scope" as NSString)
        payload.setObject(preferences, forKey: "preferences" as NSString)
        payload.setObject(profiles, forKey: "profiles" as NSString)
        payload.setObject(metadata, forKey: "profileMetadata" as NSString)

        let fileName = "AmethystBackup-\(PLDateStamp(Date())).json"
        guard let file = PLWriteExportFile(payload, fileName, &error)
        else {
            PLShowError(error)
            return
        }
        NSLog("[Backup] Exported settings + %lu profiles to %@",
              metadata.count, fileName)
        PLPresentShareSheet(presenter, file, sourceView)
    }

    // Profile actions (swipe a profile in the Profiles list to share it).
    @objc class func shareProfile(named name: String,
                                  from presenter: UIViewController,
                                  sourceView: UIView?) {
        let stored = PLProfiles.current.profiles?
            .object(forKey: name) as? NSDictionary
        guard let profile = PLSanitisedProfile(stored, false) else {
            PLShowError(PLBackupError(
                localize("backup.error.no_profiles", nil)))
            return
        }
        profile.setObject(name, forKey: "name" as NSString)
        let versionID = PLString(profile.object(forKey: "lastVersionId"))
            ?? ""

        // Listing mods hashes every jar; keep it off the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            let mods = PLModListForProfile(stored)
            let payload = PLExportHeader(PLProfileFormat)
            payload.setObject(
                "One profile's settings and mod list only. Mod files, "
                    + "worlds and game files are not included, and mods are "
                    + "not downloaded automatically on import.",
                forKey: "scope" as NSString)
            payload.setObject(profile, forKey: "profile" as NSString)
            payload.setObject(PLGameVersionForVersionID(versionID),
                              forKey: "gameVersion" as NSString)
            payload.setObject(PLLoaderForVersionID(versionID),
                              forKey: "loader" as NSString)
            payload.setObject(NSArray(array: mods),
                              forKey: "mods" as NSString)

            let safeName = name.components(
                separatedBy: CharacterSet(
                    charactersIn: "/\\:*?\"<>|"))
                .joined(separator: "-")
            let fileName = "\(safeName.isEmpty ? "profile" : safeName).amethystprofile.json"
            var error: NSError?
            let file = PLWriteExportFile(payload, fileName, &error)
            DispatchQueue.main.async {
                guard let file else {
                    PLShowError(error)
                    return
                }
                NSLog("[Backup] Shared profile %@ with %lu mods listed",
                      name, mods.count)
                PLPresentShareSheet(presenter, file, sourceView)
            }
        }
    }

    // MARK: - Import

    @objc class func `import`(from presenter: UIViewController,
                               completion: @escaping () -> Void) {
        let manager = PLBackupManager.shared
        manager.importPresenter = presenter
        manager.importCompletion = completion
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.json, .data], asCopy: true)
        picker.delegate = manager
        picker.allowsMultipleSelection = false
        presenter.present(picker, animated: true, completion: nil)
    }

    func documentPickerWasCancelled(
        _ controller: UIDocumentPickerViewController) {
        importCompletion = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        let presenter = importPresenter ?? PLTopViewController()
        let completion = importCompletion
        importCompletion = nil

        // Parse and validate on a worker queue; nothing is written until the
        // user confirms, and a bad file only ever produces an error message.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var error: NSError?
            let payload = validatedPayload(at: url, error: &error)
            DispatchQueue.main.async { [self] in
                guard let payload, let presenter else {
                    PLShowError(error)
                    completion?()
                    return
                }
                if (payload.object(forKey: "format") as? String)
                    == PLBackupFormat {
                    confirmRestoreBackup(payload, presenter: presenter,
                                         completion: completion)
                } else {
                    confirmImportProfile(payload, presenter: presenter,
                                         completion: completion)
                }
            }
        }
    }

    private func validatedPayload(at url: URL,
                                  error: inout NSError?)
        -> NSDictionary? {
        let size: NSNumber?
        do {
            size = try url.resourceValues(
                forKeys: [.fileSizeKey]).fileSize.map {
                    NSNumber(value: $0)
                }
        } catch let resourceError as NSError {
            error = resourceError
            return nil
        }
        if (size?.uint64Value ?? 0) > PLBackupMaxImportBytes {
            error = PLBackupError(localize("backup.error.too_large", nil))
            return nil
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let dataError as NSError {
            error = dataError
            return nil
        }
        let parsed: Any?
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch let parseError as NSError {
            error = parseError
            parsed = nil
        }
        guard let payload = parsed as? NSDictionary else {
            if error == nil {
                error = PLBackupError(
                    localize("backup.error.not_backup", nil))
            }
            return nil
        }
        let format = PLString(payload.object(forKey: "format"))
        if format != PLBackupFormat && format != PLProfileFormat {
            error = PLBackupError(localize("backup.error.not_backup", nil))
            return nil
        }
        let versionValue = payload.object(forKey: "formatVersion")
        let version = (versionValue as? NSNumber)?.intValue
            ?? (versionValue as? NSString)?.integerValue ?? 0
        if version < 1 || version > PLBackupFormatVersion {
            error = PLBackupError(
                localize("backup.error.newer_version", nil))
            return nil
        }
        return payload
    }

    // MARK: Restore a full backup

    private func confirmRestoreBackup(_ payload: NSDictionary,
                                      presenter: UIViewController,
                                      completion: (() -> Void)?) {
        var error: NSError?
        let preferences = payload.object(forKey: "preferences")
            as? NSDictionary
        let globalPreferences = PLValidatedPreferences(
            preferences?.object(forKey: "global"), &error)
        var profiles = globalPreferences != nil
            ? PLValidatedProfiles(payload.object(forKey: "profiles"),
                                  &error) : nil
        var instancePreferences: NSMutableDictionary?
        if profiles != nil,
           preferences?.object(forKey: "instance") != nil {
            instancePreferences = PLValidatedPreferences(
                preferences?.object(forKey: "instance"), &error)
            if instancePreferences == nil { profiles = nil }
        }
        guard let profiles, let globalPreferences else {
            PLShowError(error)
            completion?()
            return
        }

        let message = String(
            format: localize("backup.restore.confirm", nil),
            (profiles.object(forKey: "profiles") as? NSDictionary)?.count
                ?? 0,
            PLString(payload.object(forKey: "exportedAt")) ?? "?")
        let alert = UIAlertController(
            title: localize("backup.restore.title", nil),
            message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: localize("Cancel", nil), style: .cancel) { _ in
            completion?()
        })
        alert.addAction(UIAlertAction(
            title: localize("backup.restore.action", nil),
            style: .destructive) { [self] _ in
            var restoreError: NSError?
            let restored = restoreGlobalPreferences(
                globalPreferences,
                instancePreferences: instancePreferences,
                profiles: profiles, error: &restoreError)
            if restored {
                // Refresh everything that reads preferences/profiles so the
                // restored values are live without restarting the app.
                loadPreferences(false)
                toggleIsolatedPref(false)
                PLProfiles.updateCurrent()
                applyCustomTheme()
                showDialog(localize("backup.restore.done.title", nil),
                           localize("backup.restore.done", nil))
            } else {
                PLShowError(restoreError)
            }
            completion?()
        })
        presenter.present(alert, animated: true, completion: nil)
    }

    // Writes the restored files only after copying the current ones aside.
    // If any write fails, the copies are put back, so a restore is never
    // half-applied.
    private func restoreGlobalPreferences(
        _ globalPreferences: NSDictionary,
        instancePreferences: NSDictionary?,
        profiles: NSDictionary,
        error: inout NSError?) -> Bool {
        let fm = FileManager.default
        let stamp = PLDateStamp(Date())
        let safetyDirectory = ((PLAMEHome() ?? "") as NSString)
            .appendingPathComponent("BackupBeforeRestore")
        let safetyPath = (safetyDirectory as NSString)
            .appendingPathComponent(stamp)
        do {
            try fm.createDirectory(atPath: safetyPath,
                                   withIntermediateDirectories: true,
                                   attributes: nil)
        } catch let directoryError as NSError {
            error = directoryError
            return false
        }

        // (destination, safety copy) pairs for every file we may replace.
        var pairs: [[String]] = []
        func addPair(_ path: String?) {
            if let path {
                pairs.append([path, (safetyPath as NSString)
                    .appendingPathComponent(
                        (path as NSString).lastPathComponent)])
            }
        }
        addPair(PLGlobalPreferencesPath())
        if instancePreferences != nil {
            addPair(PLInstancePreferencesPath())
        }
        addPair(PLProfilesPath())

        for pair in pairs {
            if fm.fileExists(atPath: pair[0]) {
                do {
                    try fm.copyItem(atPath: pair[0], toPath: pair[1])
                } catch let copyError as NSError {
                    error = copyError
                    return false
                }
            }
        }
        NSLog("[Backup] Current settings/profiles copied to %@", safetyPath)

        var ok = PLGlobalPreferencesPath().map {
            globalPreferences.write(toFile: $0, atomically: true)
        } ?? false
        if ok, let instancePreferences {
            ok = PLInstancePreferencesPath().map {
                instancePreferences.write(toFile: $0, atomically: true)
            } ?? false
        }
        if ok {
            let profilesError = PLProfilesPath().flatMap {
                saveJSONToFile(profiles as? [AnyHashable: Any] ?? [:], $0)
            }
            ok = profilesError == nil
            if !ok { error = profilesError as NSError? }
        }
        if !ok {
            // Roll back from the safety copies.
            for pair in pairs {
                if fm.fileExists(atPath: pair[1]) {
                    try? fm.removeItem(atPath: pair[0])
                    try? fm.copyItem(atPath: pair[1], toPath: pair[0])
                }
            }
            if error == nil {
                error = PLBackupError(
                    localize("backup.error.restore_failed", nil))
            }
            NSLog("[Backup] Restore failed and was rolled back")
            return false
        }
        NSLog("[Backup] Restore finished; previous files kept in %@",
              safetyPath)
        return true
    }

    // MARK: Import a shared profile

    private func confirmImportProfile(_ payload: NSDictionary,
                                      presenter: UIViewController,
                                      completion: (() -> Void)?) {
        guard let profile = PLSanitisedProfile(
            payload.object(forKey: "profile"), false) else {
            PLShowError(PLBackupError(
                localize("backup.error.no_profiles", nil)))
            completion?()
            return
        }
        let rawMods = payload.object(forKey: "mods") as? NSArray ?? []
        var mods: [NSDictionary] = []
        for mod in rawMods {
            guard let mod = mod as? NSDictionary, mods.count < 1000
            else { continue }
            let cleaned = NSMutableDictionary()
            for key in ["filename", "name", "source",
                        "projectId", "versionId", "version"] {
                cleaned.setObject(PLString(mod.object(forKey: key)) ?? "",
                                  forKey: key as NSString)
            }
            cleaned.setObject(NSNumber(value:
                (mod.object(forKey: "enabled") as? NSNumber)?.boolValue
                    ?? false),
                              forKey: "enabled" as NSString)
            if !(cleaned.object(forKey: "filename") as? String ?? "")
                .isEmpty
                || !(cleaned.object(forKey: "name") as? String ?? "")
                .isEmpty {
                mods.append(cleaned)
            }
        }

        let name = profile.object(forKey: "name") as? String ?? ""
        let message = String(
            format: localize("backup.profile.confirm", nil),
            name,
            PLString(payload.object(forKey: "gameVersion")) ?? "?",
            PLString(payload.object(forKey: "loader")) ?? "?",
            mods.count)
        let alert = UIAlertController(
            title: localize("backup.profile.title", nil),
            message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: localize("Cancel", nil), style: .cancel) { _ in
            completion?()
        })
        alert.addAction(UIAlertAction(
            title: localize("backup.profile.action", nil),
            style: .default) { [self] _ in
            var importError: NSError?
            let created = createProfile(profile, mods: mods,
                                        error: &importError)
            if let created {
                PLProfiles.updateCurrent()
                showDialog(localize("backup.profile.done.title", nil),
                           String(format: localize(
                            "backup.profile.done", nil),
                                  created, mods.count))
            } else {
                PLShowError(importError)
            }
            completion?()
        })
        presenter.present(alert, animated: true, completion: nil)
    }

    // Creates a brand-new profile; an existing profile is never overwritten.
    // The new profile gets its own empty game folder (worlds/mods are not in
    // the file), and the mod list is saved there as a readable text file
    // because the existing installer installs one project at a time with
    // dependency resolution, so bulk auto-download is not offered.
    private func createProfile(_ profile: NSMutableDictionary,
                               mods: [NSDictionary],
                               error: inout NSError?) -> String? {
        let profiles = PLProfiles.current!
        let baseName = profile.object(forKey: "name") as? String ?? ""
        var name = baseName
        var suffix = 2
        while profiles.profiles?.object(forKey: name) != nil {
            name = "\(baseName) \(suffix)"
            suffix += 1
        }
        profile.setObject(name, forKey: "name" as NSString)

        let folder = name.components(
            separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: "-")
        var gameDir = folder.isEmpty ? "imported-profile" : folder
        let root = (PLProfilesPath() as NSString?)?
            .deletingLastPathComponent ?? ""
        suffix = 2
        while FileManager.default.fileExists(
            atPath: (root as NSString).appendingPathComponent(gameDir)) {
            gameDir = "\(folder)-\(suffix)"
            suffix += 1
        }
        profile.setObject(gameDir, forKey: "gameDir" as NSString)

        let gamePath = (root as NSString).appendingPathComponent(gameDir)
        do {
            try FileManager.default.createDirectory(
                atPath: (gamePath as NSString)
                    .appendingPathComponent("mods"),
                withIntermediateDirectories: true, attributes: nil)
        } catch let directoryError as NSError {
            error = directoryError
            return nil
        }

        var list = "Mods for profile \"\(name)\" "
            + "(\(PLString(profile.object(forKey: "lastVersionId")) ?? ""), "
            + "\(PLLoaderForVersionID(profile.object(forKey: "lastVersionId") as? String)))\n"
            + "These were listed in the shared profile file. They were not "
            + "downloaded automatically; install them from the Mods tab.\n\n"
        for mod in mods {
            let modName = mod.object(forKey: "name") as? String ?? ""
            let filename = mod.object(forKey: "filename") as? String ?? ""
            let version = mod.object(forKey: "version") as? String ?? ""
            let source = mod.object(forKey: "source") as? String ?? ""
            let enabled = (mod.object(forKey: "enabled") as? NSNumber)?
                .boolValue ?? false
            list += "- \(modName.isEmpty ? filename : modName)"
                + (version.isEmpty ? "" : " \(version)")
                + (source.isEmpty ? "" : " (\(source))")
                + (filename.isEmpty ? "" : " [\(filename)]")
                + (enabled ? "" : " (disabled)")
                + "\n"
        }
        try? list.write(
            toFile: (gamePath as NSString)
                .appendingPathComponent("shared-profile-mods.txt"),
            atomically: true, encoding: .utf8)

        profiles.profiles?.setObject(profile, forKey: name as NSString)
        profiles.save()
        NSLog("[Backup] Imported shared profile as %@ with %lu mods listed",
              name, mods.count)
        return name
    }

    // MARK: - World backup

    @objc class func backupWorldsNow(from presenter: UIViewController) {
        PLBackupManager.shared.backupWorlds(from: presenter)
    }

    @objc func backupWorlds(from presenter: UIViewController) {
        let progress = UIAlertController(
            title: localize("backup.worlds.progress.title", nil),
            // Trailing blank lines leave room for the spinner.
            message: localize("backup.worlds.checking", nil) + "\n\n",
            preferredStyle: .alert)
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()
        progress.view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(
                equalTo: progress.view.centerXAnchor),
            spinner.bottomAnchor.constraint(
                equalTo: progress.view.bottomAnchor, constant: -16),
        ])
        worldBackupCancelled = false
        progress.addAction(UIAlertAction(
            title: localize("Cancel", nil), style: .cancel) { [weak self] _ in
            self?.worldBackupCancelled = true
        })
        presenter.present(progress, animated: true, completion: nil)

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let worlds = PLWorldFolders()
            var totalFiles = 0
            var totalBytes: UInt64 = 0
            for world in worlds {
                var files = 0
                totalBytes += PLDirectorySize(
                    world.object(forKey: "path") as? String ?? "",
                    &files)
                totalFiles += files
            }

            var destination: String?
            var error: NSError?
            if worlds.isEmpty {
                error = PLBackupError(
                    localize("backup.worlds.none", nil))
            } else {
                // Size check before copying anything.
                let home = URL(fileURLWithPath: PLAMEHome() ?? "")
                let available = (try? home.resourceValues(forKeys: [
                    .volumeAvailableCapacityForImportantUsageKey,
                ]))?.volumeAvailableCapacityForImportantUsage
                if let available, available >= 0, UInt64(available) < totalBytes {
                    error = PLBackupError(String(
                        format: localize("backup.worlds.no_space", nil),
                        ByteCountFormatter.string(
                            fromByteCount: Int64(bitPattern: totalBytes),
                            countStyle: .file),
                        ByteCountFormatter.string(
                            fromByteCount: available,
                            countStyle: .file)))
                }
            }

            var copiedFiles = 0
            if error == nil {
                let fm = FileManager.default
                let base = (((PLAMEHome() ?? "") as NSString)
                    .appendingPathComponent("WorldBackups") as NSString)
                    .appendingPathComponent(PLDateStamp(Date()))
                destination = base
                var suffix = 2
                while fm.fileExists(atPath: destination!) {
                    destination = "\(base)-\(suffix)"
                    suffix += 1
                }
                do {
                    try fm.createDirectory(
                        atPath: destination!,
                        withIntermediateDirectories: true,
                        attributes: nil)
                } catch let directoryError as NSError {
                    error = directoryError
                    destination = nil
                }
            }
            if let destinationPath = destination {
                error = copyWorlds(worlds, toDestination: destinationPath,
                                   totalFiles: totalFiles,
                                   copiedFiles: &copiedFiles,
                                   progress: progress)
                if error != nil {
                    // Never leave a half-written folder looking like a backup.
                    let partial = destinationPath + "-incomplete"
                    try? FileManager.default.moveItem(
                        atPath: destinationPath, toPath: partial)
                    destination = partial
                }
            }

            DispatchQueue.main.async {
                progress.dismiss(animated: true) {
                    if let error {
                        PLShowError(error)
                        return
                    }
                    let defaults = UserDefaults.standard
                    defaults.set(Date(),
                                 forKey: PLWorldReminderLastBackupKey)
                    defaults.set(Date(),
                                 forKey: PLWorldReminderLastShownKey)
                    showDialog(
                        localize("backup.worlds.done.title", nil),
                        String(format: localize(
                            "backup.worlds.done", nil),
                               worlds.count,
                               ByteCountFormatter.string(
                                fromByteCount:
                                    Int64(bitPattern: totalBytes),
                                countStyle: .file),
                               (destination as NSString?)?
                                .lastPathComponent ?? "(null)"))
                }
            }
        }
    }

    // File-by-file copy so progress and cancellation are real. Symlinks and
    // other special files are skipped rather than followed out of the world.
    private func copyWorlds(_ worlds: [NSDictionary],
                            toDestination destination: String,
                            totalFiles: Int,
                            copiedFiles: inout Int,
                            progress: UIAlertController) -> NSError? {
        let fm = FileManager.default
        for world in worlds {
            var folderName = "\(world.object(forKey: "profile") as? String ?? "(null)") - \(world.object(forKey: "world") as? String ?? "(null)")"
            folderName = folderName.components(
                separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
                .joined(separator: "-")
            var target = (destination as NSString)
                .appendingPathComponent(folderName)
            var suffix = 2
            while fm.fileExists(atPath: target) {
                target = (destination as NSString).appendingPathComponent(
                    "\(folderName)-\(suffix)")
                suffix += 1
            }
            do {
                try fm.createDirectory(atPath: target,
                                       withIntermediateDirectories: true,
                                       attributes: nil)
            } catch let directoryError as NSError {
                return directoryError
            }
            let source = world.object(forKey: "path") as? String ?? ""
            guard let enumerator = fm.enumerator(atPath: source)
            else { continue }
            for case let relative as String in enumerator {
                if worldBackupCancelled {
                    return PLBackupError(
                        localize("backup.worlds.cancelled", nil))
                }
                let attributes = enumerator.fileAttributes
                let from = (source as NSString)
                    .appendingPathComponent(relative)
                let to = (target as NSString)
                    .appendingPathComponent(relative)
                let type = attributes?[.type] as? FileAttributeType
                do {
                    if type == .typeDirectory {
                        try fm.createDirectory(
                            atPath: to, withIntermediateDirectories: true,
                            attributes: nil)
                    } else if type == .typeRegular {
                        try fm.copyItem(atPath: from, toPath: to)
                        copiedFiles += 1
                        if copiedFiles % 25 == 0
                            || copiedFiles == totalFiles {
                            let done = copiedFiles
                            DispatchQueue.main.async {
                                progress.message = String(
                                    format: localize(
                                        "backup.worlds.progress", nil),
                                    done, totalFiles,
                                    totalFiles != 0
                                        ? done * 100 / totalFiles : 100)
                                    + "\n\n"
                            }
                        }
                    }
                } catch let copyError as NSError {
                    return copyError
                }
            }
        }
        return nil
    }

    // MARK: - World backup reminder

    // Registered once from +load (in SwiftInterop.m, which calls this) so
    // no menu/screen file has to change. The check runs at most once per
    // launch, and only when the reminder is due.
    private static var reminderRegistered = false
    private static var reminderCheckedThisLaunch = false

    @objc class func registerWorldBackupReminder() {
        if reminderRegistered { return }
        reminderRegistered = true
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { _ in
            if reminderCheckedThisLaunch { return }
            reminderCheckedThisLaunch = true
            // Let the launcher finish appearing first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                PLBackupManager.shared.maybeShowWorldBackupReminder()
            }
        }
    }

    @objc func maybeShowWorldBackupReminder() {
        if !getPrefBool("general.world_backup_reminder") { return }
        let defaults = UserDefaults.standard
        let now = Date()
        let lastShown = defaults.object(
            forKey: PLWorldReminderLastShownKey) as? Date
        let lastBackup = defaults.object(
            forKey: PLWorldReminderLastBackupKey) as? Date
        let lastActivity = max(lastShown ?? .distantPast,
                               lastBackup ?? .distantPast)
        if lastShown != nil
            && now.timeIntervalSince(lastActivity)
                < PLWorldReminderInterval {
            return
        }
        // Only remind people who actually have worlds and played recently;
        // scanning saves folders is cheap but still kept off the main thread.
        DispatchQueue.global(qos: .utility).async { [self] in
            let worlds = PLWorldFolders()
            var newest = Date.distantPast
            for world in worlds {
                let modified = world.object(forKey: "modified") as? Date
                    ?? .distantPast
                newest = max(newest, modified)
            }
            let due = !worlds.isEmpty
                && now.timeIntervalSince(newest)
                    < PLWorldReminderRecentPlay
            if !due { return }
            DispatchQueue.main.async { [self] in
                showWorldBackupReminder(worldCount: worlds.count)
            }
        }
    }

    private func showWorldBackupReminder(worldCount: Int) {
        guard let presenter = PLTopViewController(),
              presenter.presentedViewController == nil else { return }
        let defaults = UserDefaults.standard
        // Record the reminder as soon as it is shown, so dismissing it by any
        // route still snoozes it for a week instead of nagging next launch.
        defaults.set(Date(), forKey: PLWorldReminderLastShownKey)

        let alert = UIAlertController(
            title: localize("backup.reminder.title", nil),
            message: String(format: localize(
                "backup.reminder.message", nil), worldCount),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: localize("backup.reminder.backup_now", nil),
            style: .default) { [weak self] _ in
            self?.backupWorlds(from: presenter)
        })
        alert.addAction(UIAlertAction(
            title: localize("backup.reminder.later", nil),
            style: .cancel) { _ in
            // "Later" snoozes for 3 days instead of the full week.
            let snoozed = Date().addingTimeInterval(
                -(PLWorldReminderInterval - PLWorldReminderSnooze))
            UserDefaults.standard.set(
                snoozed, forKey: PLWorldReminderLastShownKey)
        })
        alert.addAction(UIAlertAction(
            title: localize("backup.reminder.turn_off", nil),
            style: .destructive) { _ in
            setPrefBool("general.world_backup_reminder", false)
        })
        presenter.present(alert, animated: true, completion: nil)
    }
}

// Every saves folder that actually contains a world, across all profiles
// (deduplicated: several profiles can share one game folder).
private func PLWorldFolders() -> [NSDictionary] {
    let fm = FileManager.default
    var result: [NSDictionary] = []
    var seen = Set<String>()
    var candidates: [String: String] = [:]
    let profiles = PLProfiles.current.profiles
    for case let name as String in profiles?.allKeys ?? [] {
        guard let profile = profiles?.object(forKey: name)
            as? NSDictionary else { continue }
        let saves = (PLProfileGamePath(profile) as NSString)
            .appendingPathComponent("saves")
        if candidates[saves] == nil { candidates[saves] = name }
    }
    if let gameDir = PLGameDir() {
        let defaultSaves = (gameDir as NSString)
            .appendingPathComponent("saves")
        if candidates[defaultSaves] == nil {
            candidates[defaultSaves] = "(Default)"
        }
    }

    for (saves, profileName) in candidates {
        let worlds = (try? fm.contentsOfDirectory(atPath: saves)) ?? []
        for world in worlds {
            let path = (saves as NSString).appendingPathComponent(world)
            let standardised = (path as NSString).standardizingPath
            if seen.contains(standardised) { continue }
            var isDirectory: ObjCBool = false
            if !fm.fileExists(atPath: path, isDirectory: &isDirectory)
                || !isDirectory.boolValue { continue }
            if !fm.fileExists(atPath: (path as NSString)
                .appendingPathComponent("level.dat")) { continue }
            seen.insert(standardised)
            // Split up: an optional-chain subscript starting a new line
            // (")?" then "[.modificationDate]") does not parse as a
            // subscript of the optional.
            let levelDatPath = (path as NSString)
                .appendingPathComponent("level.dat")
            let levelDatAttributes = try? fm.attributesOfItem(
                atPath: levelDatPath)
            let modified = levelDatAttributes?[.modificationDate] as? Date
            result.append(NSDictionary(dictionary: [
                "path": path,
                "world": world,
                "profile": profileName,
                "modified": modified ?? Date.distantPast,
            ]))
        }
    }
    return result
}

private func PLDirectorySize(_ path: String,
                             _ fileCount: inout Int) -> UInt64 {
    var total: UInt64 = 0
    var count = 0
    if let enumerator = FileManager.default.enumerator(atPath: path) {
        for _ in enumerator {
            let attributes = enumerator.fileAttributes
            if (attributes?[.type] as? FileAttributeType) == .typeRegular {
                total += (attributes?[.size] as? NSNumber)?
                    .uint64Value ?? 0
                count += 1
            }
        }
    }
    fileCount = count
    return total
}
