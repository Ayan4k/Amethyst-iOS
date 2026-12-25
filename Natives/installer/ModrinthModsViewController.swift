import UIKit

// Swift port of ModrinthModsViewController.m. Same layout, order, strings
// and behaviour; no redesign. Modrinth/CurseForge search, filters,
// installed-content management and installs go through the existing
// modpack APIs (ModpackAPI/ModrinthAPI/CurseForgeAPI/ModrinthSearchFilters/
// ModrinthModInstallation/InstalledModsManager) as-is via the bridging
// header, as do PLProfiles, DownloadSpeedTracker, AFNetworking image
// loading and the C helpers localize/getPrefObject/getPrefBool/setPrefBool/
// openLink.

private extension NSDictionary {
    func string(_ key: String) -> String? { self[key] as? String }
    func dict(_ key: String) -> NSDictionary? { self[key] as? NSDictionary }
    func bool(_ key: String) -> Bool { (self[key] as? NSNumber)?.boolValue ?? false }
}

private class ModrinthIconView: UIImageView {
    // webp/avif are in the replacement image serializer defaults now.
}

private class ModrinthModCell: UITableViewCell {
    let modIconView = ModrinthIconView()
    let modTitleLabel = UILabel()
    let modAuthorLabel = UILabel()
    let modDescriptionLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: .default, reuseIdentifier: reuseIdentifier)
        accessoryType = .disclosureIndicator
        contentView.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)

        modIconView.translatesAutoresizingMaskIntoConstraints = false
        modIconView.contentMode = .scaleAspectFit
        modIconView.clipsToBounds = true
        modIconView.layer.cornerRadius = 6
        modIconView.backgroundColor = .secondarySystemBackground
        modIconView.tintColor = .secondaryLabel
        contentView.addSubview(modIconView)

        modTitleLabel.font = .preferredFont(forTextStyle: .headline)
        modAuthorLabel.font = .preferredFont(forTextStyle: .caption1)
        modAuthorLabel.textColor = .secondaryLabel
        modDescriptionLabel.font = .preferredFont(forTextStyle: .footnote)
        modDescriptionLabel.textColor = .secondaryLabel
        for label in [modTitleLabel, modAuthorLabel, modDescriptionLabel] {
            label.numberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            label.adjustsFontForContentSizeCategory = true
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        let text = UIStackView(arrangedSubviews: [modTitleLabel, modAuthorLabel, modDescriptionLabel])
        text.axis = .vertical
        text.spacing = 2
        text.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(text)

        let margins = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            modIconView.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            modIconView.topAnchor.constraint(equalTo: margins.topAnchor),
            modIconView.widthAnchor.constraint(equalToConstant: 44),
            modIconView.heightAnchor.constraint(equalToConstant: 44),
            modIconView.bottomAnchor.constraint(lessThanOrEqualTo: margins.bottomAnchor),
            text.leadingAnchor.constraint(equalTo: modIconView.trailingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            text.topAnchor.constraint(equalTo: margins.topAnchor),
            text.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
        ])
        separatorInset = UIEdgeInsets(top: 0, left: 68, bottom: 0, right: 0)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        modIconView.cancelImageDownloadTask()
        modIconView.image = nil
    }

    func configure(withProject project: NSDictionary) {
        modTitleLabel.text = project.string("title")
        modAuthorLabel.text = project.string("author")
        modAuthorLabel.isHidden = !(modAuthorLabel.text?.isEmpty == false)
        modDescriptionLabel.text = project.string("description")
        modDescriptionLabel.isHidden = !(modDescriptionLabel.text?.isEmpty == false)
        accessibilityLabel = [modTitleLabel.text ?? "", modAuthorLabel.text ?? "", modDescriptionLabel.text ?? ""]
            .joined(separator: ". ")

        modIconView.cancelImageDownloadTask()
        let placeholder = UIImage(named: "DefaultProfile") ?? UIImage(systemName: "cube.box")
        modIconView.image = placeholder
        if let iconURL = project.string("imageUrl"), !iconURL.isEmpty, let url = URL(string: iconURL) {
            modIconView.setImageWith(url, placeholderImage: placeholder)
        }
    }
}

private func MRLoaderTitle(_ loader: String?) -> String {
    let names = ["fabric": "Fabric", "quilt": "Quilt", "forge": "Forge", "neoforge": "NeoForge",
                 "liteloader": "LiteLoader", "rift": "Rift"]
    return loader.flatMap { names[$0] } ?? localize("mods.filter.any", nil)
}

private func ContentAPI(_ provider: String?) -> ModpackAPI {
    provider == "curseforge" ? CurseForgeAPI() : ModrinthAPI()
}

private func ContentProviderTitle(_ provider: String?) -> String {
    provider == "curseforge" ? "CurseForge" : "Modrinth"
}

private func ContentFolder(_ type: String?) -> String {
    ["mod": "mods", "resourcepack": "resourcepacks", "shader": "shaderpacks"][type ?? ""] ?? "mods"
}

private func MRFilterSummary(_ filters: NSDictionary) -> String {
    let game = filters.string("mcVersion")?.isEmpty == false
        ? filters.string("mcVersion")! : localize("mods.filter.any", nil)
    if ModrinthSearchFilters.contentType(forFilters: filters as! [AnyHashable: Any]) != "mod" {
        return "Minecraft " + game
    }
    return String(format: "Minecraft %@ · %@", game, MRLoaderTitle(filters.string("loader")))
}

private func MRCategoryTitle(_ category: String) -> String {
    let key = "mods.category." + category
    let title = localize(key, nil)
    return title == key
        ? category.replacingOccurrences(of: "-", with: " ").capitalized
        : title
}

private func MRCategorySymbol(_ category: String) -> String {
    let symbols = ["adventure": "safari", "cursed": "ant", "decoration": "house",
                   "economy": "dollarsign.circle", "equipment": "shield", "food": "leaf",
                   "game-mechanics": "slider.horizontal.3", "library": "books.vertical",
                   "magic": "wand.and.stars", "management": "server.rack", "minigame": "flag",
                   "mobs": "pawprint", "optimization": "bolt", "social": "person.2",
                   "storage": "archivebox", "technology": "cpu", "transportation": "tram",
                   "utility": "wrench.and.screwdriver", "worldgen": "globe", "combat": "shield",
                   "modded": "puzzlepiece", "realistic": "camera", "simplistic": "square",
                   "themed": "paintpalette", "tweaks": "slider.horizontal.3",
                   "vanilla-like": "leaf", "cartoon": "pencil", "fantasy": "wand.and.stars",
                   "semi-realistic": "camera.filters"]
    return symbols[category] ?? "tag"
}

private class ModrinthCategoriesViewController: UITableViewController {
    var categories: [String]?
    var records: [NSDictionary]?
    var provider: String?
    var contentType: String?
    var selectedCategories = NSMutableSet()
    var error: Error?
    var loading = false
    var catalogLoaded: (([NSDictionary]) -> Void)?
    var selectionApplied: (([String]) -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = localize("mods.filter.categories", nil)
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 44
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancel))
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(apply))
        if categories == nil { loadCategories() }
    }

    @objc func cancel() { dismiss(animated: true, completion: nil) }

    @objc func apply() {
        selectionApplied?((selectedCategories.allObjects as? [String] ?? []).sorted())
        dismiss(animated: true, completion: nil)
    }

    func loadCategories() {
        if loading { return }
        loading = true
        error = nil
        tableView.reloadData()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let api = ContentAPI(provider)
            let records = api.categories(forContentType: contentType ?? "mod")
            let categories = records?.compactMap { $0.string("id") }
            let error = api.lastError
            DispatchQueue.main.async { [self] in
                loading = false
                self.categories = categories
                self.records = records
                self.error = error
                if let records { catalogLoaded?(records) }
                tableView.reloadData()
            }
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? 1 : max(1, categories?.count ?? 0)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 1
            ? localize(provider == "curseforge" ? "content.categories.curseforge_help" : "mods.filter.categories_help", nil)
            : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.textLabel?.font = .preferredFont(forTextStyle: .body)
        cell.textLabel?.adjustsFontForContentSizeCategory = true
        cell.detailTextLabel?.numberOfLines = 0
        var selected = false
        if indexPath.section == 0 {
            cell.textLabel?.text = localize("mods.filter.categories_all", nil)
            cell.imageView?.image = UIImage(systemName: "line.3.horizontal.decrease.circle")
            selected = selectedCategories.count == 0
        } else if let categories, !categories.isEmpty {
            let category = categories[indexPath.row]
            let record = records?[indexPath.row] ?? NSDictionary()
            cell.textLabel?.text = record.string("name")?.isEmpty == false
                ? record.string("name") : MRCategoryTitle(record.string("slug") ?? category)
            cell.imageView?.image = UIImage(systemName: MRCategorySymbol(record.string("slug") ?? category))
                ?? UIImage(systemName: "tag")
            selected = selectedCategories.contains(category)
        } else {
            cell.textLabel?.text = localize(loading ? "mods.loading" : error != nil ? "mods.retry" : "mods.filter.categories_empty", nil)
            cell.detailTextLabel?.text = error?.localizedDescription
            cell.selectionStyle = error != nil ? .default : .none
        }
        cell.imageView?.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        cell.imageView?.tintColor = selected ? .systemBlue : .secondaryLabel
        cell.accessoryType = selected ? .checkmark : .none
        cell.accessibilityTraits = [.button, selected ? .selected : []]
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 0 {
            selectedCategories.removeAllObjects()
        } else if let categories, !categories.isEmpty {
            let category = categories[indexPath.row]
            if selectedCategories.contains(category) {
                selectedCategories.remove(category)
            } else if provider != "curseforge" || selectedCategories.count < 10 {
                selectedCategories.add(category)
            }
        } else if error != nil {
            loadCategories()
            return
        }
        tableView.reloadData()
    }
}

private class ModrinthDownloadCell: UITableViewCell {
    let title = UILabel()
    let summary = UILabel()
    let downloadProgress = UIProgressView()

    init() {
        super.init(style: .default, reuseIdentifier: nil)
        title.font = .preferredFont(forTextStyle: .subheadline)
        summary.font = UIFontMetrics(forTextStyle: .footnote)
            .scaledFont(for: .monospacedDigitSystemFont(ofSize: 13, weight: .regular))
        summary.textColor = .secondaryLabel
        for label in [title, summary] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }
        let stack = UIStackView(arrangedSubviews: [title, downloadProgress, summary])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        let margins = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            stack.topAnchor.constraint(equalTo: margins.topAnchor),
            stack.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
        ])
        selectionStyle = .none
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private class ModrinthVersionsViewController: UITableViewController {
    var project: NSDictionary!
    var filters: NSDictionary!
    var versions: [NSDictionary]?
    var error: Error?
    var loading = false
    var loadGeneration: UInt = 0
    var contextSignature: [String]?
    var targetProfileName = ""
    var renderSignature: String?
    var installation: ModrinthModInstallation!
    var lastAttempt: NSDictionary?
    var retryAfterChecking = false
    var downloadCell: ModrinthDownloadCell?
    var downloadTracker: DownloadSpeedTracker!

    override func viewDidLoad() {
        super.viewDidLoad()
        title = project.string("title")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 72
        NotificationCenter.default.addObserver(self, selector: #selector(profileChanged(_:)),
                                               name: PLProfilesDidChangeNotification, object: nil)
        refreshContext()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshContext()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc func profileChanged(_ notification: Notification) {
        DispatchQueue.main.async { [self] in refreshContext() }
    }

    func refreshContext() {
        let profiles = PLProfiles.current!
        let profile = profiles.selectedProfile ?? NSDictionary()
        let root = (profiles.profilePath as NSString).deletingLastPathComponent
        let gameDir = profile.string("gameDir")?.isEmpty == false ? profile.string("gameDir")! : "."
        let signature = [root, profiles.selectedProfileName ?? "", gameDir, profile.string("lastVersionId") ?? ""]
        if signature == contextSignature { return }
        if contextSignature != nil {
            if installation.busy { installation.cancel() }
            let latest = getPrefObject("internal.latest_version")
            filters = ModrinthSearchFilters.defaults(forProfile: profile as! [AnyHashable: Any],
                                                     instanceRoot: root,
                                                     latestVersions: (latest as? NSDictionary) as? [AnyHashable: Any] ?? [:],
                                                     contentType: project.string("contentType") ?? "mod") as NSDictionary
        }
        contextSignature = signature
        targetProfileName = profiles.selectedProfileName ?? ""
        installation?.stateChanged = nil
        let directory = ((String(format: "%@/%@", root, gameDir) as NSString).standardizingPath as NSString)
            .appendingPathComponent(ContentFolder(project.string("contentType")))
        installation = ModrinthModInstallation.installation(forDirectory: directory,
                                                            projectID: project.string("id") ?? "",
                                                            provider: project.string("provider") ?? "modrinth")
        downloadTracker = DownloadSpeedTracker()
        lastAttempt = nil
        retryAfterChecking = false
        versions = nil
        loading = false
        installation.stateChanged = { [weak self] in self?.installationChanged() }
        loadVersions()
    }

    func loadVersions() {
        if loading { return }
        loading = true
        error = nil
        loadGeneration += 1
        let generation = loadGeneration
        let projectID = project.string("id") ?? ""
        let filters = filters!
        tableView.reloadData()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let api = ContentAPI(project.string("provider"))
            // All CurseForge file identities allow recognition of older versions outside the filters.
            let knownVersions = api.versions(forProject: projectID,
                                             filters: project.string("provider") == "curseforge"
                                                ? ["contentType": project.string("contentType") ?? "mod"]
                                                : filters as! [AnyHashable: Any])
            let versions = knownVersions.map {
                ModrinthSearchFilters.versions($0, matchingFilters: filters as! [AnyHashable: Any])
            }
            let error = api.lastError
            DispatchQueue.main.async { [self] in
                if generation != loadGeneration { return }
                loading = false
                self.versions = versions
                self.error = error
                installation.inspect(withVersions: knownVersions ?? [])
                tableView.reloadData()
            }
        }
    }

    func installationChanged() {
        if retryAfterChecking && !installation.checking && !installation.busy {
            retryAfterChecking = false
            if installation.error == nil {
                installation.installVersion(lastAttempt!, resolvingDependenciesWithFilters: filters as! [AnyHashable: Any])
                return
            }
        }
        let signature = String(format: "%d/%d/%d/%@/%@",
                               installation.checking ? 1 : 0, installation.busy ? 1 : 0,
                               installation.verifying ? 1 : 0,
                               String(describing: installation.error),
                               String(describing: installation.installedVersions))
        if signature != renderSignature {
            renderSignature = signature
            downloadCell = nil
            tableView.reloadData()
        } else if installation.busy {
            updateDownloadCell()
        }
    }

    func updateDownloadCell() {
        let installation = installation!
        let version = installation.installingVersion?.string("version_number")
            ?? installation.installingVersion?.string("name") ?? ""
        downloadCell?.title.text = String(format: localize(installation.verifying ? "mods.install.verifying" : "mods.install.downloading", nil), version)
        downloadCell?.downloadProgress.setProgress(Float(installation.progress.fractionCompleted), animated: true)
        // Percent, bytes, smoothed speed and ETA in one stable line.
        let detail = downloadTracker.detail(forCompleted: installation.progress.completedUnitCount,
                                            total: installation.progress.totalUnitCount)
        downloadCell?.summary.text = !detail.isEmpty ? detail : "0%"
        downloadCell?.downloadProgress.accessibilityLabel = downloadCell?.title.text
        downloadCell?.downloadProgress.accessibilityValue = downloadCell?.summary.text
    }

    func isCurrentVersion(_ version: NSDictionary) -> Bool {
        installation.installedVersions.count == 1
            && installation.installedVersions.first?.dict("version")?.string("id") == version.string("id")
            && version.string("id") != nil
    }

    func actionForVersion(_ version: NSDictionary) -> String {
        if isCurrentVersion(version) { return "mods.install.installed" }
        if installation.installedVersions.isEmpty { return "mods.install.install" }
        let present = installation.installedVersions.first?.dict("version")?.string("date_published")
        let candidate = version.string("date_published")
        if let present, let candidate {
            return candidate.compare(present) == .orderedAscending ? "mods.install.downgrade" : "mods.install.update"
        }
        return "mods.install.change"
    }

    func installVersion(_ version: NSDictionary) {
        // Busy no longer blocks: the download queue runs installs in order
        // in the background, so another mod can be queued right away.
        if version.bool("downloadUnavailable") || isCurrentVersion(version) { return }
        lastAttempt = version
        downloadTracker.reset()
        installation.installVersion(version, resolvingDependenciesWithFilters: filters as! [AnyHashable: Any])
    }

    func canInstallAnyway() -> Bool {
        lastAttempt != nil && !installation.busy
            && (installation.error?.userInfo["amethystDependencyError"] as? NSNumber)?.boolValue == true
    }

    func installAnyway() {
        if !canInstallAnyway() { return }
        downloadTracker.reset()
        installation.installVersionWithoutResolvingDependencies(lastAttempt!, filters: filters as! [AnyHashable: Any])
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0
            ? (installation.busy || installation.error != nil ? (canInstallAnyway() ? 5 : 4) : 3)
            : max(1, versions?.count ?? 0)
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? MRFilterSummary(filters) : localize("mods.versions.title", nil)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 0
            ? String(format: localize("content.install.profile", nil),
                     ContentFolder(project.string("contentType")), targetProfileName)
            : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 && indexPath.row == 3 && installation.busy {
            downloadCell = ModrinthDownloadCell()
            let cancel = UIButton(type: .system)
            cancel.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
            cancel.setImage(UIImage(systemName: "xmark.circle"), for: .normal)
            cancel.accessibilityLabel = localize("mods.install.cancel", nil)
            cancel.isEnabled = !installation.verifying
            cancel.addAction(UIAction { [self] _ in installation.cancel() }, for: .touchUpInside)
            downloadCell!.accessoryView = cancel
            updateDownloadCell()
            return downloadCell!
        }
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        if indexPath.section == 0 {
            cell.selectionStyle = .none
            if indexPath.row == 0 {
                var names: [String] = []
                for entry in installation.installedVersions {
                    let version = entry.dict("version")
                    if let name = version?.string("version_number") ?? version?.string("name") ?? version?.string("id"),
                       !names.contains(name) {
                        names.append(name)
                    }
                }
                if installation.checking || (loading && names.isEmpty) {
                    cell.textLabel?.text = localize("mods.install.checking", nil)
                } else if !names.isEmpty {
                    cell.textLabel?.text = String(format: localize("mods.install.present", nil), names.joined(separator: ", "))
                } else {
                    cell.textLabel?.text = localize(installation.error != nil ? "mods.install.unknown" : "mods.install.absent", nil)
                }
                cell.detailTextLabel?.text = installation.installedVersions.count > 1
                    ? localize("mods.install.duplicates", nil)
                    : installation.installedVersions.first?.string("filename")
            } else if indexPath.row == 1 {
                cell.textLabel?.text = project.string("description")
            } else if indexPath.row == 2 {
                cell.textLabel?.text = String(format: localize("content.open_project", nil),
                                              ContentProviderTitle(project.string("provider")))
                cell.accessoryType = .disclosureIndicator
                cell.selectionStyle = .default
            } else if indexPath.row == 3 {
                cell.textLabel?.text = localize("mods.install.retry", nil)
                cell.detailTextLabel?.text = installation.error?.localizedDescription
                cell.accessoryType = .disclosureIndicator
                cell.selectionStyle = .default
            } else {
                cell.textLabel?.text = localize("mods.install.install_anyway", nil)
                cell.textLabel?.textColor = .systemOrange
                cell.detailTextLabel?.text = localize("mods.install.install_anyway_help", nil)
                cell.accessoryType = .disclosureIndicator
                cell.selectionStyle = .default
            }
        } else if let versions, !versions.isEmpty {
            let version = versions[indexPath.row]
            cell.textLabel?.text = version.string("name") ?? version.string("version_number")
            var versionType = version.string("version_type") ?? ""
            if ["release", "beta", "alpha"].contains(versionType) {
                versionType = localize("content.version." + versionType, nil)
            }
            var tags: [String] = []
            for tag in [(version["game_versions"] as? [String])?.joined(separator: ", ") ?? "",
                        (version["loaders"] as? [String])?.joined(separator: ", ") ?? "",
                        versionType] where !tag.isEmpty {
                tags.append(tag)
            }
            cell.detailTextLabel?.text = version.bool("downloadUnavailable")
                ? localize("content.download.restricted", nil)
                : tags.joined(separator: " · ")
            let button = UIButton(type: .system)
            let operation = localize(version.bool("downloadUnavailable")
                                        ? "content.download.unavailable_title"
                                        : actionForVersion(version), nil)
            button.setTitle(operation, for: .normal)
            button.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.sizeToFit()
            button.frame = CGRect(x: 0, y: 0,
                                  width: max(44, button.frame.size.width),
                                  height: max(44, button.frame.size.height))
            button.isEnabled = !version.bool("downloadUnavailable") && !loading
                && !installation.checking && installation.error == nil && !isCurrentVersion(version)
            if isCurrentVersion(version) {
                button.setTitleColor(.systemGreen, for: .disabled)
            }
            button.accessibilityLabel = "\(operation) \(cell.textLabel?.text ?? "")"
            button.accessibilityHint = String(format: localize("content.download.hint", nil),
                                              ContentFolder(project.string("contentType")))
            button.addAction(UIAction { [self] _ in installVersion(version) }, for: .touchUpInside)
            cell.accessoryView = button
        } else {
            cell.textLabel?.text = localize(loading ? "mods.loading" : error != nil ? "mods.retry" : "mods.versions.empty", nil)
            cell.detailTextLabel?.text = error?.localizedDescription
            cell.selectionStyle = error != nil ? .default : .none
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 1 {
            if let versions, !versions.isEmpty && installation.error == nil {
                installVersion(versions[indexPath.row])
            } else if error != nil {
                loadVersions()
            }
        } else if indexPath.row == 2 {
            var url = project.string("websiteUrl")
            if url?.isEmpty != false {
                url = String(format: "https://modrinth.com/%@/%@",
                             project.string("contentType") ?? "mod", project.string("id") ?? "")
            }
            if let url, let link = URL(string: url), link.scheme?.lowercased() == "https" {
                openLink(self, link)
            }
        } else if indexPath.row == 3 && !installation.busy {
            retryAfterChecking = lastAttempt != nil
            installation.inspect(withVersions: versions ?? [])
        } else if indexPath.row == 4 {
            installAnyway()
        }
    }
}

@objc(ModrinthModsViewController)
class ModrinthModsViewController: UITableViewController, UISearchBarDelegate {
    private var searchBar: UISearchBar!
    private var providerToggle: UISegmentedControl!
    private var provider = "modrinth"
    private var filters: NSMutableDictionary!
    private var profileDefaults: NSDictionary!
    private var profileSignature: NSArray?
    private var profileName = ""
    private var results: [NSDictionary] = []
    private var searchError: Error?
    private var loading = false
    private var reachedLastPage = false
    private var requestGeneration: UInt = 0
    private var categoryCatalog: [NSDictionary]?
    private var installedEntries: [NSDictionary]?
    private var installedLoading = false
    private var installedError: Error?
    private var installedGeneration: UInt = 0
    private var installedOperation: ModrinthModInstallation?
    private var installedAttemptVersion: NSDictionary?
    private var installedAttemptEntry: NSDictionary?
    private var installedAttemptEnable = false
    private var cachedFavoriteKeys: Set<String>?
    private var installedDownloadTracker: DownloadSpeedTracker?
    private var lastInstalledReload: TimeInterval = 0
    private var lastInstalledBusyState: String?

    init() {
        super.init(style: .insetGrouped)
        title = localize("content.title." + contentType(), nil)
        provider = "modrinth"
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    @objc func imageName() -> String { "puzzlepiece.extension" }
    @objc func contentType() -> String { "mod" }

    override func viewDidLoad() {
        super.viewDidLoad()
        providerToggle = UISegmentedControl(items: ["Modrinth", "CurseForge", localize("mods.installed.tab", nil)])
        providerToggle.setEnabled(CurseForgeAPI.isConfigured(), forSegmentAt: 1)
        providerToggle.selectedSegmentIndex = 0
        providerToggle.accessibilityLabel = localize("content.provider", nil)
        providerToggle.accessibilityIdentifier = "content-provider"
        providerToggle.addTarget(self, action: #selector(providerChanged(_:)), for: .valueChanged)
        searchBar = UISearchBar()
        searchBar.delegate = self
        searchBar.searchBarStyle = .minimal
        searchBar.accessibilityIdentifier = "content-search"
        updateSearchPlaceholder()
        let header = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.size.width, height: 110))
        for view in [providerToggle!, searchBar!] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
        }
        NSLayoutConstraint.activate([
            providerToggle.topAnchor.constraint(equalTo: header.topAnchor, constant: 12),
            providerToggle.leadingAnchor.constraint(equalTo: header.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            providerToggle.trailingAnchor.constraint(equalTo: header.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            providerToggle.heightAnchor.constraint(equalToConstant: 32),
            searchBar.topAnchor.constraint(equalTo: providerToggle.bottomAnchor, constant: 6),
            searchBar.leadingAnchor.constraint(equalTo: header.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            searchBar.trailingAnchor.constraint(equalTo: header.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            searchBar.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -4),
        ])
        tableView.tableHeaderView = header
        tableView.keyboardDismissMode = .onDrag
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 80
        NotificationCenter.default.addObserver(self, selector: #selector(providerConfigurationChanged(_:)),
                                               name: Notification.Name("CurseForgeConfigurationDidChange"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(profileChanged(_:)),
                                               name: PLProfilesDidChangeNotification, object: nil)
        refreshProfile()
        refreshProviderAvailability()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshProfile()
        refreshProviderAvailability()
        if isInstalledMode && installedOperation?.busy != true { refreshInstalled(true) }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSObject.cancelPreviousPerformRequests(withTarget: self)
    }

    @objc func profileChanged(_ notification: Notification) {
        DispatchQueue.main.async { [self] in refreshProfile() }
    }

    func refreshProfile() {
        let profiles = PLProfiles.current!
        let root = (profiles.profilePath as NSString).deletingLastPathComponent
        let profile = profiles.selectedProfile ?? NSDictionary()
        let latest = getPrefObject("internal.latest_version")
        let defaults = ModrinthSearchFilters.defaults(forProfile: profile as! [AnyHashable: Any],
                                                      instanceRoot: root,
                                                      latestVersions: (latest as? NSDictionary) as? [AnyHashable: Any] ?? [:],
                                                      contentType: contentType()) as NSDictionary
        let signature = NSArray(array: [root, profiles.selectedProfileName ?? "",
                                        profile.string("lastVersionId") ?? "",
                                        profile.string("gameDir") ?? "", defaults])
        if signature.isEqual(profileSignature) { return }
        if installedOperation?.busy == true { installedOperation?.cancel() }
        installedGeneration += 1
        installedEntries = nil
        profileSignature = signature
        profileName = profiles.selectedProfileName ?? ""
        profileDefaults = defaults
        filters = defaults.mutableCopy() as? NSMutableDictionary
        reloadSearch()
    }

    var isInstalledMode: Bool { providerToggle.selectedSegmentIndex == 2 }

    @objc func providerConfigurationChanged(_ notification: Notification) {
        DispatchQueue.main.async { [self] in refreshProviderAvailability() }
    }

    func refreshProviderAvailability() {
        let enabled = CurseForgeAPI.isConfigured()
        providerToggle.setEnabled(enabled, forSegmentAt: 1)
        if !enabled && providerToggle.selectedSegmentIndex == 1 {
            providerToggle.selectedSegmentIndex = 0
            providerChanged(providerToggle)
        }
    }

    func filterRow(_ row: Int) -> Int {
        contentType() == "mod" || row == 0 ? row : row + 1
    }

    func categoryTitle(_ identifier: String) -> String {
        for record in categoryCatalog ?? [] where record.string("id") == identifier {
            return record.string("name")?.isEmpty == false
                ? record.string("name")! : MRCategoryTitle(record.string("slug") ?? identifier)
        }
        return MRCategoryTitle(identifier)
    }

    func sortTitle(_ value: String?) -> String {
        provider == "curseforge" && value == "relevance"
            ? localize("content.sort.popularity", nil)
            : localize("mods.sort." + (value ?? ""), nil)
    }

    func updateSearchPlaceholder() {
        if isInstalledMode {
            searchBar.placeholder = localize(contentType() == "mod" ? "mods.installed.search" : "content.installed.search", nil)
            return
        }
        searchBar.placeholder = String(format: localize("content.search_placeholder", nil),
                                       ContentProviderTitle(provider))
    }

    @objc func providerChanged(_ sender: UISegmentedControl) {
        searchBar.resignFirstResponder()
        if sender.selectedSegmentIndex == 1 && !CurseForgeAPI.isConfigured() {
            sender.selectedSegmentIndex = 0
        }
        if isInstalledMode {
            requestGeneration += 1
            updateSearchPlaceholder()
            refreshInstalled(true)
            return
        }
        provider = sender.selectedSegmentIndex == 1 ? "curseforge" : "modrinth"
        results = [] // the cached list belongs to the other source
        categoryCatalog = nil
        filters["categories"] = NSArray()
        if provider == "curseforge" && filters.string("index") == "follows" { filters["index"] = "relevance" }
        if provider == "curseforge" && filters.string("loader") == "rift" { filters["loader"] = "" }
        updateSearchPlaceholder()
        reloadSearch()
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
        reloadSearch()
    }

    func clearResults() {
        requestGeneration += 1
        // Keep the current list on screen while the new request runs: the mirror can
        // take half a minute, and blanking the tab made that look like a failure.
        searchError = nil
        reachedLastPage = false
        loading = true
        tableView.reloadData()
    }

    @objc func reloadSearch() {
        if isInstalledMode { refreshInstalled(false); return }
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(reloadSearch), object: nil)
        filters["name"] = searchBar.text ?? ""
        clearResults()
        loadCachedPage()
        loadPage(false)
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        if isInstalledMode { tableView.reloadData(); return }
        if filters == nil || filters.string("name") == searchText { return }
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(reloadSearch), object: nil)
        // Invalidate in-flight responses immediately, before the debounce fires.
        clearResults()
        perform(#selector(reloadSearch), with: nil, afterDelay: 0.35)
    }

    func loadPage(_ append: Bool) {
        if append && (loading || reachedLastPage) { return }
        loading = true
        searchError = nil
        filters["name"] = searchBar.text ?? ""
        filters["provider"] = provider
        let filters = filters.copy() as! NSDictionary
        let previous: NSMutableArray? = append ? NSMutableArray(array: results) : nil
        requestGeneration += 1
        let generation = requestGeneration
        tableView.reloadData()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            // Separate API objects keep overlapping requests from sharing pagination/error state.
            let api = ContentAPI(filters.string("provider"))
            let results = api.searchMod(withFilters: filters as! [AnyHashable: Any], previousPageResult: previous)
            let error = api.lastError
            let lastPage = api.reachedLastPage
            DispatchQueue.main.async { [self] in
                if generation != requestGeneration { return }
                loading = false
                searchError = error
                if let results {
                    self.results = results as? [NSDictionary] ?? []
                    reachedLastPage = lastPage
                    saveCachedPage(self.results)
                }
                tableView.reloadData()
            }
        }
    }

    // MARK: - Last page cache

    // The keyless CurseForge mirror answers a first page in 20-60s. Keeping the last
    // answer per filter set means the tab opens with a list instead of a spinner.
    func listCacheKey() -> String {
        let key = (filters?.mutableCopy() as? NSMutableDictionary) ?? NSMutableDictionary()
        key["provider"] = provider
        key["contentType"] = contentType()
        var signature = ""
        for name in (key.allKeys as? [String] ?? []).sorted() {
            signature += "\(name)=\(key[name] ?? "");"
        }
        let data = signature.data(using: .utf8) ?? Data()
        var hash: UInt = 5381
        for byte in data {
            hash = ((hash << 5) + hash) ^ UInt(byte)
        }
        return String(format: "%@-%lx", provider, hash)
    }

    func listCachePath() -> String {
        let directory = ((NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true).first ?? "") as NSString)
            .appendingPathComponent("modlist")
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: nil)
        return (directory as NSString).appendingPathComponent(listCacheKey() + ".json")
    }

    func loadCachedPage() {
        if !results.isEmpty { return }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: listCachePath())), !data.isEmpty,
              let cached = (try? JSONSerialization.jsonObject(with: data)) as? [NSDictionary],
              !cached.isEmpty else { return }
        results = cached
        tableView.reloadData()
    }

    func saveCachedPage(_ results: [NSDictionary]) {
        if results.isEmpty { return }
        if let data = try? JSONSerialization.data(withJSONObject: results), !data.isEmpty {
            try? data.write(to: URL(fileURLWithPath: listCachePath()), options: .atomic)
        }
    }

    func cancelLoading() {
        // The request cannot be aborted from here (it runs on its own session), but the
        // answer is dropped by generation, so this stops the wait immediately.
        requestGeneration += 1
        loading = false
        searchError = nil
        tableView.reloadData()
    }

    func contentDirectory() -> String {
        let profiles = PLProfiles.current!
        let root = (profiles.profilePath as NSString).deletingLastPathComponent
        let selected = profiles.selectedProfile
        let game = selected?.string("gameDir")?.isEmpty == false ? selected!.string("gameDir")! : "."
        return ((String(format: "%@/%@", root, game) as NSString).standardizingPath as NSString)
            .appendingPathComponent(ContentFolder(contentType()))
    }

    func openFolderCell() -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.text = localize("content.open_folder", nil)
        cell.textLabel?.textColor = view.tintColor
        cell.detailTextLabel?.text = ContentFolder(contentType())
        cell.imageView?.image = UIImage(systemName: "folder")
        cell.imageView?.tintColor = view.tintColor
        cell.accessibilityIdentifier = "content-open-folder"
        return cell
    }

    func autoResolveCell() -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.text = localize("mods.auto_resolve_dependencies", nil)
        cell.detailTextLabel?.text = localize("mods.auto_resolve_dependencies_help", nil)
        cell.detailTextLabel?.numberOfLines = 0
        cell.imageView?.image = UIImage(systemName: "puzzlepiece.extension")
        cell.imageView?.tintColor = view.tintColor
        cell.selectionStyle = .none
        let toggle = UISwitch()
        toggle.isOn = getPrefBool("general.auto_resolve_dependencies")
        toggle.accessibilityIdentifier = "mods-auto-resolve-dependencies"
        toggle.accessibilityLabel = cell.textLabel?.text
        toggle.addTarget(self, action: #selector(autoResolveChanged(_:)), for: .valueChanged)
        cell.accessoryView = toggle
        return cell
    }

    @objc func autoResolveChanged(_ sender: UISwitch) {
        setPrefBool("general.auto_resolve_dependencies", sender.isOn)
        NSLog("[Mods] Auto resolve dependencies turned %@", sender.isOn ? "on" : "off")
        tableView.reloadData()
    }

    func openContentFolder() {
        searchBar.resignFirstResponder()
        let directory = contentDirectory()
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: nil)
        } catch {
            NSLog("[Amethyst] Could not create %@ folder %@: %@", ContentFolder(contentType()), directory, error as NSError)
            showInstalledError(error)
            return
        }
        var components = URLComponents()
        components.scheme = "shareddocuments"
        components.path = directory
        let url = components.url!
        NSLog("[Amethyst] Opening %@ folder for profile %@: %@", ContentFolder(contentType()), profileName, directory)
        UIApplication.shared.open(url, options: [:]) { [weak self] success in
            guard let self, !success else { return }
            NSLog("[Amethyst] Could not open %@ folder in Files: %@", ContentFolder(contentType()), directory)
            DispatchQueue.main.async { [self] in
                let alert = UIAlertController(title: localize("Error", nil),
                                              message: String(format: localize("content.open_folder_failed", nil), directory),
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: localize("OK", nil), style: .default, handler: nil))
                if self.presentedViewController == nil { self.present(alert, animated: true, completion: nil) }
            }
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        isInstalledMode ? 2 : 3
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if isInstalledMode {
            return section == 0
                ? (installedOperation?.busy == true ? 2 : contentType() == "mod" ? 3 : 2)
                : max(1, visibleInstalledEntries.count)
        }
        if section == 0 { return contentType() == "mod" ? 2 : 1 }
        if section == 1 { return contentType() == "mod" ? 5 : 4 }
        return results.count + ((loading || searchError != nil || results.isEmpty || !reachedLastPage) ? 1 : 0)
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        if isInstalledMode {
            return localize(section == 0 ? "mods.installed.actions" : "mods.installed.tab", nil)
        }
        if section == 0 { return localize("mods.installed.actions", nil) }
        return localize(section == 1 ? "mods.filters" : "content.title." + contentType(), nil)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 0 ? profileName : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if isInstalledMode { return installedCell(tableView, indexPath: indexPath) }
        if indexPath.section == 0 {
            return indexPath.row == 0 ? openFolderCell() : autoResolveCell()
        }
        if indexPath.section == 1 {
            let filterRow = filterRow(indexPath.row)
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            cell.textLabel?.text = localize(["mods.filter.minecraft", "mods.filter.loader",
                                             "mods.filter.categories", "mods.filter.sort",
                                             "mods.filter.reset"][filterRow], nil)
            cell.accessoryType = .disclosureIndicator
            if filterRow == 0 {
                cell.detailTextLabel?.text = filters.string("mcVersion")?.isEmpty == false
                    ? filters.string("mcVersion") : localize("mods.filter.any", nil)
            }
            if filterRow == 1 { cell.detailTextLabel?.text = MRLoaderTitle(filters.string("loader")) }
            if filterRow == 2 {
                let categories = filters["categories"] as? [String] ?? []
                cell.detailTextLabel?.text = categories.isEmpty
                    ? localize("mods.filter.categories_all", nil)
                    : categories.count == 1
                        ? categoryTitle(categories.first!)
                        : String(format: localize("mods.filter.categories_count", nil), categories.count)
                cell.accessibilityValue = categories.map { categoryTitle($0) }.joined(separator: ", ")
            }
            if filterRow == 3 { cell.detailTextLabel?.text = sortTitle(filters.string("index")) }
            return cell
        }
        if indexPath.row == results.count {
            let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
            cell.textLabel?.numberOfLines = 0
            cell.detailTextLabel?.numberOfLines = 0
            let key = loading ? "mods.loading" : searchError != nil ? "mods.retry" : results.isEmpty ? "mods.empty" : "mods.load_more"
            let unconfigured = provider == "curseforge" && !CurseForgeAPI.isConfigured()
            cell.textLabel?.text = unconfigured ? localize("content.curseforge.pending", nil) : localize(key, nil)
            cell.detailTextLabel?.text = loading
                ? localize(provider == "curseforge" ? "mods.loading_slow" : "mods.loading_hint", nil)
                : searchError?.localizedDescription
            if unconfigured { cell.selectionStyle = .none; return cell }
            if loading { cell.selectionStyle = .default; return cell }
            cell.selectionStyle = (searchError == nil && results.isEmpty) ? .none : .default
            return cell
        }
        var cell = tableView.dequeueReusableCell(withIdentifier: "mod") as? ModrinthModCell
        if cell == nil {
            cell = ModrinthModCell(style: .default, reuseIdentifier: "mod")
        }
        cell!.configure(withProject: results[indexPath.row])
        return cell!
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if isInstalledMode { selectInstalled(indexPath); return }
        if indexPath.section == 0 {
            if indexPath.row == 0 { openContentFolder() }
        } else if indexPath.section == 1 {
            searchBar.resignFirstResponder()
            let filterRow = filterRow(indexPath.row)
            if filterRow == 0 {
                editMinecraftVersion()
            } else if filterRow == 1 {
                pickValues(provider == "curseforge"
                            ? ["", "fabric", "quilt", "forge", "neoforge", "liteloader"]
                            : ["", "fabric", "quilt", "forge", "neoforge", "liteloader", "rift"],
                           key: "loader", indexPath: indexPath)
            } else if filterRow == 2 {
                pickCategories()
            } else if filterRow == 3 {
                pickValues(provider == "curseforge"
                            ? ["relevance", "downloads", "newest", "updated"]
                            : ["relevance", "downloads", "follows", "newest", "updated"],
                           key: "index", indexPath: indexPath)
            } else {
                filters = profileDefaults.mutableCopy() as? NSMutableDictionary
                reloadSearch()
            }
        } else if indexPath.row < results.count {
            let vc = ModrinthVersionsViewController(style: .insetGrouped)
            vc.project = results[indexPath.row]
            vc.filters = filters.copy() as? NSDictionary
            searchBar.resignFirstResponder()
            navigationController?.pushViewController(vc, animated: true)
        } else if loading {
            cancelLoading()
        } else {
            loadPage(!results.isEmpty)
        }
    }

    var installedDirectory: String { contentDirectory() }

    // Favorites are stored in NSUserDefaults (not the profile prefs, whose
    // setter only accepts pre-registered keys). An entry is keyed by both
    // its project identity and its file name, scoped to profile + content
    // type, so it stays starred across updates (file name changes) and
    // enable/disable (the .disabled suffix comes and goes).
    func favoriteKeysForEntry(_ entry: NSDictionary) -> [String] {
        let base = "\(profileName)|\(contentType())|"
        var keys: [String] = []
        if let projectID = entry.dict("project")?.string("id"), !projectID.isEmpty {
            keys.append(base + "\(entry.string("provider") ?? "modrinth"):\(projectID)")
        }
        var filename = entry.string("filename") ?? ""
        if filename.lowercased().hasSuffix(".disabled") {
            filename = String(filename.dropLast(".disabled".count))
        }
        if !filename.isEmpty { keys.append(base + filename) }
        return keys
    }

    var favoriteKeys: Set<String> {
        if cachedFavoriteKeys == nil {
            let stored = UserDefaults.standard.array(forKey: "amethyst.favoriteInstalledContent") as? [String]
            cachedFavoriteKeys = stored.map(Set.init) ?? []
        }
        return cachedFavoriteKeys!
    }

    func isFavoriteEntry(_ entry: NSDictionary) -> Bool {
        let favorites = favoriteKeys
        return favoriteKeysForEntry(entry).contains { favorites.contains($0) }
    }

    func toggleFavoriteEntry(_ entry: NSDictionary) {
        var favorites = favoriteKeys
        let keys = favoriteKeysForEntry(entry)
        if isFavoriteEntry(entry) {
            favorites.subtract(keys)
        } else {
            favorites.formUnion(keys)
        }
        cachedFavoriteKeys = favorites
        UserDefaults.standard.set(Array(favorites), forKey: "amethyst.favoriteInstalledContent")
        if isInstalledMode {
            // Animate the row to/from the pinned group instead of a
            // full reload, so the list does not jump under the finger.
            tableView.reloadSections(IndexSet(integer: 1), with: .automatic)
        }
    }

    var visibleInstalledEntries: [NSDictionary] {
        let query = (searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var entries = installedEntries ?? []
        if !query.isEmpty {
            entries = entries.filter {
                ($0.string("filename")?.localizedCaseInsensitiveContains(query) ?? false)
                    || ($0.dict("project")?.string("title")?.localizedCaseInsensitiveContains(query) ?? false)
            }
        }
        if favoriteKeys.isEmpty { return entries }
        // Favorites pinned on top, original order kept inside each group;
        // applies the same while a search filter is active.
        var pinned: [NSDictionary] = []
        var rest: [NSDictionary] = []
        for entry in entries {
            if isFavoriteEntry(entry) { pinned.append(entry) } else { rest.append(entry) }
        }
        return pinned + rest
    }

    func refreshInstalled(_ updates: Bool) {
        installedGeneration += 1
        let generation = installedGeneration
        let directory = installedDirectory
        let context = profileSignature
        let filters = profileDefaults
        installedLoading = true
        installedError = nil
        tableView.reloadData()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var error: Error?
            var entries: [NSDictionary]?
            do {
                entries = try InstalledModsManager.entries(inDirectory: directory, identify: updates)
            } catch let caught {
                error = caught
            }
            DispatchQueue.main.async { [self] in
                if generation != installedGeneration || !(context?.isEqual(profileSignature) ?? (profileSignature == nil)) { return }
                installedEntries = entries
                installedError = error
                installedLoading = updates && error == nil
                tableView.reloadData()
            }
            if updates, let current = entries {
                entries = InstalledModsManager.checkUpdates(current, filters: filters as? [AnyHashable: Any] ?? [:])
            }
            DispatchQueue.main.async { [self] in
                if generation != installedGeneration || !(context?.isEqual(profileSignature) ?? (profileSignature == nil)) { return }
                installedEntries = entries
                installedError = error
                installedLoading = false
                tableView.reloadData()
            }
        }
    }

    func installedCell(_ tableView: UITableView, indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        if indexPath.section == 0 {
            if indexPath.row == (installedOperation?.busy == true || contentType() != "mod" ? 1 : 2) {
                return openFolderCell()
            }
            if installedOperation?.busy == true {
                cell.textLabel?.text = localize(installedOperation!.checking ? "mods.installed.resolving"
                                                : contentType() == "mod" ? "mods.installed.downloading"
                                                : "content.installed.downloading", nil)
                cell.detailTextLabel?.text = installedOperation!.installingVersion?.string("version_number")
                if installedOperation!.progress.totalUnitCount > 0 {
                    let detail = installedDownloadTracker?.detail(
                        forCompleted: installedOperation!.progress.completedUnitCount,
                        total: installedOperation!.progress.totalUnitCount)
                    if let detail, !detail.isEmpty {
                        cell.detailTextLabel?.text = cell.detailTextLabel?.text?.isEmpty == false
                            ? "\(cell.detailTextLabel!.text!) · \(detail)"
                            : detail
                    }
                }
                let cancel = UIButton(type: .system)
                cancel.setTitle(localize("mods.install.cancel", nil), for: .normal)
                cancel.sizeToFit()
                cancel.isEnabled = !installedOperation!.verifying
                cancel.addAction(UIAction { [self] _ in installedOperation?.cancel() }, for: .touchUpInside)
                cell.accessoryView = cancel
            } else {
                cell.textLabel?.text = localize(indexPath.row == 0 ? "mods.installed.check_updates" : "mods.installed.dependencies", nil)
                cell.detailTextLabel?.text = indexPath.row == 0 && installedLoading
                    ? localize("mods.loading", nil)
                    : indexPath.row == 1 && !getPrefBool("general.auto_resolve_dependencies")
                        ? localize("mods.installed.dependencies_manual", nil) : nil
                cell.textLabel?.textColor = ModrinthModInstallation.isInstalling() || installedLoading
                    ? .secondaryLabel : view.tintColor
            }
            return cell
        }
        let entries = visibleInstalledEntries
        if entries.isEmpty {
            cell.textLabel?.text = localize(installedLoading ? "mods.loading"
                                            : installedError != nil ? "mods.retry"
                                            : contentType() == "mod" ? "mods.installed.empty"
                                            : "content.installed.empty", nil)
            cell.detailTextLabel?.text = installedError?.localizedDescription
            return cell
        }
        let entry = entries[indexPath.row]
        cell.textLabel?.text = entry.dict("project")?.string("title") ?? entry.string("filename")
        let status = localize(entry.bool("enabled") ? "mods.installed.enabled" : "mods.installed.disabled", nil)
        let version = entry.dict("version")?.string("version_number") ?? entry.dict("version")?.string("name") ?? ""
        let update: String
        if let updateVersion = entry.dict("update") {
            update = String(format: localize("mods.installed.update_available", nil),
                            updateVersion.string("version_number") ?? updateVersion.string("name") ?? "")
        } else {
            update = entry.string("updateError") ?? entry.string("lookupError")
                ?? localize(entry.dict("version") == nil ? "mods.installed.unidentified"
                            : entry.bool("noCompatibleVersion") ? "mods.installed.no_compatible"
                            : entry.bool("updatesChecked") ? "mods.installed.up_to_date"
                            : "mods.installed.not_checked", nil)
        }
        let summary = "\(version)\(version.isEmpty ? "" : " · ")\(status)"
        var reusable = tableView.dequeueReusableCell(withIdentifier: "installed-mod") as? ModrinthModCell
        if reusable == nil {
            reusable = ModrinthModCell(style: .default, reuseIdentifier: "installed-mod")
        }
        let mod = reusable!
        mod.configure(withProject: [
            "title": cell.textLabel?.text ?? "",
            "author": summary,
            "description": "\(update)\n\(entry.string("filename") ?? "")",
            "imageUrl": entry.dict("project")?.string("imageUrl") ?? "",
        ] as NSDictionary)
        mod.accessibilityIdentifier = "installed-" + (entry.string("filename") ?? "")
        let favorite = isFavoriteEntry(entry)
        if favorite {
            mod.accessibilityLabel = (mod.accessibilityLabel ?? "") + ". " + localize("content.favorite", nil)
        }
        let star = UIButton(type: .system)
        star.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        star.setImage(UIImage(systemName: favorite ? "star.fill" : "star"), for: .normal)
        star.tintColor = favorite ? .systemYellow : .secondaryLabel
        star.accessibilityLabel = localize(favorite ? "content.unfavorite" : "content.favorite", nil)
        star.accessibilityIdentifier = "favorite-" + (entry.string("filename") ?? "")
        star.addAction(UIAction { [weak self] _ in
            self?.toggleFavoriteEntry(entry)
        }, for: .touchUpInside)
        mod.accessoryView = star
        mod.accessoryType = UITableViewCell.AccessoryType.none
        return mod
    }

    // Progress ticks arrive per network chunk; reloading the whole table
    // for each one flickers and jumps. Cap progress-only reloads at
    // ~4/sec (state changes always reload immediately).
    func reloadInstalledProgress() {
        let state = String(format: "%d/%d/%d",
                           installedOperation?.busy == true ? 1 : 0,
                           installedOperation?.checking == true ? 1 : 0,
                           installedOperation?.verifying == true ? 1 : 0)
        let now = Date.timeIntervalSinceReferenceDate
        if state == lastInstalledBusyState
            && installedOperation?.busy == true && installedOperation?.checking != true
            && now - lastInstalledReload < 0.25 {
            return
        }
        lastInstalledBusyState = state
        lastInstalledReload = now
        tableView.reloadData()
    }

    func makeInstalledOperation(entry: NSDictionary?, context: NSArray?) {
        installedOperation = ModrinthModInstallation.installation(
            forDirectory: installedDirectory,
            projectID: entry?.dict("version")?.string("project_id") ?? "",
            provider: entry?.string("provider") ?? "modrinth")
        installedDownloadTracker = DownloadSpeedTracker()
        var wasBusy = false
        installedOperation?.stateChanged = { [weak self] in
            guard let self, context?.isEqual(profileSignature) ?? (profileSignature == nil) else { return }
            if installedOperation?.busy == true { wasBusy = true }
            if wasBusy && installedOperation?.busy != true && installedOperation?.checking != true {
                wasBusy = false
                if let error = installedOperation?.error { showInstalledError(error) }
                refreshInstalled(true)
            } else if isInstalledMode {
                reloadInstalledProgress()
            }
        }
    }

    func runInstalledVersion(_ version: NSDictionary?, entry: NSDictionary?, enable: Bool) {
        if ModrinthModInstallation.isInstalling() || installedLoading { return }
        makeInstalledOperation(entry: entry, context: profileSignature)
        installedAttemptVersion = version
        installedAttemptEntry = entry
        installedAttemptEnable = enable
        if version == nil {
            installedOperation?.resolveDependencies(withFilters: profileDefaults as! [AnyHashable: Any])
        } else if enable {
            installedOperation?.enableVersion(version!, resolvingDependenciesWithFilters: profileDefaults as! [AnyHashable: Any])
        } else {
            installedOperation?.installVersion(version!, resolvingDependenciesWithFilters: profileDefaults as! [AnyHashable: Any])
        }
    }

    func showInstalledError(_ error: Error) {
        let alert = UIAlertController(title: localize("Error", nil),
                                      message: error.localizedDescription,
                                      preferredStyle: .alert)
        if ((error as NSError).userInfo["amethystDependencyError"] as? NSNumber)?.boolValue == true,
           installedAttemptVersion != nil {
            alert.addAction(UIAlertAction(title: localize("mods.install.install_anyway", nil), style: .default) { [self] _ in
                let version = installedAttemptVersion!
                let entry = installedAttemptEntry
                let enable = installedAttemptEnable
                // Rebuild the operation like a fresh attempt, then skip resolution.
                makeInstalledOperation(entry: entry, context: profileSignature)
                if enable {
                    installedOperation?.enableVersionWithoutResolvingDependencies(version, filters: profileDefaults as! [AnyHashable: Any])
                } else {
                    installedOperation?.installVersionWithoutResolvingDependencies(version, filters: profileDefaults as! [AnyHashable: Any])
                }
            })
        }
        alert.addAction(UIAlertAction(title: localize("OK", nil), style: .cancel, handler: nil))
        if presentedViewController == nil { present(alert, animated: true, completion: nil) }
    }

    func changeInstalledEntry(_ entry: NSDictionary, remove: Bool) {
        let directory = installedDirectory
        let context = profileSignature
        installedLoading = true
        tableView.reloadData()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var error: Error?
            do {
                if remove {
                    try InstalledModsManager.removeEntry(entry, directory: directory)
                } else {
                    try InstalledModsManager.setEntry(entry, enabled: !entry.bool("enabled"), directory: directory)
                }
            } catch let caught {
                error = caught
            }
            DispatchQueue.main.async { [self] in
                if !(context?.isEqual(profileSignature) ?? (profileSignature == nil)) { return }
                installedLoading = false
                if let error { showInstalledError(error) }
                refreshInstalled(true)
            }
        }
    }

    func selectInstalled(_ indexPath: IndexPath) {
        if indexPath.section == 0
            && indexPath.row == (installedOperation?.busy == true || contentType() != "mod" ? 1 : 2) {
            openContentFolder()
            return
        }
        if ModrinthModInstallation.isInstalling() || installedLoading { return }
        if indexPath.section == 0 {
            if indexPath.row == 0 { refreshInstalled(true) } else { runInstalledVersion(nil, entry: nil, enable: false) }
            return
        }
        let entries = visibleInstalledEntries
        if entries.isEmpty {
            if installedError != nil { refreshInstalled(true) }
            return
        }
        let entry = entries[indexPath.row]
        let menu = UIAlertController(title: entry.dict("project")?.string("title") ?? entry.string("filename"),
                                     message: entry.string("filename"),
                                     preferredStyle: .actionSheet)
        menu.addAction(UIAlertAction(
            title: localize(entry.bool("enabled") ? "mods.installed.disable"
                            : contentType() == "mod" && entry.dict("version") != nil
                                && getPrefBool("general.auto_resolve_dependencies")
                                ? "mods.installed.enable" : "mods.installed.enable_file", nil),
            style: .default) { [self] _ in
            if contentType() == "mod" && !entry.bool("enabled") && entry.dict("version") != nil {
                runInstalledVersion(entry.dict("version"), entry: entry, enable: true)
            } else {
                changeInstalledEntry(entry, remove: false)
            }
        })
        let favoriteEntry = isFavoriteEntry(entry)
        menu.addAction(UIAlertAction(title: localize(favoriteEntry ? "content.unfavorite" : "content.favorite", nil),
                                     style: .default) { [self] _ in
            toggleFavoriteEntry(entry)
        })
        if entry.dict("update") != nil {
            menu.addAction(UIAlertAction(title: localize("mods.install.update", nil), style: .default) { [self] _ in
                runInstalledVersion(entry.dict("update"), entry: entry, enable: false)
            })
        }
        if entry.dict("project") != nil {
            menu.addAction(UIAlertAction(title: localize("mods.installed.versions", nil), style: .default) { [self] _ in
                let vc = ModrinthVersionsViewController(style: .insetGrouped)
                vc.project = entry.dict("project")
                vc.filters = profileDefaults
                navigationController?.pushViewController(vc, animated: true)
            })
        }
        let removeTitle = localize(contentType() == "mod" ? "mods.installed.remove" : "content.installed.remove", nil)
        menu.addAction(UIAlertAction(title: removeTitle, style: .destructive) { [self] _ in
            let confirm = UIAlertController(
                title: removeTitle,
                message: String(format: localize(contentType() == "mod"
                                                    ? "mods.installed.remove_confirm"
                                                    : "content.installed.remove_confirm", nil),
                                entry.string("filename") ?? ""),
                preferredStyle: .alert)
            confirm.addAction(UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil))
            confirm.addAction(UIAlertAction(title: removeTitle, style: .destructive) { [self] _ in
                changeInstalledEntry(entry, remove: true)
            })
            present(confirm, animated: true, completion: nil)
        })
        menu.addAction(UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil))
        let cell = tableView.cellForRow(at: indexPath)
        menu.popoverPresentationController?.sourceView = cell ?? view
        menu.popoverPresentationController?.sourceRect = cell?.bounds
            ?? CGRect(x: view.bounds.size.width / 2, y: view.bounds.size.height / 2, width: 1, height: 1)
        searchBar.resignFirstResponder()
        present(menu, animated: true, completion: nil)
    }

    func pickCategories() {
        let picker = ModrinthCategoriesViewController(style: .insetGrouped)
        picker.records = categoryCatalog
        picker.categories = categoryCatalog?.compactMap { $0.string("id") }
        picker.provider = provider
        picker.contentType = contentType()
        picker.selectedCategories = NSMutableSet(array: filters["categories"] as? [String] ?? [])
        let context = profileSignature
        let provider = provider
        picker.catalogLoaded = { [weak self] categories in
            if self?.provider == provider { self?.categoryCatalog = categories }
        }
        picker.selectionApplied = { [weak self] categories in
            guard let self,
                  context?.isEqual(profileSignature) ?? (profileSignature == nil),
                  self.provider == provider else { return }
            if (filters["categories"] as? [String]) == categories { return }
            filters["categories"] = categories
            reloadSearch()
        }
        let navigation = UINavigationController(rootViewController: picker)
        navigation.modalPresentationStyle = .formSheet
        navigation.preferredContentSize = CGSize(width: 420, height: 720)
        searchBar.resignFirstResponder()
        present(navigation, animated: true, completion: nil)
    }

    func editMinecraftVersion() {
        let alert = UIAlertController(title: localize("mods.filter.minecraft", nil),
                                      message: localize("mods.filter.minecraft_help", nil),
                                      preferredStyle: .alert)
        alert.addTextField { [self] field in
            field.text = filters.string("mcVersion")
            field.placeholder = profileDefaults.string("mcVersion")
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: localize("Done", nil), style: .default) { [self] _ in
            filters["mcVersion"] = alert.textFields?.first?.text?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            reloadSearch()
        })
        present(alert, animated: true, completion: nil)
    }

    func pickValues(_ values: [String], key: String, indexPath: IndexPath) {
        let cell = tableView.cellForRow(at: indexPath)
        let alert = UIAlertController(title: cell?.textLabel?.text, message: nil, preferredStyle: .actionSheet)
        for value in values {
            var title = key == "loader" ? MRLoaderTitle(value) : sortTitle(value)
            if filters.string(key) == value { title = "✓ " + title }
            alert.addAction(UIAlertAction(title: title, style: .default) { [self] _ in
                filters[key] = value
                reloadSearch()
            })
        }
        alert.addAction(UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil))
        alert.popoverPresentationController?.sourceView = cell
        alert.popoverPresentationController?.sourceRect = cell?.bounds ?? .zero
        present(alert, animated: true, completion: nil)
    }
}

@objc(LauncherResourcePacksViewController)
class LauncherResourcePacksViewController: ModrinthModsViewController {
    override func contentType() -> String { "resourcepack" }
    override func imageName() -> String { "paintpalette" }
}

@objc(LauncherShaderPacksViewController)
class LauncherShaderPacksViewController: ModrinthModsViewController {
    override func contentType() -> String { "shader" }
    override func imageName() -> String { "sun.max" }
}
