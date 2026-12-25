import Foundation
import ObjectiveC
import UIKit

// Swift conversion of PLPrefTableViewController.h/.m (UIKit, no redesign).
// The class name, property names and selectors below are the Objective-C
// interface the existing subclasses (LauncherProfileEditorViewController,
// FabricInstallViewController) and LauncherMenuViewController already use,
// so they are all @objc. Preference rows stay plain NSDictionary specs with
// the same keys ("key", "icon", "type", "action", "enableCondition",
// "warnCondition", "warnKey", "customSwitchValue", "customClass",
// "pickKeys", "pickList", "pickImages", "prefSection", "hasDetail",
// "destructive", "requestReload", "showConfirmPrompt", "suppressDoneAlert",
// "canDismissWithSwipe", "class", "title", "placeholder", "min", "max").
//
// Bridging header assumptions (existing core, called as-is): localize()
// from utils.h, playUITapSound()/playUISelectionHaptic() from
// LauncherPreferences.h, DBNumberedSlider, LauncherMenuViewController
// (drawAccountButton), and the three associated-object key pointers
// PLPrefSectionAssociatedKey / PLPrefKeyAssociatedKey /
// PLPrefItemAssociatedKey, which must be defined in Objective-C as
// (const void *)@"section" / @"key" / @"item" so they are the very same
// keys FabricInstallViewController reads with objc_getAssociatedObject
// (sender, @"item"). A Swift string literal would not be that pointer.

// No @objc on these typealiases: @objc cannot be applied to a
// typealias. The @convention(block) types themselves are what makes
// the @objc properties below representable in Objective-C.
public typealias CreateView = @convention(block) (UITableViewCell?, String?, String?, NSDictionary?) -> Void
public typealias GetPreferenceBlock = @convention(block) (String?, String?) -> Any?
public typealias SetPreferenceBlock = @convention(block) (String?, String?, Any?) -> Void

// Block types stored inside the row spec dictionaries. They are
// @convention(block) so blocks created in Objective-C subclasses and
// blocks created in Swift are interchangeable in the same dictionary.
public typealias PrefEnableCondition = @convention(block) () -> Bool
public typealias PrefWarnCondition = @convention(block) (UIView) -> Bool
public typealias PrefAction = @convention(block) () -> Void
public typealias PrefBoolAction = @convention(block) (Bool) -> Void
public typealias PrefStringAction = @convention(block) (String) -> Void

@objc(PLPrefTableViewController)
open class PLPrefTableViewController: UITableViewController, UITextFieldDelegate, UIContextMenuInteractionDelegate, UISearchBarDelegate {

    @objc public var typeButton: CreateView!
    @objc public var typeChildPane: CreateView!
    @objc public var typePickField: CreateView!
    @objc public var typeTextField: CreateView!
    @objc public var typeSlider: CreateView!
    @objc public var typeSwitch: CreateView!

    @objc public var getPreference: GetPreferenceBlock!
    @objc public var setPreference: SetPreferenceBlock!
    @objc public var prefSectionsVisible: Bool = false
    @objc public var hasDetail: Bool = false

    @objc public var prefSections: [String]?
    @objc public var prefSectionsVisibility: NSMutableArray?
    @objc public var prefContents: [[NSDictionary]]!
    @objc public var prefDetailVisible: Bool = false
    @objc public var prefSearchEnabled: Bool = false

    private var currentMenu: UIMenu?
    private var helpBtn: UIBarButtonItem?
    private var prefSearchBar: UISearchBar?
    private var prefSearchText: String?
    private var prefFilteredContents: [[NSDictionary]]?
    private var prefFilteredSections: [NSNumber]?
    private var prefFocusedIndexPath: IndexPath?

    // Only -init created the type* blocks in the Objective-C version;
    // init(style:)/init(nibName:bundle:)/init(coder:) did not, and every
    // existing caller uses init/new. That split is kept exactly.
    // UIViewController's init() is a convenience initializer, so it
    // cannot be overridden; defining convenience init() here replaces
    // it for this class (same pattern as DownloadQueueViewController).
    public convenience init() {
        self.init(nibName: nil, bundle: nil)
        initViewCreation()
    }

    public override init(style: UITableView.Style) {
        super.init(style: style)
    }

    public override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    open override func viewDidLoad() {
        super.viewDidLoad()

        tableView = UITableView(frame: .zero, style: .insetGrouped)
        tableView.keyboardDismissMode = .interactive
        if let prefSections {
            let visibility = NSMutableArray(capacity: prefSections.count)
            for _ in 0..<prefSections.count {
                visibility.add(NSNumber(value: prefSectionsVisible))
            }
            prefSectionsVisibility = visibility
        } else {
            // Display one singe section if prefSection is unspecified
            prefSectionsVisibility = NSMutableArray(array: [NSNumber(value: true)])
        }
        if prefSearchEnabled {
            setupPrefSearchBar()
        }
    }

    // MARK: - Settings search

    private func setupPrefSearchBar() {
        let searchBar = UISearchBar()
        prefSearchBar = searchBar
        searchBar.delegate = self
        searchBar.searchBarStyle = .minimal
        searchBar.placeholder = localize("preference.search_placeholder", nil)
        searchBar.autocorrectionType = .no
        searchBar.autocapitalizationType = .none
        searchBar.accessibilityIdentifier = "settings-search"
        let header = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.size.width, height: 52))
        searchBar.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(searchBar)
        NSLayoutConstraint.activate([
            searchBar.topAnchor.constraint(equalTo: header.topAnchor, constant: 4),
            searchBar.leadingAnchor.constraint(equalTo: header.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            searchBar.trailingAnchor.constraint(equalTo: header.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            searchBar.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -4)
        ])
        tableView.tableHeaderView = header
    }

    @objc public func prefIsSearching() -> Bool {
        return prefSearchEnabled &&
            (prefSearchText?.trimmingCharacters(in: .whitespacesAndNewlines).count ?? 0) > 0
    }

    @objc public func prefOriginalSectionForDisplaySection(_ section: Int) -> Int {
        if prefIsSearching(), section >= 0, section < (prefFilteredSections?.count ?? 0) {
            return prefFilteredSections![section].intValue
        }
        return section
    }

    private func prefDisplayContents() -> [[NSDictionary]]? {
        return prefIsSearching() ? prefFilteredContents : prefContents
    }

    private func prefSectionKeyForDisplaySection(_ section: Int) -> String? {
        let original = prefOriginalSectionForDisplaySection(section)
        if original >= 0, original < (prefSections?.count ?? 0) {
            return prefSections![original]
        }
        return nil
    }

    private func prefItemAtDisplayIndexPath(_ indexPath: IndexPath) -> NSDictionary {
        return prefDisplayContents()![indexPath.section][indexPath.row]
    }

    private func prefSearchKeywordsForKey(_ key: String) -> String {
        // Common synonyms so e.g. "fps" finds the frame rate settings
        let keywords: [String: String] = [
            "max_framerate": "fps frame rate hz refresh 120",
            "vsync": "fps frame sync tearing",
            "frame_pacing": "fps frame latency pacing",
            "renderer": "zink metal vulkan opengl gl graphics gpu",
            "resolution": "scale render size performance fps",
            "dynamic_resolution": "scale performance fps",
            "allocated_memory": "ram memory heap",
            "auto_ram": "ram memory heap",
            "java_args": "jvm arguments flags",
            "env_variables": "environment variables",
            "manage_runtime": "java jre jdk runtime",
            "mouse_speed": "cursor sensitivity",
            "mouse_scale": "cursor size",
            "mouse_cursor": "cursor pointer",
            "virtmouse_enable": "virtual mouse cursor",
            "gesture_mouse": "touch cursor",
            "gyroscope_enable": "gyro motion tilt",
            "gyroscope_sensitivity": "gyro motion",
            "debug_always_attached_jit": "jit",
            "debug_skip_wait_jit": "jit",
            "appicon": "icon app icon alternate home screen christmas midnight purple",
            "custom_background": "background wallpaper image photo theme appearance",
            "wallpaper_library": "wallpaper background built-in library theme appearance geode plains mesa snow nether end",
            "custom_color": "color colour accent tint theme appearance purple",
            "christmas_theme": "christmas snow theme holiday festive winter xmas",
            "theme_pack": "theme pack amethyst purple midnight christmas appearance color background",
            "appearance": "appearance dark light mode auto system theme night",
            "background_blur": "background blur wallpaper sharp photo theme appearance",
            "animated_background": "animated background stars particles motion theme",
            "tinted_glass": "tinted glass liquid capsule tint play profile",
            "battery_saver": "battery saver low power energy effects snow stars",
            "whats_new": "whats new update changelog version features release",
            "intro_animation": "intro splash animation logo startup opening launch",
            "ui_sounds": "sound sounds tap click audio feedback mute silent",
            "haptics": "haptics haptic vibration vibrate feedback tap",
            "news_card": "news release update latest github card announcements",
            "hidden_sidebar": "sidebar menu hide",
            "performance_hud": "fps overlay hud stats",
            "silence_other_audio": "sound audio mute",
            "silence_with_switch": "sound audio mute silent",
            "allow_microphone": "mic voice audio",
            "fullscreen_airplay": "airplay external display tv",
            "curseforge_api_key": "curseforge mods api key",
            "reset_settings": "reset defaults erase",
            "reset_warnings": "reset warnings",
            "backup_export": "backup restore export import save settings profiles share",
            "backup_import": "backup restore export import profile share",
            "world_backup_reminder": "backup world worlds reminder save",
            "world_backup_now": "backup world worlds save copy",
            "storage_warning": "storage space disk free full warning gb",
            "storage_usage": "storage space disk free usage size gb worlds",
            "crash_history": "crash crashes log logs history error report",
            "performance_preset": "performance preset fps quality battery fast smooth profile",
            "keyboard_shortcuts": "keyboard shortcuts keys hotkeys command escape arrows play search",
            "controller_navigation": "controller gamepad xbox playstation dualsense dpad navigation menu",
            "prelaunch_check": "prelaunch pre-launch check vpn memory jit mods compatibility conflict"
        ]
        return keywords[key] ?? ""
    }

    private func prefText(_ text: String, matchesTokens tokens: [String]) -> Bool {
        let haystack = text.lowercased()
        for token in tokens {
            if !haystack.contains(token) {
                return false
            }
        }
        return true
    }

    private func updatePrefSearchFilter() {
        let query = (prefSearchText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty {
            prefFilteredContents = nil
            prefFilteredSections = nil
            tableView.backgroundView = nil
            tableView.reloadData()
            return
        }
        let tokens = query.components(separatedBy: .whitespaces).filter { !$0.isEmpty }

        var filteredContents: [[NSDictionary]] = []
        var filteredSections: [NSNumber] = []
        let contents = prefContents ?? []
        for section in 0..<contents.count {
            let rows = contents[section]
            if rows.isEmpty { continue }
            let sectionKey = section < (prefSections?.count ?? 0) ? prefSections![section] : ""
            let sectionTitle = localize("preference.section.\(sectionKey)", nil)
            let sectionMatches = prefText("\(sectionTitle) \(sectionKey)", matchesTokens: tokens)
            var matched: [NSDictionary] = []
            for row in 1..<rows.count {
                let item = rows[row]
                let key = item["key"] as? String ?? ""
                if sectionMatches {
                    matched.append(item)
                    continue
                }
                let title = localize((item["title"] as? String) ?? "preference.title.\(key)", nil)
                var detail = localize("preference.detail.\(key)", nil)
                if detail.hasPrefix("preference.detail.") { detail = "" }
                let pickList = (item["pickList"] as? [String])?.joined(separator: " ") ?? ""
                let haystack = "\(title) \(detail) \(key.replacingOccurrences(of: "_", with: " ")) \(sectionTitle) \(pickList) \(prefSearchKeywordsForKey(key))"
                if prefText(haystack, matchesTokens: tokens) {
                    matched.append(item)
                }
            }
            if !matched.isEmpty {
                filteredContents.append([rows[0]] + matched)
                filteredSections.append(NSNumber(value: section))
            }
        }
        prefFilteredContents = filteredContents
        prefFilteredSections = filteredSections

        if !filteredContents.isEmpty {
            tableView.backgroundView = nil
        } else {
            let label = UILabel()
            label.text = localize("preference.search_no_results", nil)
            label.textColor = .secondaryLabel
            label.textAlignment = .center
            label.font = .preferredFont(forTextStyle: .body)
            tableView.backgroundView = label
        }
        tableView.reloadData()
    }

    public func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
        searchBar.setShowsCancelButton(true, animated: true)
    }

    public func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
        searchBar.setShowsCancelButton(false, animated: true)
    }

    public func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        prefSearchText = searchText
        updatePrefSearchFilter()
    }

    public func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
    }

    public func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
        searchBar.text = ""
        prefSearchText = ""
        searchBar.resignFirstResponder()
        updatePrefSearchFilter()
    }

    @objc public func drawHelpButton() -> UIBarButtonItem {
        if helpBtn == nil {
            helpBtn = UIBarButtonItem(image: UIImage(systemName: "questionmark.circle"), style: .done, target: self, action: #selector(toggleDetailVisibility))
        }
        return helpBtn!
    }

    open override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Hardware-keyboard context: arrows/Return/Cmd+F act on this list
        // while Settings is the visible screen.
        DispatchQueue.main.async {
            if self.view.window != nil, self.prefSearchBar?.isFirstResponder != true {
                self.becomeFirstResponder()
            }
        }

        // Put navigation buttons back in place if we're first of the navigation controller
        if hasDetail, navigationController != nil {
            // sidebarViewController macro: the menu at the root of the
            // sidebar navigation controller.
            if let sidebarNavController = splitViewController?.viewControllers.first as? UINavigationController,
               let sidebarViewController = sidebarNavController.viewControllers.first as? LauncherMenuViewController {
                navigationItem.rightBarButtonItems = [sidebarViewController.drawAccountButton(), drawHelpButton()]
            }
        }

        // Scan for child pane cells and reload them
        // FIXME: any cheaper operations?
        var indexPaths: [IndexPath] = []
        let displayContents = prefDisplayContents() ?? []
        for section in 0..<displayContents.count {
            let original = prefOriginalSectionForDisplaySection(section)
            if !prefIsSearching(),
               !((prefSectionsVisibility?[original] as? NSNumber)?.boolValue ?? false) {
                continue
            }
            for row in 0..<displayContents[section].count {
                if isType(displayContents[section][row], "typeChildPane") {
                    indexPaths.append(IndexPath(row: row, section: section))
                }
            }
        }
        tableView.reloadRows(at: indexPaths, with: .none)
    }

    // MARK: - UITableView

    @objc private func toggleDetailVisibility() {
        prefDetailVisible = !prefDetailVisible
        tableView.reloadData()
    }

    open override func numberOfSections(in tableView: UITableView) -> Int {
        if prefIsSearching() {
            return prefFilteredContents?.count ?? 0
        }
        return prefSectionsVisibility?.count ?? 0
    }

    open override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if prefIsSearching() {
            return prefFilteredContents![section].count
        }
        if (prefSectionsVisibility?[section] as? NSNumber)?.boolValue ?? false {
            return prefContents![section].count
        }
        return 1
    }

    open override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let item = prefItemAtDisplayIndexPath(indexPath)

        let cellID: String
        let cellStyle: UITableViewCell.CellStyle
        if isType(item, "typeChildPane") || isType(item, "typePickField") {
            cellID = "cellValue1"
            cellStyle = .value1
        } else {
            cellID = "cellSubtitle"
            cellStyle = .subtitle
        }

        var dequeuedCell = tableView.dequeueReusableCell(withIdentifier: cellID)
        if dequeuedCell == nil {
            dequeuedCell = UITableViewCell(style: cellStyle, reuseIdentifier: cellID)
            dequeuedCell!.textLabel?.adjustsFontSizeToFitWidth = true
            dequeuedCell!.textLabel?.numberOfLines = 0
            dequeuedCell!.textLabel?.lineBreakMode = .byWordWrapping
            dequeuedCell!.detailTextLabel?.numberOfLines = 0
            dequeuedCell!.detailTextLabel?.lineBreakMode = .byWordWrapping
        }
        let cell = dequeuedCell!
        // Reset cell properties, as it could be reused
        cell.accessoryType = .none
        cell.accessoryView = nil
        cell.selectionStyle = .none
        cell.textLabel?.textColor = nil
        cell.detailTextLabel?.text = nil

        var key = item["key"] as? String
        if indexPath.row == 0, prefSections != nil {
            key = prefSectionKeyForDisplaySection(indexPath.section)
            cell.selectionStyle = .default
            cell.textLabel?.text = localize("preference.section.\(key ?? "(null)")", nil)
        } else {
            // An item may live in a different display section than the
            // section its value is stored under (Customization items still
            // store under general.*), so honour its prefSection if present.
            let itemSection = (item["prefSection"] as? String) ?? prefSectionKeyForDisplaySection(indexPath.section)
            if let createView = createView(in: item) {
                createView(cell, itemSection, key, item)
            }
            if let accessoryView = cell.accessoryView {
                objc_setAssociatedObject(accessoryView, PLPrefSectionAssociatedKey, itemSection, .OBJC_ASSOCIATION_ASSIGN)
                objc_setAssociatedObject(accessoryView, PLPrefKeyAssociatedKey, key, .OBJC_ASSOCIATION_ASSIGN)
                objc_setAssociatedObject(accessoryView, PLPrefItemAssociatedKey, item, .OBJC_ASSOCIATION_ASSIGN)
            }
            cell.textLabel?.text = localize((item["title"] as? String) ?? "preference.title.\(key ?? "(null)")", nil)
        }

        // Set general properties
        let destructive = (item["destructive"] as? NSNumber)?.boolValue ?? false
        cell.imageView?.tintColor = destructive ? .systemRed : nil
        cell.imageView?.image = (item["icon"] as? String).flatMap { UIImage(systemName: $0) }

        if cellStyle != .value1 {
            cell.detailTextLabel?.text = nil
            if ((item["hasDetail"] as? NSNumber)?.boolValue ?? false), prefDetailVisible {
                cell.detailTextLabel?.text = localize("preference.detail.\(key ?? "(null)")", nil)
            }
        }

        // Check if one has enable condition and call if it does
        let checkEnable = enableCondition(in: item)
        cell.isUserInteractionEnabled = checkEnable == nil || checkEnable!()
        cell.textLabel?.isEnabled = cell.isUserInteractionEnabled
        cell.detailTextLabel?.isEnabled = cell.isUserInteractionEnabled
        if let accessoryView = cell.accessoryView,
           accessoryView.responds(to: Selector(("setEnabled:"))) {
            accessoryView.setValue(cell.isUserInteractionEnabled, forKey: "enabled")
        }

        // Visible keyboard/controller focus (selection style is None on
        // most rows, so selection alone would be invisible).
        let focused = indexPath == prefFocusedIndexPath
        cell.layer.borderWidth = focused ? 2 : 0
        cell.layer.borderColor = focused ? view.tintColor.cgColor : nil
        cell.layer.cornerRadius = focused ? 10 : 0

        return cell
    }

    // MARK: - initViewCreation, showAlert, checkWarn

    private func initViewCreation() {
        typeButton = { [weak self] cell, _, _, item in
            guard let cell, let item else { return }
            let destructive = (item["destructive"] as? NSNumber)?.boolValue ?? false
            cell.selectionStyle = .gray
            cell.textLabel?.textColor = destructive ? .systemRed : self?.view.tintColor
        }

        typeChildPane = { [weak self] cell, section, key, _ in
            guard let cell else { return }
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .gray
            cell.detailTextLabel?.text = self?.getPreference(section, key) as? String
        }

        typeTextField = { [weak self] cell, section, key, item in
            guard let cell, let item else { return }
            let cls = (item["customClass"] as? UITextField.Type) ?? UITextField.self
            let view = cls.init(frame: CGRect(x: 0, y: 0, width: cell.bounds.size.width / 2.1, height: cell.bounds.size.height))
            view.addTarget(view, action: #selector(UIResponder.resignFirstResponder), for: .editingDidEndOnExit)
            view.adjustsFontSizeToFitWidth = true
            view.autocorrectionType = .no
            view.autocapitalizationType = .none
            view.autoresizingMask = [.flexibleWidth, .flexibleLeftMargin]
            view.delegate = self
            view.returnKeyType = .done
            view.textAlignment = .right
            view.placeholder = localize((item["placeholder"] as? String) ?? "preference.placeholder.\(key ?? "(null)")", nil)
            view.text = self?.getPreference(section, key) as? String
            cell.accessoryView = view
        }

        typePickField = { [weak self] cell, section, key, _ in
            guard let cell else { return }
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .gray
            cell.detailTextLabel?.text = self?.getPreference(section, key) as? String
        }

        typeSlider = { [weak self] cell, section, key, item in
            guard let cell, let item else { return }
            let view = DBNumberedSlider(frame: CGRect(x: 0, y: 0, width: cell.bounds.size.width / 2.1, height: cell.bounds.size.height))
            view.addTarget(self, action: #selector(PLPrefTableViewController.sliderMoved(_:)), for: .valueChanged)
            view.autoresizingMask = [.flexibleWidth, .flexibleLeftMargin]
            view.minimumValue = Float((item["min"] as? NSNumber)?.intValue ?? 0)
            view.maximumValue = Float((item["max"] as? NSNumber)?.intValue ?? 0)
            view.isContinuous = true
            view.value = Float(Self.intValue(of: self?.getPreference(section, key)))
            cell.accessoryView = view
        }

        typeSwitch = { [weak self] cell, section, key, item in
            guard let cell, let item else { return }
            let view = UISwitch()
            let customSwitchValue = item["customSwitchValue"] as? [String]
            if customSwitchValue == nil {
                view.setOn(Self.boolValue(of: self?.getPreference(section, key)), animated: false)
            } else {
                view.setOn((self?.getPreference(section, key) as? String) == customSwitchValue![1], animated: false)
            }
            view.addTarget(self, action: #selector(PLPrefTableViewController.switchChanged(_:)), for: .valueChanged)
            cell.accessoryView = view
        }
    }

    private func showAlertOnView(_ view: UIView, title: String?, message: String?) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .actionSheet)
        alert.popoverPresentationController?.sourceView = view
        alert.popoverPresentationController?.sourceRect = view.bounds
        let ok = UIAlertAction(title: localize("OK", nil), style: .cancel, handler: nil)
        alert.addAction(ok)
        present(alert, animated: true, completion: nil)
    }

    private func checkWarn(_ view: UIView) {
        guard let item = objc_getAssociatedObject(view, PLPrefItemAssociatedKey) as? NSDictionary else { return }
        let key = item["key"] as? String

        let isWarnable = warnCondition(in: item)
        let warnKey = item["warnKey"] as? String
        // Display warning if: warn condition is met and either one of these:
        // - does not have warnKey, always warn
        // - has warnKey and its value is YES, warn once and set it to NO
        if let isWarnable, isWarnable(view),
           warnKey == nil || Self.boolValue(of: getPreference("warnings", warnKey)) {
            if let warnKey {
                setPreference("warnings", warnKey, NSNumber(value: false))
            }

            let message = localize("preference.warn.\(key ?? "(null)")", nil)
            showAlertOnView(view, title: localize("Warning", nil), message: message)
        }
    }

    // MARK: - Control event handlers

    @objc private func sliderMoved(_ sender: DBNumberedSlider) {
        checkWarn(sender)
        let section = objc_getAssociatedObject(sender, PLPrefSectionAssociatedKey) as? String
        let key = objc_getAssociatedObject(sender, PLPrefKeyAssociatedKey) as? String

        sender.value = Float(Int(sender.value))
        setPreference(section, key, NSNumber(value: sender.value))
    }

    @objc private func switchChanged(_ sender: UISwitch) {
        checkWarn(sender)
        guard let item = objc_getAssociatedObject(sender, PLPrefItemAssociatedKey) as? NSDictionary else { return }
        let section = objc_getAssociatedObject(sender, PLPrefSectionAssociatedKey) as? String
        let key = item["key"] as? String

        // Special switches may define custom value instead of NO/YES
        let customSwitchValue = item["customSwitchValue"] as? [String]
        setPreference(section, key, customSwitchValue != nil
            ? customSwitchValue![sender.isOn ? 1 : 0]
            : NSNumber(value: sender.isOn))

        // Subtle tap feedback for every settings switch (the ui_sounds /
        // haptics switches preview their own success feedback instead, and
        // turning either off stays silent because the pref is already saved).
        if key != "ui_sounds", key != "haptics" {
            playUITapSound()
            playUISelectionHaptic()
        }

        if let invokeAction = boolAction(in: item) {
            invokeAction(sender.isOn)
        }

        // Some settings may affect the availability of other settings
        // In this case, a switch may request to reload to apply user interaction change
        if (item["requestReload"] as? NSNumber)?.boolValue ?? false {
            tableView.reloadData()
        }
    }

    open override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        if indexPath.row == 0, prefSections != nil {
            if prefIsSearching() {
                return
            }
            let visible = (prefSectionsVisibility?[indexPath.section] as? NSNumber)?.boolValue ?? false
            prefSectionsVisibility?.replaceObject(at: indexPath.section, with: NSNumber(value: !visible))
            tableView.reloadSections(IndexSet(integer: indexPath.section), with: .fade)
            return
        }

        prefSearchBar?.resignFirstResponder()
        let item = prefItemAtDisplayIndexPath(indexPath)

        if isType(item, "typeButton") {
            invokeActionWithPrompt(tableView: tableView, at: indexPath)
            return
        } else if isType(item, "typeChildPane") {
            openChildPane(tableView: tableView, at: indexPath)
            return
        } else if isType(item, "typePickField") {
            openPicker(tableView: tableView, at: indexPath)
            return
        } else if UIDevice.current.userInterfaceIdiom != .tv {
            return
        }

        // userInterfaceIdiom = tvOS
        guard let cell = tableView.cellForRow(at: indexPath) else { return }
        if isType(item, "typeSwitch") {
            if let view = cell.accessoryView as? UISwitch {
                view.isOn = !view.isOn
                view.sendActions(for: .valueChanged)
            }
        }
    }

    // MARK: - External UITableView functions

    private func openChildPane(tableView: UITableView, at indexPath: IndexPath) {
        let item = prefItemAtDisplayIndexPath(indexPath)
        guard let cls = item["class"] as? UIViewController.Type else { return }
        let vc = cls.init()
        if (item["canDismissWithSwipe"] as? NSNumber)?.boolValue ?? false {
            navigationController?.pushViewController(vc, animated: true)
        } else {
            let nav = UINavigationController(rootViewController: vc)
            nav.navigationBar.prefersLargeTitles = true
            nav.isModalInPresentation = true
            navigationController?.present(nav, animated: true, completion: nil)
        }
    }

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            return self?.currentMenu
        }
    }

    // Private UIKit hook from UIKit+hook.h (_UIContextMenuStyle,
    // preferredLayout 3 = _UIContextMenuLayoutCompactMenu). Called through
    // the runtime so the selector and layout value stay exactly as before
    // without depending on how the private class is imported into Swift.
    @objc private func _contextMenuInteraction(_ interaction: UIContextMenuInteraction, styleForMenuWithConfiguration configuration: UIContextMenuConfiguration) -> AnyObject? {
        guard let styleClass = NSClassFromString("_UIContextMenuStyle") as? NSObject.Type,
              let style = styleClass.perform(Selector(("defaultStyle")))?.takeUnretainedValue() as? NSObject else {
            return nil
        }
        style.setValue(3, forKey: "preferredLayout")
        return style
    }

    private func openPicker(tableView: UITableView, at indexPath: IndexPath) {
        guard let cell = tableView.cellForRow(at: indexPath) else { return }
        let item = prefItemAtDisplayIndexPath(indexPath)

        var message: String? = nil
        if (item["hasDetail"] as? NSNumber)?.boolValue ?? false {
            message = localize("preference.detail.\((item["key"] as? String) ?? "(null)")", nil)
        }

        let pickKeys = item["pickKeys"] as? [String] ?? []
        let pickList = item["pickList"] as? [String] ?? []
        let pickImages = item["pickImages"] as? [String]
        var menuItems: [UIAction] = []
        for i in 0..<pickList.count {
            let action = UIAction(
                title: pickList[i],
                image: (pickImages != nil && i < pickImages!.count) ? UIImage(named: pickImages![i]) : nil,
                identifier: nil
            ) { [weak self] _ in
                guard let self else { return }
                cell.detailTextLabel?.text = pickKeys[i]
                self.setPreference((item["prefSection"] as? String) ?? self.prefSectionKeyForDisplaySection(indexPath.section),
                                   item["key"] as? String, pickKeys[i])
                if let invokeAction = self.stringAction(in: item) {
                    invokeAction(pickKeys[i])
                }
            }
            menuItems.append(action)
            if cell.detailTextLabel?.text == pickKeys[i] {
                menuItems.last?.state = .on
            }
        }

        currentMenu = UIMenu(title: message ?? "", children: menuItems)
        let interaction = UIContextMenuInteraction(delegate: self)
        cell.detailTextLabel?.interactions = [interaction]
        // -[UIContextMenuInteraction _presentMenuAtLocation:] (UIKit+hook.h)
        typealias PresentMenuIMP = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        let selector = Selector(("_presentMenuAtLocation:"))
        if interaction.responds(to: selector) {
            let imp = interaction.method(for: selector)
            unsafeBitCast(imp, to: PresentMenuIMP.self)(interaction, selector, .zero)
        }
    }

    private func invokeActionWithPrompt(tableView: UITableView, at indexPath: IndexPath) {
        guard let view = self.tableView.cellForRow(at: indexPath) else { return }
        let item = prefItemAtDisplayIndexPath(indexPath)
        let key = item["key"] as? String

        if (item["showConfirmPrompt"] as? NSNumber)?.boolValue ?? false {
            let destructive = (item["destructive"] as? NSNumber)?.boolValue ?? false
            let title = localize("preference.title.confirm", nil)
            let message = localize("preference.title.confirm.\(key ?? "(null)")", nil)
            let confirmAlert = UIAlertController(title: title, message: message, preferredStyle: .actionSheet)
            confirmAlert.popoverPresentationController?.sourceView = view
            confirmAlert.popoverPresentationController?.sourceRect = view.bounds
            let ok = UIAlertAction(title: localize("OK", nil), style: destructive ? .destructive : .default) { [weak self] _ in
                self?.invokeAction(tableView: tableView, at: indexPath)
            }
            let cancel = UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil)
            confirmAlert.addAction(cancel)
            confirmAlert.addAction(ok)
            present(confirmAlert, animated: true, completion: nil)
        } else {
            invokeAction(tableView: tableView, at: indexPath)
        }
    }

    private func invokeAction(tableView: UITableView, at indexPath: IndexPath) {
        let item = prefItemAtDisplayIndexPath(indexPath)
        let key = item["key"] as? String

        if let invokeAction = action(in: item) {
            invokeAction()
        }
        // Rows that present their own sheet/alert (presets, shortcuts)
        // opt out of the generic "done" alert stacking on top of it.
        if (item["suppressDoneAlert"] as? NSNumber)?.boolValue ?? false { return }

        guard let view = self.tableView.cellForRow(at: indexPath) else { return }
        let title = localize("preference.title.done.\(key ?? "(null)")", nil)
        showAlertOnView(view, title: title, message: nil)
    }

    // MARK: - Keyboard / controller navigation

    @objc public func focusPrefSearchBar() {
        if let prefSearchBar {
            tableView.setContentOffset(.zero, animated: true)
            prefSearchBar.becomeFirstResponder()
        }
    }

    private func prefFocusableIndexPaths() -> [IndexPath] {
        var paths: [IndexPath] = []
        for section in 0..<numberOfSections(in: tableView) {
            for row in 0..<tableView(tableView, numberOfRowsInSection: section) {
                paths.append(IndexPath(row: row, section: section))
            }
        }
        return paths
    }

    @objc public func prefMoveFocusBy(_ delta: Int) {
        let paths = prefFocusableIndexPaths()
        if paths.isEmpty { return }
        var index = 0
        if let focused = prefFocusedIndexPath, let found = paths.firstIndex(of: focused) {
            index = max(0, min(paths.count - 1, found + delta))
        }
        let old = prefFocusedIndexPath
        prefFocusedIndexPath = paths[index]
        var reload = [prefFocusedIndexPath!]
        if let old, old != prefFocusedIndexPath {
            reload.append(old)
        }
        tableView.reloadRows(at: reload, with: .none)
        tableView.scrollToRow(at: prefFocusedIndexPath!, at: .middle, animated: true)
    }

    @objc public func prefActivateFocused() {
        guard let path = prefFocusedIndexPath else { prefMoveFocusBy(0); return }
        let item = prefItemAtDisplayIndexPath(path)
        // Switch rows toggle on A/Return too, like tvOS selection does.
        if path.row > 0, isType(item, "typeSwitch") {
            if let cell = tableView.cellForRow(at: path),
               let toggle = cell.accessoryView as? UISwitch, toggle.isEnabled {
                toggle.isOn = !toggle.isOn
                toggle.sendActions(for: .valueChanged)
                return
            }
        }
        tableView(tableView, didSelectRowAt: path)
    }

    open override var canBecomeFirstResponder: Bool { return true }

    // Arrows/Return move and activate the focused row, Cmd+F focuses
    // search, Esc leaves search/editing then goes back. Text fields keep
    // their keys: wantsPriorityOverSystemBehavior stays NO, and the
    // handlers no-op while the search bar or a text field is editing
    // (except Esc, which resigns it).
    open override var keyCommands: [UIKeyCommand]? {
        var commands: [UIKeyCommand] = []
        let inputs = [UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow,
                      "\r", UIKeyCommand.inputEscape]
        let actions: [Selector] = [#selector(prefKeyUp), #selector(prefKeyDown),
                                   #selector(prefActivateFocusedKey), #selector(prefKeyBack)]
        let titles = ["shortcut.move", "shortcut.move",
                      "shortcut.activate", "shortcut.back"]
        for i in 0..<inputs.count {
            let cmd = UIKeyCommand(input: inputs[i], modifierFlags: [], action: actions[i])
            cmd.discoverabilityTitle = localize(titles[i], nil)
            commands.append(cmd)
        }
        if prefSearchEnabled {
            let search = UIKeyCommand(input: "f", modifierFlags: .command, action: #selector(focusPrefSearchBar))
            search.discoverabilityTitle = localize("shortcut.search", nil)
            commands.append(search)
        }
        return commands
    }

    private func prefIsEditingText() -> Bool {
        if prefSearchBar?.isFirstResponder == true { return true }
        for cell in tableView.visibleCells {
            if let textField = cell.accessoryView as? UITextField, textField.isFirstResponder {
                return true
            }
        }
        return false
    }

    @objc private func prefKeyUp() { if !prefIsEditingText() { prefMoveFocusBy(-1) } }
    @objc private func prefKeyDown() { if !prefIsEditingText() { prefMoveFocusBy(1) } }
    @objc private func prefActivateFocusedKey() { if !prefIsEditingText() { prefActivateFocused() } }

    @objc private func prefKeyBack() {
        if prefIsEditingText() { view.endEditing(true); return }
        if presentedViewController != nil, navigationController?.viewControllers.first === self {
            dismiss(animated: true, completion: nil)
        } else if (navigationController?.viewControllers.count ?? 0) > 1 {
            navigationController?.popViewController(animated: true)
        }
    }

    // MARK: - UITextField

    public func textFieldDidEndEditing(_ sender: UITextField) {
        checkWarn(sender)
        let section = objc_getAssociatedObject(sender, PLPrefSectionAssociatedKey) as? String
        let key = objc_getAssociatedObject(sender, PLPrefKeyAssociatedKey) as? String

        setPreference(section, key, sender.text)
    }

    // MARK: - Row spec helpers

    // Row "type" identity is block identity, exactly as the Objective-C
    // pointer comparison (item[@"type"] == self.typeChildPane) was. The
    // type* blocks are created once in initViewCreation and stored, so
    // the same block object goes into every spec dictionary, whether the
    // dictionary was built in Swift or in an Objective-C subclass.
    private func isType(_ item: NSDictionary, _ typeName: String) -> Bool {
        // Compared through KVC, which hands back the stored block object
        // itself, rather than a Swift closure round-trip of the property.
        guard let raw = item["type"] else { return false }
        return (raw as AnyObject) === (value(forKey: typeName) as AnyObject?)
    }

    // Blocks come out of NSDictionary specs built in either language.
    // Casting the stored block object back to its @convention(block)
    // type is a pointer cast; a plain Swift closure must never be put
    // in a spec (it would be boxed, not a block).
    private func createView(in item: NSDictionary) -> CreateView? {
        return item["type"].map { unsafeBitCast($0 as AnyObject, to: CreateView.self) }
    }

    private func enableCondition(in item: NSDictionary) -> PrefEnableCondition? {
        return item["enableCondition"].map { unsafeBitCast($0 as AnyObject, to: PrefEnableCondition.self) }
    }

    private func warnCondition(in item: NSDictionary) -> PrefWarnCondition? {
        return item["warnCondition"].map { unsafeBitCast($0 as AnyObject, to: PrefWarnCondition.self) }
    }

    private func action(in item: NSDictionary) -> PrefAction? {
        return item["action"].map { unsafeBitCast($0 as AnyObject, to: PrefAction.self) }
    }

    private func boolAction(in item: NSDictionary) -> PrefBoolAction? {
        return item["action"].map { unsafeBitCast($0 as AnyObject, to: PrefBoolAction.self) }
    }

    private func stringAction(in item: NSDictionary) -> PrefStringAction? {
        return item["action"].map { unsafeBitCast($0 as AnyObject, to: PrefStringAction.self) }
    }

    // -[id boolValue] / -[id intValue] as the Objective-C code sent them:
    // NSNumber and NSString both answer, nil is NO/0.
    private static func boolValue(of value: Any?) -> Bool {
        if let number = value as? NSNumber { return number.boolValue }
        if let string = value as? String { return (string as NSString).boolValue }
        return false
    }

    private static func intValue(of value: Any?) -> Int {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return (string as NSString).integerValue }
        return 0
    }
}
