//
//  LauncherPrefManageJREViewController.swift
//  Amethyst-iOS
//
//  Swift (UIKit) conversion of LauncherPrefManageJREViewController.m.
//  Same layout, order, strings and behaviour; no redesign.
//
//  Bridging header is assumed to expose the existing core headers:
//  external/Apple/WFWorkflowProgressView.h, LauncherNavigationController.h,
//  LauncherPreferences.h (getPrefObject/setPrefObject),
//  NSFileManager+NRFileManager.h (nr_getAllocatedSize), UIKit+hook.h
//  (the private UIContextMenuInteraction/_UIContextMenuStyle declarations),
//  ios_uikit_bridge.h (showDialog), utils.h (localize/currentVC), and
//  <lzma.h> from external/lzma (linked as `lzma` in CMakeLists.txt).
//  WFWorkflowProgressView and _UIContextMenuStyle are private classes, so
//  they are reached through NSClassFromString/KVC exactly as the original
//  reached WFWorkflowProgressView by name after dlopen-ing its framework.
//

import UIKit
import UniformTypeIdentifiers
import Darwin

// 0 is reserved for default pickers
// INT_MAX is reserved for invalid runtimes
// Int32, matching NSNumber.intValue, so every comparison below is
// Int32-to-Int32 with no conversions.
private let DEFAULT_JRE: Int32 = 0
private let INVALID_JRE: Int32 = Int32.max

// https://www.gnu.org/software/tar/manual/html_node/Standard.html
// TarHeader field offsets in the 512-byte header block:
//   name[100] mode[8] unused1[16] size[12] unused2[20]
//   typeflag linkname[100] unused3[...]
private enum TarHeader {
    static let nameOffset = 0
    static let nameLength = 100
    static let sizeOffset = 124
    static let sizeLength = 12
    static let typeflagOffset = 156
    static let linknameOffset = 157
    static let linknameLength = 100
}

private var currentProgressView: UIControl?

// Associated-object keys, as @"internalJRE" / @"installing" were in the
// Objective-C original.
private enum RuntimeAssocKeys {
    static var internalJRE: UInt8 = 0
    static var installing: UInt8 = 0
}

@objc(LauncherPrefManageJREViewController)
final class LauncherPrefManageJREViewController: UITableViewController,
    UIContextMenuInteractionDelegate, UIDocumentPickerDelegate {

    // Runtime names stay NSString objects in NSMutableArrays, as in the
    // original, because "internalJRE"/"installing" are associated objects
    // hung off the name strings themselves.
    private var javaRuntimes: NSMutableDictionary = [:]
    private var sortedJavaVersions: [NSNumber] = []
    private var selectedRTTags: [String] = []
    private var selectedRuntimes: NSMutableDictionary = [:]
    private var currentMenu: UIMenu?
    private var installingIndexPath: IndexPath?

    private var ameHome: String {
        if let value = getenv("AME_HOME") {
            return String(cString: value)
        }
        return "(null)"
    }

    @objc class func currentInstance() -> LauncherPrefManageJREViewController? {
        guard let splitVC = currentVC() as? UISplitViewController,
              splitVC.viewControllers.count > 1,
              let nav = splitVC.viewControllers[1] as? LauncherNavigationController,
              let top = nav.topViewController as? LauncherPrefManageJREViewController
        else { return nil }
        return top
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = localize("preference.title.manage_runtime", nil)

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "plus"), style: .plain,
            target: self, action: #selector(actionImportRuntime))

        tableView = UITableView(frame: .zero, style: .insetGrouped)
        tableView.keyboardDismissMode = .interactive

        javaRuntimes = [
            NSNumber(value: DEFAULT_JRE): NSMutableArray(array: [
                "preference.manage_runtime.default.1165",
                "preference.manage_runtime.default.117",
                "launcher.menu.execute_jar",
            ]),
        ]
        sortedJavaVersions = [NSNumber(value: DEFAULT_JRE)]

        selectedRTTags = ["1_16_5_older", "1_17_newer", "execute_jar"]
        if let runtimes = getPrefObject("java.java_homes") as? NSMutableDictionary {
            selectedRuntimes = runtimes
        } else if let runtimes = getPrefObject("java.java_homes") as? NSDictionary {
            selectedRuntimes = runtimes.mutableCopy() as! NSMutableDictionary
        } else {
            selectedRuntimes = [:]
        }

        let internalPath = "\(Bundle.main.bundlePath)/java_runtimes"
        let externalPath = "\(ameHome)/java_runtimes"
        listJRE(inPath: internalPath, markInternal: true)
        listJRE(inPath: externalPath, markInternal: false)

        // Load WFWorkflowProgressView
        dlopen("/System/Library/PrivateFrameworks/WorkflowUIServices.framework/WorkflowUIServices",
               RTLD_GLOBAL)
    }

    @objc class func actionCancelImportRuntime() {
        guard let splitVC = currentVC() as? UISplitViewController,
              splitVC.viewControllers.count > 1,
              let nav = splitVC.viewControllers[1] as? LauncherNavigationController
        else { return }
        nav.progressViewMain.observedProgress?.cancel()
    }

    @objc private func actionImportRuntime() {
        let documentPicker = UIDocumentPickerViewController(
            forOpeningContentTypes: [UTType(mimeType: "application/x-xz")!])
        documentPicker.delegate = self
        documentPicker.modalPresentationStyle = .formSheet
        present(documentPicker, animated: true, completion: nil)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentAt url: URL) {
        let nav = navigationController as! LauncherNavigationController
        nav.setInteractionEnabled(false, forDownloading: false)

        _ = url.startAccessingSecurityScopedResource()
        let xzSize = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size]
            as? UInt64 ?? 0

        let totalProgress = Progress(totalUnitCount: Int64(xzSize))
        let fileProgress = Progress(totalUnitCount: 0)
        nav.progressViewMain.observedProgress = totalProgress
        nav.progressViewSub.observedProgress = fileProgress

        DispatchQueue.global(qos: .default).async { [weak self] in
            guard let self else { return }
            let path = url.path
            let outPath = "\(self.ameHome)/java_runtimes/"
                + (String(path.dropLast(7)) as NSString).lastPathComponent
            let error = Self.extractTarXZ(
                path, to: outPath, progress: totalProgress,
                fileProgress: fileProgress) { name in
                    let completedSize = ByteCountFormatter.string(
                        fromByteCount: fileProgress.completedUnitCount, countStyle: .memory)
                    let totalSize = ByteCountFormatter.string(
                        fromByteCount: fileProgress.totalUnitCount, countStyle: .memory)
                    nav.progressText.text = "(\(completedSize) / \(totalSize)) \(name)"
                    currentProgressView?.setValue(
                        NSNumber(value: totalProgress.fractionCompleted),
                        forKey: "fractionCompleted")
                }
            url.stopAccessingSecurityScopedResource()

            if let error {
                showDialog(localize("Error", nil), error)
            }

            DispatchQueue.main.async {
                let vc = Self.currentInstance()
                currentProgressView = nil

                if (error != nil || totalProgress.isCancelled),
                   let installingIndexPath = vc?.installingIndexPath {
                    vc?.removeRuntime(at: installingIndexPath)
                } else {
                    // Messaging a nil vc in the original read section/row 0.
                    let installingIndexPath = vc?.installingIndexPath
                        ?? IndexPath(row: 0, section: 0)
                    let version = self.sortedJavaVersions[installingIndexPath.section]
                    let name = (self.javaRuntimes[version] as! NSMutableArray)[
                        installingIndexPath.row] as! NSString
                    objc_setAssociatedObject(name, &RuntimeAssocKeys.installing, NSNumber(value: false),
                                             .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                }
                vc?.installingIndexPath = nil
                vc?.tableView.reloadData()

                nav.setInteractionEnabled(true, forDownloading: false)
                nav.progressViewMain.observedProgress = nil
                nav.progressViewSub.observedProgress = nil
                nav.progressText.text = ""
            }
        }
    }

    // MARK: - Table view

    override func numberOfSections(in tableView: UITableView) -> Int {
        return sortedJavaVersions.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sortedJavaVersions[section].int32Value {
        case DEFAULT_JRE:
            return localize("preference.manage_runtime.header.default", nil)
        case INVALID_JRE:
            return localize("preference.manage_runtime.header.invalid", nil)
        default:
            return "Java \(sortedJavaVersions[section])"
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch sortedJavaVersions[section].int32Value {
        case DEFAULT_JRE:
            return localize("preference.manage_runtime.footer.default", nil)
        case 8:
            return localize("preference.manage_runtime.footer.java8", nil)
        case 17:
            return localize("preference.manage_runtime.footer.java17", nil)
        default:
            return nil
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return (javaRuntimes[sortedJavaVersions[section]] as? NSMutableArray)?.count ?? 0
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch indexPath.section {
        case 0: return self.tableView(tableView, cellForDefaultRowAt: indexPath)
        default: return self.tableView(tableView, cellForRuntimeRowAt: indexPath)
        }
    }

    private func tableView(_ tableView: UITableView,
                           cellForDefaultRowAt indexPath: IndexPath) -> UITableViewCell {
        var cell = tableView.dequeueReusableCell(withIdentifier: "DefaultCell")
        if cell == nil {
            cell = UITableViewCell(style: .value1, reuseIdentifier: "DefaultCell")
            cell!.accessoryType = .disclosureIndicator
        }
        let names = javaRuntimes[NSNumber(value: DEFAULT_JRE)] as! NSMutableArray
        cell!.textLabel?.text = localize(names[indexPath.row] as! String, nil)
        let selected = selectedRuntimes["0"] as? NSDictionary
        let value = selected?[selectedRTTags[indexPath.row]]
        cell!.detailTextLabel?.text = "Java \(value.map { "\($0)" } ?? "(null)")"
        return cell!
    }

    private func tableView(_ tableView: UITableView,
                           cellForRuntimeRowAt indexPath: IndexPath) -> UITableViewCell {
        var cell = tableView.dequeueReusableCell(withIdentifier: "RTCell")
        if cell == nil {
            cell = UITableViewCell(style: .subtitle, reuseIdentifier: "RTCell")
        }
        let resultCell = cell!
        let version = sortedJavaVersions[indexPath.section]
        let name = (javaRuntimes[version] as! NSMutableArray)[indexPath.row] as! NSString
        let isInternal = (objc_getAssociatedObject(name, &RuntimeAssocKeys.internalJRE) as? NSNumber)?.boolValue ?? false
        let isInstalling = (objc_getAssociatedObject(name, &RuntimeAssocKeys.installing) as? NSNumber)?.boolValue ?? false
        if isInternal {
            resultCell.textLabel?.text = "[Internal] \(name)"
        } else {
            resultCell.textLabel?.text = name as String
        }

        if isInstalling {
            installingIndexPath = indexPath

            if currentProgressView == nil {
                let progressClass = NSClassFromString("WFWorkflowProgressView") as! UIControl.Type
                currentProgressView = progressClass.init(
                    frame: CGRect(x: 0, y: 0, width: 30, height: 30))
                currentProgressView?.setValue(view.tintColor, forKey: "resolvedTintColor")
                currentProgressView?.addTarget(
                    Self.self, action: #selector(Self.actionCancelImportRuntime),
                    for: .primaryActionTriggered)
            }

            resultCell.accessoryView = currentProgressView
        } else {
            resultCell.accessoryView = nil
        }

        // Set checkmark; with internal runtime it's a bit tricky to check
        if (selectedRuntimes[version.stringValue] as? String) == (name as String) ||
            (isInternal && (selectedRuntimes[version.stringValue] as? String) == "internal") {
            resultCell.accessoryType = .checkmark
        } else {
            resultCell.accessoryType = .none
        }

        // Display size
        let runtimeName = name as String
        DispatchQueue.global(qos: .default).async { [weak self] in
            var folderSize: UInt64 = 0
            let directory = "\(isInternal ? Bundle.main.bundlePath : (self?.ameHome ?? "(null)"))"
                + "/java_runtimes/\(runtimeName)"
            FileManager.default.nr_getAllocatedSize(
                &folderSize, ofDirectoryAt: URL(fileURLWithPath: directory), error: nil)
            DispatchQueue.main.async { [weak self] in
                resultCell.detailTextLabel?.text =
                    "\(self?.javaVersion(forPath: directory) ?? "") - "
                    + ByteCountFormatter.string(fromByteCount: Int64(folderSize),
                                                countStyle: .memory)
            }
        }

        return resultCell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        if indexPath.section == 0 {
            self.tableView(tableView, openPickerAt: indexPath,
                           minVersion: indexPath.row == 1 ? 17 : 8)
            return
        } else if sortedJavaVersions[indexPath.section].int32Value == INVALID_JRE {
            return
        }

        // Update preference
        let version = sortedJavaVersions[indexPath.section]
        let name = (javaRuntimes[version] as! NSMutableArray)[indexPath.row] as! NSString
        let isInternal = (objc_getAssociatedObject(name, &RuntimeAssocKeys.internalJRE) as? NSNumber)?.boolValue ?? false
        if isInternal {
            selectedRuntimes[version.stringValue] = "internal"
        } else {
            selectedRuntimes[version.stringValue] = name
        }
        setPrefObject("java.java_homes", selectedRuntimes)

        // Update checkmark
        let runtimeCount = self.tableView(tableView, numberOfRowsInSection: indexPath.section)
        for i in 0..<runtimeCount {
            let cell = self.tableView.cellForRow(
                at: IndexPath(row: i, section: indexPath.section))
            if i == indexPath.row {
                cell?.accessoryType = .checkmark
            } else {
                cell?.accessoryType = .none
            }
        }
    }

    // MARK: - Context Menu configuration

    private func tableView(_ tableView: UITableView, openPickerAt indexPath: IndexPath,
                           minVersion minVer: Int32) {
        let cell = tableView.cellForRow(at: indexPath)!

        var menuItems: [UIAction] = []
        for i in 1..<sortedJavaVersions.count {
            if sortedJavaVersions[i].int32Value < minVer ||
                sortedJavaVersions[i].int32Value == INVALID_JRE {
                continue
            }
            let version = self.tableView(tableView, titleForHeaderInSection: i)!
            let sortedVersion = sortedJavaVersions[i]
            menuItems.append(UIAction(title: version, image: nil, identifier: nil) { [weak self] _ in
                guard let self else { return }
                cell.detailTextLabel?.text = version
                (self.selectedRuntimes["0"] as? NSMutableDictionary)?[
                    self.selectedRTTags[indexPath.row]] = sortedVersion.stringValue
                setPrefObject("java.java_homes", self.selectedRuntimes)
            })
        }

        cell.detailTextLabel?.interactions = []

        if menuItems.isEmpty {
            menuItems.append(UIAction(
                title: localize("None", nil), image: nil, identifier: nil) { _ in })
        }

        currentMenu = UIMenu(title: cell.textLabel?.text ?? "", children: menuItems)
        let interaction = UIContextMenuInteraction(delegate: self)
        cell.detailTextLabel?.addInteraction(interaction)
        // -[UIContextMenuInteraction _presentMenuAtLocation:] (UIKit+hook.h)
        let selector = Selector(("_presentMenuAtLocation:"))
        typealias PresentMenu = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        guard interaction.responds(to: selector),
              let imp = interaction.method(for: selector) else { return }
        let presentMenu = unsafeBitCast(imp, to: PresentMenu.self)
        presentMenu(interaction, selector, .zero)
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.currentMenu
        }
    }

    // -[_UIContextMenuStyle] private delegate hook (UIKit+hook.h).
    @objc(_contextMenuInteraction:styleForMenuWithConfiguration:)
    func _contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        styleForMenuWith configuration: UIContextMenuConfiguration) -> AnyObject {
        let styleClass = NSClassFromString("_UIContextMenuStyle") as! NSObject.Type
        let style = styleClass.perform(Selector(("defaultStyle"))).takeUnretainedValue()
        // _UIContextMenuLayoutCompactMenu
        style.setValue(NSNumber(value: 3), forKey: "preferredLayout")
        return style
    }

    override func tableView(_ tableView: UITableView,
                            commit editingStyle: UITableViewCell.EditingStyle,
                            forRowAt indexPath: IndexPath) {
        if editingStyle != .delete { return }

        let cell = self.tableView.cellForRow(at: indexPath)
        let title = localize("preference.title.confirm", nil)
        let message = String(
            format: localize("preference.title.confirm.delete_runtime", nil),
            cell?.textLabel?.text ?? "(null)")
        let confirmAlert = UIAlertController(title: title, message: message,
                                             preferredStyle: .actionSheet)
        confirmAlert.popoverPresentationController?.sourceView = cell
        confirmAlert.popoverPresentationController?.sourceRect = cell?.bounds ?? .zero
        let ok = UIAlertAction(title: localize("OK", nil), style: .destructive) { [weak self] _ in
            guard let self else { return }
            let directory = "\(self.ameHome)/java_runtimes/\(cell?.textLabel?.text ?? "")"
            do {
                try FileManager.default.removeItem(atPath: directory)
                self.removeRuntime(at: indexPath)
                self.tableView.reloadData()
            } catch {
                showDialog(localize("Error", nil), error.localizedDescription)
            }
        }
        let cancel = UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil)
        confirmAlert.addAction(cancel)
        confirmAlert.addAction(ok)
        present(confirmAlert, animated: true, completion: nil)
    }

    override func tableView(_ tableView: UITableView,
                            editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle {
        let version = sortedJavaVersions[indexPath.section]
        let name = (javaRuntimes[version] as! NSMutableArray)[indexPath.row] as! NSString
        let isInternal = (objc_getAssociatedObject(name, &RuntimeAssocKeys.internalJRE) as? NSNumber)?.boolValue ?? false
        let fractionCompleted = (currentProgressView?.value(forKey: "fractionCompleted")
            as? NSNumber)?.doubleValue ?? 0
        let isInstalling = ((objc_getAssociatedObject(name, &RuntimeAssocKeys.installing) as? NSNumber)?.boolValue ?? false)
            && fractionCompleted > 0.0
        if isInternal || isInstalling {
            return .none
        } else {
            return .delete
        }
    }

    // MARK: - Version parser

    private func javaVersion(forPath path: String) -> String {
        let releasePath = (path as NSString).appendingPathComponent("release")
        let content: String
        do {
            content = try String(contentsOfFile: releasePath, encoding: .utf8)
        } catch {
            return "Error: \(error.localizedDescription)"
        }

        return content.components(separatedBy: "JAVA_VERSION=\"")[1]
            .components(separatedBy: "\"")[0]
    }

    private func majorVersion(forFullVersion version: String) -> NSNumber {
        if version.hasPrefix("1.8.0") {
            return NSNumber(value: 8)
        } else if version.hasPrefix("Error: ") {
            return NSNumber(value: INVALID_JRE)
        } else {
            return NSNumber(value: Int32(version.components(separatedBy: ".")[0]) ?? 0)
        }
    }

    private func majorVersion(forPath path: String) -> NSNumber {
        return majorVersion(forFullVersion: javaVersion(forPath: path))
    }

    private func addRuntimePath(_ path: String, markInternal: Bool) {
        let majorVer = majorVersion(forPath: path)
        if javaRuntimes[majorVer] == nil {
            javaRuntimes[majorVer] = NSMutableArray()
            sortedJavaVersions.append(majorVer)
            sortedJavaVersions.sort { $0.compare($1) == .orderedAscending }
        }

        let file = (path as NSString).lastPathComponent as NSString
        objc_setAssociatedObject(file, &RuntimeAssocKeys.internalJRE, NSNumber(value: markInternal),
                                 .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        if !markInternal {
            let installingDir = (path as NSString).appendingPathComponent(".installing")
            let markInstalling = FileManager.default.fileExists(atPath: installingDir)
            objc_setAssociatedObject(file, &RuntimeAssocKeys.installing, NSNumber(value: markInstalling),
                                     .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }

        (javaRuntimes[majorVer] as! NSMutableArray).add(file)
    }

    private func removeRuntime(at indexPath: IndexPath) {
        let cell = tableView.cellForRow(at: indexPath)
        let version = sortedJavaVersions[indexPath.section]
        let name = (javaRuntimes[version] as! NSMutableArray)[indexPath.row] as! NSString

        (javaRuntimes[version] as! NSMutableArray).remove(name)
        if (javaRuntimes[version] as! NSMutableArray).count == 0 {
            javaRuntimes.removeObject(forKey: version)
            selectedRuntimes.removeObject(forKey: version.stringValue)
            sortedJavaVersions.removeAll { $0 == version }
        } else if cell?.accessoryType == .checkmark {
            selectedRuntimes[version.stringValue] =
                (javaRuntimes[version] as! NSMutableArray)[0]
        }

        setPrefObject("java.java_homes", selectedRuntimes)
    }

    private func listJRE(inPath path: String, markInternal: Bool) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(atPath: path)) ?? []
        for file in files {
            let rtPath = (path as NSString).appendingPathComponent(file)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: rtPath, isDirectory: &isDir)
            if isDir.boolValue {
                addRuntimePath(rtPath, markInternal: markInternal)
            }
        }
    }

    // MARK: - Extract tar.xz

    private class func parseRuntimeInfo(_ path: String) -> NSDictionary {
        let releaseFile = (path as NSString).appendingPathComponent("release")
        let content: String
        do {
            content = try String(contentsOfFile: releaseFile, encoding: .utf8)
        } catch {
            return ["Error": error.localizedDescription]
        }

        let dict = NSMutableDictionary()
        for line in content.components(separatedBy: .newlines) {
            if !line.isEmpty {
                let keyValue = String(line.dropLast()).components(separatedBy: "=\"")
                dict[keyValue[0]] = keyValue[1]
            }
        }
        return dict
    }

    private class func validateRuntimeInfo(_ path: String) -> String? {
        let dict = parseRuntimeInfo(path)

        if let error = dict["Error"] as? String {
            return error
        } else if (dict["OS_ARCH"] as? String) != "aarch64" {
            return "Wrong runtime architecture: \(dict["OS_ARCH"] as? String ?? "(null)") (need aarch64)"
        } else if (dict["OS_NAME"] as? String) != "Darwin" {
            return "Wrong runtime platform: \(dict["OS_NAME"] as? String ?? "(null)") (need Darwin)"
        }

        DispatchQueue.main.async {
            currentInstance()?.addRuntimePath(path, markInternal: false)
            currentInstance()?.tableView.reloadData()
        }

        DispatchQueue.main.async {
            if let vc = currentInstance() {
                vc.tableView.scrollToRow(at: vc.installingIndexPath!,
                                         at: .bottom, animated: true)
            }
        }
        return nil
    }

    private class func lzmaErrorDescription(forCode code: lzma_ret) -> String {
        switch code {
        case LZMA_MEM_ERROR:
            return "Memory allocation failed"
        case LZMA_FORMAT_ERROR:
            return "The input is not in the .xz format"
        case LZMA_OPTIONS_ERROR:
            return "Unsupported compression options"
        case LZMA_DATA_ERROR:
            return "Compressed file is corrupt"
        case LZMA_BUF_ERROR:
            return "Compressed file is truncated or otherwise corrupt"
        default:
            return "Unknown error, possibly a bug"
        }
    }

    // Reference: https://github.com/xz-mirror/xz/blob/master/doc/examples/02_decompress.c
    private class func extractTarXZ(
        _ inPath: String, to outPath: String, progress: Progress,
        fileProgress: Progress, fileCallback: @escaping (String) -> Void) -> String? {
        let installingDir = (outPath as NSString).appendingPathComponent(".installing")
        try? FileManager.default.createDirectory(
            atPath: installingDir, withIntermediateDirectories: true, attributes: nil)

        let inFile = InputStream(fileAtPath: inPath)!
        inFile.open()

        var msg: String?
        var strm = lzma_stream()
        var action = LZMA_RUN
        // uint8_t inbuf[BUFSIZ], outbuf[512] in the original (BUFSIZ is 1024).
        var inbuf = [UInt8](repeating: 0, count: 1024)
        var outbuf = [UInt8](repeating: 0, count: 512)

        // LZMA_CONCATENATED is a liblzma macro (0x08), so it is not
        // imported into Swift like the LZMA_* enum cases are.
        var ret = lzma_stream_decoder(&strm, UInt64.max, UInt32(0x08))
        if ret != LZMA_OK {
            return lzmaErrorDescription(forCode: ret)
        }

        strm.next_in = nil
        strm.avail_in = 0
        strm.avail_out = outbuf.count

        var currFileHeader = [UInt8](repeating: 0, count: 512)
        var currFileName: String?
        var currFileOut: OutputStream?
        var currFileOff = 0
        var currFileSize = 0
        var inbufFilled = 0

        func headerString(offset: Int, length: Int) -> String {
            let bytes = Array(currFileHeader[offset..<(offset + length)])
            let end = bytes.firstIndex(of: 0) ?? bytes.count
            return String(bytes: bytes[..<end], encoding: .utf8) ?? ""
        }

        extraction: while !progress.isCancelled {
            if strm.avail_in == 0 && inFile.hasBytesAvailable {
                // Count first: reading inbuf.count in the same call that
                // takes &inbuf is an overlapping access to inbuf.
                let inbufCount = inbuf.count
                let readCount = inFile.read(&inbuf, maxLength: inbufCount)
                if readCount == -1 {
                    msg = inFile.streamError?.localizedDescription
                    break
                }
                strm.avail_in = readCount
                inbufFilled = readCount
                if !inFile.hasBytesAvailable {
                    action = LZMA_FINISH
                }
            }

            ret = inbuf.withUnsafeBufferPointer { inPointer in
                outbuf.withUnsafeMutableBufferPointer { outPointer in
                    strm.next_in = inPointer.baseAddress?
                        .advanced(by: inbufFilled - strm.avail_in)
                    // outPointer.count, not outbuf.count: reading outbuf
                    // inside its own withUnsafeMutableBufferPointer is an
                    // overlapping access.
                    strm.next_out = outPointer.baseAddress?
                        .advanced(by: outPointer.count - strm.avail_out)
                    return lzma_code(&strm, action)
                }
            }
            if strm.avail_out == 0 || ret == LZMA_STREAM_END {
                if let fileOut = currFileOut {
                    let remaining = currFileSize - currFileOff
                    let writeSize = min(outbuf.count, remaining)
                    currFileOff += writeSize
                    // Avoid overloading the main queue
                    if currFileOff % 102400 == 0 {
                        let completed = Int64(currFileOff)
                        let name = currFileName ?? ""
                        DispatchQueue.main.async {
                            fileProgress.completedUnitCount = completed
                            fileCallback(name)
                        }
                    }
                    let written = outbuf.withUnsafeBufferPointer { pointer in
                        fileOut.write(pointer.baseAddress!, maxLength: writeSize)
                    }
                    if written != writeSize {
                        msg = "\(headerString(offset: TarHeader.nameOffset, length: TarHeader.nameLength)): \(fileOut.streamError.map { "\($0)" } ?? "(null)")"
                        break
                    } else if currFileOff >= currFileSize {
                        fileOut.close()
                        currFileOut = nil
                        if currFileName == "./release" {
                            msg = validateRuntimeInfo(outPath)
                            if msg != nil { break extraction }
                        }
                    }
                } else {
                    currFileHeader = outbuf
                    if currFileHeader[TarHeader.nameOffset] == 0 {
                        // EOF
                        break
                    }
                    let headerName = headerString(
                        offset: TarHeader.nameOffset, length: TarHeader.nameLength)
                    let absPath = "\(outPath)/\(headerName)"
                    let typeflag = currFileHeader[TarHeader.typeflagOffset]
                    switch typeflag {
                    case UInt8(ascii: "0"), 0: // File
                        currFileName = headerName
                        currFileOff = 0
                        fileProgress.completedUnitCount = 0
                        let sizeString = headerString(
                            offset: TarHeader.sizeOffset, length: TarHeader.sizeLength)
                        currFileSize = Int(strtol(sizeString, nil, 8))
                        fileProgress.totalUnitCount = Int64(currFileSize)
                        NSLog("[RuntimeUnpack] Extracting %@", currFileName!)
                        let name = currFileName!
                        DispatchQueue.main.async {
                            fileCallback(name)
                        }

                        currFileOut = OutputStream(toFileAtPath: absPath, append: false)
                        currFileOut?.open()
                    case UInt8(ascii: "2"): // Symlink
                        let linkname = headerString(
                            offset: TarHeader.linknameOffset, length: TarHeader.linknameLength)
                        // As in the original: the link is created at the
                        // header name relative to the current directory.
                        _ = symlink(linkname, headerName)
                    case UInt8(ascii: "5"): // Folder
                        do {
                            try FileManager.default.createDirectory(
                                atPath: absPath, withIntermediateDirectories: true,
                                attributes: nil)
                        } catch {
                            msg = "\(headerName): \(error)"
                            break extraction
                        }
                    default: // Ignore everything else
                        if typeflag < UInt8(ascii: "0") && typeflag > UInt8(ascii: "7")
                            && (typeflag != UInt8(ascii: "x") && typeflag != UInt8(ascii: "g")) {
                            msg = "Invalid typeflag \(Character(UnicodeScalar(typeflag)))"
                            break extraction
                        }
                        NSLog("[RuntimeUnpack] Skipped %@ (typeflag %c)",
                              headerName, Int32(typeflag))
                    }
                }

                strm.avail_out = outbuf.count

                progress.completedUnitCount = Int64(strm.total_in)
            }

            if ret == LZMA_STREAM_END {
                break
            } else if ret != LZMA_OK {
                msg = lzmaErrorDescription(forCode: ret)
                break
            }
        }

        // cleanup:
        if msg != nil || progress.isCancelled {
            try? FileManager.default.removeItem(atPath: outPath)
        } else {
            try? FileManager.default.removeItem(atPath: installingDir)
        }
        lzma_end(&strm)
        inFile.close()
        currFileOut?.close()
        return msg
    }
}
