import UIKit

// Swift port of ModpackInstallViewController.m. Same layout, order, strings
// and behaviour; no redesign. The Modrinth | CurseForge provider toggle and
// the modpack APIs (ModpackAPI/ModrinthAPI/CurseForgeAPI) are used as-is
// through the bridging header, as are localize/showDialog and the
// AFNetworking UIImageView category.

@objc(ModpackInstallViewController)
class ModpackInstallViewController: UITableViewController, UISearchResultsUpdating, UIContextMenuInteractionDelegate {

    private var searchController: UISearchController!
    private var providerToggle: UISegmentedControl!
    private var currentMenu: UIMenu?
    private var list = NSMutableArray()
    private var filters = NSMutableDictionary()
    private var api: ModpackAPI!
    private var searchGeneration: UInt = 0
    private var isLoading = false

    override func viewDidLoad() {
        super.viewDidLoad()

        searchController = UISearchController(searchResultsController: nil)
        searchController.searchResultsUpdater = self
        searchController.obscuresBackgroundDuringPresentation = false
        navigationItem.searchController = searchController

        api = ModrinthAPI()
        providerToggle = UISegmentedControl(items: ["Modrinth", "CurseForge"])
        providerToggle.selectedSegmentIndex = 0
        providerToggle.accessibilityLabel = "Modpack provider"
        providerToggle.accessibilityIdentifier = "modpack-provider"
        providerToggle.addTarget(self, action: #selector(providerChanged(_:)), for: .valueChanged)
        let header = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: 52))
        providerToggle.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(providerToggle)
        NSLayoutConstraint.activate([
            providerToggle.topAnchor.constraint(equalTo: header.topAnchor, constant: 10),
            providerToggle.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            providerToggle.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -16),
            providerToggle.heightAnchor.constraint(equalToConstant: 32),
        ])
        tableView.tableHeaderView = header

        filters = [
            "isModpack": NSNumber(value: true),
            "contentType": "modpack",
            "name": " ",
            // mcVersion
        ] as NSMutableDictionary
        updateSearchResultsNow()
    }

    @objc func providerChanged(_ sender: UISegmentedControl) {
        api = sender.selectedSegmentIndex == 1 ? CurseForgeAPI() : ModrinthAPI()
        list = NSMutableArray()
        tableView.reloadData()
        // Same search text, different provider: force a fresh first page.
        loadSearchResultsWithPrevList(false, force: true)
    }

    private func apiForItem(_ item: NSDictionary) -> ModpackAPI {
        // Details and installs follow the pack's own provider, not whichever
        // segment happens to be selected when the menu is tapped.
        (item["provider"] as? String) == "curseforge" ? CurseForgeAPI() : ModrinthAPI()
    }

    @objc func loadSearchResultsWithPrevList(_ prevList: Bool, force: Bool) {
        let name = searchController.searchBar.text ?? ""
        if !prevList && !force && (filters["name"] as? String) == name {
            return
        }

        searchGeneration += 1
        let generation = searchGeneration
        let api = api!
        let filters = self.filters.mutableCopy() as! NSMutableDictionary
        filters["name"] = name
        let previous: NSMutableArray? = prevList ? list : nil
        switchToLoadingState()
        DispatchQueue.global(qos: .default).async { [self] in
            let result = api.searchMod(withFilters: filters as! [AnyHashable: Any], previousPageResult: previous)
            DispatchQueue.main.async { [self] in
                if generation != searchGeneration { return }
                self.filters["name"] = name
                switchToReadyState()
                if let result {
                    list = result
                } else if !prevList {
                    list = NSMutableArray()
                }
                tableView.reloadData()
                if result == nil {
                    // Stay on the screen so the other provider is one tap away.
                    showDialog(localize("Error", nil),
                               api.lastError?.localizedDescription ?? "Modpack search failed.")
                }
            }
        }
    }

    // Swift name differs from the UISearchResultsUpdating method below so
    // #selector is unambiguous; the Objective-C selector stays
    // updateSearchResults, as in the original.
    @objc(updateSearchResults) func updateSearchResultsNow() {
        loadSearchResultsWithPrevList(false, force: false)
    }

    func updateSearchResults(for searchController: UISearchController) {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(updateSearchResultsNow), object: nil)
        perform(#selector(updateSearchResultsNow), with: nil, afterDelay: 0.5)
    }

    @objc func actionClose() {
        navigationController?.dismiss(animated: true, completion: nil)
    }

    @objc func switchToLoadingState() {
        let indicator = UIActivityIndicatorView(style: .medium)
        navigationItem.rightBarButtonItem = UIBarButtonItem(customView: indicator)
        indicator.startAnimating()
        navigationController?.isModalInPresentation = true
        tableView.allowsSelection = false
        providerToggle.isEnabled = false
        isLoading = true
    }

    @objc func switchToReadyState() {
        let indicator = navigationItem.rightBarButtonItem?.customView as? UIActivityIndicatorView
        indicator?.stopAnimating()
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(actionClose))
        navigationController?.isModalInPresentation = false
        tableView.allowsSelection = true
        providerToggle.isEnabled = true
        isLoading = false
    }

    // MARK: - UIContextMenu

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [self] _ in
            currentMenu
        }
    }

    // Private UIKit hook, as in the Objective-C version:
    // -_contextMenuInteraction:styleForMenuWithConfiguration: returning an
    // _UIContextMenuStyle with preferredLayout 3
    // (_UIContextMenuLayoutCompactMenu). The class is private, so it is
    // reached by name through the runtime instead of a direct reference.
    @objc(_contextMenuInteraction:styleForMenuWithConfiguration:)
    func _contextMenuInteraction(_ interaction: UIContextMenuInteraction, styleForMenuWithConfiguration configuration: UIContextMenuConfiguration) -> NSObject? {
        guard let styleClass = NSClassFromString("_UIContextMenuStyle") as? NSObject.Type,
              let style = styleClass.perform(Selector(("defaultStyle")))?.takeUnretainedValue() as? NSObject else {
            return nil
        }
        style.setValue(NSNumber(value: 3), forKey: "preferredLayout")
        return style
    }

    // MARK: - UITableViewDataSource

    override func numberOfSections(in tableView: UITableView) -> Int {
        1
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        list.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell: UITableViewCell
        if let dequeuedCell = tableView.dequeueReusableCell(withIdentifier: "cell") {
            cell = dequeuedCell
        } else {
            cell = UITableViewCell(style: .subtitle, reuseIdentifier: "cell")
            cell.imageView?.contentMode = .scaleToFill
            cell.imageView?.clipsToBounds = true
        }

        let item = list[indexPath.row] as? NSDictionary ?? NSDictionary()
        cell.textLabel?.text = item["title"] as? String
        cell.detailTextLabel?.text = item["description"] as? String
        let fallbackImage = UIImage(named: "DefaultProfile")
        if let imageURL = item["imageUrl"] as? String, let url = URL(string: imageURL) {
            cell.imageView?.setImageWith(url, placeholderImage: fallbackImage)
        } else {
            cell.imageView?.image = fallbackImage
        }

        if !isLoading && !api.reachedLastPage && list.count > 0 && indexPath.row == list.count - 1 {
            loadSearchResultsWithPrevList(true, force: true)
        }

        return cell
    }

    @objc(showDetails:atIndexPath:) func showDetails(_ details: NSDictionary, at indexPath: IndexPath) {
        guard let cell = tableView.cellForRow(at: indexPath) else { return }
        let api = apiForItem(details)

        var menuItems: [UIAction] = []
        let versionNames = details["versionNames"] as? [String] ?? []
        let mcVersionNames = details["mcVersionNames"] as? [String] ?? []
        for (i, name) in versionNames.enumerated() {
            var nameWithVersion = name
            let mcVersion: String? = i < mcVersionNames.count ? mcVersionNames[i] : nil
            if let mcVersion, !mcVersion.isEmpty && !name.hasSuffix(mcVersion) {
                nameWithVersion = "\(name) - \(mcVersion)"
            }
            menuItems.append(UIAction(title: nameWithVersion, image: nil, identifier: nil) { [self] _ in
                actionClose()
                let tmpIconPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("icon.png")
                // -[UIImage _imageWithSize:] is private UIKit, as used by
                // the Objective-C version; reached through the runtime.
                var iconData: Data?
                if let image = cell.imageView?.image {
                    // The selector takes a CGSize by value, so it is called
                    // through its IMP rather than perform(_:with:).
                    typealias ImageWithSize = @convention(c) (AnyObject, Selector, CGSize) -> UIImage?
                    let selector = Selector(("_imageWithSize:"))
                    if image.responds(to: selector),
                       let rawImp = image.method(for: selector) {
                        let imp = unsafeBitCast(rawImp, to: ImageWithSize.self)
                        iconData = imp(image, selector, CGSize(width: 40, height: 40))?.pngData()
                    }
                }
                if let iconData {
                    try? iconData.write(to: URL(fileURLWithPath: tmpIconPath), options: .atomic)
                } else {
                    try? FileManager.default.removeItem(atPath: tmpIconPath)
                }
                api.installModpack(fromDetail: details as! [AnyHashable: Any], at: UInt(i))
            })
        }

        currentMenu = UIMenu(title: "", children: menuItems)
        let interaction = UIContextMenuInteraction(delegate: self)
        cell.detailTextLabel?.interactions = [interaction]
        // -[UIContextMenuInteraction _presentMenuAtLocation:] is private
        // UIKit, as used by the Objective-C version.
        typealias PresentMenu = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        let selector = Selector(("_presentMenuAtLocation:"))
        if interaction.responds(to: selector),
           let rawImp = interaction.method(for: selector) {
            let imp = unsafeBitCast(rawImp, to: PresentMenu.self)
            imp(interaction, selector, .zero)
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let item: NSMutableDictionary
        if let existingItem = list[indexPath.row] as? NSMutableDictionary {
            item = existingItem
        } else {
            item = (list[indexPath.row] as? NSDictionary)?.mutableCopy() as? NSMutableDictionary ?? NSMutableDictionary()
            list[indexPath.row] = item
        }
        if (item["versionDetailsLoaded"] as? NSNumber)?.boolValue == true {
            showDetails(item, at: indexPath)
            return
        }
        tableView.deselectRow(at: indexPath, animated: false)
        switchToLoadingState()
        let api = apiForItem(item)
        DispatchQueue.global(qos: .default).async { [self] in
            api.loadDetails(ofMod: item)
            DispatchQueue.main.async { [self] in
                switchToReadyState()
                let row = list.indexOfObjectIdentical(to: item)
                if row == NSNotFound { return }
                if (item["versionDetailsLoaded"] as? NSNumber)?.boolValue == true {
                    showDetails(item, at: IndexPath(row: row, section: 0))
                } else {
                    showDialog(localize("Error", nil),
                               api.lastError?.localizedDescription ?? "Could not load this modpack's versions.")
                }
            }
        }
    }
}
