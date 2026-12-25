import Foundation
import CommonCrypto

// Swift port of InstalledModsManager.m. Same class name, selectors,
// on-disk layout (.amethyst-modrinth/index.plist, projects.plist,
// trash/, mod-batches/ journals), keys and strings. The original
// NSError** returns become Swift throws, which generates the identical
// Objective-C signatures; synchronous filesystem/API work -- call on a
// worker queue, as before.

private func imString(_ value: Any?) -> String {
    return value as? String ?? ""
}

private func imHash(_ data: Data) -> String {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
    data.withUnsafeBytes { bytes in
        _ = CC_SHA1(bytes.baseAddress, CC_LONG(data.count), &digest)
    }
    return digest.map { String(format: "%02x", $0) }.joined()
}

private func imFolder(_ directory: String) -> String {
    return ((directory as NSString).standardizingPath as NSString)
        .lastPathComponent
}

private func imIsPackFolder(_ directory: String) -> Bool {
    return ["resourcepacks", "shaderpacks"].contains(imFolder(directory))
}

private func imExtension(_ directory: String) -> String {
    return imIsPackFolder(directory) ? "zip" : "jar"
}

private func imContentType(_ directory: String) -> String {
    if imFolder(directory) == "resourcepacks" { return "resourcepack" }
    if imFolder(directory) == "shaderpacks" { return "shader" }
    return "mod"
}

private func imRoot(_ directory: String) -> String {
    let root = ((directory as NSString).deletingLastPathComponent as NSString)
        .appendingPathComponent(".amethyst-modrinth")
    // Match ModrinthModInstallation's per-folder state directory for packs.
    return imIsPackFolder(directory)
        ? (root as NSString).appendingPathComponent(imFolder(directory)) : root
}

private func imNameForExtension(_ name: String?, _ ext: String) -> Bool {
    let suffix = "." + ext
    guard let name = name, !imString(name).isEmpty,
          name == (name as NSString).lastPathComponent,
          !name.contains("\\"), !name.hasPrefix(".") else { return false }
    return name.lowercased().hasSuffix(suffix)
        || name.lowercased().hasSuffix(suffix + ".disabled")
}

private func imName(_ name: String?) -> Bool {
    return imNameForExtension(name, "jar")
}

private func imNameInDirectory(_ name: String?, _ directory: String) -> Bool {
    return imNameForExtension(name, imExtension(directory))
}

private func imPayload(_ value: Any?) -> Data? {
    if let data = value as? Data { return data }
    if let path = value as? String {
        return try? Data(contentsOf: URL(fileURLWithPath: path),
                         options: [.mappedIfSafe])
    }
    return nil
}

private func imError(_ key: String, _ detail: String?) -> NSError {
    var message = NSLocalizedString(key, comment: "")
    if let detail = detail, !detail.isEmpty {
        message += String(format: "\n%@", detail)
    }
    var info: [String: Any] = [NSLocalizedDescriptionKey: message]
    // Lets the UI offer "Install anyway" for dependency failures specifically.
    if key == "mods.installed.unresolved" || key == "mods.installed.conflict" {
        info["amethystDependencyError"] = true
    }
    return NSError(domain: "InstalledMods", code: 1, userInfo: info)
}

private func imAPI(_ provider: String?) -> ModpackAPI {
    return provider == "curseforge" ? CurseForgeAPI() : ModrinthAPI()
}

private func imID(_ provider: String?, _ project: String?) -> String {
    return String(format: "%@:%@", provider ?? "(null)", project ?? "(null)")
}

// Human-readable project name for error messages, so users never see a
// raw Modrinth/CurseForge ID like "ghjoiQAI" when a dependency cannot
// resolve.
private func imProjectName(_ entries: [NSDictionary], _ provider: String?,
                           _ project: String?) -> String {
    guard let project = project, !project.isEmpty else { return "" }
    for entry in entries {
        let version = entry["version"] as? NSDictionary
        if (entry["provider"] as? String) == provider
            && (version?["project_id"] as? String) == project {
            let title = imString((entry["project"] as? NSDictionary)?["title"])
            if !title.isEmpty { return title }
            break
        }
    }
    let title = imString(imAPI(provider).project(forID: project)?["title"])
    return title.isEmpty ? project : title
}

private func imBool(_ value: Any?) -> Bool {
    if let number = value as? NSNumber { return number.boolValue }
    if let string = value as? NSString { return string.boolValue }
    return false
}

private func imValidEntry(_ entry: NSDictionary, _ directory: String) throws {
    let name = entry["filename"] as? String
    var attrs: [FileAttributeKey: Any]?
    var failure: NSError?
    if imNameInDirectory(name, directory), let name = name {
        do {
            attrs = try FileManager.default.attributesOfItem(
                atPath: (directory as NSString).appendingPathComponent(name))
        } catch {
            failure = error as NSError
        }
    }
    var shaMatches = false
    if let name = name {
        do {
            let sha = try ModrinthModInstallation.sha1(
                forFile: (directory as NSString).appendingPathComponent(name))
            shaMatches = sha == (entry["sha1"] as? String)
        } catch {
            if failure == nil { failure = error as NSError }
        }
    }
    let isRegular = (attrs?[.type] as? FileAttributeType) == .typeRegular
    if !isRegular || !shaMatches {
        throw failure ?? imError("mods.install.changed_file", name)
    }
}

@objc(InstalledModsManager)
class InstalledModsManager: NSObject {

    @objc(persistentObject:)
    class func persistentObject(_ object: Any?) -> Any? {
        if let dict = object as? NSDictionary {
            let result = NSMutableDictionary()
            for key in dict.allKeys {
                let value = persistentObject(dict[key as Any])
                if let key = key as? String, let value = value {
                    result[key] = value
                }
            }
            return result
        }
        if let array = object as? NSArray {
            let result = NSMutableArray()
            for item in array {
                if let value = persistentObject(item) {
                    result.add(value)
                }
            }
            return result
        }
        if object is String || object is NSNumber
            || object is Data || object is Date {
            return object
        }
        return nil
    }

    // Synchronous filesystem/API work; call on a worker queue.
    @objc(entriesInDirectory:identify:error:)
    class func entries(inDirectory directory: String,
                       identify: Bool) throws -> [NSDictionary] {
        if !ModrinthModInstallation.isInstalling() {
            try recoverDirectory(directory)
        }
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory) { return [] }
        let names = try fm.contentsOfDirectory(atPath: directory)
        var index = NSMutableDictionary(contentsOfFile:
            (imRoot(directory) as NSString).appendingPathComponent("index.plist"))
            ?? NSMutableDictionary()
        let projects = NSMutableDictionary(contentsOfFile:
            (imRoot(directory) as NSString).appendingPathComponent("projects.plist"))
            ?? NSMutableDictionary()
        var entries = [NSMutableDictionary]()
        var unknown = [String]()
        for name in names.sorted(by: {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }) {
            if !imNameInDirectory(name, directory) { continue }
            let path = (directory as NSString).appendingPathComponent(name)
            let attrs = try? fm.attributesOfItem(atPath: path)
            if (attrs?[.type] as? FileAttributeType) != .typeRegular { continue }
            let hash = try ModrinthModInstallation.sha1(forFile: path)
            var provider = "modrinth"
            var version = index[hash] as? NSDictionary
            if version == nil && index[imID("curseforge", hash)] != nil {
                provider = "curseforge"
                version = index[imID(provider, hash)] as? NSDictionary
            }
            let entry = NSMutableDictionary()
            entry["filename"] = name
            entry["sha1"] = hash
            entry["enabled"] = !name.lowercased().hasSuffix(".disabled")
            entry["provider"] = provider
            if let version = version {
                entry["version"] = version
            } else {
                unknown.append(hash)
            }
            entries.append(entry)
        }
        if identify && !unknown.isEmpty {
            let api = ModrinthAPI()
            let resolved = api.versions(forFileHashes: unknown)
            // Keep local management available while offline; never call
            // unknown files up-to-date.
            for entry in entries {
                if let hash = entry["sha1"] as? String,
                   let version = resolved?[hash] {
                    entry["version"] = version
                    index[hash] = version
                }
            }
            if let lastError = api.lastError {
                for entry in entries where entry["version"] == nil {
                    entry["lookupError"] = lastError.localizedDescription
                }
            }
        }
        for entry in entries {
            let version = entry["version"] as? NSDictionary
            let project = imString(version?["project_id"])
            let provider = entry["provider"] as? String
            if project.isEmpty { continue }
            let key = imID(provider, project)
            var info = projects[key] as? NSDictionary
            if identify && info == nil {
                info = imAPI(provider).project(forID: project)
                if let info = info { projects[key] = info }
            }
            entry["project"] = info ?? [
                "id": project,
                "provider": provider as Any,
                "contentType": imContentType(directory),
                "title": imString(version?["name"]).isEmpty
                    ? (entry["filename"] as Any) : (version?["name"] as Any),
                "description": "",
                "author": "",
                "imageUrl": "",
            ] as NSDictionary
        }
        if identify {
            objc_sync_enter(InstalledModsManager.self)
            let fresh = NSMutableDictionary(contentsOfFile:
                (imRoot(directory) as NSString)
                    .appendingPathComponent("index.plist"))
                ?? NSMutableDictionary()
            fresh.addEntries(from: index as! [AnyHashable: Any])
            index = fresh
            try? fm.createDirectory(atPath: imRoot(directory),
                                    withIntermediateDirectories: true,
                                    attributes: nil)
            (persistentObject(index) as? NSDictionary)?.write(
                toFile: (imRoot(directory) as NSString)
                    .appendingPathComponent("index.plist"), atomically: true)
            (persistentObject(projects) as? NSDictionary)?.write(
                toFile: (imRoot(directory) as NSString)
                    .appendingPathComponent("projects.plist"), atomically: true)
            objc_sync_exit(InstalledModsManager.self)
        }
        return entries
    }

    @objc(checkUpdates:filters:)
    class func checkUpdates(_ entries: [NSDictionary],
                            filters: [AnyHashable: Any]) -> [NSDictionary] {
        var result = [NSDictionary]()
        var catalog = [String: NSDictionary]()
        for entry in entries {
            let row = entry.mutableCopy() as! NSMutableDictionary
            let project = imString(
                (entry["version"] as? NSDictionary)?["project_id"])
            let provider = entry["provider"] as? String
            if !project.isEmpty {
                let key = imID(provider, project)
                var status = catalog[key]
                let api = imAPI(provider)
                if status == nil {
                    var versions = api.versions(forProject: project,
                                                filters: filters)
                    if let found = versions {
                        versions = ModrinthSearchFilters.versions(
                            found, matchingFilters: filters)
                    }
                    var latest: NSDictionary?
                    let ext = ModrinthSearchFilters.contentType(
                        forFilters: filters) == "mod" ? "jar" : "zip"
                    let sorted = (versions ?? []).sorted {
                        imString($0["date_published"])
                            > imString($1["date_published"])
                    }
                    for version in sorted
                    where !imBool(version["downloadUnavailable"])
                        && ModrinthModInstallation.file(
                            forVersion: version, extension: ext) != nil {
                        latest = version
                        break
                    }
                    status = [
                        "latest": latest ?? NSDictionary(),
                        "error": api.lastError?.localizedDescription ?? "",
                        "checked": versions != nil,
                    ] as NSDictionary
                    catalog[key] = status
                }
                var current = entry["version"] as? NSDictionary
                if current?["dependencies"] == nil {
                    current = api.version(
                        forID: imString(current?["id"]), projectID: project)
                        ?? current
                }
                row["version"] = current
                let statusError = status?["error"] as? String ?? ""
                let message = !statusError.isEmpty
                    ? statusError : api.lastError?.localizedDescription
                if let message = message, !message.isEmpty {
                    row["updateError"] = message
                }
                row["updatesChecked"] = status?["checked"]
                let latest = status?["latest"] as? NSDictionary
                let currentDate = imString(
                    (row["version"] as? NSDictionary)?["date_published"])
                let latestDate = imString(latest?["date_published"])
                let latestID = latest?["id"] as? String
                let currentID = (row["version"] as? NSDictionary)?["id"]
                    as? String
                if let latest = latest, latest.count > 0,
                   !(latestID != nil && latestID == currentID),
                   !currentDate.isEmpty,
                   latestDate.compare(currentDate) == .orderedDescending {
                    row["update"] = latest
                }
                if (latest?.count ?? 0) == 0 && imBool(status?["checked"]) {
                    row["noCompatibleVersion"] = true
                }
            }
            result.append(row)
        }
        return result
    }

    @objc(planForEntries:requested:filters:error:)
    class func plan(forEntries entries: [NSDictionary],
                    requested: [NSDictionary],
                    filters: [AnyHashable: Any]) throws -> [NSDictionary] {
        if imString(filters["mcVersion"]).isEmpty
            || imString(filters["loader"]).isEmpty {
            throw imError("mods.installed.profile_required", nil)
        }
        // Absent flag keeps the old behaviour for any other caller.
        let autoResolve = filters["autoResolveDependencies"] != nil
            ? imBool(filters["autoResolveDependencies"]) : true
        var selected = [String: NSDictionary]()
        var providers = [String: String]()
        var explicit = [String: Any]()
        var pins = [String: String]()
        var disabled = [String: Any]()
        // Installing/enabling a specific mod resolves only that mod and
        // its own required dependencies. Other enabled mods are left
        // alone: an unrelated broken dependency must not block this
        // install. Seeding every enabled mod happens only for the
        // explicit "Resolve dependencies" action, which passes no
        // requested mod. With auto resolve off, only the requested mod
        // is planned and no dependencies are fetched or enabled.
        let scopedToRequested = !requested.isEmpty
        NSLog("[Mods] Dependency resolution scope: %@",
              !autoResolve ? "off"
                  : scopedToRequested ? "requested mod only" : "all enabled mods")
        for entry in autoResolve && !scopedToRequested ? entries : [] {
            let project = imString(
                (entry["version"] as? NSDictionary)?["project_id"])
            let provider = entry["provider"] as? String
            if project.isEmpty || !imBool(entry["enabled"]) { continue }
            let key = imID(provider, project)
            if let existing = selected[key],
               !((existing["id"] as? String)
                    == ((entry["version"] as? NSDictionary)?["id"] as? String)) {
                throw imError("mods.installed.conflict",
                              imProjectName(entries, provider, project))
            }
            var version = entry["version"] as? NSDictionary
            // A stored entry can lack the fields the filters read;
            // refetch it, but keep what we have if the lookup fails
            // instead of failing the whole operation.
            if version?["dependencies"] == nil {
                let api = imAPI(provider)
                version = api.version(forID: imString(version?["id"]),
                                      projectID: project) ?? version
            }
            // Files already on disk are not part of this operation. A
            // leftover from another Minecraft version (a mod with no
            // build for this profile yet) must not block installing
            // something else for every project on every page.
            guard let version = version,
                  !ModrinthSearchFilters.versions(
                    [version], matchingFilters: filters).isEmpty else {
                NSLog("[Mods] Leaving %@ %@ alone: no build for this profile",
                      project, imString(version?["version_number"]))
                continue
            }
            selected[key] = version
            providers[key] = provider
        }
        for request in requested {
            let version = request["version"] as? NSDictionary
            let provider = request["provider"] as? String ?? "modrinth"
            let project = imString(version?["project_id"])
            if project.isEmpty || version == nil
                || ModrinthSearchFilters.versions(
                    [version!], matchingFilters: filters).isEmpty {
                throw imError(
                    "mods.installed.unresolved",
                    imString(version?["name"]).isEmpty
                        ? imProjectName(entries, provider, project)
                        : imString(version?["name"]))
            }
            let key = imID(provider, project)
            selected[key] = version
            explicit[key] = version?["id"]
            providers[key] = provider
            disabled[key] = request["disabled"] ?? false
        }
        // Revisit dependencies after pinned versions replace a candidate.
        // Detect cycles by version ID.
        var visited = Set<String>()
        var queue = autoResolve ? Array(selected.keys) : [String]()
        var steps = 0
        while !queue.isEmpty {
            steps += 1
            if steps > 512 || selected.count > 128 {
                throw imError("mods.installed.conflict", nil)
            }
            let key = queue.removeFirst()
            guard let version = selected[key] else { continue }
            let provider = providers[key]
            if imBool(disabled[key]) { continue }
            let visit = key + ":" + (version["id"] as? String ?? "(null)")
            if visited.contains(visit) { continue }
            visited.insert(visit)
            let deps = version["dependencies"] as? NSArray ?? []
            for depObject in deps {
                guard let dep = depObject as? NSDictionary,
                      (dep["dependency_type"] as? String) == "required"
                else { continue }
                var project = imString(dep["project_id"])
                let pin = imString(dep["version_id"])
                let api = imAPI(provider)
                var candidate: NSDictionary?
                if !pin.isEmpty {
                    candidate = api.version(forID: pin, projectID: project)
                    guard let found = candidate else {
                        throw api.lastError ?? imError(
                            "mods.installed.unresolved",
                            project.isEmpty
                                ? imString(dep["file_name"])
                                : imProjectName(entries, provider, project))
                    }
                    project = imString(found["project_id"])
                }
                if project.isEmpty {
                    throw imError("mods.installed.unresolved",
                                  imString(dep["file_name"]))
                }
                let depKey = imID(provider, project)
                if !pin.isEmpty
                    && ((pins[depKey] != nil && pins[depKey] != pin)
                        || (explicit[depKey] != nil
                            && (explicit[depKey] as? String) != pin)) {
                    throw imError("mods.installed.conflict",
                                  imProjectName(entries, provider, project))
                }
                if !pin.isEmpty { pins[depKey] = pin }
                if candidate == nil {
                    candidate = selected[depKey]
                    if candidate == nil {
                        for entry in entries
                        where (entry["provider"] as? String) == provider
                            && ((entry["version"] as? NSDictionary)?["project_id"]
                                    as? String) == project {
                            candidate = api.version(
                                forID: imString((entry["version"]
                                    as? NSDictionary)?["id"]),
                                projectID: project)
                            break
                        }
                    }
                    if let found = candidate,
                       ModrinthSearchFilters.versions(
                        [found], matchingFilters: filters).isEmpty {
                        candidate = nil
                    }
                    if candidate == nil {
                        let versions = ModrinthSearchFilters.versions(
                            api.versions(forProject: project,
                                         filters: filters) ?? [],
                            matchingFilters: filters).sorted {
                                imString($0["date_published"])
                                    > imString($1["date_published"])
                            }
                        for value in versions
                        where !imBool(value["downloadUnavailable"])
                            && ModrinthModInstallation.jarFile(
                                forVersion: value) != nil {
                            candidate = value
                            break
                        }
                    }
                }
                guard let candidate = candidate,
                      (candidate["project_id"] as? String) == project,
                      !ModrinthSearchFilters.versions(
                        [candidate], matchingFilters: filters).isEmpty else {
                    throw api.lastError ?? imError(
                        "mods.installed.unresolved",
                        imProjectName(entries, provider, project))
                }
                if let pinned = pins[depKey],
                   pinned != (candidate["id"] as? String) {
                    throw imError("mods.installed.conflict",
                                  imProjectName(entries, provider, project))
                }
                if selected[depKey] == nil
                    || (selected[depKey]?["id"] as? String)
                        != (candidate["id"] as? String) {
                    selected[depKey] = candidate
                    providers[depKey] = provider
                    queue.append(depKey)
                }
                // Required dependencies are enabled, including previously
                // disabled files.
                disabled[depKey] = false
            }
        }
        // Check incompatibilities declared by the resolved set, against
        // itself and against mods already enabled on disk.
        // Incompatibilities between other installed mods are not this
        // operation's problem and must not block it.
        var enabledExisting = [String: NSDictionary]()
        if scopedToRequested {
            for entry in entries {
                let project = imString(
                    (entry["version"] as? NSDictionary)?["project_id"])
                if !project.isEmpty && imBool(entry["enabled"]) {
                    enabledExisting[imID(entry["provider"] as? String,
                                         project)] = entry
                }
            }
        }
        for key in autoResolve ? Array(selected.keys) : [] {
            if imBool(disabled[key]) { continue }
            let deps = selected[key]?["dependencies"] as? NSArray ?? []
            for depObject in deps {
                guard let dep = depObject as? NSDictionary,
                      (dep["dependency_type"] as? String) == "incompatible"
                else { continue }
                var project = imString(dep["project_id"])
                let pin = imString(dep["version_id"])
                if project.isEmpty && !pin.isEmpty {
                    project = imString(imAPI(providers[key]).version(
                        forID: pin, projectID: "")?["project_id"])
                }
                let depKey = imID(providers[key], project)
                let clashesSelected = selected[depKey] != nil
                    && !imBool(disabled[depKey])
                    && (pin.isEmpty
                        || pin == (selected[depKey]?["id"] as? String))
                let existing = enabledExisting[depKey]
                let clashesExisting = existing != nil
                    && selected[depKey] == nil
                    && (pin.isEmpty
                        || pin == ((existing?["version"] as? NSDictionary)?["id"]
                                    as? String))
                if clashesSelected || clashesExisting {
                    throw imError("mods.installed.conflict",
                                  imProjectName(entries, providers[key],
                                                project))
                }
            }
        }
        var plan = [NSDictionary]()
        for key in selected.keys.sorted() {
            guard let version = selected[key] else { continue }
            let provider = providers[key]
            var previous = [NSDictionary]()
            for entry in entries
            where (entry["provider"] as? String) == provider
                && ((entry["version"] as? NSDictionary)?["project_id"]
                        as? String) == (version["project_id"] as? String) {
                previous.append(entry)
            }
            let same = previous.count == 1
                && ((previous[0]["version"] as? NSDictionary)?["id"] as? String)
                    == (version["id"] as? String)
                && imBool(previous[0]["enabled"]) == !imBool(disabled[key])
            if !same {
                plan.append([
                    "version": version,
                    "provider": provider as Any,
                    "previous": previous,
                    "disabled": disabled[key] ?? false,
                ] as NSDictionary)
            }
        }
        return plan
    }

    @objc(setEntry:enabled:directory:error:)
    class func setEntry(_ entry: NSDictionary, enabled: Bool,
                        directory: String) throws {
        if ModrinthModInstallation.isInstalling() {
            throw imError("mods.install.busy", nil)
        }
        try imValidEntry(entry, directory)
        let name = entry["filename"] as? String ?? ""
        let target = enabled
            ? (name as NSString).deletingPathExtension
            : name + ".disabled"
        if imBool(entry["enabled"]) == enabled { return }
        try FileManager.default.moveItem(
            atPath: (directory as NSString).appendingPathComponent(name),
            toPath: (directory as NSString).appendingPathComponent(target))
    }

    @objc(removeEntry:directory:error:)
    class func removeEntry(_ entry: NSDictionary,
                           directory: String) throws {
        if ModrinthModInstallation.isInstalling() {
            throw imError("mods.install.busy", nil)
        }
        try imValidEntry(entry, directory)
        let trash = ((imRoot(directory) as NSString)
            .appendingPathComponent("trash") as NSString)
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            atPath: trash, withIntermediateDirectories: true, attributes: nil)
        let filename = entry["filename"] as? String ?? ""
        try FileManager.default.moveItem(
            atPath: (directory as NSString).appendingPathComponent(filename),
            toPath: (trash as NSString).appendingPathComponent(filename))
        if ["amethyst-mcopt-default.jar",
            "amethyst-mcopt-default.jar.disabled"].contains(filename) {
            (["amethyst-mcopt-default.jar": true] as NSDictionary).write(
                toFile: (imRoot(directory) as NSString)
                    .appendingPathComponent("removed-default-mods.plist"),
                atomically: true)
        }
    }

    @objc(recoverDirectory:error:)
    class func recoverDirectory(_ directory: String) throws {
        let fm = FileManager.default
        let root = (imRoot(directory) as NSString)
            .appendingPathComponent("mod-batches")
        for name in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
            let batch = (root as NSString).appendingPathComponent(name)
            guard let journal = NSDictionary(contentsOfFile:
                (batch as NSString).appendingPathComponent("journal.plist"))
            else { continue }
            if !imBool(journal["complete"]) {
                guard let previous = journal["previous"] as? NSArray,
                      let targets = journal["targets"] as? NSArray else {
                    throw imError("mods.install.recovery_error", nil)
                }
                for filenameObject in targets.addingObjects(from: previous as [Any]) {
                    if !imName(filenameObject as? String) {
                        throw imError("mods.install.recovery_error", nil)
                    }
                }
                for filenameObject in previous {
                    let filename = filenameObject as? String ?? ""
                    let data = try Data(contentsOf: URL(fileURLWithPath:
                        ((batch as NSString).appendingPathComponent("backup")
                            as NSString).appendingPathComponent(filename)))
                    try data.write(
                        to: URL(fileURLWithPath: (directory as NSString)
                            .appendingPathComponent(filename)),
                        options: [.atomic])
                }
                for filenameObject in targets
                where !previous.contains(filenameObject) {
                    let filename = filenameObject as? String ?? ""
                    let path = (directory as NSString)
                        .appendingPathComponent(filename)
                    if fm.fileExists(atPath: path) {
                        try fm.removeItem(atPath: path)
                    }
                }
            }
            try fm.removeItem(atPath: batch)
        }
    }

    @objc(commitPlan:payloads:directory:error:)
    class func commitPlan(_ plan: [NSDictionary],
                          payloads: [String: Any],
                          directory: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: directory,
                               withIntermediateDirectories: true,
                               attributes: nil)
        try recoverDirectory(directory)
        var previous = [String]()
        var targets = [String]()
        for item in plan {
            let file = ModrinthModInstallation.jarFile(
                forVersion: item["version"] as? NSDictionary ?? NSDictionary())
            let target = imString(file?["filename"])
                + (imBool(item["disabled"]) ? ".disabled" : "")
            let sha = (file?["hashes"] as? NSDictionary)?["sha1"] as? String
            let data = imPayload(sha.flatMap { payloads[$0] })
            let size = (file?["size"] as? NSNumber)?.uint64Value ?? 0
            if !imName(target) || data == nil
                || UInt64(data!.count) != size
                || imHash(data!) != (sha ?? "").lowercased()
                || targets.contains(target) {
                throw imError("mods.install.name_conflict", target)
            }
            targets.append(target)
            for entryObject in (item["previous"] as? NSArray) ?? [] {
                guard let entry = entryObject as? NSDictionary else { continue }
                try imValidEntry(entry, directory)
                if let filename = entry["filename"] as? String,
                   !previous.contains(filename) {
                    previous.append(filename)
                }
            }
        }
        for target in targets
        where fm.fileExists(atPath: (directory as NSString)
                .appendingPathComponent(target))
            && !previous.contains(target) {
            throw imError("mods.install.name_conflict", target)
        }
        let batch = ((imRoot(directory) as NSString)
            .appendingPathComponent("mod-batches") as NSString)
            .appendingPathComponent(UUID().uuidString)
        let backup = (batch as NSString).appendingPathComponent("backup")
        try fm.createDirectory(atPath: backup,
                               withIntermediateDirectories: true,
                               attributes: nil)
        for name in previous {
            do {
                try fm.copyItem(
                    atPath: (directory as NSString).appendingPathComponent(name),
                    toPath: (backup as NSString).appendingPathComponent(name))
            } catch {
                try? fm.removeItem(atPath: batch)
                throw error
            }
        }
        let journal = NSMutableDictionary()
        journal["previous"] = previous
        journal["targets"] = targets
        journal["complete"] = false
        let journalPath = (batch as NSString)
            .appendingPathComponent("journal.plist")
        if !journal.write(toFile: journalPath, atomically: true) {
            try? fm.removeItem(atPath: batch)
            throw imError("mods.install.recovery_error", nil)
        }
        var ok = true
        var failure: NSError?
        for item in plan {
            let file = ModrinthModInstallation.jarFile(
                forVersion: item["version"] as? NSDictionary ?? NSDictionary())
            let name = imString(file?["filename"])
                + (imBool(item["disabled"]) ? ".disabled" : "")
            let sha = (file?["hashes"] as? NSDictionary)?["sha1"] as? String
            do {
                guard let data = imPayload(sha.flatMap { payloads[$0] }) else {
                    throw imError("mods.install.recovery_error", nil)
                }
                try data.write(
                    to: URL(fileURLWithPath: (directory as NSString)
                        .appendingPathComponent(name)),
                    options: [.atomic])
            } catch {
                failure = error as NSError
                ok = false
                break
            }
        }
        for name in previous where ok && !targets.contains(name) {
            do {
                try fm.removeItem(atPath: (directory as NSString)
                    .appendingPathComponent(name))
            } catch {
                failure = error as NSError
                ok = false
            }
        }
        if ok {
            journal["complete"] = true
            ok = journal.write(toFile: journalPath, atomically: true)
        }
        if !ok && failure == nil {
            failure = imError("mods.install.recovery_error", nil)
        }
        do {
            try recoverDirectory(directory)
        } catch {
            throw error
        }
        if !ok {
            throw failure ?? imError("mods.install.recovery_error", nil)
        }
        let index = NSMutableDictionary(contentsOfFile:
            (imRoot(directory) as NSString).appendingPathComponent("index.plist"))
            ?? NSMutableDictionary()
        for item in plan {
            let file = ModrinthModInstallation.jarFile(
                forVersion: item["version"] as? NSDictionary ?? NSDictionary())
            let hash = (file?["hashes"] as? NSDictionary)?["sha1"] as? String ?? ""
            let key = (item["provider"] as? String) == "curseforge"
                ? imID("curseforge", hash) : hash
            index[key] = item["version"]
        }
        (persistentObject(index) as? NSDictionary)?.write(
            toFile: (imRoot(directory) as NSString)
                .appendingPathComponent("index.plist"), atomically: true)
    }
}
