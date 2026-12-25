//
//  LauncherPrefGameDirViewController.swift
//  Amethyst-iOS
//
//  Swift (UIKit) conversion of LauncherPrefGameDirViewController.m.
//  Same layout, order, strings and behaviour; no redesign.
//
//  Bridging header is assumed to expose the existing core headers:
//  LauncherNavigationController.h, LauncherPreferences.h
//  (getPrefObject/setPrefObject/toggleIsolatedPref), PLProfiles.h,
//  NSFileManager+NRFileManager.h (nr_getAllocatedSize), ios_uikit_bridge.h
//  (showDialog) and utils.h (localize).
//

import UIKit

@objc(LauncherPrefGameDirViewController)
final class LauncherPrefGameDirViewController: UITableViewController, UITextFieldDelegate {

    private var array: [String] = []

    // getenv("AME_HOME") as the original "%s" format saw it.
    private var ameHome: String {
        if let value = getenv("AME_HOME") {
            return String(cString: value)
        }
        return "(null)"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = localize("preference.title.game_directory", nil)

        array = []
        array.append("default")

        tableView = UITableView(frame: .zero, style: .insetGrouped)
        tableView.keyboardDismissMode = .interactive
        tableView.sectionFooterHeight = 50

        let path = "\(ameHome)/instances"

        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(atPath: path)) ?? []
        for file in files {
            var isDir: ObjCBool = false
            // As in the original: this checks the instances directory
            // itself, not each entry inside it.
            fm.fileExists(atPath: path, isDirectory: &isDir)
            if isDir.boolValue && file != "default" {
                array.append(file)
            }
        }
    }

    private func changeSelection(to name: String) {
        if getenv("DEMO_LOCK") != nil { return }

        setPrefObject("general.game_directory", name)
        let multidirPath = "\(ameHome)/instances/\(name)"
        // @(getenv("GAME_DIR")) in the original.
        guard let gameDir = getenv("GAME_DIR") else { return }
        let lasmPath = String(cString: gameDir)
        try? FileManager.default.removeItem(atPath: lasmPath)
        try? FileManager.default.createSymbolicLink(atPath: lasmPath,
                                                    withDestinationPath: multidirPath)
        FileManager.default.changeCurrentDirectoryPath(lasmPath)
        toggleIsolatedPref(false)
        // -[LauncherNavigationController reloadProfileList] is not declared
        // in its header; the original reached it with performSelector:.
        navigationController?.perform(Selector(("reloadProfileList")))
    }

    // MARK: - UITableViewDataSource / Delegate

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return array.count
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        var view: UITextField
        var cell = tableView.dequeueReusableCell(withIdentifier: "cell")
        if cell == nil {
            cell = UITableViewCell(style: .subtitle, reuseIdentifier: "cell")
            view = UITextField(frame: CGRect(
                x: 20, y: 10,
                width: (cell!.bounds.size.width - 40) / 2,
                height: cell!.bounds.size.height - 20))
            view.addTarget(view, action: #selector(UIResponder.resignFirstResponder),
                           for: .editingDidEndOnExit)
            view.autocorrectionType = .no
            view.autocapitalizationType = .none
            view.autoresizingMask = .flexibleWidth
            view.delegate = self
            view.returnKeyType = .done
            view.isUserInteractionEnabled = indexPath.row != 0
            cell!.contentView.addSubview(view)
            cell!.detailTextLabel?.text = "..."
        }
        let resultCell = cell!
        view = resultCell.contentView.subviews.first as! UITextField
        view.placeholder = array[indexPath.row]
        view.text = array[indexPath.row]
        resultCell.textLabel?.isHidden = true
        resultCell.textLabel?.text = view.text

        // Calculate the instance size
        let name = array[indexPath.row]
        DispatchQueue.global(qos: .default).async { [weak self] in
            var folderSize: UInt64 = 0
            let directory = "\(self?.ameHome ?? "(null)")/instances/\(name)"
            FileManager.default.nr_getAllocatedSize(
                &folderSize, ofDirectoryAt: URL(fileURLWithPath: directory), error: nil)
            DispatchQueue.main.async {
                resultCell.detailTextLabel?.text = ByteCountFormatter.string(
                    fromByteCount: Int64(folderSize), countStyle: .memory)
            }
        }

        if (getPrefObject("general.game_directory") as? String) == array[indexPath.row] {
            resultCell.accessoryType = .checkmark
        } else {
            resultCell.accessoryType = .none
        }

        return resultCell
    }

    override func tableView(_ tableView: UITableView, viewForFooterInSection section: Int) -> UIView? {
        let view = UITextField()
        view.addTarget(view, action: #selector(UIResponder.resignFirstResponder),
                       for: .editingDidEndOnExit)
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.delegate = self
        view.placeholder = localize("preference.multidir.add_directory", nil)
        view.returnKeyType = .done
        return view
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        changeSelection(to: array[indexPath.row])
        tableView.deselectRow(at: indexPath, animated: false)
        for i in 0..<array.count {
            let cell = self.tableView.cellForRow(at: IndexPath(row: i, section: 0))
            if i == indexPath.row {
                cell?.accessoryType = .checkmark
            } else {
                cell?.accessoryType = .none
            }
        }
    }

    private func createOpenScheme(_ scheme: String, at directory: String) -> (UIAction) -> Void {
        return { _ in
            UIApplication.shared.open(
                URL(string: "\(scheme)://\(directory)")!,
                options: [:], completionHandler: nil)
        }
    }

    override func tableView(_ tableView: UITableView,
                            contextMenuConfigurationForRowAt indexPath: IndexPath,
                            point: CGPoint) -> UIContextMenuConfiguration? {
        let menuItems: [UIMenuElement]
        var openItems: [UIAction] = []

        let directory = "\(ameHome)/instances/\(array[indexPath.row])"
        let apps = [
            "shareddocuments": "Files",
            "filza": "Filza",
            "santander": "Santander",
        ]
        for key in apps.keys {
            let url = "\(key)://"
            if UIApplication.shared.canOpenURL(URL(string: url)!) {
                openItems.append(UIAction(
                    title: apps[key]!, image: nil, identifier: nil,
                    handler: createOpenScheme(key, at: directory)))
            }
        }
        let open = UIMenu(title: "", image: nil, identifier: nil,
                          options: .displayInline, children: openItems)

        if indexPath.row == 0 {
            // You can't delete or rename the default instance, though there will be a reset action
            menuItems = [open]
        } else {
            let rename = UIAction(
                title: localize("Rename", nil),
                image: UIImage(systemName: "pencil"),
                identifier: nil) { [weak self] _ in
                    let view = self?.tableView.cellForRow(at: indexPath)
                    _ = view?.contentView.subviews.first?.becomeFirstResponder()
                }

            let delete = UIAction(
                title: localize("Delete", nil),
                image: UIImage(systemName: "trash"),
                identifier: nil) { [weak self] _ in
                    self?.actionDelete(at: indexPath)
                }
            delete.attributes = .destructive

            menuItems = [open, rename, delete]
        }

        let name = array[indexPath.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(title: name, children: menuItems)
        }
    }

    override func tableView(_ tableView: UITableView,
                            commit editingStyle: UITableViewCell.EditingStyle,
                            forRowAt indexPath: IndexPath) {
        if editingStyle == .delete {
            actionDelete(at: indexPath)
        }
    }

    override func tableView(_ tableView: UITableView,
                            editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle {
        if indexPath.row == 0 {
            return .none
        } else {
            return .delete
        }
    }

    private func actionDelete(at indexPath: IndexPath) {
        let view = tableView.cellForRow(at: indexPath)
        let title = localize("preference.title.confirm", nil)
        let message = String(format: localize("preference.title.confirm.delete_game_directory", nil),
                             array[indexPath.row])
        let confirmAlert = UIAlertController(title: title, message: message,
                                             preferredStyle: .actionSheet)
        confirmAlert.popoverPresentationController?.sourceView = view
        confirmAlert.popoverPresentationController?.sourceRect = view?.bounds ?? .zero
        let ok = UIAlertAction(title: localize("OK", nil), style: .destructive) { [weak self] _ in
            guard let self else { return }
            let directory = "\(self.ameHome)/instances/\(self.array[indexPath.row])"
            do {
                try FileManager.default.removeItem(atPath: directory)
                if (getPrefObject("general.game_directory") as? String) == self.array[indexPath.row] {
                    self.changeSelection(to: self.array[0])
                    self.tableView.cellForRow(at: IndexPath(row: 0, section: 0))?
                        .accessoryType = .checkmark
                }
                self.array.remove(at: indexPath.row)
                self.tableView.deleteRows(at: [indexPath], with: .automatic)
            } catch {
                showDialog(localize("Error", nil), error.localizedDescription)
            }
        }
        let cancel = UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil)
        confirmAlert.addAction(cancel)
        confirmAlert.addAction(ok)
        present(confirmAlert, animated: true, completion: nil)
    }

    @objc func dismissModalViewController() {
        navigationController?.dismiss(animated: true, completion: nil)
    }

    // MARK: - UITextFieldDelegate

    func textFieldDidEndEditing(_ sender: UITextField) {
        let isFooterView = sender.superview == tableView
        if !sender.hasText || sender.text == sender.placeholder {
            if isFooterView {
                return
            }
            sender.text = sender.placeholder
            return
        }

        var error: Error?
        let text = sender.text ?? ""
        let dest = "\(ameHome)/instances/\(text)"
        do {
            if isFooterView {
                try FileManager.default.createDirectory(
                    atPath: dest, withIntermediateDirectories: false, attributes: nil)
            } else {
                let source = "\(ameHome)/instances/\(sender.placeholder ?? "")"
                try FileManager.default.moveItem(atPath: source, toPath: dest)
            }
        } catch let caught {
            error = caught
        }

        if error == nil {
            changeSelection(to: text)
            if isFooterView {
                let indexPath = IndexPath(row: array.count, section: 0)
                array.append(text)
                tableView.beginUpdates()
                tableView.insertRows(at: [indexPath], with: .automatic)
                tableView.endUpdates()
                tableView(tableView, didSelectRowAt: indexPath)
                // Clear text
                sender.text = ""
            } else {
                let index = array.firstIndex(of: sender.placeholder ?? "")!
                array[index] = text
                sender.placeholder = text
                let indexPath = IndexPath(row: index, section: 0)
                tableView(tableView, didSelectRowAt: indexPath)
            }
        } else {
            // Restore to the previous name if we encounter an error
            if !isFooterView {
                sender.text = sender.placeholder
            }
            showDialog(localize("Error", nil), error!.localizedDescription)
        }
    }

    func textField(_ textField: UITextField,
                   shouldChangeCharactersIn range: NSRange,
                   replacementString string: String) -> Bool {
        textField.invalidateIntrinsicContentSize()
        var frame = textField.frame
        frame.size.width = max(50, textField.intrinsicContentSize.width + 10)
        textField.frame = frame
        return true
    }
}
