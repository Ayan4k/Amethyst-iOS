//
//  LauncherPrefMemoryLimitViewController.swift
//  Amethyst-iOS
//
//  Swift (UIKit) conversion of LauncherPrefMemoryLimitViewController.m,
//  including the AMEAnisetteServerPickerViewController defined in that file.
//  Same layout, order, strings and behaviour; no redesign.
//
//  Bridging header is assumed to expose the existing core headers:
//  LauncherPreferences.h (getEntitlementValue), ios_uikit_bridge.h
//  (showDialog), utils.h (localize), and the AMEMemoryLimitBridge
//  interface exactly as it was declared at the top of the original .m
//  (the Swift bridge lives in MemoryLimitBridge.framework / SideSign;
//  the original declared it locally instead of importing a generated
//  Swift header so the launcher build does not depend on Swift module
//  generation order).
//

import UIKit

// Available since iOS 13; declared here to avoid a private header import,
// exactly as the original declared the C function.
@_silgen_name("os_proc_available_memory")
private func os_proc_available_memory() -> Int

// Picker for the Anisette Server section: Auto, every server on the
// list, then Custom... for a free-form address.
@objc(AMEAnisetteServerPickerViewController)
final class AMEAnisetteServerPickerViewController: UITableViewController {

    @objc var servers: [[String: String]] = []
    @objc var autoSelected = false
    @objc var selectedURL: String?
    @objc var onSelect: ((_ autoSelected: Bool, _ url: String?) -> Void)?

    // Defining the designated initializers below means init() is not
    // inherited, so it is spelled out for the plain () call site.
    init() {
        super.init(style: .insetGrouped)
        title = localize("memory.section.anisette", nil)
    }

    override init(style: UITableView.Style) {
        super.init(style: style)
        title = localize("memory.section.anisette", nil)
    }

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        // The Objective-C original used initWithStyle:UITableViewStyleInsetGrouped.
        super.init(style: .insetGrouped)
        title = localize("memory.section.anisette", nil)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        title = localize("memory.section.anisette", nil)
    }

    private var selectedIsCustom: Bool {
        if autoSelected || (selectedURL?.isEmpty ?? true) { return false }
        for server in servers {
            if server["address"] == selectedURL { return false }
        }
        return true
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        return 3
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return section == 1 ? servers.count : 1
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.detailTextLabel?.numberOfLines = 1
        cell.detailTextLabel?.lineBreakMode = .byTruncatingMiddle
        switch indexPath.section {
        case 0:
            cell.textLabel?.text = localize("memory.anisette.auto", nil)
            cell.detailTextLabel?.text = localize("memory.anisette.auto.footer", nil)
            cell.accessoryType = autoSelected ? .checkmark : .none
        case 1:
            let server = servers[indexPath.row]
            cell.textLabel?.text = server["name"]
            cell.detailTextLabel?.text = server["address"]
            cell.accessoryType = !autoSelected && server["address"] == selectedURL
                ? .checkmark : .none
        default:
            cell.textLabel?.text = localize("memory.anisette.custom", nil)
            cell.detailTextLabel?.text = selectedIsCustom ? selectedURL : nil
            cell.accessoryType = selectedIsCustom ? .checkmark : .disclosureIndicator
        }
        return cell
    }

    private func pick(auto autoSelected: Bool, url: String?) {
        onSelect?(autoSelected, url)
        navigationController?.popViewController(animated: true)
    }

    private func promptCustomURL() {
        let alert = UIAlertController(
            title: localize("memory.anisette.custom.title", nil),
            message: localize("memory.anisette.custom.message", nil),
            preferredStyle: .alert)
        alert.addTextField { [weak self] field in
            field.placeholder = localize("memory.anisette.custom.placeholder", nil)
            field.text = (self?.selectedIsCustom ?? false) ? self?.selectedURL : nil
            field.keyboardType = .URL
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: localize("Cancel", nil),
                                      style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(
            title: localize("memory.anisette.custom.save", nil),
            style: .default) { [weak self, weak alert] _ in
                var text = alert?.textFields?.first?.text?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !text.isEmpty && !text.contains("://") {
                    text = "https://" + text
                }
                let url = URL(string: text)
                let valid = (url?.host?.isEmpty == false)
                    && (url?.scheme == "https" || url?.scheme == "http")
                if !valid {
                    showDialog(localize("Error", nil),
                               localize("memory.anisette.custom.invalid", nil))
                    return
                }
                self?.pick(auto: false, url: text)
            })
        present(alert, animated: true, completion: nil)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch indexPath.section {
        case 0:
            pick(auto: true, url: selectedURL)
        case 1:
            pick(auto: false, url: servers[indexPath.row]["address"])
        default:
            promptCustomURL()
        }
    }
}

@objc(LauncherPrefMemoryLimitViewController)
final class LauncherPrefMemoryLimitViewController: UITableViewController {

    private var busy = false
    private var signedIn = false
    private var teams: [[String: String]]?
    private var selectedTeam: [String: String]?
    private var appIDs: [[String: String]]?
    private var selectedAppID: [String: String]?
    private var statusText: String?

    // Defining the designated initializers below means init() is not
    // inherited, so it is spelled out for the plain () call site in
    // LauncherSetupViewController.
    init() {
        super.init(nibName: nil, bundle: nil)
        title = localize("preference.title.memory_limit", nil)
    }

    override init(style: UITableView.Style) {
        super.init(style: style)
        title = localize("preference.title.memory_limit", nil)
    }

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        title = localize("preference.title.memory_limit", nil)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        title = localize("preference.title.memory_limit", nil)
    }

    // Called dynamically from LauncherMenuViewController ([vc imageName]).
    @objc func imageName() -> String {
        return "memorychip"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = localize("preference.title.memory_limit", nil)
        tableView = UITableView(frame: .zero, style: .insetGrouped)
        NSLog("[Amethyst] Memory Limit section opened (entitlement=%@, available=%@)",
              getEntitlementValue("com.apple.developer.kernel.increased-memory-limit") ? "YES" : "NO",
              formattedBytes(Int64(os_proc_available_memory())))
        // Swap the bundled anisette list for the live community list.
        AMEMemoryLimitBridge.shared().refreshAnisetteServers { [weak self] _ in
            DispatchQueue.main.async {
                self?.tableView.reloadData()
            }
        }
    }

    private func actionPickAnisetteServer() {
        let bridge = AMEMemoryLimitBridge.shared()
        let picker = AMEAnisetteServerPickerViewController()
        picker.servers = bridge.anisetteServers()
        picker.autoSelected = bridge.anisetteServerAuto
        picker.selectedURL = bridge.anisetteServerURL
        picker.onSelect = { [weak self] (autoSelected: Bool, url: String?) in
            if let url, !url.isEmpty {
                bridge.anisetteServerURL = url
            }
            bridge.anisetteServerAuto = autoSelected
            self?.tableView.reloadData()
        }
        navigationController?.pushViewController(picker, animated: true)
        // Refresh again in case the section-open fetch had not landed.
        bridge.refreshAnisetteServers { [weak picker] servers in
            DispatchQueue.main.async {
                picker?.servers = servers
                picker?.tableView.reloadData()
            }
        }
    }

    // MARK: - Helpers

    private func formattedBytes(_ bytes: Int64) -> String {
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    private func setBusy(_ busy: Bool, status: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.busy = busy
            if let status { self.statusText = status }
            self.tableView.reloadData()
        }
    }

    private func showError(_ error: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.busy = false
            self.statusText = error
            self.tableView.reloadData()
            showDialog(localize("Error", nil), error)
        }
    }

    // MARK: - Actions

    private func actionSignIn() {
        let alert = UIAlertController(
            title: localize("memory.signin.title", nil),
            message: localize("memory.signin.message", nil),
            preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = localize("memory.signin.apple_id", nil)
            field.keyboardType = .emailAddress
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.textContentType = .username
        }
        alert.addTextField { field in
            field.placeholder = localize("memory.signin.password", nil)
            field.isSecureTextEntry = true
            field.textContentType = .password
        }
        alert.addAction(UIAlertAction(title: localize("Cancel", nil),
                                      style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(
            title: localize("memory.signin.action", nil),
            style: .default) { [weak self, weak alert] _ in
                let appleID = alert?.textFields?[0].text?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let password = alert?.textFields?[1].text ?? ""
                if appleID.isEmpty || password.isEmpty {
                    self?.showError(localize("memory.signin.empty", nil))
                    return
                }
                self?.performSignIn(appleID: appleID, password: password)
            })
        present(alert, animated: true, completion: nil)
    }

    private func performSignIn(appleID: String, password: String) {
        setBusy(true, status: localize("memory.status.signing_in", nil))
        AMEMemoryLimitBridge.shared().signIn(
            withAppleID: appleID,
            password: password,
            verificationCodeHandler: { [weak self] reply in
                DispatchQueue.main.async {
                    self?.promptVerificationCode(reply: reply)
                }
            },
            completion: { [weak self] teams, error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let error {
                        self.showError(error)
                        return
                    }
                    self.busy = false
                    self.signedIn = true
                    self.teams = teams
                    self.selectedTeam = teams?.first
                    self.appIDs = nil
                    self.selectedAppID = nil
                    self.statusText = localize("memory.status.signed_in", nil)
                    self.tableView.reloadData()
                    self.actionFetchAppIDs()
                }
            })
    }

    private func promptVerificationCode(reply: @escaping (String?) -> Void) {
        let alert = UIAlertController(
            title: localize("memory.2fa.title", nil),
            message: localize("memory.2fa.message", nil),
            preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = localize("memory.2fa.placeholder", nil)
            field.keyboardType = .numberPad
            field.textContentType = .oneTimeCode
        }
        alert.addAction(UIAlertAction(
            title: localize("Cancel", nil), style: .cancel) { _ in reply(nil) })
        alert.addAction(UIAlertAction(
            title: localize("memory.2fa.action", nil),
            style: .default) { [weak alert] _ in
                let code = alert?.textFields?.first?.text?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                reply(code.isEmpty ? nil : code)
            })
        present(alert, animated: true, completion: nil)
    }

    private func actionSignOut() {
        AMEMemoryLimitBridge.shared().signOut()
        signedIn = false
        teams = nil
        selectedTeam = nil
        appIDs = nil
        selectedAppID = nil
        statusText = nil
        tableView.reloadData()
    }

    private func actionFetchAppIDs() {
        guard let selectedTeam else { return }
        setBusy(true, status: localize("memory.status.fetching_app_ids", nil))
        AMEMemoryLimitBridge.shared().fetchAppIDs(
            withTeamIdentifier: selectedTeam["identifier"] ?? "") { [weak self] appIDs, error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let error {
                        self.showError(error)
                        return
                    }
                    self.busy = false
                    self.appIDs = appIDs
                    let bundleID = Bundle.main.bundleIdentifier
                    self.selectedAppID = nil
                    for appID in appIDs ?? [] {
                        if appID["bundleIdentifier"] == bundleID {
                            self.selectedAppID = appID
                            break
                        }
                    }
                    self.statusText = self.selectedAppID != nil
                        ? localize("memory.status.app_id_matched", nil)
                        : localize("memory.status.app_id_pick", nil)
                    self.tableView.reloadData()
                }
            }
    }

    private func actionEnable() {
        guard let selectedAppID else { return }
        let message = String(format: localize("memory.enable.confirm", nil),
                             selectedAppID["bundleIdentifier"] ?? "(null)")
        let alert = UIAlertController(
            title: localize("memory.enable.title", nil),
            message: message,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: localize("Cancel", nil),
                                      style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(
            title: localize("memory.enable.action", nil),
            style: .default) { [weak self] _ in
                self?.performEnable()
            })
        present(alert, animated: true, completion: nil)
    }

    private func performEnable() {
        setBusy(true, status: localize("memory.status.enabling", nil))
        AMEMemoryLimitBridge.shared().enableMemoryLimit(
            withAppIDIdentifier: selectedAppID?["identifier"] ?? "") { [weak self] _, error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let error {
                        self.showError(error)
                        return
                    }
                    self.busy = false
                    let message = localize("memory.enable.reinstall", nil)
                    self.statusText = message
                    self.tableView.reloadData()
                    showDialog(localize("memory.enable.done", nil), message)
                    // Refresh the list so the App ID row reflects the new state.
                    self.actionFetchAppIDs()
                }
            }
    }

    // MARK: - Table

    // Sections: 0 status, 1 anisette server, 2 account,
    // 3 team (signed in), 4 app IDs, 5 enable
    override func numberOfSections(in tableView: UITableView) -> Int {
        return signedIn ? 6 : 3
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 4
        case 1: return 1
        case 2: return 1
        case 3: return max(teams?.count ?? 0, 1)
        case 4: return max(appIDs?.count ?? 0, 1)
        case 5: return 1
        default: return 0
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: return localize("memory.section.status", nil)
        case 1: return localize("memory.section.anisette", nil)
        case 2: return localize("memory.section.account", nil)
        case 3: return localize("memory.section.team", nil)
        case 4: return localize("memory.section.app_id", nil)
        default: return nil
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if section == 0 { return localize("memory.section.status.footer", nil) }
        if section == 1 {
            return localize(AMEMemoryLimitBridge.shared().anisetteServerAuto
                ? "memory.anisette.auto.footer" : "memory.anisette.manual.footer", nil)
        }
        // Sits directly above the App ID list, where the choice is made.
        if section == 3 { return localize("memory.section.app_id.footer", nil) }
        if section == 5 { return statusText }
        if section == 2 && !signedIn { return statusText }
        return nil
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0

        let hasIML = getEntitlementValue("com.apple.developer.kernel.increased-memory-limit")
        let hasEVA = getEntitlementValue("com.apple.developer.kernel.extended-virtual-addressing")

        switch indexPath.section {
        case 0:
            cell.selectionStyle = .none
            switch indexPath.row {
            case 0:
                cell.textLabel?.text = localize("memory.status.available", nil)
                cell.detailTextLabel?.text = formattedBytes(Int64(os_proc_available_memory()))
            case 1:
                cell.textLabel?.text = localize("memory.status.physical", nil)
                cell.detailTextLabel?.text = formattedBytes(
                    Int64(ProcessInfo.processInfo.physicalMemory))
            case 2:
                cell.textLabel?.text = localize("memory.status.entitlement", nil)
                cell.detailTextLabel?.text = localize(
                    hasIML ? "memory.status.enabled" : "memory.status.not_enabled", nil)
            default:
                cell.textLabel?.text = localize("memory.status.eva", nil)
                cell.detailTextLabel?.text = localize(
                    hasEVA ? "memory.status.enabled" : "memory.status.not_enabled", nil)
            }
        case 1:
            let bridge = AMEMemoryLimitBridge.shared()
            cell.textLabel?.text = localize("memory.anisette.server", nil)
            if bridge.anisetteServerAuto {
                cell.detailTextLabel?.text = "\(localize("memory.anisette.auto", nil))\n"
                    + String(format: localize("memory.anisette.starts_with", nil),
                             bridge.anisetteAutoStartServerName)
            } else {
                var name: String?
                for server in bridge.anisetteServers() {
                    if server["address"] == bridge.anisetteServerURL {
                        name = server["name"]
                        break
                    }
                }
                cell.detailTextLabel?.text = name != nil
                    ? "\(name!)\n\(bridge.anisetteServerURL)"
                    : bridge.anisetteServerURL
            }
            cell.accessoryType = .disclosureIndicator
            cell.isUserInteractionEnabled = !busy
        case 2:
            cell.textLabel?.text = localize(
                signedIn ? "memory.signout" : "memory.signin.action", nil)
            cell.detailTextLabel?.text = busy ? localize("memory.status.working", nil) : nil
            cell.isUserInteractionEnabled = !busy
            cell.textLabel?.textColor = busy ? .secondaryLabel : view.tintColor
        case 3:
            if (teams?.count ?? 0) == 0 {
                cell.textLabel?.text = localize("memory.team.none", nil)
                cell.selectionStyle = .none
                break
            }
            let team = teams![indexPath.row]
            cell.textLabel?.text = team["name"]
            cell.detailTextLabel?.text = team["identifier"]
            cell.accessoryType = team["identifier"] == selectedTeam?["identifier"]
                ? .checkmark : .none
            cell.isUserInteractionEnabled = !busy
        case 4:
            if (appIDs?.count ?? 0) == 0 {
                cell.textLabel?.text = localize("memory.app_id.none", nil)
                cell.selectionStyle = .none
                break
            }
            let appID = appIDs![indexPath.row]
            let isThisApp = appID["bundleIdentifier"] == Bundle.main.bundleIdentifier
            cell.textLabel?.text = isThisApp
                ? "\(appID["name"] ?? "(null)") (\(localize("memory.app_id.this_app", nil)))"
                : appID["name"]
            var detail = appID["bundleIdentifier"]
            if appID["increasedMemoryLimit"] == "1" {
                detail = (detail ?? "") + "\n" + localize("memory.app_id.already_enabled", nil)
            }
            cell.detailTextLabel?.text = detail
            cell.accessoryType = appID["identifier"] == selectedAppID?["identifier"]
                ? .checkmark : .none
            cell.isUserInteractionEnabled = !busy
        case 5:
            cell.textLabel?.text = localize("memory.enable.action", nil)
            cell.textLabel?.textAlignment = .center
            let enabled = !busy && selectedAppID != nil
            cell.isUserInteractionEnabled = enabled
            cell.textLabel?.textColor = enabled ? view.tintColor : .secondaryLabel
        default:
            break
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if busy { return }
        switch indexPath.section {
        case 1:
            actionPickAnisetteServer()
        case 2:
            if signedIn { actionSignOut() } else { actionSignIn() }
        case 3:
            if indexPath.row < (teams?.count ?? 0) {
                selectedTeam = teams![indexPath.row]
                appIDs = nil
                selectedAppID = nil
                tableView.reloadData()
                actionFetchAppIDs()
            }
        case 4:
            if indexPath.row < (appIDs?.count ?? 0) {
                selectedAppID = appIDs![indexPath.row]
                tableView.reloadData()
            }
        case 5:
            actionEnable()
        default:
            break
        }
    }
}
