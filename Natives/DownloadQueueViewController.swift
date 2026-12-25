import UIKit

// Converted from DownloadQueueViewController.h/.m (Objective-C) to
// Swift/UIKit, preserving layout, behaviour, ordering, strings and
// constants exactly. Assumes the bridging header exposes the existing
// core headers (DownloadQueueManager.h, utils.h for localize()).

// The downloads list: active + queued jobs (reorderable, cancellable)
// and finished/failed/cancelled jobs (retryable). Reachable from the
// sidebar and by tapping the global download banner.
@objc(DownloadQueueViewController)
class DownloadQueueViewController: UITableViewController {

    private var refreshTimer: Timer?

    // Associated-object key; the original used the @"progressView"
    // string literal as key, only ever within this file.
    private static var progressViewAssociatedKeyStorage: UInt8 = 0
    private static var progressViewAssociatedKey: UnsafeRawPointer {
        return UnsafeRawPointer(&progressViewAssociatedKeyStorage)
    }

    override init(style: UITableView.Style) {
        super.init(style: style)
    }

    @objc override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(style: .insetGrouped)
        title = localize("downloads.title", nil)
    }

    // UIViewController's init() is a convenience initializer, so it
    // cannot be overridden; defining convenience init() here replaces
    // it for this class and routes through init(nibName:bundle:) above
    // (insetGrouped style + title), preserving DownloadQueueViewController().
    convenience init() {
        self.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    // Called dynamically by the sidebar menu ([vc imageName]).
    @objc func imageName() -> String {
        return "arrow.down.circle"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self,
            selector: #selector(queueChanged),
            name: DownloadQueueDidChangeNotification, object: nil)
        navigationItem.rightBarButtonItem = editButtonItem
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Presented from the banner: offer Close. In the sidebar it is a
        // normal destination and needs none.
        let modal = navigationController?.presentingViewController != nil &&
            navigationController?.viewControllers.first == self
        navigationItem.leftBarButtonItem = modal
            ? UIBarButtonItem(barButtonSystemItem: .close,
                  target: self, action: #selector(actionClose))
            : nil
        queueChanged()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            // Live percent/sizes without rebuilding the list under the
            // player's finger while reordering.
            if self?.tableView.isEditing == false {
                self?.tableView.reloadData()
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    @objc private func actionClose() {
        navigationController?.dismiss(animated: true, completion: nil)
    }

    private var pendingJobs: [DownloadQueueJob] {
        var jobs: [DownloadQueueJob] = []
        for job in DownloadQueueManager.shared().jobs {
            if job.state == .active || job.state == .queued {
                jobs.append(job)
            }
        }
        return jobs
    }

    private var doneJobs: [DownloadQueueJob] {
        var jobs: [DownloadQueueJob] = []
        for job in DownloadQueueManager.shared().jobs {
            if job.state != .active && job.state != .queued {
                jobs.append(job)
            }
        }
        return jobs
    }

    @objc private func queueChanged() {
        var items: [UIBarButtonItem] = []
        if !pendingJobs.isEmpty {
            items.append(UIBarButtonItem(title: localize("downloads.cancel_all", nil),
                style: .plain, target: self, action: #selector(cancelAll)))
        }
        if !doneJobs.isEmpty {
            items.append(UIBarButtonItem(title: localize("downloads.clear_finished", nil),
                style: .plain, target: self, action: #selector(clearFinished)))
        }
        toolbarItems = items
        navigationController?.isToolbarHidden = items.isEmpty
        tableView.reloadData()
    }

    @objc private func cancelAll() {
        DownloadQueueManager.shared().cancelAllJobs()
    }

    @objc private func clearFinished() {
        DownloadQueueManager.shared().clearFinishedJobs()
    }

    // MARK: - Table

    override func numberOfSections(in tableView: UITableView) -> Int {
        return 2
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return section == 0 ? max(1, pendingJobs.count)
                            : max(1, doneJobs.count)
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        return localize(section == 0 ? "downloads.section.pending" : "downloads.section.done", nil)
    }

    private func jobAtIndexPath(_ indexPath: IndexPath) -> DownloadQueueJob? {
        let jobs = indexPath.section == 0 ? pendingJobs : doneJobs
        return indexPath.row < jobs.count ? jobs[indexPath.row] : nil
    }

    private func statusText(for job: DownloadQueueJob) -> String {
        var parts: [String] = []
        if let subtitle = job.subtitle, !subtitle.isEmpty {
            parts.append(subtitle)
        }
        switch job.state {
        case .active:
            let progress = job.progressProvider?()
            if let progress = progress, progress.totalUnitCount > 0 {
                let received = ByteCountFormatter.string(fromByteCount: progress.completedUnitCount,
                    countStyle: .file)
                let total = ByteCountFormatter.string(fromByteCount: progress.totalUnitCount,
                    countStyle: .file)
                parts.append(String(format: "%d%% · %@ / %@",
                    Int(progress.fractionCompleted * 100), received, total))
                // Speed/ETA when the starter reports them (version
                // downloads fill throughput/estimatedTimeRemaining).
                if !progress.localizedAdditionalDescription.isEmpty {
                    parts.append(progress.localizedAdditionalDescription)
                }
            } else {
                parts.append(localize("downloads.state.downloading", nil))
            }
        case .queued:
            parts.append(localize(job.restoredPaused
                ? "downloads.state.paused" : "downloads.state.queued", nil))
        case .finished:
            parts.append(localize("downloads.state.finished", nil))
        case .failed:
            if let errorMessage = job.errorMessage, !errorMessage.isEmpty {
                parts.append(errorMessage)
            } else {
                parts.append(localize("downloads.state.failed", nil))
            }
        case .cancelled:
            parts.append(localize("downloads.state.cancelled", nil))
        @unknown default:
            break
        }
        return parts.joined(separator: " · ")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        var cell = tableView.dequeueReusableCell(withIdentifier: "job")
        if cell == nil {
            cell = UITableViewCell(style: .subtitle, reuseIdentifier: "job")
            let progress = UIProgressView(frame: CGRect(x: 0, y: 0, width: 60, height: 4))
            objc_setAssociatedObject(cell!, DownloadQueueViewController.progressViewAssociatedKey, progress, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        let job = jobAtIndexPath(indexPath)
        let progressView = objc_getAssociatedObject(cell!, DownloadQueueViewController.progressViewAssociatedKey) as! UIProgressView
        cell!.accessoryView = progressView
        guard let job = job else {
            cell!.textLabel?.text = localize(indexPath.section == 0
                ? "downloads.empty.pending" : "downloads.empty.done", nil)
            cell!.detailTextLabel?.text = nil
            cell!.textLabel?.textColor = .secondaryLabel
            cell!.selectionStyle = .none
            progressView.isHidden = true
            return cell!
        }
        cell!.textLabel?.text = job.title
        cell!.textLabel?.textColor = .label
        cell!.detailTextLabel?.text = statusText(for: job)
        cell!.detailTextLabel?.numberOfLines = 2
        let progress = job.state == .active ? job.progressProvider?() : nil
        progressView.isHidden = progress == nil || progress!.totalUnitCount <= 0
        progressView.progress = Float(progress?.fractionCompleted ?? 0)
        // Version/modpack jobs open the per-file progress sheet.
        cell!.selectionStyle = job.detailTask != nil ? .default : .none
        cell!.accessoryType = job.detailTask != nil ? .disclosureIndicator : .none
        if job.detailTask != nil { cell!.accessoryView = nil }
        return cell!
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let job = jobAtIndexPath(indexPath)
        guard let detailTask = job?.detailTask as? MinecraftResourceDownloadTask else { return }
        let detail = DownloadProgressViewController(task: detailTask)
        let nav = UINavigationController(rootViewController: detail)
        present(nav, animated: true, completion: nil)
    }

    // MARK: - Swipe actions / reorder

    override func tableView(_ tableView: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let job = jobAtIndexPath(indexPath) else { return nil }
        var actions: [UIContextualAction] = []
        let manager = DownloadQueueManager.shared()
        if job.state == .active || job.state == .queued {
            actions.append(UIContextualAction(style: .destructive,
                title: localize("Cancel", nil)) { _, _, done in
                    manager.cancelJob(job)
                    done(true)
                })
        } else {
            if job.canRetry {
                actions.append(UIContextualAction(style: .normal,
                    title: localize("downloads.retry", nil)) { _, _, done in
                        manager.retryJob(job)
                        done(true)
                    })
            }
            actions.append(UIContextualAction(style: .destructive,
                title: localize("downloads.remove", nil)) { _, _, done in
                    manager.removeJob(job)
                    done(true)
                })
        }
        if job.restoredPaused {
            actions.insert(UIContextualAction(style: .normal,
                title: localize("downloads.resume", nil)) { _, _, done in
                    manager.retryJob(job)
                    done(true)
                }, at: 0)
        }
        return UISwipeActionsConfiguration(actions: actions)
    }

    override func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        let job = jobAtIndexPath(indexPath)
        return job != nil && job!.state == .queued
    }

    override func tableView(_ tableView: UITableView,
        targetIndexPathForMoveFromRowAt sourceIndexPath: IndexPath,
        toProposedIndexPath proposedDestinationIndexPath: IndexPath) -> IndexPath {
        // Queued jobs only move within the pending section, below the
        // active job (row 0 when one is running).
        if proposedDestinationIndexPath.section != 0 {
            return IndexPath(row: pendingJobs.count - 1, section: 0)
        }
        let firstQueuedRow = DownloadQueueManager.shared().activeJob != nil ? 1 : 0
        if proposedDestinationIndexPath.row < firstQueuedRow {
            return IndexPath(row: firstQueuedRow, section: 0)
        }
        return proposedDestinationIndexPath
    }

    override func tableView(_ tableView: UITableView,
        moveRowAt sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        let job = jobAtIndexPath(sourceIndexPath)
        let firstQueuedRow = DownloadQueueManager.shared().activeJob != nil ? 1 : 0
        _ = DownloadQueueManager.shared().moveQueuedJob(job!,
            toQueuedIndex: UInt(max(0, destinationIndexPath.row - firstQueuedRow)))
    }
}
