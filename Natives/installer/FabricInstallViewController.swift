import UIKit

// Swift port of FabricInstallViewController.m. Same layout, order, strings
// and behaviour; no redesign. Core/launcher APIs are called as-is through
// the bridging header (PLPrefTableViewController, FabricUtils,
// LauncherProfileEditorViewController, AFNetworking, and the C helpers
// localize/showDialog/saveJSONToFile/debugLogEnabled/localVersionList).

@objc(FabricInstallViewController)
class FabricInstallViewController: PLPrefTableViewController {

    private var endpoints: NSDictionary?
    private var localKVO = NSMutableDictionary()
    // Loader metadata
    private var loaderMetadata: [NSDictionary]?
    private var loaderList = NSMutableArray()
    // Game metadata
    private var versionMetadata: [NSDictionary]?
    private var versionList = NSMutableArray()

    // The Objective-C version read the pref item back from the segmented
    // control with objc_getAssociatedObject(sender, @"item"), relying on
    // PLPrefTableViewController having stored it under that literal-string
    // key. A Swift string literal is not the same pointer, so the item is
    // attached here under our own key instead; the visible behaviour (which
    // item a segment change acts on) is identical.
    private static var itemKey: UInt8 = 0

    override func viewDidLoad() {
        // Setup navigation bar
        title = localize("profile.title.install_fabric_quilt", nil)
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(actionDone(_:)))
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(actionClose))

        // Setup appearance
        prefSectionsVisible = true

        // Setup preference getter and setter
        localKVO = [
            "gameVersion": "1.20.1",
            "loaderVendor": "Fabric",
            "loaderVersion": "0.14.22",
        ] as NSMutableDictionary
        getPreference = { [weak self] _, key in
            self?.localKVO[key as Any]
        }
        setPreference = { [weak self] _, key, value in
            if let key = key {
                self?.localKVO[key] = value
            }
        }

        let typePickSegment: CreateView = { [weak self] cell, _, _, item in
            guard let self, let cell, let item else { return }
            let view = UISegmentedControl(items: item["pickList"] as? [Any])
            view.addTarget(self, action: #selector(FabricInstallViewController.segmentChanged(_:)), for: .valueChanged)
            if view.selectedSegmentIndex == UISegmentedControl.noSegment {
                view.selectedSegmentIndex = 0
            }
            objc_setAssociatedObject(view, &FabricInstallViewController.itemKey, item, .OBJC_ASSOCIATION_ASSIGN)
            cell.accessoryView = view
        }

        versionList = NSMutableArray()
        loaderList = NSMutableArray()
        // typePickField is stored through KVC so the exact block object
        // PLPrefTableViewController created lands in the item:
        // PLPrefTableViewController recognises pick rows by pointer
        // comparison (item[@"type"] == self.typePickField), and a Swift
        // closure round-trip could hand back a different block object.
        let pickField: Any = value(forKey: "typePickField") ?? typePickField as Any
        prefContents = [[
            [
                "key": "gameType",
                "icon": "ladybug",
                "title": "preference.profile.title.version_type",
                "type": typePickSegment,
                "pickList": [localize("Release", nil) as Any, localize("Snapshot", nil) as Any],
                "action": { [weak self] (type: Int32) in
                    self?.changeVersionTypeTo(type)
                } as @convention(block) (Int32) -> Void,
            ] as NSDictionary,
            [
                "key": "gameVersion",
                "icon": "archivebox",
                "title": "preference.profile.title.version",
                "type": pickField,
                "pickKeys": versionList,
                "pickList": versionList,
            ] as NSDictionary,
            [
                "key": "loaderVendor",
                "icon": "folder.badge.gearshape",
                "title": "preference.profile.title.loader_vendor",
                "type": typePickSegment,
                "pickList": ["Fabric", "Quilt"],
                "action": { [weak self] (vendor: Int32) in
                    self?.fetchVersionEndpoints(vendor)
                } as @convention(block) (Int32) -> Void,
            ] as NSDictionary,
            [
                "key": "loaderType",
                "icon": "ladybug",
                "title": "preference.profile.title.loader_type",
                "type": typePickSegment,
                "pickList": [localize("Release", nil) as Any, "Unstable"],
                //localize("Unstable", nil)
                "action": { [weak self] (type: Int32) in
                    self?.changeLoaderTypeTo(type)
                } as @convention(block) (Int32) -> Void,
            ] as NSDictionary,
            [
                "key": "loaderVersion",
                "icon": "doc.badge.gearshape",
                "title": "preference.profile.title.loader_version",
                "type": pickField,
                "pickKeys": loaderList,
                "pickList": loaderList,
            ] as NSDictionary,
        ]]

        // Ensure views are loaded here
        super.viewDidLoad()

        // Init endpoint info
        endpoints = FabricUtils.endpoints()
        fetchVersionEndpoints(0)
    }

    @objc func fetchVersionEndpoints(_ type: Int32) {
        // Fetch version
        var errorShown = false
        let errorCallback: (URLSessionTask?, Error) -> Void = { [self] _, error in
            if !errorShown {
                errorShown = true
                if debugLogEnabled { NSLog("Error: %@", error as NSError) }
                showDialog(localize("Error", nil), error.localizedDescription)
                actionClose()
            }
        }
        let manager = AFHTTPSessionManager()
        let endpoint = endpoints?[localKVO["loaderVendor"] as Any] as? NSDictionary
        manager.get(endpoint?["game"] as? String ?? "", parameters: nil, headers: nil, progress: nil, success: { [self] _, response in
            let response = response as? [NSDictionary] ?? []
            if debugLogEnabled {
                NSLog("[%@ Installer] Got %d game versions", localKVO["loaderVendor"] as? String ?? "", response.count)
            }
            versionMetadata = response
            changeVersionTypeTo((localKVO["gameType_index"] as? NSNumber)?.int32Value ?? 0)
        }, failure: errorCallback)
        manager.get(endpoint?["loader"] as? String ?? "", parameters: nil, headers: nil, progress: nil, success: { [self] _, response in
            let response = response as? [NSDictionary] ?? []
            if debugLogEnabled {
                NSLog("[%@ Installer] Got %d loader versions", localKVO["loaderVendor"] as? String ?? "", response.count)
            }
            loaderMetadata = response
            changeLoaderTypeTo((localKVO["loaderType_index"] as? NSNumber)?.int32Value ?? 0)
        }, failure: errorCallback)
    }

    @objc func actionClose() {
        navigationController?.dismiss(animated: true, completion: nil)
    }

    @objc func actionDone(_ sender: UIBarButtonItem) {
        sender.isEnabled = false

        let endpoint = endpoints?[localKVO["loaderVendor"] as Any] as? NSDictionary
        let path = String(format: endpoint?["json"] as? String ?? "",
                          localKVO["gameVersion"] as? String ?? "",
                          localKVO["loaderVersion"] as? String ?? "")
        if debugLogEnabled {
            NSLog("[%@ Installer] Downloading %@", localKVO["loaderVendor"] as? String ?? "", path)
        }

        let manager = AFHTTPSessionManager()
        manager.get(path, parameters: nil, headers: nil, progress: nil, success: { [self] _, response in
            sender.isEnabled = true

            let response = response as? NSDictionary ?? NSDictionary()
            let gameDir = getenv("GAME_DIR").map { String(cString: $0) } ?? ""
            let versionID = response["id"] as? String ?? ""
            let jsonPath = String(format: "%@/versions/%@/%@.json", gameDir, versionID, versionID)
            try? FileManager.default.createDirectory(atPath: (jsonPath as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true, attributes: nil)
            if let error = saveJSONToFile(response as? [AnyHashable: Any] ?? [:], jsonPath) {
                showDialog(localize("Error", nil), error.localizedDescription)
            } else {
                localVersionList?.add([
                    "id": response["id"] as Any,
                    "type": "custom",
                ] as NSDictionary)
                // Jump to the profile editor
                let vc = LauncherProfileEditorViewController()
                vc.profile = [
                    "icon": endpoint?["icon"] as Any,
                    "name": response["id"] as Any,
                    "lastVersionId": response["id"] as Any,
                ] as NSMutableDictionary
                navigationController?.pushViewController(vc, animated: true)
            }
        }, failure: { [self] _, error in
            sender.isEnabled = true
            if debugLogEnabled { NSLog("Error: %@", error as NSError) }
            showDialog(localize("Error", nil), error.localizedDescription)
        })
    }

    @objc func changeTypeToStable(_ stable: Bool, forList list: NSMutableArray, fromMetadata metadata: [NSDictionary]?, atRow row: Int32, key: String) {
        list.removeAllObjects()

        for version in metadata ?? [] {
            if let stableValue = version["stable"] {
                // Fabric: has stable key
                if (stableValue as? NSNumber)?.boolValue != stable { continue }
            } else {
                // Quilt: has beta in the version name
                if ((version["version"] as? String)?.contains("beta") ?? false) == stable { continue }
            }
            if let versionString = version["version"] {
                list.add(versionString)
            }
        }
        localKVO[key] = list.firstObject
        tableView.reloadRows(at: [IndexPath(row: Int(row), section: 0)], with: .none)
    }

    @objc func changeLoaderTypeTo(_ type: Int32) {
        changeTypeToStable(type == 0, forList: loaderList, fromMetadata: loaderMetadata, atRow: 4, key: "loaderVersion")
    }

    @objc func changeVersionTypeTo(_ type: Int32) {
        changeTypeToStable(type == 0, forList: versionList, fromMetadata: versionMetadata, atRow: 1, key: "gameVersion")
    }

    @objc func segmentChanged(_ sender: UISegmentedControl) {
        guard let item = objc_getAssociatedObject(sender, &FabricInstallViewController.itemKey) as? NSDictionary,
              let key = item["key"] as? String else { return }
        localKVO[key] = sender.titleForSegment(at: sender.selectedSegmentIndex)
        localKVO[key + "_index"] = NSNumber(value: sender.selectedSegmentIndex)
        // as? to @convention(block) always fails at runtime; the stored
        // value is a block object, so cast it back by pointer like
        // PLPrefTableViewController does for its spec actions.
        if let rawAction = item["action"] {
            let invokeAction = unsafeBitCast(
                rawAction as AnyObject,
                to: (@convention(block) (Int32) -> Void).self)
            invokeAction(Int32(sender.selectedSegmentIndex))
        }
    }
}
