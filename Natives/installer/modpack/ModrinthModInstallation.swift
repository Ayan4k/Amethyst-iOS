import Foundation
import CommonCrypto

// Swift port of ModrinthModInstallation.m. Same class name, selectors,
// properties, notification name, on-disk layout (.amethyst-modrinth
// index.plist + transactions/ journals), queue payload keys and
// strings. AFURLSessionManager, DownloadQueueManager and the
// getPrefBool C helper stay Objective-C via the bridging header.

let ModrinthModInstallStateDidChangeNotification =
    Notification.Name("ModrinthModInstallStateDidChange")

private var activeInstallation: ModrinthModInstallation?

private func miError(_ key: String) -> NSError {
    return NSError(domain: "ModrinthInstallation", code: 1, userInfo: [
        NSLocalizedDescriptionKey: NSLocalizedString(key, comment: ""),
    ])
}

private func miFileName(_ name: Any?, _ ext: String) -> Bool {
    guard let name = name as? String, !name.isEmpty else { return false }
    return (name as NSString).pathExtension.lowercased() == ext
        && !name.contains("/") && !name.contains("\\") && !name.hasPrefix(".")
}

private func miLocalName(_ name: Any?, _ ext: String) -> Bool {
    if miFileName(name, ext) { return true }
    guard let name = name as? String, name.hasSuffix(".disabled") else {
        return false
    }
    return miFileName((name as NSString).deletingPathExtension, ext)
}

private func miHash(_ data: Data) -> String {
    var context = CC_SHA1_CTX()
    CC_SHA1_Init(&context)
    data.withUnsafeBytes { bytes in
        var remaining = data.count
        var offset = 0
        while remaining > 0 {
            let count = min(remaining, Int(UInt32.max))
            CC_SHA1_Update(&context,
                           bytes.baseAddress!.advanced(by: offset),
                           CC_LONG(count))
            offset += count
            remaining -= count
        }
    }
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
    CC_SHA1_Final(&digest, &context)
    return digest.map { String(format: "%02x", $0) }.joined()
}

private func miIdentity(_ version: NSDictionary,
                        _ projectID: String?) -> NSDictionary {
    let identity = NSMutableDictionary()
    for key in ["id", "name", "version_number", "date_published",
                "project_id", "provider"] {
        if let value = version[key] as? String {
            identity[key] = value
        }
    }
    for key in ["dependencies", "game_versions", "loaders", "files"] {
        if let value = version[key] as? NSArray {
            identity[key] = InstalledModsManager.persistentObject(value)
        }
    }
    if let projectID = projectID {
        identity["project_id"] = projectID
    }
    return identity
}

// A CurseForge file carries one URL, and for files the author will not
// let the API hand out, the app builds the CDN path itself and keeps
// every host as a candidate. The file only lives on one of them, so a
// 403/404 means "try the next one", not "give up".
private func miCandidateURLs(_ file: NSDictionary) -> [String] {
    var values = [String]()
    if let single = file["url"] as? String, !single.isEmpty {
        values.append(single)
    }
    if let list = file["urls"] as? NSArray {
        for value in list {
            if let value = value as? String, !value.isEmpty,
               !values.contains(value) {
                values.append(value)
            }
        }
    }
    var https = [String]()
    for value in values {
        let url = URL(string: value)
        if url?.scheme?.lowercased() == "https",
           !(url?.host ?? "").isEmpty {
            https.append(value)
        }
    }
    return https
}

private func miMissingFileStatus(_ response: URLResponse?) -> Bool {
    guard let response = response as? HTTPURLResponse else { return false }
    return response.statusCode == 403 || response.statusCode == 404
}

private func miBool(_ value: Any?) -> Bool {
    if let number = value as? NSNumber { return number.boolValue }
    if let string = value as? NSString { return string.boolValue }
    return false
}

@objc(ModrinthModInstallation)
class ModrinthModInstallation: NSObject {

    @objc var provider: String!
    @objc private(set) var modsDirectory: String!
    @objc private(set) var projectID: String!
    @objc private(set) var installedVersions: [NSDictionary] = []
    @objc private(set) var installingVersion: NSDictionary?
    // Implicitly unwrapped like the unannotated original: nil until an
    // install starts, read directly by the download UI while busy.
    @objc private(set) var progress: NSProgress!
    @objc private(set) var error: NSError?
    @objc private(set) var checking: Bool = false
    @objc private(set) var busy: Bool = false
    @objc private(set) var verifying: Bool = false
    @objc var stateChanged: (() -> Void)?

    private var manager: AFURLSessionManager!
    private var task: URLSessionDataTask?
    private var generation: UInt = 0
    private var dependencyPlan: [NSDictionary]?
    private var dependencyPayloads: NSMutableDictionary?
    private var dependencyIndex: Int = 0
    private var dependencyStage: String?

    @objc class func isInstalling() -> Bool {
        return activeInstallation != nil
    }

    @objc(recoverDirectory:error:)
    class func recoverDirectory(_ directory: String) throws {
        if activeInstallation?.modsDirectory
            == (directory as NSString).standardizingPath {
            return
        }
        let installation = ModrinthModInstallation()
        installation.modsDirectory = (directory as NSString).standardizingPath
        try installation.recoverTransactions()
        if (directory as NSString).lastPathComponent == "mods" {
            try InstalledModsManager.recoverDirectory(directory)
        }
    }

    @objc(installationForDirectory:projectID:)
    class func installation(forDirectory directory: String,
                            projectID: String) -> ModrinthModInstallation {
        return installation(forDirectory: directory, projectID: projectID,
                            provider: "modrinth")
    }

    @objc(installationForDirectory:projectID:provider:)
    class func installation(forDirectory directory: String,
                            projectID: String,
                            provider: String) -> ModrinthModInstallation {
        let directory = (directory as NSString).standardizingPath
        if let active = activeInstallation,
           active.modsDirectory == directory,
           active.projectID == projectID,
           active.provider == provider {
            return active
        }
        let installation = ModrinthModInstallation(
            directory: directory, projectID: projectID,
            sessionConfiguration: .default)
        installation.provider = provider
        return installation
    }

    @objc(initWithDirectory:projectID:sessionConfiguration:)
    init(directory: String, projectID: String,
         sessionConfiguration configuration: URLSessionConfiguration) {
        super.init()
        self.modsDirectory = (directory as NSString).standardizingPath
        self.projectID = projectID
        self.provider = "modrinth"
        self.installedVersions = []
        configuration.timeoutIntervalForRequest = 60
        self.manager = AFURLSessionManager(sessionConfiguration: configuration)
        self.manager.responseSerializer = AFHTTPResponseSerializer()
    }

    // [ModrinthModInstallation new] in recoverDirectory: above.
    override init() {
        super.init()
    }

    deinit {
        manager?.invalidateSessionCancelingTasks(true, resetSession: false)
    }

    @objc(jarFileForVersion:)
    class func jarFile(forVersion version: NSDictionary) -> NSDictionary? {
        return file(forVersion: version, extension: "jar")
    }

    @objc(fileForVersion:extension:)
    class func file(forVersion version: NSDictionary,
                    extension ext: String) -> NSDictionary? {
        var first: NSDictionary?
        guard let files = version["files"] as? NSArray else { return nil }
        for fileObject in files {
            guard let file = fileObject as? NSDictionary,
                  miFileName(file["filename"], ext) else { continue }
            if ["sources-jar", "javadoc-jar", "dev-jar"].contains(
                file["file_type"] as? String ?? "") {
                continue
            }
            if let primary = file["primary"] as? NSNumber,
               primary.boolValue {
                return file
            }
            if first == nil { first = file }
        }
        return first
    }

    @objc(sha1ForFile:error:)
    class func sha1(forFile path: String) throws -> String {
        let data = try Data(contentsOf: URL(fileURLWithPath: path),
                            options: [.mappedIfSafe])
        return miHash(data)
    }

    private var fileExtension: String {
        return ["resourcepacks", "shaderpacks"].contains(
            (modsDirectory as NSString).lastPathComponent) ? "zip" : "jar"
    }

    private var stateDirectory: String {
        let root = ((modsDirectory as NSString).deletingLastPathComponent
            as NSString).appendingPathComponent(".amethyst-modrinth")
        return fileExtension == "jar" ? root
            : (root as NSString).appendingPathComponent(
                (modsDirectory as NSString).lastPathComponent)
    }

    private func identityKey(_ hash: String) -> String {
        return provider == "modrinth" ? hash
            : String(format: "%@:%@", provider ?? "(null)", hash)
    }

    private func changed() { stateChanged?() }

    // A journal keeps the previous JARs recoverable if the app stops
    // during replacement.
    private func recoverTransactions() throws {
        let fm = FileManager.default
        let root = (stateDirectory as NSString)
            .appendingPathComponent("transactions")
        for name in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
            let transaction = (root as NSString).appendingPathComponent(name)
            guard let journal = NSDictionary(contentsOfFile:
                (transaction as NSString)
                    .appendingPathComponent("journal.plist")) else { continue }
            if !miBool(journal["complete"]) {
                let target = journal["target"]
                let previous = journal["previous"] as? NSArray
                guard miLocalName(target, fileExtension),
                      let previous = previous else {
                    throw miError("mods.install.recovery_error")
                }
                for filenameObject in previous {
                    guard miLocalName(filenameObject, fileExtension),
                          let filename = filenameObject as? String else {
                        throw miError("mods.install.recovery_error")
                    }
                    let backup = ((transaction as NSString)
                        .appendingPathComponent("backup") as NSString)
                        .appendingPathComponent(filename)
                    let data = try Data(contentsOf: URL(fileURLWithPath: backup))
                    try data.write(
                        to: URL(fileURLWithPath: (modsDirectory as NSString)
                            .appendingPathComponent(filename)),
                        options: [.atomic])
                }
                if !previous.contains(target as Any) {
                    let path = (modsDirectory as NSString)
                        .appendingPathComponent(target as? String ?? "")
                    if fm.fileExists(atPath: path) {
                        try fm.removeItem(atPath: path)
                    }
                }
            }
            try fm.removeItem(atPath: transaction)
        }
    }

    @objc(inspectWithVersions:)
    func inspect(withVersions versions: [NSDictionary]) {
        if busy || checking { return }
        checking = true
        error = nil
        generation += 1
        let generation = self.generation
        changed()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var error: NSError?
            let fm = FileManager.default
            var installed = [NSDictionary]()
            let identities = NSMutableDictionary(contentsOfFile:
                (stateDirectory as NSString)
                    .appendingPathComponent("index.plist"))
                ?? NSMutableDictionary()
            for version in versions {
                let files = version["files"] as? NSArray ?? []
                for fileObject in files {
                    guard let file = fileObject as? NSDictionary,
                          let hashes = file["hashes"] as? NSDictionary
                    else { continue }
                    if let hash = hashes["sha1"] as? String {
                        identities[identityKey(hash.lowercased())] =
                            miIdentity(version, projectID)
                    }
                }
            }
            var localFiles = [String: [String]]()
            var unknown = [String]()
            do {
                try recoverTransactions()
            } catch let recoverError {
                error = recoverError as NSError
            }
            if error == nil && fm.fileExists(atPath: modsDirectory) {
                let names: [String]
                do {
                    names = try fm.contentsOfDirectory(atPath: modsDirectory)
                } catch let listError {
                    error = listError as NSError
                    names = []
                }
                for filename in names {
                    if !miLocalName(filename, fileExtension) { continue }
                    let path = (modsDirectory as NSString)
                        .appendingPathComponent(filename)
                    let attrs = try? fm.attributesOfItem(atPath: path)
                    if (attrs?[.type] as? FileAttributeType) != .typeRegular {
                        continue
                    }
                    let hash: String
                    do {
                        hash = try ModrinthModInstallation.sha1(forFile: path)
                    } catch let hashError {
                        error = hashError as NSError
                        break
                    }
                    localFiles[hash, default: []].append(filename)
                    if identities[identityKey(hash)] == nil
                        && !unknown.contains(hash) {
                        unknown.append(hash)
                    }
                }
            }
            if error == nil && !unknown.isEmpty && provider == "modrinth" {
                let api = ModrinthAPI()
                let resolved = api.versions(forFileHashes: unknown)
                error = api.lastError
                for (hash, version) in resolved ?? [:] {
                    identities[hash] = miIdentity(version, nil)
                }
            }
            for (hash, filenames) in localFiles {
                guard let identity = identities[identityKey(hash)]
                        as? NSDictionary,
                      (identity["project_id"] as? String) == projectID
                else { continue }
                for filename in filenames {
                    installed.append([
                        "filename": filename,
                        "sha1": hash,
                        "version": identity,
                    ] as NSDictionary)
                }
            }
            if error == nil {
                try? fm.createDirectory(atPath: stateDirectory,
                                        withIntermediateDirectories: true,
                                        attributes: nil)
                identities.write(
                    toFile: (stateDirectory as NSString)
                        .appendingPathComponent("index.plist"),
                    atomically: true)
            }
            DispatchQueue.main.async { [self] in
                if generation != self.generation { return }
                checking = false
                installedVersions = installed
                self.error = error
                changed()
            }
        }
    }

    private func commitData(_ data: Data, file: NSDictionary) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: modsDirectory,
                               withIntermediateDirectories: true,
                               attributes: nil)
        try recoverTransactions()
        let filename = file["filename"] as? String ?? ""
        let destination = (modsDirectory as NSString)
            .appendingPathComponent(filename)
        var previous = [String]()
        for entry in installedVersions {
            let old = entry["filename"] as? String ?? ""
            let sha = try ModrinthModInstallation.sha1(
                forFile: (modsDirectory as NSString)
                    .appendingPathComponent(old))
            if sha != (entry["sha1"] as? String) {
                throw miError("mods.install.changed_file")
            }
            previous.append(old)
        }
        if fm.fileExists(atPath: destination)
            && !previous.contains(filename) {
            throw miError("mods.install.name_conflict")
        }
        let transaction = ((stateDirectory as NSString)
            .appendingPathComponent("transactions") as NSString)
            .appendingPathComponent(UUID().uuidString)
        let backup = (transaction as NSString).appendingPathComponent("backup")
        try fm.createDirectory(atPath: backup,
                               withIntermediateDirectories: true,
                               attributes: nil)
        for old in previous {
            do {
                try fm.copyItem(
                    atPath: (modsDirectory as NSString)
                        .appendingPathComponent(old),
                    toPath: (backup as NSString).appendingPathComponent(old))
            } catch {
                try? fm.removeItem(atPath: transaction)
                throw error
            }
        }
        let journal = NSMutableDictionary()
        journal["target"] = filename
        journal["previous"] = previous
        journal["complete"] = false
        let journalPath = (transaction as NSString)
            .appendingPathComponent("journal.plist")
        if !journal.write(toFile: journalPath, atomically: true) {
            try? fm.removeItem(atPath: transaction)
            throw miError("mods.install.recovery_error")
        }
        var success = true
        var failure: NSError?
        do {
            try data.write(to: URL(fileURLWithPath: destination),
                           options: [.atomic])
        } catch {
            failure = error as NSError
            success = false
        }
        for old in previous where success && old != filename {
            do {
                try fm.removeItem(atPath: (modsDirectory as NSString)
                    .appendingPathComponent(old))
            } catch {
                failure = error as NSError
                success = false
            }
        }
        if success {
            journal["complete"] = true
            success = journal.write(toFile: journalPath, atomically: true)
            if !success {
                failure = miError("mods.install.recovery_error")
            }
        }
        do {
            try recoverTransactions()
        } catch let recoveryError {
            if !success { failure = recoveryError as NSError }
        }
        if !success {
            throw failure ?? miError("mods.install.recovery_error")
        }
    }

    @objc(installVersionNow:)
    func installVersionNow(_ version: NSDictionary) {
        if busy || checking { return }
        if activeInstallation != nil {
            error = miError("mods.install.busy")
            changed()
            return
        }
        let file = ModrinthModInstallation.file(forVersion: version,
                                                extension: fileExtension)
        let hashes = file?["hashes"] as? NSDictionary ?? NSDictionary()
        let hash = hashes["sha1"] as? String
        let candidates = file != nil ? miCandidateURLs(file!) : []
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        let size = (file?["size"] as? NSNumber)?.int64Value ?? 0
        if miBool(version["downloadUnavailable"]) || file == nil
            || candidates.isEmpty || hash == nil || hash!.count != 40
            || hash!.rangeOfCharacter(from: hex.inverted) != nil
            || !(file?["size"] is NSNumber) || size <= 0
            || !(version["id"] is String)
            || (version["id"] as? String ?? "").isEmpty
            || ((version["project_id"] is String)
                && (version["project_id"] as? String) != projectID) {
            error = miError("content.download.unavailable")
            changed()
            return
        }
        let fileDict = file!
        let hashString = hash!
        error = nil
        busy = true
        verifying = false
        installingVersion = version
        progress = NSProgress(totalUnitCount: size)
        activeInstallation = self
        NotificationCenter.default.post(
            name: ModrinthModInstallStateDidChangeNotification, object: self)
        changed()
        func attempt(_ index: Int) {
            var request = URLRequest(url: URL(string: candidates[index])!)
            request.setValue(
                "AngelAuraAmethyst/1.0 (https://github.com/AngelAuraMC/Amethyst-iOS)",
                forHTTPHeaderField: "User-Agent")
            task = manager.dataTask(
                with: request, uploadProgress: nil,
                downloadProgress: { [self] downloadProgress in
                    DispatchQueue.main.async { [self] in
                        if !busy || verifying { return }
                        progress.completedUnitCount = min(
                            downloadProgress.completedUnitCount,
                            progress.totalUnitCount)
                        changed()
                    }
                },
                completionHandler: { [self] response, object, downloadError in
                    let cancelled = progress.isCancelled
                    let missing = miMissingFileStatus(response)
                    // the file only lives on one CDN host, so a 403/404
                    // or a dropped connection means this candidate is
                    // the wrong host, not that the file is gone
                    if !cancelled && (missing || downloadError != nil)
                        && index + 1 < candidates.count {
                        DispatchQueue.main.async { [self] in
                            if !busy || verifying { return }
                            progress.completedUnitCount = 0
                            attempt(index + 1)
                        }
                        return
                    }
                    verifying = true
                    changed()
                    DispatchQueue.global(qos: .userInitiated).async { [self] in
                        var error = downloadError as NSError?
                        let data = object as? Data
                        if cancelled {
                            error = NSError(domain: NSURLErrorDomain,
                                            code: NSURLErrorCancelled,
                                            userInfo: nil)
                        } else if missing {
                            error = miError("content.download.unavailable")
                        } else if error == nil
                            && (UInt64(data?.count ?? 0)
                                    != (fileDict["size"] as? NSNumber)?
                                        .uint64Value
                                || miHash(data ?? Data())
                                    != hashString.lowercased()) {
                            error = miError("mods.install.hash_error")
                        }
                        if error == nil, let data = data {
                            do {
                                try commitData(data, file: fileDict)
                            } catch let commitError {
                                error = commitError as NSError
                            }
                        }
                        DispatchQueue.main.async { [self] in
                            busy = false
                            verifying = false
                            task = nil
                            self.error = error
                            if error == nil {
                                progress.completedUnitCount =
                                    progress.totalUnitCount
                                let identity = miIdentity(version, projectID)
                                installedVersions = [[
                                    "filename": fileDict["filename"] as Any,
                                    "sha1": hashString.lowercased(),
                                    "version": identity,
                                ] as NSDictionary]
                                let indexDict = NSMutableDictionary(
                                    contentsOfFile: (stateDirectory as NSString)
                                        .appendingPathComponent("index.plist"))
                                    ?? NSMutableDictionary()
                                indexDict[identityKey(hashString.lowercased())]
                                    = identity
                                indexDict.write(
                                    toFile: (stateDirectory as NSString)
                                        .appendingPathComponent("index.plist"),
                                    atomically: true)
                            }
                            if activeInstallation === self {
                                activeInstallation = nil
                            }
                            NotificationCenter.default.post(
                                name: ModrinthModInstallStateDidChangeNotification,
                                object: self)
                            changed()
                        }
                    }
                })
            task?.resume()
        }
        attempt(0)
    }

    // Every install goes through the global download queue: it runs in
    // order behind whatever is already downloading (a version, a
    // modpack, another mod) and keeps going while the player browses
    // other screens, instead of failing with "busy" or tying the
    // download to this screen.
    @objc(installVersion:)
    func installVersion(_ version: NSDictionary) {
        enqueueInstall(withMode: "install", version: version,
                       filters: nil, title: nil)
    }

    @objc(installVersion:resolvingDependenciesWithFilters:)
    func installVersion(_ version: NSDictionary,
                        resolvingDependenciesWithFilters filters: [AnyHashable: Any]) {
        enqueueInstall(withMode: "installDeps", version: version,
                       filters: filters, title: nil)
    }

    @objc(resolveDependenciesWithFilters:)
    func resolveDependencies(withFilters filters: [AnyHashable: Any]) {
        // The Installed tab button is an explicit request, so it
        // resolves even when automatic resolution during installs is
        // turned off.
        enqueueInstall(withMode: "resolveDeps", version: nil,
                       filters: filters, title: nil)
    }

    @objc(enableVersion:resolvingDependenciesWithFilters:)
    func enableVersion(_ version: NSDictionary,
                       resolvingDependenciesWithFilters filters: [AnyHashable: Any]) {
        enqueueInstall(withMode: "enableDeps", version: version,
                       filters: filters, title: nil)
    }

    // "Install anyway": plan only this version, skipping dependency
    // resolution.
    @objc(installVersionWithoutResolvingDependencies:filters:)
    func installVersionWithoutResolvingDependencies(
        _ version: NSDictionary, filters: [AnyHashable: Any]) {
        NSLog("[Mods] Install anyway: skipping dependency resolution for %@",
              version["name"] as? String
                  ?? version["version_number"] as? String
                  ?? version["id"] as? String ?? "")
        enqueueInstall(withMode: "installAnyway", version: version,
                       filters: filters, title: nil)
    }

    @objc(enableVersionWithoutResolvingDependencies:filters:)
    func enableVersionWithoutResolvingDependencies(
        _ version: NSDictionary, filters: [AnyHashable: Any]) {
        NSLog("[Mods] Enable anyway: skipping dependency resolution for %@",
              version["name"] as? String
                  ?? version["version_number"] as? String
                  ?? version["id"] as? String ?? "")
        enqueueInstall(withMode: "enableAnyway", version: version,
                       filters: filters, title: nil)
    }

    // Queue entry point used by DownloadQueueManager to resume/retry a
    // persisted install after an app restart. Payload carries directory,
    // projectID, provider, version, filters and mode.
    @objc(enqueueQueuedInstallWithPayload:title:)
    class func enqueueQueuedInstall(withPayload payload: NSDictionary,
                                    title: String?) {
        let installation = installation(
            forDirectory: payload["directory"] as? String ?? "",
            projectID: payload["projectID"] as? String ?? "",
            provider: payload["provider"] as? String ?? "modrinth")
        installation.enqueueInstall(
            withMode: payload["mode"] as? String ?? "",
            version: payload["version"] as? NSDictionary,
            filters: payload["filters"] as? [AnyHashable: Any],
            title: title)
    }

    private func runInstall(withMode mode: String,
                            version: NSDictionary?,
                            filters: [AnyHashable: Any]?) {
        if mode == "install" || fileExtension != "jar" {
            installVersionNow(version ?? NSDictionary())
        } else if mode == "installDeps" {
            startDependencyOperation(
                version, filters: filters,
                resolveDependencies: getPrefBool(
                    "general.auto_resolve_dependencies"))
        } else if mode == "resolveDeps" {
            startDependencyOperation(nil, filters: filters,
                                     resolveDependencies: true)
        } else if mode == "enableDeps" {
            var context = filters ?? [:]
            context["enableRequested"] = true
            startDependencyOperation(
                version, filters: context,
                resolveDependencies: getPrefBool(
                    "general.auto_resolve_dependencies"))
        } else if mode == "enableAnyway" {
            var context = filters ?? [:]
            context["enableRequested"] = true
            startDependencyOperation(version, filters: context,
                                     resolveDependencies: false)
        } else { // installAnyway
            startDependencyOperation(version, filters: filters,
                                     resolveDependencies: false)
        }
    }

    @objc(enqueueInstallWithMode:version:filters:title:)
    func enqueueInstall(withMode mode: String,
                        version: NSDictionary?,
                        filters: [AnyHashable: Any]?,
                        title: String?) {
        var title = title
        if (title ?? "").isEmpty {
            title = version?["name"] as? String
                ?? version?["version_number"] as? String
                ?? version?["id"] as? String ?? projectID
            if version == nil {
                title = NSLocalizedString("mods.installed.dependencies",
                                          comment: "")
            }
        }
        let payload = NSMutableDictionary()
        payload["type"] = "mod"
        payload["directory"] = modsDirectory ?? ""
        payload["projectID"] = projectID ?? ""
        payload["provider"] = provider ?? "modrinth"
        payload["mode"] = mode
        payload["dedupeKey"] = String(
            format: "%@|%@|%@|%@", modsDirectory ?? "(null)",
            projectID ?? "(null)", version?["id"] as? String ?? "", mode)
        if let version = version { payload["version"] = version }
        if let filters = filters { payload["filters"] = filters }
        let job = DownloadQueueManager.shared().enqueueJob(
            withTitle: title ?? "",
            subtitle: (modsDirectory as NSString?)?.lastPathComponent,
            kind: "mod",
            start: { [self] job in
                // Report the outcome from the installer's own
                // state-change notification: it fires when the install
                // starts (busy) and again when it finishes, fails or
                // is cancelled.
                var started = false
                var observer: NSObjectProtocol?
                observer = NotificationCenter.default.addObserver(
                    forName: ModrinthModInstallStateDidChangeNotification,
                    object: self, queue: .main) { [self] _ in
                    if !started || busy { return }
                    if let observer = observer {
                        NotificationCenter.default.removeObserver(observer)
                    }
                    if error?.code == NSURLErrorCancelled
                        && error?.domain == NSURLErrorDomain {
                        DownloadQueueManager.shared().cancelJob(job)
                    } else if let error = error {
                        DownloadQueueManager.shared().failJob(
                            job, message: error.localizedDescription)
                    } else {
                        DownloadQueueManager.shared().finishJob(job)
                    }
                }
                // The installer may still be inspecting local files when
                // its turn comes; wait for that instead of failing.
                func attempt(_ tries: Int) {
                    if (busy || checking) && tries < 120 {
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 0.5) { attempt(tries + 1) }
                        return
                    }
                    started = true
                    runInstall(withMode: mode, version: version,
                               filters: filters)
                    if !busy {
                        // Rejected before starting (unavailable file,
                        // another install outside the queue): no
                        // notification is coming.
                        if let observer = observer {
                            NotificationCenter.default.removeObserver(observer)
                        }
                        DownloadQueueManager.shared().failJob(
                            job,
                            message: error?.localizedDescription
                                ?? NSLocalizedString("mods.install.busy",
                                                     comment: ""))
                    }
                }
                attempt(0)
            },
            cancel: { [self] _, wasActive in
                // A queued job sharing this installer with the running
                // one must not cancel the download that is actually
                // running.
                if wasActive { cancel() }
            },
            retry: {
                ModrinthModInstallation.enqueueQueuedInstall(
                    withPayload: payload, title: title)
            },
            retryPayload: payload)
        job.progressProvider = { [self] in progress }
    }

    private func startDependencyOperation(
        _ version: NSDictionary?, filters: [AnyHashable: Any]?,
        resolveDependencies: Bool) {
        var context = filters ?? [:]
        context["autoResolveDependencies"] = resolveDependencies
        let filters = context
        NSLog("[Mods] Auto resolve dependencies: %@",
              resolveDependencies ? "on" : "off")
        if busy || checking { return }
        if activeInstallation != nil {
            error = miError("mods.install.busy")
            changed()
            return
        }
        busy = true
        checking = true
        verifying = false
        error = nil
        installingVersion = version ?? [
            "version_number": NSLocalizedString(
                "mods.installed.dependencies", comment: ""),
        ] as NSDictionary
        progress = NSProgress(totalUnitCount: 0)
        activeInstallation = self
        NotificationCenter.default.post(
            name: ModrinthModInstallStateDidChangeNotification, object: self)
        changed()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var error: NSError?
            var entries: [NSDictionary]?
            do {
                entries = try InstalledModsManager.entries(
                    inDirectory: modsDirectory, identify: true)
            } catch let entriesError {
                error = entriesError as NSError
            }
            var disabled = false
            for entry in entries ?? [] {
                let entryVersion = entry["version"] as? NSDictionary
                if (entryVersion?["project_id"] as? String) == projectID
                    && (entry["provider"] as? String) == provider {
                    disabled = disabled || !miBool(entry["enabled"])
                }
            }
            if miBool(filters["enableRequested"]) { disabled = false }
            let requested: [NSDictionary] = version != nil
                ? [[
                    "version": version as Any,
                    "provider": provider as Any,
                    "disabled": disabled,
                ] as NSDictionary]
                : []
            var plan: [NSDictionary]?
            if let entries = entries {
                do {
                    plan = try InstalledModsManager.plan(
                        forEntries: entries, requested: requested,
                        filters: filters)
                } catch let planError {
                    error = planError as NSError
                }
            }
            DispatchQueue.main.async { [self] in
                checking = false
                if error != nil || progress.isCancelled {
                    finishDependencyOperation(
                        error ?? NSError(domain: NSURLErrorDomain,
                                         code: NSURLErrorCancelled,
                                         userInfo: nil))
                    return
                }
                dependencyPlan = plan
                dependencyIndex = 0
                dependencyPayloads = NSMutableDictionary()
                dependencyStage = (NSTemporaryDirectory() as NSString)
                    .appendingPathComponent(
                        "amethyst-mod-download-" + UUID().uuidString)
                do {
                    try FileManager.default.createDirectory(
                        atPath: dependencyStage!,
                        withIntermediateDirectories: true, attributes: nil)
                } catch let stageError {
                    finishDependencyOperation(stageError as NSError)
                    return
                }
                var total: Int64 = 0
                for item in plan ?? [] {
                    let file = ModrinthModInstallation.jarFile(
                        forVersion: item["version"] as? NSDictionary
                            ?? NSDictionary())
                    total += (file?["size"] as? NSNumber)?.int64Value ?? 0
                }
                progress.totalUnitCount = total
                downloadNextDependency()
            }
        }
    }

    private func downloadNextDependency() {
        if progress.isCancelled {
            finishDependencyOperation(NSError(
                domain: NSURLErrorDomain, code: NSURLErrorCancelled,
                userInfo: nil))
            return
        }
        if dependencyIndex == (dependencyPlan?.count ?? 0) {
            verifying = true
            changed()
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var error: NSError?
                if let plan = dependencyPlan, !plan.isEmpty {
                    do {
                        try InstalledModsManager.commitPlan(
                            plan,
                            payloads: dependencyPayloads
                                as? [String: Any] ?? [:],
                            directory: modsDirectory)
                    } catch let commitError {
                        error = commitError as NSError
                    }
                }
                DispatchQueue.main.async { [self] in
                    finishDependencyOperation(error)
                }
            }
            return
        }
        guard let item = dependencyPlan?[dependencyIndex] else { return }
        let version = item["version"] as? NSDictionary ?? NSDictionary()
        let file = ModrinthModInstallation.jarFile(forVersion: version)
        let hash = (file?["hashes"] as? NSDictionary)?["sha1"] as? String
        let candidates = file != nil ? miCandidateURLs(file!) : []
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        if file == nil || miBool(version["downloadUnavailable"])
            || candidates.isEmpty || hash == nil || hash!.count != 40
            || hash!.rangeOfCharacter(from: hex.inverted) != nil
            || ((file?["size"] as? NSNumber)?.int64Value ?? 0) <= 0 {
            finishDependencyOperation(miError("content.download.unavailable"))
            return
        }
        let fileDict = file!
        let hashString = hash!
        // Reactivating a verified local file needs no download. It still
        // participates in the batch journal.
        for entryObject in (item["previous"] as? NSArray) ?? [] {
            guard let entry = entryObject as? NSDictionary else { continue }
            if (entry["sha1"] as? String) == hashString.lowercased() {
                let data = try? Data(contentsOf: URL(fileURLWithPath:
                    (modsDirectory as NSString).appendingPathComponent(
                        entry["filename"] as? String ?? "")),
                    options: [.mappedIfSafe])
                if let data = data,
                   UInt64(data.count)
                    == (fileDict["size"] as? NSNumber)?.uint64Value,
                   miHash(data) == hashString.lowercased() {
                    let path = (dependencyStage! as NSString)
                        .appendingPathComponent(hashString)
                    do {
                        try data.write(to: URL(fileURLWithPath: path),
                                       options: [.atomic])
                    } catch let stageError {
                        finishDependencyOperation(stageError as NSError)
                        return
                    }
                    dependencyPayloads?[hashString] = path
                    progress.completedUnitCount += Int64(data.count)
                    dependencyIndex += 1
                    downloadNextDependency()
                    return
                }
            }
        }
        installingVersion = version
        changed()
        let completed = progress.completedUnitCount
        func attempt(_ index: Int) {
            var request = URLRequest(url: URL(string: candidates[index])!)
            request.setValue(
                "AngelAuraAmethyst/1.0 (https://github.com/AngelAuraMC/Amethyst-iOS)",
                forHTTPHeaderField: "User-Agent")
            task = manager.dataTask(
                with: request, uploadProgress: nil,
                downloadProgress: { [self] downloadProgress in
                    DispatchQueue.main.async { [self] in
                        if busy && !verifying {
                            progress.completedUnitCount = completed + min(
                                downloadProgress.completedUnitCount,
                                (fileDict["size"] as? NSNumber)?.int64Value ?? 0)
                            changed()
                        }
                    }
                },
                completionHandler: { [self] response, object, downloadError in
                    let data = object as? Data
                    let missing = miMissingFileStatus(response)
                    if !progress.isCancelled
                        && (missing || downloadError != nil)
                        && index + 1 < candidates.count {
                        DispatchQueue.main.async { [self] in
                            if !busy || verifying { return }
                            progress.completedUnitCount = completed
                            attempt(index + 1)
                        }
                        return
                    }
                    DispatchQueue.global(qos: .userInitiated).async { [self] in
                        var error = downloadError as NSError?
                        if error == nil && missing {
                            error = miError("content.download.unavailable")
                        } else if error == nil
                            && (UInt64(data?.count ?? 0)
                                    != (fileDict["size"] as? NSNumber)?
                                        .uint64Value
                                || miHash(data ?? Data())
                                    != hashString.lowercased()) {
                            error = miError("mods.install.hash_error")
                        }
                        let path = (dependencyStage! as NSString)
                            .appendingPathComponent(hashString)
                        if error == nil, let data = data {
                            do {
                                try data.write(
                                    to: URL(fileURLWithPath: path),
                                    options: [.atomic])
                            } catch let writeError {
                                error = writeError as NSError
                            }
                        }
                        DispatchQueue.main.async { [self] in
                            if let error = error {
                                finishDependencyOperation(error)
                                return
                            }
                            dependencyPayloads?[hashString] = path
                            progress.completedUnitCount =
                                completed + Int64(data?.count ?? 0)
                            dependencyIndex += 1
                            downloadNextDependency()
                        }
                    }
                })
            task?.resume()
        }
        attempt(0)
    }

    private func finishDependencyOperation(_ error: NSError?) {
        busy = false
        checking = false
        verifying = false
        task = nil
        self.error = error
        dependencyPayloads = nil
        dependencyPlan = nil
        if let dependencyStage = dependencyStage {
            try? FileManager.default.removeItem(atPath: dependencyStage)
        }
        dependencyStage = nil
        if activeInstallation === self {
            activeInstallation = nil
        }
        NotificationCenter.default.post(
            name: ModrinthModInstallStateDidChangeNotification, object: self)
        changed()
        if error == nil {
            inspect(withVersions: [])
        }
    }

    @objc func cancel() {
        progress?.cancel()
        task?.cancel()
    }
}
