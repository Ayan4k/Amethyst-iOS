//
//  DownloadQueueManager.swift
//  Amethyst-iOS
//
//  Swift conversion of DownloadQueueManager.h/.m. Same behaviour,
//  strings and constants; the Objective-C class/enum names and
//  selectors are preserved via @objc (sharedManager is shared() to
//  Swift callers, as the Objective-C importer named it).
//
//  Bridging header is assumed to expose utils.h (localize) and
//  installer/modpack/ModrinthModInstallation.h.
//

import Foundation
import UIKit

@objc public let DownloadQueueDidChangeNotification =
    Notification.Name(rawValue: "DownloadQueueDidChange")

@objc enum DownloadQueueJobState: Int {
    case queued = 0
    case active
    case finished
    case failed
    case cancelled
}

// One download in the global queue. Jobs run one at a time, in the order
// they were enqueued, and keep running while the player browses other
// screens: the queue (not the screen that started the download) owns them.
@objc(DownloadQueueJob)
final class DownloadQueueJob: NSObject {
    @objc private(set) var identifier: String = ""
    @objc var title: String = ""
    // e.g. "Minecraft version", "Modpack", "mods" — shown under the title.
    @objc var subtitle: String?
    // "version" / "modpack" / "mod" — lets callers find their own jobs.
    @objc var kind: String = ""
    @objc private(set) var state: DownloadQueueJobState = .queued
    // Live progress of the running download, when the starter exposes one.
    // Queried on demand because some installers replace their NSProgress
    // object when they start.
    @objc var progressProvider: (() -> Progress?)?
    // The underlying download object (MinecraftResourceDownloadTask for
    // version/modpack jobs), used to open the per-file progress sheet.
    @objc var detailTask: Any?
    @objc var errorMessage: String?
    @objc private(set) var createdDate: Date = Date()
    // YES for jobs restored from disk after an app restart. They wait in the
    // queue until the player resumes them, so reopening the app never starts
    // a download (or a game launch) on its own.
    @objc private(set) var restoredPaused: Bool = false
    @objc var canRetry: Bool {
        return retryBlock != nil || restoredPaused
    }

    // Internal (class extension in the original).
    var startBlock: ((DownloadQueueJob) -> Void)?
    var cancelBlock: ((DownloadQueueJob, Bool) -> Void)?
    var retryBlock: (() -> Void)?
    var retryPayload: NSDictionary?

    // Writable within this file, readonly to everyone else, as before.
    fileprivate func setIdentifier(_ identifier: String) {
        self.identifier = identifier
    }
    fileprivate func setState(_ state: DownloadQueueJobState) {
        self.state = state
    }
    fileprivate func setCreatedDate(_ date: Date) {
        createdDate = date
    }
    fileprivate func setRestoredPaused(_ paused: Bool) {
        restoredPaused = paused
    }
}

// Serial download queue shared by version, modpack and mod/resource/
// shader installs. The starter of a job supplies three blocks:
//   start  — begin the actual download (called when the job reaches the
//            front of the queue, possibly long after it was enqueued)
//   cancel — stop it; wasActive tells whether this job was the running
//            one (queued jobs are simply dropped and their cancel block
//            still runs so the starter can reset its UI, but it must not
//            cancel a different download that is actually running)
//   retry  — enqueue a fresh copy of the job (failed/cancelled jobs)
// and reports the outcome back with finishJob:/failJob:message:.
// A job whose start block never reports back blocks the queue, so every
// starter must report exactly one outcome.
@objc(DownloadQueueManager)
final class DownloadQueueManager: NSObject {

    private var allJobs: [DownloadQueueJob] = []
    private var pumping = false
    // Global progress pill shown over whatever screen is up.
    private var bannerButton: UIButton?
    private var bannerTimer: Timer?
    private var bannerResultText: String?
    private var bannerResultUntil: Date?

    @objc(sharedManager)
    class func shared() -> DownloadQueueManager {
        return sharedInstance
    }

    private static let sharedInstance = DownloadQueueManager()

    override init() {
        super.init()
        restorePersistedJobs()
    }

    // MARK: - Queue state

    // All jobs in display order: active first, then queued in run order,
    // then finished/failed/cancelled, newest last.
    @objc var jobs: [DownloadQueueJob] {
        var ordered: [DownloadQueueJob] = []
        for job in allJobs {
            if job.state == .active { ordered.append(job) }
        }
        for job in allJobs {
            if job.state == .queued { ordered.append(job) }
        }
        for job in allJobs {
            if job.state != .active && job.state != .queued {
                ordered.append(job)
            }
        }
        return ordered
    }

    @objc var activeJob: DownloadQueueJob? {
        for job in allJobs {
            if job.state == .active { return job }
        }
        return nil
    }

    @objc var pendingCount: UInt { // active + queued
        var count: UInt = 0
        for job in allJobs {
            if job.state == .active || job.state == .queued { count += 1 }
        }
        return count
    }

    @objc func firstJob(withKind kind: String,
                        states: [NSNumber]) -> DownloadQueueJob? {
        for job in jobs {
            if job.kind == kind
                && states.contains(NSNumber(value: job.state.rawValue)) {
                return job
            }
        }
        return nil
    }

    private func changed() {
        savePersistedJobs()
        NotificationCenter.default.post(
            name: DownloadQueueDidChangeNotification, object: self)
        updateBanner()
    }

    // MARK: - Enqueue / outcomes

    @objc func enqueueJob(withTitle title: String,
                          subtitle: String?,
                          kind: String,
                          start: @escaping (DownloadQueueJob) -> Void,
                          cancel: ((DownloadQueueJob, Bool) -> Void)?,
                          retry: (() -> Void)?,
                          retryPayload: NSDictionary?) -> DownloadQueueJob {
        if !Thread.isMainThread {
            var job: DownloadQueueJob!
            DispatchQueue.main.sync {
                job = self.enqueueJob(withTitle: title, subtitle: subtitle,
                                      kind: kind, start: start,
                                      cancel: cancel, retry: retry,
                                      retryPayload: retryPayload)
            }
            return job
        }
        // Tapping Install twice for the same thing queues it once.
        let dedupeKey = retryPayload?.object(forKey: "dedupeKey") as? String
        if let dedupeKey, !dedupeKey.isEmpty {
            for job in allJobs {
                let pending = job.state == .active || job.state == .queued
                if pending
                    && (job.retryPayload?.object(forKey: "dedupeKey")
                        as? String) == dedupeKey {
                    return job
                }
            }
        }
        let job = DownloadQueueJob()
        job.setIdentifier(UUID().uuidString)
        job.title = !title.isEmpty ? title : localize("downloads.title", nil)
        job.subtitle = subtitle
        job.kind = kind
        job.setState(.queued)
        job.setCreatedDate(Date())
        job.startBlock = start
        job.cancelBlock = cancel
        job.retryBlock = retry
        job.retryPayload = retryPayload
        allJobs.append(job)
        NSLog("[Downloads] Queued %@ (%@), %lu pending", job.title, job.kind,
              pendingCount)
        changed()
        pump()
        return job
    }

    // Start the next queued job when nothing is running. Restored jobs are
    // skipped until the player resumes them.
    private func pump() {
        if pumping || activeJob != nil { return }
        var next: DownloadQueueJob?
        for job in allJobs {
            if job.state == .queued && !job.restoredPaused {
                next = job
                break
            }
        }
        guard let next else { return }
        pumping = true
        next.setState(.active)
        NSLog("[Downloads] Starting %@", next.title)
        changed()
        let start = next.startBlock
        next.startBlock = nil
        start?(next)
        pumping = false
        // A start block that finished synchronously already pumped from
        // finishJob:/failJob: only if pumping was clear; cover that here.
        if activeJob == nil { pump() }
    }

    @objc func finishJob(_ job: DownloadQueueJob) {
        finishJob(job, suppressPump: false)
    }

    // suppressPump: the job finished by launching the game, so the next
    // queued download must not start into a process that is becoming the game.
    @objc func finishJob(_ job: DownloadQueueJob, suppressPump: Bool) {
        DispatchQueue.main.async { [self] in
            if job.state != .active { return }
            job.setState(.finished)
            job.errorMessage = nil
            job.progressProvider = nil
            job.cancelBlock = nil
            NSLog("[Downloads] Finished %@", job.title)
            showBannerResult(String(
                format: localize("downloads.finished", nil), job.title))
            changed()
            if !suppressPump { pump() }
        }
    }

    @objc func failJob(_ job: DownloadQueueJob, message: String?) {
        DispatchQueue.main.async { [self] in
            if job.state != .active { return }
            job.setState(.failed)
            job.errorMessage = message
            job.progressProvider = nil
            job.cancelBlock = nil
            NSLog("[Downloads] Failed %@: %@", job.title, message ?? "(null)")
            showBannerResult(String(
                format: localize("downloads.failed", nil), job.title))
            changed()
            pump()
        }
    }

    // MARK: - Cancel / retry / reorder

    @objc func cancelJob(_ job: DownloadQueueJob) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [self] in cancelJob(job) }
            return
        }
        if job.state == .finished || job.state == .failed
            || job.state == .cancelled { return }
        let wasActive = job.state == .active
        job.setState(.cancelled)
        job.setRestoredPaused(false)
        job.progressProvider = nil
        NSLog("[Downloads] Cancelled %@", job.title)
        let cancel = job.cancelBlock
        job.startBlock = nil
        changed()
        // The starter resets its own UI here (Play button, install cell).
        // Its outcome callback, if any arrives later, is ignored because
        // the job is already in a terminal state.
        cancel?(job, wasActive)
        job.cancelBlock = nil
        if wasActive { pump() }
    }

    @objc func cancelAllJobs() {
        // Queued first so cancelling the active job cannot start the next one.
        for job in Array(allJobs) {
            if job.state == .queued { cancelJob(job) }
        }
        if let activeJob { cancelJob(activeJob) }
    }

    @objc func retryJob(_ job: DownloadQueueJob) {
        if !job.canRetry { return }
        if job.state == .active { return }
        let retry = job.retryBlock
        allJobs.removeAll { $0 === job }
        changed()
        retry?()
    }

    @objc func removeJob(_ job: DownloadQueueJob) {
        if job.state == .active {
            cancelJob(job)
            return
        }
        allJobs.removeAll { $0 === job }
        changed()
    }

    @objc func clearFinishedJobs() {
        var keep: [DownloadQueueJob] = []
        for job in allJobs {
            if job.state == .active || job.state == .queued {
                keep.append(job)
            }
        }
        allJobs = keep
        changed()
    }

    // Reorder among queued jobs only; the active job keeps running.
    @objc func moveQueuedJob(_ job: DownloadQueueJob,
                             toQueuedIndex index: UInt) -> Bool {
        var queued: [DownloadQueueJob] = []
        for candidate in allJobs {
            if candidate.state == .queued { queued.append(candidate) }
        }
        if !queued.contains(where: { $0 === job })
            || index >= UInt(queued.count) { return false }
        queued.removeAll { $0 === job }
        queued.insert(job, at: Int(index))
        // Rewrite the queued slots in place, keeping active/finished jobs
        // where they are in the backing array.
        var slot = 0
        for i in 0..<allJobs.count {
            if allJobs[i].state == .queued {
                allJobs[i] = queued[slot]
                slot += 1
            }
        }
        changed()
        return true
    }

    // MARK: - Persistence
    // Only jobs with a retry payload survive an app restart (mod/resource/
    // shader installs). Version and modpack jobs are tied to the Play /
    // profile-creation flow, so they live for the session only. Restored
    // jobs wait paused; nothing downloads until the player resumes it.

    private var persistencePath: String {
        let support = NSSearchPathForDirectoriesInDomains(
            .applicationSupportDirectory, .userDomainMask, true).first!
        let dir = (support as NSString).appendingPathComponent("Amethyst")
        try? FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true,
            attributes: nil)
        return (dir as NSString)
            .appendingPathComponent("download-queue.plist")
    }

    // JSON payloads carry NSNull, which plists cannot store.
    @objc class func plistSafeObject(_ object: Any?) -> Any? {
        if object is NSString || object is NSNumber
            || object is NSDate || object is NSData {
            return object
        }
        if let array = object as? NSArray {
            let safe = NSMutableArray()
            for item in array {
                if let value = plistSafeObject(item) {
                    safe.add(value)
                }
            }
            return safe
        }
        if let dictionary = object as? NSDictionary {
            let safe = NSMutableDictionary()
            for key in dictionary.allKeys {
                guard let key = key as? NSString else { continue }
                if let value = plistSafeObject(
                    dictionary.object(forKey: key)) {
                    safe.setObject(value, forKey: key)
                }
            }
            return safe
        }
        return nil
    }

    private func savePersistedJobs() {
        let saved = NSMutableArray()
        for job in allJobs {
            if job.retryPayload == nil || job.state == .finished { continue }
            guard let payload = DownloadQueueManager.plistSafeObject(
                job.retryPayload) else { continue }
            saved.add([
                "title": job.title,
                "subtitle": job.subtitle ?? "",
                "kind": job.kind,
                "payload": payload,
            ])
        }
        saved.write(toFile: persistencePath, atomically: true)
    }

    private func restorePersistedJobs() {
        let saved = NSArray(contentsOfFile: persistencePath)
        for entry in saved ?? [] {
            guard let entry = entry as? NSDictionary,
                  let payload = entry.object(forKey: "payload")
                    as? NSDictionary else { continue }
            let job = DownloadQueueJob()
            job.setIdentifier(UUID().uuidString)
            job.title = entry.object(forKey: "title") as? String ?? ""
            let subtitle = entry.object(forKey: "subtitle") as? String
            job.subtitle = (subtitle?.isEmpty == false) ? subtitle : nil
            job.kind = entry.object(forKey: "kind") as? String ?? "mod"
            job.setState(.queued)
            job.setCreatedDate(Date())
            job.setRestoredPaused(true)
            job.retryPayload = payload
            let title = job.title
            job.retryBlock = {
                ModrinthModInstallation.enqueueQueuedInstall(
                    withPayload: payload, title: title)
            }
            allJobs.append(job)
        }
        if !allJobs.isEmpty {
            NSLog("[Downloads] Restored %lu paused job(s) from last session",
                  allJobs.count)
        }
    }

    // MARK: - Global progress banner
    // A small pill over whatever screen is showing, so a download started on
    // one screen stays visible (and tappable) on every other screen.

    private var keyWindow: UIWindow? {
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene else { continue }
            for window in scene.windows {
                if window.isKeyWindow { return window }
            }
        }
        return UIApplication.shared.windows.first
    }

    private var topViewController: UIViewController? {
        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        if let split = top as? UISplitViewController {
            top = split.viewControllers.last
        }
        if let nav = top as? UINavigationController {
            top = nav.topViewController
        }
        return top
    }

    private func showBannerResult(_ text: String) {
        bannerResultText = text
        bannerResultUntil = Date(timeIntervalSinceNow: 4)
    }

    private var bannerText: String? {
        if let bannerResultText,
           (bannerResultUntil?.timeIntervalSinceNow ?? 0) > 0 {
            return bannerResultText
        }
        let active = activeJob
        var queued: UInt = 0
        for job in allJobs {
            if job.state == .queued && !job.restoredPaused { queued += 1 }
        }
        if active == nil && queued == 0 { return nil }
        var text: String
        if let active {
            let progress = active.progressProvider?()
            if let progress, progress.totalUnitCount > 0 {
                text = String(format: "%@ — %d%%", active.title,
                              Int(progress.fractionCompleted * 100))
            } else {
                text = String(format: localize("downloads.downloading", nil),
                              active.title)
            }
        } else {
            text = localize("downloads.queued", nil)
        }
        if queued != 0 {
            text += String(format: "  ·  %@",
                           String(format: localize(
                            "downloads.queued_count", nil), queued))
        }
        return text
    }

    private func updateBanner() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [self] in updateBanner() }
            return
        }
        guard let text = bannerText else {
            bannerButton?.removeFromSuperview()
            bannerTimer?.invalidate()
            bannerTimer = nil
            return
        }
        guard let window = keyWindow else { return }
        if bannerButton == nil {
            let button = UIButton(type: .system)
            button.titleLabel?.font = UIFont.systemFont(
                ofSize: 13, weight: .semibold)
            button.titleLabel?.lineBreakMode = .byTruncatingTail
            button.backgroundColor = UIColor.secondarySystemBackground
                .withAlphaComponent(0.92)
            button.layer.cornerRadius = 18
            button.layer.shadowColor = UIColor.black.cgColor
            button.layer.shadowOpacity = 0.25
            button.layer.shadowRadius = 8
            button.layer.shadowOffset = CGSize(width: 0, height: 2)
            button.contentEdgeInsets = UIEdgeInsets(
                top: 8, left: 16, bottom: 8, right: 16)
            button.setImage(UIImage(systemName: "arrow.down.circle.fill"),
                            for: .normal)
            button.addTarget(self, action: #selector(bannerTapped),
                             for: .touchUpInside)
            button.accessibilityHint = localize("downloads.title", nil)
            bannerButton = button
        }
        guard let bannerButton else { return }
        bannerButton.setTitle(text, for: .normal)
        if bannerButton.superview !== window {
            window.addSubview(bannerButton)
            bannerButton.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                bannerButton.centerXAnchor.constraint(
                    equalTo: window.centerXAnchor),
                bannerButton.bottomAnchor.constraint(
                    equalTo: window.safeAreaLayoutGuide.bottomAnchor,
                    constant: -76),
                bannerButton.widthAnchor.constraint(
                    lessThanOrEqualTo: window.widthAnchor, multiplier: 0.9),
            ])
        }
        window.bringSubviewToFront(bannerButton)
        if bannerTimer == nil {
            bannerTimer = Timer.scheduledTimer(
                withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.updateBanner()
            }
        }
    }

    @objc private func bannerTapped() {
        guard let top = topViewController,
              !(top is DownloadQueueViewController) else { return }
        let queue = DownloadQueueViewController()
        let nav = UINavigationController(rootViewController: queue)
        top.present(nav, animated: true, completion: nil)
    }
}
