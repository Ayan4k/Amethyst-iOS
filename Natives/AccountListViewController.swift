import UIKit
import AuthenticationServices

// Converted from AccountListViewController.h/.m (Objective-C) to
// Swift/UIKit, preserving layout, behaviour, ordering, strings and
// constants exactly. Assumes the bridging header exposes the existing
// core headers (authenticator/BaseAuthenticator.h, LauncherPreferences.h,
// ios_uikit_bridge.h, utils.h and AFNetworking's
// UIImageView+AFNetworking.h).

@objc(AccountListViewController)
class AccountListViewController: UITableViewController, UIPopoverPresentationControllerDelegate {

    @objc var whenDelete: ((String) -> Void)?
    @objc var whenItemSelected: (() -> Void)?

    private var accountList: [NSMutableDictionary] = []
    private var authVC: ASWebAuthenticationSession?

    override func viewDidLoad() {
        super.viewDidLoad()

        accountList.removeAll()

        // List accounts
        let ameHome = getenv("AME_HOME").map { String(cString: $0) } ?? "(null)"
        let listPath = "\(ameHome)/accounts"
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(atPath: listPath)) ?? []
        for file in files {
            let path = (listPath as NSString).appendingPathComponent(file)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: path, isDirectory: &isDir)
            if !isDir.boolValue && file.hasSuffix(".json") {
                if let account = parseJSONFromFile(path) {
                    accountList.append(account)
                }
            }
        }

        accountList.sort { a, b in
            // Messaging a nil username in the original compares as equal.
            guard let aName = a["username"] as? String,
                  let bName = b["username"] as? String else {
                return false
            }
            return aName.localizedCaseInsensitiveCompare(bName) == .orderedAscending
        }

        tableView.separatorStyle = .singleLine
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        // Saved accounts + "Add account" + guest (offline) entry.
        return accountList.count + 2
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        var cell = tableView.dequeueReusableCell(withIdentifier: "cell")

        if cell == nil {
            cell = UITableViewCell(style: .subtitle, reuseIdentifier: "cell")
        }

        cell!.accessoryType = .none
        cell!.detailTextLabel?.text = nil
        if indexPath.row == accountList.count {
            cell!.imageView?.image = UIImage(named: "IconAdd")
            cell!.textLabel?.text = localize("login.option.add", nil)
            return cell!
        }
        if indexPath.row == accountList.count + 1 {
            // Guest mode is the existing local/offline account path
            // (LocalAuthenticator): a plain username, no Microsoft
            // sign-in and no token. Labelled as such, never as online.
            cell!.imageView?.image = UIImage(named: "DefaultAccount")
            cell!.textLabel?.text = localize("login.option.guest", nil)
            cell!.detailTextLabel?.text = localize("login.option.guest.detail", nil)
            if (getPrefObject("internal.selected_account") as? String) == "Guest" {
                cell!.accessoryType = .checkmark
            }
            return cell!
        }

        let selected = accountList[indexPath.row]
        let username = selected["username"] as? String
        // By default, display the saved username
        cell!.textLabel?.text = username
        if username?.hasPrefix("Demo.") == true {
            // Remove the prefix "Demo."
            cell!.textLabel?.text = (username! as NSString).substring(from: 5)
            cell!.detailTextLabel?.text = localize("login.option.demo", nil)
        } else if selected["xboxGamertag"] == nil {
            cell!.detailTextLabel?.text = localize("login.option.local", nil)
        } else {
            // Display the Xbox gamertag for online accounts
            cell!.detailTextLabel?.text = selected["xboxGamertag"] as? String
        }

        if username != nil && username == (getPrefObject("internal.selected_account") as? String) {
            cell!.accessoryType = .checkmark
            if let detailText = cell!.detailTextLabel?.text, !detailText.isEmpty {
                cell!.detailTextLabel?.text = String(format: "%@ · %@",
                    localize("login.option.current", nil), detailText)
            } else {
                cell!.detailTextLabel?.text = localize("login.option.current", nil)
            }
        }

        cell!.imageView?.contentMode = .center
        let profilePicURL = (selected["profilePicURL"] as? String)?
            .replacingOccurrences(of: "\\/", with: "/")
        cell!.imageView?.setImageWith(profilePicURL.flatMap { URL(string: $0) },
            placeholderImage: UIImage(named: "DefaultAccount"))

        return cell!
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        let cell = self.tableView.cellForRow(at: indexPath)!

        if indexPath.row == accountList.count {
            actionAddAccount(cell)
            return
        }
        if indexPath.row == accountList.count + 1 {
            actionGuestAccount(cell)
            return
        }

        isModalInPresentation = true
        self.tableView.isUserInteractionEnabled = false
        addActivityIndicator(to: cell)

        let callback: (Any?, Bool) -> Void = { status, success in
            DispatchQueue.main.async {
                self.callbackMicrosoftAuth(status, success: success, forCell: cell)
            }
        }
        (BaseAuthenticator.loadSavedName(accountList[indexPath.row]["username"] as? String) as! BaseAuthenticator)
            .refreshToken(withCallback: callback)
    }

    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        if editingStyle == .delete {
            let str = accountList[indexPath.row]["username"] as! String
            let fm = FileManager.default
            let ameHome = getenv("AME_HOME").map { String(cString: $0) } ?? "(null)"
            let path = "\(ameHome)/accounts/\(str).json"
            if whenDelete != nil {
                whenDelete!(str)
            }
            let xuid = accountList[indexPath.row]["xuid"] as? String
            if let xuid = xuid {
                MicrosoftAuthenticator.clearTokenData(ofProfile: xuid)
            }
            try? fm.removeItem(atPath: path)
            accountList.remove(at: indexPath.row)
            tableView.deleteRows(at: [indexPath], with: .fade)
        }
    }

    override func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle {
        if indexPath.row >= accountList.count {
            return .none
        } else {
            return .delete
        }
    }

    private func parseQueryItems(_ url: String) -> [String: String] {
        var result: [String: String] = [:]
        let queryItems = URLComponents(string: url)?.queryItems ?? []
        for item in queryItems {
            result[item.name] = item.value
        }
        return result
    }

    private func actionGuestAccount(_ sender: UITableViewCell) {
        // Reuse an existing Guest local account if there is one.
        for account in accountList {
            if (account["username"] as? String) == "Guest" {
                let callback: (Any?, Bool) -> Void = { _, success in
                    DispatchQueue.main.async {
                        if success {
                            // The original calls the block unguarded.
                            self.whenItemSelected!()
                            self.dismiss(animated: true, completion: nil)
                        }
                    }
                }
                (BaseAuthenticator.loadSavedName("Guest") as! BaseAuthenticator)
                    .refreshToken(withCallback: callback)
                return
            }
        }
        let alert = UIAlertController(
            title: localize("login.option.guest", nil),
            message: localize("login.warn.message.guest", nil),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: localize("Cancel", nil),
            style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: localize("login.option.guest.continue", nil),
            style: .default) { _ in
                let callback: (Any?, Bool) -> Void = { _, success in
                    DispatchQueue.main.async {
                        if success {
                            self.whenItemSelected!()
                            self.dismiss(animated: true, completion: nil)
                        } else {
                            showDialog(localize("Error", nil),
                                localize("login.error.guest", nil))
                        }
                    }
                }
                LocalAuthenticator(input: "Guest").login(withCallback: callback)
            })
        present(alert, animated: true, completion: nil)
    }

    private func actionAddAccount(_ sender: UITableViewCell) {
        let picker = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        let actionMicrosoft = UIAlertAction(title: localize("login.option.microsoft", nil), style: .default) { _ in
            self.actionLoginMicrosoft(sender)
        }
        picker.addAction(actionMicrosoft)
        let actionLocal = UIAlertAction(title: localize("login.option.local", nil), style: .default) { _ in
            self.actionLoginLocal(sender)
        }
        picker.addAction(actionLocal)
        let cancel = UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil)
        picker.addAction(cancel)

        picker.popoverPresentationController?.sourceView = sender
        picker.popoverPresentationController?.sourceRect = sender.bounds

        present(picker, animated: true, completion: nil)
    }

    private func actionLoginLocal(_ sender: UIView) {
        if getPrefBool("warnings.local_warn") {
            setPrefBool("warnings.local_warn", false)
            let alert = UIAlertController(title: localize("login.warn.title.localmode", nil), message: localize("login.warn.message.localmode", nil), preferredStyle: .actionSheet)
            alert.popoverPresentationController?.sourceView = sender
            alert.popoverPresentationController?.sourceRect = sender.bounds
            let ok = UIAlertAction(title: localize("OK", nil), style: .default) { _ in
                self.actionLoginLocal(sender)
            }
            alert.addAction(ok)
            present(alert, animated: true, completion: nil)
            return
        }
        let controller = UIAlertController(title: localize("Sign in", nil), message: localize("login.option.local", nil), preferredStyle: .alert)
        controller.addTextField { textField in
            textField.placeholder = localize("login.alert.field.username", nil)
            textField.clearButtonMode = .whileEditing
            textField.borderStyle = .roundedRect
        }
        controller.addAction(UIAlertAction(title: localize("OK", nil), style: .default) { _ in
            let textFields = controller.textFields!
            let usernameField = textFields[0]
            let usernameLength = (usernameField.text as NSString?)?.length ?? 0
            if usernameLength < 3 || usernameLength > 16 {
                controller.message = localize("login.error.username.outOfRange", nil)
                self.present(controller, animated: true, completion: nil)
            } else {
                let callback: (Any?, Bool) -> Void = { _, _ in
                    self.whenItemSelected!()
                    self.dismiss(animated: true, completion: nil)
                }
                LocalAuthenticator(input: usernameField.text).login(withCallback: callback)
            }
        })
        controller.addAction(UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil))
        present(controller, animated: true, completion: nil)
    }

    private func actionLoginMicrosoft(_ sender: UITableViewCell) {
        let url = URL(string: "https://login.live.com/oauth20_authorize.srf?client_id=00000000402b5328&response_type=code&scope=service%3A%3Auser.auth.xboxlive.com%3A%3AMBI_SSL&redirect_url=https%3A%2F%2Flogin.live.com%2Foauth20_desktop.srf")!

        authVC = ASWebAuthenticationSession(url: url,
            callbackURLScheme: "ms-xal-00000000402b5328") { callbackURL, error in
            guard let callbackURL = callbackURL else {
                if (error as NSError?)?.code != ASWebAuthenticationSessionError.Code.canceledLogin.rawValue {
                    NSLog("[MSA] web sign-in failed: %@", BaseAuthenticator.redactedAuthErrorDescription(error as NSError?))
                    let info = BaseAuthenticator.safeAuthErrorInfo(forStatus: error)!
                    showDialog(info["title"] as? String, info["message"] as? String)
                }
                return
            }
            // NSLog(@"URL returned = %@", [callbackURL absoluteString]);

            let queryItems = self.parseQueryItems(callbackURL.absoluteString)
            if let code = queryItems["code"] {
                DispatchQueue.main.async {
                    self.isModalInPresentation = true
                    self.tableView.isUserInteractionEnabled = false
                    self.addActivityIndicator(to: sender)
                }
                let callback: (Any?, Bool) -> Void = { status, success in
                    if let statusString = status as? String, statusString == "DEMO" && success {
                        showDialog(localize("login.warn.title.demomode", nil), localize("login.warn.message.demomode", nil))
                    }
                    DispatchQueue.main.async {
                        self.callbackMicrosoftAuth(status, success: success, forCell: sender)
                    }
                }
                MicrosoftAuthenticator(input: code).login(withCallback: callback)
            } else {
                if queryItems["error"]?.hasPrefix("access_denied") == true {
                    // Ignore access denial responses
                    return
                }
                let info = BaseAuthenticator.safeAuthErrorInfo(forStatus: nil)!
                showDialog(info["title"] as? String, info["message"] as? String)
            }
        }

        authVC!.prefersEphemeralWebBrowserSession = true
        authVC!.presentationContextProvider = self

        if authVC!.start() == false {
            showDialog(localize("Error", nil), "Unable to open Safari")
        }
    }

    private func addActivityIndicator(to cell: UITableViewCell) {
        let indicatorStyle = UIActivityIndicatorView.Style.medium
        let indicator = UIActivityIndicatorView(style: indicatorStyle)
        cell.accessoryView = indicator
        indicator.sizeToFit()
        indicator.startAnimating()
    }

    private func removeActivityIndicator(from cell: UITableViewCell) {
        let indicator = cell.accessoryView as? UIActivityIndicatorView
        indicator?.stopAnimating()
        cell.accessoryView = nil
    }

    private func callbackMicrosoftAuth(_ status: Any?, success: Bool, forCell cell: UITableViewCell) {
        if status != nil {
            if success {
                cell.detailTextLabel?.text = status as? String
            } else {
                isModalInPresentation = false
                tableView.isUserInteractionEnabled = true
                removeActivityIndicator(from: cell)
                let info = BaseAuthenticator.safeAuthErrorInfo(forStatus: status)!
                cell.detailTextLabel?.text = info["title"] as? String
                showDialog(info["title"] as? String, info["message"] as? String)
            }
        } else if success {
            whenItemSelected!()
            removeActivityIndicator(from: cell)
            dismiss(animated: true, completion: nil)
        }
    }

    // MARK: - UIPopoverPresentationControllerDelegate

    func adaptivePresentationStyle(for controller: UIPresentationController, traitCollection: UITraitCollection) -> UIModalPresentationStyle {
        return .none
    }
}

extension AccountListViewController: ASWebAuthenticationPresentationContextProviding {
    // MARK: - ASWebAuthenticationPresentationContextProviding

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        return UIApplication.shared.windows.first!
    }
}
