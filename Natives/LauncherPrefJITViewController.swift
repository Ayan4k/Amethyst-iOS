//
//  LauncherPrefJITViewController.swift
//  Amethyst-iOS
//
//  Swift (UIKit) conversion of LauncherPrefJITViewController.m.
//  Same layout, order, strings and behaviour; no redesign.
//  Sections stay: Connection / No VPN / WireGuard / Built-in StikJIT.
//
//  Bridging header is assumed to expose the existing core headers:
//  LauncherPreferences.h (getPrefBool/setPrefBool), jit/BuiltinJIT.h,
//  jit/DirectConnection.h, jit/LoopbackVPN.h, ios_uikit_bridge.h
//  (showDialog) and utils.h (localize).
//

import UIKit
import UniformTypeIdentifiers

@objc(LauncherPrefJITViewController)
final class LauncherPrefJITViewController: UITableViewController, UIDocumentPickerDelegate {

    private var loopbackStatusTimer: Timer?
    // The document picker serves both pairing imports; this says which one
    // the picked file belongs to.
    private var importingClassicPairingFile = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = localize("preference.title.jit_setup", nil)
        tableView = UITableView(frame: .zero, style: .insetGrouped)
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateStatus(_:)),
            name: BuiltinJITStatusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateStatus(_:)),
            name: LoopbackVPNStatusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateStatus(_:)),
            name: DirectConnectionStatusDidChangeNotification, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Listening before the user turns WireGuard on lets the first handshake
        // land here and flips the status row to connected on its own.
        LoopbackVPN.shared.start()
        DirectConnection.shared.refreshStatus()
        tableView.reloadData()
        loopbackStatusTimer?.invalidate()
        loopbackStatusTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            LoopbackVPN.shared.refreshStatus()
            DirectConnection.shared.refreshStatus()
            self?.tableView.reloadData()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        loopbackStatusTimer?.invalidate()
        loopbackStatusTimer = nil
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func updateStatus(_ notification: Notification) {
        tableView.reloadData()
    }

    // Sections: 0 Connection, 1 No VPN, 2 WireGuard, 3 Built-in StikJIT.
    override func numberOfSections(in tableView: UITableView) -> Int { 4 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 1
        case 1: return BuiltinJIT.shared.hasClassicPairingFile ? 3 : 2
        case 2: return 4
        default: return 8
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: return localize("Connection", nil)
        case 1: return localize("No VPN", nil)
        case 2: return localize("WireGuard", nil)
        default: return localize("jit.method.builtin", nil)
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0:
            return localize("Wi-Fi or Personal Hotspot alone will not work without a classic pairing file. Import one below to play without a VPN, or turn on WireGuard Loopback or LocalDevVPN.", nil)
        case 1:
            return localize("The Classic pairing file is stored only on this device. Keep it private and do not share it.", nil)
        case 2:
            return nil
        default:
            if let reason = BuiltinJIT.unavailableReason() {
                return reason
            }
            if BuiltinJIT.isRunningInLiveContainer() {
                return localize("jit.livecontainer.note", nil)
            }
            return localize("jit.setup.instructions", nil)
        }
    }

    // Same logic as the Connection indicator in the main menu: a connected
    // VPN is named "VPN"; No VPN is ready only when a classic pairing file
    // is imported and Wi-Fi or Personal Hotspot can reach this device.
    // Wi-Fi or Personal Hotspot alone, with no classic file and no VPN,
    // is not ready.
    private var vpnConnected: Bool {
        let vpn = LoopbackVPN.shared.status
        return vpn == .wireGuardConnected || vpn == .localDevVPNConnected
    }

    private var loopbackStatusText: String {
        if !vpnConnected && BuiltinJIT.shared.hasClassicPairingFile &&
            DirectConnection.shared.status == .reachable {
            return localize("No VPN is ready. Wi-Fi or Personal Hotspot is on and a classic pairing file is imported.", nil)
        }
        switch LoopbackVPN.shared.status {
        case .wireGuardConnected:
            return localize("jit.loopback.status.wireguard_connected", nil)
        case .wireGuardWaiting:
            return localize("jit.loopback.status.wireguard_waiting", nil)
        case .localDevVPNConnected:
            return localize("jit.loopback.status.localdev_connected", nil)
        case .portConflict:
            return localize("jit.loopback.status.conflict", nil)
        case .error:
            return String(format: localize("jit.loopback.status.error", nil),
                          LoopbackVPN.shared.lastErrorDescription ?? "")
        default:
            if LoopbackVPN.shared.status == .unknown ||
                (BuiltinJIT.shared.hasClassicPairingFile &&
                 DirectConnection.shared.status == .unknown) {
                return localize("Checking the connection…", nil)
            }
            if !BuiltinJIT.shared.hasClassicPairingFile {
                return localize("Not ready. Import a classic pairing file below to play without a VPN, or turn on WireGuard Loopback or LocalDevVPN.", nil)
            }
            return localize("Not ready. Connect to Wi-Fi or turn on Personal Hotspot, or turn on WireGuard Loopback or LocalDevVPN.", nil)
        }
    }

    private func connectionCell() -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        cell.textLabel?.text = localize(vpnConnected ? "VPN" : "Connection", nil)
        cell.detailTextLabel?.text = loopbackStatusText
        cell.selectionStyle = .none
        cell.isUserInteractionEnabled = false
        return cell
    }

    private func noVPNCell(forRow row: Int) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        let jit = BuiltinJIT.shared
        let available = BuiltinJIT.unavailableReason() == nil
        switch row {
        case 0:
            cell.textLabel?.text = localize("Optional on Wi-Fi or Personal Hotspot", nil)
            cell.detailTextLabel?.text = localize("On Wi-Fi or Personal Hotspot, Amethyst can connect without a VPN. To use this, import a classic pairing file from a computer one time. Wi-Fi or Personal Hotspot alone will not work without it. Without it, use WireGuard below.", nil)
            cell.selectionStyle = .none
            cell.isUserInteractionEnabled = false
        case 1:
            cell.textLabel?.text = localize("Import classic pairing file", nil)
            cell.detailTextLabel?.text = jit.classicPairingFileName
                ?? localize("No classic pairing file imported yet.", nil)
            cell.accessoryType = .disclosureIndicator
            cell.isUserInteractionEnabled = available && !jit.busy
        default:
            cell.textLabel?.text = localize("Remove classic pairing file", nil)
            cell.textLabel?.textColor = .systemRed
            cell.isUserInteractionEnabled = available && !jit.busy
        }
        // The explanation row stays legible while an operation is running.
        cell.textLabel?.isEnabled = cell.isUserInteractionEnabled || row == 0
        return cell
    }

    private func wireGuardCell(forRow row: Int) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        let titles = ["jit.loopback.step1.title", "jit.loopback.step2.title",
                      "jit.loopback.step3.title", "jit.loopback.localdev.title"]
        let details = [localize("jit.loopback.step1.detail", nil),
                       localize("jit.loopback.step2.detail", nil),
                       localize("jit.loopback.step3.detail", nil),
                       localize("jit.loopback.localdev.detail", nil)]
        cell.textLabel?.text = localize(titles[row], nil)
        cell.detailTextLabel?.text = details[row]
        if row == 3 {
            cell.selectionStyle = .none
            cell.isUserInteractionEnabled = false
        } else {
            cell.accessoryType = .disclosureIndicator
        }
        return cell
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 { return connectionCell() }
        if indexPath.section == 1 { return noVPNCell(forRow: indexPath.row) }
        if indexPath.section == 2 { return wireGuardCell(forRow: indexPath.row) }

        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        let jit = BuiltinJIT.shared
        let available = BuiltinJIT.unavailableReason() == nil
        let titles = ["jit.status.title",
                      jit.pairing ? "jit.pairing.local.cancel" : "jit.pairing.local",
                      "jit.pairing.import", "jit.prepare", "jit.txm.title",
                      "jit.force_script", "jit.reset_ddi", "jit.pairing.remove"]
        cell.textLabel?.text = localize(titles[indexPath.row], nil)
        cell.isUserInteractionEnabled = available && !jit.busy
        switch indexPath.row {
        case 0:
            cell.detailTextLabel?.text = jit.status
            cell.selectionStyle = .none
            cell.isUserInteractionEnabled = false
        case 1:
            cell.detailTextLabel?.text = jit.pairing
                ? localize("jit.pairing.local.cancel_detail", nil)
                : (BuiltinJIT.onDevicePairingUnavailableReason()
                   ?? localize("jit.pairing.local.detail", nil))
            cell.isUserInteractionEnabled = jit.pairing
                || (!jit.busy && BuiltinJIT.onDevicePairingUnavailableReason() == nil)
        case 2:
            cell.detailTextLabel?.text = jit.pairingFileName
                ?? localize("jit.pairing.missing", nil)
            cell.accessoryType = .disclosureIndicator
        case 3:
            cell.isUserInteractionEnabled = cell.isUserInteractionEnabled
                && (jit.hasPairingFile || jit.hasClassicPairingFile)
        case 4:
            cell.detailTextLabel?.text = localize(
                jit.txmPresent != nil
                    ? (jit.txmPresent!.boolValue ? "jit.txm.present" : "jit.txm.absent")
                    : "jit.txm.unknown", nil)
            cell.selectionStyle = .none
            cell.isUserInteractionEnabled = false
        case 5:
            let toggle = UISwitch()
            toggle.isOn = getPrefBool("jit.force_script")
            toggle.isEnabled = cell.isUserInteractionEnabled
            toggle.addTarget(self, action: #selector(changeForceScript(_:)), for: .valueChanged)
            cell.accessoryView = toggle
            cell.detailTextLabel?.text = localize("jit.force_script.detail", nil)
            cell.selectionStyle = .none
        case 7:
            cell.textLabel?.textColor = .systemRed
            cell.isUserInteractionEnabled = cell.isUserInteractionEnabled && jit.hasPairingFile
        default:
            break
        }
        // Status rows remain legible while an operation is running.
        cell.textLabel?.isEnabled = cell.isUserInteractionEnabled
            || (indexPath.row == 0 || indexPath.row == 4)
        return cell
    }

    @objc private func changeForceScript(_ sender: UISwitch) {
        setPrefBool("jit.force_script", sender.isOn)
    }

    private func openWireGuardAppStore() {
        let url = URL(string: "https://apps.apple.com/us/app/wireguard/id1441195209")!
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    private func shareLoopbackConfiguration(from cell: UITableViewCell) {
        let file: URL
        do {
            file = try LoopbackVPN.shared.writeWireGuardConfigurationFile()
        } catch {
            showDialog(localize("Error", nil), error.localizedDescription)
            return
        }
        let share = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = cell
        share.popoverPresentationController?.sourceRect = cell.bounds
        present(share, animated: true, completion: nil)
    }

    private func showLoopbackImportInstructions(from cell: UITableViewCell) {
        let alert = UIAlertController(
            title: localize("jit.loopback.share.title", nil),
            message: localize("jit.loopback.share.message", nil),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: localize("Cancel", nil),
                                      style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(
            title: localize("jit.loopback.appstore.action", nil),
            style: .default) { [weak self] _ in
                self?.openWireGuardAppStore()
            })
        alert.addAction(UIAlertAction(
            title: localize("jit.loopback.share.action", nil),
            style: .default) { [weak self] _ in
                self?.shareLoopbackConfiguration(from: cell)
            })
        present(alert, animated: true, completion: nil)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 2 {
            let cell = tableView.cellForRow(at: indexPath)!
            switch indexPath.row {
            case 0:
                openWireGuardAppStore()
            case 1:
                showLoopbackImportInstructions(from: cell)
            case 2:
                let alert = UIAlertController(
                    title: localize("jit.loopback.step3.title", nil),
                    message: localize("jit.loopback.step3.message", nil),
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: localize("Cancel", nil),
                                              style: .cancel, handler: nil))
                alert.addAction(UIAlertAction(
                    title: localize("jit.loopback.appstore.action", nil),
                    style: .default) { [weak self] _ in
                        self?.openWireGuardAppStore()
                    })
                present(alert, animated: true, completion: nil)
            default:
                break
            }
            return
        }
        let completion: (Error?) -> Void = { [weak self] error in
            self?.tableView.reloadData()
            if let error,
               !((error as NSError).domain == NSCocoaErrorDomain
                 && (error as NSError).code == NSUserCancelledError) {
                showDialog(localize("Error", nil), error.localizedDescription)
            }
        }
        if indexPath.section == 1 {
            switch indexPath.row {
            case 1:
                importingClassicPairingFile = true
                let picker = UIDocumentPickerViewController(
                    forOpeningContentTypes: [.data], asCopy: true)
                picker.delegate = self
                picker.allowsMultipleSelection = false
                present(picker, animated: true, completion: nil)
            case 2:
                let alert = UIAlertController(
                    title: localize("Remove classic pairing file", nil),
                    message: localize("Remove the Classic pairing file from this device? You can import it again later.", nil),
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: localize("Cancel", nil),
                                              style: .cancel, handler: nil))
                alert.addAction(UIAlertAction(
                    title: localize("Remove classic pairing file", nil),
                    style: .destructive) { _ in
                        do {
                            try BuiltinJIT.shared.removeClassicPairingFile()
                            completion(nil)
                        } catch {
                            completion(error)
                        }
                    })
                present(alert, animated: true, completion: nil)
            default:
                break
            }
            return
        }
        switch indexPath.row {
        case 1:
            if BuiltinJIT.shared.pairing {
                BuiltinJIT.shared.cancelOnDevicePairing()
                break
            }
            let alert = UIAlertController(
                title: localize("jit.pairing.local", nil),
                message: localize("jit.pairing.local.instructions", nil),
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: localize("Cancel", nil),
                                          style: .cancel, handler: nil))
            alert.addAction(UIAlertAction(
                title: localize("jit.pairing.local.start", nil),
                style: .default) { _ in
                    BuiltinJIT.shared.startOnDevicePairing(completion: completion)
                })
            present(alert, animated: true, completion: nil)
        case 2:
            importingClassicPairingFile = false
            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: [.data], asCopy: true)
            picker.delegate = self
            picker.allowsMultipleSelection = false
            present(picker, animated: true, completion: nil)
        case 3:
            BuiltinJIT.shared.prepare(completion: completion)
        case 6:
            BuiltinJIT.shared.resetDDI(completion: completion)
        case 7:
            let alert = UIAlertController(
                title: localize("jit.pairing.remove", nil),
                message: localize("jit.pairing.remove_confirm", nil),
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: localize("Cancel", nil),
                                          style: .cancel, handler: nil))
            alert.addAction(UIAlertAction(
                title: localize("jit.pairing.remove", nil),
                style: .destructive) { _ in
                    do {
                        try BuiltinJIT.shared.removePairingFile()
                        completion(nil)
                    } catch {
                        completion(error)
                    }
                })
            present(alert, animated: true, completion: nil)
        default:
            break
        }
    }

    // MARK: - UIDocumentPickerDelegate

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        let classic = importingClassicPairingFile
        importingClassicPairingFile = false
        if urls.isEmpty { return }
        do {
            if classic {
                try BuiltinJIT.shared.importClassicPairingFile(urls.first!)
            } else {
                try BuiltinJIT.shared.importPairingFile(urls.first!)
            }
        } catch {
            showDialog(localize("Error", nil), error.localizedDescription)
        }
        tableView.reloadData()
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        importingClassicPairingFile = false
    }
}
