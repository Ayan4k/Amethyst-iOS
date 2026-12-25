import UIKit

// Converted from PLLogOutputView.h/.m (Objective-C) to Swift/UIKit,
// preserving layout, behaviour, ordering, strings and constants exactly.
// Assumes the bridging header exposes the existing core headers
// (LauncherWorldsHistory.h, SurfaceViewController.h for the
// canAppendToLog / fatalExitGroup globals, utils.h).

@objc(PLLogOutputView)
class PLLogOutputView: UIView, UITableViewDataSource, UITableViewDelegate {

    @objc var navController: UINavigationController!

    private var logTableView: UITableView!
    private var navigationBar: UINavigationBar!

    private static var fatalErrorOccurred = false
    private static var fatalExitCode: Int32 = 0
    private static var logLines: [String] = []
    private static var current: PLLogOutputView?
    private static var shareInProgress = false

    // The on-screen log is only a view of the tail: latestlog.txt on disk is
    // the full record. Keeping every line (Metal debug logging can produce
    // hundreds of thousands) flooded the main queue with per-line table
    // inserts, so after a crash the share tap sat behind that backlog and
    // the crash screen appeared frozen.
    private static let kMaxLogLines = 2000

    override init(frame: CGRect) {
        // The original creates the view controller and navigation
        // controller (with vc.view = self) before [super initWithFrame:],
        // shifting the frame down by its height for the super call and
        // back to y = 0 for the table. Swift cannot touch self before
        // super.init, so the same end state is built right after it.
        var shiftedFrame = frame
        shiftedFrame.origin.y = shiftedFrame.size.height
        super.init(frame: shiftedFrame)
        var frame = frame
        frame.origin.y = 0

        let vc = UIViewController()
        vc.view = self
        navController = UINavigationController(rootViewController: vc)
        navigationBar = navController.navigationBar

        PLLogOutputView.logLines = []
        backgroundColor = UIColor(white: 0, alpha: 0.5)
        navController.view.isHidden = true

        vc.navigationItem.rightBarButtonItems = [
            UIBarButtonItem(barButtonSystemItem: .stop,
                target: self, action: #selector(actionToggleLogOutput)),
            UIBarButtonItem(barButtonSystemItem: .trash,
                target: self, action: #selector(actionClearLogOutput))
        ]
        vc.title = localize("game.menu.log_output", nil)

        logTableView = UITableView(frame: frame)
        // logTableView.allowsSelection = false
        logTableView.autoresizingMask = [.flexibleHeight, .flexibleWidth]
        logTableView.backgroundColor = .clear
        logTableView.contentInset = UIEdgeInsets(top: navigationBar.frame.size.height, left: 0, bottom: 0, right: 0)
        logTableView.dataSource = self
        logTableView.delegate = self
        logTableView.layoutMargins = .zero
        logTableView.rowHeight = 20
        logTableView.separatorInset = .zero
        logTableView.separatorStyle = .none
        addSubview(logTableView)
        addSubview(navigationBar)

        canAppendToLog = true
        actionStartStopLogOutput()

        PLLogOutputView.current = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return PLLogOutputView.logLines.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        var cell = tableView.dequeueReusableCell(withIdentifier: "cell")

        if cell == nil {
            cell = UITableViewCell(style: .subtitle, reuseIdentifier: "cell")
            cell!.backgroundColor = .clear
            // cell.selectionStyle = .none
            cell!.textLabel?.font = UIFont(name: "Menlo-Regular", size: 16)
            cell!.textLabel?.textColor = .white
        }
        cell!.textLabel?.text = PLLogOutputView.logLines[indexPath.row]

        return cell!
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)

        let cell = tableView.cellForRow(at: indexPath)!
        let line = cell.textLabel?.text ?? ""
        if line.isEmpty || line == "\n" {
            return
        }

        let alert = UIAlertController(title: nil, message: line, preferredStyle: .actionSheet)
        alert.popoverPresentationController?.sourceView = cell
        alert.popoverPresentationController?.sourceRect = cell.bounds
        let share = UIAlertAction(title: localize(localize("Share", nil), nil), style: .default) { _ in
            let activityVC = UIActivityViewController(activityItems: [line], applicationActivities: nil)
            activityVC.popoverPresentationController?.sourceView = self.navigationBar
            activityVC.popoverPresentationController?.sourceRect = self.navigationBar.bounds
            currentVC().present(activityVC, animated: true, completion: nil)
        }
        let cancel = UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil)
        alert.addAction(share)
        alert.addAction(cancel)
        currentVC().present(alert, animated: true, completion: nil)
    }

    @objc private func actionClearLogOutput() {
        PLLogOutputView.logLines.removeAll()
        logTableView.reloadData()
    }

    // Returns a file URL to share, prepared off the main thread. Small logs
    // are shared as-is; large ones are copied to a bounded head+tail file
    // (header kept for environment info, tail kept for the crash) so the
    // share sheet never has to chew through a multi-megabyte log.
    // The previous run's log is the one worth sending: by the time a user
    // shares, latestlog.txt is the fresh run that replaced the crash they
    // are reporting. Fall back to the current log only when no old log
    // exists yet (first run).
    private class func shareableLogPath() -> String? {
        guard let home = getenv("AME_HOME") else { return nil }
        let homeString = String(cString: home)
        let oldPath = "\(homeString)/latestlog.old.txt"
        if FileManager.default.fileExists(atPath: oldPath) { return oldPath }
        return "\(homeString)/latestlog.txt"
    }

    private class func preparedShareURLForLatestlog() -> URL? {
        guard let path = shareableLogPath() else { return nil }
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        let fileSize = handle.seekToEndOfFile()
        let kShareLimit: UInt64 = 1024 * 1024
        if fileSize <= kShareLimit {
            handle.closeFile()
            return URL(fileURLWithPath: path)
        }
        let kHeadBytes: UInt64 = 16 * 1024
        let kTailBytes: UInt64 = 512 * 1024
        handle.seek(toFileOffset: 0)
        let head = handle.readData(ofLength: Int(kHeadBytes))
        handle.seek(toFileOffset: fileSize - kTailBytes)
        let tail = handle.readDataToEndOfFile()
        handle.closeFile()

        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("latestlog-share")
        try? FileManager.default.createDirectory(atPath: dir,
            withIntermediateDirectories: true, attributes: nil)
        let sharePath = (dir as NSString).appendingPathComponent((path as NSString).lastPathComponent)
        var data = Data(head)
        let marker = String(format:
            "\n... (middle of log omitted for sharing: %llu bytes total, head and tail kept) ...\n",
            fileSize)
        data.append(marker.data(using: .utf8)!)
        data.append(tail)
        if (try? data.write(to: URL(fileURLWithPath: sharePath), options: [.atomic])) == nil {
            return nil
        }
        return URL(fileURLWithPath: sharePath)
    }

    // Newest hs_err_pid*.log in the instance folders, or nil when there is
    // none. A native crash (SIGSEGV and friends) leaves the exact faulting
    // stack only in this file; the log alone just says the game died. The
    // JVM writes it into the game's working directory, which is the
    // instance folder, so only that level is scanned -- no recursive walk
    // through mods and worlds. (Mohamed, 2026-12-20: Share Log should
    // include it whenever it exists.)
    private class func newestHsErrURL() -> URL? {
        guard let home = getenv("AME_HOME") else { return nil }
        let fm = FileManager.default
        let instances = "\(String(cString: home))/instances"
        var dirs: [String] = [instances]
        for name in (try? fm.contentsOfDirectory(atPath: instances)) ?? [] {
            let path = (instances as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue {
                dirs.append(path)
            }
        }
        var newest: URL?
        var newestDate: Date?
        for dir in dirs {
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
                if !name.hasPrefix("hs_err_pid") || !name.hasSuffix(".log") { continue }
                let path = (dir as NSString).appendingPathComponent(name)
                let modified = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date
                if newestDate == nil || (modified != nil && modified!.compare(newestDate!) == .orderedDescending) {
                    newestDate = modified
                    newest = URL(fileURLWithPath: path)
                }
            }
        }
        return newest
    }

    // Shares latestlog.txt from anywhere (main menu or crash screen). The
    // bounded head+tail preparation runs off the main thread; presenter and
    // sourceView are only used to present/popover-anchor the share sheet.
    @objc(shareLatestlogFromPresenter:sourceView:)
    class func shareLatestlog(fromPresenter presenter: UIViewController?, sourceView: UIView?) {
        if shareInProgress { return }
        shareInProgress = true
        DispatchQueue.global(qos: .userInitiated).async {
            let shareURL = preparedShareURLForLatestlog()
            let hsErrURL = newestHsErrURL()
            DispatchQueue.main.async {
                shareInProgress = false
                // Old log as before, plus the newest hs_err when one exists;
                // with no hs_err this is exactly the old single-file share.
                var items: [Any] = []
                if let shareURL = shareURL {
                    items.append(shareURL.lastPathComponent)
                    items.append(shareURL)
                }
                if let hsErrURL = hsErrURL {
                    items.append(hsErrURL.lastPathComponent)
                    items.append(hsErrURL)
                }
                if items.isEmpty {
                    items.append("latestlog.old.txt was not available")
                }
                let activityVC = UIActivityViewController(
                    activityItems: items, applicationActivities: nil)
                let anchor = sourceView ?? presenter?.view
                activityVC.popoverPresentationController?.sourceView = anchor
                activityVC.popoverPresentationController?.sourceRect = anchor?.bounds ?? .zero
                let target = presenter ?? currentVC()
                if target?.view.window != nil {
                    target?.present(activityVC, animated: true, completion: nil)
                }
            }
        }
    }

    @objc private func actionShareLatestlog() {
        PLLogOutputView.shareLatestlog(fromPresenter: currentVC(), sourceView: navigationBar)
    }

    private func latestLogTail(maxCharacters: Int) -> String {
        guard let path = PLLogOutputView.shareableLogPath() else {
            return "(latestlog.old.txt was not available)"
        }

        guard let handle = FileHandle(forReadingAtPath: path) else {
            return "(latestlog.old.txt was not available)"
        }

        // Read a bounded chunk from the end of the file: crash logs can be
        // large, and the issue URL has a practical length limit even after
        // percent-encoding. The chunk is much larger than what fits in the
        // URL so the crash itself can be found even when a long shutdown
        // dump follows it.
        let fileSize = handle.seekToEndOfFile()
        let bytesToRead = min(fileSize, 524288)
        handle.seek(toFileOffset: fileSize - bytesToRead)
        let data = handle.readDataToEndOfFile()
        handle.closeFile()

        var log = String(data: data, encoding: .utf8)
        if log == nil {
            log = String(data: data, encoding: .isoLatin1)
        }
        guard let log = log, !log.isEmpty else { return "(log was empty)" }

        let lines = log.components(separatedBy: "\n")

        // The tail alone is often just the shutdown dump, with the actual
        // exception far above it. Extract the last crash block instead:
        // exception/error lines, their "Caused by:" chain and the first
        // stack frames, then add a small tail for context.
        let crashRegex = try! NSRegularExpression(
            pattern: "(Exception|Error|Caused by:|Suppressed:|Description:|---- Minecraft Crash Report ----|/FATAL)",
            options: [])
        func isCrashLine(_ line: String) -> Bool {
            return crashRegex.firstMatch(in: line, options: [],
                range: NSRange(location: 0, length: (line as NSString).length)) != nil
        }
        var excerpt: [String] = []
        var seen: Set<String> = []
        var lastCrashIndex = -1
        var i = lines.count - 1
        while i >= 0 {
            let line = lines[i]
            if line.contains("Amethyst shutdown dump") {
                i -= 1
                continue
            }
            if isCrashLine(line) {
                lastCrashIndex = i
                break
            }
            i -= 1
        }
        if lastCrashIndex >= 0 {
            // Walk back to the start of this crash block so the first
            // exception line is included, not only its last "Caused by:".
            var start = lastCrashIndex
            while start > 0 {
                let prev = lines[start - 1]
                let isFrame = prev.contains("\tat ") || prev.contains("... ")
                let isCrash = isCrashLine(prev)
                if !isFrame && !isCrash { break }
                start -= 1
            }
            var framesKept = 0
            var index = start
            while index < lines.count && excerpt.count < 60 {
                let line = lines[index]
                index += 1
                if line.contains("Amethyst shutdown dump") { continue }
                let isFrame = line.contains("\tat ") || line.contains("... ")
                let isCrash = isCrashLine(line)
                if !isFrame && !isCrash {
                    if !excerpt.isEmpty { break }
                    continue
                }
                if isFrame {
                    framesKept += 1
                    if framesKept > 15 { continue }
                }
                // The same line is often logged to both STDOUT and STDERR.
                let key = line.replacingOccurrences(of: "[STDOUT]: ", with: "")
                    .replacingOccurrences(of: "[STDERR]: ", with: "")
                if seen.contains(key) { continue }
                seen.insert(key)
                excerpt.append(line)
            }
        }

        // Small tail for context, without the shutdown-dump noise.
        var tailLines: [String] = []
        for line in lines {
            if line.contains("Amethyst shutdown dump") { continue }
            tailLines.append(line)
        }
        var tail = tailLines.joined(separator: "\n")

        var result: String
        if !excerpt.isEmpty {
            let excerptBudget = maxCharacters * 2 / 3
            var excerptText = excerpt.joined(separator: "\n")
            if (excerptText as NSString).length > excerptBudget {
                excerptText = (excerptText as NSString).substring(to: excerptBudget)
            }
            let tailBudget = maxCharacters > (excerptText as NSString).length + 32
                ? maxCharacters - (excerptText as NSString).length - 32 : 0
            if (tail as NSString).length > tailBudget {
                tail = tailBudget > 0
                    ? (tail as NSString).substring(from: (tail as NSString).length - tailBudget) : ""
                let firstNewline = (tail as NSString).range(of: "\n")
                if firstNewline.location != NSNotFound && firstNewline.location + 1 < (tail as NSString).length {
                    tail = (tail as NSString).substring(from: firstNewline.location + 1)
                }
            }
            result = String(format: "... (crash excerpt)\n%@\n... (log tail)\n%@",
                excerptText, tail)
        } else if (tail as NSString).length > maxCharacters {
            result = (tail as NSString).substring(from: (tail as NSString).length - maxCharacters)
            let firstNewline = (result as NSString).range(of: "\n")
            if firstNewline.location != NSNotFound && firstNewline.location + 1 < (result as NSString).length {
                result = (result as NSString).substring(from: firstNewline.location + 1)
            }
            result = "... (log truncated)\n" + result
        } else {
            result = tail
        }

        // Keep the Markdown code fence intact and avoid posting obvious secrets
        // if a launcher/auth library happened to log one.
        result = result.replacingOccurrences(of: "```", with: "` ` `")
        let secretRegex = try! NSRegularExpression(
            pattern: "(?i)(access[_-]?token|refresh[_-]?token|password|authorization|api[_-]?key|secret)(\\s*[:=]\\s*)\\S+",
            options: [])
        result = secretRegex.stringByReplacingMatches(in: result, options: [],
            range: NSRange(location: 0, length: (result as NSString).length),
            withTemplate: "$1$2[redacted]")
        let bearerRegex = try! NSRegularExpression(
            pattern: "(?i)Bearer\\s+\\S+", options: [])
        result = bearerRegex.stringByReplacingMatches(in: result, options: [],
            range: NSRange(location: 0, length: (result as NSString).length),
            withTemplate: "Bearer [redacted]")
        return result
    }

    @objc private func actionReportCrashOnGitHub() {
        // Build the (already length-capped) issue URL off the main thread so
        // the crash screen buttons never wait on file reading or regexes.
        DispatchQueue.global(qos: .userInitiated).async {
            guard let issueURL = self.crashReportIssueURL() else { return }
            DispatchQueue.main.async {
                UIApplication.shared.open(issueURL, options: [:], completionHandler: nil)
            }
        }
    }

    private func crashReportIssueURL() -> URL? {
        let title = String(format: "Crash report (exit code %d)", PLLogOutputView.fatalExitCode)
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        var logCharacters = 3500
        var issueURL: URL?

        // Percent-encoding can expand the log several times over. Shrink the
        // included tail until the complete prefilled issue URL stays usable.
        while true {
            let log = latestLogTail(maxCharacters: logCharacters)
            let body = String(format:
                "## What happened?\n" +
                 "<!-- Please describe what you were doing when Amethyst crashed. -->\n\n" +
                 "## Device info\n" +
                 "- Amethyst version: %@ (%@)\n" +
                 "- Device: %@\n" +
                 "- OS: %@ %@\n" +
                 "- Exit code: %d\n\n" +
                 "## Latest log (crash excerpt + tail)\n" +
                 "```text\n%@\n```\n\n" +
                 "_The log above is excerpted to fit the issue URL. Use the share button on the crash screen if the full log is requested._",
                appVersion, appBuild, UIDevice.current.model,
                UIDevice.current.systemName, UIDevice.current.systemVersion,
                PLLogOutputView.fatalExitCode, log)

            var components = URLComponents()
            components.scheme = "https"
            components.host = "github.com"
            components.path = "/Ayan4k/Amethyst-iOS/issues/new"
            components.queryItems = [
                URLQueryItem(name: "title", value: title),
                URLQueryItem(name: "body", value: body)
            ]
            issueURL = components.url
            if (issueURL?.absoluteString.count ?? 0) <= 7500 || logCharacters <= 500 { break }
            logCharacters /= 2
        }

        return issueURL
    }

    @objc func actionStartStopLogOutput() {
        canAppendToLog = !canAppendToLog
        let item = navigationBar.items![0]
        item.leftBarButtonItem =
            UIBarButtonItem(barButtonSystemItem:
                canAppendToLog ? .pause : .play,
            target: self, action: #selector(actionStartStopLogOutput))
    }

    @objc func actionToggleLogOutput() {
        if PLLogOutputView.fatalErrorOccurred {
            UIApplication.shared.perform(Selector(("suspend")))
            fatalExitGroup?.leave()
            return
        }

        if navController.view.isHidden {
            // Lines were only stored (capped) while hidden; refresh once now.
            logTableView.reloadData()
            if !PLLogOutputView.logLines.isEmpty {
                logTableView.scrollToRow(
                    at: IndexPath(row: PLLogOutputView.logLines.count - 1, section: 0),
                    at: .bottom, animated: false)
            }
        }
        // Computed but unused in the original; the transition below always
        // uses curveEaseOut.
        let opt: UIView.AnimationOptions = navController.view.isHidden ? .curveEaseOut : .curveEaseIn
        _ = opt
        UIView.transition(with: self, duration: 0.4, options: .curveEaseOut, animations: {
            var frame = self.frame
            frame.origin.y = self.navController.view.isHidden ? 0 : frame.size.height
            self.navController.view.isHidden = false
            self.frame = frame
        }, completion: { _ in
            self.navController.view.isHidden = self.frame.origin.y != 0
        })
    }

    // Main thread only. Replaces the visible lines with a bounded tail and
    // reloads once, instead of one table insert + scroll per line.
    private class func _showLogLines(_ lines: [String]) {
        logLines.removeAll()
        let start = lines.count > kMaxLogLines ? lines.count - kMaxLogLines : 0
        logLines.append(contentsOf: lines[start..<lines.count])
        current?.logTableView.reloadData()
        if !logLines.isEmpty {
            current?.logTableView.scrollToRow(
                at: IndexPath(row: logLines.count - 1, section: 0),
                at: .bottom, animated: false)
        }
    }

    @objc(appendToLog:)
    class func appendToLog(_ string: String) {
        DispatchQueue.main.async {
            // After a fatal exit the crash screen owns the UI; queued log
            // chunks must drain instantly instead of rebuilding the table.
            if fatalErrorOccurred { return }
            let lines = string.components(separatedBy: .newlines)
            for line in lines {
                if !line.isEmpty { logLines.append(line) }
            }
            if logLines.count > kMaxLogLines {
                logLines.removeSubrange(0..<(logLines.count - kMaxLogLines))
            }
            // While the log view is hidden, storing the capped tail is
            // enough; reloading/scrolling a hidden table per chunk is what
            // starved the main thread during heavy logging.
            if current?.navController.view.isHidden != false { return }
            current?.logTableView.reloadData()
            if !logLines.isEmpty {
                current?.logTableView.scrollToRow(
                    at: IndexPath(row: logLines.count - 1, section: 0),
                    at: .bottom, animated: false)
            }
        }
    }

    @objc(handleExitCode:)
    class func handleExitCode(_ code: Int32) -> Bool {
        guard let current = current else { return false }
        // Mark fatal synchronously, before queueing UI work: append blocks
        // already sitting on the main queue then drain as no-ops instead of
        // rebuilding the table ahead of the crash screen and share tap.
        fatalErrorOccurred = true
        fatalExitCode = code
        canAppendToLog = false
        DispatchQueue.main.async {
            // Cleanup navigation bar first so share/report are tappable
            // immediately, before any log reading happens.
            let navigationBar = current.navigationBar!
            navigationBar.topItem?.title = String(format:
                localize("game.title.exit_code", nil), code)
            let shareItem = UIBarButtonItem(
                barButtonSystemItem: .action,
                target: current, action: #selector(actionShareLatestlog))
            let reportItem = UIBarButtonItem(
                title: "Report on GitHub", style: .plain,
                target: current, action: #selector(actionReportCrashOnGitHub))
            navigationBar.items![0].leftBarButtonItems = [shareItem, reportItem]
            let exitItem = navigationBar.items![0].rightBarButtonItems![0]
            navigationBar.items![0].rightBarButtonItems = nil
            navigationBar.items![0].rightBarButtonItem = exitItem

            // Show directly instead of actionToggleLogOutput: that action
            // now treats a tap as "exit" because fatal is already marked.
            if current.navController.view.isHidden {
                UIView.transition(with: current, duration: 0.4,
                    options: .curveEaseOut, animations: {
                    var frame = current.frame
                    frame.origin.y = 0
                    current.navController.view.isHidden = false
                    current.frame = frame
                }, completion: nil)
            }
            _showLogLines(logLines)
        }
        // Load the final tail from disk off the main thread, reading only
        // the last chunk of the file. The old code read the entire
        // latestlog.txt synchronously on the main queue and split every
        // line, which froze the crash screen on large logs. The short
        // delay lets the logging thread flush the last lines first.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.3) {
            // Keep a bounded copy in the crash history (last 10) so it can
            // be viewed/shared later from the menu or Settings.
            AMEWorldsHistory.archiveCrashLog(withExitCode: code)
            guard let home = getenv("AME_HOME") else { return }
            let path = "\(String(cString: home))/latestlog.txt"
            guard let handle = FileHandle(forReadingAtPath: path) else { return }
            let fileSize = handle.seekToEndOfFile()
            let bytesToRead = min(fileSize, 256 * 1024)
            handle.seek(toFileOffset: fileSize - bytesToRead)
            let data = handle.readDataToEndOfFile()
            handle.closeFile()
            guard let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1) else { return }
            let lines = text.components(separatedBy: .newlines)
            let start = lines.count > 200 ? lines.count - 200 : 0
            var tail: [String] = ["... (latestlog.txt)"]
            tail.append(contentsOf: lines[start..<lines.count])
            DispatchQueue.main.async {
                _showLogLines(tail)
            }
        }
        return true
    }
}
