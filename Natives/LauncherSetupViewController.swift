//
//  LauncherSetupViewController.swift
//  Amethyst-iOS
//
//  Swift (UIKit) conversion of LauncherSetupViewController.m.
//  Same layout, order, strings and behaviour; no redesign.
//
//  Bridging header is assumed to expose the existing core headers:
//  LauncherPreferences.h (getEntitlementValue), jit/BuiltinJIT.h,
//  jit/DirectConnection.h, jit/LoopbackVPN.h and utils.h (localize).
//  LauncherPrefMemoryLimitViewController / LauncherPrefJITViewController
//  are the Swift conversions in this same group.
//

import UIKit

private enum AMESetupStatus: Int {
    case loading = 0
    case enabled
    case disabled
}

@objc(LauncherSetupViewController)
final class LauncherSetupViewController: UITableViewController {

    private var memoryLimitViewController: LauncherPrefMemoryLimitViewController?
    private var jitViewController: LauncherPrefJITViewController?
    private var memoryLimitStatus: AMESetupStatus = .loading
    private var jitStatus: AMESetupStatus = .loading
    private var statusTimer: Timer?

    // Defining the designated initializers below means init() is not
    // inherited; the menu creates this controller with plain init()
    // (LauncherMenuCustomItem.vcClass) and reads its title.
    init() {
        super.init(nibName: nil, bundle: nil)
        title = localize("launcher.menu.setup", nil)
    }

    override init(style: UITableView.Style) {
        super.init(style: style)
        title = localize("launcher.menu.setup", nil)
    }

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        title = localize("launcher.menu.setup", nil)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        title = localize("launcher.menu.setup", nil)
    }

    // Called dynamically from LauncherMenuViewController ([vc imageName]).
    @objc func imageName() -> String {
        return "wrench.and.screwdriver"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = localize("launcher.menu.setup", nil)
        tableView = UITableView(frame: .zero, style: .insetGrouped)
        NotificationCenter.default.addObserver(
            self, selector: #selector(statusDidChange(_:)),
            name: BuiltinJITStatusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(statusDidChange(_:)),
            name: LoopbackVPNStatusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(statusDidChange(_:)),
            name: DirectConnectionStatusDidChangeNotification, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Same as the JIT screen: listening lets a WireGuard handshake or a
        // direct-connection probe flip the JIT sign to a check on its own.
        LoopbackVPN.shared.start()
        DirectConnection.shared.refreshStatus()
        memoryLimitStatus = .loading
        jitStatus = .loading
        tableView.reloadData()
        refreshStatus()
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            LoopbackVPN.shared.refreshStatus()
            DirectConnection.shared.refreshStatus()
            self?.refreshStatus()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        statusTimer?.invalidate()
        statusTimer = nil
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func statusDidChange(_ notification: Notification) {
        refreshStatus()
    }

    private func refreshStatus() {
        // Entitlement and pairing-file (keychain) reads stay off the main
        // thread; the spinner shows until the first result lands.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let memoryEnabled = getEntitlementValue("com.apple.developer.kernel.increased-memory-limit")
            let jit = BuiltinJIT.shared
            let jitBusy = jit.busy || jit.pairing
            let jitUnavailable = BuiltinJIT.unavailableReason() != nil
            let hasPairing = jit.hasPairingFile
            let jitStatusText = jit.status
            let vpn = LoopbackVPN.shared.status
            let direct = DirectConnection.shared.status
            DispatchQueue.main.async {
                guard let self else { return }
                self.memoryLimitStatus = memoryEnabled ? .enabled : .disabled
                if jitBusy || direct == .unknown ||
                    vpn == .wireGuardWaiting || vpn == .unknown {
                    self.jitStatus = .loading
                } else if jitUnavailable || !hasPairing {
                    self.jitStatus = .disabled
                } else if direct == .reachable ||
                            vpn == .wireGuardConnected ||
                            vpn == .localDevVPNConnected ||
                            jitStatusText == localize("jit.status.prepared", nil) ||
                            jitStatusText == localize("jit.status.attached", nil) {
                    // Setup is ready; JIT itself attaches when a game launches.
                    self.jitStatus = .enabled
                } else {
                    // Pairing exists but neither direct connection nor VPN yet.
                    self.jitStatus = .disabled
                }
                self.tableView.reloadData()
            }
        }
    }

    private func statusAccessoryView(for status: AMESetupStatus) -> UIView {
        // Fixed-size container so the sign never clips in portrait and the
        // disclosure chevron stays where it was.
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 52, height: 28))
        let sign: UIView
        let label: String
        if status == .loading {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            sign = spinner
            label = localize("setup.status.loading", nil)
        } else {
            let enabled = status == .enabled
            let imageView = UIImageView(image: UIImage(
                systemName: enabled ? "checkmark.circle.fill" : "xmark.circle.fill"))
            imageView.tintColor = enabled ? .systemGreen : .systemRed
            imageView.contentMode = .scaleAspectFit
            sign = imageView
            label = localize(enabled ? "setup.status.enabled" : "setup.status.disabled", nil)
        }
        sign.frame = CGRect(x: 0, y: 2, width: 24, height: 24)
        sign.isAccessibilityElement = true
        sign.accessibilityLabel = label
        container.addSubview(sign)

        let chevron = UIImageView(image: UIImage(systemName: "chevron.forward"))
        chevron.tintColor = .tertiaryLabel
        chevron.contentMode = .scaleAspectFit
        chevron.frame = CGRect(x: 36, y: 6, width: 12, height: 16)
        container.addSubview(chevron)
        return container
    }

    // MARK: - UITableViewDataSource / Delegate

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return 2
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        if indexPath.row == 0 {
            cell.textLabel?.text = localize("preference.title.memory_limit", nil)
            cell.detailTextLabel?.text = localize("setup.memory_limit.detail", nil)
            cell.imageView?.image = UIImage(systemName: "memorychip")
            cell.accessoryView = statusAccessoryView(for: memoryLimitStatus)
        } else {
            cell.textLabel?.text = localize("preference.title.jit_setup", nil)
            cell.detailTextLabel?.text = localize("setup.jit.detail", nil)
            cell.imageView?.image = UIImage(systemName: "bolt")
            cell.accessoryView = statusAccessoryView(for: jitStatus)
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let viewController: UIViewController
        if indexPath.row == 0 {
            if memoryLimitViewController == nil {
                memoryLimitViewController = LauncherPrefMemoryLimitViewController()
            }
            viewController = memoryLimitViewController!
        } else {
            if jitViewController == nil {
                jitViewController = LauncherPrefJITViewController()
            }
            viewController = jitViewController!
        }
        navigationController?.pushViewController(viewController, animated: true)
    }
}
