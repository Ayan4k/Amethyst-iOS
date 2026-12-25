//
//  PLProfiles.swift
//  Amethyst-iOS
//
//  Swift conversion of PLProfiles.h/.m. Same behaviour, strings and
//  constants; the Objective-C class name and selectors are preserved
//  via @objc.
//
//  Bridging header is assumed to expose utils.h (localize,
//  parseJSONFromFile, saveJSONToFile) and UIImageView+AFNetworking.h.
//

import Foundation
import UIKit

public let PLProfilesDidChangeNotification =
    Notification.Name(rawValue: "PLProfilesDidChange")

@objc(PLProfiles)
final class PLProfiles: NSObject {

    // the launcher and the game start read the profile from different threads, long after this
    // instance is made, so the instance has to own both of these. as plain assign properties the
    // path and the dictionary were freed with the caller's autorelease pool and a later read hit
    // whatever object had reused that memory (a freed dictionary came back as an NSPathStore2,
    // which is the "unrecognized selector objectForKeyedSubscript" crash at launch).
    @objc var profilePath: String!
    @objc var profileDict: NSMutableDictionary!

    private static var currentInstance: PLProfiles?

    @objc class var current: PLProfiles! {
        if currentInstance == nil {
            updateCurrent()
        }
        return currentInstance
    }

    @objc class func updateCurrent() {
        // the launcher profiles file is the only source of profiles: the Forge and NeoForge
        // installers write their own entry in their last step, the same way a Fabric install ends up
        // with one, so reading it here is all that is needed. the adoption pass that used to run here
        // only papered over the installer never starting (it crashed in launchJVM before the JVM ran).
        currentInstance = PLProfiles(currentInstance: true)
        NotificationCenter.default.post(
            name: PLProfilesDidChangeNotification, object: currentInstance)
    }

    @objc class var defaultProfiles: NSMutableDictionary {
        return NSMutableDictionary(dictionary: [
            "profiles": NSMutableDictionary(dictionary: [
                "(Default)": NSMutableDictionary(dictionary: [
                    "name": "(Default)",
                    "lastVersionId": "latest-release",
                ]),
            ]),
            "selectedProfile": "(Default)",
        ])
    }

    @objc class func profile(_ profile: NSMutableDictionary?,
                             resolveKey key: Any?) -> String? {
        // a profile value that is not a dictionary (a stray string in launcher_profiles.json) used to
        // reach objectForKeyedSubscript on an NSString, so check the type before subscripting
        guard let profile else {
            return nil
        }
        let value = key.flatMap { profile.object(forKey: $0) } as? String
        if let value, !value.isEmpty {
            //NSDebugLog(@"[PLProfiles] Applying %@: \"%@\"", key, value);
            return value
        }

        let valueDefaults = [
            "javaVersion": "0",
            "gameDir": ".",
        ]
        if let key = key as? String, let fallback = valueDefaults[key] {
            return fallback
        }

        let prefDefaults = [
            "defaultTouchCtrl": "control.default_ctrl",
            "defaultGamepadCtrl": "control.default_gamepad_ctrl",
            "javaArgs": "java.java_args",
            "renderer": "video.renderer",
        ]
        // getPrefObject(nil) returned nil in the original (the key lookup
        // in PLPreferences found nothing); keep that instead of trapping.
        guard let key = key as? String,
              let prefKey = prefDefaults[key] else {
            return nil
        }
        return getPrefObject(prefKey) as? String
    }

    @objc class func resolveKey(forCurrentProfile key: Any?) -> String? {
        return profile(current.selectedProfile, resolveKey: key)
    }

    @objc(initWithCurrentInstance:)
    convenience init(currentInstance: Bool) {
        self.init()
        let gameDir = getenv("GAME_DIR").map { String(cString: $0) }
            ?? "(null)"
        profilePath = (gameDir as NSString)
            .appendingPathComponent("launcher_profiles.json")
        profileDict = parseJSONFromFile(profilePath)
        if profileDict?.object(forKey: "NSErrorObject") != nil {
            profileDict = PLProfiles.defaultProfiles
            save()
        }
    }

    @objc var profiles: NSMutableDictionary! {
        return profileDict?.object(forKey: "profiles")
            as? NSMutableDictionary
    }

    // Profile names in the user's custom order (saved as "profileOrder" in
    // launcher_profiles.json). Names missing from the saved order (new profiles)
    // append at the end; stale names (deleted profiles) are ignored.
    @objc var orderedProfileNames: [String] {
        let profiles = self.profiles as NSDictionary? ?? NSDictionary()
        var ordered: [String] = []
        ordered.reserveCapacity(profiles.count)
        let saved = profileDict?.object(forKey: "profileOrder")
        if let saved = saved as? NSArray {
            for name in saved {
                if let name = name as? String,
                   profiles.object(forKey: name) != nil,
                   !ordered.contains(name) {
                    ordered.append(name)
                }
            }
        }
        // New profiles (not in the saved order yet) go at the end, name-sorted so
        // several appearing at once (installers) still get a stable order.
        var rest = (profiles.allKeys as? [String]) ?? []
        rest.removeAll { ordered.contains($0) }
        rest.sort { ($0 as NSString).localizedStandardCompare($1)
            == .orderedAscending }
        ordered.append(contentsOf: rest)
        // Favorites pinned on top, saved order kept inside each group.
        var favorites: [String] = []
        var others: [String] = []
        for name in ordered {
            if PLProfiles.isFavorite(
                forProfile: profiles.object(forKey: name) as? NSDictionary) {
                favorites.append(name)
            } else {
                others.append(name)
            }
        }
        favorites.append(contentsOf: others)
        return favorites
    }

    @objc func setProfileOrder(_ names: [String]) {
        profileDict?.setObject(NSArray(array: names),
                               forKey: "profileOrder" as NSString)
        save()
        NotificationCenter.default.post(
            name: PLProfilesDidChangeNotification, object: self)
    }

    @objc var selectedProfile: NSMutableDictionary! {
        guard let name = selectedProfileName, !name.isEmpty else {
            return nil
        }
        return profiles?.object(forKey: name) as? NSMutableDictionary
    }

    @objc var selectedProfileName: String! {
        get {
            return profileDict?.object(forKey: "selectedProfile") as? String
        }
        set {
            // profileDict[@"selectedProfile"] = name (nil removes)
            if let newValue {
                profileDict?.setObject(newValue,
                                       forKey: "selectedProfile" as NSString)
            } else {
                profileDict?.removeObject(forKey: "selectedProfile")
            }
            save()
            NotificationCenter.default.post(
                name: PLProfilesDidChangeNotification, object: self)
        }
    }

    @objc func save() {
        _ = saveJSONToFile(profileDict as! [AnyHashable: Any], profilePath)
    }

    // MARK: - Playtime

    private static var playtimeProfileName: String?
    private static var playtimeSegmentStart: Date?
    private static var playtimeBaseSeconds: TimeInterval = 0
    private static var playtimeTimer: DispatchSourceTimer?
    private static var playtimeObserversInstalled = false

    // Playtime: accumulated seconds live in the profile itself ("playtimeSeconds"
    // in launcher_profiles.json), so they travel with the profile. Tracking and
    // display are on by default; the global "general.playtime" setting and the
    // per-profile "playtimeEnabled" value can each turn it off. Off means not
    // tracked and not displayed, existing totals are kept.
    @objc class func playtimeEnabled(forProfile profile: NSDictionary?)
        -> Bool {
        if !getPrefBool("general.playtime") {
            return false
        }
        let enabled = profile?.object(forKey: "playtimeEnabled")
        if let enabled = enabled as? String {
            return enabled != "false"
        }
        if let enabled = enabled as? NSNumber {
            return enabled.boolValue
        }
        return true
    }

    @objc class func playtimeSeconds(forProfile profile: NSDictionary?)
        -> TimeInterval {
        let value = profile?.object(forKey: "playtimeSeconds")
        if let value = value as? NSNumber {
            return max(0, value.doubleValue)
        }
        if let value = value as? NSString {
            return max(0, value.doubleValue)
        }
        return 0
    }

    @objc class func formattedPlaytime(forProfile profile: NSDictionary?)
        -> String? {
        if !playtimeEnabled(forProfile: profile) {
            return nil
        }
        let total = Int64(playtimeSeconds(forProfile: profile))
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 {
            return String(format: "%lldd %lldh", days, hours)
        }
        if hours > 0 {
            return String(format: "%lldh %lldm", hours, minutes)
        }
        return String(format: "%lldm", minutes)
    }

    // Writes base + elapsed-so-far as an absolute total, so it is safe to call
    // repeatedly (periodic checkpoint, backgrounding, exit hook) without
    // double counting. Caller must hold the PLProfiles class lock.
    private class func writePlaytimeCheckpointLocked() {
        guard let playtimeProfileName else {
            return
        }
        let elapsed = playtimeSegmentStart.map {
            -$0.timeIntervalSinceNow
        } ?? 0
        let profiles = PLProfiles.current!
        guard let profile = profiles.profiles?
            .object(forKey: playtimeProfileName) as? NSMutableDictionary
        else {
            return
        }
        // Stored as a string like every other profile value, so the profile
        // editor's string-typed preference accessors never see an NSNumber.
        profile.setObject(
            String(format: "%lld",
                   Int64(playtimeBaseSeconds + max(0, elapsed))),
            forKey: "playtimeSeconds" as NSString)
        profiles.save()
    }

    private class func withPlaytimeLock(_ body: () -> Void) {
        objc_sync_enter(PLProfiles.self)
        defer { objc_sync_exit(PLProfiles.self) }
        body()
    }

    @objc class func beginPlaytimeSessionForSelectedProfile() {
        withPlaytimeLock {
            if playtimeProfileName != nil {
                return
            }
            let profiles = PLProfiles.current!
            guard let profile = profiles.selectedProfile else {
                return
            }
            // Statistics / Recently Played: count this session and stamp
            // last played on every launch, whether or not playtime
            // tracking is enabled. Stored as strings in the profile like
            // playtimeSeconds, so they travel with it in
            // launcher_profiles.json ("lastPlayedAt" is epoch seconds).
            let mutableProfile = profiles.selectedProfileName.flatMap {
                profiles.profiles?.object(forKey: $0)
                    as? NSMutableDictionary
            }
            if let mutableProfile {
                let sessions = (mutableProfile.object(
                    forKey: "sessionCount") as? NSString)?.longLongValue ?? 0
                mutableProfile.setObject(
                    String(format: "%lld", sessions + 1),
                    forKey: "sessionCount" as NSString)
                mutableProfile.setObject(
                    String(format: "%lld",
                           Int64(Date().timeIntervalSince1970)),
                    forKey: "lastPlayedAt" as NSString)
                profiles.save()
            }
            if !playtimeEnabled(forProfile: profile) {
                return
            }
            playtimeProfileName = profiles.selectedProfileName
            playtimeBaseSeconds = playtimeSeconds(forProfile: profile)
            playtimeSegmentStart = Date()

            if !playtimeObserversInstalled {
                playtimeObserversInstalled = true
                let center = NotificationCenter.default
                // Pause while backgrounded so suspended time is not counted.
                center.addObserver(
                    forName: UIApplication.willResignActiveNotification,
                    object: nil, queue: nil) { _ in
                    withPlaytimeLock {
                        if playtimeProfileName != nil,
                           let start = playtimeSegmentStart {
                            playtimeBaseSeconds += max(
                                0, -start.timeIntervalSinceNow)
                            playtimeSegmentStart = nil
                            writePlaytimeCheckpointLocked()
                        }
                    }
                }
                center.addObserver(
                    forName: UIApplication.didBecomeActiveNotification,
                    object: nil, queue: nil) { _ in
                    withPlaytimeLock {
                        if playtimeProfileName != nil
                            && playtimeSegmentStart == nil {
                            playtimeSegmentStart = Date()
                        }
                    }
                }
            }

            // Checkpoint every minute so a crash or kill loses at most a minute.
            let timer = DispatchSource.makeTimerSource(
                queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 60, repeating: 60,
                           leeway: .seconds(5))
            timer.setEventHandler {
                PLProfiles.checkpointPlaytimeSession()
            }
            playtimeTimer = timer
            timer.resume()
            NSLog("[Playtime] Tracking session for profile %@",
                  playtimeProfileName ?? "(null)")
        }
    }

    @objc class func checkpointPlaytimeSession() {
        withPlaytimeLock {
            writePlaytimeCheckpointLocked()
        }
    }

    @objc class func endPlaytimeSession() {
        withPlaytimeLock {
            guard playtimeProfileName != nil else {
                return
            }
            writePlaytimeCheckpointLocked()
            NSLog("[Playtime] Session ended for profile %@",
                  playtimeProfileName ?? "(null)")
            if let playtimeTimer {
                playtimeTimer.cancel()
                self.playtimeTimer = nil
            }
            playtimeProfileName = nil
            playtimeSegmentStart = nil
            playtimeBaseSeconds = 0
        }
    }

    // MARK: - Favorites, last played, worlds and storage

    // Favorites: stored in the profile itself ("favorite" = "true"/"false" in
    // launcher_profiles.json). orderedProfileNames pins favorites first, keeping
    // the saved order inside each group.
    @objc class func isFavorite(forProfile profile: NSDictionary?) -> Bool {
        let value = profile?.object(forKey: "favorite")
        if let value = value as? String {
            return value == "true"
        }
        if let value = value as? NSNumber {
            return value.boolValue
        }
        return false
    }

    @objc func setFavorite(_ favorite: Bool, forProfileName name: String) {
        guard let profile = profiles?.object(forKey: name)
            as? NSMutableDictionary else {
            return
        }
        // String like every other profile value, so the editor's string-typed
        // preference accessors never see an NSNumber.
        profile.setObject(favorite ? "true" : "false",
                          forKey: "favorite" as NSString)
        save()
        NotificationCenter.default.post(
            name: PLProfilesDidChangeNotification, object: self)
    }

    // Last played: "lastPlayedAt" (epoch seconds, string) is stamped on launch
    // in beginPlaytimeSessionForSelectedProfile, whether or not playtime
    // tracking is enabled, so Recently Played works either way.
    @objc class func lastPlayedDate(forProfile profile: NSDictionary?)
        -> Date? {
        let value = profile?.object(forKey: "lastPlayedAt")
        let seconds: Double?
        if let value = value as? NSNumber {
            seconds = value.doubleValue
        } else if let value = value as? NSString {
            seconds = value.doubleValue
        } else {
            seconds = nil
        }
        if let seconds, seconds > 0 {
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    @objc class func formattedLastPlayed(forProfile profile: NSDictionary?)
        -> String? {
        guard let date = lastPlayedDate(forProfile: profile) else {
            return nil
        }
        let ago = max(0, -date.timeIntervalSinceNow)
        if ago < 3600 {
            return localize("Last played just now", nil)
        }
        if ago < 86400 {
            let hours = Int64(ago / 3600)
            return String(format: localize("Last played %lldh ago", nil),
                          hours)
        }
        if ago < 86400 * 30 {
            let days = Int64(ago / 86400)
            return String(format: localize("Last played %lldd ago", nil),
                          days)
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return String(format: localize("Last played %@", nil),
                      formatter.string(from: date))
    }

    @objc var recentlyPlayedProfileName: String? {
        var bestName: String?
        var bestDate: Date?
        for case let name as String in profiles?.allKeys ?? [] {
            let date = PLProfiles.lastPlayedDate(
                forProfile: profiles?.object(forKey: name) as? NSDictionary)
            if let date, bestDate == nil || date > bestDate! {
                bestName = name
                bestDate = date
            }
        }
        return bestName
    }

    // The folder the game actually runs in for a profile: GAME_DIR joined with
    // the profile's "gameDir" ("." when unset), same as JavaLauncher.
    @objc class func gameDirectory(forProfile profile: NSDictionary?)
        -> String {
        let base = getenv("GAME_DIR").map { String(cString: $0) } ?? ""
        let value = profile?.object(forKey: "gameDir") as? String
        let relative = (value?.isEmpty == false) ? value! : "."
        return ((base as NSString).appendingPathComponent(relative)
            as NSString).standardizingPath
    }

    // Most recently touched world in saves/: @{"name": folder name,
    // @"iconPath": icon.png path (only when present)} or nil when there are no
    // worlds. Folder name is what Minecraft names the save directory after.
    private static var lastWorldCache: [String: NSDictionary] = [:]
    private static var lastWorldCacheDates: [String: Date] = [:]

    @objc class func lastWorldInfo(forProfile profile: NSDictionary?)
        -> [String: String]? {
        let gameDir = gameDirectory(forProfile: profile)
        if gameDir.isEmpty {
            return nil
        }
        // Cells ask for this on every reload; saves/ rarely changes while the
        // launcher is open, so cache per folder for a few seconds.
        objc_sync_enter(PLProfiles.self)
        if let cachedAt = lastWorldCacheDates[gameDir],
           -cachedAt.timeIntervalSinceNow < 20 {
            let cached = lastWorldCache[gameDir]
            objc_sync_exit(PLProfiles.self)
            return (cached?.count ?? 0) > 0
                ? cached as? [String: String] : nil
        }
        objc_sync_exit(PLProfiles.self)

        let fm = FileManager.default
        let savesDir = (gameDir as NSString).appendingPathComponent("saves")
        var bestName: String?
        var bestDate: Date?
        for entry in (try? fm.contentsOfDirectory(atPath: savesDir)) ?? [] {
            let worldDir = (savesDir as NSString)
                .appendingPathComponent(entry)
            var isDirectory: ObjCBool = false
            if !fm.fileExists(atPath: worldDir, isDirectory: &isDirectory)
                || !isDirectory.boolValue {
                continue
            }
            // level.dat is rewritten on save; folder mtime covers worlds that
            // were created but never saved cleanly.
            var date = (try? fm.attributesOfItem(atPath:
                (worldDir as NSString)
                    .appendingPathComponent("level.dat")))?[.modificationDate]
                as? Date
            let folderDate = (try? fm.attributesOfItem(
                atPath: worldDir))?[.modificationDate] as? Date
            if date == nil
                || (folderDate != nil && folderDate! > date!) {
                date = folderDate
            }
            if let date, bestDate == nil || date > bestDate! {
                bestName = entry
                bestDate = date
            }
        }

        var info: [String: String]?
        if let bestName {
            var mutable = ["name": bestName]
            let iconPath = ((savesDir as NSString)
                .appendingPathComponent(bestName) as NSString)
                .appendingPathComponent("icon.png")
            if fm.fileExists(atPath: iconPath) {
                mutable["iconPath"] = iconPath
            }
            info = mutable
        }
        objc_sync_enter(PLProfiles.self)
        lastWorldCache[gameDir] = info.map { NSDictionary(dictionary: $0) }
            ?? NSDictionary()
        lastWorldCacheDates[gameDir] = Date()
        objc_sync_exit(PLProfiles.self)
        return info
    }

    // Storage. Sizes are plain byte counts; call these off the main thread for
    // big folders. Cache cleanup only ever touches a fixed whitelist of
    // cache/temp folders inside the profile folder -- never saves, mods,
    // config or settings -- and never follows symlinks.
    @objc class func formattedSize(_ bytes: UInt64) -> String {
        return ByteCountFormatter.string(
            fromByteCount: Int64(bitPattern: bytes), countStyle: .file)
    }

    @objc class func sizeOfDirectory(atPath path: String?) -> UInt64 {
        guard let path, !path.isEmpty else {
            return 0
        }
        let fm = FileManager.default
        guard let rootAttrs = try? fm.attributesOfItem(atPath: path) else {
            return 0
        }
        if (rootAttrs[.type] as? FileAttributeType) == .typeRegular {
            return (rootAttrs[.size] as? NSNumber)?.uint64Value ?? 0
        }
        var total: UInt64 = 0
        guard let enumerator = fm.enumerator(atPath: path) else {
            return 0
        }
        for _ in enumerator {
            let attrs = enumerator.fileAttributes
            let type = attrs?[.type] as? FileAttributeType
            if type == .typeSymbolicLink {
                // Never count (or descend into) whatever a link points at.
                enumerator.skipDescendants()
            } else if type == .typeRegular {
                total += (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            }
        }
        return total
    }

    // The only folders cache cleanup may touch, relative to the profile folder.
    // Deliberately no saves/, mods/, config/, resourcepacks/, shaderpacks/ or
    // screenshots/ -- those are the player's data, not cache.
    @objc class var cacheRelativePaths: [String] {
        return [".cache", "cache", "caches", "tmp", "temp", ".tmp",
                "shadercache", ".shadercache", "shaderpacks/.cache",
                "mods/.cache"]
    }

    @objc class func existingCachePaths(forProfile profile: NSDictionary?)
        -> [String] {
        let gameDir = gameDirectory(forProfile: profile)
        if gameDir.isEmpty {
            return []
        }
        var paths: [String] = []
        for relative in cacheRelativePaths {
            let path = ((gameDir as NSString)
                .appendingPathComponent(relative) as NSString)
                .standardizingPath
            // Belt and braces: the target must stay strictly inside the
            // profile folder, whatever gameDir was set to.
            if !path.hasPrefix(gameDir + "/") {
                continue
            }
            if FileManager.default.fileExists(atPath: path) {
                paths.append(path)
            }
        }
        return paths
    }

    @objc class func cacheSize(forProfile profile: NSDictionary?)
        -> UInt64 {
        var total: UInt64 = 0
        for path in existingCachePaths(forProfile: profile) {
            total += sizeOfDirectory(atPath: path)
        }
        return total
    }

    @objc class func cleanCache(forProfile profile: NSDictionary?)
        -> UInt64 {
        var freed: UInt64 = 0
        for path in existingCachePaths(forProfile: profile) {
            let size = sizeOfDirectory(atPath: path)
            // removeItemAtPath on a symlink removes the link itself, not its
            // target, so a linked cache folder cannot delete data elsewhere.
            if (try? FileManager.default.removeItem(atPath: path)) != nil {
                freed += size
            }
        }
        return freed
    }

    @objc func storageBreakdown(forProfile profile: NSDictionary?)
        -> [String: NSNumber]? {
        let gameDir = PLProfiles.gameDirectory(forProfile: profile)
        return [
            "total": NSNumber(value:
                PLProfiles.sizeOfDirectory(atPath: gameDir)),
            "mods": NSNumber(value: PLProfiles.sizeOfDirectory(atPath:
                (gameDir as NSString).appendingPathComponent("mods"))),
            "saves": NSNumber(value: PLProfiles.sizeOfDirectory(atPath:
                (gameDir as NSString).appendingPathComponent("saves"))),
            "cache": NSNumber(value:
                PLProfiles.cacheSize(forProfile: profile)),
        ]
    }


    // MARK: - Profile icons

    // Built-in profile icons are stored in the profile's existing "icon" value as
    // "builtin:<identifier>". Custom photos are stored as PNG data URIs in the
    // same value, so both survive in launcher_profiles.json without extra files.
    @objc class var builtinProfileIcons: [[String: String]] {
        return [
            ["id": "grass_block", "name": "Grass Block"],
            ["id": "dirt", "name": "Dirt"],
            ["id": "stone", "name": "Stone"],
            ["id": "cobblestone", "name": "Cobblestone"],
            ["id": "sand", "name": "Sand"],
            ["id": "oak_log", "name": "Oak Log"],
            ["id": "oak_planks", "name": "Oak Planks"],
            ["id": "leaves", "name": "Leaves"],
            ["id": "crafting_table", "name": "Crafting Table"],
            ["id": "furnace", "name": "Furnace"],
            ["id": "chest", "name": "Chest"],
            ["id": "tnt", "name": "TNT"],
            ["id": "diamond_block", "name": "Diamond Block"],
            ["id": "emerald_block", "name": "Emerald Block"],
            ["id": "gold_block", "name": "Gold Block"],
            ["id": "iron_block", "name": "Iron Block"],
            ["id": "redstone_block", "name": "Redstone Block"],
            ["id": "lapis_block", "name": "Lapis Block"],
            ["id": "amethyst_block", "name": "Amethyst Block"],
            ["id": "obsidian", "name": "Obsidian"],
            ["id": "creeper", "name": "Creeper"],
            ["id": "steve", "name": "Steve"],
            ["id": "zombie", "name": "Zombie"],
            ["id": "skeleton", "name": "Skeleton"],
            ["id": "enderman", "name": "Enderman"],
            ["id": "diamond_pickaxe", "name": "Diamond Pickaxe"],
            ["id": "diamond_sword", "name": "Diamond Sword"],
            ["id": "apple", "name": "Apple"],
            ["id": "enchanted_book", "name": "Enchanted Book"],
            ["id": "ender_pearl", "name": "Ender Pearl"],
            // Prism Launcher instance icons (Mohamed, 2026-12-20), shipped
            // as PNGs in profile_icons/ and stored as builtin:prism_<name>,
            // so existing builtin: values keep meaning what they meant.
            ["id": "prism_bee", "name": "Bee"],
            ["id": "prism_brick", "name": "Brick"],
            ["id": "prism_chicken", "name": "Chicken"],
            ["id": "prism_creeper", "name": "Creeper (Prism)"],
            ["id": "prism_diamond", "name": "Diamond"],
            ["id": "prism_dirt", "name": "Dirt (Prism)"],
            ["id": "prism_enderman", "name": "Enderman (Prism)"],
            ["id": "prism_enderpearl", "name": "Ender Pearl (Prism)"],
            ["id": "prism_fabricmc", "name": "Fabric"],
            ["id": "prism_flame", "name": "Flame"],
            ["id": "prism_fox", "name": "Fox"],
            ["id": "prism_ftb_logo", "name": "FTB"],
            ["id": "prism_gear", "name": "Gear"],
            ["id": "prism_gold", "name": "Gold"],
            ["id": "prism_grass", "name": "Grass"],
            ["id": "prism_herobrine", "name": "Herobrine"],
            ["id": "prism_iron", "name": "Iron"],
            ["id": "prism_magitech", "name": "Magitech"],
            ["id": "prism_meat", "name": "Meat"],
            ["id": "prism_modrinth", "name": "Modrinth"],
            ["id": "prism_neoforged", "name": "NeoForge"],
            ["id": "prism_netherstar", "name": "Nether Star"],
            ["id": "prism_planks", "name": "Planks"],
            ["id": "prism_prismlauncher", "name": "Prism Launcher"],
            ["id": "prism_quiltmc", "name": "Quilt"],
            ["id": "prism_skeleton", "name": "Skeleton (Prism)"],
            ["id": "prism_squarecreeper", "name": "Square Creeper"],
            ["id": "prism_steve", "name": "Steve (Prism)"],
            ["id": "prism_stone", "name": "Stone (Prism)"],
            ["id": "prism_tnt", "name": "TNT (Prism)"],
        ]
    }

    private static let builtinIconCache = NSCache<NSString, UIImage>()

    @objc class func builtinProfileIconImage(forIdentifier identifier: String?,
                                             size: CGSize) -> UIImage? {
        guard let identifier, !identifier.isEmpty,
              size.width > 0, size.height > 0 else { return nil }
        let cache = builtinIconCache
        let cacheKey = String(format: "%@-%.0fx%.0f", identifier,
                              size.width, size.height) as NSString
        if let cached = cache.object(forKey: cacheKey) { return cached }

        if identifier.hasPrefix("prism_") {
            // Prism Launcher instance icons, rasterised from the upstream
            // SVGs into profile_icons/ in the app bundle (resources are
            // copied into the bundle root by the payload step).
            let path = Bundle.main.path(forResource: identifier,
                                        ofType: "png",
                                        inDirectory: "profile_icons")
            let prism = path.flatMap { UIImage(contentsOfFile: $0) }
            guard let prism else { return nil }
            let prismFormat = UIGraphicsImageRendererFormat.default()
            prismFormat.scale = 2.0
            prismFormat.opaque = false
            let prismRenderer = UIGraphicsImageRenderer(
                size: size, format: prismFormat)
            let image = prismRenderer.image { _ in
                let scale = min(size.width / prism.size.width,
                                size.height / prism.size.height)
                let drawSize = CGSize(width: prism.size.width * scale,
                                      height: prism.size.height * scale)
                prism.draw(in: CGRect(
                    x: (size.width - drawSize.width) / 2.0,
                    y: (size.height - drawSize.height) / 2.0,
                    width: drawSize.width, height: drawSize.height))
            }
            cache.setObject(image, forKey: cacheKey)
            return image
        }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 2.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { context in
            let bounds = CGRect(x: 0, y: 0, width: size.width,
                                height: size.height)
            let w = size.width
            let h = size.height
            let ctx = context.cgContext

            let blockColors: [String: [UIColor]] = [
                "dirt": [PLProfileIconColor(0x8a5a32), PLProfileIconColor(0x6f4525), PLProfileIconColor(0xa06a3b)],
                "stone": [PLProfileIconColor(0x7d7d7d), PLProfileIconColor(0x686868), PLProfileIconColor(0x8f8f8f)],
                "sand": [PLProfileIconColor(0xdcd29b), PLProfileIconColor(0xcabf82), PLProfileIconColor(0xeee3ae)],
                "leaves": [PLProfileIconColor(0x2f6b24), PLProfileIconColor(0x1f4d1a), PLProfileIconColor(0x438534)],
                "diamond_block": [PLProfileIconColor(0x5ff2e2), PLProfileIconColor(0x35c9bd), PLProfileIconColor(0x9ffff2)],
                "emerald_block": [PLProfileIconColor(0x17c964), PLProfileIconColor(0x0b9448), PLProfileIconColor(0x4be38a)],
                "gold_block": [PLProfileIconColor(0xf6d13c), PLProfileIconColor(0xd9a91f), PLProfileIconColor(0xffe873)],
                "iron_block": [PLProfileIconColor(0xd8d8d8), PLProfileIconColor(0xbdbdbd), PLProfileIconColor(0xf2f2f2)],
                "redstone_block": [PLProfileIconColor(0xc41414), PLProfileIconColor(0x8f0d0d), PLProfileIconColor(0xe83a2d)],
                "lapis_block": [PLProfileIconColor(0x2456c8), PLProfileIconColor(0x173a8f), PLProfileIconColor(0x3d74e8)],
                "amethyst_block": [PLProfileIconColor(0x9b6dd6), PLProfileIconColor(0x7650ad), PLProfileIconColor(0xc49af2)],
                "obsidian": [PLProfileIconColor(0x1b102e), PLProfileIconColor(0x2b1b47), PLProfileIconColor(0x090611)],
            ]

            if identifier == "grass_block" {
                PLProfileIconFillRect(bounds, PLProfileIconColor(0x8a5a32))
                PLProfileIconDrawSpeckles(bounds, 17, [PLProfileIconColor(0x6f4525), PLProfileIconColor(0xa06a3b)])
                PLProfileIconFillRect(CGRect(x: 0, y: 0, width: w, height: h * 0.30), PLProfileIconColor(0x55a630))
                for x in 0..<8 {
                    let depth = h * ((x % 3 == 0) ? 0.42 : 0.34)
                    PLProfileIconFillRect(
                        CGRect(x: CGFloat(x) * w / 8.0, y: h * 0.28,
                               width: ceil(w / 8.0),
                               height: depth - h * 0.28),
                        PLProfileIconColor(x % 2 != 0 ? 0x4c9630 : 0x62b83a))
                }
            } else if let colors = blockColors[identifier] {
                PLProfileIconFillRect(bounds, colors[0])
                PLProfileIconDrawSpeckles(
                    bounds,
                    UInt32(truncatingIfNeeded: (identifier as NSString).hash),
                    colors)
                if identifier.hasSuffix("_block") {
                    colors[1].setStroke()
                    ctx.setLineWidth(max(2.0, w * 0.06))
                    ctx.stroke(bounds.insetBy(dx: w * 0.08, dy: h * 0.08))
                }
            } else if identifier == "cobblestone" {
                PLProfileIconFillRect(bounds, PLProfileIconColor(0x555555))
                let grays = [PLProfileIconColor(0x7a7a7a), PLProfileIconColor(0x8c8c8c), PLProfileIconColor(0x666666)]
                for y in 0..<3 {
                    for x in 0..<3 {
                        let stone = CGRect(
                            x: CGFloat(x) * w / 3.0, y: CGFloat(y) * h / 3.0,
                            width: w / 3.0, height: h / 3.0)
                            .insetBy(dx: w * 0.035, dy: h * 0.035)
                        grays[(x + y) % grays.count].setFill()
                        UIBezierPath(roundedRect: stone,
                                     cornerRadius: w * 0.09).fill()
                    }
                }
            } else if identifier == "oak_log" {
                PLProfileIconFillRect(bounds, PLProfileIconColor(0x6b4a26))
                for x in 0..<6 {
                    PLProfileIconFillRect(
                        CGRect(x: CGFloat(x) * w / 6.0, y: 0,
                               width: w / 12.0, height: h),
                        PLProfileIconColor(x % 2 != 0 ? 0x543818 : 0x7d5a30))
                }
            } else if identifier == "oak_planks" {
                PLProfileIconFillRect(bounds, PLProfileIconColor(0xb58a4e))
                PLProfileIconDrawSpeckles(bounds, 41, [PLProfileIconColor(0x9a713d), PLProfileIconColor(0xc79d5f)])
                for y in 1..<4 {
                    PLProfileIconFillRect(
                        CGRect(x: 0, y: CGFloat(y) * h / 4.0 - 1,
                               width: w, height: 2),
                        PLProfileIconColor(0x7a5a30))
                }
                PLProfileIconFillRect(CGRect(x: w * 0.48, y: 0, width: 2, height: h * 0.25), PLProfileIconColor(0x7a5a30))
                PLProfileIconFillRect(CGRect(x: w * 0.22, y: h * 0.50, width: 2, height: h * 0.25), PLProfileIconColor(0x7a5a30))
                PLProfileIconFillRect(CGRect(x: w * 0.72, y: h * 0.75, width: 2, height: h * 0.25), PLProfileIconColor(0x7a5a30))
            } else if identifier == "crafting_table" {
                PLProfileIconFillRect(bounds, PLProfileIconColor(0xa67c44))
                PLProfileIconFillRect(bounds.insetBy(dx: w * 0.14, dy: h * 0.14), PLProfileIconColor(0xc49a5c))
                PLProfileIconColor(0x6f4d26).setStroke()
                ctx.setLineWidth(max(2.0, w * 0.045))
                ctx.stroke(bounds.insetBy(dx: w * 0.14, dy: h * 0.14))
                ctx.move(to: CGPoint(x: w / 3.0, y: h * 0.14))
                ctx.addLine(to: CGPoint(x: w / 3.0, y: h * 0.86))
                ctx.move(to: CGPoint(x: w * 2.0 / 3.0, y: h * 0.14))
                ctx.addLine(to: CGPoint(x: w * 2.0 / 3.0, y: h * 0.86))
                ctx.move(to: CGPoint(x: w * 0.14, y: h / 3.0))
                ctx.addLine(to: CGPoint(x: w * 0.86, y: h / 3.0))
                ctx.move(to: CGPoint(x: w * 0.14, y: h * 2.0 / 3.0))
                ctx.addLine(to: CGPoint(x: w * 0.86, y: h * 2.0 / 3.0))
                ctx.strokePath()
            } else if identifier == "furnace" {
                PLProfileIconFillRect(bounds, PLProfileIconColor(0x777777))
                PLProfileIconDrawSpeckles(bounds, 73, [PLProfileIconColor(0x606060), PLProfileIconColor(0x8a8a8a)])
                PLProfileIconFillRect(CGRect(x: w * 0.20, y: h * 0.18, width: w * 0.60, height: h * 0.42), PLProfileIconColor(0x222222))
                PLProfileIconFillRect(CGRect(x: w * 0.28, y: h * 0.72, width: w * 0.44, height: h * 0.10), PLProfileIconColor(0x333333))
                PLProfileIconFillRect(CGRect(x: w * 0.36, y: h * 0.38, width: w * 0.28, height: h * 0.12), PLProfileIconColor(0xff7b24))
            } else if identifier == "chest" {
                PLProfileIconFillRect(bounds, PLProfileIconColor(0x9a6a2f))
                PLProfileIconFillRect(CGRect(x: 0, y: h * 0.30, width: w, height: h * 0.07), PLProfileIconColor(0x5d3d18))
                PLProfileIconColor(0x5d3d18).setStroke()
                ctx.setLineWidth(max(3.0, w * 0.07))
                ctx.stroke(bounds.insetBy(dx: w * 0.05, dy: h * 0.05))
                PLProfileIconFillRect(CGRect(x: w * 0.42, y: h * 0.25, width: w * 0.16, height: h * 0.25), PLProfileIconColor(0xd8d8d8))
                PLProfileIconFillRect(CGRect(x: w * 0.47, y: h * 0.36, width: w * 0.06, height: h * 0.08), PLProfileIconColor(0x333333))
            } else if identifier == "tnt" {
                PLProfileIconFillRect(bounds, PLProfileIconColor(0xd63a22))
                PLProfileIconDrawSpeckles(bounds, 97, [PLProfileIconColor(0xb92c18), PLProfileIconColor(0xf05635)])
                PLProfileIconFillRect(CGRect(x: 0, y: h * 0.34, width: w, height: h * 0.32), PLProfileIconColor(0xf2ead8))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.boldSystemFont(ofSize: h * 0.28),
                    .foregroundColor: UIColor.black,
                ]
                let text = "TNT" as NSString
                let textSize = text.size(withAttributes: attrs)
                text.draw(at: CGPoint(x: (w - textSize.width) / 2.0,
                                      y: (h - textSize.height) / 2.0),
                          withAttributes: attrs)
            } else if identifier == "creeper" {
                PLProfileIconDrawPixelMap(
                    ["GLGGGLGG", "GGGDGGGG", "GKKGGKKG", "GKKGGKKG",
                     "GGGK KGGG", "GGKKKKGG", "GGKGGKGG", "GGKGGKGG"],
                    ["G": PLProfileIconColor(0x43a832), "L": PLProfileIconColor(0x62c94e),
                     "D": PLProfileIconColor(0x2d7d22), "K": PLProfileIconColor(0x101510),
                     " ": PLProfileIconColor(0x101510)], bounds)
            } else if identifier == "steve" || identifier == "zombie" {
                let zombie = identifier == "zombie"
                PLProfileIconDrawPixelMap(
                    ["HHHHHHHH", "HHHHHHHH", "SSSSSSSS", "SWPSSPWS",
                     "SSSSSSSS", "SSNNNNSS", "SSMMMMSS", "SSSSSSSS"],
                    ["H": PLProfileIconColor(zombie ? 0x24401f : 0x3a2415),
                     "S": PLProfileIconColor(zombie ? 0x4d8a4a : 0xc98d64),
                     "W": UIColor.white,
                     "P": PLProfileIconColor(zombie ? 0x101510 : 0x4b2e83),
                     "N": PLProfileIconColor(zombie ? 0x3d7040 : 0xb57a52),
                     "M": PLProfileIconColor(zombie ? 0x24401f : 0x8a5638)],
                    bounds)
            } else if identifier == "skeleton" {
                PLProfileIconDrawPixelMap(
                    ["WWWWWWWW", "WGGWWGGW", "WKKWWKKW", "WWWN NWWW",
                     "WWWWWWWW", "WKWKWKWK", "WWWWWWWW", "GWGGGGWG"],
                    ["W": PLProfileIconColor(0xd9d9d9), "G": PLProfileIconColor(0xa8a8a8),
                     "K": PLProfileIconColor(0x222222), "N": PLProfileIconColor(0x777777),
                     " ": PLProfileIconColor(0x777777)], bounds)
            } else if identifier == "enderman" {
                PLProfileIconFillRect(bounds, PLProfileIconColor(0x111111))
                PLProfileIconFillRect(CGRect(x: w * 0.08, y: h * 0.38, width: w * 0.34, height: h * 0.10), PLProfileIconColor(0xd86cff))
                PLProfileIconFillRect(CGRect(x: w * 0.58, y: h * 0.38, width: w * 0.34, height: h * 0.10), PLProfileIconColor(0xd86cff))
                PLProfileIconDrawSpeckles(bounds, 131, [PLProfileIconColor(0x1d1d1d), PLProfileIconColor(0x050505)])
            } else if identifier == "diamond_pickaxe" {
                PLProfileIconDrawPixelMap(
                    ["..DDDDDD..", ".DD....DD.", "DD..HH..DD", "....HH....",
                     "...HH.....", "..HH......", ".HH.......", "HH........"],
                    ["D": PLProfileIconColor(0x4fe3d0),
                     "H": PLProfileIconColor(0x8a5a32)], bounds)
            } else if identifier == "diamond_sword" {
                PLProfileIconDrawPixelMap(
                    [".......DDD", "......DDDD", ".....DDD..", "....DDD...",
                     "...DDD....", "..GGG.....", ".HHG......", "HH........"],
                    ["D": PLProfileIconColor(0x4fe3d0),
                     "G": PLProfileIconColor(0xf6d13c),
                     "H": PLProfileIconColor(0x8a5a32)], bounds)
            } else if identifier == "apple" {
                PLProfileIconColor(0xd92323).setFill()
                UIBezierPath(ovalIn: CGRect(x: w * 0.14, y: h * 0.24,
                                            width: w * 0.72,
                                            height: h * 0.68)).fill()
                PLProfileIconColor(0xff6b5e).setFill()
                UIBezierPath(ovalIn: CGRect(x: w * 0.27, y: h * 0.36,
                                            width: w * 0.20,
                                            height: h * 0.28)).fill()
                PLProfileIconFillRect(CGRect(x: w * 0.47, y: h * 0.10, width: w * 0.07, height: h * 0.20), PLProfileIconColor(0x6b4a26))
                PLProfileIconColor(0x43a832).setFill()
                let leaf = UIBezierPath()
                leaf.move(to: CGPoint(x: w * 0.52, y: h * 0.18))
                leaf.addQuadCurve(
                    to: CGPoint(x: w * 0.82, y: h * 0.08),
                    controlPoint: CGPoint(x: w * 0.72, y: h * 0.02))
                leaf.addQuadCurve(
                    to: CGPoint(x: w * 0.52, y: h * 0.18),
                    controlPoint: CGPoint(x: w * 0.66, y: h * 0.28))
                leaf.fill()
            } else if identifier == "enchanted_book" {
                PLProfileIconFillRect(CGRect(x: w * 0.16, y: h * 0.10, width: w * 0.68, height: h * 0.80), PLProfileIconColor(0x5b2a86))
                PLProfileIconFillRect(CGRect(x: w * 0.24, y: h * 0.18, width: w * 0.52, height: h * 0.64), PLProfileIconColor(0x7b3fb3))
                PLProfileIconFillRect(CGRect(x: w * 0.16, y: h * 0.10, width: w * 0.10, height: h * 0.80), PLProfileIconColor(0x3d1a5c))
                PLProfileIconColor(0xd86cff).setFill()
                UIBezierPath(ovalIn: CGRect(x: w * 0.40, y: h * 0.34,
                                            width: w * 0.24,
                                            height: h * 0.24)).fill()
                PLProfileIconFillRect(CGRect(x: w * 0.34, y: h * 0.68, width: w * 0.36, height: h * 0.06), PLProfileIconColor(0xf6d13c))
            } else if identifier == "ender_pearl" {
                PLProfileIconColor(0x0e6b63).setFill()
                UIBezierPath(ovalIn: bounds.insetBy(dx: w * 0.10,
                                                    dy: h * 0.10)).fill()
                PLProfileIconColor(0x1fbfae).setFill()
                UIBezierPath(ovalIn: CGRect(x: w * 0.22, y: h * 0.20,
                                            width: w * 0.46,
                                            height: h * 0.46)).fill()
                UIColor.white.setFill()
                UIBezierPath(ovalIn: CGRect(x: w * 0.30, y: h * 0.26,
                                            width: w * 0.16,
                                            height: h * 0.16)).fill()
            } else {
                PLProfileIconFillRect(bounds, PLProfileIconColor(0x9b6dd6))
                PLProfileIconDrawSpeckles(bounds, 149, [PLProfileIconColor(0x7650ad), PLProfileIconColor(0xc49af2)])
            }
        }
        cache.setObject(image, forKey: cacheKey)
        return image
    }

    @objc class func loadIcon(forProfile profile: NSDictionary?,
                              into imageView: UIImageView?,
                              size: CGSize) {
        guard let imageView else { return }
        imageView.cancelImageDownloadTask()
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = min(size.width, size.height) * 0.16
        imageView.layer.magnificationFilter = .nearest

        let fallback = UIImage(named: "DefaultProfile")
            .flatMap { PLProfileImageWithSize($0, size) }
        let icon = profile?.object(forKey: "icon") as? String
        if icon?.isEmpty ?? true {
            imageView.image = fallback
            return
        }
        let iconValue = icon!
        if iconValue.hasPrefix("builtin:") {
            imageView.image = builtinProfileIconImage(
                forIdentifier: String(iconValue.dropFirst(8)),
                size: size) ?? fallback
            return
        }
        if iconValue.hasPrefix("data:image/") {
            if let comma = iconValue.range(of: ",") {
                let data = Data(base64Encoded:
                    String(iconValue[comma.upperBound...]),
                    options: .ignoreUnknownCharacters)
                let custom = data.flatMap { UIImage(data: $0) }
                if let custom {
                    let renderer = UIGraphicsImageRenderer(size: size)
                    imageView.image = renderer.image { _ in
                        let scale = max(size.width / custom.size.width,
                                        size.height / custom.size.height)
                        let drawSize = CGSize(
                            width: custom.size.width * scale,
                            height: custom.size.height * scale)
                        custom.draw(in: CGRect(
                            x: (size.width - drawSize.width) / 2.0,
                            y: (size.height - drawSize.height) / 2.0,
                            width: drawSize.width, height: drawSize.height))
                    }
                    return
                }
            }
            imageView.image = fallback
            return
        }

        guard let url = URL(string: iconValue) else {
            imageView.image = fallback
            return
        }
        weak var weakImageView = imageView
        imageView.setImageWith(
            URLRequest(url: url), placeholderImage: fallback,
            success: { _, _, image in
                weakImageView?.image = PLProfileImageWithSize(image, size)
            }, failure: { _, _, _ in
                weakImageView?.image = fallback
            })
    }
}

private func PLProfileIconColor(_ hex: UInt32) -> UIColor {
    return UIColor(red: CGFloat((hex >> 16) & 0xff) / 255.0,
                   green: CGFloat((hex >> 8) & 0xff) / 255.0,
                   blue: CGFloat(hex & 0xff) / 255.0,
                   alpha: 1.0)
}

private func PLProfileIconFillRect(_ rect: CGRect, _ color: UIColor) {
    color.setFill()
    UIRectFill(rect)
}

private func PLProfileIconDrawSpeckles(_ bounds: CGRect, _ seed: UInt32,
                                       _ colors: [UIColor]) {
    let cell = bounds.size.width / 8.0
    for y in 0..<8 {
        for x in 0..<8 {
            var value = seed ^ UInt32(truncatingIfNeeded: x * 374761393)
                ^ UInt32(truncatingIfNeeded: y * 668265263)
            value = (value ^ (value >> 13)) &* 1274126177
            if (value & 3) == 0 {
                PLProfileIconFillRect(
                    CGRect(x: bounds.origin.x + CGFloat(x) * cell,
                           y: bounds.origin.y + CGFloat(y) * cell,
                           width: ceil(cell), height: ceil(cell)),
                    colors[Int((value >> 8) % UInt32(colors.count))])
            }
        }
    }
}

private func PLProfileIconDrawPixelMap(_ rows: [String],
                                       _ palette: [String: UIColor],
                                       _ bounds: CGRect) {
    if rows.isEmpty { return }
    let cellWidth = bounds.size.width / CGFloat(rows.first!.count)
    let cellHeight = bounds.size.height / CGFloat(rows.count)
    for (y, row) in rows.enumerated() {
        for (x, character) in row.enumerated() {
            if let color = palette[String(character)] {
                PLProfileIconFillRect(
                    CGRect(x: bounds.origin.x + CGFloat(x) * cellWidth,
                           y: bounds.origin.y + CGFloat(y) * cellHeight,
                           width: ceil(cellWidth),
                           height: ceil(cellHeight)), color)
            }
        }
    }
}

// -[UIImage _imageWithSize:] is private UIKit, as used by the
// Objective-C version; reached through the runtime.
private func PLProfileImageWithSize(_ image: UIImage,
                                    _ size: CGSize) -> UIImage? {
    typealias ImageWithSize =
        @convention(c) (AnyObject, Selector, CGSize) -> UIImage?
    let selector = Selector(("_imageWithSize:"))
    guard image.responds(to: selector),
          let rawImp = image.method(for: selector) else { return nil }
    let imp = unsafeBitCast(rawImp, to: ImageWithSize.self)
    return imp(image, selector, size)
}
