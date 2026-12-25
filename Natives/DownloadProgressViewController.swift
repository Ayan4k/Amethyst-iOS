import UIKit
import Darwin

// Converted from DownloadProgressViewController.h/.m (Objective-C) to
// Swift/UIKit, preserving layout, behaviour, ordering, strings and
// constants exactly. Assumes the bridging header exposes the existing
// core headers (MinecraftResourceDownloadTask.h and
// external/Apple/WFWorkflowProgressView.h).

// Turns raw byte counts into a stable "42% · 12 MB of 30 MB · 3.2 MB/s · ~6s"
// line. Speed is smoothed (exponential average) and the text is only
// recomputed a few times per second, so progress labels do not flicker
// or jump around while a download runs. Shared by every download UI:
// version/modpack sheet, mod/resource/shader installs, Forge installer.
@objc(DownloadSpeedTracker)
class DownloadSpeedTracker: NSObject {

    private var lastSampleTime: TimeInterval = 0
    private var lastSampleCompleted: Int64 = 0
    private var smoothedSpeed: Double = 0 // bytes per second, 0 = unknown
    private var cachedDetail: String?
    private var cachedAt: TimeInterval = 0

    @objc func reset() {
        lastSampleTime = 0
        lastSampleCompleted = 0
        smoothedSpeed = 0
        cachedDetail = nil
        cachedAt = 0
    }

    private class func etaString(_ seconds: TimeInterval) -> String {
        let total = Int64(seconds.rounded())
        if total < 60 { return String(format: "~%llds", max(total, 1)) }
        if total < 3600 { return String(format: "~%lldm %02llds", total / 60, total % 60) }
        return String(format: "~%lldh %02lldm", total / 3600, (total % 3600) / 60)
    }

    // Feed the latest counts; returns the line to display. Segments whose
    // value is not known yet (no total, no speed sample) are left out.
    @objc(detailForCompleted:total:)
    func detail(forCompleted completed: Int64, total: Int64) -> String {
        let now = Date.timeIntervalSinceReferenceDate
        if completed < lastSampleCompleted {
            // A new file/batch restarted the count (retry, next dependency).
            reset()
        }
        if lastSampleTime > 0 {
            let dt = now - lastSampleTime
            if dt >= 0.25 {
                let instant = Double(completed - lastSampleCompleted) / dt
                // Smooth hard: raw chunk rates swing wildly and make the
                // ETA unreadable. A stalled download decays towards 0.
                smoothedSpeed = smoothedSpeed > 0
                    ? smoothedSpeed * 0.7 + instant * 0.3
                    : instant
                lastSampleTime = now
                lastSampleCompleted = completed
            }
        } else {
            lastSampleTime = now
            lastSampleCompleted = completed
        }
        // Rebuild the text at most ~4x/sec; between rebuilds the caller
        // keeps showing the same string, so the layout stays put.
        if let cachedDetail = cachedDetail, now - cachedAt < 0.25 {
            return cachedDetail
        }
        var parts: [String] = []
        if total > 0 {
            let percent = Int(min(100.0, max(0.0, 100.0 * Double(completed) / Double(total))))
            parts.append(String(format: "%d%%", percent))
            parts.append(String(format: "%@ of %@",
                ByteCountFormatter.string(fromByteCount: completed, countStyle: .file),
                ByteCountFormatter.string(fromByteCount: total, countStyle: .file)))
        } else if completed > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: completed, countStyle: .file))
        }
        if smoothedSpeed >= 1024 {
            parts.append(String(format: "%@/s",
                ByteCountFormatter.string(fromByteCount: Int64(smoothedSpeed), countStyle: .file)))
            if total > completed {
                parts.append(DownloadSpeedTracker.etaString(Double(total - completed) / smoothedSpeed))
            }
        }
        cachedDetail = parts.joined(separator: " · ")
        cachedAt = now
        return cachedDetail!
    }
}

@objc(DownloadProgressViewController)
class DownloadProgressViewController: UITableViewController {

    @objc var task: MinecraftResourceDownloadTask!

    private var fileListCount: Int = 0
    private var summaryPercentLabel: UILabel!
    private var summaryDetailLabel: UILabel!
    private var summaryProgressView: UIProgressView!
    private var speedTracker: DownloadSpeedTracker!

    // KVO contexts; the original used the addresses of two statics.
    private static var cellProgressObserverContextStorage: UInt8 = 0
    private static var totalProgressObserverContextStorage: UInt8 = 0
    private static var cellProgressObserverContext: UnsafeMutableRawPointer {
        return UnsafeMutableRawPointer(&cellProgressObserverContextStorage)
    }
    private static var totalProgressObserverContext: UnsafeMutableRawPointer {
        return UnsafeMutableRawPointer(&totalProgressObserverContextStorage)
    }

    // Associated-object keys; the original used the @"cell" / @"progress"
    // string literals as keys, only ever within this file.
    private static var cellAssociatedKeyStorage: UInt8 = 0
    private static var progressAssociatedKeyStorage: UInt8 = 0
    private static var cellAssociatedKey: UnsafeRawPointer {
        return UnsafeRawPointer(&cellAssociatedKeyStorage)
    }
    private static var progressAssociatedKey: UnsafeRawPointer {
        return UnsafeRawPointer(&progressAssociatedKeyStorage)
    }

    @objc(initWithTask:)
    init(task: MinecraftResourceDownloadTask) {
        super.init(nibName: nil, bundle: nil)
        self.task = task
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func loadView() {
        super.loadView()
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(actionClose))
        // Cancel actually stops the download (for a wrong-version pick);
        // Close only dismisses this sheet while downloading continues.
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(actionCancel))
        navigationItem.leftBarButtonItem?.tintColor = .systemRed
        tableView.allowsSelection = false

        // Load WFWorkflowProgressView
        dlopen("/System/Library/PrivateFrameworks/WorkflowUIServices.framework/WorkflowUIServices", RTLD_GLOBAL)

        // Fixed-height summary header: overall percent, bytes, speed and
        // ETA in one place. The height never changes while downloading,
        // so the file list below does not jump; labels use monospaced
        // digits so changing numbers do not shift the text either.
        speedTracker = DownloadSpeedTracker()
        let header = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.size.width, height: 92))
        summaryPercentLabel = UILabel()
        summaryPercentLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 28, weight: .semibold)
        summaryPercentLabel.text = "0%"
        summaryDetailLabel = UILabel()
        summaryDetailLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        summaryDetailLabel.textColor = .secondaryLabel
        summaryDetailLabel.numberOfLines = 1
        summaryDetailLabel.lineBreakMode = .byTruncatingTail
        summaryProgressView = UIProgressView(progressViewStyle: .default)
        for view in [summaryPercentLabel!, summaryDetailLabel!, summaryProgressView!] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
        }
        let margins = header.layoutMarginsGuide
        NSLayoutConstraint.activate([
            summaryPercentLabel.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            summaryPercentLabel.topAnchor.constraint(equalTo: header.topAnchor, constant: 12),
            summaryPercentLabel.trailingAnchor.constraint(lessThanOrEqualTo: margins.trailingAnchor),
            summaryDetailLabel.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            summaryDetailLabel.topAnchor.constraint(equalTo: summaryPercentLabel.bottomAnchor, constant: 2),
            summaryDetailLabel.trailingAnchor.constraint(lessThanOrEqualTo: margins.trailingAnchor),
            summaryProgressView.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            summaryProgressView.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            summaryProgressView.topAnchor.constraint(equalTo: summaryDetailLabel.bottomAnchor, constant: 8),
            summaryProgressView.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -12),
        ])
        tableView.tableHeaderView = header
    }

    private func updateSummary() {
        let progress = task.textProgress!
        let total = progress.totalUnitCount
        let completed = progress.completedUnitCount
        var fraction = task.progress.fractionCompleted
        if total > 0 {
            fraction = min(1.0, max(0.0, Double(completed) / Double(total)))
        }
        summaryPercentLabel.text = String(format: "%d%%", Int((fraction * 100).rounded()))
        // Animated so the bar glides between updates instead of stepping.
        summaryProgressView.setProgress(Float(fraction), animated: true)
        var detail = speedTracker.detail(forCompleted: completed, total: total)
        // Drop the leading percent segment: the big label already shows it.
        let separator = (detail as NSString).range(of: " · ")
        let firstSegment = separator.location == NSNotFound ? detail : (detail as NSString).substring(to: separator.location)
        if firstSegment.hasSuffix("%") {
            detail = separator.location == NSNotFound ? "" : (detail as NSString).substring(from: separator.location + separator.length)
        }
        summaryDetailLabel.text = detail
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        task.textProgress.addObserver(self,
            forKeyPath: "fractionCompleted",
            options: [.initial],
            context: DownloadProgressViewController.totalProgressObserverContext)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)

        task.textProgress.removeObserver(self, forKeyPath: "fractionCompleted")
    }

    @objc private func actionClose() {
        navigationController?.dismiss(animated: true, completion: nil)
    }

    @objc private func actionCancel() {
        navigationItem.leftBarButtonItem?.isEnabled = false
        task.cancelDownload()
        actionClose()
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        let progress = object as! Progress
        if context == DownloadProgressViewController.cellProgressObserverContext {
            guard let cell = objc_getAssociatedObject(progress, DownloadProgressViewController.cellAssociatedKey) as? UITableViewCell else {
                return
            }
            DispatchQueue.main.async {
                cell.detailTextLabel?.text = self.cellDetail(for: progress)
                let progressView = cell.accessoryView as? WFWorkflowProgressView
                progressView?.fractionCompleted = CGFloat(progress.fractionCompleted)
                if progress.isFinished {
                    progressView?.transitionCompletedLayer(toVisible: true, animated: false, haptic: false)
                }
            }
        } else if context == DownloadProgressViewController.totalProgressObserverContext {
            DispatchQueue.main.async {
                self.updateSummary()
                self.title = progress.localizedDescription
                if progress.isFinished {
                    self.navigationItem.leftBarButtonItem?.isEnabled = false
                }
                if self.fileListCount != self.task.fileList.count {
                    self.tableView.reloadData()
                }
                self.fileListCount = self.task.fileList.count
            }
        } else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
        }
    }

    private func cellDetail(for progress: Progress) -> String {
        let detail = progress.localizedAdditionalDescription
        if progress.totalUnitCount <= 0 { return detail }
        let percent = Int(min(100.0, max(0.0, progress.fractionCompleted * 100)))
        return !detail.isEmpty
            ? String(format: "%d%% · %@", percent, detail)
            : String(format: "%d%%", percent)
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return task.fileList.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        var cell = tableView.dequeueReusableCell(withIdentifier: "cell")

        if cell == nil {
            cell = UITableViewCell(style: .subtitle, reuseIdentifier: "cell")
            // The original allocates through NSClassFromString after the
            // dlopen in loadView; messaging a nil class was a no-op there.
            if let progressViewClass = NSClassFromString("WFWorkflowProgressView") as? WFWorkflowProgressView.Type {
                let progressView = progressViewClass.init(frame: CGRect(x: 0, y: 0, width: 30, height: 30))
                progressView.resolvedTintColor = view.tintColor
                progressView.stopSize = 0
                cell!.accessoryView = progressView
            }
        }

        // Unset the last cell displaying the progress
        let lastProgress = objc_getAssociatedObject(cell!, DownloadProgressViewController.progressAssociatedKey) as? Progress
        if let lastProgress = lastProgress {
            objc_setAssociatedObject(lastProgress, DownloadProgressViewController.cellAssociatedKey, nil, .OBJC_ASSOCIATION_ASSIGN)
            // The original wraps this in @try/@catch; Swift cannot catch
            // the exception removeObserver raises for a missing observer.
            lastProgress.removeObserver(self, forKeyPath: "fractionCompleted")
        }

        let progress = task.progressList[indexPath.row] as! Progress
        objc_setAssociatedObject(cell!, DownloadProgressViewController.progressAssociatedKey, progress, .OBJC_ASSOCIATION_ASSIGN)
        objc_setAssociatedObject(progress, DownloadProgressViewController.cellAssociatedKey, cell!, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        progress.addObserver(self,
            forKeyPath: "fractionCompleted",
            options: [.initial],
            context: DownloadProgressViewController.cellProgressObserverContext)

        let progressView = cell!.accessoryView as? WFWorkflowProgressView
        if lastProgress?.isFinished == true {
            progressView?.reset()
        }
        progressView?.fractionCompleted = CGFloat(progress.fractionCompleted)
        progressView?.transitionCompletedLayer(toVisible: progress.isFinished, animated: false, haptic: false)
        progressView?.transitionRunningLayer(toVisible: !progress.isFinished, animated: false)

        cell!.textLabel?.text = task.fileList[indexPath.row] as? String
        cell!.detailTextLabel?.text = cellDetail(for: progress)
        return cell!
    }
}
