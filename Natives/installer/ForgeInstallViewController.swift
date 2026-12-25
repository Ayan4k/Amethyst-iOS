import UIKit

// Swift port of ForgeInstallViewController.m. Same layout, order, strings
// and behaviour; no redesign. AFNetworking, DownloadSpeedTracker,
// LauncherNavigationController and the C helpers localize/showDialog/
// debugLogEnabled are used as-is through the bridging header. The private
// WFWorkflowProgressView is loaded by name exactly as before.

private class ForgeVersionCell: UITableViewCell {
    let versionLabel = UILabel()
    let subtitleLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        versionLabel.font = .systemFont(ofSize: 16, weight: .medium)
        versionLabel.translatesAutoresizingMaskIntoConstraints = false
        versionLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(versionLabel)

        subtitleLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.numberOfLines = 1
        subtitleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(subtitleLabel)

        accessoryType = .disclosureIndicator

        NSLayoutConstraint.activate([
            versionLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            versionLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            versionLabel.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -16),
        ])

        NSLayoutConstraint.activate([
            subtitleLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            subtitleLabel.topAnchor.constraint(equalTo: versionLabel.bottomAnchor, constant: 2),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -16),
            subtitleLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private class MinecraftVersionHeaderView: UITableViewHeaderFooterView {
    let titleLabel = UILabel()
    let chevronImageView = UIImageView(image: UIImage(systemName: "chevron.right"))
    let expandCollapseButton = UIButton(type: .system)

    var isExpanded = false {
        didSet {
            // Animate chevron rotation
            UIView.animate(withDuration: 0.3) { [self] in
                chevronImageView.transform = isExpanded
                    ? CGAffineTransform(rotationAngle: .pi / 2) : .identity
            }
        }
    }

    override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)

        let containerView = UIView()
        containerView.backgroundColor = .systemGroupedBackground
        containerView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(containerView)

        titleLabel.font = .boldSystemFont(ofSize: 18)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(titleLabel)

        chevronImageView.tintColor = .systemGray
        chevronImageView.translatesAutoresizingMaskIntoConstraints = false
        chevronImageView.contentMode = .scaleAspectFit
        containerView.addSubview(chevronImageView)

        expandCollapseButton.translatesAutoresizingMaskIntoConstraints = false
        expandCollapseButton.backgroundColor = .clear
        containerView.addSubview(expandCollapseButton)

        NSLayoutConstraint.activate([
            containerView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            containerView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            containerView.topAnchor.constraint(equalTo: contentView.topAnchor),
            containerView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 16),
            titleLabel.centerYAnchor.constraint(equalTo: containerView.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevronImageView.leadingAnchor, constant: -16),
        ])

        NSLayoutConstraint.activate([
            chevronImageView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -16),
            chevronImageView.centerYAnchor.constraint(equalTo: containerView.centerYAnchor),
            chevronImageView.widthAnchor.constraint(equalToConstant: 20),
            chevronImageView.heightAnchor.constraint(equalToConstant: 20),
        ])

        NSLayoutConstraint.activate([
            expandCollapseButton.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            expandCollapseButton.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
            expandCollapseButton.topAnchor.constraint(equalTo: containerView.topAnchor),
            expandCollapseButton.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@objc(ForgeInstallViewController)
class ForgeInstallViewController: UITableViewController, XMLParserDelegate, UISearchResultsUpdating {

    private var searchController: UISearchController!
    private var searchText: String?
    private var afManager: AFURLSessionManager?
    // WFWorkflowProgressView (private framework), held as its UIControl base.
    private var progressView: UIControl!
    private var downloadTracker: DownloadSpeedTracker?
    private var downloadDetailText: String?
    private var currentVendor = "Forge"

    private var endpoints: [String: [String: String]] = [:]
    private var visibilityList: [Bool] = []
    private var versionList: [String] = []
    private var forgeList: [[String]] = []
    private var filteredForgeList: [[String]] = []
    private var isVersionElement = false
    private var currentVersionValue = NSMutableString()
    private var currentDownloadIndexPath: IndexPath?
    private var isDataLoading = false
    private var isInstalling = false
    private let dataLock = NSLock()

    // Performance optimizations
    private var searchDebounceTimer: Timer?
    private var displayNameCache: [String: String] = [:]
    private var searchQueue: DispatchQueue!

    override func viewDidLoad() {
        super.viewDidLoad()

        if let navigationController {
            navigationController.navigationBar.isTranslucent = false
            let appearance = UINavigationBarAppearance()
            appearance.configureWithOpaqueBackground()
            appearance.backgroundColor = .systemBackground
            navigationController.navigationBar.standardAppearance = appearance
            navigationController.navigationBar.compactAppearance = appearance
            navigationController.navigationBar.scrollEdgeAppearance = appearance
        }

        if #available(iOS 15.0, *) {
            tableView.sectionHeaderTopPadding = 0
        }

        tableView.contentInsetAdjustmentBehavior = .automatic

        extendedLayoutIncludesOpaqueBars = false
        edgesForExtendedLayout = []

        tableView.register(ForgeVersionCell.self, forCellReuseIdentifier: "ForgeVersionCell")
        tableView.register(MinecraftVersionHeaderView.self, forHeaderFooterViewReuseIdentifier: "MinecraftVersionHeader")

        let segment = UISegmentedControl(items: ["Forge", "NeoForge"])
        segment.selectedSegmentIndex = 0
        segment.addTarget(self, action: #selector(segmentChanged(_:)), for: .valueChanged)
        navigationItem.titleView = segment
        currentVendor = "Forge"

        searchController = UISearchController(searchResultsController: nil)
        searchController.searchResultsUpdater = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.placeholder = "Search versions"
        navigationItem.searchController = searchController
        navigationItem.hidesSearchBarWhenScrolling = false
        if #available(iOS 16.0, *) {
            // Keep search stacked under the navigation bar. On iOS 26+ the
            // default placement floats it over the bottom of the list,
            // covering the last rows.
            navigationItem.preferredSearchBarPlacement = .stacked
        }
        // Belt and braces for the floating placement: let the last rows
        // scroll clear of anything overlaying the bottom of the list.
        var insets = tableView.contentInset
        insets.bottom = 88
        tableView.contentInset = insets
        tableView.verticalScrollIndicatorInsets = insets
        definesPresentationContext = true

        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(self, action: #selector(refreshVersions), for: .valueChanged)
        if let refreshControl {
            tableView.addSubview(refreshControl)
        }

        dlopen("/System/Library/PrivateFrameworks/WorkflowUIServices.framework/WorkflowUIServices", RTLD_GLOBAL)
        let progressClass = NSClassFromString("WFWorkflowProgressView") as! UIControl.Type
        progressView = progressClass.init(frame: CGRect(x: 0, y: 0, width: 30, height: 30))
        progressView.setValue(view.tintColor, forKey: "resolvedTintColor")
        progressView.addTarget(self, action: #selector(actionCancelDownload), for: .touchUpInside)

        endpoints = [
            "Forge": [
                "installer": "https://maven.minecraftforge.net/net/minecraftforge/forge/%1$@/forge-%1$@-installer.jar",
                "metadata": "https://maven.minecraftforge.net/net/minecraftforge/forge/maven-metadata.xml",
            ],
            "NeoForge": [
                "installer": "https://maven.neoforged.net/releases/net/neoforged/neoforge/%1$@/neoforge-%1$@-installer.jar",
                "metadata": "https://maven.neoforged.net/releases/net/neoforged/neoforge/maven-metadata.xml",
            ],
        ]

        visibilityList = []
        versionList = []
        forgeList = []
        filteredForgeList = []
        currentVersionValue = NSMutableString()
        isDataLoading = false

        displayNameCache = [:]
        searchQueue = DispatchQueue(label: "com.amethyst.forge.search")

        loadMetadataFromVendor("Forge")
    }

    deinit {
        searchDebounceTimer?.invalidate()
    }

    @objc func actionCancelDownload() {
        if isInstalling { return }

        if let currentDownloadIndexPath {
            resetCellAppearance(currentDownloadIndexPath)
            self.currentDownloadIndexPath = nil
        }

        afManager?.invalidateSession(cancelingTasks: true, resetSession: false)
        showDialog("Download Cancelled", "The download has been cancelled.")
    }

    @objc func resetCellAppearance(_ indexPath: IndexPath) {
        downloadDetailText = nil
        guard let cell = tableView.cellForRow(at: indexPath) else { return }

        cell.accessoryView = nil
        cell.accessoryType = .disclosureIndicator
        // Restore the version-type subtitle the download detail replaced.
        tableView.reloadRows(at: [indexPath], with: .none)
    }

    @objc func actionClose() {
        if isInstalling { return }
        navigationController?.dismiss(animated: true, completion: nil)
    }

    @objc func segmentChanged(_ segment: UISegmentedControl) {
        if isInstalling { return }
        searchDebounceTimer?.invalidate()
        searchDebounceTimer = nil

        if searchController.isActive {
            searchController.dismiss(animated: true, completion: nil)
        }

        let vendor = segment.titleForSegment(at: segment.selectedSegmentIndex) ?? ""
        currentVendor = vendor
        loadMetadataFromVendor(vendor)
    }

    @objc func refreshVersions() {
        if isInstalling {
            refreshControl?.endRefreshing()
            return
        }

        loadMetadataFromVendor(currentVendor)
    }

    @objc func loadMetadataFromVendor(_ vendor: String) {
        switchToLoadingState()

        isDataLoading = true

        dataLock.lock()
        visibilityList.removeAll()
        versionList.removeAll()
        forgeList.removeAll()
        filteredForgeList.removeAll()
        displayNameCache.removeAll()
        dataLock.unlock()

        DispatchQueue.main.async { [self] in
            tableView.reloadData()
        }

        DispatchQueue.global(qos: .default).async { [self] in
            let url = URL(string: endpoints[vendor]?["metadata"] ?? "")!
            let parser = XMLParser(contentsOf: url)!
            parser.delegate = self

            currentVersionValue = NSMutableString()

            if !parser.parse() {
                DispatchQueue.main.async { [self] in
                    isDataLoading = false
                    refreshControl?.endRefreshing()
                    showDialog(localize("Error", nil), parser.parserError?.localizedDescription)
                    actionClose()
                }
            }
        }
    }

    @objc func switchToLoadingState() {
        let indicator = UIActivityIndicatorView(style: .medium)
        navigationItem.rightBarButtonItem = UIBarButtonItem(customView: indicator)
        indicator.startAnimating()
        navigationController?.isModalInPresentation = true
    }

    @objc func switchToReadyState() {
        let indicator = navigationItem.rightBarButtonItem?.customView as? UIActivityIndicatorView
        indicator?.stopAnimating()
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(actionClose))
        navigationController?.isModalInPresentation = false
        refreshControl?.endRefreshing()
    }

    // MARK: - Search Results Updating

    func updateSearchResults(for searchController: UISearchController) {
        if isDataLoading {
            return
        }

        let searchText = searchController.searchBar.text

        searchDebounceTimer?.invalidate()

        searchDebounceTimer = Timer.scheduledTimer(timeInterval: 0.15,
                                                   target: self,
                                                   selector: #selector(performSearch(_:)),
                                                   userInfo: searchText,
                                                   repeats: false)
    }

    @objc func performSearch(_ timer: Timer) {
        let searchText = timer.userInfo as? String ?? ""
        self.searchText = searchText

        if searchText.isEmpty {
            dataLock.lock()
            filteredForgeList = forgeList.map { $0 }
            dataLock.unlock()

            DispatchQueue.main.async { [self] in
                tableView.reloadData()
            }
            return
        }

        searchQueue.async { [self] in
            dataLock.lock()

            let forgeListSnapshot = forgeList
            let vendor = currentVendor

            dataLock.unlock()

            var newFilteredList: [[String]] = []
            var sectionsWithResults = IndexSet()

            for i in 0..<forgeListSnapshot.count {
                let sectionVersions = forgeListSnapshot[i]
                var filteredSectionVersions: [String] = []

                for version in sectionVersions {
                    let displayName = getCachedDisplayName(version, forVendor: vendor)

                    if displayName.localizedCaseInsensitiveContains(searchText) {
                        filteredSectionVersions.append(version)
                    }
                }

                newFilteredList.append(filteredSectionVersions)

                if !filteredSectionVersions.isEmpty {
                    sectionsWithResults.insert(i)
                }
            }

            DispatchQueue.main.async { [self] in
                dataLock.lock()

                let oldFilteredList = filteredForgeList

                filteredForgeList = newFilteredList

                for idx in sectionsWithResults {
                    if idx < visibilityList.count {
                        visibilityList[idx] = true
                    }
                }

                dataLock.unlock()

                if !isFilteredList(oldFilteredList, equalTo: newFilteredList) {
                    tableView.reloadData()
                }
            }
        }
    }

    private func isFilteredList(_ list1: [[String]], equalTo list2: [[String]]) -> Bool {
        list1 == list2
    }

    @objc func getCachedDisplayName(_ version: String, forVendor vendor: String) -> String {
        let cacheKey = "\(vendor)_\(version)"

        if let cached = displayNameCache[cacheKey] {
            return cached
        }

        // Compute and cache
        let displayName = getDisplayName(version)
        displayNameCache[cacheKey] = displayName

        return displayName
    }

    // MARK: - Version Display Methods

    @objc func getDisplayName(_ version: String) -> String {
        if currentVendor == "NeoForge" {

            let mcVersion = extractMinecraftVersionFromNeoForgeVersion(version)

            if mcVersion != "Unknown" {

                if isSnapshotVersion(mcVersion) || mcVersion.contains("w") {
                    return "NeoForge \(version) (Snapshot \(mcVersion))"
                } else {
                    return "NeoForge \(version) (Minecraft \(mcVersion))"
                }
            } else {
                return "NeoForge \(version)"
            }
        } else {

            let mcVersion = extractMinecraftVersionFromForgeVersion(version)

            if let hyphen = version.firstIndex(of: "-"), mcVersion != "Unknown" {
                let forgeVersion = String(version[version.index(after: hyphen)...])

                if isSnapshotVersion(mcVersion) {
                    return "Forge \(forgeVersion) (Snapshot \(mcVersion))"
                } else {
                    return "Forge \(forgeVersion) (Minecraft \(mcVersion))"
                }
            } else {
                return version
            }
        }
    }

    @objc func extractMinecraftVersionFromForgeVersion(_ version: String) -> String {

        if let hyphen = version.firstIndex(of: "-") {
            let mcPortion = String(version[..<hyphen])

            if isSnapshotVersion(mcPortion) {
                return mcPortion
            }

            let mcRegex = try! NSRegularExpression(pattern: "^1\\.[0-9]+(\\.[0-9]+)?$", options: [])

            let fullRange = NSRange(location: 0, length: (mcPortion as NSString).length)
            if mcRegex.firstMatch(in: mcPortion, options: [], range: fullRange) != nil {
                return mcPortion
            }
        }

        return "Unknown"
    }

    @objc func extractMinecraftVersionFromNeoForgeVersion(_ version: String) -> String {
        /* NeoForge versioning: [MC version without 1.].[NeoForge version][-beta/alpha]
           Example: "21.4.114-beta" for Minecraft 1.21.4
           Special case: "0.25w14craftmine.5-beta" contains snapshot "25w14craftmine" */

        var cleanVersion = version
        if let hyphen = version.firstIndex(of: "-") {
            cleanVersion = String(version[..<hyphen])
        }

        let snapshotRegex = try! NSRegularExpression(pattern: "(\\d{2}w\\d{2}[a-z]*)", options: [.caseInsensitive])

        if let snapshotMatch = snapshotRegex.firstMatch(in: cleanVersion, options: [],
                                                        range: NSRange(location: 0, length: (cleanVersion as NSString).length)) {
            return (cleanVersion as NSString).substring(with: snapshotMatch.range)
        }

        let components = cleanVersion.components(separatedBy: ".")
        if components.count >= 2 {
            let majorComponent = components[0]
            let minorComponent = components[1]

            if isNumeric(majorComponent) && isNumeric(minorComponent) {
                // NeoForge drops the leading "1." of the Minecraft version it is built for:
                // 21.4.114 is Minecraft 1.21.4, but 26.4.0.13 is Minecraft 26.4, whose own id has
                // no leading "1." any more.
                if (Int(majorComponent) ?? 0) >= 26 {
                    return "\(majorComponent).\(minorComponent)"
                }
                return "1.\(majorComponent).\(minorComponent)"
            }
        }

        let versionRegex = try! NSRegularExpression(pattern: "(\\d+\\.\\d+)", options: [])

        if let match = versionRegex.firstMatch(in: version, options: [],
                                               range: NSRange(location: 0, length: (version as NSString).length)) {
            let extractedPart = (version as NSString).substring(with: match.range)
            return "1.\(extractedPart)"
        }

        return "Unknown"
    }

    @objc func isSnapshotVersion(_ version: String) -> Bool {
        if version.isEmpty { return false }
        let regex = try! NSRegularExpression(pattern: "(?i)^\\d{2}w\\d{2}[a-z]$", options: [])
        let fullRange = NSRange(location: 0, length: (version as NSString).length)
        return regex.firstMatch(in: version, options: [], range: fullRange) != nil
    }

    @objc func getColorForVersionType(_ version: String) -> UIColor {
        if version.contains("recommended") {
            return .systemGreen
        } else if version.contains("beta") || version.contains("-beta") {
            return .systemOrange
        } else if version.contains("alpha") || version.contains("-alpha") {
            return .systemRed
        } else {
            return .systemBlue // Release version
        }
    }

    @objc func getLabelForVersionType(_ version: String) -> String {
        if version.contains("recommended") {
            return "Recommended"
        } else if version.contains("beta") || version.contains("-beta") {
            return "Beta"
        } else if version.contains("alpha") || version.contains("-alpha") {
            return "Alpha"
        } else {
            return "Release"
        }
    }

    @objc func isNumeric(_ string: String?) -> Bool {
        guard let string, !string.isEmpty else { return false }

        let nonNumbers = CharacterSet.decimalDigits.inverted
        return string.rangeOfCharacter(from: nonNumbers) == nil
    }

    // MARK: - UITableViewDataSource

    override func numberOfSections(in tableView: UITableView) -> Int {

        if isDataLoading {
            return 0
        }

        dataLock.lock()
        let count = versionList.count
        dataLock.unlock()

        return count
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {

        if isDataLoading {
            return 0
        }

        dataLock.lock()

        if section >= visibilityList.count {
            dataLock.unlock()
            return 0
        }

        var rows = 0

        if visibilityList[section] {

            if searchController.isActive {
                if section < filteredForgeList.count {
                    rows = filteredForgeList[section].count
                }
            } else {
                if section < forgeList.count {
                    rows = forgeList[section].count
                }
            }
        }

        dataLock.unlock()
        return rows
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let headerView = tableView.dequeueReusableHeaderFooterView(withIdentifier: "MinecraftVersionHeader") as! MinecraftVersionHeaderView

        if isDataLoading {
            headerView.titleLabel.text = "Loading..."
            headerView.isExpanded = false
            headerView.expandCollapseButton.tag = section
            headerView.expandCollapseButton.removeTarget(nil, action: nil, for: .touchUpInside)
            return headerView
        }

        dataLock.lock()

        if section >= versionList.count || versionList.isEmpty {
            dataLock.unlock()

            headerView.titleLabel.text = "Loading..."
            headerView.isExpanded = false
            headerView.expandCollapseButton.tag = section

            headerView.expandCollapseButton.removeTarget(nil, action: nil, for: .touchUpInside)
            return headerView
        }

        let mcVersion = versionList[section]
        headerView.titleLabel.text = "Minecraft \(mcVersion)"

        if section < visibilityList.count {
            headerView.isExpanded = visibilityList[section]
        } else {
            headerView.isExpanded = false
        }

        dataLock.unlock()

        headerView.expandCollapseButton.tag = section

        headerView.expandCollapseButton.addTarget(self, action: #selector(toggleSection(_:)), for: .touchUpInside)

        return headerView
    }

    @objc func toggleSection(_ sender: UIButton) {

        if isDataLoading {
            return
        }

        let section = sender.tag

        dataLock.lock()

        if section >= 0 && section < visibilityList.count && versionList.count > section {

            visibilityList[section] = !visibilityList[section]

            dataLock.unlock()

            tableView.reloadSections(IndexSet(integer: section), with: .fade)
        } else {
            dataLock.unlock()
        }
    }

    override func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        44.0
    }

    override func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        50.0
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "ForgeVersionCell", for: indexPath) as! ForgeVersionCell

        if isDataLoading {
            cell.versionLabel.text = "Loading..."
            cell.subtitleLabel.text = ""
            cell.accessoryType = .none
            return cell
        }

        dataLock.lock()

        let outOfBounds: Bool
        if searchController.isActive {
            outOfBounds = (indexPath.section >= filteredForgeList.count ||
                          (indexPath.section < filteredForgeList.count &&
                           indexPath.row >= filteredForgeList[indexPath.section].count))
        } else {
            outOfBounds = (indexPath.section >= forgeList.count ||
                          (indexPath.section < forgeList.count &&
                           indexPath.row >= forgeList[indexPath.section].count))
        }

        if outOfBounds {
            dataLock.unlock()
            cell.versionLabel.text = "Loading..."
            cell.subtitleLabel.text = ""
            cell.accessoryType = .none
            return cell
        }

        let version = searchController.isActive
            ? filteredForgeList[indexPath.section][indexPath.row]
            : forgeList[indexPath.section][indexPath.row]

        let vendor = currentVendor

        dataLock.unlock()

        // Use cached display name for better performance
        let displayName = getCachedDisplayName(version, forVendor: vendor)
        cell.versionLabel.text = displayName

        let typeLabel = getLabelForVersionType(version)
        let typeColor = getColorForVersionType(version)
        cell.subtitleLabel.text = typeLabel
        cell.subtitleLabel.textColor = typeColor

        cell.accessoryType = .disclosureIndicator

        if !isInstalling && !(downloadDetailText?.isEmpty ?? true) && indexPath == currentDownloadIndexPath {
            // Installer jar is downloading: percent/bytes/speed/ETA.
            cell.subtitleLabel.text = downloadDetailText
            cell.subtitleLabel.textColor = .secondaryLabel
            cell.accessoryView = progressView
            cell.accessoryType = .none
        } else if isInstalling && indexPath == currentDownloadIndexPath {
            cell.subtitleLabel.text = "Installing in the background…"
            cell.subtitleLabel.textColor = .secondaryLabel
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            cell.accessoryView = spinner
            cell.accessoryType = .none
        }

        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)

        if isDataLoading || isInstalling {
            return
        }

        dataLock.lock()

        let outOfBounds: Bool
        if searchController.isActive {
            outOfBounds = (indexPath.section >= filteredForgeList.count ||
                          (indexPath.section < filteredForgeList.count &&
                           indexPath.row >= filteredForgeList[indexPath.section].count))
        } else {
            outOfBounds = (indexPath.section >= forgeList.count ||
                          (indexPath.section < forgeList.count &&
                           indexPath.row >= forgeList[indexPath.section].count))
        }

        if outOfBounds {
            dataLock.unlock()
            return
        }

        let versionString = searchController.isActive
            ? filteredForgeList[indexPath.section][indexPath.row]
            : forgeList[indexPath.section][indexPath.row]

        // Sections are keyed by Minecraft version for both vendors; the headless
        // installer needs it to pick a Java runtime for the target game.
        let minecraftVersion: String? = indexPath.section < versionList.count
            ? versionList[indexPath.section] : nil

        dataLock.unlock()

        currentDownloadIndexPath = indexPath

        tableView.allowsSelection = false
        switchToLoadingState()
        progressView.setValue(NSNumber(value: 0.0), forKey: "fractionCompleted")

        let cell = tableView.cellForRow(at: indexPath) as? ForgeVersionCell
        cell?.accessoryView = progressView
        cell?.accessoryType = UITableViewCell.AccessoryType.none

        let jarURL = String(format: endpoints[currentVendor]?["installer"] ?? "", versionString)
        let outPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("tmp.jar")
        if debugLogEnabled {
            NSLog("[%@ Installer] Downloading %@", currentVendor, jarURL)
        }

        afManager = AFURLSessionManager()
        let request = URLRequest(url: URL(string: jarURL)!)
        downloadTracker = DownloadSpeedTracker()
        downloadDetailText = nil
        let downloadTask = afManager!.downloadTask(with: request, progress: { [self] progress in
            DispatchQueue.main.async { [self] in
                progressView.setValue(NSNumber(value: progress.fractionCompleted), forKey: "fractionCompleted")
                let detail = downloadTracker?.detail(forCompleted: progress.completedUnitCount, total: progress.totalUnitCount)
                if let detail, !detail.isEmpty && detail != downloadDetailText {
                    downloadDetailText = detail
                    let downloadingCell = tableView.cellForRow(at: currentDownloadIndexPath!) as? ForgeVersionCell
                    downloadingCell?.subtitleLabel.text = detail
                    downloadingCell?.subtitleLabel.textColor = .secondaryLabel
                }
            }
        }, destination: { _, _ in
            try? FileManager.default.removeItem(atPath: outPath)
            return URL(fileURLWithPath: outPath)
        }, completionHandler: { [self] _, _, error in
            DispatchQueue.main.async { [self] in
                if let error {
                    tableView.allowsSelection = true
                    resetCellAppearance(indexPath)
                    currentDownloadIndexPath = nil
                    if (error as NSError).code != NSURLErrorCancelled {
                        if debugLogEnabled { NSLog("Error: %@", error as NSError) }
                        showDialog(localize("Error", nil), error.localizedDescription)
                    }
                    switchToReadyState()
                    return
                }

                // Like Fabric, installation stays inside the launcher: no Java
                // GUI window opens. The cell shows progress while the official
                // installer runs headless in the background.
                isInstalling = true
                tableView.allowsSelection = false
                navigationController?.isModalInPresentation = true
                (navigationItem.titleView as? UISegmentedControl)?.isEnabled = false
                searchController.searchBar.isUserInteractionEnabled = false
                tableView.reloadRows(at: [indexPath], with: .none)

                let navVC = ((presentingViewController as? UISplitViewController)?.viewControllers[1]) as? LauncherNavigationController
                let vendor = currentVendor
                navVC?.installForgeHeadless(withPath: outPath, vendor: vendor,
                                            minecraftVersion: minecraftVersion ?? "", presenter: self) { [self] success, message in
                    isInstalling = false
                    tableView.allowsSelection = true
                    navigationController?.isModalInPresentation = false
                    (navigationItem.titleView as? UISegmentedControl)?.isEnabled = true
                    searchController.searchBar.isUserInteractionEnabled = true
                    resetCellAppearance(indexPath)
                    currentDownloadIndexPath = nil
                    switchToReadyState()
                    tableView.reloadRows(at: [indexPath], with: .none)
                    if success {
                        // A restart is required before playing (the installer
                        // JVM stays alive in this process), so OK closes the
                        // app instead of leaving the player to do it manually.
                        let alert = UIAlertController(title: "Installation Complete",
                                                      message: message,
                                                      preferredStyle: .alert)
                        alert.addAction(UIAlertAction(title: localize("OK", nil), style: .default) { _ in
                            exit(0)
                        })
                        present(alert, animated: true, completion: nil)
                    } else {
                        showDialog("Installation Failed", message)
                    }
                }
            }
        })

        DispatchQueue.global(qos: .default).async {
            downloadTask.resume()
        }
    }

    @objc func addVersionToList(_ version: String) {
        if version.isEmpty {
            return
        }

        dataLock.lock()
        defer { dataLock.unlock() }

        if currentVendor == "NeoForge" {
            let skipPatterns = [
                "sources", "userdev", "javadoc", "universal", "slim",
                "-javadoc", "-sources", "-all", "-changelog",
                "-installer-win", "-mdk",
            ]

            for pattern in skipPatterns {
                if version.contains(pattern) {
                    NSLog("[ForgeInstall] Skipping problematic NeoForge version: %@", version)
                    return
                }
            }

            let minecraftVersion = extractMinecraftVersionFromNeoForgeVersion(version)

            if minecraftVersion == "Unknown" {
                NSLog("[ForgeInstall] Skipping NeoForge version with unknown MC version: %@", version)
                return
            }

            var sectionIndex = versionList.firstIndex(of: minecraftVersion)

            if sectionIndex == nil {
                versionList.append(minecraftVersion)
                visibilityList.append(false) // Start collapsed
                forgeList.append([])
                sectionIndex = versionList.count - 1
            }

            if !forgeList[sectionIndex!].contains(version) {
                forgeList[sectionIndex!].append(version)
                NSLog("[ForgeInstall] Added NeoForge %@ to %@ section", version, minecraftVersion)
            }
        } else {
            if !version.contains("-") {
                NSLog("[ForgeInstall] Skipping invalid Forge version format: %@", version)
                return
            }

            let skipPatterns = [
                "mdk", "userdev", "javadoc", "src", "sources", "universal",
                "-all", "-changelog", "-client", "-server", "-launcher",
            ]

            for pattern in skipPatterns {
                if version.contains(pattern) {
                    NSLog("[ForgeInstall] Skipping problematic Forge version: %@", version)
                    return
                }
            }

            guard let hyphen = version.firstIndex(of: "-") else {
                return
            }

            let minecraftVersion = String(version[..<hyphen])

            var sectionIndex = versionList.firstIndex(of: minecraftVersion)

            if sectionIndex == nil {
                versionList.append(minecraftVersion)
                visibilityList.append(false)
                forgeList.append([])
                sectionIndex = versionList.count - 1
            }

            if !forgeList[sectionIndex!].contains(version) {
                forgeList[sectionIndex!].append(version)
                NSLog("[ForgeInstall] Added Forge %@ to %@ section", version, minecraftVersion)
            }
        }
    }

    // MARK: - NSXMLParserDelegate

    func parserDidEndDocument(_ parser: XMLParser) {
        DispatchQueue.main.async { [self] in

            dataLock.lock()

            let vendor = currentVendor

            var indices = Array(0..<versionList.count)
            indices.sort { a, b in
                let va = versionList[a]
                let vb = versionList[b]
                let vaIsSnapshot = isSnapshotVersion(va)
                let vbIsSnapshot = isSnapshotVersion(vb)
                if vaIsSnapshot != vbIsSnapshot {

                }
                if vaIsSnapshot && vbIsSnapshot {

                }

                let pa = va.components(separatedBy: ".")
                let pb = vb.components(separatedBy: ".")
                // Compare every component, major first. Minecraft ids used to be 1.x.y and are now
                // 26.x, so comparing only the minor component buried 26.4 down among the 1.4.x
                // sections and left the newest version off the top of the list.
                let aMajor = pa.count > 0 ? Int(pa[0]) ?? 0 : 0
                let bMajor = pb.count > 0 ? Int(pb[0]) ?? 0 : 0
                if aMajor != bMajor { return aMajor > bMajor }
                let aMinor = pa.count > 1 ? Int(pa[1]) ?? 0 : 0
                let bMinor = pb.count > 1 ? Int(pb[1]) ?? 0 : 0
                if aMinor != bMinor { return aMinor > bMinor }
                let aPatch = pa.count > 2 ? Int(pa[2]) ?? 0 : 0
                let bPatch = pb.count > 2 ? Int(pb[2]) ?? 0 : 0
                if aPatch != bPatch { return aPatch > bPatch }
                return false
            }

            visibilityList = indices.map { visibilityList[$0] }
            versionList = indices.map { versionList[$0] }
            forgeList = indices.map { forgeList[$0] }

            for section in forgeList.indices {
                forgeList[section].sort { lhs, rhs in
                    if vendor == "Forge" {

                        let lv = lhs.firstIndex(of: "-").map { String(lhs[lhs.index(after: $0)...]) } ?? lhs
                        let rv = rhs.firstIndex(of: "-").map { String(rhs[rhs.index(after: $0)...]) } ?? rhs
                        let lp = lv.components(separatedBy: ".")
                        let rp = rv.components(separatedBy: ".")
                        let lA = lp.count > 0 ? Int(lp[0]) ?? 0 : 0
                        let rA = rp.count > 0 ? Int(rp[0]) ?? 0 : 0
                        if lA != rA { return lA > rA }
                        let lB = lp.count > 1 ? Int(lp[1]) ?? 0 : 0
                        let rB = rp.count > 1 ? Int(rp[1]) ?? 0 : 0
                        if lB != rB { return lB > rB }
                        let lC = lp.count > 2 ? Int(lp[2]) ?? 0 : 0
                        let rC = rp.count > 2 ? Int(rp[2]) ?? 0 : 0
                        if lC != rC { return lC > rC }
                        return false
                    } else {

                        // lBeta/rBeta were computed but unused in the original.
                        let lClean = lhs.replacingOccurrences(of: "-beta", with: "")
                        let rClean = rhs.replacingOccurrences(of: "-beta", with: "")
                        let lc = lClean.components(separatedBy: ".")
                        let rc = rClean.components(separatedBy: ".")
                        let lBuild = lc.count > 2 ? Int(lc[2]) ?? 0 : 0
                        let rBuild = rc.count > 2 ? Int(rc[2]) ?? 0 : 0
                        if lBuild != rBuild { return lBuild > rBuild }

                        return false
                    }
                }
            }

            filteredForgeList = forgeList.map { $0 }

            dataLock.unlock()

            isDataLoading = false

            switchToReadyState()
            tableView.reloadData()

            if !versionList.isEmpty {
                tableView.setContentOffset(.zero, animated: true)
            }
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        isVersionElement = elementName == "version"
        if isVersionElement {
            currentVersionValue.setString("")
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if isVersionElement {
            currentVersionValue.append(string)
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "version" {
            let versionString = (currentVersionValue as String).trimmingCharacters(in: .whitespacesAndNewlines)
            if !versionString.isEmpty {
                addVersionToList(versionString)
            }
            isVersionElement = false
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        DispatchQueue.main.async { [self] in
            isDataLoading = false

            refreshControl?.endRefreshing()
            showDialog("Error Loading Versions", parseError.localizedDescription)
            switchToReadyState()
        }
    }
}
