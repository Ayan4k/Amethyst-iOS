//
//  LauncherPrefContCfgViewController.swift
//  Amethyst-iOS
//
//  Swift (UIKit) conversion of LauncherPrefContCfgViewController.m.
//  Same layout, order, strings and behaviour; no redesign.
//
//  Bridging header is assumed to expose the existing core headers:
//  input/ControllerInput.h, customcontrols/CustomControlsUtils.h
//  (initKeycodeTable), FileListViewController.h,
//  LauncherNavigationController.h, LauncherPreferences.h
//  (getPrefObject/setPrefObject), PickTextField.h, ios_uikit_bridge.h
//  (showDialog) and utils.h (localize/parseJSONFromFile).
//

import UIKit

@objc(LauncherPrefContCfgViewController)
final class LauncherPrefContCfgViewController: UITableViewController,
    UITextFieldDelegate, UIPopoverPresentationControllerDelegate,
    UIPickerViewDataSource, UIPickerViewDelegate {

    private var currentFileName: String?
    private var currentMappings: NSMutableDictionary?
    private var keycodePlist: NSDictionary?
    private var editPickMapping: UIPickerView!
    private var activeTextField: UITextField?
    private var prefSections: [String] = []
    private var prefSectionsVisibility: [NSNumber]?
    private var prefControllerTypes: [[String: String]] = []
    private var keyCodeMap = NSMutableArray()
    private var keyValueMap = NSMutableArray()

    // Associated-object keys, as @"gamepad_button" / @"item" were in the
    // Objective-C original (OBJC_ASSOCIATION_ASSIGN in both cases).
    private static var gamepadButtonKey: UInt8 = 0
    private static var itemKey: UInt8 = 0

    private var ameHome: String {
        if let value = getenv("AME_HOME") {
            return String(cString: value)
        }
        return "(null)"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = localize("preference.title.default_gamepad_ctrl", nil)

        if let path = Bundle.main.path(forResource: "glfw_keycodes", ofType: "plist") {
            keycodePlist = NSDictionary(contentsOfFile: path)
        }

        keyCodeMap = NSMutableArray()
        keyValueMap = NSMutableArray()
        initKeycodeTable(keyCodeMap, keyValueMap)

        tableView = UITableView(frame: .zero, style: .insetGrouped)
        tableView.keyboardDismissMode = .interactive
        tableView.sectionFooterHeight = 50

        loadGamepadConfigurationFile()
        prefControllerTypes = [["name": "xbox"], ["name": "playstation"]]

        prefSections = ["config_files", "game_mappings", "menu_mappings", "controller_style"]

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .save, target: self, action: #selector(actionMenuSave))
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close, target: self, action: #selector(exitButtonSelector))

        editPickMapping = UIPickerView()
        editPickMapping.delegate = self
        editPickMapping.dataSource = self
    }

    private func loadGamepadConfigurationFile() {
        let gamepadPath = "\(ameHome)/controlmap/gamepads/\(getPrefObject("control.default_gamepad_ctrl") as? String ?? "(null)")"
        currentMappings = parseJSONFromFile(gamepadPath)
        // As in the original: the file name comes from control.default_ctrl,
        // not control.default_gamepad_ctrl.
        currentFileName = (getPrefObject("control.default_ctrl") as? NSString)?
            .deletingPathExtension
        let filterPredicate = NSPredicate { obj, _ in
            let name = (obj as? NSDictionary)?["name"] as? String ?? ""
            return !name.hasPrefix("mouse_")
        }
        (currentMappings?["mGameMappingList"] as? NSMutableArray)?
            .filter(using: filterPredicate)
        (currentMappings?["mMenuMappingList"] as? NSMutableArray)?
            .filter(using: filterPredicate)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
    }

    // MARK: - UITableViewDataSource / Delegate

    override func numberOfSections(in tableView: UITableView) -> Int {
        return prefSections.count
    }

    private func prefContent(for index: Int) -> NSArray? {
        switch index {
        case 0: return nil // one single cell is defined in cellForRowAt
        case 1: return currentMappings?["mGameMappingList"] as? NSArray
        case 2: return currentMappings?["mMenuMappingList"] as? NSArray
        case 3: return prefControllerTypes as NSArray
        default: return nil
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if section == 0 {
            return 1
        } else {
            return prefContent(for: section)?.count ?? 0
        }
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let item = prefContent(for: indexPath.section)?[indexPath.row] as? NSDictionary
        let cellID = "cellValue\(indexPath.section)"
        var cell = tableView.dequeueReusableCell(withIdentifier: cellID)
        if cell == nil {
            cell = UITableViewCell(style: .value1, reuseIdentifier: cellID)
            cell!.detailTextLabel?.numberOfLines = 0
            cell!.detailTextLabel?.lineBreakMode = .byWordWrapping
            cell!.selectionStyle = .gray
        }
        let resultCell = cell!

        if indexPath.section == 0 {
            resultCell.textLabel?.text = localize("controller_configurator.title.current", nil)
            resultCell.accessoryType = .disclosureIndicator
            resultCell.detailTextLabel?.text =
                getPrefObject("control.default_gamepad_ctrl") as? String
        } else if indexPath.section == 1 || indexPath.section == 2 {
            let keycode = item?["keycode"] as? NSNumber
            resultCell.textLabel?.text = localize(
                "controller_configurator.\(getPrefObject("control.controller_type") as? String ?? "(null)").title.\(item?["name"] as? String ?? "(null)")",
                nil)
            var view = resultCell.accessoryView as? PickTextField
            if view == nil {
                view = PickTextField(frame: CGRect(
                    x: 0, y: 0,
                    width: resultCell.bounds.size.width / 2.1,
                    height: resultCell.bounds.size.height))
                view!.addTarget(view!, action: #selector(UIResponder.resignFirstResponder),
                                for: .editingDidEndOnExit)
                view!.autocorrectionType = .no
                view!.autocapitalizationType = .none
                view!.autoresizingMask = [.flexibleWidth, .flexibleLeftMargin]
                view!.delegate = self
                view!.returnKeyType = .done
                view!.tag = indexPath.section
                view!.textAlignment = .right
                view!.tintColor = .clear
                view!.adjustsFontSizeToFitWidth = true
                view!.inputView = editPickMapping
                view!.setupDoneButton(target: self, action: #selector(closeTextField(_:)))
                resultCell.accessoryView = view
            }
            view!.text = keyCodeMap[keyValueMap.index(of: keycode as Any)] as? String
            objc_setAssociatedObject(view!, &Self.gamepadButtonKey,
                                     item?["name"], .OBJC_ASSOCIATION_ASSIGN)
            objc_setAssociatedObject(view!, &Self.itemKey, item, .OBJC_ASSOCIATION_ASSIGN)
        } else if indexPath.section == 3 {
            let name = item?["name"] as? String ?? "(null)"
            resultCell.textLabel?.text = localize(
                "controller_configurator.title.type.\(name)", nil)
            if (getPrefObject("control.controller_type") as? String) == (item?["name"] as? String) {
                resultCell.accessoryType = .checkmark
            } else {
                resultCell.accessoryType = .none
            }
        }
        return resultCell
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        return localize("controller_configurator.section.\(prefSections[section])", nil)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        let key = "controller_configurator.section.footer.\(prefSections[section])"
        let footer = localize(key, nil)
        return footer == key ? nil : footer
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)

        if indexPath.section == 0 {
            actionMenuLoad()
        } else if indexPath.section == 3 {
            setPrefObject("control.controller_type", prefControllerTypes[indexPath.row]["name"])
            let section = IndexSet(integersIn: 1..<4)
            self.tableView.reloadSections(section, with: .none)
        }
        // 1 and 2 handle themselves with picker views.
    }

    // MARK: - UITextField + UIPickerView

    func pickerView(_ pickerView: UIPickerView, viewForRow row: Int,
                    forComponent component: Int, reusing view: UIView?) -> UIView {
        var label = view as? UILabel
        if label == nil {
            label = UILabel()
            label!.adjustsFontSizeToFitWidth = true
            label!.minimumScaleFactor = 0.5
            label!.textAlignment = .center
        }
        label!.text = self.pickerView(pickerView, titleForRow: row, forComponent: component)
        return label!
    }

    func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int) {
        activeTextField?.text = keyCodeMap[row] as? String
    }

    func numberOfComponents(in pickerView: UIPickerView) -> Int {
        return 1
    }

    func pickerView(_ pickerView: UIPickerView, numberOfRowsInComponent component: Int) -> Int {
        return keyCodeMap.count
    }

    func pickerView(_ pickerView: UIPickerView, titleForRow row: Int,
                    forComponent component: Int) -> String? {
        return keyCodeMap[row] as? String
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        activeTextField = textField
        editPickMapping.selectRow(keyCodeMap.index(of: textField.text as Any),
                                  inComponent: 0, animated: false)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        let cell = textField.superview as! UITableViewCell
        let item = objc_getAssociatedObject(cell.accessoryView!, &Self.itemKey)
            as? NSMutableDictionary
        let text = textField.text ?? ""
        if !text.hasPrefix("SPECIALBTN") {
            item?["keycode"] = keycodePlist?["GLFW_KEY_" + text]
        } else {
            item?["keycode"] = keycodePlist?[text]
        }
        activeTextField = nil
    }

    @objc private func closeTextField(_ sender: UIBarButtonItem) {
        activeTextField?.endEditing(true)
    }

    // MARK: - UI

    @objc func dismissModalViewController() {
        navigationController?.dismiss(animated: true, completion: nil)
    }

    private func actionOpenFilePicker(handler: @escaping (String) -> Void) {
        let vc = FileListViewController()
        vc.listPath = "\(ameHome)/controlmap/gamepads"

        vc.whenItemSelected = handler
        vc.modalPresentationStyle = .popover
        vc.preferredContentSize = CGSize(width: 350, height: 250)

        let popoverController = vc.popoverPresentationController
        popoverController?.sourceView = tableView
        popoverController?.sourceRect = tableView.rectForRow(at: IndexPath(row: 0, section: 0))
        popoverController?.delegate = self
        present(vc, animated: true, completion: nil)
    }

    private func actionMenuLoad() {
        actionOpenFilePicker { [weak self] name in
            guard let self else { return }
            let currentFile = "\(getPrefObject("control.default_gamepad_ctrl") as? String ?? "(null)").json"
            if currentFile != name {
                setPrefObject("control.default_gamepad_ctrl", "\(name).json")
                self.loadGamepadConfigurationFile()
                self.tableView.reloadData()
            }
        }
    }

    private func presentSaveMenu(exit: Bool) {
        let controller = UIAlertController(
            title: localize("custom_controls.control_menu.save", nil),
            message: exit ? localize("custom_controls.control_menu.exit.warn", nil) : "",
            preferredStyle: .alert)
        controller.addTextField { [weak self] textField in
            textField.placeholder = "Name"
            textField.text = self?.currentFileName
            textField.clearButtonMode = .whileEditing
            textField.borderStyle = .roundedRect
        }
        controller.addAction(UIAlertAction(
            title: localize("OK", nil), style: .default) { [weak self, weak controller] _ in
                guard let self, let controller else { return }
                let field = controller.textFields![0]
                let jsonData: Data
                do {
                    jsonData = try JSONSerialization.data(
                        withJSONObject: self.currentMappings as Any,
                        options: .prettyPrinted)
                } catch {
                    showDialog(localize("custom_controls.control_menu.save.error.json", nil),
                               error.localizedDescription)
                    return
                }
                do {
                    try jsonData.write(
                        to: URL(fileURLWithPath:
                            "\(self.ameHome)/controlmap/gamepads/\(field.text ?? "").json"),
                        options: .atomic)
                } catch {
                    showDialog(localize("custom_controls.control_menu.save.error.write", nil),
                               error.localizedDescription)
                    return
                }

                if exit {
                    self.dismissModalViewController()
                }

                setPrefObject("control.default_gamepad_ctrl", "\(field.text ?? "").json")
            })
        if exit {
            controller.addAction(UIAlertAction(
                title: localize("custom_controls.control_menu.discard_changes", nil),
                style: .destructive) { [weak self] _ in
                    self?.dismissModalViewController()
                })
        }
        controller.addAction(UIAlertAction(
            title: localize("Cancel", nil), style: .cancel, handler: nil))
        present(controller, animated: true, completion: nil)
    }

    @objc private func actionMenuSave() {
        presentSaveMenu(exit: false)
    }

    @objc private func exitButtonSelector() {
        let gamepadPath = "\(ameHome)/controlmap/gamepads/\(getPrefObject("control.default_gamepad_ctrl") as? String ?? "(null)")"
        if currentMappings?.isEqual(to: parseJSONFromFile(gamepadPath) as! [AnyHashable: Any]) == true {
            dismissModalViewController()
        } else {
            presentSaveMenu(exit: true)
        }
    }
}
