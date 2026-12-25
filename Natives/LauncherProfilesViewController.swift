// Swift port of LauncherProfilesViewController.m/.h (UIKit, no redesign):
// same sections, order, strings, constants and behaviour, including the
// Import modpack document picker and the Recently Played Play/Selected
// capsule. Core APIs are called as-is through the bridging header
// (PLProfiles, PLBackupManager, LauncherMenuViewController,
// LauncherPrefGameDirViewController, LauncherProfileEditorViewController,
// installer/FabricInstallViewController, installer/ForgeInstallViewController,
// installer/ModpackInstallViewController, LauncherPreferences.h,
// UIKit+hook.h, utils.h).

import UIKit
import UniformTypeIdentifiers

private enum LauncherProfilesTableSection: Int {
    case kRecentlyPlayed
    case kInstances
    case kProfiles
}

@objc(LauncherProfilesViewController)
final class LauncherProfilesViewController: UITableViewController,
    UITableViewDragDelegate, UITableViewDropDelegate,
    UISearchBarDelegate, UIDocumentPickerDelegate {

    private var createButtonItem: UIBarButtonItem!
    private var searchBar: UISearchBar!
    private var searchText: String?
    // Profile folder size strings keyed by folder path, filled in off the main
    // thread so a huge instance folder never stalls scrolling.
    private var sizeCache: [String: String] = [:]
    private var sizeComputing: Set<String> = []

    // The original -init: [super init] (nibName/bundle nil), then the title.
    init() {
        super.init(nibName: nil, bundle: nil)
        title = localize("Profiles", nil)
    }

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }

    override init(style: UITableView.Style) {
        super.init(style: style)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    // Called dynamically from LauncherMenuViewController ([vc imageName]).
    @objc func imageName() -> String {
        return "person.crop.rectangle.stack"
    }

    // The sidebarViewController macro from LauncherMenuViewController.h:
    // ((LauncherMenuViewController *)sidebarNavController.viewControllers[0])
    private var sidebarViewController: LauncherMenuViewController {
        let sidebarNavController =
            splitViewController!.viewControllers[0] as! UINavigationController
        return sidebarNavController.viewControllers[0] as! LauncherMenuViewController
    }

    // reloadProfileList is implemented by LauncherNavigationController but is
    // not declared in its header, so it is reached the same way as before.
    private func performReloadProfileList() {
        navigationController?.perform(Selector(("reloadProfileList")))
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        let createMenu = UIMenu(
            title: localize("profile.title.create", nil), image: nil, identifier: nil,
            options: .displayInline,
            children: [
                UIAction(
                    title: "Vanilla", image: nil,
                    identifier: UIAction.Identifier("vanilla")) { _ in
                        self.actionEditProfile(NSDictionary(dictionary: [
                            "name": "",
                            "lastVersionId": "latest-release",
                        ]))
                    },
                UIAction(
                    title: "Fabric/Quilt", image: nil,
                    identifier: UIAction.Identifier("fabric_or_quilt")) { _ in
                        self.actionCreateFabricProfile()
                    },
                UIAction(
                    title: "Forge", image: nil,
                    identifier: UIAction.Identifier("forge")) { _ in
                        self.actionCreateForgeProfile()
                    },
                UIAction(
                    title: "Modpack", image: nil,
                    identifier: UIAction.Identifier("modpack")) { _ in
                        self.actionCreateModpackProfile()
                    },
                UIAction(
                    title: "Import modpack",
                    image: UIImage(systemName: "square.and.arrow.down.on.square"),
                    identifier: UIAction.Identifier("import_modpack")) { _ in
                        self.actionImportModpack()
                    },
                UIAction(
                    title: localize("backup.profile.import_action", nil),
                    image: UIImage(systemName: "square.and.arrow.down"),
                    identifier: UIAction.Identifier("import_shared_profile")) { _ in
                        PLBackupManager.import(from: self) {
                            PLProfiles.updateCurrent()
                            self.tableView.reloadData()
                            self.performReloadProfileList()
                        }
                    },
            ])
        // init(barButtonSystemItem:menu:) needs iOS 16; the deployment
        // target is iOS 14, where systemItem/primaryAction/menu is the
        // available form of the same add button with the same menu.
        createButtonItem = UIBarButtonItem(systemItem: .add,
                                           primaryAction: nil,
                                           menu: createMenu)
        // The original checks @available(iOS 19.0, *); sharesBackground is an
        // iOS 26 SDK property and Swift availability checking requires 26.0.
        // There are no iOS 19-25 releases, so the runtime behaviour is the same.
        if #available(iOS 26.0, *) {
            createButtonItem.sharesBackground = false
        }

        tableView = UITableView(frame: .zero, style: .insetGrouped)
        // Profile rows carry a title plus up to two detail lines; give
        // them room so the text stays inside the row instead of spilling
        // over the rows below (explicit heights in heightForRow below).
        tableView.estimatedRowHeight = 84
        tableView.keyboardDismissMode = .interactive
        // Long-press a profile to drag it into a new position.
        tableView.dragInteractionEnabled = true
        tableView.dragDelegate = self
        tableView.dropDelegate = self

        sizeCache = [:]
        sizeComputing = []

        // Search filters profiles by name or version. While searching, the
        // Recently Played and instance sections hide and drag-reorder is off,
        // because row positions no longer match the saved order.
        searchBar = UISearchBar(frame: CGRect(x: 0, y: 0, width: 0, height: 52))
        searchBar.delegate = self
        searchBar.placeholder = localize("Search profiles", nil)
        searchBar.searchBarStyle = .minimal
        searchBar.autocapitalizationType = .none
        searchBar.autocorrectionType = .no
        tableView.tableHeaderView = searchBar

        // The selected icon pulse must not keep running in the background.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(stopSelectedIconAnimations),
            name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(refreshVisibleCells),
            name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private var isSearching: Bool {
        return (searchText?.count ?? 0) > 0
    }

    // Profile names in display order: favorites pinned first (PLProfiles),
    // filtered by the search text when there is one.
    private var displayedProfileNames: [String] {
        let names = PLProfiles.current.orderedProfileNames
        if !isSearching {
            return names
        }
        var filtered: [String] = []
        for name in names {
            let profile = PLProfiles.current.profiles.object(forKey: name) as? NSDictionary
            let version = profile?.object(forKey: "lastVersionId") as? String ?? ""
            if name.localizedCaseInsensitiveContains(searchText!)
                || version.localizedCaseInsensitiveContains(searchText!) {
                filtered.append(name)
            }
        }
        return filtered
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        self.searchText = searchText.trimmingCharacters(in: .whitespaces)
        self.searchBar.showsCancelButton = isSearching
        tableView.reloadData()
    }

    func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
        searchBar.text = ""
        self.searchBar(searchBar, textDidChange: "")
        searchBar.resignFirstResponder()
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        // Put navigation buttons back in place, keeping the update status
        // icon the menu installed instead of overwriting it.
        navigationItem.rightBarButtonItems = [
            sidebarViewController.drawAccountButton(),
            createButtonItem!,
            editButtonItem,
            sidebarViewController.drawUpdateButton(),
        ]

        // Pickup changes made in the profile editor and switching instance
        PLProfiles.updateCurrent()
        // Folder sizes may have changed while we were away (a game session,
        // a cache cleanup in the editor); recompute lazily per row.
        sizeCache.removeAll()
        tableView.reloadData()
        performReloadProfileList()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopSelectedIconAnimations()
    }

    @objc private func actionTogglePrefIsolation(_ sender: UISwitch) {
        if !sender.isOn {
            setPrefBool("internal.isolated", false)
        }
        toggleIsolatedPref(sender.isOn)
    }

    private func actionCreateFabricProfile() {
        let vc = FabricInstallViewController()
        presentNavigatedViewController(vc)
    }

    private func actionCreateForgeProfile() {
        let vc = ForgeInstallViewController()
        presentNavigatedViewController(vc)
    }

    private func actionCreateModpackProfile() {
        let vc = ModpackInstallViewController()
        presentNavigatedViewController(vc)
    }

    private func actionImportModpack() {
        // .mrpack has no registered UTI, so accept data and let the
        // installer tell Modrinth and CurseForge packs apart by the
        // manifest inside the zip.
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [UTType.data], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true, completion: nil)
    }

    func documentPicker(
        _ controller: UIDocumentPickerViewController,
        didPickDocumentsAt urls: [URL]
    ) {
        guard let url = urls.first else { return }
        // Same entry point as an online modpack install: the navigation
        // controller queues it as a modpack download job with progress,
        // cancel and retry, and creates the profile from the pack index.
        NotificationCenter.default.post(
            name: Notification.Name("InstallLocalModpack"),
            object: nil,
            userInfo: [
                "path": url.path,
                "title": (url.lastPathComponent as NSString).deletingPathExtension,
            ])
    }

    private func actionEditProfile(_ profile: NSDictionary?) {
        let vc = LauncherProfileEditorViewController()
        vc.profile = profile?.mutableCopy() as? NSMutableDictionary
        presentNavigatedViewController(vc)
    }

    private func presentNavigatedViewController(_ vc: UIViewController) {
        let nav = UINavigationController(rootViewController: vc)
        //nav.navigationBar.prefersLargeTitles = true
        present(nav, animated: true, completion: nil)
    }

    // MARK: Table view

    override func numberOfSections(in tableView: UITableView) -> Int {
        return 3
    }

    override func tableView(
        _ tableView: UITableView, titleForHeaderInSection section: Int
    ) -> String? {
        switch LauncherProfilesTableSection(rawValue: section) {
        case .kRecentlyPlayed:
            return (!isSearching && PLProfiles.current.recentlyPlayedProfileName != nil)
                ? localize("Recently Played", nil) : nil
        case .kInstances:
            return isSearching ? nil : localize("profile.section.instance", nil)
        case .kProfiles:
            return localize("profile.section.profiles", nil)
        case nil:
            return nil
        }
    }

    override func tableView(
        _ tableView: UITableView, numberOfRowsInSection section: Int
    ) -> Int {
        switch LauncherProfilesTableSection(rawValue: section) {
        case .kRecentlyPlayed:
            return (!isSearching && PLProfiles.current.recentlyPlayedProfileName != nil)
                ? 1 : 0
        case .kInstances:
            return isSearching ? 0 : 2
        case .kProfiles:
            return displayedProfileNames.count
        case nil:
            return 0
        }
    }

    private func setupInstanceCell(_ cell: UITableViewCell, atRow row: Int) {
        cell.isUserInteractionEnabled = getenv("DEMO_LOCK") == nil
        if row == 0 {
            cell.imageView?.image = UIImage(systemName: "folder")
            cell.textLabel?.text = localize("preference.title.game_directory", nil)
            cell.detailTextLabel?.text = getenv("DEMO_LOCK") != nil
                ? ".demo" : getPrefObject("general.game_directory") as? String
        } else {
            let imageName: String
            if #available(iOS 15.0, *) {
                imageName = "folder.badge.gearshape"
            } else {
                imageName = "folder.badge.gear"
            }
            cell.imageView?.image = UIImage(systemName: imageName)
            cell.textLabel?.text = localize("profile.title.separate_preference", nil)
            cell.detailTextLabel?.text = localize("profile.detail.separate_preference", nil)
            let view = UISwitch()
            view.setOn(getPrefBool("internal.isolated"), animated: false)
            view.addTarget(
                self, action: #selector(actionTogglePrefIsolation(_:)),
                for: .valueChanged)
            cell.accessoryView = view
        }
    }

    private func sizeString(forProfile profile: NSDictionary?) -> String? {
        let gameDir = PLProfiles.gameDirectory(forProfile: profile)
        if let cached = sizeCache[gameDir] {
            return cached
        }
        if !sizeComputing.contains(gameDir) {
            sizeComputing.insert(gameDir)
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let size = PLProfiles.sizeOfDirectory(atPath: gameDir)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.sizeCache[gameDir] = PLProfiles.formattedSize(size)
                    self.sizeComputing.remove(gameDir)
                    if self.view.window != nil {
                        self.tableView.reloadData()
                    }
                }
            }
        }
        return nil
    }

    // Subtle pulse on the selected profile's icon only. One small layer
    // animation, removed when the cell leaves the screen, the screen
    // disappears or the app resigns active; skipped entirely in Low Power
    // Mode, with Reduce Motion, or when a battery saver setting is on.
    private var selectedIconAnimationAllowed: Bool {
        if ProcessInfo.processInfo.isLowPowerModeEnabled
            || UIAccessibility.isReduceMotionEnabled {
            return false
        }
        // Battery saver lives in another settings group; read the likely keys
        // defensively -- an unknown key simply reads as off.
        return !getPrefBool("general.battery_saver")
            && !getPrefBool("general.batterySaver")
            && !getPrefBool("video.battery_saver")
    }

    private func applySelectedGlow(to cell: UITableViewCell, selected: Bool) {
        guard let layer = cell.imageView?.layer else { return }
        layer.removeAnimation(forKey: "amethystSelectedPulse")
        if !selected {
            layer.borderWidth = 0
            layer.borderColor = nil
            layer.transform = CATransform3DIdentity
            return
        }
        let accent = UIColor(red: 0.61, green: 0.43, blue: 0.84, alpha: 1.0)
        layer.borderWidth = 2.0
        layer.borderColor = accent.withAlphaComponent(0.55).cgColor
        if !selectedIconAnimationAllowed {
            return
        }
        let pulse = CABasicAnimation(keyPath: "transform.scale")
        pulse.fromValue = NSNumber(value: 1.0)
        pulse.toValue = NSNumber(value: 1.06)
        pulse.duration = 1.4
        pulse.autoreverses = true
        pulse.repeatCount = Float.greatestFiniteMagnitude
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(pulse, forKey: "amethystSelectedPulse")
        let border = CABasicAnimation(keyPath: "borderColor")
        border.fromValue = accent.withAlphaComponent(0.35).cgColor
        border.toValue = accent.withAlphaComponent(0.95).cgColor
        border.duration = 1.4
        border.autoreverses = true
        border.repeatCount = Float.greatestFiniteMagnitude
        border.timingFunction = pulse.timingFunction
        layer.add(border, forKey: "amethystSelectedBorder")
    }

    @objc private func stopSelectedIconAnimations() {
        for cell in tableView.visibleCells {
            cell.imageView?.layer.removeAnimation(forKey: "amethystSelectedPulse")
            cell.imageView?.layer.removeAnimation(forKey: "amethystSelectedBorder")
            cell.imageView?.layer.transform = CATransform3DIdentity
        }
    }

    @objc private func refreshVisibleCells() {
        if view.window != nil {
            tableView.reloadData()
        }
    }

    override func tableView(
        _ tableView: UITableView, didEndDisplaying cell: UITableViewCell,
        forRowAt indexPath: IndexPath
    ) {
        cell.imageView?.layer.removeAnimation(forKey: "amethystSelectedPulse")
        cell.imageView?.layer.removeAnimation(forKey: "amethystSelectedBorder")
        cell.imageView?.layer.transform = CATransform3DIdentity
    }

    @objc private func actionToggleFavorite(_ sender: UIButton) {
        guard let name = sender.accessibilityIdentifier,
            let profile = PLProfiles.current.profiles.object(forKey: name)
                as? NSDictionary
        else { return }
        PLProfiles.current.setFavorite(
            !PLProfiles.isFavorite(forProfile: profile),
            forProfileName: name)
        performReloadProfileList()
        tableView.reloadData()
    }

    // Star toggle (+ last world thumbnail when the world has an icon.png, and
    // the disclosure chevron the accessory view replaces).
    private func accessoryView(
        forProfileNamed name: String, profile: NSDictionary?
    ) -> UIView {
        let world = PLProfiles.lastWorldInfo(forProfile: profile)
        let worldIcon = world?["iconPath"].flatMap { UIImage(contentsOfFile: $0) }
        let width: CGFloat = (worldIcon != nil ? 34 : 0) + 36 + 16
        let container = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 40))
        var x: CGFloat = 0
        if let worldIcon {
            let thumb = UIImageView(frame: CGRect(x: x, y: 6, width: 28, height: 28))
            thumb.image = worldIcon
            thumb.contentMode = .scaleAspectFill
            thumb.clipsToBounds = true
            thumb.layer.cornerRadius = 6
            thumb.layer.magnificationFilter = .nearest
            container.addSubview(thumb)
            x += 34
        }
        let favorite = PLProfiles.isFavorite(forProfile: profile)
        let star = UIButton(type: .system)
        star.frame = CGRect(x: x, y: 2, width: 36, height: 36)
        star.setImage(
            UIImage(systemName: favorite ? "star.fill" : "star"),
            for: .normal)
        star.tintColor = favorite ? .systemYellow : .tertiaryLabel
        star.accessibilityIdentifier = name
        star.accessibilityLabel = favorite
            ? localize("Remove from favorites", nil)
            : localize("Add to favorites", nil)
        star.addTarget(
            self, action: #selector(actionToggleFavorite(_:)),
            for: .touchUpInside)
        container.addSubview(star)
        x += 36
        let chevron = UIImageView(frame: CGRect(x: x, y: 12, width: 16, height: 16))
        chevron.image = UIImage(systemName: "chevron.right")
        chevron.tintColor = .tertiaryLabel
        chevron.contentMode = .scaleAspectFit
        container.addSubview(chevron)
        return container
    }

    private func detailText(forProfile profile: NSDictionary?, includeSize: Bool) -> String {
        var firstLine: [String] = []
        if let version = profile?.object(forKey: "lastVersionId") as? String,
            !version.isEmpty {
            firstLine.append(version)
        }
        if let playtime = PLProfiles.formattedPlaytime(forProfile: profile) {
            firstLine.append("⏱ \(playtime)")
        }
        if let lastPlayed = PLProfiles.formattedLastPlayed(forProfile: profile) {
            firstLine.append(lastPlayed)
        }
        var secondLine: [String] = []
        let world = PLProfiles.lastWorldInfo(forProfile: profile)
        if let worldName = world?["name"] {
            secondLine.append("🌍 \(worldName)")
        }
        if includeSize {
            if let size = sizeString(forProfile: profile) {
                secondLine.append(size)
            }
        }
        var lines: [String] = []
        if !firstLine.isEmpty { lines.append(firstLine.joined(separator: "  ·  ")) }
        if !secondLine.isEmpty { lines.append(secondLine.joined(separator: "  ·  ")) }
        return lines.joined(separator: "\n")
    }

    private func setupProfileCell(_ cell: UITableViewCell, atRow row: Int) {
        let name = displayedProfileNames[row]
        let profile = PLProfiles.current.profiles.object(forKey: name)
            as? NSMutableDictionary

        cell.textLabel?.text = profile?.object(forKey: "name") as? String ?? name
        cell.detailTextLabel?.text = detailText(forProfile: profile, includeSize: true)
        cell.imageView?.layer.magnificationFilter = .nearest

        PLProfiles.loadIcon(
            forProfile: profile, into: cell.imageView,
            size: CGSize(width: 40, height: 40))
        applySelectedGlow(
            to: cell,
            selected: name == PLProfiles.current.selectedProfileName)
        cell.accessoryView = accessoryView(forProfileNamed: name, profile: profile)
        cell.accessoryType = .none
    }

    private func setupRecentlyPlayedCell(_ cell: UITableViewCell) {
        let name = PLProfiles.current.recentlyPlayedProfileName
        let profile = name.flatMap {
            PLProfiles.current.profiles.object(forKey: $0) as? NSMutableDictionary
        }
        cell.textLabel?.text = profile?.object(forKey: "name") as? String ?? name
        cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .headline)
        cell.detailTextLabel?.text = detailText(forProfile: profile, includeSize: false)
        cell.imageView?.layer.magnificationFilter = .nearest

        // Last world's own icon when it has one, the profile icon otherwise --
        // never a broken image.
        let world = PLProfiles.lastWorldInfo(forProfile: profile)
        let worldIcon = world?["iconPath"].flatMap { UIImage(contentsOfFile: $0) }
        if let worldIcon {
            // AFNetworking category (UIKit+AFNetworking.h, not in the source
            // tree); reached by selector so no header is assumed here.
            cell.imageView?.perform(Selector(("cancelImageDownloadTask")))
            cell.imageView?.image = worldIcon
            cell.imageView?.contentMode = .scaleAspectFill
            cell.imageView?.clipsToBounds = true
            cell.imageView?.layer.cornerRadius = 9
        } else {
            PLProfiles.loadIcon(
                forProfile: profile, into: cell.imageView,
                size: CGSize(width: 56, height: 56))
        }
        applySelectedGlow(
            to: cell,
            selected: name != nil && name == PLProfiles.current.selectedProfileName)

        let isSelected = name != nil && name == PLProfiles.current.selectedProfileName
        let selectButton = UIButton(type: .system)
        let selectTitle = isSelected ? localize("Selected", nil) : localize("Select", nil)
        let selectImage = UIImage(systemName: isSelected ? "checkmark" : "play.fill")
        var needsLegacyCapsuleRadius = false
        if #available(iOS 15.0, *) {
            var config = UIButton.Configuration.filled()
            config.title = selectTitle
            config.image = selectImage
            config.imagePadding = 6
            config.cornerStyle = .capsule
            selectButton.configuration = config
        } else {
            // iOS 14 fallback for the filled capsule above: tint-filled
            // background, white title/image, 6pt image padding and the
            // filled configuration's default 8/16 content insets, with
            // the capsule radius applied after sizeToFit below.
            let filledColor = selectButton.tintColor ?? .systemBlue
            selectButton.setTitle(selectTitle, for: .normal)
            selectButton.setTitle(selectTitle, for: .disabled)
            selectButton.setImage(selectImage, for: .normal)
            selectButton.setImage(selectImage, for: .disabled)
            selectButton.setTitleColor(.white, for: .normal)
            selectButton.setTitleColor(UIColor.white.withAlphaComponent(0.6),
                                       for: .disabled)
            selectButton.tintColor = .white
            // The filled configuration dims its background when disabled.
            selectButton.backgroundColor = isSelected
                ? filledColor.withAlphaComponent(0.5) : filledColor
            selectButton.titleLabel?.font = UIFont.preferredFont(forTextStyle: .body)
            selectButton.titleLabel?.adjustsFontForContentSizeCategory = true
            // titleEdgeInsets only offsets the title, so the extra 6pt of
            // image padding is added to the trailing content inset.
            let isRTL = selectButton.effectiveUserInterfaceLayoutDirection
                == .rightToLeft
            selectButton.contentEdgeInsets = UIEdgeInsets(
                top: 8, left: isRTL ? 22 : 16, bottom: 8, right: isRTL ? 16 : 22)
            selectButton.titleEdgeInsets = UIEdgeInsets(
                top: 0, left: isRTL ? -6 : 6, bottom: 0, right: 0)
            needsLegacyCapsuleRadius = true
        }
        selectButton.isEnabled = !isSelected
        selectButton.sizeToFit()
        if needsLegacyCapsuleRadius {
            selectButton.layer.cornerRadius = selectButton.bounds.height / 2
            selectButton.clipsToBounds = true
        }
        selectButton.addTarget(
            self, action: #selector(actionSelectRecentlyPlayed(_:)),
            for: .touchUpInside)
        cell.accessoryView = selectButton
        cell.accessoryType = .none
    }

    @objc private func actionSelectRecentlyPlayed(_ sender: UIButton?) {
        guard let name = PLProfiles.current.recentlyPlayedProfileName else { return }
        PLProfiles.current.selectedProfileName = name
        performReloadProfileList()
        tableView.reloadData()
    }

    override func tableView(
        _ tableView: UITableView, cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let cellID = indexPath.section == LauncherProfilesTableSection.kInstances.rawValue
            ? "InstanceCell"
            : indexPath.section == LauncherProfilesTableSection.kRecentlyPlayed.rawValue
                ? "RecentlyPlayedCell" : "ProfileCell"
        var cell = tableView.dequeueReusableCell(withIdentifier: cellID)
        if cell == nil {
            cell = UITableViewCell(style: .subtitle, reuseIdentifier: cellID)
            cell!.accessoryType = .disclosureIndicator
            cell!.textLabel?.numberOfLines = 1
            cell!.textLabel?.lineBreakMode = .byTruncatingTail
            cell!.detailTextLabel?.numberOfLines = 0
            cell!.detailTextLabel?.lineBreakMode = .byWordWrapping
            if indexPath.section == LauncherProfilesTableSection.kProfiles.rawValue {
                cell!.imageView?.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
                cell!.imageView?.isSizeFixed = true
            } else if indexPath.section
                == LauncherProfilesTableSection.kRecentlyPlayed.rawValue {
                cell!.imageView?.frame = CGRect(x: 0, y: 0, width: 56, height: 56)
                cell!.imageView?.isSizeFixed = true
            }
        } else {
            cell!.imageView?.image = nil
            cell!.isUserInteractionEnabled = true
            cell!.accessoryView = nil
            cell!.accessoryType = .disclosureIndicator
            cell!.textLabel?.font = UIFont.preferredFont(forTextStyle: .body)
            applySelectedGlow(to: cell!, selected: false)
        }

        if indexPath.section == LauncherProfilesTableSection.kInstances.rawValue {
            setupInstanceCell(cell!, atRow: indexPath.row)
        } else if indexPath.section
            == LauncherProfilesTableSection.kRecentlyPlayed.rawValue {
            setupRecentlyPlayedCell(cell!)
        } else {
            setupProfileCell(cell!, atRow: indexPath.row)
        }

        cell!.textLabel?.isEnabled = cell!.isUserInteractionEnabled
        cell!.detailTextLabel?.isEnabled = cell!.isUserInteractionEnabled
        return cell!
    }

    // Row heights are measured from the actual title and detail text at
    // the width the labels really get (icon and accessory taken out).
    // Fixed heights clipped long profile names and the isolate-settings
    // explanation: the text wrapped past the row and overlapped the rows
    // around it, e.g. "Game directory" over "Isolate settings".
    private func rowHeight(
        forTitle title: String?, detail: String?,
        titleFont: UIFont, availableWidth: CGFloat,
        minimum: CGFloat
    ) -> CGFloat {
        let width = max(availableWidth, 120)
        var height: CGFloat = 24  // top and bottom padding inside the row
        if let title, !title.isEmpty {
            height += ceil(
                (title as NSString).boundingRect(
                    with: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude),
                    options: .usesLineFragmentOrigin,
                    attributes: [.font: titleFont], context: nil
                ).size.height)
        }
        if let detail, !detail.isEmpty {
            let detailFont = UIFont.preferredFont(forTextStyle: .subheadline)
            height += 2 + ceil(
                (detail as NSString).boundingRect(
                    with: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude),
                    options: .usesLineFragmentOrigin,
                    attributes: [.font: detailFont], context: nil
                ).size.height)
        }
        return max(minimum, ceil(height))
    }

    override func tableView(
        _ tableView: UITableView, heightForRowAt indexPath: IndexPath
    ) -> CGFloat {
        let tableWidth = tableView.bounds.size.width > 0
            ? tableView.bounds.size.width : view.bounds.size.width
        let bodyFont = UIFont.preferredFont(forTextStyle: .body)
        if indexPath.section == LauncherProfilesTableSection.kRecentlyPlayed.rawValue {
            let name = PLProfiles.current.recentlyPlayedProfileName
            let profile = name.flatMap {
                PLProfiles.current.profiles.object(forKey: $0) as? NSDictionary
            }
            return rowHeight(
                forTitle: profile?.object(forKey: "name") as? String ?? name,
                detail: detailText(forProfile: profile, includeSize: false),
                titleFont: UIFont.preferredFont(forTextStyle: .headline),
                // inset-grouped margins, 56pt icon, Selected button
                availableWidth: tableWidth - 32 - 68 - 124, minimum: 80)
        }
        if indexPath.section == LauncherProfilesTableSection.kInstances.rawValue {
            if indexPath.row == 0 {
                return rowHeight(
                    forTitle: localize("preference.title.game_directory", nil),
                    detail: getenv("DEMO_LOCK") != nil
                        ? ".demo" : getPrefObject("general.game_directory") as? String,
                    titleFont: bodyFont,
                    // margins, folder icon, disclosure chevron
                    availableWidth: tableWidth - 32 - 40 - 28, minimum: 60)
            }
            return rowHeight(
                forTitle: localize("profile.title.separate_preference", nil),
                detail: localize("profile.detail.separate_preference", nil),
                titleFont: bodyFont,
                // margins, folder icon, switch
                availableWidth: tableWidth - 32 - 40 - 64, minimum: 92)
        }
        let name = displayedProfileNames[indexPath.row]
        let profile = PLProfiles.current.profiles.object(forKey: name) as? NSDictionary
        return rowHeight(
            forTitle: profile?.object(forKey: "name") as? String ?? name,
            detail: detailText(forProfile: profile, includeSize: true),
            titleFont: bodyFont,
            // margins, 40pt icon, star/world/chevron accessory
            availableWidth: tableWidth - 32 - 52 - 92, minimum: 68)
    }

    override func tableView(
        _ tableView: UITableView, didSelectRowAt indexPath: IndexPath
    ) {
        tableView.deselectRow(at: indexPath, animated: false)

        if indexPath.section == LauncherProfilesTableSection.kInstances.rawValue {
            if indexPath.row == 0 {
                navigationController?.pushViewController(
                    LauncherPrefGameDirViewController(), animated: true)
            }
            return
        }
        if indexPath.section == LauncherProfilesTableSection.kRecentlyPlayed.rawValue {
            // Tapping the recent card selects it, same as its button.
            actionSelectRecentlyPlayed(nil)
            return
        }

        actionEditProfile(
            PLProfiles.current.profiles.object(
                forKey: displayedProfileNames[indexPath.row]) as? NSDictionary)
    }

    // MARK: Delete, favorite and cache cleanup

    // Confirmation cards are anchored to the centre of this screen and
    // presented on the next runloop turn. Anchoring to the swipe action's
    // source view put the card off the right edge of the screen: that
    // view slides away as the swipe closes, taking the anchor with it,
    // so "Are you sure?" ended up behind/beside the Profiles screen.
    private func presentConfirmation(_ alert: UIAlertController) {
        alert.popoverPresentationController?.sourceView = view
        let bounds = view.bounds
        alert.popoverPresentationController?.sourceRect =
            CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
        alert.popoverPresentationController?.permittedArrowDirections = []
        DispatchQueue.main.async { [weak self] in
            self?.present(alert, animated: true, completion: nil)
        }
    }

    private func confirmDeleteProfileNamed(_ name: String, sourceView: UIView?) {
        let title = localize("preference.title.confirm", nil)
        // reusing the delete runtime message
        let message = String(
            format: localize("preference.title.confirm.delete_runtime", nil), name)
        let confirmAlert = UIAlertController(
            title: title, message: message, preferredStyle: .actionSheet)
        let ok = UIAlertAction(
            title: localize("OK", nil), style: .destructive
        ) { [weak self] _ in
            PLProfiles.current.profiles.removeObject(forKey: name)
            if PLProfiles.current.selectedProfileName == name {
                // The one being deleted is the selected one, switch to the first one now
                PLProfiles.current.selectedProfileName =
                    PLProfiles.current.orderedProfileNames.first
                self?.performReloadProfileList()
            } else {
                PLProfiles.current.save()
            }
            self?.tableView.reloadData()
        }
        let cancel = UIAlertAction(
            title: localize("Cancel", nil), style: .cancel, handler: nil)
        confirmAlert.addAction(cancel)
        confirmAlert.addAction(ok)
        presentConfirmation(confirmAlert)
    }

    // Only the whitelist of cache/temp folders inside the profile folder is
    // removed (see PLProfiles) -- worlds, mods and settings are never touched.
    private func confirmCleanCacheForProfileNamed(_ name: String, sourceView: UIView?) {
        guard let profile = PLProfiles.current.profiles.object(forKey: name)
            as? NSDictionary
        else { return }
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
                                self.sizeCache.removeValue(
                                    forKey: PLProfiles.gameDirectory(
                                        forProfile: profile))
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
                self.presentConfirmation(confirmAlert)
            }
        }
    }

    override func tableView(
        _ tableView: UITableView,
        commit editingStyle: UITableViewCell.EditingStyle,
        forRowAt indexPath: IndexPath
    ) {
        if editingStyle != .delete
            || indexPath.section != LauncherProfilesTableSection.kProfiles.rawValue {
            return
        }
        confirmDeleteProfileNamed(
            displayedProfileNames[indexPath.row],
            sourceView: tableView.cellForRow(at: indexPath))
    }

    override func tableView(
        _ tableView: UITableView,
        editingStyleForRowAt indexPath: IndexPath
    ) -> UITableViewCell.EditingStyle {
        if indexPath.section != LauncherProfilesTableSection.kProfiles.rawValue
            || PLProfiles.current.profiles.count == 1 {
            return .none
        }
        return .delete
    }

    override func tableView(
        _ tableView: UITableView,
        leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
        if indexPath.section != LauncherProfilesTableSection.kProfiles.rawValue {
            return nil
        }
        let name = displayedProfileNames[indexPath.row]
        let favorite = PLProfiles.isFavorite(
            forProfile: PLProfiles.current.profiles.object(forKey: name)
                as? NSDictionary)
        let star = UIContextualAction(
            style: .normal,
            title: favorite
                ? localize("Unfavorite", nil) : localize("Favorite", nil)
        ) { [weak self] _, _, completion in
            PLProfiles.current.setFavorite(!favorite, forProfileName: name)
            self?.performReloadProfileList()
            self?.tableView.reloadData()
            completion(true)
        }
        star.image = UIImage(systemName: favorite ? "star.slash" : "star.fill")
        star.backgroundColor = .systemYellow
        return UISwipeActionsConfiguration(actions: [star])
    }

    override func tableView(
        _ tableView: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
        if indexPath.section != LauncherProfilesTableSection.kProfiles.rawValue {
            return nil
        }
        let name = displayedProfileNames[indexPath.row]
        var actions: [UIContextualAction] = []
        if PLProfiles.current.profiles.count > 1 {
            let delete = UIContextualAction(
                style: .destructive,
                title: localize("Delete", nil)
            ) { [weak self] _, sourceView, completion in
                self?.confirmDeleteProfileNamed(name, sourceView: sourceView)
                completion(true)
            }
            delete.image = UIImage(systemName: "trash")
            actions.append(delete)
        }
        // Share this profile as one file (settings + mod list).
        let share = UIContextualAction(
            style: .normal,
            title: localize("backup.profile.share_action", nil)
        ) { [weak self] _, sourceView, completion in
            guard let self else { completion(true); return }
            PLBackupManager.shareProfile(
                named: name,
                from: self,
                sourceView: sourceView)
            completion(true)
        }
        share.image = UIImage(systemName: "square.and.arrow.up")
        share.backgroundColor = .systemBlue
        actions.append(share)
        let clean = UIContextualAction(
            style: .normal,
            title: localize("Clean cache", nil)
        ) { [weak self] _, sourceView, completion in
            self?.confirmCleanCacheForProfileNamed(name, sourceView: sourceView)
            completion(true)
        }
        clean.image = UIImage(systemName: "sparkles")
        clean.backgroundColor = .systemTeal
        actions.append(clean)
        return UISwipeActionsConfiguration(actions: actions)
    }

    // MARK: Reordering profiles

    override func tableView(
        _ tableView: UITableView, canMoveRowAt indexPath: IndexPath
    ) -> Bool {
        // No reordering while searching: filtered rows do not map to the
        // saved order. Clear the search to drag profiles again.
        return indexPath.section == LauncherProfilesTableSection.kProfiles.rawValue
            && !isSearching
    }

    override func tableView(
        _ tableView: UITableView,
        moveRowAt sourceIndexPath: IndexPath,
        to destinationIndexPath: IndexPath
    ) {
        var names = PLProfiles.current.orderedProfileNames
        let name = names[sourceIndexPath.row]
        names.remove(at: sourceIndexPath.row)
        names.insert(name, at: destinationIndexPath.row)
        // Selected profile is stored by name, so reordering never changes it.
        PLProfiles.current.setProfileOrder(names)
        performReloadProfileList()
    }

    override func tableView(
        _ tableView: UITableView,
        targetIndexPathForMoveFromRowAt sourceIndexPath: IndexPath,
        toProposedIndexPath proposedDestinationIndexPath: IndexPath
    ) -> IndexPath {
        let count = PLProfiles.current.profiles.count
        var row = proposedDestinationIndexPath.row
        if proposedDestinationIndexPath.section
            != LauncherProfilesTableSection.kProfiles.rawValue {
            // Keep profiles inside their own section.
            row = proposedDestinationIndexPath.section
                < LauncherProfilesTableSection.kProfiles.rawValue ? 0 : count - 1
        }
        // Favorites stay pinned on top, so a drag cannot cross the boundary
        // between favorites and the rest; reorder inside your own group.
        let names = PLProfiles.current.orderedProfileNames
        var favoriteCount = 0
        for name in names {
            if PLProfiles.isFavorite(
                forProfile: PLProfiles.current.profiles.object(forKey: name)
                    as? NSDictionary) {
                favoriteCount += 1
            }
        }
        if sourceIndexPath.row < favoriteCount {
            row = min(max(row, 0), favoriteCount - 1)
        } else {
            row = min(max(row, favoriteCount), count - 1)
        }
        return IndexPath(
            row: row, section: LauncherProfilesTableSection.kProfiles.rawValue)
    }

    func tableView(
        _ tableView: UITableView,
        itemsForBeginning session: UIDragSession,
        at indexPath: IndexPath
    ) -> [UIDragItem] {
        if indexPath.section != LauncherProfilesTableSection.kProfiles.rawValue
            || isSearching {
            return []
        }
        let name = PLProfiles.current.orderedProfileNames[indexPath.row]
        let item = UIDragItem(
            itemProvider: NSItemProvider(object: name as NSString))
        item.localObject = name
        return [item]
    }

    func tableView(
        _ tableView: UITableView, canHandle session: UIDropSession
    ) -> Bool {
        return session.localDragSession != nil
    }

    func tableView(
        _ tableView: UITableView,
        dropSessionDidUpdate session: UIDropSession,
        withDestinationIndexPath destinationIndexPath: IndexPath?
    ) -> UITableViewDropProposal {
        if destinationIndexPath?.section
            != LauncherProfilesTableSection.kProfiles.rawValue || isSearching {
            return UITableViewDropProposal(operation: .forbidden)
        }
        return UITableViewDropProposal(
            operation: .move, intent: .insertAtDestinationIndexPath)
    }

    func tableView(
        _ tableView: UITableView,
        performDropWith coordinator: UITableViewDropCoordinator
    ) {
        guard var destination = coordinator.destinationIndexPath,
            destination.section == LauncherProfilesTableSection.kProfiles.rawValue
        else { return }
        // Dropping below the last row reports row == count; clamp to the end.
        if destination.row >= PLProfiles.current.profiles.count {
            destination = IndexPath(
                row: PLProfiles.current.profiles.count - 1,
                section: LauncherProfilesTableSection.kProfiles.rawValue)
        }
        for dropItem in coordinator.items {
            guard let source = dropItem.sourceIndexPath else { continue }
            destination = self.tableView(
                tableView,
                targetIndexPathForMoveFromRowAt: source,
                toProposedIndexPath: destination)
            tableView.performBatchUpdates {
                self.tableView(tableView, moveRowAt: source, to: destination)
                tableView.moveRow(at: source, to: destination)
            }
            coordinator.drop(dropItem.dragItem, toRowAt: destination)
        }
    }
}
