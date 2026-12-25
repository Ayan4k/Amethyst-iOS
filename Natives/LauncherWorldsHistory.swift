// LauncherWorldsHistory.swift
//
// Swift conversion of LauncherWorldsHistory.m (main @ 83c3d0d).
// Quick Launch, worlds screen (export/import), crash history and the
// storage warning/usage screens. Class names and Objective-C selectors
// are preserved (@objc), including the three view controllers the
// original resolved by name at runtime.

import UIKit
import UniformTypeIdentifiers

private func AMEHomePath() -> String {
    if let home = getenv("AME_HOME") {
        return String(cString: home)
    }
    return NSHomeDirectory()
}

private func AMEFormattedBytes(_ bytes: UInt64) -> String {
    return ByteCountFormatter.string(
        fromByteCount: Int64(bitPattern: bytes), countStyle: .file)
}

// Topmost presented view controller, so alerts land on whatever the
// player is actually looking at (split view detail, a sheet, ...).
private func AMETopViewController(
    _ presenter: UIViewController?) -> UIViewController? {
    var top = presenter
    while let presented = top?.presentedViewController,
          !presented.isBeingDismissed {
        top = presented
    }
    return top
}

private func AMEShowAlert(_ presenter: UIViewController?,
                          _ title: String?, _ message: String?) {
    DispatchQueue.main.async {
        guard let top = AMETopViewController(presenter) else { return }
        let alert = UIAlertController(title: title, message: message,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: localize("OK", nil), style: .default, handler: nil))
        top.present(alert, animated: true, completion: nil)
    }
}

// Small modal progress sheet (determinate bar or spinner) used by
// world import/export and the storage calculation, so large worlds
// never look like a frozen app.
@objc(AMEProgressViewController)
final class AMEProgressViewController: UIViewController {
    var titleLabel: UILabel!
    var detailLabel: UILabel!
    var progressView: UIProgressView!
    var spinner: UIActivityIndicatorView!
    var titleText: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        isModalInPresentation = true

        titleLabel = UILabel()
        titleLabel.font = UIFont.preferredFont(forTextStyle: .headline)
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0
        titleLabel.text = titleText

        detailLabel = UILabel()
        detailLabel.font = UIFont.preferredFont(forTextStyle: .subheadline)
        detailLabel.textColor = .secondaryLabel
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0

        progressView = UIProgressView(progressViewStyle: .default)
        spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()

        let stack = UIStackView(arrangedSubviews: [
            spinner, titleLabel, progressView, detailLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: 32),
            stack.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -32),
            progressView.widthAnchor.constraint(
                equalTo: stack.widthAnchor),
        ])
        preferredContentSize = CGSize(width: 360, height: 220)
    }

    @objc(updateWithFraction:detail:)
    func update(fraction: Double, detail: String?) {
        DispatchQueue.main.async { [self] in
            if let detail { detailLabel.text = detail }
            if fraction < 0 {
                progressView.isHidden = true
                spinner.isHidden = false
            } else {
                progressView.isHidden = false
                spinner.isHidden = true
                progressView.setProgress(
                    Float(min(1.0, max(0.0, fraction))), animated: true)
            }
        }
    }
}

private func AMEPresentProgress(
    _ presenter: UIViewController?,
    _ title: String?) -> AMEProgressViewController {
    let vc = AMEProgressViewController()
    vc.titleText = title
    vc.modalPresentationStyle = .formSheet
    AMETopViewController(presenter)?.present(vc, animated: true,
                                             completion: nil)
    return vc
}

private func AMEDismissProgress(_ vc: AMEProgressViewController,
                                _ completion: (() -> Void)?) {
    DispatchQueue.main.async {
        if vc.presentingViewController != nil {
            vc.dismiss(animated: true, completion: completion)
        } else {
            completion?()
        }
    }
}

// MARK: - File helpers

// Total size of a file or directory tree. Symlinks are not followed,
// so a stray link can never send this around in circles.
private func AMEDirectorySize(_ path: String) -> UInt64 {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    if !fm.fileExists(atPath: path, isDirectory: &isDir) { return 0 }
    if !isDir.boolValue {
        return ((try? fm.attributesOfItem(atPath: path))?[.size]
            as? NSNumber)?.uint64Value ?? 0
    }
    var total: UInt64 = 0
    if let enumerator = fm.enumerator(atPath: path) {
        for case let relative as String in enumerator {
            let full = (path as NSString)
                .appendingPathComponent(relative)
            let attrs = try? fm.attributesOfItem(atPath: full)
            let type = attrs?[.type] as? FileAttributeType
            if type == .typeSymbolicLink {
                enumerator.skipDescendants()
                continue
            }
            if type == .typeRegular {
                total += (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            }
        }
    }
    return total
}

private func AMESanitizedWorldName(_ name: String) -> String {
    var clean = name.replacingOccurrences(of: "/", with: "-")
    clean = clean.trimmingCharacters(
        in: CharacterSet(charactersIn: " ."))
    return clean.isEmpty ? "Imported World" : clean
}

private func AMEUniqueWorldName(_ base: String,
                                _ savesDir: String) -> String {
    let fm = FileManager.default
    if !fm.fileExists(atPath: (savesDir as NSString)
        .appendingPathComponent(base)) {
        return base
    }
    for i in 2..<1000 {
        let candidate = "\(base) \(i)"
        if !fm.fileExists(atPath: (savesDir as NSString)
            .appendingPathComponent(candidate)) {
            return candidate
        }
    }
    return "\(base) \(UUID().uuidString)"
}

// MARK: - AMEWorldsHistory

@objc(AMEWorldsHistory)
final class AMEWorldsHistory: NSObject {

    @objc(savesDirectoryForProfileName:)
    class func savesDirectory(forProfileName profileName: String?)
        -> String {
        let profile = profileName.flatMap {
            PLProfiles.current.profiles?.object(forKey: $0)
                as? NSDictionary
        }
        var gameDir = profile?.object(forKey: "gameDir") as? String
        if gameDir == nil || gameDir!.isEmpty { gameDir = "." }
        let path = String(
            format: "%@/instances/%@/%@/saves",
            AMEHomePath(),
            getPrefObject("general.game_directory") as? String
                ?? "default",
            gameDir!)
        return (path as NSString).standardizingPath
    }

    @objc(worldsForProfileName:)
    class func worlds(forProfileName profileName: String?)
        -> [NSDictionary] {
        let savesDir = savesDirectory(forProfileName: profileName)
        let fm = FileManager.default
        var worlds: [NSDictionary] = []
        for name in (try? fm.contentsOfDirectory(atPath: savesDir))
            ?? [] {
            if name.hasPrefix(".") { continue }
            let path = (savesDir as NSString)
                .appendingPathComponent(name)
            var isDir: ObjCBool = false
            if !fm.fileExists(atPath: path, isDirectory: &isDir)
                || !isDir.boolValue { continue }
            let levelDat = (path as NSString)
                .appendingPathComponent("level.dat")
            guard let attrs = try? fm.attributesOfItem(atPath: levelDat)
            else { continue } // not a world folder
            worlds.append(NSDictionary(dictionary: [
                "name": name,
                "path": path,
                "modified": attrs[.modificationDate] as? Date
                    ?? Date.distantPast,
            ]))
        }
        worlds.sort {
            (($0.object(forKey: "modified") as? Date) ?? .distantPast)
                > (($1.object(forKey: "modified") as? Date)
                    ?? .distantPast)
        }
        return worlds
    }

    @objc(mostRecentWorldNameForProfileName:)
    class func mostRecentWorldName(forProfileName profileName: String?)
        -> String? {
        return worlds(forProfileName: profileName).first?
            .object(forKey: "name") as? String
    }

    @objc(recordLaunchOfProfile:)
    class func recordLaunch(ofProfile profileName: String?) {
        guard let profileName, !profileName.isEmpty else { return }
        if let exception = amethystTryCatch({
            setPrefObject("internal.last_launch_profile", profileName)
            let world = mostRecentWorldName(forProfileName: profileName)
            setPrefObject("internal.last_launch_world", world ?? "")
            setPrefObject("internal.last_launch_date",
                          String(format: "%f",
                                 Date().timeIntervalSince1970))
        }) {
            NSLog("[QuickLaunch] Could not record launch: %@", exception)
        }
    }

    @objc(lastLaunchedProfileName)
    class func lastLaunchedProfileName() -> String? {
        let name = getPrefObject("internal.last_launch_profile")
            as? String
        return (name?.isEmpty == false) ? name : nil
    }

    @objc(lastLaunchedWorldName)
    class func lastLaunchedWorldName() -> String? {
        let name = getPrefObject("internal.last_launch_world") as? String
        return (name?.isEmpty == false) ? name : nil
    }

    // MARK: Crash history

    @objc(crashHistoryDirectory)
    class func crashHistoryDirectory() -> String {
        let dir = (AMEHomePath() as NSString)
            .appendingPathComponent("crash-history")
        try? FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true,
            attributes: nil)
        return dir
    }

    @objc(redactedLine:)
    class func redactedLine(_ line: String) -> String {
        var result = line
        let secretRegex = try? NSRegularExpression(
            pattern: "(?i)(access[_-]?token|refresh[_-]?token|password|authorization|api[_-]?key|secret)(\\s*[:=]\\s*)\\S+",
            options: [])
        if let secretRegex {
            result = secretRegex.stringByReplacingMatches(
                in: result, options: [],
                range: NSRange(location: 0,
                               length: (result as NSString).length),
                withTemplate: "$1$2[redacted]")
        }
        let bearerRegex = try? NSRegularExpression(
            pattern: "(?i)Bearer\\s+\\S+", options: [])
        if let bearerRegex {
            result = bearerRegex.stringByReplacingMatches(
                in: result, options: [],
                range: NSRange(location: 0,
                               length: (result as NSString).length),
                withTemplate: "Bearer [redacted]")
        }
        return result
    }

    // Short human cause from the log tail: the last exception/error line.
    @objc(crashCauseFromLogData:exitCode:)
    class func crashCause(fromLogData data: Data,
                          exitCode code: Int32) -> String {
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
        var cause: String?
        for rawLine in (text ?? "").components(
            separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.contains("Caused by:")
                || line.contains("Exception")
                || line.contains("FATAL")
                || line.contains("SIGSEGV")
                || line.contains("SIGABRT") {
                cause = line
            }
        }
        var result = cause ?? String(format: "Exit code %d", code)
        result = redactedLine(result)
        if result.count > 160 {
            result = String(result.prefix(157)) + "..."
        }
        return result
    }

    private static var lastArchiveDate: Date?

    @objc(archiveCrashLogWithExitCode:)
    class func archiveCrashLog(withExitCode code: Int32) {
        // One archive per crash: handleExitCode can be reached again while
        // the crash screen is up, and duplicates would push real history
        // out.
        if let lastArchiveDate,
           -lastArchiveDate.timeIntervalSinceNow < 10 { return }
        lastArchiveDate = Date()

        DispatchQueue.global(qos: .userInitiated).async {
            if let exception = amethystTryCatch({
                let logPath = (AMEHomePath() as NSString)
                    .appendingPathComponent("latestlog.txt")
                guard let handle = FileHandle(
                    forReadingAtPath: logPath) else { return }
                let fileSize = handle.seekToEndOfFile()
                // Same bounded head+tail as the crash share sheet
                // (e028058): header for environment info, tail for the
                // crash itself.
                let headBytes: UInt64 = 16 * 1024
                let tailBytes: UInt64 = 512 * 1024
                var data = Data()
                if fileSize <= headBytes + tailBytes {
                    handle.seek(toFileOffset: 0)
                    data.append(handle.readDataToEndOfFile())
                } else {
                    handle.seek(toFileOffset: 0)
                    data.append(handle.readData(
                        ofLength: Int(headBytes)))
                    let marker = String(
                        format: "\n... (middle of log omitted: %llu bytes total, head and tail kept) ...\n",
                        fileSize)
                    data.append(marker.data(using: .utf8) ?? Data())
                    handle.seek(toFileOffset: fileSize - tailBytes)
                    data.append(handle.readDataToEndOfFile())
                }
                handle.closeFile()
                if data.isEmpty { return }

                let dir = crashHistoryDirectory()
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyyMMdd-HHmmss"
                let base = "crash-\(formatter.string(from: Date()))"
                var logFile = (dir as NSString).appendingPathComponent(
                    (base as NSString).appendingPathExtension("log")
                        ?? base)
                var i = 2
                while FileManager.default.fileExists(atPath: logFile)
                    && i < 100 {
                    logFile = (dir as NSString).appendingPathComponent(
                        "\(base)-\(i).log")
                    i += 1
                }
                if !((data as NSData).write(toFile: logFile,
                                            atomically: true)) {
                    return
                }

                let profileName =
                    PLProfiles.current.selectedProfileName ?? ""
                let profile = PLProfiles.current.profiles?
                    .object(forKey: profileName) as? NSDictionary
                let version = profile?
                    .object(forKey: "lastVersionId") ?? ""
                let tail = data.count > 65536
                    ? data.subdata(in: (data.count - 65536)..<data.count)
                    : data
                let metadata: [String: Any] = [
                    "date": NSNumber(value: Date().timeIntervalSince1970),
                    "exitCode": NSNumber(value: code),
                    "profile": profileName,
                    "version": version,
                    "cause": crashCause(fromLogData: tail,
                                        exitCode: code),
                ]
                if let json = try? JSONSerialization.data(
                    withJSONObject: metadata, options: []) {
                    let metaPath = ((logFile as NSString)
                        .deletingPathExtension as NSString)
                        .appendingPathExtension("json") ?? logFile
                    (json as NSData).write(toFile: metaPath,
                                           atomically: true)
                }

                // Keep only the last 10 crashes.
                let fm = FileManager.default
                var logs: [String] = []
                for name in (try? fm.contentsOfDirectory(atPath: dir))
                    ?? [] {
                    if name.hasPrefix("crash-")
                        && name.hasSuffix(".log") {
                        logs.append(name)
                    }
                }
                logs.sort {
                    // The subscript must not start a line after `)?`:
                    // there it parses as an array literal, and
                    // .modificationDate has no contextual base.
                    let attrsA: [FileAttributeKey: Any]? = try? fm
                        .attributesOfItem(atPath: (dir as NSString)
                            .appendingPathComponent($0))
                    let dateA = attrsA?[FileAttributeKey.modificationDate]
                        as? Date
                    let attrsB: [FileAttributeKey: Any]? = try? fm
                        .attributesOfItem(atPath: (dir as NSString)
                            .appendingPathComponent($1))
                    let dateB = attrsB?[FileAttributeKey.modificationDate]
                        as? Date
                    return (dateA ?? .distantPast)
                        > (dateB ?? .distantPast)
                }
                if logs.count > 10 {
                    for name in logs[10...] {
                        let old = (dir as NSString)
                            .appendingPathComponent(name)
                        try? fm.removeItem(atPath: old)
                        try? fm.removeItem(atPath:
                            ((old as NSString).deletingPathExtension
                                as NSString)
                                .appendingPathExtension("json") ?? old)
                    }
                }
            }) {
                NSLog("[CrashHistory] Could not archive crash log: %@",
                      exception)
            }
        }
    }

    @objc(crashHistoryEntries)
    class func crashHistoryEntries() -> [NSDictionary] {
        let dir = crashHistoryDirectory()
        let fm = FileManager.default
        var entries: [NSMutableDictionary] = []
        for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
            if !name.hasPrefix("crash-") || !name.hasSuffix(".log") {
                continue
            }
            let path = (dir as NSString).appendingPathComponent(name)
            let entry = NSMutableDictionary()
            entry.setObject(path, forKey: "path" as NSString)
            let attrs: [FileAttributeKey: Any]? =
                try? fm.attributesOfItem(atPath: path)
            let modified = attrs?[FileAttributeKey.modificationDate]
                as? Date
            entry.setObject(modified ?? Date.distantPast,
                            forKey: "date" as NSString)
            let metaPath = ((path as NSString).deletingPathExtension
                as NSString).appendingPathExtension("json") ?? path
            let json = try? Data(contentsOf: URL(
                fileURLWithPath: metaPath))
            let metadata = json.flatMap {
                try? JSONSerialization.jsonObject(with: $0, options: [])
            } as? NSDictionary
            if let metadata {
                entry.addEntries(
                    from: (metadata as? [AnyHashable: Any]) ?? [:])
                if let dateNumber = metadata.object(forKey: "date")
                    as? NSNumber {
                    entry.setObject(
                        Date(timeIntervalSince1970:
                                dateNumber.doubleValue),
                        forKey: "date" as NSString)
                }
            }
            if !(entry.object(forKey: "cause") is String) {
                entry.setObject("", forKey: "cause" as NSString)
            }
            entries.append(entry)
        }
        entries.sort {
            (($0.object(forKey: "date") as? Date) ?? .distantPast)
                > (($1.object(forKey: "date") as? Date) ?? .distantPast)
        }
        return entries
    }

    // MARK: Storage

    @objc(freeBytes:totalBytes:)
    class func freeBytes(_ freeBytes: UnsafeMutablePointer<UInt64>?,
                         totalBytes: UnsafeMutablePointer<UInt64>?)
        -> Bool {
        guard let attrs = try? FileManager.default
            .attributesOfFileSystem(forPath: AMEHomePath())
        else { return false }
        freeBytes?.pointee =
            (attrs[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
        totalBytes?.pointee =
            (attrs[.systemSize] as? NSNumber)?.uint64Value ?? 0
        return true
    }

    private static var storageCheckedThisLaunch = false

    @objc(checkStorageAndWarnFromViewController:)
    class func checkStorageAndWarn(from presenter: UIViewController) {
        if storageCheckedThisLaunch { return }
        storageCheckedThisLaunch = true
        if !getPrefBool("general.storage_warning") { return }

        var free: UInt64 = 0
        var total: UInt64 = 0
        if !freeBytes(&free, totalBytes: &total) || total == 0 { return }
        let lowAbsolute = free < 2 * 1024 * 1024 * 1024
        let lowFraction = free * 20 < total // under 5%
        if !lowAbsolute && !lowFraction { return }

        // Not nagging: a dismissal snoozes the warning for a week.
        let dismissed = getPrefObject(
            "general.storage_warning_dismissed") as? String
        if let dismissed, !dismissed.isEmpty {
            let dismissedAt = (dismissed as NSString).doubleValue
            if Date().timeIntervalSince1970 - dismissedAt
                < 7 * 24 * 3600 { return }
        }

        let message = String(
            format: localize("storage.warning.message", nil),
            AMEFormattedBytes(free), AMEFormattedBytes(total))
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            let top = AMETopViewController(presenter)
            // Something else (What's New, JIT alert) is on screen; retry
            // once instead of stacking alerts on top of each other.
            if top == nil || top?.presentedViewController != nil {
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 4.0) {
                    guard let retryTop = AMETopViewController(presenter),
                          retryTop.presentedViewController == nil
                    else { return }
                    presentStorageWarning(from: retryTop,
                                          message: message)
                }
                return
            }
            presentStorageWarning(from: top!, message: message)
        }
    }

    @objc(presentStorageWarningFrom:message:)
    class func presentStorageWarning(from presenter: UIViewController,
                                     message: String) {
        let alert = UIAlertController(
            title: localize("storage.warning.title", nil),
            message: message, preferredStyle: .alert)
        let snooze = {
            setPrefObject("general.storage_warning_dismissed",
                          String(format: "%f",
                                 Date().timeIntervalSince1970))
        }
        alert.addAction(UIAlertAction(
            title: localize("OK", nil), style: .default) { _ in
            snooze()
        })
        alert.addAction(UIAlertAction(
            title: localize("storage.warning.view", nil),
            style: .default) { _ in
            snooze()
            presentStorageUsage(from: presenter)
        })
        alert.addAction(UIAlertAction(
            title: localize("storage.warning.turn_off", nil),
            style: .destructive) { _ in
            setPrefBool("general.storage_warning", false)
        })
        presenter.present(alert, animated: true, completion: nil)
    }

    @objc(presentStorageUsageFromViewController:)
    class func presentStorageUsage(from presenter: UIViewController) {
        let progress = AMEPresentProgress(
            presenter, localize("preference.title.storage_usage", nil))
        progress.update(fraction: -1,
                        detail: localize("storage.calculating", nil))
        DispatchQueue.global(qos: .userInitiated).async {
            var free: UInt64 = 0
            var total: UInt64 = 0
            _ = freeBytes(&free, totalBytes: &total)

            let home = AMEHomePath()
            let fm = FileManager.default
            var breakdown: [NSDictionary] = []
            var amethystTotal: UInt64 = 0
            for name in (try? fm.contentsOfDirectory(atPath: home))
                ?? [] {
                let size = AMEDirectorySize(
                    (home as NSString).appendingPathComponent(name))
                if size == 0 { continue }
                amethystTotal += size
                breakdown.append(NSDictionary(dictionary: [
                    "name": name,
                    "size": NSNumber(value: size),
                ]))
            }
            breakdown.sort {
                (($0.object(forKey: "size") as? NSNumber)?
                    .uint64Value ?? 0)
                    > (($1.object(forKey: "size") as? NSNumber)?
                        .uint64Value ?? 0)
            }

            var message = String(
                format: localize("storage.usage.summary", nil),
                AMEFormattedBytes(free), AMEFormattedBytes(total),
                AMEFormattedBytes(amethystTotal))
            let shown = min(breakdown.count, 8)
            for i in 0..<shown {
                message += String(
                    format: "\n%@: %@",
                    breakdown[i].object(forKey: "name") as? String
                        ?? "(null)",
                    AMEFormattedBytes(
                        (breakdown[i].object(forKey: "size")
                            as? NSNumber)?.uint64Value ?? 0))
            }
            if breakdown.count > shown {
                var rest: UInt64 = 0
                for i in shown..<breakdown.count {
                    rest += (breakdown[i].object(forKey: "size")
                        as? NSNumber)?.uint64Value ?? 0
                }
                message += String(
                    format: "\n%@: %@",
                    localize("storage.usage.other", nil),
                    AMEFormattedBytes(rest))
            }
            AMEDismissProgress(progress) {
                AMEShowAlert(
                    presenter,
                    localize("preference.title.storage_usage", nil),
                    message)
            }
        }
    }

    @objc(presentWorldsFromViewController:)
    class func presentWorlds(from presenter: UIViewController) {
        let vc = AMEWorldsViewController()
        let nav = UINavigationController(rootViewController: vc)
        AMETopViewController(presenter)?.present(
            nav, animated: true, completion: nil)
    }

    @objc(presentCrashHistoryFromViewController:)
    class func presentCrashHistory(from presenter: UIViewController) {
        let vc = AMECrashHistoryViewController()
        let nav = UINavigationController(rootViewController: vc)
        AMETopViewController(presenter)?.present(
            nav, animated: true, completion: nil)
    }
}

// MARK: - Worlds screen

@objc(AMEWorldsViewController)
final class AMEWorldsViewController: UITableViewController,
    UIDocumentPickerDelegate {
    var profileName: String?
    var worlds: [NSDictionary] = []
    var worldSizes: [String: NSNumber] = [:]
    var importArchive: UZKArchive?

    init() {
        super.init(style: .insetGrouped)
        title = localize("worlds.title", nil)
        profileName = PLProfiles.current.selectedProfileName
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        title = localize("worlds.title", nil)
        profileName = PLProfiles.current.selectedProfileName
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self,
            action: #selector(actionDone))
        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(title: localize("worlds.import", nil),
                            style: .plain, target: self,
                            action: #selector(actionImport)),
            UIBarButtonItem(
                image: UIImage(systemName: "person.crop.rectangle"),
                style: .plain, target: self,
                action: #selector(actionPickProfile(_:))),
        ]
        reloadWorlds()
    }

    @objc func actionDone() {
        dismiss(animated: true, completion: nil)
    }

    @objc func reloadWorlds() {
        worlds = AMEWorldsHistory.worlds(forProfileName: profileName)
        tableView.reloadData()
        // Sizes can take a while on big worlds; fill them in off-thread.
        let worlds = self.worlds
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var sizes: [String: NSNumber] = [:]
            for world in worlds {
                if let path = world.object(forKey: "path") as? String {
                    sizes[path] = NSNumber(
                        value: AMEDirectorySize(path))
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                for (path, size) in sizes {
                    self.worldSizes[path] = size
                }
                self.tableView.reloadData()
            }
        }
    }

    @objc func actionPickProfile(_ sender: UIBarButtonItem) {
        let sheet = UIAlertController(
            title: localize("worlds.profile", nil), message: nil,
            preferredStyle: .actionSheet)
        for name in PLProfiles.current.orderedProfileNames {
            let title = name == profileName ? "✓ \(name)" : name
            sheet.addAction(UIAlertAction(
                title: title, style: .default) { [weak self] _ in
                self?.profileName = name
                self?.reloadWorlds()
            })
        }
        sheet.addAction(UIAlertAction(
            title: localize("Cancel", nil), style: .cancel,
            handler: nil))
        sheet.popoverPresentationController?.barButtonItem = sender
        present(sheet, animated: true, completion: nil)
    }

    // MARK: Table

    override func tableView(_ tableView: UITableView,
                            titleForHeaderInSection section: Int)
        -> String? {
        let lastWorld = AMEWorldsHistory.lastLaunchedWorldName()
        let lastProfile = AMEWorldsHistory.lastLaunchedProfileName()
        if let lastWorld, let lastProfile {
            return String(
                format: localize("worlds.header.last_played", nil),
                profileName ?? "", lastWorld, lastProfile)
        }
        return String(format: localize("worlds.header.profile", nil),
                      profileName ?? "")
    }

    override func tableView(_ tableView: UITableView,
                            numberOfRowsInSection section: Int) -> Int {
        return max(worlds.count, 1)
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath)
        -> UITableViewCell {
        let cell: UITableViewCell
        if let dequeuedCell = tableView.dequeueReusableCell(
            withIdentifier: "world") {
            cell = dequeuedCell
        } else {
            cell = UITableViewCell(style: .subtitle,
                                   reuseIdentifier: "world")
        }
        if worlds.isEmpty {
            cell.textLabel?.text = localize("worlds.empty", nil)
            cell.detailTextLabel?.text =
                localize("worlds.empty.detail", nil)
            cell.imageView?.image = UIImage(systemName: "globe")
            cell.accessoryType = UITableViewCell.AccessoryType.none
            cell.selectionStyle = UITableViewCell.SelectionStyle.none
            return cell
        }
        let world = worlds[indexPath.row]
        cell.selectionStyle = UITableViewCell.SelectionStyle.default
        cell.accessoryType = UITableViewCell.AccessoryType.disclosureIndicator
        cell.imageView?.image = UIImage(systemName: "globe")
        cell.textLabel?.text = world.object(forKey: "name") as? String
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        var detail = formatter.string(
            from: world.object(forKey: "modified") as? Date
                ?? .distantPast)
        if let path = world.object(forKey: "path") as? String,
           let size = worldSizes[path] {
            detail = String(format: "%@ · %@", detail,
                            AMEFormattedBytes(size.uint64Value))
        }
        cell.detailTextLabel?.text = detail
        return cell
    }

    override func tableView(_ tableView: UITableView,
                            didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if worlds.isEmpty { return }
        let world = worlds[indexPath.row]
        let cell = tableView.cellForRow(at: indexPath)
        let sheet = UIAlertController(
            title: world.object(forKey: "name") as? String, message: nil,
            preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(
            title: localize("worlds.export", nil),
            style: .default) { [weak self] _ in
            if let cell { self?.exportWorld(world, from: cell) }
        })
        sheet.addAction(UIAlertAction(
            title: localize("Cancel", nil), style: .cancel,
            handler: nil))
        sheet.popoverPresentationController?.sourceView = cell
        sheet.popoverPresentationController?.sourceRect =
            cell?.bounds ?? .zero
        present(sheet, animated: true, completion: nil)
    }

    // MARK: Export

    @objc(exportWorld:fromView:)
    func exportWorld(_ world: NSDictionary, from sourceView: UIView) {
        let worldPath = world.object(forKey: "path") as? String ?? ""
        let worldName = world.object(forKey: "name") as? String ?? ""
        let progress = AMEPresentProgress(
            self, String(format: localize("worlds.exporting", nil),
                         worldName))
        progress.update(fraction: 0, detail: nil)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let fm = FileManager.default
            let exportDir = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("AmethystWorldExports")
            try? fm.createDirectory(atPath: exportDir,
                                    withIntermediateDirectories: true,
                                    attributes: nil)
            let zipPath = (exportDir as NSString)
                .appendingPathComponent(
                    (worldName as NSString)
                        .appendingPathExtension("zip") ?? worldName)
            try? fm.removeItem(atPath: zipPath)

            // Collect files first so progress is by bytes, not file count.
            var relativeFiles: [String] = []
            var totalBytes: UInt64 = 0
            if let enumerator = fm.enumerator(atPath: worldPath) {
                for case let relative as String in enumerator {
                    let full = (worldPath as NSString)
                        .appendingPathComponent(relative)
                    let attrs = try? fm.attributesOfItem(atPath: full)
                    let type = attrs?[.type] as? FileAttributeType
                    if type == .typeSymbolicLink {
                        enumerator.skipDescendants()
                        continue
                    }
                    if type != .typeRegular { continue }
                    // session.lock only marks "world is open"; exporting
                    // it can make another launcher think the world is
                    // still in use.
                    let last = (relative as NSString).lastPathComponent
                    if last == "session.lock" || last == ".DS_Store" {
                        continue
                    }
                    relativeFiles.append(relative)
                    totalBytes += (attrs?[.size] as? NSNumber)?
                        .uint64Value ?? 0
                }
            }

            var error: NSError?
            let archive: UZKArchive?
            do {
                archive = try UZKArchive(path: zipPath)
            } catch let archiveError as NSError {
                archive = nil
                error = archiveError
            }
            var writtenBytes: UInt64 = 0
            var ok = archive != nil
            for relative in relativeFiles {
                if !ok { break }
                let full = (worldPath as NSString)
                    .appendingPathComponent(relative)
                let entry = (worldName as NSString)
                    .appendingPathComponent(relative)
                var fileBytes: UInt64 = 0
                do {
                    try archive?.writeIntoBuffer(entry) {
                        writeData in
                        guard let handle = FileHandle(
                            forReadingAtPath: full) else {
                            throw NSError(
                                domain: NSCocoaErrorDomain,
                                code: NSFileReadNoSuchFileError,
                                userInfo: [
                                    NSLocalizedDescriptionKey: full])
                        }
                        while true {
                            var chunk = Data()
                            autoreleasepool {
                                chunk = handle.readData(
                                    ofLength: 256 * 1024)
                            }
                            if chunk.isEmpty { break }
                            let wrote = chunk.withUnsafeBytes {
                                buffer -> Bool in
                                guard let base = buffer.baseAddress
                                else { return false }
                                return writeData(
                                    base, UInt32(chunk.count))
                            }
                            if !wrote {
                                handle.closeFile()
                                return false
                            }
                            fileBytes += UInt64(chunk.count)
                        }
                        handle.closeFile()
                        return true
                    }
                } catch let writeError as NSError {
                    ok = false
                    error = writeError
                }
                writtenBytes += fileBytes
                let fraction = totalBytes != 0
                    ? Double(writtenBytes) / Double(totalBytes) : 1.0
                progress.update(
                    fraction: fraction,
                    detail: String(
                        format: "%@ / %@",
                        AMEFormattedBytes(writtenBytes),
                        AMEFormattedBytes(totalBytes)))
            }

            if !ok {
                try? fm.removeItem(atPath: zipPath)
                AMEDismissProgress(progress) { [self] in
                    AMEShowAlert(
                        self, localize("worlds.export.failed", nil),
                        error?.localizedDescription
                            ?? localize("worlds.unknown_error", nil))
                }
                return
            }
            AMEDismissProgress(progress) { [self] in
                let share = UIActivityViewController(
                    activityItems: [URL(fileURLWithPath: zipPath)],
                    applicationActivities: nil)
                share.popoverPresentationController?.sourceView =
                    sourceView
                share.popoverPresentationController?.sourceRect =
                    sourceView.bounds
                // The zip is a temp copy; remove it once sharing ends.
                share.completionWithItemsHandler = { _, _, _, _ in
                    try? FileManager.default.removeItem(atPath: zipPath)
                }
                present(share, animated: true, completion: nil)
            }
        }
    }

    // MARK: Import

    @objc func actionImport() {
        let types: [UTType] = [
            UTType("public.zip-archive") ?? .zip,
            UTType("public.folder") ?? .folder,
        ]
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true, completion: nil)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        let plan = importPlan(for: url)
        if scoped { url.stopAccessingSecurityScopedResource() }
        // Let the picker finish dismissing before presenting anything.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [self] in
            if let planError = plan.object(forKey: "error") as? String {
                AMEShowAlert(self,
                             localize("worlds.import.invalid", nil),
                             planError)
                return
            }
            confirmImportPlan(plan, sourceURL: url)
        }
    }

    // Validates the picked item and works out the world name and where
    // level.dat sits inside it. Returns {error: ...} when it is not a
    // world.
    @objc(importPlanForURL:)
    func importPlan(for url: URL) -> NSDictionary {
        let fm = FileManager.default
        let path = url.path
        var isDir: ObjCBool = false
        fm.fileExists(atPath: path, isDirectory: &isDir)
        if isDir.boolValue {
            if fm.fileExists(atPath: (path as NSString)
                .appendingPathComponent("level.dat")) {
                return NSDictionary(dictionary: [
                    "kind": "folder",
                    "innerPath": path,
                    "name": AMESanitizedWorldName(
                        (path as NSString).lastPathComponent),
                ])
            }
            var candidates: [String] = []
            for name in (try? fm.contentsOfDirectory(atPath: path))
                ?? [] {
                let child = (path as NSString)
                    .appendingPathComponent(name)
                var childIsDir: ObjCBool = false
                if fm.fileExists(atPath: child,
                                 isDirectory: &childIsDir)
                    && childIsDir.boolValue
                    && fm.fileExists(atPath: (child as NSString)
                        .appendingPathComponent("level.dat")) {
                    candidates.append(child)
                }
            }
            if candidates.count == 1 {
                return NSDictionary(dictionary: [
                    "kind": "folder",
                    "innerPath": candidates[0],
                    "name": AMESanitizedWorldName(
                        (candidates[0] as NSString).lastPathComponent),
                ])
            }
            return NSDictionary(dictionary: [
                "error": localize("worlds.import.no_level_dat", nil)])
        }

        let archive: UZKArchive
        do {
            archive = try UZKArchive(path: path)
        } catch let archiveError as NSError {
            return NSDictionary(dictionary: [
                "error": archiveError.localizedDescription.isEmpty
                    ? localize("worlds.import.not_zip", nil)
                    : archiveError.localizedDescription])
        }
        let entries: [String]
        do {
            entries = try archive.listFilenames()
        } catch let listError as NSError {
            return NSDictionary(dictionary: [
                "error": listError.localizedDescription.isEmpty
                    ? localize("worlds.import.not_zip", nil)
                    : listError.localizedDescription])
        }
        var worldRoots = Set<String>()
        for entry in entries {
            // Zip-slip guard: nothing may escape the staging folder.
            if entry.hasPrefix("/")
                || entry.components(separatedBy: "/").contains("..") {
                return NSDictionary(dictionary: [
                    "error": localize("worlds.import.unsafe_zip", nil)])
            }
            if entry == "level.dat" {
                worldRoots.insert("")
            } else if entry.hasSuffix("/level.dat") {
                let root = String(entry.dropLast("/level.dat".count))
                if !root.contains("/") { worldRoots.insert(root) }
            }
        }
        if worldRoots.isEmpty {
            return NSDictionary(dictionary: [
                "error": localize("worlds.import.no_level_dat", nil)])
        }
        if worldRoots.count > 1 {
            return NSDictionary(dictionary: [
                "error": localize(
                    "worlds.import.multiple_worlds", nil)])
        }
        let root = worldRoots.first ?? ""
        let name = !root.isEmpty ? root
            : ((path as NSString).lastPathComponent as NSString)
                .deletingPathExtension
        return NSDictionary(dictionary: [
            "kind": "zip",
            "innerRoot": root,
            "name": AMESanitizedWorldName(name),
        ])
    }

    @objc(confirmImportPlan:sourceURL:)
    func confirmImportPlan(_ plan: NSDictionary, sourceURL url: URL) {
        let name = plan.object(forKey: "name") as? String ?? ""
        let savesDir = AMEWorldsHistory.savesDirectory(
            forProfileName: profileName)
        let collision = FileManager.default.fileExists(
            atPath: (savesDir as NSString)
                .appendingPathComponent(name))
        let message = collision
            ? String(format: localize(
                "worlds.import.collision", nil),
                     name, profileName ?? "")
            : String(format: localize("worlds.import.confirm", nil),
                     name, profileName ?? "")
        let alert = UIAlertController(
            title: localize("worlds.import", nil), message: message,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: localize("Cancel", nil), style: .cancel,
            handler: nil))
        if collision {
            let unique = AMEUniqueWorldName(name, savesDir)
            alert.addAction(UIAlertAction(
                title: String(format: localize(
                    "worlds.import.keep_both", nil), unique),
                style: .default) { [weak self] _ in
                self?.performImportPlan(plan, sourceURL: url,
                                        destinationName: unique,
                                        replace: false)
            })
            alert.addAction(UIAlertAction(
                title: localize("worlds.import.replace", nil),
                style: .destructive) { [weak self] _ in
                self?.performImportPlan(plan, sourceURL: url,
                                        destinationName: name,
                                        replace: true)
            })
        } else {
            alert.addAction(UIAlertAction(
                title: localize("worlds.import", nil),
                style: .default) { [weak self] _ in
                self?.performImportPlan(plan, sourceURL: url,
                                        destinationName: name,
                                        replace: false)
            })
        }
        present(alert, animated: true, completion: nil)
    }

    override func observeValue(forKeyPath keyPath: String?,
                               of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?,
                               context: UnsafeMutableRawPointer?) {
        // Import extraction progress (UZKArchive is NSProgressReporting).
        if let archive = object as? UZKArchive,
           archive === importArchive,
           keyPath == "progress.fractionCompleted" {
            let fraction = importArchive?.progress?
                .fractionCompleted ?? 0
            if let context {
                let progress = Unmanaged<AMEProgressViewController>
                    .fromOpaque(context).takeUnretainedValue()
                progress.update(fraction: fraction, detail: nil)
            }
            return
        }
        super.observeValue(forKeyPath: keyPath, of: object,
                           change: change, context: context)
    }

    @objc(performImportPlan:sourceURL:destinationName:replace:)
    func performImportPlan(_ plan: NSDictionary, sourceURL url: URL,
                           destinationName: String, replace: Bool) {
        let savesDir = AMEWorldsHistory.savesDirectory(
            forProfileName: profileName)
        let progress = AMEPresentProgress(
            self, String(format: localize("worlds.importing", nil),
                         destinationName))
        progress.update(fraction: -1, detail: nil)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let fm = FileManager.default
            var error: NSError?
            do {
                try fm.createDirectory(
                    atPath: savesDir, withIntermediateDirectories: true,
                    attributes: nil)
            } catch let directoryError as NSError {
                error = directoryError
            }
            // Stage inside saves/ (same volume, so the final move is a
            // rename) and only move into place once fully extracted/
            // copied.
            let staging = (savesDir as NSString).appendingPathComponent(
                ".ame-import-\(UUID().uuidString)")
            var stagedWorld: String?
            var ok = error == nil

            if ok && (plan.object(forKey: "kind") as? String) == "zip" {
                let root = plan.object(forKey: "innerRoot")
                    as? String ?? ""
                let extractDir = !root.isEmpty ? staging
                    : (staging as NSString)
                        .appendingPathComponent(destinationName)
                do {
                    try fm.createDirectory(
                        atPath: extractDir,
                        withIntermediateDirectories: true,
                        attributes: nil)
                } catch let directoryError as NSError {
                    error = directoryError
                }
                let archive: UZKArchive?
                do {
                    archive = try UZKArchive(path: url.path)
                } catch let archiveError as NSError {
                    archive = nil
                    error = archiveError
                }
                importArchive = archive
                archive?.addObserver(
                    self, forKeyPath: "progress.fractionCompleted",
                    options: .new,
                    context: Unmanaged.passUnretained(progress)
                        .toOpaque())
                if let archive {
                    do {
                        try archive.extractFiles(
                            to: extractDir, overwrite: false)
                    } catch let extractError as NSError {
                        ok = false
                        error = extractError
                    }
                } else {
                    ok = false
                }
                archive?.removeObserver(
                    self, forKeyPath: "progress.fractionCompleted")
                importArchive = nil
                stagedWorld = !root.isEmpty
                    ? (staging as NSString).appendingPathComponent(root)
                    : (staging as NSString)
                        .appendingPathComponent(destinationName)
            } else if ok {
                stagedWorld = (staging as NSString)
                    .appendingPathComponent(destinationName)
                ok = copyWorld(
                    from: plan.object(forKey: "innerPath") as? String
                        ?? "",
                    to: stagedWorld!, progress: progress,
                    error: &error)
            }

            if ok, let stagedWorld,
               !fm.fileExists(atPath: (stagedWorld as NSString)
                   .appendingPathComponent("level.dat")) {
                ok = false
                error = NSError(
                    domain: NSCocoaErrorDomain,
                    code: NSFileReadCorruptFileError,
                    userInfo: [NSLocalizedDescriptionKey:
                        localize("worlds.import.no_level_dat", nil)])
            }

            let destination = (savesDir as NSString)
                .appendingPathComponent(destinationName)
            var backup: String?
            if ok && replace && fm.fileExists(atPath: destination) {
                // Keep the old world until the new one is in place.
                backup = (savesDir as NSString).appendingPathComponent(
                    ".ame-replaced-\(UUID().uuidString)")
                do {
                    try fm.moveItem(atPath: destination,
                                    toPath: backup!)
                } catch let moveError as NSError {
                    ok = false
                    error = moveError
                }
            }
            if ok, let stagedWorld {
                do {
                    try fm.moveItem(atPath: stagedWorld,
                                    toPath: destination)
                } catch let moveError as NSError {
                    ok = false
                    error = moveError
                    if let backup {
                        try? fm.moveItem(atPath: backup,
                                         toPath: destination)
                    }
                    backup = nil
                }
            }
            if let backup { try? fm.removeItem(atPath: backup) }
            try? fm.removeItem(atPath: staging)

            AMEDismissProgress(progress) { [self] in
                if ok {
                    reloadWorlds()
                    AMEShowAlert(
                        self, localize("worlds.import.done", nil),
                        String(format: localize(
                            "worlds.import.done.detail", nil),
                               destinationName, profileName ?? ""))
                } else {
                    AMEShowAlert(
                        self, localize("worlds.import.failed", nil),
                        error?.localizedDescription
                            ?? localize("worlds.unknown_error", nil))
                }
            }
        }
    }

    // Chunked copy so progress moves even inside one huge region file.
    // An @objc inout parameter is not representable in Objective-C;
    // NSError** is spelled AutoreleasingUnsafeMutablePointer in Swift
    // (the selector is unchanged, and &error still works at call sites).
    @objc(copyWorldFrom:to:progress:error:)
    func copyWorld(from source: String, to destination: String,
                   progress: AMEProgressViewController,
                   error: AutoreleasingUnsafeMutablePointer<NSError?>?)
        -> Bool {
        let fm = FileManager.default
        let totalBytes = AMEDirectorySize(source)
        var copiedBytes: UInt64 = 0
        guard let enumerator = fm.enumerator(atPath: source)
        else { return true }
        for case let relative as String in enumerator {
            let from = (source as NSString)
                .appendingPathComponent(relative)
            let to = (destination as NSString)
                .appendingPathComponent(relative)
            let attrs = try? fm.attributesOfItem(atPath: from)
            let type = attrs?[.type] as? FileAttributeType
            if type == .typeSymbolicLink {
                enumerator.skipDescendants()
                continue
            }
            if type == .typeDirectory {
                do {
                    try fm.createDirectory(
                        atPath: to, withIntermediateDirectories: true,
                        attributes: nil)
                } catch let directoryError as NSError {
                    error?.pointee = directoryError
                    return false
                }
                continue
            }
            if type != .typeRegular { continue }
            try? fm.createDirectory(
                atPath: (to as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true, attributes: nil)
            let reader = FileHandle(forReadingAtPath: from)
            fm.createFile(atPath: to, contents: nil, attributes: nil)
            let writer = FileHandle(forWritingAtPath: to)
            if reader == nil || writer == nil {
                error?.pointee = NSError(
                    domain: NSCocoaErrorDomain,
                    code: NSFileWriteUnknownError,
                    userInfo: [NSLocalizedDescriptionKey: relative])
                reader?.closeFile()
                writer?.closeFile()
                return false
            }
            while true {
                var chunk = Data()
                autoreleasepool {
                    chunk = reader!.readData(ofLength: 256 * 1024)
                }
                if chunk.isEmpty { break }
                writer!.write(chunk)
                copiedBytes += UInt64(chunk.count)
            }
            reader!.closeFile()
            writer!.closeFile()
            let fraction = totalBytes != 0
                ? Double(copiedBytes) / Double(totalBytes) : 1.0
            progress.update(
                fraction: fraction,
                detail: String(format: "%@ / %@",
                               AMEFormattedBytes(copiedBytes),
                               AMEFormattedBytes(totalBytes)))
        }
        return true
    }
}

// MARK: - Crash history screen

@objc(AMECrashLogViewController)
final class AMECrashLogViewController: UIViewController {
    var entry: NSDictionary?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        title = formatter.string(
            from: entry?.object(forKey: "date") as? Date
                ?? .distantPast)
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .action, target: self,
            action: #selector(actionShare(_:)))

        let textView = UITextView()
        textView.isEditable = false
        textView.font = UIFont(name: "Menlo-Regular", size: 12)
            ?? UIFont.systemFont(ofSize: 12)
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textView)
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor),
            textView.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            textView.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            textView.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor),
        ])

        let path = entry?.object(forKey: "path") as? String ?? ""
        DispatchQueue.global(qos: .userInitiated).async {
            // Stored logs are already bounded (head+tail), so a plain
            // read stays small.
            let data = try? Data(contentsOf: URL(
                fileURLWithPath: path))
            let text = data.flatMap {
                String(data: $0, encoding: .utf8)
            } ?? data.flatMap {
                String(data: $0, encoding: .isoLatin1)
            } ?? localize("crash_history.unreadable", nil)
            DispatchQueue.main.async { textView.text = text }
        }
    }

    @objc func actionShare(_ sender: UIBarButtonItem) {
        let share = UIActivityViewController(
            activityItems: [URL(fileURLWithPath:
                entry?.object(forKey: "path") as? String ?? "")],
            applicationActivities: nil)
        share.popoverPresentationController?.barButtonItem = sender
        present(share, animated: true, completion: nil)
    }
}

@objc(AMECrashHistoryViewController)
final class AMECrashHistoryViewController: UITableViewController {
    var entries: [NSDictionary] = []

    init() {
        super.init(style: .insetGrouped)
        title = localize("crash_history.title", nil)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        title = localize("crash_history.title", nil)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self,
            action: #selector(actionDone))
        entries = AMEWorldsHistory.crashHistoryEntries()
    }

    @objc func actionDone() {
        dismiss(animated: true, completion: nil)
    }

    override func tableView(_ tableView: UITableView,
                            numberOfRowsInSection section: Int) -> Int {
        return max(entries.count, 1)
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath)
        -> UITableViewCell {
        let cell: UITableViewCell
        if let dequeuedCell = tableView.dequeueReusableCell(
            withIdentifier: "crash") {
            cell = dequeuedCell
        } else {
            cell = UITableViewCell(style: .subtitle,
                                   reuseIdentifier: "crash")
            cell.detailTextLabel?.numberOfLines = 2
        }
        if entries.isEmpty {
            cell.textLabel?.text =
                localize("crash_history.empty", nil)
            cell.detailTextLabel?.text =
                localize("crash_history.empty.detail", nil)
            cell.imageView?.image =
                UIImage(systemName: "checkmark.circle")
            cell.accessoryType = UITableViewCell.AccessoryType.none
            cell.selectionStyle = UITableViewCell.SelectionStyle.none
            return cell
        }
        let entry = entries[indexPath.row]
        cell.selectionStyle = UITableViewCell.SelectionStyle.default
        cell.accessoryType = UITableViewCell.AccessoryType.disclosureIndicator
        cell.imageView?.image =
            UIImage(systemName: "exclamationmark.triangle")
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        cell.textLabel?.text = formatter.string(
            from: entry.object(forKey: "date") as? Date
                ?? .distantPast)
        var parts: [String] = []
        if let profile = entry.object(forKey: "profile") as? String,
           !profile.isEmpty {
            parts.append(profile)
        }
        if let version = entry.object(forKey: "version") as? String,
           !version.isEmpty {
            parts.append(version)
        }
        if let cause = entry.object(forKey: "cause") as? String,
           !cause.isEmpty {
            parts.append(cause)
        }
        cell.detailTextLabel?.text = parts.joined(separator: " · ")
        return cell
    }

    override func tableView(_ tableView: UITableView,
                            didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if entries.isEmpty { return }
        let vc = AMECrashLogViewController()
        vc.entry = entries[indexPath.row]
        navigationController?.pushViewController(vc, animated: true)
    }

    override func tableView(
        _ tableView: UITableView,
        editingStyleForRowAt indexPath: IndexPath)
        -> UITableViewCell.EditingStyle {
        return entries.isEmpty ? .none : .delete
    }

    override func tableView(
        _ tableView: UITableView,
        commit editingStyle: UITableViewCell.EditingStyle,
        forRowAt indexPath: IndexPath) {
        if editingStyle != .delete || entries.isEmpty { return }
        let entry = entries[indexPath.row]
        let cell = tableView.cellForRow(at: indexPath)
        let alert = UIAlertController(
            title: localize("crash_history.delete", nil),
            message: localize("crash_history.delete.detail", nil),
            preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(
            title: localize("Cancel", nil), style: .cancel,
            handler: nil))
        alert.addAction(UIAlertAction(
            title: localize("crash_history.delete", nil),
            style: .destructive) { [weak self] _ in
            let fm = FileManager.default
            let path = entry.object(forKey: "path") as? String ?? ""
            try? fm.removeItem(atPath: path)
            try? fm.removeItem(atPath:
                ((path as NSString).deletingPathExtension as NSString)
                    .appendingPathExtension("json") ?? path)
            guard let self else { return }
            self.entries = AMEWorldsHistory.crashHistoryEntries()
            self.tableView.reloadData()
        })
        alert.popoverPresentationController?.sourceView = cell
        alert.popoverPresentationController?.sourceRect =
            cell?.bounds ?? .zero
        present(alert, animated: true, completion: nil)
    }
}
