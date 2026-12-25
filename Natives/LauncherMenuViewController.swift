//
//  LauncherMenuViewController.swift
//  Amethyst
//
//  Swift (UIKit) conversion of LauncherMenuViewController.h/.m.
//  Same layout, behaviour, ordering, strings and constants as the
//  Objective-C original; no redesign. Core code is called exactly as
//  before through the bridging header (BaseAuthenticator,
//  AccountListViewController, AFNetworking,
//  HostManagerBridge, LauncherNavigationController,
//  DownloadQueueViewController, LauncherPreferences,
//  LauncherPreferencesViewController, LauncherSetupViewController,
//  LauncherWorldsHistory, LauncherProfilesViewController, BuiltinJIT,
//  DirectConnection, LoopbackVPN, ModrinthModsViewController,
//  PLLogOutputView, PLProfiles, PLPrefTableViewController,
//  SurfaceViewController, UIButton+AFNetworking,
//  UIImageView+AFNetworking, UIKit+hook, ios_uikit_bridge, utils).
//

import UIKit
import GameController

// Private -[UIImage _imageWithSize:] is not exposed to Swift (UIKit+hook.h
// is not in the bridging header); call it through its IMP.
private func amMenuImageWithSize(_ image: UIImage?, _ size: CGSize) -> UIImage? {
    guard let image else { return nil }
    let sel = NSSelectorFromString("_imageWithSize:")
    guard image.responds(to: sel), let imp = image.method(for: sel)
    else { return image }
    typealias Fn = @convention(c) (AnyObject, Selector, CGSize) -> UIImage?
    return unsafeBitCast(imp, to: Fn.self)(image, sel, size)
}

// MARK: - Statistics screen (main menu)
//
// Reads the playtime data already stored per profile in
// launcher_profiles.json ("playtimeSeconds", plus "sessionCount" and
// "lastPlayedAt" stamped when a session starts). Stored totals are shown
// as-is: opening this screen is the explicit request to see them, even
// for a profile whose playtime display is turned off elsewhere.
private func AMEStatsFormattedDuration(_ seconds: TimeInterval) -> String {
    let total = Int64(max(0, seconds))
    let days = total / 86400
    let hours = (total % 86400) / 3600
    let minutes = (total % 3600) / 60
    if days > 0 { return String(format: "%lldd %lldh", days, hours) }
    if hours > 0 { return String(format: "%lldh %lldm", hours, minutes) }
    if minutes > 0 { return String(format: "%lldm", minutes) }
    return String(format: "%llds", total)
}

@objc(AMEStatisticsViewController)
class AMEStatisticsViewController: UITableViewController {
    var summaryRows: [[String]] = []
    var profileRows: [[String]] = []

    override init(style: UITableView.Style) {
        super.init(style: style)
    }

    convenience init() {
        self.init(style: .insetGrouped)
        title = localize("statistics.title", nil)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done,
            target: self, action: #selector(dismissStatistics))
        reloadStatistics()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadStatistics()
        tableView.reloadData()
    }

    @objc func dismissStatistics() {
        dismiss(animated: true, completion: nil)
    }

    func reloadStatistics() {
        let profiles: PLProfiles = PLProfiles.current
        var totalSeconds: TimeInterval = 0
        var totalSessions: Int64 = 0
        var mostPlayedName: String?
        var mostPlayedSeconds: TimeInterval = -1
        var lastPlayedName: String?
        var lastPlayedAt: TimeInterval = 0
        var perProfile: [(name: String, seconds: TimeInterval,
                          sessions: Int64, lastPlayedAt: TimeInterval)] = []

        for name in profiles.orderedProfileNames {
            guard let profile = profiles.profiles?.object(forKey: name) as? NSDictionary else {
                continue
            }
            let seconds = max(0, (profile["playtimeSeconds"] as? NSNumber)?.doubleValue ?? 0)
            let sessions = max(0, (profile["sessionCount"] as? NSNumber)?.int64Value ?? 0)
            let playedAt = (profile["lastPlayedAt"] as? NSNumber)?.doubleValue ?? 0
            totalSeconds += seconds
            totalSessions += sessions
            if seconds > mostPlayedSeconds {
                mostPlayedSeconds = seconds
                mostPlayedName = name
            }
            if playedAt > lastPlayedAt {
                lastPlayedAt = playedAt
                lastPlayedName = name
            }
            perProfile.append((name: name, seconds: seconds,
                               sessions: sessions, lastPlayedAt: playedAt))
        }
        perProfile.sort { $0.seconds > $1.seconds }

        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        var lastPlayedValue = localize("statistics.never", nil)
        if let lastPlayedName, lastPlayedAt > 0 {
            lastPlayedValue = String(format: "%@ - %@",
                lastPlayedName,
                formatter.string(from: Date(timeIntervalSince1970: lastPlayedAt)))
        }
        summaryRows = [
            [localize("statistics.total_playtime", nil),
             AMEStatsFormattedDuration(totalSeconds)],
            [localize("statistics.most_played", nil),
             (mostPlayedName != nil && mostPlayedSeconds > 0)
                ? String(format: "%@ - %@", mostPlayedName!,
                         AMEStatsFormattedDuration(mostPlayedSeconds))
                : localize("statistics.never", nil)],
            [localize("statistics.last_played", nil), lastPlayedValue],
            [localize("statistics.sessions", nil),
             String(format: "%lld", totalSessions)],
        ]

        var rows: [[String]] = []
        for entry in perProfile {
            var detail = AMEStatsFormattedDuration(entry.seconds)
            if entry.sessions > 0 {
                detail += String(format: " - %lld %@", entry.sessions,
                    localize("statistics.sessions", nil).lowercased())
            }
            if entry.lastPlayedAt > 0 {
                detail += String(format: " - %@",
                    formatter.string(from: Date(timeIntervalSince1970: entry.lastPlayedAt)))
            }
            rows.append([entry.name, detail])
        }
        if rows.isEmpty || totalSeconds <= 0 {
            rows.insert([localize("statistics.none_yet", nil), ""], at: 0)
        }
        profileRows = rows
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        return 2
    }

    override func tableView(_ tableView: UITableView,
                            titleForHeaderInSection section: Int) -> String? {
        return section == 1 ? localize("statistics.profiles", nil) : nil
    }

    override func tableView(_ tableView: UITableView,
                            numberOfRowsInSection section: Int) -> Int {
        return section == 0 ? summaryRows.count : profileRows.count
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        let row = indexPath.section == 0
            ? summaryRows[indexPath.row] : profileRows[indexPath.row]
        cell.textLabel?.text = row[0]
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.text = row[1]
        cell.detailTextLabel?.numberOfLines = 0
        cell.selectionStyle = .none
        return cell
    }
}

@objc(LauncherMenuCustomItem)
class LauncherMenuCustomItem: NSObject {
    @objc var title: String?
    @objc var imageName: String?
    @objc var imageColor: UIColor?
    @objc var action: (() -> Void)?
    @objc var vcArray: [UIViewController]?

    @objc(title:imageName:imageColor:action:)
    class func make(title: String?, imageName: String?,
                    imageColor: UIColor?,
                    action: (() -> Void)?) -> LauncherMenuCustomItem {
        let item = LauncherMenuCustomItem()
        item.title = title
        item.imageName = imageName
        item.imageColor = imageColor
        item.action = action
        return item
    }

    @objc(vcClass:)
    class func vcClass(_ cls: AnyClass) -> LauncherMenuCustomItem {
        let vc = (cls as! UIViewController.Type).init()
        let item = LauncherMenuCustomItem()
        item.title = vc.title
        // Sidebar icons: one clear SF Symbol per destination, each with its own
        // color; size and style are unified where the cells are drawn.
        let icons: [String: (String, UIColor)] = [
            NSStringFromClass(LauncherSetupViewController.self):
                ("wrench.and.screwdriver", .systemOrange),
            NSStringFromClass(LauncherProfilesViewController.self):
                ("person.crop.rectangle.stack", .systemBlue),
            NSStringFromClass(LauncherPreferencesViewController.self):
                ("gearshape", .systemGray),
            NSStringFromClass(ModrinthModsViewController.self):
                ("puzzlepiece.extension", .systemPurple),
            NSStringFromClass(LauncherResourcePacksViewController.self):
                ("paintpalette", .systemPink),
            NSStringFromClass(LauncherShaderPacksViewController.self):
                ("sun.max", .systemYellow),
            NSStringFromClass(DownloadQueueViewController.self):
                ("arrow.down.circle.fill", .systemGreen),
        ]
        let icon = icons[NSStringFromClass(cls)]
        item.imageName = icon?.0
            ?? (vc.perform(NSSelectorFromString("imageName"))?
                .takeUnretainedValue() as? String)
        item.imageColor = icon?.1
        // View controllers are put into an array to keep its state
        item.vcArray = [vc]
        return item
    }
}

private enum AMEMenuStatus: Int {
    case loading = 0
    case enabled
    case disabled
}

// The Amethyst release this build belongs to. Bump this in the same commit
// that prepares a new release, or that release will announce itself as an
// update to its own users. Keep this in step with CFBundleShortVersionString
// in Natives/Info.plist and VERSION in the Makefile.
private let AMETHYST_CURRENT_RELEASE = "7.1"

// config.h macros (CONFIG_TYPE / CONFIG_COMMIT / CONFIG_BRANCH) are
// preprocessor strings and are not visible to Swift through a bridging
// header; AMConfigType/AMConfigCommit/AMConfigBranch (SwiftInterop.h/.m)
// wrap the real build values, same as LauncherPreferencesViewController.

private func AMCompareReleaseVersions(_ a: String, _ b: String) -> ComparisonResult {
    let aParts = a.components(separatedBy: ".")
    let bParts = b.components(separatedBy: ".")
    let count = max(aParts.count, bParts.count)
    for i in 0..<count {
        let aValue = i < aParts.count ? (aParts[i] as NSString).intValue : 0
        let bValue = i < bParts.count ? (bParts[i] as NSString).intValue : 0
        if aValue != bValue {
            return aValue < bValue ? .orderedAscending : .orderedDescending
        }
    }
    return .orderedSame
}

@objc(LauncherMenuViewController)
class LauncherMenuViewController: UITableViewController {

    @objc var listPath: String?
    @objc var accountButton: UIButton!
    @objc var accountBtnItem: UIBarButtonItem!
    @objc var isInitialVc: Bool = false

    private var options: [LauncherMenuCustomItem] = []
    // Connection / Memory Limit status bar at the bottom of the main menu.
    // The leading label reads "VPN" while a loopback VPN is connected and
    // "Connection" otherwise, so it is kept to swap the word.
    private var vpnSignContainer: UIView?
    private var connectionSignLabel: UILabel?
    private var memorySignContainer: UIView?
    // Latest-release news card above the status bar in the menu footer.
    private var menuFooterView: UIView?
    private var newsCardView: UIVisualEffectView?
    private var newsEyebrowLabel: UILabel?
    private var newsTitleLabel: UILabel?
    private var newsDetailLabel: UILabel?
    private var newsInfo: [AnyHashable: Any]?
    private var newsCardVisible: Bool = false
    private var vpnMenuStatus: AMEMenuStatus = .loading
    private var memoryMenuStatus: AMEMenuStatus = .loading
    private var menuStatusTimer: Timer?
    private var statusLabel: UILabel?
    private var statusIndicator: UIActivityIndicatorView?
    private var statusIndicatorItem: UIBarButtonItem?
    private var statusLabelItem: UIBarButtonItem?
    private var statusGeneration: Int = 0
    private var quickLaunchItem: LauncherMenuCustomItem?
    private var moreOptions: [LauncherMenuCustomItem] = []
    private var moreItem: LauncherMenuCustomItem?
    private var moreExpanded: Bool = false
    private var lastSelectedIndex: Int = 0
    private var focusedMenuIndex: Int = 0
    private var menuFocusVisible: Bool = false
    private var controllerStickLatched: Bool = false
    private var controllerInSettingsList: Bool = false
    private var controllerObserverInstalled: Bool = false
    // Update status icon in the top bar: 0 checking, 1 up to date,
    // 2 update available, 3 check failed/unknown.
    private var updateBtnItem: UIBarButtonItem?
    // Every update icon ever handed out, weakly held, so a state change can
    // mutate the exact instances already sitting in navigation bars.
    private var updateBtnItems: NSHashTable<UIBarButtonItem>?
    private var updateState: Int = 0
    private var availableUpdateVersion: String?
    private var availableUpdatePage: String?
    private var updateCheckInFlight: Bool = false
    private var manualUpdateCheck: Bool = false
    private var lastUpdateCheckDate: Date?
    // Dismissible update banner in the menu (table header), shown for the
    // available version until dismissed for that exact version.
    private var updateBannerShownVersion: String?

    // contentNavigationController macro from the original:
    // ((LauncherNavigationController *)self.splitViewController.viewControllers[1])
    private var contentNavigationController: LauncherNavigationController? {
        guard let splitViewController,
              splitViewController.viewControllers.count > 1 else {
            return nil
        }
        return splitViewController.viewControllers[1] as? LauncherNavigationController
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        isInitialVc = true

        let titleView = UIImageView(image: UIImage(named: "AppLogo"))
        titleView.contentMode = .scaleAspectFit
        navigationItem.titleView = titleView
        titleView.sizeToFit()

        options = [
            LauncherMenuCustomItem.vcClass(LauncherSetupViewController.self),
            LauncherMenuCustomItem.vcClass(LauncherProfilesViewController.self),
            LauncherMenuCustomItem.vcClass(LauncherPreferencesViewController.self),
            LauncherMenuCustomItem.vcClass(ModrinthModsViewController.self),
            LauncherMenuCustomItem.vcClass(LauncherResourcePacksViewController.self),
            LauncherMenuCustomItem.vcClass(LauncherShaderPacksViewController.self),
            LauncherMenuCustomItem.vcClass(DownloadQueueViewController.self),
        ]
        if UIDevice.current.userInterfaceIdiom != .tv {
            options.append(LauncherMenuCustomItem.make(
                title: localize("launcher.menu.custom_controls", nil),
                imageName: "gamecontroller",
                imageColor: UIColor(red: 0.19, green: 0.69, blue: 0.78, alpha: 1),
                action: {
                    _ = self.contentNavigationController?
                        .perform(NSSelectorFromString("enterCustomControls"))
                }))
        }
        // Old sidebar look (Mohamed, 2026-12-19), with every secondary
        // destination/action below a single More row. Tapping More expands
        // them inline in exactly the old order, with the old coloured
        // icons -- no action sheet and no blue pill buttons.
        moreOptions = []
        moreItem = LauncherMenuCustomItem.make(
            title: "More",
            imageName: "ellipsis.circle.fill",
            imageColor: UIColor(red: 0.55, green: 0.55, blue: 0.60, alpha: 1),
            action: { [weak self] in
                self?.toggleMoreOptions()
            })
        // Sidebar order (Mohamed, 2026-12-20): Customization, then Share
        // Log, then More. Customization is its own destination here, not a
        // section inside Settings; Share Log stays outside More, always
        // visible, because it is the button people need when something just
        // broke. Everything else stays under More in the old order.
        let customizationVC = LauncherPreferencesViewController()
        customizationVC.customizationOnly = true
        let customizationItem = LauncherMenuCustomItem()
        customizationItem.title = localize("preference.section.customization", nil)
        customizationItem.imageName = "paintbrush.pointed.fill"
        customizationItem.imageColor = .systemPurple
        customizationItem.vcArray = [customizationVC]
        options.append(customizationItem)
        options.append(LauncherMenuCustomItem.make(
            title: localize("launcher.menu.share_log", nil),
            imageName: "square.and.arrow.up",
            imageColor: UIColor(red: 0.20, green: 0.68, blue: 0.90, alpha: 1),
            action: {
                let presenter = self.amethystTopViewController()
                PLLogOutputView.shareLatestlog(fromPresenter: presenter,
                                               sourceView: presenter.view)
            }))
        options.append(moreItem!)
        moreOptions.append(LauncherMenuCustomItem.make(
            title: localize("launcher.menu.execute_jar", nil),
            imageName: "terminal",
            imageColor: UIColor(red: 0.35, green: 0.34, blue: 0.84, alpha: 1),
            action: {
                _ = self.contentNavigationController?
                    .perform(NSSelectorFromString("enterModInstaller"))
            }))
        moreOptions.append(LauncherMenuCustomItem.make(
            title: localize("launcher.menu.join_discord", nil),
            imageName: "bubble.left.and.bubble.right.fill",
            imageColor: UIColor(red: 0.35, green: 0.40, blue: 0.95, alpha: 1),
            action: {
                openLink(self, URL(string:
                    "https://discord.gg/angelauramc-discord-1359064958872195143"))
            }))
        moreOptions.append(LauncherMenuCustomItem.make(
            title: localize("launcher.menu.github", nil),
            imageName: "arrow.triangle.branch",
            imageColor: UIColor(red: 0.55, green: 0.55, blue: 0.60, alpha: 1),
            action: {
                openLink(self, URL(string:
                    "https://github.com/Ayan4k/Amethyst-iOS"))
            }))
        moreOptions.append(LauncherMenuCustomItem.make(
            title: localize("preference.title.whats_new", nil),
            imageName: "sparkles",
            imageColor: UIColor(red: 0.95, green: 0.55, blue: 0.15, alpha: 1),
            action: {
                presentWhatsNew(self.amethystTopViewController())
            }))
        moreOptions.append(LauncherMenuCustomItem.make(
            title: localize("launcher.menu.statistics", nil),
            imageName: "chart.bar.fill",
            imageColor: UIColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1),
            action: {
                let statistics = AMEStatisticsViewController()
                let nav = UINavigationController(rootViewController: statistics)
                let presenter = self.amethystTopViewController()
                if presenter.view.window != nil {
                    presenter.present(nav, animated: true, completion: nil)
                }
            }))
        // Quick Launch goes through the normal Play path with the last
        // played profile; viewWillAppear keeps the title naming it.
        quickLaunchItem = LauncherMenuCustomItem.make(
            title: localize("launcher.menu.quick_launch", nil),
            imageName: "bolt.fill",
            imageColor: UIColor(red: 0.98, green: 0.75, blue: 0.14, alpha: 1),
            action: {
                if AMEWorldsHistory.lastLaunchedProfileName() == nil {
                    showDialog(localize("launcher.menu.quick_launch", nil),
                               localize("launcher.menu.quick_launch.empty", nil))
                    return
                }
                self.contentNavigationController?.quickLaunchLastProfile()
            })
        moreOptions.append(quickLaunchItem!)
        moreOptions.append(LauncherMenuCustomItem.make(
            title: localize("worlds.title", nil),
            imageName: "globe",
            imageColor: UIColor(red: 0.16, green: 0.65, blue: 0.45, alpha: 1),
            action: {
                AMEWorldsHistory.presentWorlds(from: self)
            }))
        moreOptions.append(LauncherMenuCustomItem.make(
            title: localize("launcher.menu.switch_account", nil),
            imageName: "person.2.fill",
            imageColor: UIColor(red: 0.55, green: 0.35, blue: 0.90, alpha: 1),
            action: {
                self.selectAccount(self.accountButton)
            }))
        moreOptions.append(LauncherMenuCustomItem.make(
            title: localize("crash_history.title", nil),
            imageName: "exclamationmark.triangle.fill",
            imageColor: UIColor(red: 0.90, green: 0.35, blue: 0.25, alpha: 1),
            action: {
                AMEWorldsHistory.presentCrashHistory(from: self)
            }))

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "MM-dd"
        let date = dateFormatter.string(from: Date())
        if date == "06-29" || date == "06-30" || date == "07-01" {
            moreOptions.append(LauncherMenuCustomItem.make(
                title: "Technoblade never dies!",
                imageName: "", imageColor: nil, action: {
                    openLink(self, URL(string: "https://youtu.be/DPMluEVUqS0"))
                }))
        }

        tableView.separatorStyle = .none
        focusedMenuIndex = 1
        setupControllerNavigation()
        installMenuStatusBar()
        // News card: cached copy shows instantly, fresh data replaces it
        // when it lands; offline it simply stays cached or hidden. The
        // theme notification doubles as the Settings-toggle refresh.
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshNewsCard),
            name: LauncherThemeDidChangeNotification,
            object: nil)
        fetchLatestReleaseNews { [weak self] news in
            guard let self else { return }
            self.newsInfo = news as? [AnyHashable: Any]
            self.refreshNewsCard()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuStatusDidChange(_:)),
            name: LoopbackVPNStatusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuStatusDidChange(_:)),
            name: DirectConnectionStatusDidChangeNotification, object: nil)
        // Importing or removing the classic pairing file flips whether a
        // direct connection can be green, so refresh on JIT status too.
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuStatusDidChange(_:)),
            name: BuiltinJITStatusDidChangeNotification, object: nil)

        navigationController?.isToolbarHidden = false
        // JIT status toast in the toolbar. The text lives in a label that
        // shrinks its font to fit instead of truncating, and the spinner item
        // is removed from the toolbar as soon as it stops: a stopped
        // UIActivityIndicatorView still reserves its bar item, which Liquid
        // Glass renders as an empty circle next to the text.
        statusIndicator = UIActivityIndicatorView(style: .medium)
        statusIndicatorItem = UIBarButtonItem(customView: statusIndicator!)
        statusLabel = UILabel(frame: CGRect(x: 0, y: 0, width: 260, height: 36))
        statusLabel!.font = .systemFont(ofSize: 13)
        statusLabel!.textColor = .label
        statusLabel!.textAlignment = .center
        statusLabel!.numberOfLines = 1
        statusLabel!.adjustsFontSizeToFitWidth = true
        statusLabel!.minimumScaleFactor = 0.55
        statusLabelItem = UIBarButtonItem(customView: statusLabel!)
        toolbarItems = []

        // Setup the account button and the update status icon next to it
        accountBtnItem = drawAccountButton()
        updateBtnItem = drawUpdateButton()
        navigationItem.rightBarButtonItem = updateBtnItem

        updateAccountInfo()

        // Setup is first in the sidebar; Profiles (the initial screen) is row 1.
        let indexPath = IndexPath(row: 1, section: 0)
        tableView.selectRow(at: indexPath, animated: true, scrollPosition: .none)
        tableView(tableView, didSelectRowAt: indexPath)
        lastSelectedIndex = 1

        if getEntitlementValue("get-task-allow") {
            displayProgress(localize("login.jit.checking", nil))
            if isJITEnabled(false) {
                displayProgress(localize("login.jit.enabled", nil))
                displayProgress(nil)
            } else if #available(iOS 17.0, *) {
                // enabling JIT for 17.0+ is done when we actually launch the
                // game; no status capsule for that (Mohamed, 2026-12-20)
                displayProgress(nil)
            } else {
                // AltKit was removed; JIT is enabled at game launch by
                // Built-in StikJIT (No VPN / WireGuard / LocalDevVPN).
                displayProgress(nil)
            }
        } else if !ProcessInfo.processInfo.isMacCatalystApp
                    && getenv("SIMULATOR_DEVICE_NAME") == nil {
            displayProgress(localize("login.jit.fail", nil))
            displayProgress(nil)
            let alert = UIAlertController(
                title: localize("login.jit.fail.title", nil),
                message: localize("login.jit.fail.description_unsupported", nil),
                preferredStyle: .alert)
            let okAction = UIAlertAction(
                title: localize("OK", nil), style: .default) { _ in
                exit(-1)
            }
            alert.addAction(okAction)
            present(alert, animated: true, completion: nil)
        }

        // Check for updates automatically as soon as the app opens, and again
        // whenever it returns to the foreground. The top-bar icon updates on its
        // own; tapping it is only a manual re-check (or the download shortcut
        // when an update is already known to be available).
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationDidBecomeActive(_:)),
            name: UIApplication.didBecomeActiveNotification, object: nil)
        checkForAmethystUpdate(manual: false)
        AMEWorldsHistory.checkStorageAndWarn(from: self)
    }

    @objc func applicationDidBecomeActive(_ notification: Notification) {
        checkForAmethystUpdate(manual: false)
        LoopbackVPN.shared.refreshStatus()
        refreshMenuStatus()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func makeUpdateButtonItem() -> UIBarButtonItem {
        let symbol: String
        let color: UIColor
        let label: String
        switch updateState {
        case 1:
            symbol = "checkmark.circle.fill"
            color = .systemGreen
            label = String(format: "Amethyst %@ is the latest version",
                           AMETHYST_CURRENT_RELEASE)
        case 2:
            symbol = "arrow.down.circle.fill"
            color = .systemOrange
            label = String(format: "Amethyst %@ available, tap to download",
                           availableUpdateVersion ?? "")
        case 3:
            symbol = "arrow.triangle.2.circlepath"
            color = .secondaryLabel
            label = "Update check failed, tap to retry"
        default:
            symbol = "arrow.triangle.2.circlepath"
            color = .secondaryLabel
            label = "Checking for updates"
        }
        let config = UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
        var image = UIImage(systemName: symbol, withConfiguration: config)
        if image == nil {
            image = UIImage(systemName: "arrow.down.circle", withConfiguration: config)
        }
        let item = UIBarButtonItem(image: image, style: .plain,
                                   target: self,
                                   action: #selector(updateButtonTapped(_:)))
        item.tintColor = color
        item.accessibilityLabel = label
        item.tag = 0x414D5550 // 'AMUP': identifies update icons for replacement
        if updateBtnItems == nil {
            updateBtnItems = NSHashTable.weakObjects()
        }
        updateBtnItems!.add(item)
        return item
    }

    @objc func drawUpdateButton() -> UIBarButtonItem {
        // A fresh registered instance in the current state. Registering it is
        // what lets the next state change reach whichever screen shows it,
        // including the initial Profiles screen, which is not the instance
        // stored in self.options and may not be in the content stack yet when
        // the automatic check finishes.
        updateBtnItem = makeUpdateButtonItem()
        return updateBtnItem!
    }

    private func collectViewControllers(from vc: UIViewController?,
                                        into set: NSMutableSet) {
        guard let vc, !set.contains(vc) else { return }
        set.add(vc)
        for child in vc.children {
            collectViewControllers(from: child, into: set)
        }
        if let nav = vc as? UINavigationController {
            for child in nav.viewControllers {
                collectViewControllers(from: child, into: set)
            }
        }
        if let split = vc as? UISplitViewController {
            for child in split.viewControllers {
                collectViewControllers(from: child, into: set)
            }
        }
        collectViewControllers(from: vc.presentedViewController, into: set)
    }

    private func refreshUpdateButton() {
        // Build #11 proved in-place mutation is not enough: the log showed
        // state=1 updated=4, yet the visible Profiles bar stayed grey until
        // tapped. Liquid Glass snapshots bar button items, so changing
        // image/tint on an item already in the bar does not redraw it.
        // Replace the item itself in every reachable screen, including the
        // actually visible top view controller (which the earlier swap in
        // build #81 missed because it only enumerated options/content).
        let screens = NSMutableSet()
        collectViewControllers(from: splitViewController ?? self, into: screens)
        collectViewControllers(from: self, into: screens)
        let top = amethystTopViewController()
        collectViewControllers(from: top, into: screens)
        for option in options {
            for vc in option.vcArray ?? [] {
                collectViewControllers(from: vc, into: screens)
            }
        }

        var replaced = 0
        var visibleReplaced = false
        for case let vc as UIViewController in screens {
            for side in 0..<2 {
                let items = side == 0
                    ? vc.navigationItem.rightBarButtonItems
                    : vc.navigationItem.leftBarButtonItems
                guard let items, !items.isEmpty else { continue }
                var next: [UIBarButtonItem] = []
                next.reserveCapacity(items.count)
                var changed = false
                for item in items {
                    if item.tag == 0x414D5550 {
                        next.append(makeUpdateButtonItem())
                        changed = true
                        replaced += 1
                        if vc === top { visibleReplaced = true }
                    } else {
                        next.append(item)
                    }
                }
                if changed {
                    if side == 0 {
                        vc.navigationItem.rightBarButtonItems = next
                    } else {
                        vc.navigationItem.leftBarButtonItems = next
                    }
                }
            }
        }
        // Keep any registered item we could not reach consistent too.
        let probe = makeUpdateButtonItem()
        for item in updateBtnItems?.allObjects ?? [] {
            if item === probe { continue }
            item.image = probe.image
            item.tintColor = probe.tintColor
            item.accessibilityLabel = probe.accessibilityLabel
        }
        updateBtnItems?.remove(probe)
        NSLog("[UpdateCheck] icon refreshed state=%ld replaced=%lu visible=%@ screens=%lu",
              updateState, replaced,
              visibleReplaced ? "YES" : "NO", screens.count)
        refreshUpdateBanner()
    }

    // Smarter update banner: when the existing update check finds a newer
    // release, the main menu shows a banner with the version and a Download
    // button instead of nagging with an alert on every launch. Dismissing
    // hides it for that exact version only; a newer version shows it again.
    // The top-bar icon keeps working exactly as before.
    private func refreshUpdateBanner() {
        guard isViewLoaded else { return }
        let version = availableUpdateVersion
        let dismissed = UserDefaults.standard
            .string(forKey: "amethyst.updateBanner.dismissedVersion")
        let shouldShow = updateState == 2 && (version?.count ?? 0) > 0
            && dismissed != version
        if !shouldShow {
            if updateBannerShownVersion != nil {
                updateBannerShownVersion = nil
                tableView.tableHeaderView = nil
            }
            return
        }
        if updateBannerShownVersion == version
            && tableView.tableHeaderView != nil {
            return // already showing this version; do not rebuild/flicker
        }
        updateBannerShownVersion = version

        let header = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 68))
        let bar = UIVisualEffectView(
            effect: UIBlurEffect(style: .systemUltraThinMaterial))
        bar.layer.cornerRadius = 14
        bar.layer.cornerCurve = .continuous
        bar.clipsToBounds = true
        bar.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(bar)

        let icon = UIImageView(
            image: UIImage(systemName: "arrow.down.circle.fill"))
        icon.tintColor = .systemOrange
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        bar.contentView.addSubview(icon)

        let label = UILabel()
        label.text = String(format:
            localize("update.banner.available", nil), version!)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .label
        label.numberOfLines = 2
        label.translatesAutoresizingMaskIntoConstraints = false
        bar.contentView.addSubview(label)

        let download = UIButton(type: .system)
        download.setTitle(localize("update.banner.download", nil), for: .normal)
        download.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        download.addTarget(self, action: #selector(updateBannerDownloadTapped),
                           for: .touchUpInside)
        download.translatesAutoresizingMaskIntoConstraints = false
        bar.contentView.addSubview(download)

        let dismiss = UIButton(type: .system)
        dismiss.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        dismiss.tintColor = .secondaryLabel
        dismiss.accessibilityLabel = localize("Cancel", nil)
        dismiss.addTarget(self, action: #selector(updateBannerDismissTapped),
                          for: .touchUpInside)
        dismiss.translatesAutoresizingMaskIntoConstraints = false
        bar.contentView.addSubview(dismiss)

        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -16),
            bar.topAnchor.constraint(equalTo: header.topAnchor, constant: 8),
            bar.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -4),
            icon.leadingAnchor.constraint(equalTo: bar.contentView.leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: bar.contentView.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 24),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: bar.contentView.centerYAnchor),
            download.leadingAnchor.constraint(
                greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
            download.centerYAnchor.constraint(equalTo: bar.contentView.centerYAnchor),
            dismiss.leadingAnchor.constraint(equalTo: download.trailingAnchor, constant: 4),
            dismiss.trailingAnchor.constraint(
                equalTo: bar.contentView.trailingAnchor, constant: -10),
            dismiss.centerYAnchor.constraint(equalTo: bar.contentView.centerYAnchor),
            dismiss.widthAnchor.constraint(equalToConstant: 28),
            dismiss.heightAnchor.constraint(equalToConstant: 28),
        ])
        tableView.tableHeaderView = header
    }

    @objc func updateBannerDownloadTapped() {
        let pageURL = URL(string: availableUpdatePage
            ?? "https://github.com/Ayan4k/Amethyst-iOS/releases")
        if let pageURL {
            UIApplication.shared.open(pageURL, options: [:], completionHandler: nil)
        }
    }

    @objc func updateBannerDismissTapped() {
        if let availableUpdateVersion, !availableUpdateVersion.isEmpty {
            UserDefaults.standard.set(availableUpdateVersion,
                forKey: "amethyst.updateBanner.dismissedVersion")
        }
        refreshUpdateBanner()
    }

    // The menu itself is not on screen in portrait/collapsed split view, so
    // presenting an alert from self silently does nothing (top.view.window is
    // nil). Always present from the actually visible view controller.
    private func amethystTopViewController() -> UIViewController {
        var top: UIViewController = splitViewController ?? self
        while true {
            if let presented = top.presentedViewController {
                top = presented
            } else if let nav = top as? UINavigationController,
                      let visible = nav.visibleViewController {
                top = visible
            } else if let tab = top as? UITabBarController,
                      let selected = tab.selectedViewController {
                top = selected
            } else {
                break
            }
        }
        return top
    }

    private func presentUpdateAlert(title: String, message: String) {
        let top = amethystTopViewController()
        guard top.view.window != nil else { return }
        let alert = UIAlertController(title: title, message: message,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
        top.present(alert, animated: true, completion: nil)
    }

    @objc func updateButtonTapped(_ sender: Any?) {
        NSLog("[UpdateCheck] icon tapped state=%ld", updateState)
        if updateState == 2 {
            let pageURL = URL(string: availableUpdatePage
                ?? "https://github.com/Ayan4k/Amethyst-iOS/releases")
            if let pageURL {
                UIApplication.shared.open(pageURL, options: [:],
                                          completionHandler: nil)
            }
            return
        }
        // Up to date, failed, or still unknown: tapping the icon re-checks now.
        // (While a check is already running this is a no-op, so the automatic
        // check is never restarted by an impatient tap.)
        checkForAmethystUpdate(manual: true)
    }

    // Asks GitHub for the latest Amethyst release and offers it when it is newer
    // than this build. Runs automatically on app open and on every return to the
    // foreground (throttled to once a minute so quick app switches do not spam
    // GitHub); tapping the top-bar icon forces a manual re-check. Silent on any
    // failure (no network, bad JSON, rate limit): an update check must never
    // block or nag. The same new version is announced at most once a day, unless
    // the player asked manually.
    @objc(checkForAmethystUpdateManual:)
    func checkForAmethystUpdate(manual: Bool) {
        if updateCheckInFlight { return }
        if !manual, let lastUpdateCheckDate,
           Date().timeIntervalSince(lastUpdateCheckDate) < 60 {
            return
        }
        updateCheckInFlight = true
        manualUpdateCheck = manual
        lastUpdateCheckDate = Date()
        NSLog("[UpdateCheck] %@ check started", manual ? "manual" : "automatic")
        updateState = 0
        refreshUpdateButton()
        let url = URL(string:
            "https://api.github.com/repos/Ayan4k/Amethyst-iOS/releases/latest")!
        var request = URLRequest(url: url,
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 15)
        request.setValue("application/vnd.github+json",
                         forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, _, error in
            if error != nil || data == nil {
                NSLog("[UpdateCheck] check failed silently: %@",
                      error?.localizedDescription ?? "(null)")
                DispatchQueue.main.async {
                    let wasManual = self.manualUpdateCheck
                    self.updateCheckInFlight = false
                    self.manualUpdateCheck = false
                    self.updateState = 3
                    self.refreshUpdateButton()
                    if wasManual {
                        self.presentUpdateAlert(
                            title: "Couldn't check for updates",
                            message: "Check your connection and try again.")
                    }
                }
                return
            }
            let release = (try? JSONSerialization.jsonObject(
                with: data!, options: [])) as? NSDictionary
            guard let release else {
                DispatchQueue.main.async {
                    let wasManual = self.manualUpdateCheck
                    self.updateCheckInFlight = false
                    self.manualUpdateCheck = false
                    self.updateState = 3
                    self.refreshUpdateButton()
                    if wasManual {
                        self.presentUpdateAlert(
                            title: "Couldn't check for updates",
                            message: "Check your connection and try again.")
                    }
                }
                return
            }
            let tag = release["tag_name"] as? String
            let page = release["html_url"] as? String
            guard let tag, !tag.isEmpty else {
                DispatchQueue.main.async {
                    let wasManual = self.manualUpdateCheck
                    self.updateCheckInFlight = false
                    self.manualUpdateCheck = false
                    self.updateState = 3
                    self.refreshUpdateButton()
                    if wasManual {
                        self.presentUpdateAlert(
                            title: "Couldn't check for updates",
                            message: "Check your connection and try again.")
                    }
                }
                return
            }
            let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            NSLog("[UpdateCheck] current %@, latest %@",
                  AMETHYST_CURRENT_RELEASE, latest)
            if AMCompareReleaseVersions(latest, AMETHYST_CURRENT_RELEASE)
                != .orderedDescending {
                DispatchQueue.main.async {
                    let wasManual = self.manualUpdateCheck
                    self.updateCheckInFlight = false
                    self.manualUpdateCheck = false
                    self.updateState = 1
                    self.refreshUpdateButton()
                    if wasManual {
                        let message = String(format:
                            "Amethyst %@ is the latest version.",
                            AMETHYST_CURRENT_RELEASE)
                        self.presentUpdateAlert(title: "You're up to date",
                                                message: message)
                    }
                }
                return
            }

            // Light up the top-bar icon even when today's alert was already shown.
            DispatchQueue.main.async {
                self.updateCheckInFlight = false
                self.updateState = 2
                self.availableUpdateVersion = latest
                self.availableUpdatePage = page
                self.refreshUpdateButton()
            }

            let defaults = UserDefaults.standard
            let lastTag = defaults.string(forKey: "amethyst.updateCheck.lastTag")
            let lastDate = defaults.object(
                forKey: "amethyst.updateCheck.lastDate") as? Date
            let wasManual = self.manualUpdateCheck
            self.manualUpdateCheck = false
            if !wasManual && lastTag == latest, let lastDate,
               Date().timeIntervalSince(lastDate) < 24 * 60 * 60 {
                NSLog("[UpdateCheck] %@ already announced today, staying quiet",
                      latest)
                return
            }
            defaults.set(latest, forKey: "amethyst.updateCheck.lastTag")
            defaults.set(Date(), forKey: "amethyst.updateCheck.lastDate")
            if !wasManual {
                // Automatic check: the menu banner (refreshed above with the
                // icon) is the announcement. No alert nag on every launch
                // for the same version.
                NSLog("[UpdateCheck] %@ shown in menu banner, no alert", latest)
                return
            }

            DispatchQueue.main.async {
                let top = self.amethystTopViewController()
                guard top.view.window != nil else { return }
                let message = String(format:
                    "Amethyst %@ is available. You are on %@.",
                    latest, AMETHYST_CURRENT_RELEASE)
                let alert = UIAlertController(title: "Update available",
                                              message: message,
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(
                    title: "Download", style: .default) { _ in
                    let pageURL = URL(string: page
                        ?? "https://github.com/Ayan4k/Amethyst-iOS/releases")
                    if let pageURL {
                        UIApplication.shared.open(pageURL, options: [:],
                                                  completionHandler: nil)
                    }
                })
                alert.addAction(UIAlertAction(title: "Later",
                                              style: .cancel, handler: nil))
                top.present(alert, animated: true, completion: nil)
            }
        }.resume()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let lastProfile = AMEWorldsHistory.lastLaunchedProfileName()
        if let quickLaunchItem {
            quickLaunchItem.title = lastProfile != nil
                ? String(format: localize("launcher.menu.quick_launch.profile", nil),
                         lastProfile!)
                : localize("launcher.menu.quick_launch", nil)
            if let quickIndex = options.firstIndex(where: { $0 === quickLaunchItem }) {
                tableView.reloadRows(
                    at: [IndexPath(row: quickIndex, section: 0)], with: .none)
            }
        }
        restoreHighlightedSelection()
        setupControllerNavigation() // restore after a game session
        refreshUpdateBanner()
        // Same as the Setup screen: listening lets a WireGuard handshake or
        // a direct-connection probe flip the Connection sign on its own.
        LoopbackVPN.shared.start()
        DirectConnection.shared.refreshStatus()
        refreshMenuStatus()
        menuStatusTimer?.invalidate()
        menuStatusTimer = Timer.scheduledTimer(
            withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            LoopbackVPN.shared.refreshStatus()
            DirectConnection.shared.refreshStatus()
            self?.refreshMenuStatus()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        menuStatusTimer?.invalidate()
        menuStatusTimer = nil
    }

    // Compact status bar under the menu items: Connection and Memory, each
    // with the same check / cross / spinner signs as the Setup screen, so
    // both can be seen without opening Setup.
    private func installMenuStatusBar() {
        let footer = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 60))
        menuFooterView = footer
        // Latest-release news card above the status bar, as in the old menu.
        installNewsCard(in: footer)
        let bar = UIVisualEffectView(
            effect: UIBlurEffect(style: .systemUltraThinMaterial))
        bar.layer.cornerRadius = 14
        bar.layer.cornerCurve = .continuous
        bar.clipsToBounds = true
        bar.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),
            bar.heightAnchor.constraint(equalToConstant: 44),
            bar.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -6),
        ])

        vpnSignContainer = menuStatusItem(
            title: localize("Connection", nil), in: bar, leading: true)
        memorySignContainer = menuStatusItem(
            title: "Memory", in: bar, leading: false)
        vpnMenuStatus = .loading
        memoryMenuStatus = .loading
        updateMenuStatusSigns()
        tableView.tableFooterView = footer
        refreshNewsCard()
    }

    // Latest-release news card above the status bar. Data comes from the
    // GitHub releases API (cached, async, silent offline — see
    // fetchLatestReleaseNews); tapping opens the release page, the X
    // dismisses that release, and Settings > News card hides it entirely.
    private func installNewsCard(in footer: UIView) {
        let card = UIVisualEffectView(
            effect: UIBlurEffect(style: .systemUltraThinMaterial))
        card.layer.cornerRadius = 14
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.isHidden = true
        card.accessibilityIdentifier = "news-card"
        card.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(card)
        newsCardView = card
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),
            card.topAnchor.constraint(equalTo: footer.topAnchor, constant: 10),
            card.heightAnchor.constraint(equalToConstant: 108),
        ])
        card.addGestureRecognizer(UITapGestureRecognizer(
            target: self, action: #selector(newsCardTapped)))

        let icon = UIImageView(image: UIImage(systemName: "newspaper.fill"))
        icon.tintColor = getAccentColor()
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        card.contentView.addSubview(icon)

        let eyebrow = UILabel()
        eyebrow.text = localize("Latest release", nil)
        eyebrow.font = .systemFont(ofSize: 11, weight: .bold)
        eyebrow.textColor = getAccentColor()
        eyebrow.translatesAutoresizingMaskIntoConstraints = false
        card.contentView.addSubview(eyebrow)
        newsEyebrowLabel = eyebrow

        newsTitleLabel = UILabel()
        newsTitleLabel!.font = .systemFont(ofSize: 15, weight: .semibold)
        newsTitleLabel!.textColor = .label
        newsTitleLabel!.numberOfLines = 2
        newsTitleLabel!.translatesAutoresizingMaskIntoConstraints = false
        card.contentView.addSubview(newsTitleLabel!)

        newsDetailLabel = UILabel()
        newsDetailLabel!.font = .systemFont(ofSize: 12)
        newsDetailLabel!.textColor = .secondaryLabel
        newsDetailLabel!.numberOfLines = 3
        newsDetailLabel!.translatesAutoresizingMaskIntoConstraints = false
        card.contentView.addSubview(newsDetailLabel!)

        let closeButton = UIButton(type: .system)
        closeButton.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        closeButton.tintColor = .tertiaryLabel
        closeButton.accessibilityLabel = localize("Dismiss", nil)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.addTarget(self, action: #selector(newsCardDismissed),
                              for: .touchUpInside)
        card.contentView.addSubview(closeButton)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(
                equalTo: card.contentView.leadingAnchor, constant: 12),
            icon.topAnchor.constraint(
                equalTo: card.contentView.topAnchor, constant: 12),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),
            eyebrow.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            eyebrow.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            eyebrow.trailingAnchor.constraint(
                lessThanOrEqualTo: closeButton.leadingAnchor, constant: -4),
            closeButton.trailingAnchor.constraint(
                equalTo: card.contentView.trailingAnchor, constant: -8),
            closeButton.topAnchor.constraint(
                equalTo: card.contentView.topAnchor, constant: 6),
            closeButton.widthAnchor.constraint(equalToConstant: 28),
            closeButton.heightAnchor.constraint(equalToConstant: 28),
            newsTitleLabel!.leadingAnchor.constraint(
                equalTo: card.contentView.leadingAnchor, constant: 12),
            newsTitleLabel!.trailingAnchor.constraint(
                equalTo: card.contentView.trailingAnchor, constant: -12),
            newsTitleLabel!.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 6),
            newsDetailLabel!.leadingAnchor.constraint(
                equalTo: card.contentView.leadingAnchor, constant: 12),
            newsDetailLabel!.trailingAnchor.constraint(
                equalTo: card.contentView.trailingAnchor, constant: -12),
            newsDetailLabel!.topAnchor.constraint(
                equalTo: newsTitleLabel!.bottomAnchor, constant: 3),
            newsDetailLabel!.bottomAnchor.constraint(
                lessThanOrEqualTo: card.contentView.bottomAnchor, constant: -8),
        ])
    }

    @objc func refreshNewsCard() {
        guard let newsCardView else { return }
        let news = newsInfo
        let tag = news?["tag"] as? String
        let dismissedTag = getPrefObject("general.news_dismissed_tag") as? String
        let visible = (news?.count ?? 0) > 0
            && getPrefBool("general.news_card")
            && !(tag != nil && tag == dismissedTag)
        if visible {
            let date = news?["date"] as? String
            newsEyebrowLabel?.text = (date?.count ?? 0) > 0
                ? String(format: "%@ · %@", localize("Latest release", nil), date!)
                : localize("Latest release", nil)
            newsEyebrowLabel?.textColor = getAccentColor()
            newsTitleLabel?.text = news?["title"] as? String
            newsDetailLabel?.text = news?["notes"] as? String
            newsCardView.accessibilityLabel = news?["title"] as? String
        }
        if visible == newsCardVisible && newsCardView.isHidden == !visible {
            return
        }
        newsCardVisible = visible
        newsCardView.isHidden = !visible
        // Footer grows by the card (108) + spacing (10) when it is shown;
        // the status bar stays pinned to the bottom either way.
        var frame = menuFooterView!.frame
        frame.size.height = visible ? 178 : 60
        menuFooterView!.frame = frame
        tableView.tableFooterView = menuFooterView
    }

    @objc func newsCardTapped() {
        let urlString = newsInfo?["url"] as? String
        let url = (urlString?.count ?? 0) > 0 ? URL(string: urlString!) : nil
        guard let url else { return }
        playUITapSound()
        playUISelectionHaptic()
        openLink(self, url)
    }

    @objc func newsCardDismissed() {
        dismissLatestReleaseNews(newsInfo?["tag"] as? String ?? "")
        playUITapSound()
        playUISelectionHaptic()
        refreshNewsCard()
    }

    // One "label + sign" item pinned to one half of the bar; returns the
    // fixed-size sign container whose contents swap with the status.
    private func menuStatusItem(title: String, in bar: UIVisualEffectView,
                                leading: Bool) -> UIView {
        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .label
        label.translatesAutoresizingMaskIntoConstraints = false
        let sign = UIView()
        sign.translatesAutoresizingMaskIntoConstraints = false
        bar.contentView.addSubview(label)
        bar.contentView.addSubview(sign)
        var constraints: [NSLayoutConstraint] = [
            label.centerYAnchor.constraint(equalTo: bar.contentView.centerYAnchor),
            sign.centerYAnchor.constraint(equalTo: bar.contentView.centerYAnchor),
            sign.widthAnchor.constraint(equalToConstant: 22),
            sign.heightAnchor.constraint(equalToConstant: 22),
            sign.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 6),
        ]
        if leading {
            connectionSignLabel = label
            constraints.append(label.leadingAnchor.constraint(
                equalTo: bar.contentView.leadingAnchor, constant: 16))
            constraints.append(sign.trailingAnchor.constraint(
                lessThanOrEqualTo: bar.contentView.centerXAnchor, constant: -8))
        } else {
            constraints.append(label.leadingAnchor.constraint(
                equalTo: bar.contentView.centerXAnchor, constant: 8))
            constraints.append(sign.trailingAnchor.constraint(
                lessThanOrEqualTo: bar.contentView.trailingAnchor, constant: -12))
        }
        NSLayoutConstraint.activate(constraints)
        return sign
    }

    @objc func menuStatusDidChange(_ notification: Notification) {
        refreshMenuStatus()
    }

    private func refreshMenuStatus() {
        // Entitlement read stays off the main thread, like the Setup screen;
        // the spinner shows until the first result lands.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let memoryEnabled = getEntitlementValue(
                "com.apple.developer.kernel.increased-memory-limit")
            let vpn = LoopbackVPN.shared.status
            let direct = DirectConnection.shared.status
            let hasClassicPairingFile = BuiltinJIT.shared.hasClassicPairingFile
            DispatchQueue.main.async {
                guard let self else { return }
                self.memoryMenuStatus = memoryEnabled ? .enabled : .disabled
                let vpnConnected = vpn == .wireGuardConnected
                    || vpn == .localDevVPNConnected
                // The word names the transport that is actually up:
                // "VPN" while a loopback VPN is connected, "Connection"
                // otherwise. Green needs a transport that can really
                // reach the device: a connected VPN, or a direct
                // Wi-Fi / Personal Hotspot connection together with the
                // classic pairing file. Wi-Fi alone, with no classic
                // file and no VPN, is a red cross — direct reachability
                // by itself cannot enable JIT.
                self.connectionSignLabel?.text =
                    localize(vpnConnected ? "VPN" : "Connection", nil)
                if vpnConnected
                    || (hasClassicPairingFile && direct == .reachable) {
                    self.vpnMenuStatus = .enabled
                } else if vpn == .wireGuardWaiting
                            || vpn == .unknown
                            || (hasClassicPairingFile && direct == .unknown) {
                    self.vpnMenuStatus = .loading
                } else {
                    self.vpnMenuStatus = .disabled
                }
                self.updateMenuStatusSigns()
            }
        }
    }

    private func updateMenuStatusSigns() {
        setMenuStatus(vpnMenuStatus, in: vpnSignContainer)
        setMenuStatus(memoryMenuStatus, in: memorySignContainer)
    }

    private func setMenuStatus(_ status: AMEMenuStatus, in container: UIView?) {
        guard let container else { return }
        for subview in container.subviews { subview.removeFromSuperview() }
        let sign: UIView
        let label: String
        if status == .loading {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            sign = spinner
            label = localize("setup.status.loading", nil)
        } else {
            let enabled = status == .enabled
            let imageView = UIImageView(image: UIImage(systemName:
                enabled ? "checkmark.circle.fill" : "xmark.circle.fill"))
            imageView.tintColor = enabled ? .systemGreen : .systemRed
            imageView.contentMode = .scaleAspectFit
            sign = imageView
            label = localize(enabled
                ? "setup.status.enabled" : "setup.status.disabled", nil)
        }
        sign.isAccessibilityElement = true
        sign.accessibilityLabel = label
        sign.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(sign)
        NSLayoutConstraint.activate([
            sign.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            sign.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            sign.topAnchor.constraint(equalTo: container.topAnchor),
            sign.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    @objc func drawAccountButton() -> UIBarButtonItem {
        if accountBtnItem == nil {
            accountButton = UIButton(type: .custom)
            accountButton.addTarget(self, action: #selector(selectAccount(_:)),
                                    for: .primaryActionTriggered)
            accountButton.contentHorizontalAlignment = .left

            accountButton.titleEdgeInsets = UIEdgeInsets(
                top: 0, left: 4, bottom: 0, right: -4)
            accountButton.imageView?.contentMode = .scaleAspectFit
            accountButton.titleLabel?.lineBreakMode = .byWordWrapping
            accountBtnItem = UIBarButtonItem(customView: accountButton)
        }

        updateAccountInfo()

        return accountBtnItem
    }

    private func toggleMoreOptions() {
        guard let moreItem,
              let moreIndex = options.firstIndex(where: { $0 === moreItem }),
              !moreOptions.isEmpty else {
            return
        }
        var paths: [IndexPath] = []
        for i in 0..<moreOptions.count {
            paths.append(IndexPath(row: moreIndex + 1 + i, section: 0))
        }
        tableView.beginUpdates()
        if moreExpanded {
            options.removeAll { item in
                moreOptions.contains { $0 === item }
            }
            tableView.deleteRows(at: paths, with: .fade)
            moreExpanded = false
        } else {
            options.insert(contentsOf: moreOptions, at: moreIndex + 1)
            tableView.insertRows(at: paths, with: .fade)
            moreExpanded = true
        }
        tableView.endUpdates()
        tableView.reloadRows(at: [IndexPath(row: moreIndex, section: 0)],
                             with: .none)
        restoreHighlightedSelection()
    }

    @objc func restoreHighlightedSelection() {
        // Restore the selected row when the view appears again
        let indexPath = IndexPath(row: lastSelectedIndex, section: 0)
        tableView.selectRow(at: indexPath, animated: false, scrollPosition: .none)
    }

    override func tableView(_ tableView: UITableView,
                            numberOfRowsInSection section: Int) -> Int {
        return options.count
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        var cell = tableView.dequeueReusableCell(withIdentifier: "cell")
        if cell == nil {
            cell = UITableViewCell(style: .default, reuseIdentifier: "cell")
        }

        // Sidebar rows sit directly on the custom background when one is set.
        cell!.backgroundColor = hasCustomBackground() ? .clear : nil
        cell!.textLabel?.text = options[indexPath.row].title

        let item = options[indexPath.row]
        let config = UIImage.SymbolConfiguration(
            pointSize: 22, weight: .semibold, scale: .medium)
        var origImage = UIImage(systemName: item.imageName ?? "",
                                withConfiguration: config)
        if origImage == nil {
            let fallbacks = [
                "puzzlepiece.extension": "puzzlepiece",
                "person.crop.rectangle.stack": "person.crop.rectangle",
                "paintpalette": "photo.on.rectangle.angled",
                "newspaper": "doc.text",
                "gearshape": "gear",
                "wrench.and.screwdriver": "wrench",
                "paperplane": "square.and.arrow.up",
                "chart.bar.fill": "chart.bar",
            ]
            if let imageName = item.imageName, let fallback = fallbacks[imageName] {
                origImage = UIImage(systemName: fallback, withConfiguration: config)
            }
        }
        cell!.imageView?.tintColor = item.imageColor
        cell!.imageView?.contentMode = .center
        if let origImage {
            // One canvas and glyph size for every sidebar icon; only the symbol
            // and its color differ per destination.
            let renderer = UIGraphicsImageRenderer(
                size: CGSize(width: 40, height: 40))
            let image = renderer.image { _ in
                origImage.draw(in: CGRect(
                    x: (40 - origImage.size.width) / 2,
                    y: (40 - origImage.size.height) / 2,
                    width: origImage.size.width,
                    height: origImage.size.height))
            }
            cell!.imageView?.image = image.withRenderingMode(.alwaysTemplate)
        } else {
            cell!.imageView?.layer.magnificationFilter = .nearest
            cell!.imageView?.layer.minificationFilter = .nearest
            cell!.imageView?.image = amMenuImageWithSize(
                UIImage(named: item.imageName ?? ""),
                CGSize(width: 40, height: 40))
        }
        // Visible keyboard/controller focus, distinct from the selected
        // destination highlight. Only shown after arrows/D-pad are used,
        // so the untouched sidebar look is unchanged.
        if item === moreItem {
            let chevronConfig = UIImage.SymbolConfiguration(
                pointSize: 13, weight: .semibold)
            let chevron = UIImageView(image: UIImage(
                systemName: moreExpanded ? "chevron.up" : "chevron.down",
                withConfiguration: chevronConfig))
            chevron.tintColor = .secondaryLabel
            cell!.accessoryView = chevron
            cell!.accessibilityTraits.insert(.button)
            cell!.accessibilityValue = moreExpanded ? "Expanded" : "Collapsed"
        } else {
            cell!.accessoryView = nil
            cell!.accessibilityValue = nil
        }
        let focused = menuFocusVisible && indexPath.row == focusedMenuIndex
        cell!.layer.borderWidth = focused ? 2 : 0
        cell!.layer.borderColor = focused ? view.tintColor.cgColor : nil
        cell!.layer.cornerRadius = focused ? 10 : 0
        return cell!
    }

    override func tableView(_ tableView: UITableView,
                            didSelectRowAt indexPath: IndexPath) {
        // Selection feedback for real taps only: the initial programmatic
        // selection in viewDidLoad (isInitialVc) stays silent.
        if !isInitialVc {
            playUITapSound()
            playUISelectionHaptic()
        }
        let selected = options[indexPath.row]

        if selected.action != nil {
            restoreHighlightedSelection()
            selected.action?()
        } else {
            if isInitialVc {
                isInitialVc = false
            } else {
                options[lastSelectedIndex].vcArray =
                    contentNavigationController?.viewControllers
                contentNavigationController?.setViewControllers(
                    selected.vcArray ?? [], animated: false)
                lastSelectedIndex = indexPath.row
            }
            selected.vcArray![0].navigationItem.rightBarButtonItems =
                [accountBtnItem, drawUpdateButton()]
            if #available(iOS 26.0, *) {
                // iOS 26 split view adds its own sidebar toggle to the detail
                // navigation bar. Assigning displayModeButtonItem as well left
                // a second, empty glass circle next to it, so only the system
                // toggle (and the normal back button) should show.
                selected.vcArray![0].navigationItem.leftBarButtonItem = nil
                selected.vcArray![0].navigationItem
                    .leftItemsSupplementBackButton = false
            } else {
                selected.vcArray![0].navigationItem.leftBarButtonItem =
                    splitViewController?.displayModeButtonItem
                selected.vcArray![0].navigationItem
                    .leftItemsSupplementBackButton = true
            }
        }
    }

    // MARK: Keyboard / controller launcher navigation

    private func launcherNavigationAllowed() -> Bool {
        // Never in game, never over a presented sheet/alert, never while
        // typing. In-game controller/keyboard handling stays untouched.
        if SurfaceViewController.isRunning { return false }
        if view.window == nil { return false }
        if presentedViewController != nil
            || splitViewController?.presentedViewController != nil {
            return false
        }
        let top = contentNavigationController?.topViewController
        if top?.presentedViewController != nil { return false }
        return true
    }

    private func visiblePrefController() -> PLPrefTableViewController? {
        let top = contentNavigationController?.topViewController
        return top as? PLPrefTableViewController
    }

    private func moveMenuFocus(by delta: Int) {
        guard launcherNavigationAllowed(), !options.isEmpty else { return }
        let old = focusedMenuIndex
        if !menuFocusVisible {
            menuFocusVisible = true
            focusedMenuIndex = lastSelectedIndex
        } else {
            focusedMenuIndex = max(0, min(options.count - 1,
                                           focusedMenuIndex + delta))
        }
        var reload = [IndexPath(row: focusedMenuIndex, section: 0)]
        if old != focusedMenuIndex {
            reload.append(IndexPath(row: old, section: 0))
        }
        tableView.reloadRows(at: reload, with: .none)
        tableView.scrollToRow(at: reload.first!, at: .middle, animated: true)
        playUISelectionHaptic()
    }

    @objc func activateMenuFocus() {
        guard launcherNavigationAllowed() else { return }
        if !menuFocusVisible { moveMenuFocus(by: 0); return }
        let path = IndexPath(row: focusedMenuIndex, section: 0)
        tableView.selectRow(at: path, animated: true, scrollPosition: .none)
        tableView(tableView, didSelectRowAt: path)
    }

    @objc func launcherBack() {
        guard launcherNavigationAllowed() else { return }
        if controllerInSettingsList {
            controllerInSettingsList = false
            return
        }
        view.window?.endEditing(true)
        if !(contentNavigationController?.handleLauncherBack() ?? false) {
            menuFocusVisible = false
            tableView.reloadData()
        }
    }

    @objc func focusSettingsSearch() {
        guard launcherNavigationAllowed() else { return }
        // Settings is sidebar row 2 (Setup, Profiles, Settings, ...).
        focusedMenuIndex = 2
        menuFocusVisible = true
        activateMenuFocus()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            self.visiblePrefController()?.focusPrefSearchBar()
        }
    }

    override var canBecomeFirstResponder: Bool { return true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Become first responder so hardware-keyboard commands arrive,
        // unless something (a text field) already is.
        if !SurfaceViewController.isRunning { becomeFirstResponder() }
    }

    // Up/Down move, Return activates, Cmd+Return plays, Cmd+F focuses
    // Settings search, Esc goes back. Plain keys keep
    // wantsPriorityOverSystemBehavior = NO so text fields keep theirs.
    override var keyCommands: [UIKeyCommand]? {
        var commands: [UIKeyCommand] = []
        let inputs = [UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow,
                      "\r", UIKeyCommand.inputEscape]
        let actions = ["menuKeyUp", "menuKeyDown",
                       "activateMenuFocus", "launcherBack"]
        let titles = ["shortcut.move", "shortcut.move",
                      "shortcut.activate", "shortcut.back"]
        for i in 0..<inputs.count {
            let cmd = UIKeyCommand(input: inputs[i], modifierFlags: [],
                                   action: NSSelectorFromString(actions[i]))
            cmd.discoverabilityTitle = localize(titles[i], nil)
            commands.append(cmd)
        }
        let play = UIKeyCommand(input: "\r", modifierFlags: .command,
                                action: #selector(menuKeyPlay))
        play.discoverabilityTitle = localize("shortcut.play", nil)
        commands.append(play)
        let search = UIKeyCommand(input: "f", modifierFlags: .command,
                                  action: #selector(focusSettingsSearch))
        search.discoverabilityTitle = localize("shortcut.search", nil)
        commands.append(search)
        return commands
    }

    @objc func menuKeyUp() { moveMenuFocus(by: -1) }
    @objc func menuKeyDown() { moveMenuFocus(by: 1) }
    @objc func menuKeyPlay() {
        if launcherNavigationAllowed() {
            contentNavigationController?.playFromKeyboardShortcut()
        }
    }

    // D-pad / left stick move, A activates, B goes back. In Settings the
    // same inputs drive the settings list. Toggle: Settings > Control >
    // Controller navigation (control.controller_navigation, default on).
    private func setupControllerNavigation() {
        let configure: (GCController) -> Void = { [weak self] controller in
            guard let pad = controller.extendedGamepad else { return }
            // Chain any handler the game installed instead of replacing
            // it: while the game runs, inputs go to that handler only.
            // A handler we installed earlier is disabled in place (it
            // forwards to its own previous handler), so re-appearing
            // never wraps ourselves twice and a handler the game
            // installed after ours is chained exactly the same way.
            let existing = objc_getAssociatedObject(
                pad, &ameLauncherPadHandlerKey) as? AMELauncherPadHandlerBox
            existing?.enabled = false
            let box = AMELauncherPadHandlerBox()
            box.previous = pad.valueChangedHandler
            pad.valueChangedHandler = { gamepad, element in
                if !box.enabled {
                    box.previous?(gamepad, element)
                    return
                }
                if SurfaceViewController.isRunning {
                    box.previous?(gamepad, element)
                    return
                }
                guard let self,
                      getPrefBool("control.controller_navigation") else {
                    return
                }
                if !self.launcherNavigationAllowed() { return }
                DispatchQueue.main.async {
                    if element === gamepad.dpad.up && gamepad.dpad.up.isPressed {
                        self.controllerMove(by: -1)
                    } else if element === gamepad.dpad.down
                                && gamepad.dpad.down.isPressed {
                        self.controllerMove(by: 1)
                    } else if element === gamepad.buttonA
                                && gamepad.buttonA.isPressed {
                        self.controllerActivate()
                    } else if element === gamepad.buttonB
                                && gamepad.buttonB.isPressed {
                        self.launcherBack()
                    } else if element === gamepad.leftThumbstick {
                        let y = gamepad.leftThumbstick.yAxis.value
                        if abs(y) < 0.3 {
                            self.controllerStickLatched = false
                        } else if !self.controllerStickLatched && abs(y) > 0.6 {
                            self.controllerStickLatched = true
                            self.controllerMove(by: y > 0 ? -1 : 1)
                        }
                    }
                }
            }
            objc_setAssociatedObject(pad, &ameLauncherPadHandlerKey, box,
                                     .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        for controller in GCController.controllers() { configure(controller) }
        if controllerObserverInstalled { return }
        controllerObserverInstalled = true
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect, object: nil, queue: .main) { note in
            if let controller = note.object as? GCController {
                configure(controller)
            }
        }
    }

    private func controllerMove(by delta: Int) {
        let pref = visiblePrefController()
        if controllerInSettingsList, let pref {
            pref.prefMoveFocus(by: delta)
            return
        }
        controllerInSettingsList = false
        moveMenuFocus(by: delta)
    }

    private func controllerActivate() {
        let pref = visiblePrefController()
        if controllerInSettingsList, let pref {
            pref.prefActivateFocused()
            return
        }
        // A on the already-open Settings destination enters its list;
        // A anywhere else opens the focused sidebar destination.
        if let pref, menuFocusVisible, focusedMenuIndex == 2 {
            controllerInSettingsList = true
            pref.prefMoveFocus(by: 0)
            return
        }
        activateMenuFocus()
    }

    @objc func selectAccount(_ sender: UIButton?) {
        let vc = AccountListViewController()
        vc.whenDelete = { name in
            if
               name == (getPrefObject("internal.selected_account") as? String) {
                BaseAuthenticator.current = nil
                setPrefObject("internal.selected_account", "")
                self.updateAccountInfo()
            }
        }
        vc.whenItemSelected = {
            setPrefObject("internal.selected_account",
                          BaseAuthenticator.current?.authData?["username"])
            self.updateAccountInfo()
            if sender !== self.accountButton {
                // Called from the play button, so call back to continue
                sender?.sendActions(for: .primaryActionTriggered)
            }
        }
        vc.modalPresentationStyle = .popover
        vc.preferredContentSize = CGSize(width: 350, height: 250)

        let popoverController = vc.popoverPresentationController
        popoverController?.sourceView = sender
        popoverController?.sourceRect = sender?.bounds ?? .zero
        popoverController?.permittedArrowDirections = .any
        popoverController?.delegate = vc
        present(vc, animated: true, completion: nil)
    }

    @objc func updateAccountInfo() {
        let selected = BaseAuthenticator.current?.authData
        let size = contentNavigationController?.view.frame.size ?? .zero

        guard let selected else {
            if (size.width / 3) > 200 {
                accountButton?.setAttributedTitle(
                    NSAttributedString(string:
                        localize("login.option.select", nil)), for: .normal)
            } else {
                accountButton?.setAttributedTitle(
                    NSAttributedString(string: ""), for: .normal)
            }
            accountButton?.setImage(UIImage(named: "DefaultAccount"), for: .normal)
            accountButton?.sizeToFit()
            return
        }

        // Remove the prefix "Demo." if there is
        let username = selected["username"] as? String ?? ""
        let isDemo = username.hasPrefix("Demo.")
        let title = NSMutableAttributedString(
            string: String(username.dropFirst(isDemo ? 5 : 0)))

        // Check if we're switching between demo and full mode
        let shouldUpdateProfiles = (getenv("DEMO_LOCK") != nil) != isDemo

        // Reset states
        unsetenv("DEMO_LOCK")
        let ameHome = getenv("AME_HOME").map { String(cString: $0) } ?? ""
        setenv("GAME_DIR",
               "\(ameHome)/Library/Application Support/minecraft", 1)

        let subtitleText: String
        if isDemo {
            subtitleText = localize("login.option.demo", nil)
            setenv("DEMO_LOCK", "1", 1)
            setenv("GAME_DIR", "\(ameHome)/.demo", 1)
        } else if selected["xboxGamertag"] == nil {
            subtitleText = localize("login.option.local", nil)
        } else {
            // Display the Xbox gamertag for online accounts
            subtitleText = selected["xboxGamertag"] as? String ?? ""
        }

        let subtitle = NSAttributedString(
            string: subtitleText,
            attributes: [.font: UIFont.systemFont(ofSize: 12)])
        title.append(NSAttributedString(string: "\n", attributes: nil))
        title.append(subtitle)

        if (size.width / 3) > 200 {
            accountButton?.setAttributedTitle(title, for: .normal)
        } else {
            accountButton?.setAttributedTitle(
                NSAttributedString(string: ""), for: .normal)
        }

        let url = URL(string: (selected["profilePicURL"] as? String ?? "")
            .replacingOccurrences(of: "\\/", with: "/"))
        let placeholder = UIImage(named: "DefaultAccount")
        accountButton?.setImageFor(.normal, with: url,
                                   placeholderImage: placeholder)
        accountButton?.imageView?.setImageWith(url,
                                               placeholderImage: placeholder)
        accountButton?.sizeToFit()

        // Update profiles and local version list if needed
        if shouldUpdateProfiles {
            contentNavigationController?.fetchLocalVersionList()
            _ = contentNavigationController?
                .perform(NSSelectorFromString("reloadProfileList"))
        }

        // Update tableView whenever we have
        if let tableVC = contentNavigationController?.viewControllers.last
            as? UITableViewController {
            tableVC.tableView.reloadData()
        }
    }

    @objc func displayProgress(_ status: String?) {
        statusGeneration += 1
        let generation = statusGeneration
        if status == nil {
            // Finished: drop the spinner item entirely (no empty circle) and
            // clear the status text after a few seconds so it does not sit
            // clipped in the bottom bar for the whole session.
            statusIndicator?.stopAnimating()
            toolbarItems = (statusLabel?.text?.count ?? 0) > 0
                ? [statusLabelItem!] : []
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                if generation != self.statusGeneration { return }
                self.statusLabel?.text = nil
                self.toolbarItems = []
            }
        } else {
            let maxWidth = min(260.0, max(140.0, view.bounds.size.width - 140.0))
            statusLabel?.frame = CGRect(x: 0, y: 0, width: maxWidth, height: 36)
            statusLabel?.text = status
            statusIndicator?.startAnimating()
            toolbarItems = [statusIndicatorItem!, statusLabelItem!]
        }
    }


    @objc func collectDiagnosticReportItems() -> [URL] {
        let fm = FileManager.default
        guard let homeEnv = getenv("AME_HOME"), homeEnv.pointee != 0 else {
            return []
        }
        let home = String(cString: homeEnv)
        var items: [URL] = []

        for name in ["latestlog.txt", "latestlog.old.txt", "mobilegl.log"] {
            let path = (home as NSString).appendingPathComponent(name)
            if fm.fileExists(atPath: path) {
                items.append(URL(fileURLWithPath: path))
            }
        }

        let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: home),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles],
            errorHandler: nil)
        var hsErrFound = 0
        let skipDirNames: Set<String> = [
            "versions", "libraries", "assets", "java_runtimes"]
        if let enumerator {
            for case let url as URL in enumerator {
                var isDir: AnyObject?
                _ = try? (url as NSURL).getResourceValue(
                    &isDir, forKey: .isDirectoryKey)
                let name = url.lastPathComponent
                if ((isDir as? NSNumber)?.boolValue ?? false)
                    && skipDirNames.contains(name) {
                    enumerator.skipDescendants()
                    continue
                }
                if !((isDir as? NSNumber)?.boolValue ?? false)
                    && name.hasPrefix("hs_err_pid")
                    && url.pathExtension == "log" {
                    items.append(url)
                    hsErrFound += 1
                    if hsErrFound >= 3 { break } // don't attach an unbounded number
                }
            }
        }

        var info = ""
        info += "Amethyst version: "
            + "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "(null)")"
            + "-\(AMConfigType)\n"
        info += "Commit: \(AMConfigCommit) (\(AMConfigBranch))\n"
        info += "Device: \(HostManager.GetModelName() ?? "(null)")\n"
        info += "OS: \(UIDevice.current.completeOSVersion)\n"
        let installType = getenv("AME_DETECTEDINST")
            .map { String(cString: $0) }
        info += "Install type: \(installType ?? "unknown")\n"
        info += "Renderer: "
            + "\(PLProfiles.resolveKey(forCurrentProfile: "renderer") ?? "(null)")\n"

        let infoPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("amethyst_diagnostic_info.txt")
        do {
            try info.write(toFile: infoPath, atomically: true,
                           encoding: .utf8)
            items.append(URL(fileURLWithPath: infoPath))
        } catch {
            NSLog("[LauncherMenuViewController] Failed to write diagnostic info file: %@",
                  error as NSError)
        }

        return items
    }
}

// Identity of the gamepad handler installed by setupControllerNavigation,
// kept on the pad itself exactly like the original associated object.
private final class AMELauncherPadHandlerBox {
    var enabled = true
    var previous: GCExtendedGamepadValueChangedHandler?
}

private var ameLauncherPadHandlerKey: UInt8 = 0
