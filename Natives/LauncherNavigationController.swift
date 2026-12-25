//
//  LauncherNavigationController.swift
//
//  Swift port of LauncherNavigationController.m/.h. Same layout, order,
//  strings, constants and notification names; no redesign.
//  Assumes the bridging header imports the Objective-C core headers
//  (BaseAuthenticator.h, AFNetworking.h,
//  CustomControlsViewController.h, DownloadQueueManager.h,
//  JavaGUIViewController.h, JavaLauncher.h, LauncherMenuViewController.h,
//  LauncherPreferences.h, LauncherProfilesViewController.h,
//  LauncherWorldsHistory.h, MinecraftResourceDownloadTask.h,
//  PickTextField.h, PLPickerView.h, PLProfiles.h,
//  SurfaceViewController.h, UZKArchive.h, UIKit+hook.h,
//  ios_uikit_bridge.h, utils.h, jit/BuiltinJIT.h, jit/LoopbackVPN.h).
//

import UIKit
import UniformTypeIdentifiers

// Defined as C globals in LauncherNavigationController.h in the
// Objective-C version. Swift globals are not visible to Objective-C as
// C symbols, so any remaining Objective-C code referencing
// localVersionList/remoteVersionList needs them moved behind the
// bridging header (extern + a .m definition) or accessed via this class.
var localVersionList: NSMutableArray?
var remoteVersionList: NSMutableArray?

private var progressObserverContext = 0
private var downloadJobAssocKey = 0
private var downloadTaskAssocKey = 0

// Private -[UIImage _imageWithSize:] is not exposed to Swift (UIKit+hook.h
// is not in the bridging header); call it through its IMP.
private func amImageWithSize(_ image: UIImage?, _ size: CGSize) -> UIImage? {
    guard let image else { return nil }
    let sel = NSSelectorFromString("_imageWithSize:")
    guard image.responds(to: sel), let imp = image.method(for: sel)
    else { return image }
    typealias Fn = @convention(c) (AnyObject, Selector, CGSize) -> UIImage?
    return unsafeBitCast(imp, to: Fn.self)(image, sel, size)
}

// NSDebugLog macro from utils.h: logs only when debugLogEnabled is set.
private func NSDebugLog(_ format: String, _ args: CVarArg...) {
    if debugLogEnabled {
        withVaList(args) { NSLogv(format, $0) }
    }
}

@objc(LauncherNavigationController)
class LauncherNavigationController: UINavigationController,
    UIDocumentPickerDelegate, UIPickerViewDataSource, PLPickerViewDelegate,
    UIPopoverPresentationControllerDelegate {

    @objc var progressViewMain: UIProgressView!
    @objc var progressViewSub: UIProgressView!
    @objc var progressText: UILabel!

    private var task: MinecraftResourceDownloadTask?
    private var progressVC: UINavigationController?
    private var playBar: UIView?
    private var versionPickerView: PLPickerView!
    private var versionTextField: PickTextField!
    private var buttonInstall: UIButton!
    private var showingCancel = false
    private var playGlassView: UIVisualEffectView?
    private var selectorGlassView: UIVisualEffectView?
    private var profileSelectedAt: Int32 = 0
    // Pre-launch check + launch loading overlay.
    private var prelaunchCheckInFlight = false
    private var modWarningBypassOnce = false
    private var launchLoadingView: UIView?
    private var launchLoadingStatusLabel: UILabel?
    private var launchLoadingGeneration = 0
    private var pendingLaunchProfileName: String?
    private var pendingLaunchVersionId: String?

    // Liquid Glass stretch on touch, like the system bar button items at
    // the top: the capsule and its control scale up together with a spring
    // while touched and settle back on release. The glass effects are also
    // marked interactive, but the controls sit above the capsules and take
    // the touches, so the effect alone never sees them.
    @objc(setGlassCapsule:control:stretched:)
    func setGlassCapsule(_ capsule: UIView?, control: UIView?, stretched: Bool) {
        let transform = stretched
            ? CGAffineTransform(scaleX: 1.05, y: 1.12) : .identity
        UIView.animate(withDuration: 0.35, delay: 0,
                       usingSpringWithDamping: 0.55, initialSpringVelocity: 0.8,
                       options: [.allowUserInteraction, .beginFromCurrentState],
                       animations: {
            capsule?.transform = transform
            control?.transform = transform
        }, completion: nil)
    }

    @objc(playGlassTouchDown)
    func playGlassTouchDown() {
        playUIPlayHaptic()
        playUITapSound()
        setGlassCapsule(playGlassView, control: buttonInstall, stretched: true)
    }

    @objc(playGlassTouchUp)
    func playGlassTouchUp() {
        setGlassCapsule(playGlassView, control: buttonInstall, stretched: false)
    }

    @objc(selectorGlassTouchDown)
    func selectorGlassTouchDown() {
        setGlassCapsule(selectorGlassView, control: versionTextField, stretched: true)
    }

    @objc(selectorGlassTouchUp)
    func selectorGlassTouchUp() {
        setGlassCapsule(selectorGlassView, control: versionTextField, stretched: false)
    }

    @objc(applyAccentColor)
    func applyAccentColor() {
        // Changing themes during a download must keep Cancel red.
        if let playGlassView = playGlassView {
            let tint: UIColor? = showingCancel
                ? UIColor.systemRed.withAlphaComponent(0.5)
                : getPlayGlassTintColor()
            playGlassView.effect?.setValue(tint, forKey: "tintColor")
        } else if let buttonInstall = buttonInstall {
            buttonInstall.backgroundColor = showingCancel ? .systemRed : getAccentColor()
        }
        if let selectorGlassView = selectorGlassView {
            selectorGlassView.effect?.setValue(getGlassTintColor(0.2), forKey: "tintColor")
        }
    }

    @objc(setupPlayBar)
    func setupPlayBar() {
        let targetToolbar: UIToolbar = toolbar
        // _UISolariumEnabled is private UIKit (declared in UIKit+hook.h,
        // which the bridging header imports); resolve via dlsym.
        let hasLiquidGlass: Bool = {
            guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2),
                                  "_UISolariumEnabled") else { return false }
            typealias Fn = @convention(c) () -> Bool
            return unsafeBitCast(sym, to: Fn.self)()
        }()

        if hasLiquidGlass {
            // No blur/material strip behind the bottom bar: the two glass
            // capsules float over the content like the top bar items do.
            let toolbarAppearance = UIToolbarAppearance()
            toolbarAppearance.configureWithTransparentBackground()
            toolbarAppearance.shadowColor = .clear
            targetToolbar.standardAppearance = toolbarAppearance
            if #available(iOS 15.0, *) {
                targetToolbar.scrollEdgeAppearance = toolbarAppearance
            }
            targetToolbar.compactAppearance = toolbarAppearance
            targetToolbar.backgroundColor = .clear
        }

        // The split view can keep the detail view at the full window width
        // and represent the sidebar as a safe-area inset. Use that guide
        // directly, even when UIKit detaches an empty system toolbar.
        let bar = UIView()
        playBar = bar
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        let safe = view.safeAreaLayoutGuide
        let margin: CGFloat = hasLiquidGlass ? 12 : 4
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: margin),
            bar.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -margin),
            bar.bottomAnchor.constraint(equalTo: safe.bottomAnchor,
                                        constant: hasLiquidGlass ? -6 : -4),
            bar.heightAnchor.constraint(equalToConstant: hasLiquidGlass ? 44 : 36),
        ])

        versionTextField = PickTextField(frame: .zero)
        versionTextField.addTarget(versionTextField,
                                   action: #selector(UIResponder.resignFirstResponder),
                                   for: .editingDidEndOnExit)
        versionTextField.placeholder = "Specify version..."
        versionTextField.leftView = UIImageView(frame: CGRect(x: 0, y: 0, width: 40, height: 40))
        versionTextField.rightView = UIImageView(
            image: amImageWithSize(UIImage(named: "SpinnerArrow"),
                                   CGSize(width: 30, height: 30)))
        versionTextField.rightView?.frame = CGRect(x: 0, y: 0, width: 32, height: 32)
        versionTextField.leftViewMode = .always
        versionTextField.rightViewMode = .always
        versionTextField.textAlignment = .center

        versionPickerView = PLPickerView()
        versionPickerView.delegate = self
        versionPickerView.dataSource = self

        reloadProfileList()

        versionTextField.inputView = versionPickerView
        versionTextField.setupDoneButton(target: self,
                                         action: #selector(versionClosePicker))

        buttonInstall = UIButton(type: .system)
        setButtonPointerInteraction(buttonInstall)
        buttonInstall.setTitle(localize("Play", nil), for: .normal)
        buttonInstall.tintColor = .white
        buttonInstall.titleLabel?.adjustsFontSizeToFitWidth = true
        buttonInstall.titleLabel?.minimumScaleFactor = 0.7
        buttonInstall.addTarget(self, action: #selector(performInstallOrCancelDownload(_:)),
                                for: .primaryActionTriggered)
        buttonInstall.addTarget(self, action: #selector(playGlassTouchDown),
                                for: .touchDown)
        buttonInstall.addTarget(self, action: #selector(playGlassTouchUp),
                                for: [.touchUpInside, .touchUpOutside, .touchCancel])

        if hasLiquidGlass {
            buttonInstall.titleLabel?.font = .boldSystemFont(ofSize: 17)
            versionTextField.addTarget(self, action: #selector(selectorGlassTouchDown),
                                       for: .touchDown)
            versionTextField.addTarget(self, action: #selector(selectorGlassTouchUp),
                                       for: [.touchUpInside, .touchUpOutside,
                                             .touchCancel, .editingDidEnd])
            // Keep the two glass capsules separate and support older SDKs.
            // The Objective-C version looked UIGlassEffect up by name and
            // set tintColor/interactive through KVC; style 0 is .regular.
            if #available(iOS 26.0, *) {
                let selectorEffect = UIGlassEffect(style: .regular)
                selectorEffect.tintColor = getGlassTintColor(0.2)
                selectorEffect.isInteractive = true
                selectorGlassView = UIVisualEffectView(effect: selectorEffect)
                let playEffect = UIGlassEffect(style: .regular)
                playEffect.tintColor = getPlayGlassTintColor()
                playEffect.isInteractive = true
                playGlassView = UIVisualEffectView(effect: playEffect)
                for capsule in [selectorGlassView!, playGlassView!] {
                    capsule.layer.cornerRadius = 22
                    capsule.clipsToBounds = true
                    capsule.isUserInteractionEnabled = false
                    capsule.translatesAutoresizingMaskIntoConstraints = false
                    bar.addSubview(capsule)
                }
            }
        }
        if playGlassView == nil {
            buttonInstall.backgroundColor = getAccentColor()
            buttonInstall.layer.cornerRadius = 5
        }

        progressViewMain = UIProgressView(progressViewStyle: .default)
        progressViewMain.isHidden = true
        progressText = UILabel()
        progressText.adjustsFontSizeToFitWidth = true
        progressText.font = .monospacedDigitSystemFont(ofSize: 16, weight: .regular)
        progressText.textAlignment = .center
        progressText.isUserInteractionEnabled = false

        for view in [versionTextField!, buttonInstall!, progressViewMain!, progressText!] {
            view.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(view)
        }
        // Long names and progress messages yield to the Play / Cancel button.
        versionTextField.setContentCompressionResistancePriority(
            .defaultLow, for: .horizontal)
        progressText.setContentCompressionResistancePriority(
            .defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            buttonInstall.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            buttonInstall.topAnchor.constraint(equalTo: bar.topAnchor),
            buttonInstall.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            buttonInstall.widthAnchor.constraint(equalToConstant: 84),
            versionTextField.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            versionTextField.trailingAnchor.constraint(
                equalTo: buttonInstall.leadingAnchor, constant: -12),
            versionTextField.topAnchor.constraint(equalTo: bar.topAnchor),
            versionTextField.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            progressViewMain.leadingAnchor.constraint(
                equalTo: versionTextField.leadingAnchor, constant: 20),
            progressViewMain.trailingAnchor.constraint(
                equalTo: versionTextField.trailingAnchor, constant: -20),
            progressViewMain.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            progressText.leadingAnchor.constraint(equalTo: versionTextField.leadingAnchor),
            progressText.trailingAnchor.constraint(equalTo: versionTextField.trailingAnchor),
            progressText.topAnchor.constraint(equalTo: versionTextField.topAnchor),
            progressText.bottomAnchor.constraint(equalTo: versionTextField.bottomAnchor),
        ])
        if let selectorGlassView = selectorGlassView, let playGlassView = playGlassView {
            NSLayoutConstraint.activate([
                selectorGlassView.leadingAnchor.constraint(
                    equalTo: versionTextField.leadingAnchor),
                selectorGlassView.trailingAnchor.constraint(
                    equalTo: versionTextField.trailingAnchor),
                selectorGlassView.topAnchor.constraint(equalTo: versionTextField.topAnchor),
                selectorGlassView.bottomAnchor.constraint(
                    equalTo: versionTextField.bottomAnchor),
                playGlassView.leadingAnchor.constraint(equalTo: buttonInstall.leadingAnchor),
                playGlassView.trailingAnchor.constraint(equalTo: buttonInstall.trailingAnchor),
                playGlassView.topAnchor.constraint(equalTo: buttonInstall.topAnchor),
                playGlassView.bottomAnchor.constraint(equalTo: buttonInstall.bottomAnchor),
            ])
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        NotificationCenter.default.addObserver(
            self, selector: #selector(applyAccentColor),
            name: LauncherThemeDidChangeNotification, object: nil)
        // Posted by SurfaceViewController when the game surface is on
        // screen; fades the launch loading overlay out.
        NotificationCenter.default.addObserver(
            self, selector: #selector(dismissLaunchLoadingOverlay),
            name: Notification.Name("AmethystGameSurfaceReadyNotification"), object: nil)

        if responds(to: #selector(setNeedsUpdateOfScreenEdgesDeferringSystemGestures)) {
            setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        }
        setupPlayBar()
        fetchRemoteVersionList()
        NotificationCenter.default.addObserver(
            self, selector: #selector(receiveNotification(_:)),
            name: Notification.Name("InstallModpack"), object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(receiveNotification(_:)),
            name: Notification.Name("InstallLocalModpack"), object: nil)

        if BaseAuthenticator.current is MicrosoftAuthenticator {
            // Perform token refreshment on startup
            setInteractionEnabled(false, forDownloading: false)
            let callback: (Any?, Bool) -> Void = { [weak self] status, success in
                guard let self = self else { return }
                if status == nil {
                    self.progressText.text = nil
                    self.setInteractionEnabled(true, forDownloading: false)
                } else if !success {
                    let info = BaseAuthenticator.safeAuthErrorInfo(forStatus: status) ?? [:]
                    self.progressText.text = info["title"] as? String
                    showDialog(info["title"] as? String, info["message"] as? String)
                    self.setInteractionEnabled(true, forDownloading: false)
                } else if let status = status as? String {
                    self.progressText.text = status
                }
            }
            BaseAuthenticator.current.refreshToken(withCallback: callback)
        }
    }

    @objc(isProfilesOpen)
    func isProfilesOpen() -> Bool {
        // The whole Play bar -- profile capsule and Play capsule together --
        // belongs to the Profiles section only (Mohamed, 2026-12-20). Every
        // other destination hides it completely, Settings included, so it
        // never covers content there.
        return topViewController is LauncherProfilesViewController
    }

    @objc(updatePlayBarVisibility)
    func updatePlayBarVisibility() {
        guard let playBar = playBar else { return }
        // Downloads supplies its own Cancel All / Clear Finished items.
        playBar.isHidden = (topViewController?.toolbarItems?.count ?? 0) > 0
            || !isProfilesOpen()
        if !playBar.isHidden {
            if isToolbarHidden { isToolbarHidden = false }
            if view.subviews.last !== playBar {
                view.bringSubviewToFront(playBar)
            }
        }
    }

    override func setViewControllers(_ viewControllers: [UIViewController],
                                     animated: Bool) {
        super.setViewControllers(viewControllers, animated: animated)
        // The Play bar shows in the Profiles section only; visibility is
        // recomputed on every destination switch.
        isToolbarHidden = false
        updatePlayBarVisibility()
    }

    override func pushViewController(_ viewController: UIViewController, animated: Bool) {
        super.pushViewController(viewController, animated: animated)
        updatePlayBarVisibility()
    }

    override func popViewController(animated: Bool) -> UIViewController? {
        let popped = super.popViewController(animated: animated)
        updatePlayBarVisibility()
        return popped
    }

    override func popToViewController(_ viewController: UIViewController,
                                      animated: Bool) -> [UIViewController]? {
        let popped = super.popToViewController(viewController, animated: animated)
        updatePlayBarVisibility()
        return popped
    }

    override func popToRootViewController(animated: Bool) -> [UIViewController]? {
        let popped = super.popToRootViewController(animated: animated)
        updatePlayBarVisibility()
        return popped
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isToolbarHidden = false
    }

    @objc(isVersionInstalled:)
    func isVersionInstalled(_ versionId: String) -> Bool {
        let localPath = String(format: "%@/versions/%@",
                               getenv("GAME_DIR").map { String(cString: $0) } ?? "(null)",
                               versionId)
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: localPath, isDirectory: &isDirectory)
        return isDirectory.boolValue
    }

    @objc(fetchLocalVersionList)
    func fetchLocalVersionList() {
        if localVersionList == nil {
            localVersionList = NSMutableArray()
        }
        localVersionList?.removeAllObjects()

        let fileManager = FileManager.default
        let versionPath = String(format: "%@/versions/", getenv("GAME_DIR").map { String(cString: $0) } ?? "(null)")
        let list = try? fileManager.contentsOfDirectory(atPath: versionPath)
        for versionId in list ?? [] {
            if !isVersionInstalled(versionId) { continue }
            localVersionList?.add([
                "id": versionId,
                "type": "custom",
            ])
        }
    }

    @objc(fetchRemoteVersionList)
    func fetchRemoteVersionList() {
        // Play stays enabled while the version list loads: local versions can
        // launch without it, and a disabled Play button is nearly invisible
        // in the Liquid Glass toolbar if this request hangs.
        remoteVersionList = NSMutableArray(array: [
            ["id": "latest-release", "type": "release"],
            ["id": "latest-snapshot", "type": "snapshot"],
        ])

        let manager = AFHTTPSessionManager()
        manager.get("https://piston-meta.mojang.com/mc/game/version_manifest_v2.json",
                    parameters: nil, headers: nil,
                    progress: { [weak self] progress in
            self?.progressViewMain.progress = Float(progress.fractionCompleted)
        }, success: { [weak self] _, responseObject in
            if let responseObject = responseObject as? [String: Any],
               let versions = responseObject["versions"] as? [Any] {
                remoteVersionList?.addObjects(from: versions)
            }
            NSDebugLog("[VersionList] Got %d versions", remoteVersionList?.count ?? 0)
            setPrefObject("internal.latest_version",
                          (responseObject as? [String: Any])?["latest"])
            self?.buttonInstall.isEnabled = true
        }, failure: { [weak self] _, error in
            NSDebugLog("[VersionList] Warning: Unable to fetch version list: %@",
                       error.localizedDescription)
            self?.buttonInstall.isEnabled = true
        })
    }

    // Invoked by: startup, instance change event
    @objc(reloadProfileList)
    func reloadProfileList() {
        // Reload local version list
        fetchLocalVersionList()
        // Reload launcher_profiles.json
        PLProfiles.updateCurrent()
        versionPickerView.reloadAllComponents()
        // Reload selected profile info
        profileSelectedAt = Int32(
            PLProfiles.current.orderedProfileNames
                .firstIndex(of: PLProfiles.current.selectedProfileName) ?? -1)
        if profileSelectedAt == -1 {
            // This instance has no profiles?
            return
        }
        versionPickerView.selectRow(Int(profileSelectedAt), inComponent: 0, animated: false)
        pickerView(versionPickerView, didSelectRow: Int(profileSelectedAt), inComponent: 0)
    }

    // MARK: - Options

    @objc(enterCustomControls)
    func enterCustomControls() {
        let vc = CustomControlsViewController()
        vc.modalPresentationStyle = .overFullScreen
        vc.setDefaultCtrl = { name in
            setPrefObject("control.default_ctrl", name)
        }
        vc.getDefaultCtrl = {
            return getPrefObject("control.default_ctrl") as? String
        }
        present(vc, animated: true, completion: nil)
    }

    @objc(enterModInstaller)
    func enterModInstaller() {
        let documentPicker = UIDocumentPickerViewController(
            forOpeningContentTypes: [UTType(mimeType: "application/java-archive")!],
            asCopy: true)
        documentPicker.delegate = self
        documentPicker.modalPresentationStyle = .formSheet
        present(documentPicker, animated: true, completion: nil)
    }

    @objc(enterModInstallerWithPath:hitEnterAfterWindowShown:)
    func enterModInstaller(withPath path: String, hitEnterAfterWindowShown hitEnter: Bool) {
        let vc = JavaGUIViewController()
        vc.filepath = path
        vc.setHitEnterAfterWindowShown(hitEnter)
        if vc.requiredJavaVersion == 0 {
            return
        }
        invokeAfterJITEnabled { [weak self] in
            vc.modalPresentationStyle = .fullScreen
            NSLog("[ModInstaller] launching %@", vc.filepath ?? "")
            self?.present(vc, animated: true, completion: nil)
        }
    }

    // Forge installers for Minecraft 1.12 and older predate the console
    // --installClient action (it arrived with the 1.13 installer rewrite):
    // SimpleInstaller only knows --installServer, and client install was
    // GUI-only, so passing --installClient dies with UnrecognizedOptionException.
    // Those jars are self-contained though: install_profile.json carries the
    // full versionInfo and the universal jar, so install natively here. The
    // launcher downloads the version's libraries itself on first Play.
    @objc(isLegacyForgeMinecraftVersion:)
    func isLegacyForgeMinecraftVersion(_ minecraftVersion: String) -> Bool {
        let parts = minecraftVersion.components(separatedBy: ".")
        if parts.count < 2 || parts[0] != "1" { return false }
        return (Int(parts[1]) ?? 0) <= 12
    }

    @objc(installLegacyForgeWithPath:vendor:completion:)
    func installLegacyForge(withPath path: String, vendor: String,
                            completion: @escaping (Bool, String) -> Void) {
        DispatchQueue.global(qos: .default).async { [weak self] in
            var failMessage: String?
            var error: NSError?
            let archive = try? UZKArchive(path: path)
            let profileData = archive.flatMap {
                try? $0.extractData(fromFile: "install_profile.json")
            }
            let installProfile = profileData.flatMap {
                (try? JSONSerialization.jsonObject(with: $0, options: []))
                    as? [String: Any]
            }
            let versionInfo = installProfile?["versionInfo"] as? [String: Any]
            let versionId = versionInfo?["id"] as? String
            if versionId?.isEmpty != false {
                failMessage = "Could not read install_profile.json from the Forge installer."
            }
            let gameDir = getenv("GAME_DIR").map { String(cString: $0) } ?? ""
            if failMessage == nil, let versionId = versionId, let versionInfo = versionInfo {
                let jsonPath = String(format: "%@/versions/%@/%@.json",
                                      gameDir, versionId, versionId)
                try? FileManager.default.createDirectory(
                    atPath: (jsonPath as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true, attributes: nil)
                let saveError = saveJSONToFile(versionInfo, jsonPath)
                if let saveError = saveError {
                    failMessage = saveError.localizedDescription
                }
            }
            if failMessage == nil {
                // The universal jar ships inside the installer; ClientInstall
                // copies it to its library path, and no download URL serves it.
                let filePath = (installProfile?["install"] as? [String: Any])?["filePath"]
                    as? String
                let universal = (filePath?.isEmpty == false)
                    ? archive.flatMap { try? $0.extractData(fromFile: filePath!) } : nil
                var libraryPath: String?
                for library in (versionInfo?["libraries"] as? [[String: Any]]) ?? [] {
                    guard let name = library["name"] as? String,
                          name.hasPrefix("net.minecraftforge:forge:") else { continue }
                    let coords = name.components(separatedBy: ":")
                    if coords.count < 3 { continue }
                    let fileName = coords.count > 3
                        ? String(format: "%@-%@-%@.jar", coords[1], coords[2], coords[3])
                        : String(format: "%@-%@.jar", coords[1], coords[2])
                    libraryPath = String(
                        format: "%@/libraries/%@/%@/%@/%@",
                        gameDir,
                        coords[0].replacingOccurrences(of: ".", with: "/"),
                        coords[1], coords[2], fileName)
                    break
                }
                if universal == nil || libraryPath == nil {
                    failMessage = "Could not extract the Forge universal jar from the installer."
                } else {
                    try? FileManager.default.createDirectory(
                        atPath: (libraryPath! as NSString).deletingLastPathComponent,
                        withIntermediateDirectories: true, attributes: nil)
                    if !((try? universal!.write(
                        to: URL(fileURLWithPath: libraryPath!), options: .atomic)) != nil) {
                        failMessage = "Could not write the Forge universal jar."
                    }
                }
            }
            if failMessage == nil, let versionId = versionId {
                let profileName = (installProfile?["install"] as? [String: Any])?["profileName"]
                    as? String ?? versionId
                let profiles = PLProfiles.current!
                var allProfiles = profiles.profiles
                if !(allProfiles is NSMutableDictionary) {
                    allProfiles = (allProfiles?.mutableCopy() as? NSMutableDictionary)
                        ?? NSMutableDictionary()
                    profiles.profileDict["profiles"] = allProfiles
                }
                allProfiles?[profileName] = NSMutableDictionary(dictionary: [
                    "name": profileName,
                    "lastVersionId": versionId,
                    "type": "custom",
                ])
                profiles.save()
                NSLog("[ForgeInstaller] legacy install wrote version %@ and profile %@",
                      versionId, profileName)
            }
            DispatchQueue.main.async {
                if let failMessage = failMessage {
                    completion(false, String(format: "%@ installation failed: %@",
                                             vendor, failMessage))
                } else {
                    self?.reloadProfileList()
                    completion(true, String(format: "%@ was installed successfully.", vendor))
                }
            }
            _ = error
        }
    }

    // Forge/NeoForge: install in the background with no Java GUI window.
    // Completion runs on the main queue.
    @objc(installForgeHeadlessWithPath:vendor:minecraftVersion:presenter:completion:)
    func installForgeHeadless(withPath path: String, vendor: String,
                              minecraftVersion: String,
                              presenter: UIViewController,
                              completion: @escaping (Bool, String) -> Void) {
        if AMHeadlessInstallerIsActive() {
            completion(false, "Another installation is already running. Restart Amethyst before trying again.")
            return
        }
        if vendor == "Forge" && isLegacyForgeMinecraftVersion(minecraftVersion) {
            NSLog("[ForgeInstaller] Minecraft %@ uses the legacy installer format, installing natively",
                  minecraftVersion)
            installLegacyForge(withPath: path, vendor: vendor, completion: completion)
            return
        }
        var errorMessage: NSString?
        let jarJavaVersion = AMRequiredJavaVersionForJar(path, &errorMessage)
        if jarJavaVersion == 0 {
            completion(false, (errorMessage as String?) ?? "Could not read the installer jar.")
            return
        }
        // The installer Main-Class is Java 8 even for modern Minecraft, but its
        // processors run against the target game and need that game's Java.
        // Running Forge 26.4's installer on Java 8 died in jni_RegisterNatives.
        let targetJavaVersion = AMRequiredJavaVersionForMinecraftVersion(minecraftVersion)
        let requiredJavaVersion = max(jarJavaVersion, targetJavaVersion)
        NSLog("[ForgeInstaller] Minecraft %@ needs Java %d, installer jar needs Java %d, using Java %d or later",
              minecraftVersion, targetJavaVersion, jarJavaVersion, requiredJavaVersion)
        let gameDir = getenv("GAME_DIR").map { String(cString: $0) } ?? ""
        invokeAfterJITEnabled(fromPresenter: presenter, handler: { [weak self] in
            AMBeginHeadlessInstaller { exitCode in
                if exitCode == 0 {
                    self?.reloadProfileList()
                    completion(true, String(
                        format: "%@ was installed successfully. Restart Amethyst before playing so the game starts with a fresh Java runtime.",
                        vendor))
                } else {
                    completion(false, String(
                        format: "%@ installation failed (exit code %d). Check Send your logs for the installer output, then restart Amethyst before trying again.",
                        vendor, exitCode))
                }
            }
            DispatchQueue.global(qos: .default).async {
                // --installClient is the installer's own console action: it
                // downloads libraries, runs its processors and writes the
                // profile without any Swing window.
                let exitCode = launchHeadlessInstallerJVM(
                    path, ["--installClient", gameDir], requiredJavaVersion)
                // Reached only when the installer returns without exit();
                // otherwise hooked_exit finishes the install exactly once.
                AMFinishHeadlessInstaller(exitCode)
            }
        }, failure: { message in
            completion(false, message)
        })
    }

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        // The Objective-C version implemented the single-URL delegate
        // method; UIDocumentPickerViewController calls this one instead.
        if let url = urls.first {
            enterModInstaller(withPath: url.path, hitEnterAfterWindowShown: false)
        }
    }

    @objc(setInteractionEnabled:forDownloading:)
    func setInteractionEnabled(_ enabled: Bool, forDownloading downloading: Bool) {
        versionTextField.alpha = enabled ? 1 : 0.2
        versionTextField.isEnabled = enabled
        progressViewMain.isHidden = enabled
        progressText.text = nil
        if downloading {
            showingCancel = !enabled
            buttonInstall.setTitle(localize(enabled ? "Play" : "Cancel", nil), for: .normal)
            applyAccentColor()
            buttonInstall.isEnabled = true
        } else {
            buttonInstall.isEnabled = enabled
        }
        UIApplication.shared.isIdleTimerDisabled = !enabled
    }

    // MARK: - Mod compatibility check

    // Enabled jars in the current profile's mods folder, by lowercase name.
    @objc(enabledModJarsByToken)
    func enabledModJarsByToken() -> [String: String] {
        let modsDir = (String(format: "%@/instances/%@/%@/mods",
                              getenv("AME_HOME").map { String(cString: $0) } ?? "(null)",
                              getPrefObject("general.game_directory") as? String ?? "",
                              PLProfiles.resolveKey(forCurrentProfile: "gameDir") ?? "(null)")
            as NSString).standardizingPath
        // Token -> actual jar file name, so warnings name the real files.
        // Matching is by file name only, the same evidence the existing
        // Essential/MixinBooter and Iris/Metal guards below already use;
        // the Modrinth dependency resolver only runs at install time and
        // needs network metadata, so it cannot be reused offline here.
        let tokens: [String: String] = [
            "optifine": "optifine", "embeddium": "embeddium",
            "sodium": "sodium", "rubidium": "rubidium",
            "iris": "iris", "oculus": "oculus",
        ]
        var found: [String: String] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: modsDir)) ?? [] {
            let lower = name.lowercased()
            if !lower.hasSuffix(".jar") || lower.hasSuffix(".jar.disabled") { continue }
            for (token, needle) in tokens {
                let matches = token == "iris"
                    ? lower.hasPrefix("iris") : lower.contains(needle)
                if found[token] == nil && matches {
                    found[token] = name
                }
            }
        }
        return found
    }

    // Known conflicts that are not proven fatal for every version: warn,
    // naming both jars, and let the player Launch anyway. Essential +
    // MixinBooter 12.7 and Iris + Metal stay blocking in launchMinecraft:
    // below -- Mohamed's decision, no Launch anyway for those.
    @objc(modCompatibilityWarnings)
    func modCompatibilityWarnings() -> [String] {
        let mods = enabledModJarsByToken()
        let pairs: [[String]] = [
            ["optifine", "embeddium"], ["optifine", "sodium"],
            ["optifine", "iris"], ["optifine", "oculus"],
            ["embeddium", "sodium"], ["embeddium", "rubidium"],
            ["sodium", "rubidium"],
        ]
        var warnings: [String] = []
        for pair in pairs {
            if let a = mods[pair[0]], let b = mods[pair[1]] {
                warnings.append(String(format: localize("modcompat.pair", nil), a, b))
            }
        }
        return warnings
    }

    @objc(launchMinecraft:)
    func launchMinecraft(_ sender: UIButton?) {
        // Essential + MixinBooter 12.7 crashes on launch (NoSuchMethodError:
        // IMixinTransformer.couldTransformClass, absent from Essential's Mixin
        // fork). Block with a clear message instead of a cryptic crash.
        do {
            let modsDir = (String(format: "%@/instances/%@/%@/mods",
                                  getenv("AME_HOME").map { String(cString: $0) } ?? "(null)",
                                  getPrefObject("general.game_directory") as? String ?? "",
                                  PLProfiles.resolveKey(forCurrentProfile: "gameDir") ?? "(null)")
                as NSString).standardizingPath
            var hasEssential = false, hasMixinBooter127 = false, hasIris = false
            for name in (try? FileManager.default.contentsOfDirectory(atPath: modsDir)) ?? [] {
                let lower = name.lowercased()
                if !lower.hasSuffix(".jar") || lower.hasSuffix(".jar.disabled") { continue }
                if lower.contains("essential") { hasEssential = true }
                if lower.contains("mixinbooter-12.7") { hasMixinBooter127 = true }
                if lower.hasPrefix("iris") { hasIris = true }
            }
            // Iris rejects the Metal backend itself on 26.3/26.4
            // (IllegalArgumentException: unsupported Iris graphics backend:
            // Metal, from Iris's GraphicsBackend.fromName during renderer
            // init) unless a metallum Iris bridge covers the version: the
            // agent ships a 26.2 class set (classes262iris), and Fabric
            // 26.4.1+ gets the bundled MetalUniversal 1.0.2+mc26.4.1 mod
            // instead of the agent. Every other 26.x has no bridge, so
            // block it with a clear message instead of a cryptic crash.
            // The 26.4.1+ exemption also requires "fabric" in the version
            // id: Iris is a Fabric mod and the bridge is a Fabric mod, so
            // a Vanilla 26.4.1 profile must not slip past this guard.
            if hasIris && PLProfiles.resolveKey(forCurrentProfile: "renderer")
                == "metallum-metal" {
                let versionId: String? = versionTextField.hasText
                    ? (PLProfiles.current.profiles[versionTextField.text ?? ""]
                        as? [String: Any])?["lastVersionId"] as? String : nil
                let range = (versionId ?? "").range(
                    of: "26\\.[0-9]+(\\.[0-9]+)?", options: .regularExpression)
                let mcVersion = range.map { String((versionId ?? "")[$0]) }
                let mcParts = mcVersion?.components(separatedBy: ".") ?? []
                let irisBridge2641 = mcParts.count == 3 &&
                    mcParts[0] == "26" &&
                    mcParts[1] == "4" &&
                    (Int(mcParts[2]) ?? 0) >= 1 &&
                    (versionId ?? "").range(of: "fabric",
                                            options: .caseInsensitive) != nil
                if let mcVersion = mcVersion, mcVersion != "26.2", !irisBridge2641 {
                    let alert = UIAlertController(
                        title: "Incompatible mods detected",
                        message: String(
                            format: "Iris does not support the Metal renderer on Minecraft %@ yet, and the game will crash on launch.\n\nPlease remove Iris, switch the renderer to Zink or Vulkan, or play on Minecraft 26.2 or Fabric 26.4.1+.",
                            mcVersion),
                        preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "OK", style: .default,
                                                  handler: nil))
                    present(alert, animated: true, completion: nil)
                    return
                }
            }
            if hasEssential && hasMixinBooter127 {
                let alert = UIAlertController(
                    title: "Incompatible mods detected",
                    message: "Essential and MixinBooter 12.7 cannot run together. The game will crash on launch.\n\nPlease downgrade MixinBooter to 12.0.",
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default,
                                              handler: nil))
                present(alert, animated: true, completion: nil)
                return
            }
        }
        // Non-blocking known conflicts: warn once per Play press, naming
        // the jars. Launch anyway re-enters with the bypass set; the
        // blocking checks above run again either way.
        if !modWarningBypassOnce {
            let warnings = modCompatibilityWarnings()
            if !warnings.isEmpty {
                let alert = UIAlertController(
                    title: localize("modcompat.title", nil),
                    message: String(format: "%@\n\n%@",
                                    localize("modcompat.message", nil),
                                    warnings.joined(separator: "\n")),
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(
                    title: localize("prelaunch.launch_anyway", nil),
                    style: .default,
                    handler: { [weak self] _ in
                        self?.modWarningBypassOnce = true
                        self?.launchMinecraft(sender)
                    }))
                alert.addAction(UIAlertAction(
                    title: localize("Cancel", nil), style: .cancel, handler: nil))
                present(alert, animated: true, completion: nil)
                return
            }
        }
        modWarningBypassOnce = false
        if !versionTextField.hasText {
            versionTextField.becomeFirstResponder()
            return
        }

        if BaseAuthenticator.current == nil {
            // Present the account selector if none selected
            let view = ((splitViewController?.viewControllers[0]
                as? UINavigationController)?.viewControllers[0])
            _ = view?.perform(Selector(("selectAccount:")), with: sender)
            return
        }

        let versionId = (PLProfiles.current.profiles[versionTextField.text ?? ""]
            as? [String: Any])?["lastVersionId"] as? String
        if versionId == nil ||
            versionId!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A profile with no version selected used to queue a download
            // for the empty id, which built the path versions//.json and
            // failed with a raw file-not-found dialog. Stop here, before
            // anything is queued, and say what to fix instead.
            NSLog("[Downloads] Profile %@ has no version selected, not queueing a version download",
                  versionTextField.text ?? "")
            showDialog(localize("Error", nil),
                       "This profile has no Minecraft version selected. Edit the profile and choose a version, then try again.")
            return
        }

        // Remember this launch for Quick Launch / last played world.
        AMEWorldsHistory.recordLaunch(ofProfile: versionTextField.text)

        setInteractionEnabled(false, forDownloading: true)

        pendingLaunchProfileName = versionTextField.text
        pendingLaunchVersionId = versionId
        var object = (remoteVersionList as? [[String: Any]])?
            .first { ($0["id"] as? String) == versionId }
        if object == nil {
            object = [
                "id": versionId!,
                "type": "custom",
            ]
        }

        enqueueVersionDownload(object! as NSDictionary, versionId: versionId)
    }

    // Version and modpack downloads go through the global queue like mod
    // installs: they keep running while the player browses other screens,
    // wait their turn behind an active download, and show in the Downloads
    // list with cancel/retry. The Play button stays a Cancel for them.
    @objc(enqueueVersionDownload:versionId:)
    func enqueueVersionDownload(_ object: NSDictionary, versionId: String?) {
        enqueueResourceDownload(
            withTitle: versionId ?? object["id"] as? String,
            subtitle: localize("downloads.kind.version", nil), kind: "version",
            retry: { [weak self] in
                self?.enqueueVersionDownload(object, versionId: versionId)
            },
            begin: { task in
                task.downloadVersion(object as! [AnyHashable: Any] as NSDictionary)
            })
    }

    @objc(enqueueResourceDownloadWithTitle:subtitle:kind:retry:begin:)
    func enqueueResourceDownload(withTitle title: String?, subtitle: String?,
                                 kind: String, retry: @escaping () -> Void,
                                 begin: @escaping (MinecraftResourceDownloadTask) -> Void) {
        setInteractionEnabled(false, forDownloading: true)
        let task = MinecraftResourceDownloadTask()
        self.task = task
        let job = DownloadQueueManager.shared().enqueueJob(
            withTitle: title ?? "", subtitle: subtitle, kind: kind,
            start: { [weak self] job in
                DispatchQueue.global(qos: .default).async {
                    task.handleError = {
                        DispatchQueue.main.async {
                            self?.dismissLaunchLoadingOverlay()
                            DownloadQueueManager.shared().failJob(
                                job, message: task.lastErrorMessage)
                            self?.refreshDownloadInteraction(for: task)
                        }
                    }
                    task.handleCancel = {
                        DispatchQueue.main.async {
                            if let self = self {
                                task.progress?.removeObserver(
                                    self, forKeyPath: "fractionCompleted")
                            }
                            if self?.task === task {
                                self?.progressViewMain.observedProgress = nil
                            }
                            // No-op when the queue itself cancelled the job.
                            DownloadQueueManager.shared().cancelJob(job)
                            self?.refreshDownloadInteraction(for: task)
                        }
                    }
                    begin(task)
                    DispatchQueue.main.async {
                        if task.isCancelled || task.progress == nil { return }
                        objc_setAssociatedObject(
                            task.progress!, &downloadJobAssocKey, job,
                            .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                        objc_setAssociatedObject(
                            task.progress!, &downloadTaskAssocKey, task,
                            .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                        self?.progressViewMain.observedProgress = task.progress
                        if let self = self {
                            task.progress?.addObserver(
                                self, forKeyPath: "fractionCompleted",
                                options: [.initial],
                                context: &progressObserverContext)
                        }
                    }
                }
            },
            cancel: { [weak self] _, wasActive in
                self?.progressVC?.dismiss(animated: true, completion: nil)
                task.cancelDownload()
                if !wasActive {
                    // Never started, so handleCancel was never installed:
                    // reset the Play button here.
                    self?.refreshDownloadInteraction(for: task)
                }
            },
            retry: retry,
            retryPayload: nil)
        job.detailTask = task
        job.progressProvider = { task.textProgress ?? task.progress }
    }

    // Play stays Cancel while any version/modpack job is active or queued;
    // it only returns to Play when the last one ends.
    @objc(refreshDownloadInteractionForTask:)
    func refreshDownloadInteraction(for task: MinecraftResourceDownloadTask) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.task === task {
                self.task = nil
                self.progressViewMain.observedProgress = nil
            }
            self.progressVC = nil
            let manager = DownloadQueueManager.shared()
            let pending: [NSNumber] = [
                NSNumber(value: DownloadQueueJobState.active.rawValue),
                NSNumber(value: DownloadQueueJobState.queued.rawValue),
            ]
            let stillPending = manager.firstJob(withKind: "version", states: pending) != nil ||
                manager.firstJob(withKind: "modpack", states: pending) != nil
            self.setInteractionEnabled(!stillPending, forDownloading: true)
        }
    }

    // MARK: - Pre-launch check

    // Before Play: VPN connected, Memory Limit entitlement, JIT readiness
    // (same status logic as the Setup signs / menu status bar). All good
    // launches immediately with no extra tap; anything not ready shows a
    // warning sheet with a check/cross per item and Launch anyway / Cancel.
    // Can be turned off in Settings (general.prelaunch_check, searchable).
    @objc(launchMinecraftWithPrelaunchCheck:)
    func launchMinecraftWithPrelaunchCheck(_ sender: UIButton?) {
        if !getPrefBool("general.prelaunch_check") || task != nil {
            launchMinecraft(sender)
            return
        }
        if prelaunchCheckInFlight { return }
        prelaunchCheckInFlight = true
        LoopbackVPN.shared.start()
        LoopbackVPN.shared.refreshStatus()
        // Entitlement / pairing-file reads stay off the main thread, like
        // the Setup screen; this is a quick read, not a launch delay.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let memoryEnabled = getEntitlementValue(
                "com.apple.developer.kernel.increased-memory-limit")
            let jitEnabled = isJITEnabled(false)
            let jitUnavailable = BuiltinJIT.unavailableReason() != nil
            let hasPairing = BuiltinJIT.shared.hasPairingFile
            let vpn = LoopbackVPN.shared.status
            DispatchQueue.main.async {
                guard let strongSelf = self else { return }
                strongSelf.prelaunchCheckInFlight = false
                // Where JIT/VPN/memory entitlement do not apply (Mac
                // Catalyst, simulator, TV, debug skip), do not nag.
                let notApplicable = ProcessInfo.processInfo.isMacCatalystApp ||
                    getenv("SIMULATOR_DEVICE_NAME") != nil ||
                    UIDevice.current.userInterfaceIdiom == .tv ||
                    getPrefBool("debug.debug_skip_wait_jit")
                let vpnOK = notApplicable || jitEnabled ||
                    vpn == .wireGuardConnected ||
                    vpn == .localDevVPNConnected
                let memoryOK = notApplicable || memoryEnabled
                // JIT attaches on launch; ready means already enabled, or
                // set up (pairing file present, helper available) so the
                // launch-time attach can run. The VPN row above covers the
                // tunnel that attach needs.
                let jitOK = notApplicable || jitEnabled ||
                    (hasPairing && !jitUnavailable)
                let modWarnings = strongSelf.modCompatibilityWarnings()
                NSLog("[Prelaunch] vpn=%d memory=%d jit=%d mods=%lu (status=%ld pairing=%d unavailable=%d)",
                      vpnOK ? 1 : 0, memoryOK ? 1 : 0, jitOK ? 1 : 0,
                      modWarnings.count, vpn.rawValue,
                      hasPairing ? 1 : 0, jitUnavailable ? 1 : 0)
                if vpnOK && memoryOK && jitOK && modWarnings.isEmpty {
                    strongSelf.launchMinecraft(sender)
                    return
                }
                var message = String(format: "%@\n\n%@ %@\n%@ %@\n%@ %@",
                    localize("prelaunch.message", nil),
                    vpnOK ? "\u{2713}" : "\u{2717}", localize("prelaunch.vpn", nil),
                    memoryOK ? "\u{2713}" : "\u{2717}", localize("prelaunch.memory", nil),
                    jitOK ? "\u{2713}" : "\u{2717}", localize("prelaunch.jit", nil))
                if !modWarnings.isEmpty {
                    message += String(format: "\n\n%@\n%@",
                        localize("modcompat.message", nil),
                        modWarnings.joined(separator: "\n"))
                }
                let alert = UIAlertController(
                    title: localize("prelaunch.title", nil),
                    message: message,
                    preferredStyle: .actionSheet)
                alert.addAction(UIAlertAction(
                    title: localize("prelaunch.launch_anyway", nil),
                    style: .default,
                    handler: { _ in
                        // The sheet already named the conflicting mods, so
                        // do not warn a second time. Blocking checks
                        // (Essential+MixinBooter 12.7, Iris+Metal) still run.
                        strongSelf.modWarningBypassOnce = true
                        strongSelf.launchMinecraft(sender)
                    }))
                alert.addAction(UIAlertAction(
                    title: localize("Cancel", nil), style: .cancel, handler: nil))
                // Action sheets need a popover anchor on iPad; anchor to the
                // Play capsule so portrait layout is untouched.
                let anchor: UIView = strongSelf.buttonInstall ?? strongSelf.view
                alert.popoverPresentationController?.sourceView = anchor
                alert.popoverPresentationController?.sourceRect = anchor.bounds
                strongSelf.present(alert, animated: true, completion: nil)
            }
        }
    }

    // MARK: - Launch loading overlay

    // Amethyst-branded overlay over the (black) game surface while Minecraft
    // starts: app logo, profile + version, spinner and status text. It is
    // added to the window, never takes touches, and is removed when the
    // game surface appears, when the launch fails/cancels, or after a
    // safety timeout -- it can never block the game or the player.
    @objc(showLaunchLoadingOverlayWithStatus:)
    func showLaunchLoadingOverlay(withStatus status: String) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.showLaunchLoadingOverlay(withStatus: status)
            }
            return
        }
        if let launchLoadingView = launchLoadingView {
            launchLoadingStatusLabel?.text = status
            launchLoadingView.superview?.bringSubviewToFront(launchLoadingView)
            return
        }
        var window = view.window
        if window == nil {
            for scene in UIApplication.shared.connectedScenes {
                if let windowScene = scene as? UIWindowScene {
                    window = windowScene.windows.first
                    if window != nil { break }
                }
            }
        }
        guard let window = window else { return } // no window: never block the launch on the overlay

        let overlay = UIView(frame: window.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.backgroundColor = UIColor(red: 0.07, green: 0.05, blue: 0.13, alpha: 1)
        overlay.isUserInteractionEnabled = false
        overlay.alpha = 0

        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(stack)

        let logo = UIImage(named: "AppLogo") ?? UIImage(systemName: "cube.fill")
        let logoView = UIImageView(image: logo)
        logoView.contentMode = .scaleAspectFit
        logoView.widthAnchor.constraint(equalToConstant: 96).isActive = true
        logoView.heightAnchor.constraint(equalToConstant: 96).isActive = true
        stack.addArrangedSubview(logoView)

        let title = UILabel()
        title.text = "Amethyst"
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.textColor = .white
        stack.addArrangedSubview(title)

        var detailParts: [String] = []
        if let pendingLaunchProfileName = pendingLaunchProfileName,
           !pendingLaunchProfileName.isEmpty {
            detailParts.append(pendingLaunchProfileName)
        }
        if let pendingLaunchVersionId = pendingLaunchVersionId,
           !pendingLaunchVersionId.isEmpty {
            detailParts.append(pendingLaunchVersionId)
        }
        if !detailParts.isEmpty {
            let detail = UILabel()
            detail.text = detailParts.joined(separator: " \u{2022} ")
            detail.font = .systemFont(ofSize: 16, weight: .medium)
            detail.textColor = UIColor(white: 1, alpha: 0.75)
            detail.textAlignment = .center
            detail.numberOfLines = 2
            stack.addArrangedSubview(detail)
        }

        let spinner = UIActivityIndicatorView(style: .large)
        spinner.color = .white
        spinner.startAnimating()
        stack.addArrangedSubview(spinner)

        let statusLabel = UILabel()
        statusLabel.text = status
        statusLabel.font = .systemFont(ofSize: 15)
        statusLabel.textColor = UIColor(white: 1, alpha: 0.85)
        statusLabel.textAlignment = .center
        stack.addArrangedSubview(statusLabel)
        launchLoadingStatusLabel = statusLabel

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.leadingAnchor,
                                           constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: overlay.trailingAnchor,
                                            constant: -24),
        ])

        launchLoadingView = overlay
        launchLoadingGeneration += 1
        let generation = launchLoadingGeneration
        window.addSubview(overlay)
        UIView.animate(withDuration: 0.2) { overlay.alpha = 1 }
        NSLog("[LaunchLoading] overlay shown profile=%@ version=%@",
              pendingLaunchProfileName ?? "", pendingLaunchVersionId ?? "")
        // Safety net: even if the surface-ready notification never arrives
        // (failed start, unexpected path), the overlay removes itself.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            if let weakSelf = self, weakSelf.launchLoadingGeneration == generation {
                NSLog("[LaunchLoading] safety timeout, removing overlay")
                weakSelf.dismissLaunchLoadingOverlay()
            }
        }
    }

    @objc(dismissLaunchLoadingOverlay)
    func dismissLaunchLoadingOverlay() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.dismissLaunchLoadingOverlay()
            }
            return
        }
        guard let overlay = launchLoadingView else { return }
        launchLoadingView = nil
        launchLoadingStatusLabel = nil
        launchLoadingGeneration += 1
        UIView.animate(withDuration: 0.25, animations: {
            overlay.alpha = 0
        }, completion: { _ in
            overlay.removeFromSuperview()
        })
    }

    // MARK: - Keyboard / controller launcher navigation

    @objc(playFromKeyboardShortcut)
    func playFromKeyboardShortcut() {
        if SurfaceViewController.isRunning || task != nil { return }
        if let buttonInstall = buttonInstall, !buttonInstall.isEnabled { return }
        launchMinecraftWithPrelaunchCheck(buttonInstall)
    }

    // Esc / controller B in the launcher: dismiss or pop, never in game.
    @objc(handleLauncherBack)
    func handleLauncherBack() -> Bool {
        if SurfaceViewController.isRunning { return false }
        if presentedViewController != nil {
            dismiss(animated: true, completion: nil)
            return true
        }
        if viewControllers.count > 1 {
            popViewController(animated: true)
            return true
        }
        return false
    }

    // Cmd+Return = Play, Esc = back. Plain keys are left to the sidebar /
    // list controllers, and nothing here fires while a text field is being
    // edited (wantsPriorityOverSystemBehavior stays NO).
    override var keyCommands: [UIKeyCommand]? {
        let play = UIKeyCommand(input: "\r", modifierFlags: .command,
                                action: #selector(playFromKeyboardShortcut))
        play.discoverabilityTitle = localize("shortcut.play", nil)
        let back = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [],
                                action: #selector(handleLauncherBackKey))
        back.discoverabilityTitle = localize("shortcut.back", nil)
        return [play, back]
    }

    @objc(handleLauncherBackKey)
    func handleLauncherBackKey() {
        // Esc first leaves text editing, then navigates back.
        var first: UIView?
        for v in view.window?.subviews ?? [] {
            if v.isFirstResponder { first = v }
        }
        if let first = first { first.resignFirstResponder(); return }
        view.endEditing(true)
        handleLauncherBack()
    }

    // Quick Launch: select the last played profile and go through the
    // normal Play path, including its pre-launch checks.
    @objc(quickLaunchLastProfile)
    func quickLaunchLastProfile() {
        if task != nil { return } // a download/launch is already running
        let lastProfile = AMEWorldsHistory.lastLaunchedProfileName()
        if let lastProfile = lastProfile,
           PLProfiles.current.profiles[lastProfile] != nil {
            PLProfiles.current.selectedProfileName = lastProfile
            reloadProfileList()
        }
        if BaseAuthenticator.current == nil {
            // No account yet: open the account switcher (which includes
            // the guest/offline entry) instead of launching.
            let menu = (splitViewController?.viewControllers[0]
                as? UINavigationController)?.viewControllers[0]
                as? LauncherMenuViewController
            if let menu = menu {
                menu.selectAccount(menu.accountButton)
            }
            return
        }
        // Same entry point as the Play button, so the pre-launch check
        // and the Essential/MixinBooter and Iris/Metal checks still apply.
        launchMinecraftWithPrelaunchCheck(buttonInstall)
    }

    @objc(performInstallOrCancelDownload:)
    func performInstallOrCancelDownload(_ sender: Any?) {
        let usesBarButtonItem = sender is UIBarButtonItem
        let manager = DownloadQueueManager.shared()
        let job = manager.firstJob(withKind: "version",
                                   states: [NSNumber(value: DownloadQueueJobState.active.rawValue)]) ??
            manager.firstJob(withKind: "modpack",
                             states: [NSNumber(value: DownloadQueueJobState.active.rawValue)]) ??
            manager.firstJob(withKind: "version",
                             states: [NSNumber(value: DownloadQueueJobState.queued.rawValue)]) ??
            manager.firstJob(withKind: "modpack",
                             states: [NSNumber(value: DownloadQueueJobState.queued.rawValue)])
        if job != nil || task != nil {
            if task?.isCancelled == true && job == nil { return }
            // Disable until the queue resets the toolbar back to Play, so
            // a double tap cannot cancel twice.
            buttonInstall.isEnabled = false
            progressVC?.dismiss(animated: true, completion: nil)
            if let job = job {
                manager.cancelJob(job)
            } else {
                task?.cancelDownload()
            }
        } else {
            var sender = sender
            if usesBarButtonItem {
                sender = (sender as? UIBarButtonItem)?.buttonGlassView
            }
            launchMinecraftWithPrelaunchCheck(sender as? UIButton)
        }
    }

    // Play from a home screen quick action / amethyst:// deep link / widget.
    // profileName nil (or unknown) plays the last selected profile; a known
    // name is selected first, exactly as if picked in the profile selector.
    // Goes through launchMinecraft:, so every pre-launch check the Play button
    // respects (Essential+MixinBooter, Iris+Metal, account picker) still runs.
    // No-op (foreground only) when the game is already running or a download /
    // launch is already in progress -- unlike the Play button it never cancels.
    // Deliberately NOT performInstallOrCancelDownload:: that is the Play
    // button, whose second tap cancels a running download. An external Play
    // request must never cancel anything -- if a download/launch is already
    // in progress, or the game is already running, bringing the app to the
    // foreground is enough.
    @objc(playProfileFromExternalRequest:)
    func playProfile(fromExternalRequest profileName: String?) {
        playProfile(fromExternalRequest: profileName, retriesLeft: 20)
    }

    @objc(playProfileFromExternalRequest:retriesLeft:)
    func playProfile(fromExternalRequest profileName: String?, retriesLeft: Int32) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.playProfile(fromExternalRequest: profileName,
                                  retriesLeft: retriesLeft)
            }
            return
        }
        if SurfaceViewController.isRunning {
            NSLog("[ExternalPlay] Game already running, foreground only")
            return
        }
        if task != nil {
            NSLog("[ExternalPlay] Download/launch already in progress, foreground only")
            return
        }
        loadViewIfNeeded()
        // A Microsoft token refresh on startup disables Play until it finishes;
        // a tap could not get through then either, so wait for it (up to ~10s)
        // instead of launching with a half-refreshed account.
        if let buttonInstall = buttonInstall, !buttonInstall.isEnabled {
            if retriesLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.playProfile(fromExternalRequest: profileName,
                                      retriesLeft: retriesLeft - 1)
                }
            } else {
                NSLog("[ExternalPlay] Play stayed disabled, giving up")
            }
            return
        }
        if let profileName = profileName, !profileName.isEmpty,
           PLProfiles.current.profiles[profileName] != nil {
            // Select through the picker so the selector text, profile icon and
            // saved selectedProfile all move together, same as a manual pick.
            if let row = PLProfiles.current.orderedProfileNames
                .firstIndex(of: profileName), versionPickerView != nil {
                versionPickerView.reloadAllComponents()
                versionPickerView.selectRow(row, inComponent: 0, animated: false)
                pickerView(versionPickerView, didSelectRow: row, inComponent: 0)
            } else {
                PLProfiles.current.selectedProfileName = profileName
                versionTextField.text = profileName
            }
        } else if let profileName = profileName, !profileName.isEmpty {
            NSLog("[ExternalPlay] Profile %@ not found, playing last selected instead",
                  profileName)
        }
        if !versionTextField.hasText {
            versionTextField.text = PLProfiles.current.selectedProfileName
        }
        NSLog("[ExternalPlay] Starting Play for profile %@", versionTextField.text ?? "")
        // launchMinecraft: presents its pre-launch alerts (and the account
        // picker) from this controller, so clear anything already presented
        // here first or those alerts would never show.
        if presentedViewController != nil {
            dismiss(animated: true) { [weak self] in
                guard let self = self else { return }
                self.launchMinecraftWithPrelaunchCheck(self.buttonInstall)
            }
        } else {
            launchMinecraftWithPrelaunchCheck(buttonInstall)
        }
    }

    // KVO state for observeValue (function-local statics in Objective-C).
    private static var lastMsTime: CGFloat = 0
    private static var lastSecTime: UInt = 0
    private static var lastCompletedUnitCount: UInt = 0
    private static weak var lastTask: MinecraftResourceDownloadTask?

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?,
                               context: UnsafeMutableRawPointer?) {
        if context != &progressObserverContext {
            super.observeValue(forKeyPath: keyPath, of: object,
                               change: change, context: context)
            return
        }
        // The progress knows its own task/job: with a queue, self.task may
        // already be a newer download waiting its turn.
        let task = (objc_getAssociatedObject(object as Any, &downloadTaskAssocKey)
            as? MinecraftResourceDownloadTask) ?? self.task
        let job = objc_getAssociatedObject(object as Any, &downloadJobAssocKey)
            as? DownloadQueueJob
        guard let task = task, !task.isCancelled else {
            return
        }

        // Calculate download speed and ETA
        if LauncherNavigationController.lastTask !== task {
            LauncherNavigationController.lastTask = task
            LauncherNavigationController.lastMsTime = 0
            LauncherNavigationController.lastSecTime = 0
            LauncherNavigationController.lastCompletedUnitCount = 0
        }
        guard let progress = task.textProgress, let taskProgress = task.progress else {
            return
        }
        var tv = timeval()
        gettimeofday(&tv, nil)
        let completedUnitCount = Int64(Double(taskProgress.totalUnitCount)
            * taskProgress.fractionCompleted)
        progress.completedUnitCount = completedUnitCount
        if LauncherNavigationController.lastSecTime < UInt(tv.tv_sec) {
            let currentTime = CGFloat(tv.tv_sec) + CGFloat(tv.tv_usec) / 1000000.0
            let throughput = (completedUnitCount
                - Int64(LauncherNavigationController.lastCompletedUnitCount))
                / Int64(currentTime - LauncherNavigationController.lastMsTime)
            progress.throughput = Int(throughput)
            progress.estimatedTimeRemaining = TimeInterval(
                (progress.totalUnitCount - completedUnitCount) / throughput)
            LauncherNavigationController.lastCompletedUnitCount = UInt(completedUnitCount)
            LauncherNavigationController.lastSecTime = UInt(tv.tv_sec)
            LauncherNavigationController.lastMsTime = currentTime
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            // Percent first, then the bytes/speed/ETA description
            // NSProgress builds from throughput + estimatedTimeRemaining.
            let detail = progress.localizedAdditionalDescription ?? ""
            let percent = Int(min(100.0, max(0.0, progress.fractionCompleted * 100)))
            self.progressText.text = !detail.isEmpty
                ? String(format: "%d%% · %@", percent, detail)
                : String(format: "%d%%", percent)

            if !progress.isFinished { return }
            if objc_getAssociatedObject(task.progress!, "downloadFinishedHandled") != nil {
                return
            }
            objc_setAssociatedObject(task.progress!, "downloadFinishedHandled",
                                     NSNumber(value: true),
                                     .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            task.progress?.removeObserver(self, forKeyPath: "fractionCompleted")
            self.progressVC?.dismiss(animated: false, completion: nil)

            // A version download that launches the game must not start the
            // next queued download into the game process. Same for a
            // modpack whose Forge/NeoForge installer is about to run: it
            // starts a JVM in this process and asks for a restart after.
            if let job = job {
                DownloadQueueManager.shared().finishJob(
                    job, suppressPump: task.metadata != nil
                        || task.pendingLoaderInstall != nil)
            }
            if let metadata = task.metadata {
                // Branded loading overlay instead of the black game surface
                // while JIT attaches and Minecraft starts. It never takes
                // touches and never delays the launch: the JIT alert (if
                // any) presents above it, and it fades out when the game
                // surface appears, on failure, or after a safety timeout.
                self.showLaunchLoadingOverlay(
                    withStatus: localize("launch.loading.preparing", nil))
                self.invokeAfterJITEnabled(fromPresenter: self, handler: { [weak self] in
                    self?.showLaunchLoadingOverlay(
                        withStatus: localize("launch.loading.starting", nil))
                    UIKit_launchMinecraftSurfaceVC(self?.view.window, metadata)
                }, failure: { [weak self] message in
                    self?.dismissLaunchLoadingOverlay()
                    // The JIT cancel path reports a cancellation message;
                    // the player just cancelled, so no error dialog for it.
                    if !message.isEmpty && !message.contains("cancelled") {
                        showDialog(localize("Error", nil), message)
                    }
                })
            } else {
                self.reloadProfileList()
                let loaderInstall = task.pendingLoaderInstall as? [String: Any]
                task.pendingLoaderInstall = nil
                if let loaderInstall = loaderInstall,
                   let loaderPath = loaderInstall["path"] as? String,
                   FileManager.default.fileExists(atPath: loaderPath) {
                    // The pack needed Forge/NeoForge and it was not installed:
                    // its official installer jar downloaded with the pack,
                    // now run it through the same headless path as the
                    // Forge screen (JIT, processors, profile writing).
                    NSLog("[ModpackDL] Installing %@ %@ for profile %@",
                          loaderInstall["vendor"] as? String ?? "",
                          loaderInstall["loaderVersion"] as? String ?? "",
                          loaderInstall["profileName"] as? String ?? "")
                    self.installForgeHeadless(
                        withPath: loaderPath,
                        vendor: loaderInstall["vendor"] as? String ?? "",
                        minecraftVersion: loaderInstall["minecraftVersion"] as? String ?? "",
                        presenter: self,
                        completion: { [weak self] success, message in
                        guard let self = self else { return }
                        try? FileManager.default.removeItem(atPath: loaderPath)
                        if !success {
                            // The pack itself is installed; only the loader
                            // failed, so say so instead of failing the pack.
                            showDialog("Loader Installation Failed",
                                String(format: "The modpack was installed, but %@ %@ could not be installed automatically.\n\n%@\n\nInstall it from the %@ screen, then the pack profile will launch.",
                                    loaderInstall["vendor"] as? String ?? "",
                                    loaderInstall["loaderVersion"] as? String ?? "",
                                    message,
                                    loaderInstall["vendor"] as? String ?? ""))
                            return
                        }
                        // The installer writes its own version id; if it is
                        // not the id the pack profile points at (legacy
                        // Forge shapes differ), repoint the profile at the
                        // version folder that actually appeared.
                        let gameDir = getenv("GAME_DIR").map { String(cString: $0) } ?? ""
                        let versionId = loaderInstall["versionId"] as? String ?? ""
                        let jsonPath = String(format: "%@/versions/%@/%@.json",
                                              gameDir, versionId, versionId)
                        if !FileManager.default.fileExists(atPath: jsonPath) {
                            let versionsDir = (gameDir as NSString)
                                .appendingPathComponent("versions")
                            for folder in (try? FileManager.default
                                .contentsOfDirectory(atPath: versionsDir)) ?? [] {
                                if !folder.contains(
                                    loaderInstall["loaderVersion"] as? String ?? "") {
                                    continue
                                }
                                let candidate = String(format: "%@/%@/%@.json",
                                                       versionsDir, folder, folder)
                                if !FileManager.default.fileExists(atPath: candidate) {
                                    continue
                                }
                                let profile = PLProfiles.current.profiles[
                                    loaderInstall["profileName"] as? String ?? ""]
                                    as? NSMutableDictionary
                                if let profile = profile {
                                    NSLog("[ModpackDL] Repointing profile %@ from %@ to %@",
                                          loaderInstall["profileName"] as? String ?? "",
                                          versionId, folder)
                                    profile["lastVersionId"] = folder
                                    PLProfiles.current.save()
                                }
                                break
                            }
                        }
                        self.reloadProfileList()
                        // Modern installers leave a JVM alive in this
                        // process, so OK restarts the app like the Forge
                        // screen does. The legacy native install needs no
                        // restart and its message does not ask for one.
                        let restartRequired = message.contains("Restart Amethyst")
                        let alert = UIAlertController(
                            title: "Installation Complete",
                            message: message,
                            preferredStyle: .alert)
                        alert.addAction(UIAlertAction(
                            title: localize("OK", nil), style: .default,
                            handler: { _ in
                                if restartRequired { exit(0) }
                            }))
                        let presenter = self.presentedViewController ?? self
                        presenter.present(alert, animated: true, completion: nil)
                    })
                }
            }
            self.refreshDownloadInteraction(for: task)
        }
    }

    @objc(receiveNotification:)
    func receiveNotification(_ notification: Notification) {
        if notification.name.rawValue == "InstallLocalModpack" {
            let packagePath = notification.userInfo?["path"] as? String
            let title = notification.userInfo?["title"] as? String
            enqueueResourceDownload(
                withTitle: !(title?.isEmpty ?? true)
                    ? title : localize("downloads.kind.modpack", nil),
                subtitle: localize("downloads.kind.modpack", nil), kind: "modpack",
                retry: { [weak self] in self?.receiveNotification(notification) },
                begin: { task in
                    task.installLocalModpack(atPath: packagePath ?? "")
                })
            return
        }
        if notification.name.rawValue != "InstallModpack" {
            return
        }
        enqueueModpackDownload(
            fromAPI: notification.object,
            detail: notification.userInfo?["detail"] as? [String: Any],
            at: (notification.userInfo?["index"] as? NSNumber)?.uintValue ?? 0)
    }

    @objc(enqueueModpackDownloadFromAPI:detail:atIndex:)
    func enqueueModpackDownload(fromAPI api: Any?, detail: [String: Any]?,
                                at index: UInt) {
        enqueueResourceDownload(
            withTitle: detail?["title"] as? String
                ?? localize("downloads.kind.modpack", nil),
            subtitle: localize("downloads.kind.modpack", nil), kind: "modpack",
            retry: { [weak self] in
                self?.enqueueModpackDownload(fromAPI: api, detail: detail, at: index)
            },
            begin: { task in
                task.downloadModpack(fromAPI: api as? ModpackAPI,
                                     detail: detail as NSDictionary?,
                                     at: index)
            })
    }

    @objc(invokeAfterJITEnabled:)
    func invokeAfterJITEnabled(_ handler: @escaping () -> Void) {
        invokeAfterJITEnabled(fromPresenter: self, handler: handler)
    }

    @objc(invokeAfterJITEnabledFromPresenter:handler:)
    func invokeAfterJITEnabled(fromPresenter presenter: UIViewController,
                               handler: @escaping () -> Void) {
        invokeAfterJITEnabled(fromPresenter: presenter, handler: handler, failure: nil)
    }

    @objc(invokeAfterJITEnabledFromPresenter:handler:failure:)
    func invokeAfterJITEnabled(fromPresenter presenter: UIViewController,
                               handler: @escaping () -> Void,
                               failure: ((String) -> Void)?) {
        localVersionList = nil
        remoteVersionList = nil

        if isJITEnabled(false) {
            handler()
            return
        }

        if getPrefBool("debug.debug_skip_wait_jit") {
            NSLog("Debug option skipped waiting for JIT. Java might not work.")
            handler()
            return
        }

        // Built-in StikJIT is the only JIT method. Any previously saved
        // external/wait selection is migrated to builtin in PLPreferences.
        invokeBuiltinJIT(fromPresenter: presenter, handler: handler, failure: failure)
    }

    @objc(invokeBuiltinJITFromPresenter:handler:failure:)
    func invokeBuiltinJIT(fromPresenter presenter: UIViewController,
                          handler: @escaping () -> Void,
                          failure: ((String) -> Void)?) {
        progressText.text = localize("launcher.wait_jit.title", nil)
        // No modal alert while JIT prepares; the progress text is enough.
        BuiltinJIT.shared.enable(withReadyHandler: { [weak self] error in
            guard let self = self else { return }
            if let error = error as NSError?,
               error.domain == NSCocoaErrorDomain,
               error.code == NSUserCancelledError {
                self.setInteractionEnabled(true, forDownloading: true)
                failure?("Installation cancelled before JIT was enabled.")
                return
            }
            if let error = error {
                self.setInteractionEnabled(true, forDownloading: true)
                if let failure = failure {
                    failure(error.localizedDescription)
                } else {
                    showDialog(localize("Error", nil), error.localizedDescription)
                }
            } else {
                    handler()
            }
        })
    }

    // MARK: - UIPopoverPresentationControllerDelegate

    func adaptivePresentationStyle(
        for controller: UIPresentationController,
        traitCollection: UITraitCollection) -> UIModalPresentationStyle {
        return .none
    }

    // MARK: - UIPickerView stuff

    func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int,
                    inComponent component: Int) {
        profileSelectedAt = Int32(row)
        // Load the selected profile's icon straight into the bottom bar.
        // Built-in and custom-photo icons are stored in the profile itself;
        // remote installer icons still load asynchronously through PLProfiles.
        let iconView = versionTextField.leftView as? UIImageView
        iconView?.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        if let iconView = iconView {
            PLProfiles.loadIcon(
                forProfile: PLProfiles.current.profiles[
                    PLProfiles.current.orderedProfileNames[row]] as? NSDictionary,
                into: iconView,
                size: CGSize(width: 40, height: 40))
        }
        versionTextField.text = self.pickerView(pickerView, titleForRow: row,
                                           forComponent: component)
        PLProfiles.current.selectedProfileName = versionTextField.text
    }

    func numberOfComponents(in pickerView: UIPickerView) -> Int {
        return 1
    }

    func pickerView(_ pickerView: UIPickerView,
                    numberOfRowsInComponent component: Int) -> Int {
        return PLProfiles.current.profiles.count
    }

    func pickerView(_ pickerView: UIPickerView, titleForRow row: Int,
                    forComponent component: Int) -> String? {
        return PLProfiles.current.orderedProfileNames[row]
    }

    func pickerView(_ pickerView: PLPickerView,
                    enumerateImageView imageView: UIImageView,
                    forRow row: Int, forComponent component: Int) {
        PLProfiles.loadIcon(
            forProfile: PLProfiles.current.profiles[
                PLProfiles.current.orderedProfileNames[row]] as? NSDictionary,
            into: imageView,
            size: CGSize(width: 40, height: 40))
    }

    @objc(versionClosePicker)
    func versionClosePicker() {
        versionTextField.endEditing(true)
        pickerView(versionPickerView,
                   didSelectRow: versionPickerView.selectedRow(inComponent: 0),
                   inComponent: 0)
        playUISelectionHaptic()
        playUITapSound()
    }

    // MARK: - View controller UI mode

    override var prefersHomeIndicatorAutoHidden: Bool {
        return true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // sidebarViewController macro from LauncherMenuViewController.h
        let sidebar = (splitViewController?.viewControllers[0]
            as? UINavigationController)?.viewControllers[0]
            as? LauncherMenuViewController
        sidebar?.updateAccountInfo()
        updatePlayBarVisibility()
    }
}
