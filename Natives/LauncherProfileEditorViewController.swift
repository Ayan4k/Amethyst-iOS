// Swift port of LauncherProfileEditorViewController.m/.h (UIKit, no
// redesign): same rows, order, strings, constants and behaviour, including
// the profile icon picker and the version picker. Core APIs are called
// as-is through the bridging header (PLPrefTableViewController, PLProfiles,
// PickTextField, MinecraftResourceUtils, LauncherNavigationController.h for
// localVersionList/remoteVersionList, LauncherPreferences.h, UIKit+hook.h,
// ios_uikit_bridge.h, utils.h).

import PhotosUI
import UIKit

@objc(ProfileIconPickerCell)
final class ProfileIconPickerCell: UICollectionViewCell {
    var iconView: UIImageView!
    var titleLabel: UILabel!
    var checkView: UIImageView!

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 12
        clipsToBounds = true
        iconView = UIImageView()
        iconView.contentMode = .scaleAspectFill
        iconView.clipsToBounds = true
        iconView.layer.cornerRadius = 8
        contentView.addSubview(iconView)
        titleLabel = UILabel()
        titleLabel.font = UIFont.systemFont(ofSize: 13, weight: .medium)
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2
        contentView.addSubview(titleLabel)
        checkView = UIImageView(image: UIImage(systemName: "checkmark.circle.fill"))
        checkView.tintColor = .systemBlue
        checkView.isHidden = true
        contentView.addSubview(checkView)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.size.width
        let height = contentView.bounds.size.height
        if width > 180 {
            iconView.frame = CGRect(x: 14, y: (height - 40) / 2.0, width: 40, height: 40)
            titleLabel.frame = CGRect(x: 66, y: 6, width: width - 112, height: height - 12)
            titleLabel.textAlignment = .left
        } else {
            let iconSize = min(width - 24, height - 48)
            iconView.frame = CGRect(
                x: (width - iconSize) / 2.0, y: 10, width: iconSize, height: iconSize)
            titleLabel.frame = CGRect(
                x: 4, y: iconView.frame.maxY + 4, width: width - 8, height: 34)
            titleLabel.textAlignment = .center
        }
        checkView.frame = CGRect(x: width - 34, y: (height - 24) / 2.0, width: 24, height: 24)
        if width <= 180 {
            checkView.frame = CGRect(x: width - 30, y: 6, width: 24, height: 24)
        }
    }
}

@objc(ProfileIconPickerHeader)
final class ProfileIconPickerHeader: UICollectionReusableView {
    var titleLabel: UILabel!

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel = UILabel(frame: bounds)
        titleLabel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        titleLabel.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .secondaryLabel
        addSubview(titleLabel)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }
}

@objc(ProfileIconPickerViewController)
final class ProfileIconPickerViewController: UICollectionViewController,
    UICollectionViewDelegateFlowLayout, PHPickerViewControllerDelegate {

    var currentIcon: String?
    var selectionHandler: ((String?) -> Void)?

    init() {
        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 12
        layout.minimumLineSpacing = 12
        layout.sectionInset = UIEdgeInsets(top: 8, left: 16, bottom: 20, right: 16)
        super.init(collectionViewLayout: layout)
        title = localize("Profile icon", nil)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.backgroundColor = .systemGroupedBackground
        collectionView.register(
            ProfileIconPickerCell.self, forCellWithReuseIdentifier: "ProfileIconCell")
        collectionView.register(
            ProfileIconPickerHeader.self,
            forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
            withReuseIdentifier: "ProfileIconHeader")
    }

    override func numberOfSections(in collectionView: UICollectionView) -> Int {
        return 2
    }

    override func collectionView(
        _ collectionView: UICollectionView, numberOfItemsInSection section: Int
    ) -> Int {
        return section == 0 ? 2 : PLProfiles.builtinProfileIcons.count
    }

    override func collectionView(
        _ collectionView: UICollectionView,
        viewForSupplementaryElementOfKind kind: String,
        at indexPath: IndexPath
    ) -> UICollectionReusableView {
        let header = collectionView.dequeueReusableSupplementaryView(
            ofKind: kind,
            withReuseIdentifier: "ProfileIconHeader",
            for: indexPath) as! ProfileIconPickerHeader
        header.titleLabel.text = indexPath.section == 0
            ? localize("Custom", nil) : localize("Built-in icons", nil)
        return header
    }

    func collectionView(
        _ collectionView: UICollectionView,
        layout collectionViewLayout: UICollectionViewLayout,
        sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
        let available = collectionView.bounds.size.width - 32
        if indexPath.section == 0 {
            return CGSize(width: available, height: 64)
        }
        let columns: CGFloat = collectionView.bounds.size.width >= 700 ? 6 : 4
        let width = floor((available - (columns - 1) * 12) / columns)
        return CGSize(width: width, height: width + 48)
    }

    func collectionView(
        _ collectionView: UICollectionView,
        layout collectionViewLayout: UICollectionViewLayout,
        referenceSizeForHeaderInSection section: Int
    ) -> CGSize {
        return CGSize(width: collectionView.bounds.size.width, height: 34)
    }

    override func collectionView(
        _ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: "ProfileIconCell", for: indexPath)
            as! ProfileIconPickerCell
        cell.checkView.isHidden = true
        if indexPath.section == 0 {
            if indexPath.item == 0 {
                cell.titleLabel.text = localize("Choose from Photos", nil)
                cell.iconView.image = UIImage(systemName: "photo.on.rectangle")
                cell.iconView.tintColor = view.tintColor
                cell.checkView.isHidden =
                    !(currentIcon?.hasPrefix("data:image/") ?? false)
            } else {
                cell.titleLabel.text = localize("Use Default Icon", nil)
                PLProfiles.loadIcon(
                    forProfile: NSDictionary(), into: cell.iconView,
                    size: CGSize(width: 40, height: 40))
                cell.checkView.isHidden = (currentIcon?.count ?? 0) > 0
            }
        } else {
            let icon = PLProfiles.builtinProfileIcons[indexPath.item]
            cell.titleLabel.text = localize(icon["name"], nil)
            cell.iconView.image = PLProfiles.builtinProfileIconImage(
                forIdentifier: icon["id"], size: CGSize(width: 72, height: 72))
            let value = "builtin:" + (icon["id"] ?? "")
            cell.checkView.isHidden = currentIcon != value
        }
        return cell
    }

    private func finishWithIcon(_ icon: String?) {
        selectionHandler?(icon)
        navigationController?.popViewController(animated: true)
    }

    override func collectionView(
        _ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath
    ) {
        collectionView.deselectItem(at: indexPath, animated: true)
        if indexPath.section == 1 {
            let icon = PLProfiles.builtinProfileIcons[indexPath.item]
            finishWithIcon("builtin:" + (icon["id"] ?? ""))
            return
        }
        if indexPath.item == 1 {
            finishWithIcon(nil)
            return
        }
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true, completion: nil)
    }

    func picker(
        _ picker: PHPickerViewController,
        didFinishPicking results: [PHPickerResult]
    ) {
        picker.dismiss(animated: true, completion: nil)
        guard let provider = results.first?.itemProvider,
            provider.canLoadObject(ofClass: UIImage.self)
        else { return }
        provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            guard let source = object as? UIImage else { return }
            let target = CGSize(width: 128, height: 128)
            let renderer = UIGraphicsImageRenderer(size: target)
            let cropped = renderer.image { _ in
                let scale = max(
                    target.width / source.size.width,
                    target.height / source.size.height)
                let drawSize = CGSize(
                    width: source.size.width * scale,
                    height: source.size.height * scale)
                source.draw(
                    in: CGRect(
                        x: (target.width - drawSize.width) / 2.0,
                        y: (target.height - drawSize.height) / 2.0,
                        width: drawSize.width, height: drawSize.height))
            }
            guard let png = cropped.pngData() else { return }
            let value = "data:image/png;base64,"
                + png.base64EncodedString(options: [])
            DispatchQueue.main.async {
                self?.finishWithIcon(value)
            }
        }
    }
}

@objc(LauncherProfileEditorViewController)
final class LauncherProfileEditorViewController: PLPrefTableViewController,
    UIPickerViewDataSource, UIPickerViewDelegate {

    @objc var profile: NSMutableDictionary!

    private var oldName: String?

    private var versionList: [Any]?
    private var versionTextField: PickTextField?
    private var versionTypeControl: UISegmentedControl!
    private var versionPickerView: UIPickerView!
    private var versionPickerToolbar: UIToolbar!
    // int in the original: assigning NSNotFound truncates to -1, which the
    // version picker logic below relies on for unknown versions.
    private var versionSelectedAt: Int32 = 0

    override func viewDidLoad() {
        // Setup navigation bar & appearance
        title = localize("Edit profile", nil)
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self, action: #selector(actionDone))
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close, target: self, action: #selector(actionClose))
        navigationController?.isModalInPresentation = true
        prefSectionsVisible = true

        // Setup preference getter and setter
        getPreference = { [weak self] section, key in
            guard let self, let key else { return nil }
            let value = self.profile?.object(forKey: key) as? String
            if key == "playtimeEnabled" && (value?.count ?? 0) == 0 {
                // Playtime is on unless the profile explicitly turned it off.
                return "true"
            }
            if key == "favorite" && (value?.count ?? 0) == 0 {
                // Not a favorite unless the profile explicitly says so.
                return "false"
            }
            if (value?.count ?? 0) > 0
                || !self.isPickField(atSection: section, key: key) {
                return value
            } else {
                return "(default)"
            }
        }
        setPreference = { [weak self] section, key, value in
            guard let self, let key else { return }
            if (value as? String) == "(default)"
                && self.isPickField(atSection: section, key: key) {
                self.profile?.removeObject(forKey: key)
            } else if let value {
                self.profile?.setObject(value, forKey: key as NSString)
            }
        }

        // Obtain all the lists
        oldName = getPreference(nil, "name") as? String
        if (oldName?.count ?? 0) == 0 {
            setPreference(nil, "name", "New Profile")
        }
        let rendererKeys = getRendererKeys(true)
        let rendererList = getRendererNames(true)
        let ameHome = getenv("AME_HOME").map { String(cString: $0) } ?? "(null)"
        let touchControlList = listFiles(atPath: "\(ameHome)/controlmap")
        let gamepadControlList = listFiles(atPath: "\(ameHome)/controlmap/gamepads")
        var javaList = ((getPrefObject("java.java_homes") as? NSDictionary)?.allKeys
            as? [String]) ?? []
        javaList = (javaList as NSArray).sortedArray(
            using: #selector(NSString.compare(_:))) as! [String]
        javaList[0] = "(default)"

        // Setup version picker
        setupVersionPicker()
        // Captures self strongly, as the original block did.
        let typeVersionPicker: CreateView = { cell, section, key, item in
            self.typeTextField(cell, section, key, item)
            let textField = cell?.accessoryView as? PickTextField
            self.versionTextField = textField
            textField?.inputAccessoryView = self.versionPickerToolbar
            textField?.inputView = self.versionPickerView
            // Auto pick version type
            if self.versionList != nil { return }
            if MinecraftResourceUtils.findVersion(
                textField?.text, in: localVersionList) != nil {
                self.versionTypeControl.selectedSegmentIndex = 0
            } else {
                let selected = MinecraftResourceUtils.findVersion(
                    textField?.text, in: remoteVersionList) as? NSDictionary
                if let selected {
                    let types = ["installed", "release", "snapshot", "old_beta", "old_alpha"]
                    let type = selected.object(forKey: "type") as? String
                    self.versionTypeControl.selectedSegmentIndex =
                        type.flatMap { types.firstIndex(of: $0) } ?? NSNotFound
                } else {
                    // Version not found
                    self.versionTypeControl.selectedSegmentIndex = 0
                }
            }
            self.versionSelectedAt = -1
            self.changeVersionType(nil)
        }

        let typeProfileIcon: CreateView = { [weak self] cell, _, _, _ in
            guard let cell else { return }
            cell.selectionStyle = .gray
            let accessory = UIView(frame: CGRect(x: 0, y: 0, width: 150, height: 44))
            let valueLabel = UILabel(frame: CGRect(x: 0, y: 0, width: 92, height: 44))
            valueLabel.textAlignment = .right
            valueLabel.textColor = .secondaryLabel
            valueLabel.font = UIFont.systemFont(ofSize: 15)
            let icon = self?.profile?.object(forKey: "icon") as? String
            if let icon, icon.hasPrefix("builtin:") {
                let identifier = String(icon.dropFirst(8))
                valueLabel.text = identifier
                for builtin in PLProfiles.builtinProfileIcons {
                    if builtin["id"] == identifier {
                        valueLabel.text = localize(builtin["name"], nil)
                        break
                    }
                }
            } else if let icon, icon.hasPrefix("data:image/") {
                valueLabel.text = localize("Custom", nil)
            } else if (icon?.count ?? 0) > 0 {
                valueLabel.text = localize("Custom", nil)
            } else {
                valueLabel.text = localize("Default", nil)
            }
            accessory.addSubview(valueLabel)
            let iconView = UIImageView(frame: CGRect(x: 100, y: 2, width: 40, height: 40))
            PLProfiles.loadIcon(
                forProfile: self?.profile, into: iconView,
                size: CGSize(width: 40, height: 40))
            accessory.addSubview(iconView)
            cell.accessoryView = accessory
        }

        // Profile folder size with a mods/worlds/cache breakdown, computed off
        // the main thread so opening the editor never stalls on a big folder.
        let typeProfileStorage: CreateView = { [weak self] cell, _, _, _ in
            guard let cell else { return }
            cell.selectionStyle = .none
            let valueLabel = UILabel(frame: CGRect(x: 0, y: 0, width: 230, height: 44))
            valueLabel.textAlignment = .right
            valueLabel.textColor = .secondaryLabel
            valueLabel.font = UIFont.systemFont(ofSize: 12)
            valueLabel.numberOfLines = 2
            valueLabel.text = localize("Calculating…", nil)
            cell.accessoryView = valueLabel
            let profile = self?.profile?.copy() as? NSDictionary
            DispatchQueue.global(qos: .utility).async { [weak valueLabel] in
                let sizes = PLProfiles.current.storageBreakdown(forProfile: profile)
                let text = String(
                    format: "%@\n%@ %@ · %@ %@ · %@ %@",
                    PLProfiles.formattedSize(sizes?["total"]?.uint64Value ?? 0),
                    localize("Mods", nil),
                    PLProfiles.formattedSize(sizes?["mods"]?.uint64Value ?? 0),
                    localize("Worlds", nil),
                    PLProfiles.formattedSize(sizes?["saves"]?.uint64Value ?? 0),
                    localize("Cache", nil),
                    PLProfiles.formattedSize(sizes?["cache"]?.uint64Value ?? 0))
                DispatchQueue.main.async {
                    valueLabel?.text = text
                }
            }
        }

        let typeCleanCache: CreateView = { cell, _, _, _ in
            guard let cell else { return }
            cell.selectionStyle = .gray
            cell.accessoryType = .disclosureIndicator
        }

        // PLPrefTableViewController compares item["type"] by block identity
        // (== self.typePickField etc.), so the superclass's own blocks are
        // inserted as the raw objects KVC returns, not as Swift closures.
        func prefItem(_ pairs: [(String, Any?)]) -> NSMutableDictionary {
            let item = NSMutableDictionary()
            for (key, value) in pairs {
                if let value {
                    item.setObject(value, forKey: key as NSString)
                }
            }
            return item
        }
        let gameDirectory = getPrefObject("general.game_directory")
        prefContents = [
            [
                // General settings
                prefItem([
                    ("key", "name"),
                    ("icon", "tag"),
                    ("title", "preference.profile.title.name"),
                    ("type", value(forKey: "typeTextField")),
                    ("placeholder", oldName),
                ]),
                prefItem([
                    ("key", "lastVersionId"),
                    ("icon", "archivebox"),
                    ("title", "preference.profile.title.version"),
                    ("type", typeVersionPicker),
                    ("placeholder", getPreference(nil, "lastVersionId") as? String),
                    ("customClass", PickTextField.self),
                ]),
                prefItem([
                    ("key", "icon"),
                    ("icon", "photo"),
                    ("title", "Profile icon"),
                    ("type", typeProfileIcon),
                ]),
                prefItem([
                    ("key", "gameDir"),
                    ("icon", "folder"),
                    ("title", "preference.title.game_directory"),
                    ("type", value(forKey: "typeTextField")),
                    ("placeholder",
                        ". -> /Documents/instances/\(gameDirectory.map { "\($0)" } ?? "(null)")"),
                ]),
                // Video and renderer settings
                prefItem([
                    ("key", "renderer"),
                    ("icon", "cpu"),
                    ("type", value(forKey: "typePickField")),
                    ("pickKeys", rendererKeys),
                    ("pickList", rendererList),
                ]),
                // Control settings
                prefItem([
                    ("key", "defaultTouchCtrl"),
                    ("icon", "hand.tap"),
                    ("title", "preference.profile.title.default_touch_control"),
                    ("type", value(forKey: "typePickField")),
                    ("pickKeys", touchControlList),
                    ("pickList", touchControlList),
                ]),
                prefItem([
                    ("key", "defaultGamepadCtrl"),
                    ("icon", "gamecontroller"),
                    ("title", "preference.profile.title.default_gamepad_control"),
                    ("type", value(forKey: "typePickField")),
                    ("pickKeys", gamepadControlList),
                    ("pickList", gamepadControlList),
                ]),
                // Java tweaks
                prefItem([
                    ("key", "javaVersion"),
                    ("icon", "cube"),
                    ("title", "preference.manage_runtime.header.default"),
                    ("type", value(forKey: "typePickField")),
                    ("pickKeys", javaList),
                    ("pickList", javaList),
                ]),
                prefItem([
                    ("key", "javaArgs"),
                    ("icon", "slider.vertical.3"),
                    ("title", "preference.title.java_args"),
                    ("type", value(forKey: "typeTextField")),
                    ("placeholder", "(default)"),
                ]),
                prefItem([
                    ("key", "playtimeEnabled"),
                    ("icon", "clock"),
                    ("title", "Playtime"),
                    ("type", value(forKey: "typeSwitch")),
                    ("customSwitchValue", ["false", "true"]),
                ]),
                prefItem([
                    ("key", "favorite"),
                    ("icon", "star"),
                    ("title", "Favorite"),
                    ("type", value(forKey: "typeSwitch")),
                    ("customSwitchValue", ["false", "true"]),
                ]),
                prefItem([
                    ("key", "profileSize"),
                    ("icon", "internaldrive"),
                    ("title", "Profile size"),
                    ("type", typeProfileStorage),
                ]),
                prefItem([
                    ("key", "cleanCache"),
                    ("icon", "sparkles"),
                    ("title", "Clean cache"),
                    ("type", typeCleanCache),
                ]),
            ]
        ]

        super.viewDidLoad()
    }

    override func tableView(
        _ tableView: UITableView, didSelectRowAt indexPath: IndexPath
    ) {
        let item = prefContents![indexPath.section][indexPath.row]
        if (item.object(forKey: "key") as? String) == "icon" {
            tableView.deselectRow(at: indexPath, animated: true)
            let picker = ProfileIconPickerViewController()
            picker.currentIcon = profile?.object(forKey: "icon") as? String
            picker.selectionHandler = { [weak self] icon in
                if let icon, !icon.isEmpty {
                    self?.profile?.setObject(icon, forKey: "icon" as NSString)
                } else {
                    self?.profile?.removeObject(forKey: "icon")
                }
                self?.tableView.reloadData()
            }
            navigationController?.pushViewController(picker, animated: true)
            return
        }
        if (item.object(forKey: "key") as? String) == "cleanCache" {
            tableView.deselectRow(at: indexPath, animated: true)
            confirmCleanCache(fromCell: tableView.cellForRow(at: indexPath))
            return
        }
        if (item.object(forKey: "key") as? String) == "profileSize" {
            tableView.deselectRow(at: indexPath, animated: true)
            return
        }
        super.tableView(tableView, didSelectRowAt: indexPath)
    }

    // Only the whitelist of cache/temp folders inside the profile folder is
    // removed (see PLProfiles) -- worlds, mods and settings are never touched.
    private func confirmCleanCache(fromCell cell: UITableViewCell?) {
        let profile = self.profile?.copy() as? NSDictionary
        let name = self.profile?.object(forKey: "name") as? String ?? ""
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let cacheSize = PLProfiles.cacheSize(forProfile: profile)
            DispatchQueue.main.async {
                guard let self else { return }
                if cacheSize == 0 {
                    let alert = UIAlertController(
                        title: localize("Clean cache", nil),
                        message: localize(
                            "There is no cache to clean for this profile.", nil),
                        preferredStyle: .alert)
                    alert.addAction(
                        UIAlertAction(
                            title: localize("OK", nil),
                            style: .default, handler: nil))
                    self.present(alert, animated: true, completion: nil)
                    return
                }
                let message = String(
                    format: localize(
                        "Free %@ by deleting cache and temporary files for %@? Worlds, mods and settings are not touched.",
                        nil),
                    PLProfiles.formattedSize(cacheSize), name)
                let confirmAlert = UIAlertController(
                    title: localize("Clean cache", nil), message: message,
                    preferredStyle: .actionSheet)
                confirmAlert.popoverPresentationController?.sourceView = cell ?? self.view
                confirmAlert.popoverPresentationController?.sourceRect =
                    cell?.bounds ?? self.view.bounds
                confirmAlert.addAction(
                    UIAlertAction(
                        title: localize("Cancel", nil),
                        style: .cancel, handler: nil))
                // Captures self strongly, as the original captured strongSelf.
                confirmAlert.addAction(
                    UIAlertAction(
                        title: localize("Clean cache", nil),
                        style: .destructive
                    ) { _ in
                        DispatchQueue.global(qos: .utility).async {
                            let freed = PLProfiles.cleanCache(forProfile: profile)
                            DispatchQueue.main.async {
                                // Refresh the size row with the new numbers.
                                self.tableView.reloadData()
                                let done = UIAlertController(
                                    title: localize("Clean cache", nil),
                                    message: String(
                                        format: localize("Freed %@.", nil),
                                        PLProfiles.formattedSize(freed)),
                                    preferredStyle: .alert)
                                done.addAction(
                                    UIAlertAction(
                                        title: localize("OK", nil),
                                        style: .default, handler: nil))
                                self.present(done, animated: true, completion: nil)
                            }
                        }
                    })
                self.present(confirmAlert, animated: true, completion: nil)
            }
        }
    }

    @objc private func actionClose() {
        navigationController?.dismiss(animated: true, completion: nil)
    }

    @objc private func actionDone() {
        // We might be saving without ending editing, so make sure textFieldDidEndEditing is always called
        let currentTextField = perform(Selector(("_firstResponder")))?
            .takeUnretainedValue() as? UITextField
        if let currentTextField, currentTextField.isDescendant(of: tableView) {
            // PLPrefTableViewController's UITextFieldDelegate implementation,
            // not declared in its header.
            perform(
                Selector(("textFieldDidEndEditing:")), with: currentTextField)
        }

        if (profile?.object(forKey: "name") as? String)?.isEmpty ?? true,
            (oldName?.count ?? 0) > 0 {
            // Return to its old name
            profile?.setObject(oldName!, forKey: "name" as NSString)
        }

        let profileName = profile?.object(forKey: "name") as? String
        if let oldName, oldName == profileName {
            // Not a rename, directly create/replace
            PLProfiles.current.profiles.setObject(profile!, forKey: oldName as NSString)
        } else if let profileName,
            PLProfiles.current.profiles.object(forKey: profileName) == nil {
            // A rename, remove then re-add to update its key name
            if (oldName?.count ?? 0) > 0 {
                PLProfiles.current.profiles.removeObject(forKey: oldName!)
            }
            PLProfiles.current.profiles.setObject(
                profile!, forKey: profileName as NSString)
            // Update selected name
            if PLProfiles.current.selectedProfileName == oldName {
                PLProfiles.current.selectedProfileName = profileName
            }
        } else {
            // Cancel rename since a profile with the same name already exists
            showDialog(
                localize("Error", nil), localize("profile.error.name_exists", nil))
            // Skip dismissing this view controller
            return
        }

        PLProfiles.current.save()
        actionClose()

        // Call LauncherProfilesViewController's viewWillAppear
        let navVC = (presentingViewController as? UISplitViewController)?
            .viewControllers[1] as? UINavigationController
        navVC?.viewControllers[0].viewWillAppear(false)
    }

    private func isPickField(atSection section: String?, key: String?) -> Bool {
        // prefContents is still nil while viewDidLoad sets up the preference
        // blocks; messaging nil made this return NO in the original.
        guard let key, let contents = prefContents, !contents.isEmpty else {
            return false
        }
        let pref = (contents[0] as NSArray).filtered(
            using: NSPredicate(format: "(key == %@)", key)).first as? NSDictionary
        return (pref?.object(forKey: "type") as AnyObject?)
            === (value(forKey: "typePickField") as AnyObject?)
    }

    private func listFiles(atPath path: String) -> NSMutableArray? {
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: path)
        else {
            return nil
        }
        var files = contents
        var i = 0
        while i < files.count {
            if files[i].hasSuffix(".json") {
                i += 1
            } else {
                files.remove(at: i)
            }
        }
        files.insert("(default)", at: 0)
        return NSMutableArray(array: files)
    }

    // MARK: Version picker

    private func setupVersionPicker() {
        versionPickerView = UIPickerView()
        versionPickerView.delegate = self
        versionPickerView.dataSource = self
        versionPickerToolbar = UIToolbar(
            frame: CGRect(x: 0, y: 0, width: 390, height: 44.0))
        versionTypeControl = UISegmentedControl(items: [
            localize("Installed", nil),
            localize("Releases", nil),
            localize("Snapshot", nil),
            localize("Old-beta", nil),
            localize("Old-alpha", nil),
        ])
        versionTypeControl.frame = CGRect(x: 0, y: 0, width: 390, height: 44.0)
        versionTypeControl.autoresizingMask = .flexibleWidth
        versionTypeControl.addTarget(
            self, action: #selector(changeVersionType(_:)), for: .valueChanged)
        // here we go some random private apis I found
        // Private -[UISegmentedControl _uiktest_labelsWithState:] is not
        // exposed to Swift; call it through its IMP.
        let segmentLabels: NSArray? = {
            let sel = NSSelectorFromString("_uiktest_labelsWithState:")
            guard versionTypeControl.responds(to: sel),
                  let imp = versionTypeControl.method(for: sel)
            else { return nil }
            typealias Fn = @convention(c) (AnyObject, Selector, UInt) -> NSArray?
            return unsafeBitCast(imp, to: Fn.self)(versionTypeControl, sel, 0)
        }()
        for case let label as UILabel in segmentLabels ?? [] {
            label.numberOfLines = 0
        }
        versionPickerToolbar.addSubview(versionTypeControl)
    }

    func pickerView(
        _ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int
    ) {
        if (versionList?.count ?? 0) == 0 {
            versionTextField?.text = ""
            return
        }
        versionSelectedAt = Int32(truncatingIfNeeded: row)
        versionTextField?.text = self.pickerView(
            pickerView, titleForRow: row, forComponent: component)
    }

    func numberOfComponents(in pickerView: UIPickerView) -> Int {
        return 1
    }

    func pickerView(
        _ pickerView: UIPickerView, numberOfRowsInComponent component: Int
    ) -> Int {
        return versionList?.count ?? 0
    }

    func pickerView(
        _ pickerView: UIPickerView, titleForRow row: Int, forComponent component: Int
    ) -> String? {
        guard let versionList, versionList.count > row else { return nil }
        let object = versionList[row]
        if let string = object as? String {
            return string
        } else {
            return (object as? NSObject)?.value(forKey: "id") as? String
        }
    }

    @objc private func versionClosePicker() {
        versionTextField?.endEditing(true)
        pickerView(
            versionPickerView,
            didSelectRow: versionPickerView.selectedRow(inComponent: 0),
            inComponent: 0)
    }

    @objc private func changeVersionType(_ sender: UISegmentedControl?) {
        var newVersionList = versionList
        if sender != nil || versionList == nil {
            if versionTypeControl.selectedSegmentIndex == 0 {
                // installed
                newVersionList = localVersionList as? [Any]
            } else {
                let type = ["installed", "release", "snapshot", "old_beta", "old_alpha"][
                    versionTypeControl.selectedSegmentIndex]
                newVersionList = (remoteVersionList as NSArray?)?.filtered(
                    using: NSPredicate(format: "(type == %@)", type))
            }
        }

        if versionSelectedAt == -1 {
            let selected = MinecraftResourceUtils.findVersion(
                versionTextField?.text, in: newVersionList as NSArray?)
            // indexOfObject: with a nil object returned NSNotFound, which
            // truncated to -1 in the original int property.
            versionSelectedAt = selected.map {
                Int32(truncatingIfNeeded: (newVersionList as NSArray?)?.index(of: $0)
                    ?? NSNotFound)
            } ?? -1
        } else {
            // Find the most matching version for this type
            var lastSelected: Any?
            if (versionList?.count ?? 0) > Int(versionSelectedAt) {
                lastSelected = versionList?[Int(versionSelectedAt)]
            }
            if let lastSelected {
                let nearest = MinecraftResourceUtils.findNearestVersion(
                    lastSelected as? NSObject,
                    expectedType: Int32(
                        truncatingIfNeeded: versionTypeControl.selectedSegmentIndex))
                if let nearest {
                    versionSelectedAt = Int32(
                        truncatingIfNeeded: (newVersionList as NSArray?)?.index(
                            of: nearest) ?? NSNotFound)
                }
            }
            lastSelected = nil
            // Get back the currently selected in case none matching version found
            versionSelectedAt = Int32(
                truncatingIfNeeded: min(
                    abs(Int(versionSelectedAt)), (newVersionList?.count ?? 0) - 1))
        }

        versionList = newVersionList
        versionPickerView.reloadAllComponents()
        if versionSelectedAt != -1 {
            versionPickerView.selectRow(
                Int(versionSelectedAt), inComponent: 0, animated: false)
            pickerView(
                versionPickerView, didSelectRow: Int(versionSelectedAt), inComponent: 0)
        }
    }
}
