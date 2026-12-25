//
//  SurfaceViewController.swift
//  Amethyst
//
//  Swift (UIKit, not SwiftUI) conversion of SurfaceViewController.h/.m.
//  Same shape, behaviour, order, texts and constants as the
//  Objective-C original; no redesign. The categories live in
//  SurfaceViewController+Navigation.swift,
//  SurfaceViewController+ExternalDisplay.swift and
//  SurfaceViewController+LogView.swift as extensions.
//
//  Core/graphics/input code is called as-is through the bridging
//  header, which must expose (as the original .m imported):
//  authenticator/BaseAuthenticator.h, customcontrols/ControlButton.h,
//  customcontrols/ControlDrawer.h, customcontrols/ControlSubButton.h,
//  customcontrols/CustomControlsUtils.h, input/ControllerInput.h,
//  input/GyroInput.h, input/KeyboardInput.h, TouchContacts.h,
//  JavaLauncher.h, LauncherPreferences.h, MinecraftResourceUtils.h,
//  PLProfiles.h, GameRefreshRate.h, FPSImprovements.h, sdl3_hook.h,
//  VulkanSurface.h, TrackedTextField.h, VirtualMouseCursor.h,
//  UIKit+hook.h, ios_uikit_bridge.h, ctxbridges/vk_bridge.h,
//  glfw_keycodes.h, renderer_info.h, utils.h (which pulls environ.h
//  and jni.h), plus GameSurfaceView.h, PLLogOutputView.h and
//  customcontrols/ControlLayout.h from the original header.
//  The old SurfaceViewController.h itself must NOT be in the bridging
//  header (it would redeclare this class and the globals below).
//

import AVFoundation
import Darwin
import GameController
import QuartzCore
import UIKit

// Globals declared in the original SurfaceViewController.h. Every
// remaining reader/writer is Swift (PLLogOutputView, AppDelegate,
// main, main_hook, JavaGUIViewController); no C/ObjC/Java code in
// this repo references these symbols, so they are plain Swift
// globals (@_silgen_name cannot be applied to a var).
var canAppendToLog: Bool = false
var fatalExitGroup: DispatchGroup? = nil
var virtualMouseEnabled: Bool = false
var virtualMouseFrame: CGRect = .zero
var lastVirtualMousePoint: CGPoint = .zero

// Declared in the original .m only.
@_silgen_name("memorystatus_control")
private func memorystatus_control(_ command: UInt32, _ pid: Int32, _ flags: UInt32,
                                  _ buffer: UnsafeMutableRawPointer?, _ buffersize: Int) -> Int32
private let MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT: UInt32 = 6

private let AMShortcutCancel: Int32 = -100
private var currentHotbarSlot: Int32 = -1
private var pojavWindow: GameSurfaceView?
private weak var touchOwner: SurfaceViewController?

// Test build 107 enabled the Metal HUD app-wide (MetalHudEnabled in
// Info.plist plus MetalHUDForceEnabled=1 written unconditionally), and
// only set mode=disabled on the surface and Vulkan drawable layers.
// Mohamed then could not turn the HUD off: any other CAMetalLayer in
// the app (the SDL window's layer, the host surface layer on the
// Vulkan path, menu layers) kept showing it, and the force-enabled
// default persisted across launches. The setting is now the only
// switch: the app-wide defaults follow it, and turning it off walks
// every window's layer tree and disables the HUD on every Metal
// layer, not just the two we knew about.
private func AMHudSyncDefaults(_ enabled: Bool) {
    let defaults = UserDefaults.standard
    if enabled {
        defaults.set(1, forKey: "MetalHUDForceEnabled")
        defaults.set(1, forKey: "MetalForceHudEnabled")
    } else {
        // Also clears the stale =1 Test build 107 wrote, so the next
        // launch starts with the HUD off everywhere, menus included.
        defaults.removeObject(forKey: "MetalHUDForceEnabled")
        defaults.removeObject(forKey: "MetalForceHudEnabled")
    }
    setenv("MTL_HUD_ENABLED", enabled ? "1" : "0", 1)
}

private func AMHudDisableLayerTree(_ layer: CALayer) {
    if #available(iOS 16, tvOS 16, *) {
        if let metalLayer = layer as? CAMetalLayer {
            if metalLayer.developerHUDProperties?["mode"] as? String != "disabled" {
                metalLayer.developerHUDProperties = ["mode": "disabled",
                                                     "MTL_HUD_ENABLED": "0"]
            }
        }
    }
    for sublayer in layer.sublayers ?? [] {
        AMHudDisableLayerTree(sublayer)
    }
}

private func AMHudDisableAllMetalLayers() {
    for scene in UIApplication.shared.connectedScenes {
        guard let windowScene = scene as? UIWindowScene else { continue }
        for window in windowScene.windows {
            AMHudDisableLayerTree(window.layer)
        }
    }
}

// Swift port of the AMContacts/AMContactUpdate logic from
// TouchContacts.h (fixed 32-slot table), with identical semantics:
// UIKit owns the touch identity, only its monotonically assigned
// number leaves this thread. (The C struct's fixed array does not
// import into Swift in a usable form.)
struct SurfaceTouchContact {
    var key: UInt = 0
    var id: Int32 = 0
    var x: Float = 0
    var y: Float = 0
}

struct SurfaceTouchContacts {
    var slots: [SurfaceTouchContact] = Array(repeating: SurfaceTouchContact(), count: 32)
    var next: UInt32 = 0

    mutating func update(key: UInt, action: Int32, x: Double, y: Double,
                         w: Double, h: Double) -> SurfaceTouchContact? {
        if key == 0 { return nil }
        var slotIndex: Int? = nil
        var emptyIndex: Int? = nil
        for i in slots.indices {
            if slots[i].key == key { slotIndex = i; break }
            if slots[i].key == 0 && emptyIndex == nil { emptyIndex = i }
        }
        let valid = w > 0 && h > 0 && w.isFinite && h.isFinite && x.isFinite && y.isFinite
        if action == Int32(AMDown) {
            if !valid || slotIndex != nil || emptyIndex == nil { return nil }
            next &+= 1
            if next > UInt32(Int32.max) { next = 1 }
            slotIndex = emptyIndex
            slots[slotIndex!] = SurfaceTouchContact(key: key, id: Int32(next), x: 0, y: 0)
        } else if slotIndex == nil {
            return nil
        }
        let i = slotIndex!
        if valid && action != Int32(AMCancel) {
            let nx = Float(min(1, max(0, x / w)))
            let ny = Float(min(1, max(0, y / h)))
            if action == Int32(AMMotion) && nx == slots[i].x && ny == slots[i].y { return nil }
            slots[i].x = nx
            slots[i].y = ny
        } else if action == Int32(AMMotion) {
            return nil
        }
        let out = slots[i]
        if action == Int32(AMUp) || action == Int32(AMCancel) { slots[i].key = 0 }
        return out
    }
}

@objc(SurfaceViewController)
class SurfaceViewController: UIViewController, UITextFieldDelegate, UIGestureRecognizerDelegate {

    @objc var ctrlView: ControlLayout?
    @objc var surfaceView: GameSurfaceView?
    @objc var touchView: UIView?
    @objc var mousePointerView: UIImageView?
    @objc var scrollPanGesture: UIPanGestureRecognizer?

    @objc var rootView: UIView?

    // LogView category
    @objc var logOutputView: PLLogOutputView?

    // Navigation category
    @objc var menuArray: [String]?
    @objc var menuView: UITableView?
    @objc var edgeGesture: UIScreenEdgePanGestureRecognizer?
    // In-game Settings panel embedded in the side-menu area (child VC),
    // nil while closed. Declared here so SurfaceViewController can
    // avoid restoring full-screen while the panel is open.
    @objc var settingsPanelController: UIViewController?
    @objc var settingsPanelView: UIView?

    var contacts = SurfaceTouchContacts()
    var directTouch = false
    var directGUI = false
    var previousToggle = false
    var guiFinger: Int32 = 0
    var heldControls: Set<ControlButton> = []

    var metadata: NSDictionary?
    var gameDisplayLink: CADisplayLink?
    var dynRes: ame_dynres_t = ame_dynres_init()
    var lastDisplayTimestamp: TimeInterval = 0
    var gameViewVisible = false
    var gameAppActive = false
    var minecraftLaunched = false
    var landscapeLaunchCheckScheduled = false
    var lastSurfaceLayoutSize: CGSize = .zero

    var inputTextField: TrackedTextField?
    var keyboardInsetHeight: CGFloat = 0
    var keyboardRawInsetHeight: CGFloat = 0
    var chatKeyboardArmed = false
    var chatKeyboardArmTime: TimeInterval = 0
    var textAreaKnown = false
    var textAreaIsChat = false
    var perfHUDLogged = false
    var touchEscapeButton: UIButton?
    var touchKeyboardButton: UIButton?
    var swipeableButtons: [ControlButton] = []
    var swipingButton: ControlButton?
    var primaryTouch: UITouch?
    var hotbarTouch: UITouch?

    var longPressGesture: UILongPressGestureRecognizer?
    var longPressTwoGesture: UILongPressGestureRecognizer?
    var tapGesture: UITapGestureRecognizer?
    var doubleTapGesture: UITapGestureRecognizer?

    var mouseConnectCallback: NSObjectProtocol?
    var mouseDisconnectCallback: NSObjectProtocol?
    var controllerConnectCallback: NSObjectProtocol?
    var controllerDisconnectCallback: NSObjectProtocol?

    var screenScale: CGFloat = 0
    var mouseSpeed: CGFloat = 0
    var clickRange: CGRect = .zero
    var isMacCatalystApp = false
    var shouldHideControlsFromRecording = false
    var shouldTriggerClick = false
    var shouldTriggerHaptic = false
    var slideableHotbar = false
    var toggleHidden = false

    var enableMouseGestures = false
    var enableHotbarGestures = false

    var lightHaptic: UIImpactFeedbackGenerator?
    var mediumHaptic: UIImpactFeedbackGenerator?

    @objc convenience init(metadata: NSDictionary?) {
        self.init(nibName: nil, bundle: nil)
        self.metadata = metadata
    }

    // The game surface is landscape-only. Launching while the launcher is still
    // portrait seeds Minecraft/SDL with a portrait window (1320x2868); rotating
    // afterwards stretches that portrait drawable over the landscape screen, so
    // the GUI renders squashed and cursor/touch mapping lands in the wrong place
    // (Metal has no host-geometry override to correct it, unlike Vulkan).
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        if isMacCatalystApp || UIDevice.current.userInterfaceIdiom == .tv {
            return .all
        }
        return .landscape
    }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        return .landscapeRight
    }

    // These three overrides were in the Navigation category; Swift
    // extensions cannot override, so they live in the class body.
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        if !(menuView?.isHidden ?? false) {
            return []
        }
        return [.bottom, .right]
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        return (menuView?.isHidden ?? false) &&
            getPrefBool("debug.debug_hide_home_indicator")
    }

    override var prefersStatusBarHidden: Bool {
        return menuView?.isHidden ?? false
    }

    // The game subviews are framed manually (no autoresizing masks), and
    // replacing the window's root view controller does not reliably deliver
    // viewWillTransitionToSize: in LiveContainer. The log from build #84
    // showed exactly that: view bounds rotated to 956x440, but the surface
    // frame stayed 440x956, so Minecraft/Metal launched with a 1320x2868
    // portrait window stretched over the landscape screen and the controls
    // (framed from the same stale geometry) landed in the wrong place.
    // Keep every game view framed from the view's current bounds.
    func layoutGameSurfaceViews() {
        let size = view.bounds.size
        if size.width <= 0 || size.height <= 0 { return }
        guard let rootView = rootView else { return }
        // Setting frame while the swipe-menu scale transform is active
        // corrupts bounds/center (frame is undefined under a transform).
        // With the menu closed the game must be unscaled, so clear any
        // leftover scale before framing; with the menu open, leave the
        // transform and center to the gesture/animation code.
        if (menuView?.isHidden ?? false) && settingsPanelController == nil &&
            !rootView.transform.isIdentity {
            rootView.transform = .identity
        }
        rootView.frame = CGRect(x: 0, y: 0, width: size.width + 30.0, height: size.height)
        rootView.bounds = CGRect(x: 0, y: 0, width: size.width + 30.0, height: size.height)
        touchView?.frame = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        // While the keyboard is up the game surface keeps its full size and
        // slides up by the keyboard + text box height, so its bottom edge
        // (chat, command suggestions, hotbar) sits above them. Minecraft is
        // never told a smaller height: shrinking the window squashed the
        // picture into a wide strip (2868x492 on iPhone, worse on iPad) and
        // shrank the GUI. Sliding keeps the natural aspect; only the top of
        // the picture is cropped off-screen while typing.
        surfaceView?.frame = CGRect(x: 0, y: -keyboardInsetHeight,
                                    width: size.width, height: size.height)
        ctrlView?.frame = getSafeArea(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        for subview in ctrlView?.subviews ?? [] {
            (subview as? ControlButton)?.update()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        if size.width <= 0 || size.height <= 0 ||
            size == lastSurfaceLayoutSize {
            return
        }
        lastSurfaceLayoutSize = size
        // Build #85 log: launch went out with a landscape window and a
        // landscape surface frame, yet the Metal drawable stayed portrait
        // (1320x2868 in the HUD) and the GUI/controls were squashed. A
        // layout pass during the rotation animation can still report the
        // old portrait bounds after the landscape one; reframing from it
        // rewrites the surface frame, the CAMetalLayer drawableSize and
        // the screen size sent to SDL back to portrait, and nothing
        // corrected it afterwards. Once the game has launched landscape,
        // a portrait bounds pass is transition noise, not geometry.
        if minecraftLaunched && size.width < size.height &&
            !isMacCatalystApp && UIDevice.current.userInterfaceIdiom != .tv {
            NSLog("[Surface] ignoring portrait layout %.0fx%.0f after landscape launch",
                  size.width, size.height)
            return
        }
        layoutGameSurfaceViews()
        if surfaceView != nil {
            updateSavedResolution()
        }
        // Rotation landed (possibly without viewWillTransitionToSize:).
        // Do not launch on this first landscape layout pass: the rotation
        // animation may still deliver stale portrait geometry afterwards
        // (see above). Wait a beat and launch only if the bounds are
        // still landscape, so the final geometry is what seeds the game.
        if !minecraftLaunched && size.width >= size.height &&
            surfaceView != nil && !landscapeLaunchCheckScheduled &&
            !isMacCatalystApp && UIDevice.current.userInterfaceIdiom != .tv {
            landscapeLaunchCheckScheduled = true
            NSLog("[Surface] landscape bounds %.0fx%.0f in layout, confirming before launch",
                  size.width, size.height)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self = self else { return }
                self.landscapeLaunchCheckScheduled = false
                if self.minecraftLaunched { return }
                let settled = self.view.bounds.size
                if settled.width < settled.height {
                    NSLog("[Surface] bounds back to portrait %.0fx%.0f, still waiting",
                          settled.width, settled.height)
                    return
                }
                NSLog("[Surface] landscape bounds settled %.0fx%.0f, launching",
                      settled.width, settled.height)
                self.layoutGameSurfaceViews()
                self.updateSavedResolution()
                self.launchMinecraft()
            }
        }
    }

    func launchMinecraftWhenLandscape() {
        if minecraftLaunched { return }
        let size = view.bounds.size
        let landscape = size.width >= size.height
        if landscape || isMacCatalystApp || UIDevice.current.userInterfaceIdiom == .tv {
            updateSavedResolution()
            launchMinecraft()
            return
        }
        NSLog("[Surface] waiting for landscape before launch (bounds %.0fx%.0f)",
              size.width, size.height)
        requestLandscapeGeometry()
        // Poll the bounds instead of one blind timeout: viewDidLayoutSubviews
        // and viewWillTransitionToSize: are not reliably delivered for a root
        // view controller swap inside LiveContainer, and launching portrait
        // seeds a portrait drawable that stretches over the landscape screen
        // (squashed GUI, controls landing in the wrong place). Rotation can
        // still be locked or refused, so after ~10s launch anyway; the SDL
        // bridge then corrects the window size when rotation lands.
        var attempts = 0
        var check: (() -> Void)?
        check = { [weak self] in
            guard let self = self, !self.minecraftLaunched else { return }
            let bounds = self.view.bounds.size
            if bounds.width >= bounds.height {
                NSLog("[Surface] landscape bounds %.0fx%.0f while waiting, launching",
                      bounds.width, bounds.height)
                self.layoutGameSurfaceViews()
                self.updateSavedResolution()
                self.launchMinecraft()
                return
            }
            attempts += 1
            if attempts >= 20 {
                NSLog("[Surface] landscape wait ended, launching (bounds %.0fx%.0f)",
                      bounds.width, bounds.height)
                self.updateSavedResolution()
                self.launchMinecraft()
                return
            }
            self.requestLandscapeGeometry()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { check?() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { check?() }
    }

    // viewDidLoad can run before the view is in a window, so the geometry
    // request has to be repeatable once the surface is actually on screen.
    func requestLandscapeGeometry() {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            if let scene = view.window?.windowScene {
                let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: .landscape)
                scene.requestGeometryUpdate(prefs) { error in
                    NSLog("[Surface] landscape geometry request failed: %@", error as NSError)
                }
            }
        }
        #endif
        if #available(iOS 16.0, *) {
            setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        touchOwner = self
        NotificationCenter.default.addObserver(self, selector: #selector(touchWillResignActive(_:)),
            name: UIApplication.willResignActiveNotification, object: nil)
        isControlModifiable = false
        isMacCatalystApp = ProcessInfo.processInfo.isMacCatalystApp
        // developerHUDProperties only shows/hides the HUD; it does not
        // enable it. Apple documents enabling via the MetalHudEnabled
        // Info.plist key or the MetalHUDForceEnabled user default, and on
        // iOS the Developer settings route only covers Xcode/TestFlight
        // installs, so on the friend's iPad mini the properties were set
        // yet nothing appeared. Test build 107 therefore enabled it
        // app-wide unconditionally, which made it impossible to turn
        // off. Now the app-wide enablement follows the setting: on means
        // the defaults are set before any game Metal layer exists and
        // the HUD library is loaded; off means the defaults are cleared
        // (including the stale =1 107 wrote) and the library is not
        // loaded at all.
        let hudEnabled = getPrefBool("video.performance_hud")
        AMHudSyncDefaults(hudEnabled)
        let hudLib = hudEnabled ? dlopen("/usr/lib/libMTLHud.dylib", RTLD_NOW | RTLD_GLOBAL) : nil
        NSLog("[Surface] Metal HUD enabled=%d library %@",
              hudEnabled ? 1 : 0,
              hudEnabled ? (hudLib != nil ? "loaded" : String(cString: dlerror()!)) : "not loaded")

        lightHaptic = UIImpactFeedbackGenerator(style: .light)
        mediumHaptic = UIImpactFeedbackGenerator(style: .medium)

        //setPrefBool("internal.internal_launch_on_boot", false)

        UIApplication.shared.isIdleTimerDisabled = true
        let isTVOS = UIDevice.current.userInterfaceIdiom == .tv
        if !isTVOS {
            setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
            setNeedsUpdateOfHomeIndicatorAutoHidden()
        }

        gameDisplayLink = CADisplayLink(target: self, selector: #selector(gameDisplayTick))
        gameDisplayLink!.isPaused = true
        gameAppActive = UIApplication.shared.applicationState == .active
        gameDisplayLink!.add(to: .main, forMode: .common)
        for name in [
            UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification,
            NSNotification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification
        ] {
            NotificationCenter.default.addObserver(self, selector: #selector(gameDisplayEnvironmentChanged(_:)),
                name: name, object: nil)
        }

        let screenScale = UIScreen.main.scale
        dynRes = ame_dynres_init()

        updateSavedResolution()

        rootView = UIView(frame: CGRect(x: 0, y: 0, width: view.frame.size.width + 30.0, height: view.frame.size.height))
        view.addSubview(rootView!)

        heldControls = []
        ctrlView = ControlLayout(frame: getSafeArea(view.frame))

        initCategory_Navigation()

        surfaceView = GameSurfaceView(frame: view.frame)
        surfaceView!.layer.contentsScale = screenScale
        surfaceView!.layer.magnificationFilter = .nearest
        surfaceView!.layer.minificationFilter = .nearest
        surfaceView!.isMultipleTouchEnabled = true
        pojavWindow = surfaceView

        touchView = UIView(frame: view.frame)
        touchView!.backgroundColor = UIColor(red: 0, green: 0, blue: 0, alpha: 1)
        touchView!.isMultipleTouchEnabled = true
        touchView!.addSubview(surfaceView!)

        rootView!.addSubview(touchView!)
        rootView!.addSubview(ctrlView!)

        setupCategory_Navigation()

        let hoverGesture = UIHoverGestureRecognizer(target: self, action: #selector(surfaceOnHover(_:)))
        touchView!.addGestureRecognizer(hoverGesture)

        tapGesture = UITapGestureRecognizer(
            target: self, action: #selector(surfaceOnClick(_:)))
        tapGesture!.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tapGesture!.delegate = self
        tapGesture!.numberOfTapsRequired = 1
        tapGesture!.numberOfTouchesRequired = 1
        tapGesture!.cancelsTouchesInView = false
        touchView!.addGestureRecognizer(tapGesture!)

        doubleTapGesture = UITapGestureRecognizer(
            target: self, action: #selector(surfaceOnDoubleClick(_:)))
        doubleTapGesture!.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        doubleTapGesture!.delegate = self
        doubleTapGesture!.numberOfTapsRequired = 2
        doubleTapGesture!.numberOfTouchesRequired = 1
        doubleTapGesture!.cancelsTouchesInView = false
        touchView!.addGestureRecognizer(doubleTapGesture!)

        longPressGesture = UILongPressGestureRecognizer(
            target: self, action: #selector(surfaceOnLongpress(_:)))
        longPressGesture!.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        longPressGesture!.cancelsTouchesInView = false
        longPressGesture!.delegate = self
        touchView!.addGestureRecognizer(longPressGesture!)

        longPressTwoGesture = UILongPressGestureRecognizer(target: self, action: #selector(keyboardGesture(_:)))
        longPressTwoGesture!.numberOfTouchesRequired = 2
        longPressTwoGesture!.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        longPressTwoGesture!.cancelsTouchesInView = false
        longPressTwoGesture!.delegate = self
        touchView!.addGestureRecognizer(longPressTwoGesture!)

        scrollPanGesture = UIPanGestureRecognizer(
            target: self, action: #selector(surfaceOnTouchesScroll(_:)))
        scrollPanGesture!.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        scrollPanGesture!.delegate = self
        scrollPanGesture!.minimumNumberOfTouches = 2
        scrollPanGesture!.maximumNumberOfTouches = 2
        touchView!.addGestureRecognizer(scrollPanGesture!)

        // Virtual mouse
        virtualMouseEnabled = getPrefBool("control.virtmouse_enable")
        let cursorSize = VirtualMouseCursor.currentCursorSize()
        virtualMouseFrame = CGRect(x: view.frame.size.width / 2, y: view.frame.size.height / 2, width: cursorSize.width, height: cursorSize.height)
        mousePointerView = UIImageView(frame: virtualMouseFrame)
        mousePointerView!.autoresizingMask = [.flexibleLeftMargin, .flexibleTopMargin, .flexibleRightMargin, .flexibleBottomMargin]
        mousePointerView!.isHidden = !virtualMouseEnabled
        VirtualMouseCursor.applyCurrentCursor(to: mousePointerView!)
        NSLog("[Amethyst] Virtual mouse cursor: shape=%@ color=%@ size=%.0fx%.0f", VirtualMouseCursor.currentShape(), VirtualMouseCursor.currentColorName(), cursorSize.width, cursorSize.height)
        mousePointerView!.isUserInteractionEnabled = false
        touchView!.addSubview(mousePointerView!)

        inputTextField = TrackedTextField(frame: .zero)
        inputTextField!.delegate = self
        inputTextField!.clearsOnBeginEditing = true
        inputTextField!.sendChar = { [weak self] keychar in
            if keychar == 47 { self?.armChatKeyboard() } // '/'
            _ = CallbackBridge_nativeSendChar(keychar)
        }
        inputTextField!.sendCharMods = { keychar, mods in
            _ = CallbackBridge_nativeSendCharMods(keychar, mods)
        }
        inputTextField!.sendWholeText = { text in
            _ = CallbackBridge_nativeSendText(text)
        }
        inputTextField!.sendKey = { key, scancode, action, mods in
            CallbackBridge_nativeSendKey(key, scancode, action, mods)
        }

        swipeableButtons = []

        KeyboardInput.initKeycodeTable()
        mouseConnectCallback = NotificationCenter.default.addObserver(forName: NSNotification.Name.GCMouseDidConnect, object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            NSLog("Input: Mouse connected!")
            let mouse = note.object as! GCMouse
            self.registerMouseCallbacks(mouse)
            self.mousePointerView?.isHidden = self.directTouch || isGrabbing != 0 || !virtualMouseEnabled
            if #available(iOS 14.0, *) {
                self.setNeedsUpdateOfPrefersPointerLocked()
            }
        }
        mouseDisconnectCallback = NotificationCenter.default.addObserver(forName: NSNotification.Name.GCMouseDidDisconnect, object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            NSLog("Input: Mouse disconnected!")
            let mouse = note.object as! GCMouse
            mouse.mouseInput?.mouseMovedHandler = nil
            mouse.mouseInput?.leftButton.pressedChangedHandler = nil
            mouse.mouseInput?.middleButton?.pressedChangedHandler = nil
            mouse.mouseInput?.rightButton?.pressedChangedHandler = nil
            for button in mouse.mouseInput?.auxiliaryButtons ?? [] {
                button.pressedChangedHandler = nil
            }
            if #available(iOS 14.0, *) {
                self.setNeedsUpdateOfPrefersPointerLocked()
            }
            if getPrefBool("controll.hardware_hide") {
                self.ctrlView?.isHidden = false
            }
        }
        if GCMouse.current != nil {
            registerMouseCallbacks(GCMouse.current!)
        }

        // TODO: deal with multiple controllers by letting users decide which one to use?
        controllerConnectCallback = NotificationCenter.default.addObserver(forName: NSNotification.Name.GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            NSLog("Input: Controller connected!")
            let controller = note.object as! GCController
            ControllerInput.initKeycodeTable()
            ControllerInput.registerControllerCallbacks(controller)
            self.mousePointerView?.isHidden = self.directTouch || isGrabbing != 0
            virtualMouseEnabled = true
            if getPrefBool("control.hardware_hide") {
                self.ctrlView?.isHidden = true
            }
        }
        controllerDisconnectCallback = NotificationCenter.default.addObserver(forName: NSNotification.Name.GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            NSLog("Input: Controller disconnected!")
            let controller = note.object as! GCController
            ControllerInput.unregisterControllerCallbacks(controller)
            if getPrefBool("control.hardware_hide") {
                self.ctrlView?.isHidden = false
            }
        }
        if GCController.controllers().count == 1 {
            ControllerInput.initKeycodeTable()
            ControllerInput.registerControllerCallbacks(GCController.controllers().first!)
        }

        inputTextField!.installAboveKeyboard(in: view)
        let kbCenter = NotificationCenter.default
        kbCenter.addObserver(self, selector: #selector(gameKeyboardFrameChanged(_:)),
                         name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        kbCenter.addObserver(self, selector: #selector(gameKeyboardFrameChanged(_:)),
                         name: UIResponder.keyboardWillHideNotification, object: nil)

        initCategory_LogView()

        // setPreferredFramesPerSecond(1000)
        updateJetsamControl()
        updatePreferenceChanges()
        loadCustomControls()

        if UIApplication.shared.connectedScenes.count > 1 &&
            getPrefBool("video.fullscreen_airplay") {
            switchToExternalDisplay()
        }

        launchMinecraftWhenLandscape()
    }

    @objc func gameDisplayTick() {
        GyroInput.tick()
        ControllerInput.tick()
        fpsDisplayTick()
    }

    func armChatKeyboard() {
        chatKeyboardArmed = true
        chatKeyboardArmTime = Date.timeIntervalSinceReferenceDate
        applyKeyboardInset(animated: true)
    }

    func disarmChatKeyboard() {
        chatKeyboardArmed = false
        applyKeyboardInset(animated: true)
    }

    // The slide-up exists for chat only: its input sits at the bottom edge, so
    // sliding the full-size surface up puts chat/suggestions/hotbar above the
    // keyboard. Everywhere else (creative search at the top, signs, books) the
    // old behaviour stays: the keyboard covers the game and nothing moves.
    // How the launcher knows: SDL_SetTextInputArea reports where the focused
    // edit box is (bottom edge = chat), and the Chat touch button / slash arm
    // it for paths that never report an area (older versions, manual keyboard).
    func keyboardShouldSlideForChat() -> Bool {
        if textAreaKnown { return textAreaIsChat }
        return chatKeyboardArmed &&
            Date.timeIntervalSinceReferenceDate - chatKeyboardArmTime < 60.0
    }

    func applyKeyboardInset(animated: Bool) {
        let inset = keyboardShouldSlideForChat() ? keyboardRawInsetHeight : 0
        if abs(inset - keyboardInsetHeight) < 1.0 { return }
        keyboardInsetHeight = inset
        NSLog("[Surface] keyboard inset %.0f (raw %.0f, chat=%d areaKnown=%d areaChat=%d armed=%d)",
              inset, keyboardRawInsetHeight, keyboardShouldSlideForChat() ? 1 : 0,
              textAreaKnown ? 1 : 0, textAreaIsChat ? 1 : 0, chatKeyboardArmed ? 1 : 0)
        // No resolution update: the game keeps its full window size, only
        // the surface origin moves, so nothing re-renders squashed.
        let apply = {
            self.layoutGameSurfaceViews()
            self.positionVirtualMouse()
        }
        if animated { UIView.animate(withDuration: 0.25, animations: apply) }
        else { apply() }
    }

    func setTextAreaKnown(_ known: Bool, isChat: Bool) {
        if textAreaKnown == known && textAreaIsChat == isChat { return }
        textAreaKnown = known
        textAreaIsChat = isChat
        NSLog("[Surface] text input area known=%d chat=%d", known ? 1 : 0, isChat ? 1 : 0)
        applyKeyboardInset(animated: true)
    }

    @objc func gameKeyboardFrameChanged(_ note: Notification) {
        if view.window == nil { return }
        var inset: CGFloat = 0
        if note.name != UIResponder.keyboardWillHideNotification {
            let end = (note.userInfo![UIResponder.keyboardFrameEndUserInfoKey] as! NSValue).cgRectValue
            let local = view.convert(end, from: view.window!.screen.coordinateSpace)
            let overlap = view.bounds.intersection(local)
            // Only a docked keyboard (touching the bottom edge) can slide the
            // game up; a floating keyboard leaves it alone. +52 keeps the
            // chat clear of the text box that sits above the keyboard.
            if !overlap.isEmpty &&
                overlap.maxY >= view.bounds.maxY - 1.0 {
                inset = overlap.height + 52.0
            }
        }
        keyboardRawInsetHeight = inset
        if inset <= 0 {
            // Keyboard closed: everything returns, chat intent expires.
            chatKeyboardArmed = false
        }
        applyKeyboardInset(animated: true)
    }

    // Returning from a modal (Settings, Custom Controls) must land on the
    // full-screen game. Test build 104 only animated the swipe-menu scale
    // back to 1 before presenting Settings, and the friend's iPad mini
    // still came back to the shrunk game with the menu beside it, so do
    // not trust that animation: if the menu scale or the menu itself is
    // still hanging around when this view (re)appears, reset both
    // synchronously and reframe. No-op at launch and whenever the menu is
    // already closed at full size; the swipe menu itself never triggers
    // appearance callbacks.
    func restoreFullScreenGameSurfaceIfNeeded() {
        guard let rootView = rootView, let menuView = menuView else { return }
        // Settings now opens as a panel in the side-menu area with the
        // game intentionally shrunk beside it. Alerts/pickers presented
        // from that panel still trigger appearance callbacks here, and
        // they must not unshrink the game or hide the menu under the
        // panel. Closing the panel returns to the menu; closing the
        // menu returns to full-screen.
        if settingsPanelController != nil { return }
        let scaled = abs(rootView.transform.a - 1.0) > 0.01 ||
                      abs(rootView.transform.d - 1.0) > 0.01
        if !scaled && menuView.isHidden { return }
        NSLog("[Surface] restoring full-screen game (scale=%.2f menuHidden=%d)",
              rootView.transform.a, menuView.isHidden ? 1 : 0)
        rootView.layer.removeAllAnimations()
        menuView.layer.removeAllAnimations()
        rootView.transform = .identity
        menuView.isHidden = true
        layoutGameSurfaceViews()
        rootView.center = CGPoint(x: rootView.bounds.size.width / 2,
                                   y: rootView.bounds.size.height / 2)
        if surfaceView != nil {
            updateSavedResolution()
        }
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        setNeedsStatusBarAppearanceUpdate()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Start of the dismissal transition: restore now so the game is
        // already full-size while Settings slides away, not after it.
        restoreFullScreenGameSurfaceIfNeeded()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Catch anything that re-shrank the game during the transition.
        restoreFullScreenGameSurfaceIfNeeded()
        // Game surface is on screen: the launcher's loading overlay (shown
        // by LauncherNavigationController) listens for this and fades out.
        NotificationCenter.default
            .post(name: Notification.Name("AmethystGameSurfaceReadyNotification"), object: self)
        gameViewVisible = true
        gameDisplayEnvironmentChanged(nil)
        if #available(iOS 14.0, *) {
            setNeedsUpdateOfPrefersPointerLocked()
        }
        // The view is in its window now, so the landscape geometry request
        // can actually reach the scene (it may have had no window in
        // viewDidLoad).
        if !minecraftLaunched &&
            view.bounds.size.width < view.bounds.size.height &&
            !isMacCatalystApp && UIDevice.current.userInterfaceIdiom != .tv {
            requestLandscapeGeometry()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        gameViewVisible = false
        gameDisplayEnvironmentChanged(nil)
        super.viewWillDisappear(animated)
    }

    @objc func gameDisplayEnvironmentChanged(_ notification: Notification?) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.gameDisplayEnvironmentChanged(notification) }
            return
        }
        if notification?.name == UIApplication.willResignActiveNotification { gameAppActive = false }
        if notification?.name == UIApplication.didBecomeActiveNotification { gameAppActive = true }
        let screen = surfaceView?.window?.screen ?? viewIfLoaded?.window?.screen
        guard let link = gameDisplayLink else { return }
        link.isPaused = !gameViewVisible || !gameAppActive || screen == nil
        if link.isPaused { return }

        let info = ProcessInfo.processInfo
        let setting = getPrefBool("video.max_framerate") ? AMGameRefresh120 : AMGameRefresh60
        let target = AMGameRefreshRate(Int32(setting), Int32(screen!.maximumFramesPerSecond),
            info.isLowPowerModeEnabled, Int32(info.thermalState.rawValue))
        // Frame pacing: stable pins the display link to the target (FIFO-style);
        // low_latency lets it float below the target (mailbox-style) so a missed
        // frame does not force a full extra vsync wait.
        let lowLatency = (getPrefObject("video.frame_pacing") as? String) == "low_latency"
        if #available(iOS 15.0, tvOS 15.0, *) {
            let range = link.preferredFrameRateRange
            let rangeMin = lowLatency ? min(30, target) : target
            if range.minimum != Float(rangeMin) || range.maximum != Float(target) || range.preferred != Float(target) {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(rangeMin), maximum: Float(target), preferred: Float(target))
                NSLog("[FPS] frame pacing=%@ target=%dHz vsync=%@ swapInterval=%d",
                      lowLatency ? "low_latency" : "stable", target,
                      getPrefBool("video.vsync") ? "on" : "off",
                      ame_swap_interval(getPrefBool("video.vsync")))
            }
        } else if link.preferredFramesPerSecond != Int(target) {
            link.preferredFramesPerSecond = Int(target)
        }
    }

    deinit {
        gameDisplayLink?.invalidate()
    }

    // Dynamic resolution feedback from display-link cadence (plus thermal
    // pressure as a slow-frame signal). Default off; see FPSImprovements.h for
    // the hysteresis/cooldown/clamp policy.
    func fpsDisplayTick() {
        if !getPrefBool("video.dynamic_resolution") { return }
        let now = gameDisplayLink!.timestamp
        let last = lastDisplayTimestamp
        lastDisplayTimestamp = now
        if last <= 0 || now <= last { return }
        var frameMs = (now - last) * 1000.0
        var target = Int32(getPrefInt("video.dynamic_resolution_target"))
        if target <= 0 { target = 60 }
        if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            frameMs = max(frameMs, (1000.0 / Double(target)) * 1.3)
        }
        var state = dynRes
        let changed = ame_dynres_update(&state, frameMs, target, now)
        dynRes = state
        if changed > 0 {
            NSLog("[FPS] dynamic resolution scale=%.0f%% of ceiling (target %d fps, frame %.1fms)",
                  Double(changed) * 100, target, frameMs)
            updateSavedResolution()
        }
    }

    func updateAudioSettings() {
        var sessionError: NSError? = nil
        var category: AVAudioSession.Category
        var options: AVAudioSession.CategoryOptions = []
        if getPrefBool("video.allow_microphone") {
            category = .playAndRecord
            options.formUnion([.allowAirPlay, .allowBluetoothA2DP, .defaultToSpeaker])
        } else if getPrefBool("video.silence_with_switch") {
            category = .soloAmbient
        } else {
            category = .playback
        }
        if !getPrefBool("video.silence_other_audio") {
            options.formUnion(.mixWithOthers)
        }
        let session = AVAudioSession.sharedInstance()
        do { try session.setCategory(category, options: options) } catch let error as NSError { sessionError = error }
        do { try session.setActive(true) } catch let error as NSError { sessionError = error }
        _ = sessionError
    }

    func updateJetsamControl() {
        if !getEntitlementValue("com.apple.private.memorystatus") {
            return
        }
        // More 1024MB is necessary for other memory regions (native, Java GC, etc.)
        let limit = UInt32(getPrefInt("java.allocated_memory") + 1024)
        if memorystatus_control(MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT, getpid(), limit, nil, 0) == -1 {
            NSLog("Failed to set Jetsam task limit: error: %@", String(cString: strerror(errno)))
        } else {
            NSLog("Successfully set Jetsam task limit")
        }
    }

    // developerHUDProperties was only set once in updatePreferenceChanges,
    // before the Metal layer had a device/drawable; on the friend's iPad it
    // never appeared while the toggle was on (no HUD line in the log at all).
    // Re-apply it whenever the surface geometry is (re)written, like the
    // Vulkan drawable path already does, and log the state once so a log
    // proves whether the HUD was requested and on what layer.
    func applyPerformanceHUD() {
        guard let surfaceView = surfaceView else { return }
        let enabled = getPrefBool("video.performance_hud")
        // Keep the app-wide enablement in step with the setting, so a
        // toggle in the in-game settings panel also decides the next
        // launch, and load the HUD library if it was just turned on.
        AMHudSyncDefaults(enabled)
        if enabled {
            _ = dlopen("/usr/lib/libMTLHud.dylib", RTLD_NOW | RTLD_GLOBAL)
        }
        if #available(iOS 16, tvOS 16, *) {
            if !enabled {
                // Off means off everywhere: every CAMetalLayer in every
                // window gets mode=disabled, including the SDL window's
                // layer and the host surface layer that the Vulkan path
                // below used to skip. The Vulkan drawable is covered by
                // the walk when it is in the hierarchy, and by
                // AMUpdateVulkanSurfaceGeometry when it is not yet.
                if AMUsesVulkanSurfaceGeometry() {
                    AMUpdateVulkanSurfaceGeometry(surfaceView)
                }
                AMHudDisableAllMetalLayers()
                if !perfHUDLogged {
                    perfHUDLogged = true
                    NSLog("[Surface] performance HUD disabled on all Metal layers")
                }
                return
            }
            // On the Vulkan path the presenting CAMetalLayer is the drawable
            // subview VulkanSurface owns, not this view's layer: with the
            // Zink renderer selected the host layer is a plain CALayer (the
            // game still boots on Vulkan from options.txt), so checking only
            // surfaceView.layer logged "not CAMetalLayer" and never applied
            // the HUD where frames are presented. VulkanSurface applies it
            // to its drawable layer, retrying until MoltenVK sets a device.
            if AMUsesVulkanSurfaceGeometry() {
                AMUpdateVulkanSurfaceGeometry(surfaceView)
                if !perfHUDLogged {
                    perfHUDLogged = true
                    NSLog("[Surface] performance HUD enabled=%d on Vulkan drawable layer", enabled ? 1 : 0)
                }
                return
            }
            if let layer = surfaceView.layer as? CAMetalLayer {
                // "main" designates this as the presenting layer whose
                // present interval drives the metrics when several Metal
                // layers exist. MTL_HUD_ENABLED in the dictionary asks
                // for the overlay on this layer even if the app was
                // launched with the setting off and it was just toggled
                // on in game.
                let want = ["mode": "main",
                            "MTL_HUD_ENABLED": "1"]
                if layer.developerHUDProperties?["mode"] as? String != want["mode"] {
                    layer.developerHUDProperties = want
                }
                if !perfHUDLogged {
                    perfHUDLogged = true
                    NSLog("[Surface] performance HUD enabled=%d layer=%@ device=%@ drawable=%.0fx%.0f contentsScale=%.2f",
                          enabled ? 1 : 0, NSStringFromClass(type(of: layer)),
                          layer.device?.name ?? "(nil)",
                          layer.drawableSize.width, layer.drawableSize.height,
                          layer.contentsScale)
                }
            } else if !perfHUDLogged {
                perfHUDLogged = true
                NSLog("[Surface] performance HUD enabled=%d but layer is %@, not CAMetalLayer",
                      enabled ? 1 : 0, NSStringFromClass(type(of: surfaceView.layer)))
            }
        }
    }

    @objc func updatePreferenceChanges() {
        // Update UITextField auto correction
        if getPrefBool("debug.debug_auto_correction") {
            inputTextField?.autocorrectionType = .default
        } else {
            inputTextField?.autocorrectionType = .no
        }

        let gyroEnabled = getPrefBool("control.gyroscope_enable")
        let gyroInvertX = getPrefBool("control.gyroscope_invert_x_axis")
        let gyroSensitivity = Int32(getPrefInt("control.gyroscope_sensitivity"))
        GyroInput.updateSensitivity(gyroEnabled ? gyroSensitivity : 0, invertXAxis: gyroInvertX)

        mouseSpeed = CGFloat(getPrefFloat("control.mouse_speed")) / 100.0

        virtualMouseEnabled = getPrefBool("control.virtmouse_enable")
        mousePointerView?.isHidden = directTouch || isGrabbing != 0 || !virtualMouseEnabled

        // Update virtual mouse appearance (shape, color, custom image, scale)
        virtualMouseFrame.size = VirtualMouseCursor.currentCursorSize()
        mousePointerView?.bounds = CGRect(origin: .zero, size: virtualMouseFrame.size)
        positionVirtualMouse()
        if let mousePointerView = mousePointerView {
            VirtualMouseCursor.applyCurrentCursor(to: mousePointerView)
        }

        shouldHideControlsFromRecording = getPrefFloat("control.recording_hide") != 0
        ctrlView?.hideViewFromCapture(shouldHideControlsFromRecording)
        ctrlView?.frame = getSafeArea(view.frame)

        if directTouch {
            if !getPrefBool("control.touch_shortcuts") { releaseControlButtons() }
            ctrlView?.alpha = getPrefBool("control.touch_shortcuts") ? 1 : 0
        }

        // Update gestures state
        slideableHotbar = getPrefBool("control.slideable_hotbar")
        enableMouseGestures = getPrefBool("control.gesture_mouse")
        enableHotbarGestures = getPrefBool("control.gesture_hotbar")
        shouldTriggerHaptic = !getPrefBool("control.disable_haptics")

        scrollPanGesture?.isEnabled = !directTouch && enableMouseGestures
        doubleTapGesture?.isEnabled = !directTouch && enableHotbarGestures
        longPressGesture?.minimumPressDuration = TimeInterval(getPrefFloat("control.press_duration")) / 1000.0

        // Update audio settings
        updateAudioSettings()
        // Update resolution
        updateSavedResolution()
        // Update performance HUD visibility
        perfHUDLogged = false
        applyPerformanceHUD()
        // Update pointer lock state
        if #available(iOS 14.0, *) {
            setNeedsUpdateOfPrefersPointerLocked()
        }
    }

    @objc func updateSavedResolution() {
        // After a landscape launch, a portrait bounds pass is rotation
        // animation noise: reseeding from it rewrites the drawableSize
        // and the SDL screen size to portrait (build #85 squashed GUI).
        let bounds = view.bounds.size
        if minecraftLaunched && bounds.width > 0 &&
            bounds.width < bounds.height &&
            !isMacCatalystApp && UIDevice.current.userInterfaceIdiom != .tv {
            NSLog("[Surface] ignoring portrait resolution update %.0fx%.0f after landscape launch",
                  bounds.width, bounds.height)
            return
        }
        gameDisplayEnvironmentChanged(nil)
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            screenScale = scene.screen.scale
            if scene.session.role != .windowApplication {
                break
            }
        }

        if surfaceView?.superview != nil {
            // Never trust the superview's frame: it can still be the portrait
            // frame from viewDidLoad after the bounds have rotated.
            layoutGameSurfaceViews()
            if AMUsesVulkanSurfaceGeometry() {
                // Full-size surface, slid up while the keyboard is up; the
                // Vulkan drawable is a subview and moves with its host.
                var hostBounds = surfaceView!.superview!.bounds
                hostBounds.origin.y = -keyboardInsetHeight
                surfaceView!.frame = hostBounds
            }
        }

        resolutionScale = getPrefFloat("video.resolution") / 100.0
        if getPrefBool("video.dynamic_resolution") {
            // manual slider is the ceiling; dynamic scale only goes below it
            resolutionScale *= dynRes.scale > 0 ? dynRes.scale : 1.0
        }
        if AMUsesVulkanSurfaceGeometry() {
            // Keep the touch bridge in window points. Only VulkanSurface writes
            // the Metal layer while the SDL MoltenVK path is active.
            screenScale = surfaceView?.window?.screen.scale ?? UIScreen.main.scale
            physicalWidth = Int32(round((surfaceView?.bounds.size.width ?? 0) * screenScale))
            physicalHeight = Int32(round((surfaceView?.bounds.size.height ?? 0) * screenScale))
            AMUpdateVulkanSurfaceGeometry(surfaceView)
            applyPerformanceHUD()
            return
        }
        // ANGLE sizes its drawable from bounds * contentsScale and ignores drawableSize, MoltenVK compares the two
        let renderer = ame_renderer_from_name(getenv("AME_RENDERER"))
        let vulkanNative = ame_renderer_is_vulkan_native(renderer) || AMVulkanNativeActive()
        let scaledByLayer = ame_renderer_uses_angle(renderer) || vulkanNative
        surfaceView?.layer.contentsScale = scaledByLayer ? screenScale * CGFloat(resolutionScale) : screenScale

        physicalWidth = Int32(roundf(Float((surfaceView?.frame.size.width ?? 0) * screenScale)))
        physicalHeight = Int32(roundf(Float((surfaceView?.frame.size.height ?? 0) * screenScale)))

        // Minecraft's internal render resolution.
        windowWidth = Int32(roundf(Float(physicalWidth) * resolutionScale))
        windowHeight = Int32(roundf(Float(physicalHeight) * resolutionScale))

        // Resolution should not be odd.
        if (windowWidth % 2) != 0 {
            windowWidth -= 1
        }
        if (windowHeight % 2) != 0 {
            windowHeight -= 1
        }

        if vulkanNative {
            // must match what MoltenVK derives from the layer, see ame_vk_drawable_extent
            var w: UInt32 = 0
            var h: UInt32 = 0
            ame_vk_drawable_extent(Double(surfaceView?.bounds.size.width ?? 0), Double(surfaceView?.bounds.size.height ?? 0),
                                   Double(surfaceView?.layer.contentsScale ?? 0), &w, &h)
            windowWidth = Int32(w)
            windowHeight = Int32(h)
        }

        // the Vulkan driver owns drawableSize for Kosmic Krisp, only MoltenVK and ANGLE get it from here
        if let metalLayer = surfaceView?.layer as? CAMetalLayer, !ame_vulkan_driver_sizes_layer(renderer) {
            metalLayer.drawableSize =
                CGSize(width: CGFloat(max(windowWidth, 1)), height: CGFloat(max(windowHeight, 1)))
        }

        AmethystSDL3ApplyResolutionScale()
        applyPerformanceHUD()

        // Tell Minecraft/MobileGL about the internal render resolution.
        CallbackBridge_nativeSendScreenSize(windowWidth, windowHeight)
    }

    func updateControlHiddenState(_ hide: Bool) {
        let playing = directTouch ? !directGUI : isGrabbing != 0
        for case let button as ControlButton in ctrlView?.subviews ?? [] {
            if !button.canBeHidden { continue }
            let hidden = hide || !(
                (playing && ((button.properties.object(forKey: "displayInGame") as? NSNumber)?.boolValue ?? false)) ||
                (!playing && ((button.properties.object(forKey: "displayInMenu") as? NSNumber)?.boolValue ?? false)))
            if !hidden && !(button is ControlSubButton) {
                button.isHidden = hidden
                if let drawer = button as? ControlDrawer {
                    drawer.restoreButtonVisibility()
                }
            } else if hidden {
                button.isHidden = hidden
            }
        }
    }

    @objc func updateGrabState() {
        // Update cursor position
        if isGrabbing == UInt8(JNI_TRUE) {
            let pos = cursorPos(forSurfacePoint: lastVirtualMousePoint)
            CallbackBridge_nativeSendCursorPos(Int8(ACTION_DOWN), pos.x, pos.y)
            virtualMouseFrame.origin.x = view.frame.size.width / 2
            virtualMouseFrame.origin.y = view.frame.size.height / 2
            positionVirtualMouse()
        }
        scrollPanGesture?.isEnabled = !directTouch && isGrabbing == 0
        mousePointerView?.isHidden = directTouch || isGrabbing != 0 || !virtualMouseEnabled
        if #available(iOS 14.0, *) {
            setNeedsUpdateOfPrefersPointerLocked()
        }

        // Update buttons visibility
        updateControlHiddenState(directTouch && toggleHidden)
    }

    func launchMinecraft() {
        if minecraftLaunched { return }
        minecraftLaunched = true
        var drawable = CGSize.zero
        if let metalLayer = surfaceView?.layer as? CAMetalLayer {
            drawable = metalLayer.drawableSize
        }
        NSLog("[Surface] launching Minecraft with window %dx%d bounds %.0fx%.0f surface %.0fx%.0f drawable %.0fx%.0f",
              windowWidth, windowHeight,
              view.bounds.size.width, view.bounds.size.height,
              surfaceView?.frame.size.width ?? 0, surfaceView?.frame.size.height ?? 0,
              drawable.width, drawable.height)
        DispatchQueue.global(qos: .default).async {
            var minVersion = (((self.metadata?["javaVersion"] as? NSDictionary)?["majorVersion"] as? NSNumber)?.int32Value) ?? 0
            if minVersion == 0 {
                minVersion = (((self.metadata?["javaVersion"] as? NSDictionary)?["version"] as? NSNumber)?.int32Value) ?? 0
            }
            PLProfiles.beginPlaytimeSessionForSelectedProfile()
            _ = launchJVM(
                BaseAuthenticator.current.authData["username"] as? String,
                self.metadata,
                windowWidth, windowHeight,
                minVersion
            )
            PLProfiles.endPlaytimeSession()
        }
    }

    @objc func usesTouchShortcuts() -> Bool {
        return directTouch
    }

    @objc func currentControlFile() -> String? {
        if !directTouch { return PLProfiles.resolveKey(forCurrentProfile: "defaultTouchCtrl") }
        let name = getPrefObject("control.touch_layout") as? String
        let folder = (String(cString: getenv("AME_HOME")) as NSString).appendingPathComponent("controlmap")
        if (name?.isEmpty ?? true) || !FileManager.default.fileExists(atPath: (folder as NSString).appendingPathComponent(name!)) {
            return "TouchController.json"
        }
        return name
    }

    @objc func releaseControlButtons() {
        for button in heldControls {
            executebtn(button, withAction: AMShortcutCancel)
            if button.isToggleOn {
                button.isToggleOn = false
                button.backgroundColor = button.savedBackgroundColor
            }
        }
        swipingButton = nil
    }

    func loadCustomControls() {
        releaseControlButtons()
        ctrlView?.alpha = (!directTouch || getPrefBool("control.touch_shortcuts")) ? 1 : 0
        edgeGesture?.isEnabled = true
        swipeableButtons.removeAll()
        ctrlView?.loadControlFile(currentControlFile() ?? "")

        var menuButton: ControlButton?
        for case let button as ControlButton in ctrlView?.subviews ?? [] {
            // Only an actual button hit consumes the touch. Blank space passes through ControlLayout.
            if directTouch { button.properties.setObject(false, forKey: "passThruEnabled" as NSString) }
            let isSwipeable = (button.properties.object(forKey: "isSwipeable") as? NSNumber)?.boolValue ?? false

            button.canBeHidden = true
            var isMenuButton = false
            _ = isMenuButton
            for i in 0..<4 {
                let keycodeInt = ((button.properties.object(forKey: "keycodes") as? [NSNumber])?[i].int32Value) ?? 0
                button.canBeHidden = button.canBeHidden && keycodeInt != SPECIALBTN_TOGGLECTRL && keycodeInt != SPECIALBTN_VIRTUALMOUSE
                if keycodeInt == SPECIALBTN_MENU {
                    menuButton = button
                }
            }

            button.addTarget(self, action: #selector(executebtn_down(_:)), for: .touchDown)
            button.addTarget(self, action: #selector(executebtn_up_inside(_:)), for: .touchUpInside)
            button.addTarget(self, action: #selector(executebtn_up_outside(_:)), for: .touchUpOutside)
            if directTouch && !isSwipeable {
                button.addTarget(self, action: #selector(cancelShortcut(_:)), for: .touchCancel)
            }

            if isSwipeable {
                let panRecognizerButton = UIPanGestureRecognizer(target: self, action: #selector(executebtn_swipe(_:)))
                panRecognizerButton.delegate = self
                button.addGestureRecognizer(panRecognizerButton)
                swipeableButtons.append(button)
            }
        }

        updateControlHiddenState(toggleHidden)

        if let menuButton = menuButton {
            var items: [UIAction] = []
            for i in 0..<(menuArray?.count ?? 0) {
                let index = i
                let item = UIAction(title: localize(menuArray![i], nil), image: nil, identifier: nil,
                    handler: { _ in self.didSelectMenuItem(Int32(index)) })
                items.append(item)
            }
            menuButton.menu = UIMenu(title: "", image: nil, identifier: nil,
                options: .displayInline, children: items)
            menuButton.showsMenuAsPrimaryAction = true
            edgeGesture?.isEnabled = directTouch
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        cancelDirectTouches()
        coordinator.animate(alongsideTransition: { _ in
            self.rootView?.bounds = CGRect(x: 0, y: 0, width: size.width + 30.0, height: size.height)

            var frame = self.view.frame
            frame.size = size
            self.touchView?.frame = frame
            self.viewWillTransitionToSize_Navigation(frame)

            // Update custom controls button position
            self.ctrlView?.frame = getSafeArea(self.view.frame)
            for subview in self.ctrlView?.subviews ?? [] {
                (subview as? ControlButton)?.update()
            }

            // Update game resolution
            self.updateSavedResolution()
            GyroInput.updateOrientation()
        }, completion: { _ in
            virtualMouseFrame = CGRect(x: (self.mousePointerView?.center.x ?? 0) - (self.mousePointerView?.bounds.size.width ?? 0) / 2, y: (self.mousePointerView?.center.y ?? 0) - (self.mousePointerView?.bounds.size.height ?? 0) / 2, width: self.mousePointerView?.bounds.size.width ?? 0, height: self.mousePointerView?.bounds.size.height ?? 0)
            // Rotation finished: the bounds are final now. Always re-seed
            // the surface frame, drawableSize and SDL screen size from
            // them, even if the game already launched -- a layout pass
            // mid-animation can leave portrait geometry behind (build #85:
            // landscape launch, portrait 1320x2868 drawable, squashed GUI
            // and controls), and this is the last word on geometry.
            if size.width >= size.height {
                self.layoutGameSurfaceViews()
                self.updateSavedResolution()
                if !self.minecraftLaunched {
                    self.launchMinecraft()
                }
            }
        })
        super.viewWillTransition(to: size, with: coordinator)
    }

    // MARK: - Input: send touch utilities

    func isTouchInactive(_ touch: UITouch?) -> Bool {
        return touch == nil || touch!.phase == .ended || touch!.phase == .cancelled
    }

    // The cursor layer translates centered shapes by half their size. Setting
    // the view's frame with that transform active would move the hotspot.
    func positionVirtualMouse() {
        // virtualMouseFrame is in game coordinates; the surface (and so the
        // picture) slides up by keyboardInsetHeight while typing.
        mousePointerView?.center = CGPoint(x: virtualMouseFrame.midX,
                                           y: virtualMouseFrame.midY - keyboardInsetHeight)
    }

    // Touch points arrive in rootView (screen) coordinates; the game picture
    // is slid up by keyboardInsetHeight while the keyboard is up, so shift
    // back into game coordinates before sending or hit-testing the hotbar.
    func gamePoint(fromRootPoint point: CGPoint) -> CGPoint {
        var point = point
        point.y += keyboardInsetHeight
        return point
    }

    // Absolute cursor positions go out as a fraction of the surface times the
    // game window size, never as points * screenScale * resolutionScale.
    // The bridge divides by windowWidth/windowHeight to recover the fraction,
    // so the old form only landed right while windowWidth exactly matched
    // bounds * screenScale * resolutionScale. On the friend's iPad dynamic
    // resolution kept shrinking resolutionScale (log: 90% -> 50%) while the
    // reported window size lagged, so the game cursor drifted toward the
    // top-left of the visual cursor (Singleplayer highlighted, arrow at the
    // bottom right). A fraction cannot drift that way.
    func cursorPos(forSurfacePoint point: CGPoint) -> CGPoint {
        let size = surfaceView?.bounds.size ?? .zero
        if size.width > 0 && size.height > 0 && windowWidth > 0 && windowHeight > 0 {
            return CGPoint(x: clamp(point.x / size.width, 0, 1) * CGFloat(windowWidth),
                           y: clamp(point.y / size.height, 0, 1) * CGFloat(windowHeight))
        }
        let scale = screenScale * CGFloat(resolutionScale > 0 ? resolutionScale : 1.0)
        return CGPoint(x: point.x * scale, y: point.y * scale)
    }

    // Hotbar hit-testing takes the same fraction-of-surface position as the
    // cursor (fraction * game window size), never points * screenScale. The
    // old form fed physical pixels into a bar sized with resolutionScale,
    // which on the friend's iPad (Vulkan window fixed at the profile
    // resolution while dynamic resolution shrank resolutionScale 90% -> 50%)
    // made the bar wider than the one on screen, so tapping the sword
    // selected a different slot. A fraction cannot drift that way.
    func hotbarSlot(forSurfacePoint point: CGPoint) -> Int32 {
        if !enableHotbarGestures { return -1 }
        let pos = cursorPos(forSurfacePoint: point)
        return callback_SurfaceViewController_touchHotbar(pos.x, pos.y)
    }

    @objc func sendTouchPoint(_ location: CGPoint, withEvent event: Int32) {
        var event = event
        let screenScale = self.screenScale
        if isGrabbing == 0 {
            if virtualMouseEnabled {
                if event == ACTION_MOVE {
                    virtualMouseFrame.origin.x += (location.x - lastVirtualMousePoint.x) * mouseSpeed
                    virtualMouseFrame.origin.y += (location.y - lastVirtualMousePoint.y) * mouseSpeed
                } else if event == ACTION_MOVE_MOTION {
                    event = ACTION_MOVE
                    virtualMouseFrame.origin.x += location.x * mouseSpeed
                    virtualMouseFrame.origin.y += location.y * mouseSpeed
                }
                virtualMouseFrame.origin.x = clamp(virtualMouseFrame.origin.x, 0, surfaceView?.frame.size.width ?? 0)
                virtualMouseFrame.origin.y = clamp(virtualMouseFrame.origin.y, 0, surfaceView?.frame.size.height ?? 0)
                lastVirtualMousePoint = location
                positionVirtualMouse()
                let pos = cursorPos(forSurfacePoint: virtualMouseFrame.origin)
                CallbackBridge_nativeSendCursorPos(Int8(event), pos.x, pos.y)
                return
            }
            lastVirtualMousePoint = location
            let pos = cursorPos(forSurfacePoint: location)
            CallbackBridge_nativeSendCursorPos(Int8(event), pos.x, pos.y)
            return
        }
        CallbackBridge_nativeSendCursorPos(Int8(event), location.x * screenScale, location.y * screenScale)
    }

    // MARK: - Input: on-surface functions

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return true
    }

    @objc func keyboardGesture(_ gestureRecognizer: UIGestureRecognizer?) {
        if gestureRecognizer == nil || gestureRecognizer!.state == .began {
            if inputTextField?.isFirstResponder ?? false {
                inputTextField?.resignFirstResponder()
                inputTextField?.alpha = 1.0
            } else {
                inputTextField?.becomeFirstResponder()
                // Insert an undeletable space
                inputTextField?.text = " "
            }
        }
    }

    func sendTouchEvent(_ touchEvent: UITouch, withUIEvent uievent: UIEvent?, withEvent event: Int32) {
        var event = event
        var locationInView = gamePoint(fromRootPoint: touchEvent.location(in: rootView))

        //if touchEvent.view == surfaceView {
            switch event {
            case ACTION_DOWN:
                clickRange = CGRect(x: locationInView.x - 2, y: locationInView.y - 2, width: 5, height: 5)
                shouldTriggerClick = true
            case ACTION_MOVE:
                if shouldTriggerClick && !clickRange.contains(locationInView) {
                    shouldTriggerClick = false
                }
            default:
                break
            }

            if touchEvent == hotbarTouch && slideableHotbar && !isTouchInactive(hotbarTouch) {
                let slot = hotbarSlot(forSurfacePoint: locationInView)
                if slot != -1 && currentHotbarSlot != slot && (event == ACTION_DOWN || currentHotbarSlot != -1) {
                    currentHotbarSlot = slot
                    CallbackBridge_nativeSendKey(slot, 0, 1, 0)
                    CallbackBridge_nativeSendKey(slot, 0, 0, 0)
                    return
                } /* else if (event == ACTION_MOVE || event == ACTION_UP) && slot == -1 && currentHotbarSlot != -1 {
                    return
                } */

                if event == ACTION_DOWN && slot == -1 {
                    currentHotbarSlot = -1
                }
                /*
                if currentHotbarSlot != -1 {
                    return
                }
                */
                return
            }

            if touchEvent == primaryTouch {
                if isTouchInactive(primaryTouch) { return } // FIXME: should be? ACTION_UP will never be sent
                if event == ACTION_MOVE && isGrabbing != 0 {
                    event = ACTION_MOVE_MOTION
                    let prevLocationInView = gamePoint(fromRootPoint: touchEvent.previousLocation(in: rootView))
                    locationInView.x -= prevLocationInView.x
                    locationInView.y -= prevLocationInView.y
                }
                sendTouchPoint(locationInView, withEvent: event)
            }
        //}
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false

        for press in presses {
            if press.key != nil && KeyboardInput.sendKeyEvent(press.key!, down: true, textFieldActive: inputTextField?.isFirstResponder ?? false) {
                handled = true
            }
        }

        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false

        for press in presses {
            if press.key != nil && KeyboardInput.sendKeyEvent(press.key!, down: false, textFieldActive: inputTextField?.isFirstResponder ?? false) {
                handled = true
            }
        }

        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // a cancelled press never gets a pressesEnded, release the key or it stays down
        var handled = false

        for press in presses {
            if press.key != nil && KeyboardInput.sendKeyEvent(press.key!, down: false, textFieldActive: inputTextField?.isFirstResponder ?? false) {
                handled = true
            }
        }

        if !handled {
            super.pressesCancelled(presses, with: event)
        }
    }

    override var prefersPointerLocked: Bool {
        return isGrabbing != 0 && GCMouse.mice().count > 0
    }

    func registerMouseCallbacks(_ mouse: GCMouse) {
        NSLog("Input: Got mouse %@", mouse)
        mouse.mouseInput?.mouseMovedHandler = { [weak self] _, deltaX, deltaY in
            guard let self = self else { return }
            if isGrabbing == 0 || !(self.view.window?.windowScene?.pointerLockState?.isLocked ?? false) {
                return
            }
            self.sendTouchPoint(CGPoint(x: CGFloat(deltaX), y: CGFloat(-deltaY)), withEvent: ACTION_MOVE_MOTION)
        }

        mouse.mouseInput?.leftButton.pressedChangedHandler = { _, _, pressed in
            CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_LEFT, pressed ? 1 : 0, 0)
        }
        mouse.mouseInput?.middleButton?.pressedChangedHandler = { _, _, pressed in
            CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_MIDDLE, pressed ? 1 : 0, 0)
        }
        mouse.mouseInput?.rightButton?.pressedChangedHandler = { _, _, pressed in
            CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_RIGHT, pressed ? 1 : 0, 0)
        }
        // GLFW can handle up to 8 mouse buttons, the first 3 buttons are reserved for left,middle,right
        for i in 0..<min(mouse.mouseInput?.auxiliaryButtons?.count ?? 0, 5) {
            let index = Int32(i)
            mouse.mouseInput?.auxiliaryButtons![i].pressedChangedHandler = { _, _, pressed in
                CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_4 + index, pressed ? 1 : 0, 0)
            }
        }

        // Physical wheel: send each axis on its own. The old MC-121772
        // workaround sent (value, value) / (-value, -value), so a vertical
        // notch arrived as both x and y; SDL-era Minecraft (26.2+) counts
        // both and the hotbar skipped a slot. GCMouse values are also
        // fractional and speed-scaled: a small scroll rounded to nothing
        // downstream and a normal one could round to two slots. Accumulate
        // the raw delta and emit whole notches only, carrying the remainder
        // so small scrolls still add up. yAxis is positive scrolling up,
        // which is a positive GLFW/SDL yoffset (previous hotbar slot), so
        // no sign flip: iOS was reporting it reversed through the old code.
        mouse.mouseInput?.scroll.xAxis.valueChangedHandler = { _, value in
            pendingMouseScrollX += value
            while pendingMouseScrollX >= 0.5 {
                CallbackBridge_nativeSendScroll(1, 0)
                pendingMouseScrollX -= 1
            }
            while pendingMouseScrollX <= -0.5 {
                CallbackBridge_nativeSendScroll(-1, 0)
                pendingMouseScrollX += 1
            }
            NSLog("[Input] mouse scroll x raw=%.3f pending=%.3f", Double(value), Double(pendingMouseScrollX))
        }
        mouse.mouseInput?.scroll.yAxis.valueChangedHandler = { _, value in
            pendingMouseScrollY += value
            while pendingMouseScrollY >= 0.5 {
                CallbackBridge_nativeSendScroll(0, 1)
                pendingMouseScrollY -= 1
            }
            while pendingMouseScrollY <= -0.5 {
                CallbackBridge_nativeSendScroll(0, -1)
                pendingMouseScrollY += 1
            }
            NSLog("[Input] mouse scroll y raw=%.3f pending=%.3f", Double(value), Double(pendingMouseScrollY))
        }

        if getPrefBool("control.hardware_hide") {
            ctrlView?.isHidden = true
        }
    }

    @objc func surfaceOnClick(_ sender: UITapGestureRecognizer) {
        if sender.state == .began || sender.state == .ended {
            if shouldTriggerHaptic {
                lightHaptic?.impactOccurred()
            }
        }

        if !shouldTriggerClick { return }

        if sender.state == .recognized {
            if currentHotbarSlot == -1 {
                if !enableMouseGestures { return }
                CallbackBridge_nativeSendMouseButton(isGrabbing == UInt8(JNI_TRUE) ?
                    GLFW_MOUSE_BUTTON_RIGHT : GLFW_MOUSE_BUTTON_LEFT, 1, 0)
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(33)) {
                    CallbackBridge_nativeSendMouseButton(isGrabbing == UInt8(JNI_TRUE) ?
                        GLFW_MOUSE_BUTTON_RIGHT : GLFW_MOUSE_BUTTON_LEFT, 0, 0)
                }
            } else {
                CallbackBridge_nativeSendKey(currentHotbarSlot, 0, 1, 0)
                CallbackBridge_nativeSendKey(currentHotbarSlot, 0, 0, 0)
            }
        }
    }

    @objc func surfaceOnDoubleClick(_ sender: UITapGestureRecognizer) {
        if sender.state == .began || sender.state == .ended {
            if shouldTriggerHaptic {
                lightHaptic?.impactOccurred()
            }
        }

        if sender.state == .recognized && isGrabbing != 0 {
            let point = gamePoint(fromRootPoint: sender.location(in: rootView))
            let hotbarSlot = hotbarSlot(forSurfacePoint: point)
            if hotbarSlot != -1 && currentHotbarSlot == hotbarSlot {
                CallbackBridge_nativeSendKey(GLFW_KEY_F, 0, 1, 0)
                CallbackBridge_nativeSendKey(GLFW_KEY_F, 0, 0, 0)
            }
        }
    }

    // UIKit already applied pointer acceleration. Keep these absolute positions
    // separate from finger deltas, mouseSpeed and the controller's relative motion.
    func syncSystemPointer(_ point: CGPoint, event: Int32) {
        if isGrabbing != 0 { return }
        guard let touchView = touchView, let surfaceView = surfaceView else { return }
        let bounds = touchView.bounds
        let size = surfaceView.bounds.size
        if bounds.isEmpty || size.width <= 0 || size.height <= 0 ||
            !point.x.isFinite || !point.y.isFinite { return }

        // The touch view stays on the device even when the game is on AirPlay.
        let x = clamp((point.x - bounds.origin.x) / bounds.size.width, 0, 1)
        // The picture is slid up by keyboardInsetHeight while typing.
        let y = clamp((point.y + keyboardInsetHeight - bounds.origin.y) / bounds.size.height, 0, 1)
        virtualMouseFrame.origin = CGPoint(x: x * size.width, y: y * size.height)
        positionVirtualMouse()

        // Match the units used by CallbackBridge_nativeSendCursorPos. Vulkan
        // normalizes by its logical size and input scale, other paths by window size.
        var geometry = RenderSurfaceGeometry(logicalWidth: 0, logicalHeight: 0,
                                             screenScale: 0, screenNativeScale: 0,
                                             resolutionScale: 0, layerScale: 0,
                                             pixelWidth: 0, pixelHeight: 0,
                                             surfaceGeneration: 0)
        if AmethystSDL3InputActive() && AMReadVulkanGeometry(&geometry) {
            let scale = geometry.screenScale * geometry.resolutionScale
            CallbackBridge_nativeSendCursorPos(Int8(event), CGFloat(x) * CGFloat(geometry.logicalWidth * scale),
                                               CGFloat(y) * CGFloat(geometry.logicalHeight * scale))
        } else if windowWidth > 0 && windowHeight > 0 {
            CallbackBridge_nativeSendCursorPos(Int8(event), x * CGFloat(windowWidth), y * CGFloat(windowHeight))
        }
    }

    @objc func surfaceOnHover(_ sender: UIGestureRecognizer) {
        // A hover can end when a drag begins. Its final location may be invalid.
        if sender.state == .began || sender.state == .changed {
            syncSystemPointer(sender.location(in: touchView),
                              event: sender.state == .began ? ACTION_DOWN : ACTION_MOVE)
        }
    }

    @objc func surfaceOnLongpress(_ sender: UILongPressGestureRecognizer) {
        if sender.state == .began || sender.state == .ended {
            if shouldTriggerHaptic {
                mediumHaptic?.impactOccurred()
            }
        }

        if !slideableHotbar {
            let location = gamePoint(fromRootPoint: sender.location(in: rootView))
            currentHotbarSlot = hotbarSlot(forSurfacePoint: location)
        }
        if sender.state == .began {
            shouldTriggerClick = false
            if currentHotbarSlot == -1 {

                if enableMouseGestures {
                    CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_LEFT, 1, 0)
                }
            } else {
                CallbackBridge_nativeSendKey(GLFW_KEY_Q, 0, 1, 0)
            }
        } else if sender.state == .changed {
            // Nothing to do here, already handled in touchesMoved
        } else if sender.state == .cancelled
            || sender.state == .failed
                || sender.state == .ended
        {
            if currentHotbarSlot == -1 {
                if enableMouseGestures {
                    CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_LEFT, 0, 0)
                }
            } else {
                CallbackBridge_nativeSendKey(GLFW_KEY_Q, 0, 0, 0)
            }
        }
    }

    @objc func surfaceOnTouchesScroll(_ sender: UIPanGestureRecognizer) {
        if sender.state == .began || sender.state == .ended {
            if shouldTriggerHaptic {
                lightHaptic?.impactOccurred()
            }
        }

        if isGrabbing != 0 { return }
        if sender.state == .began ||
            sender.state == .changed ||
            sender.state == .ended {
            let velocity = sender.velocity(in: rootView)
            if velocity.x != 0.0 || velocity.y != 0.0 {
                CallbackBridge_nativeSendScroll(velocity.x / view.frame.size.width, velocity.y / view.frame.size.height)
            }
        }
    }

    // MARK: - Input view stuff

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        CallbackBridge_nativeSendKey(GLFW_KEY_ENTER, 0, 1, 0)
        CallbackBridge_nativeSendKey(GLFW_KEY_ENTER, 0, 0, 0)
        textField.text = " "
        return true
    }

    // MARK: - On-screen button functions

    func executebtn(_ sender: ControlButton?, withAction action: Int32) {
        guard let sender = sender else { return }
        let held: Int32 = action == ACTION_DOWN ? 1 : 0
        if held != 0 { heldControls.insert(sender) }
        else {
            if directTouch && !heldControls.contains(sender) { return }
            heldControls.remove(sender)
        }
        // Release the chord in reverse order so the debug modifier is released last.
        for slot in 0..<4 {
            let i = directTouch && held == 0 ? 3 - slot : slot
            let keycode = ((sender.properties.object(forKey: "keycodes") as? [NSNumber])?[i].int32Value) ?? 0
            // Interrupted shortcuts should release physical keys, never trigger an up-only action.
            if action == AMShortcutCancel && keycode < 0 && keycode != SPECIALBTN_MOUSEPRI &&
                keycode != SPECIALBTN_MOUSESEC && keycode != SPECIALBTN_MOUSEMID { continue }
            if keycode < 0 {
                switch keycode {
                case SPECIALBTN_KEYBOARD:
                    if held == 0 {
                        if inputTextField?.isFirstResponder ?? false {
                            inputTextField?.resignFirstResponder()
                            inputTextField?.alpha = 1.0
                        } else {
                            inputTextField?.becomeFirstResponder()
                            // Insert an undeletable space
                            inputTextField?.text = " "
                        }
                    }
                case SPECIALBTN_MOUSEPRI:
                    CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_LEFT, held, 0)
                case SPECIALBTN_MOUSESEC:
                    CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_RIGHT, held, 0)
                case SPECIALBTN_MOUSEMID:
                    CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_MIDDLE, held, 0)
                case SPECIALBTN_TOGGLECTRL:
                    executebtn_special_togglebtn(held)
                case SPECIALBTN_SCROLLDOWN:
                    if held == 0 {
                        CallbackBridge_nativeSendScroll(0.0, 1.0)
                    }
                case SPECIALBTN_SCROLLUP:
                    if held == 0 {
                        CallbackBridge_nativeSendScroll(0.0, -1.0)
                    }
                case SPECIALBTN_VIRTUALMOUSE:
                    if isGrabbing == 0 && held == 0 {
                        virtualMouseEnabled = !virtualMouseEnabled
                        mousePointerView?.isHidden = !virtualMouseEnabled
                        setPrefBool("control.virtmouse_enable", virtualMouseEnabled)
                        if #available(iOS 14.0, *) {
                            setNeedsUpdateOfPrefersPointerLocked()
                        }
                    }
                case SPECIALBTN_MENU:
                    if held == 0 {
                        actionOpenNavigationMenu()
                    }
                default:
                    NSLog("Warning: button %@ sent unknown special keycode: %d", sender.titleLabel?.text ?? "(null)", keycode)
                }
            } else if keycode > 0 {
                if held != 0 && (keycode == GLFW_KEY_T || keycode == GLFW_KEY_SLASH) {
                    armChatKeyboard()
                } else if held != 0 && (keycode == GLFW_KEY_E || keycode == GLFW_KEY_ESCAPE) {
                    disarmChatKeyboard()
                }
                // there's no key id 0, but we accidentally used -1 as a special key id, so we had to do that
                // if keycode == 0 { keycode = -1 }
                // at the moment, send unknown keycode does nothing, may even cause performance issue, so ignore it
                CallbackBridge_nativeSendKey(keycode, 0, held, 0)
            }
        }
    }

    @objc func cancelShortcut(_ sender: ControlButton) {
        if !sender.isToggleOn { executebtn(sender, withAction: AMShortcutCancel) }
    }

    @objc func executebtn_down(_ sender: ControlButton) {
        if shouldTriggerHaptic {
            lightHaptic?.impactOccurred()
        }

        if sender.savedBackgroundColor == nil {
            executebtn(sender, withAction: ACTION_DOWN)
        }
        if swipeableButtons.contains(sender) {
            swipingButton = sender
        }
    }

    @objc func executebtn_swipe(_ sender: UIPanGestureRecognizer) {
        if sender.state == .cancelled || sender.state == .ended {
            executebtn_up(swipingButton, isOutside: false)
            return
        }
        let location = sender.location(in: ctrlView)
        for button in swipeableButtons {
            if button.frame.contains(location) && swipingButton != button {
                executebtn_up(swipingButton, isOutside: false)
                swipingButton = button
                executebtn(swipingButton, withAction: ACTION_DOWN)
                break
            }
        }
    }

    func executebtn_up(_ sender: ControlButton?, isOutside: Bool) {
        guard let sender = sender else {
            // Original: messaging a nil sender fell through every branch
            // (savedBackgroundColor nil, isOutside check) and returned.
            return
        }
        if swipingButton == sender {
            executebtn(swipingButton, withAction: ACTION_UP)
            swipingButton = nil
        } else if sender.savedBackgroundColor == nil {
            executebtn(sender, withAction: ACTION_UP)
            return
        }

        if isOutside || sender.savedBackgroundColor == nil {
            return
        }

        sender.isToggleOn = !sender.isToggleOn
        if sender.isToggleOn {
            sender.backgroundColor = view.tintColor.withAlphaComponent(sender.savedBackgroundColor!.cgColor.alpha)
            executebtn(sender, withAction: ACTION_DOWN)
        } else {
            sender.backgroundColor = sender.savedBackgroundColor
            executebtn(sender, withAction: ACTION_UP)
        }

        if shouldTriggerHaptic {
            lightHaptic?.impactOccurred()
        }
    }

    @objc func executebtn_up_inside(_ sender: ControlButton) {
        executebtn_up(sender, isOutside: false)
    }

    @objc func executebtn_up_outside(_ sender: ControlButton) {
        executebtn_up(sender, isOutside: true)
    }

    func executebtn_special_togglebtn(_ held: Int32) {
        if held != 0 { return }
        toggleHidden = !toggleHidden
        updateControlHiddenState(toggleHidden)
    }

    // MARK: - Input: On-screen touch events

    func forwardContact(_ c: SurfaceTouchContact, action: Int32) {
        if directGUI {
            // The mod clears gameplay pointers in screens. Use one absolute SDL
            // pointer for menus and inventory drags, with no parallel finger event.
            if action == Int32(AMDown) && guiFinger == 0 { guiFinger = c.id }
            if guiFinger != c.id { return }
            AmethystSDL3ForwardInput(Int32(AM_SDL_INPUT_GUI_TOUCH), action, c.id, 0, 0, c.x, c.y)
            if action == Int32(AMUp) || action == Int32(AMCancel) { guiFinger = 0 }
        } else {
            AmethystSDL3ForwardInput(Int32(AM_SDL_INPUT_TOUCH), action, c.id, 0, 0, c.x, c.y)
        }
    }

    @objc func touchWillResignActive(_ note: Notification) {
        cancelDirectTouches()
        if directTouch { releaseControlButtons() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        cancelDirectTouches()
        if directTouch { releaseControlButtons() }
        super.viewDidDisappear(animated)
    }

    func cancelDirectTouches() {
        if !directTouch { return }
        for i in contacts.slots.indices {
            if contacts.slots[i].key == 0 { continue }
            forwardContact(contacts.slots[i], action: Int32(AMCancel))
            contacts.slots[i].key = 0
        }
    }

    @objc func sendTouchEscape() {
        if !directTouch || !directGUI || view.window == nil || UIApplication.shared.applicationState != .active { return }
        // End any inventory drag before the screen disappears.
        cancelDirectTouches()
        inputTextField?.resignFirstResponder()
        CallbackBridge_nativeSendKey(GLFW_KEY_ESCAPE, 0, 1, 0)
        CallbackBridge_nativeSendKey(GLFW_KEY_ESCAPE, 0, 0, 0)
    }

    @objc func toggleTouchKeyboard() {
        if directTouch && directGUI && view.window != nil && UIApplication.shared.applicationState == .active {
            keyboardGesture(nil)
        }
    }

    func showTouchEscape(_ visible: Bool) {
        if visible && touchEscapeButton == nil {
            // A sibling of touchView keeps the button out of the game's touch recognizers.
            let button = UIButton(type: .system)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.backgroundColor = UIColor(white: 0.08, alpha: 0.65)
            button.layer.cornerRadius = 14
            button.titleLabel!.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
            button.setTitle("Esc", for: .normal)
            button.setTitleColor(.white, for: .normal)
            button.addTarget(self, action: #selector(sendTouchEscape), for: .touchUpInside)
            rootView!.addSubview(button)
            let safe = touchView!.safeAreaLayoutGuide
            NSLayoutConstraint.activate([
                button.leftAnchor.constraint(equalTo: safe.leftAnchor, constant: 8),
                button.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
                button.widthAnchor.constraint(equalToConstant: 56),
                button.heightAnchor.constraint(equalToConstant: 44)
            ])
            touchEscapeButton = button

            let keyboard = UIButton(type: .system)
            keyboard.translatesAutoresizingMaskIntoConstraints = false
            keyboard.backgroundColor = button.backgroundColor
            keyboard.layer.cornerRadius = button.layer.cornerRadius
            keyboard.tintColor = .white
            keyboard.accessibilityLabel = localize("game.menu.touch_keyboard", nil)
            keyboard.setImage(UIImage(systemName: "keyboard"), for: .normal)
            keyboard.addTarget(self, action: #selector(toggleTouchKeyboard), for: .touchUpInside)
            rootView!.addSubview(keyboard)
            NSLayoutConstraint.activate([
                keyboard.leftAnchor.constraint(equalTo: button.rightAnchor, constant: 6),
                keyboard.topAnchor.constraint(equalTo: button.topAnchor),
                keyboard.widthAnchor.constraint(equalTo: button.widthAnchor),
                keyboard.heightAnchor.constraint(equalTo: button.heightAnchor)
            ])
            touchKeyboardButton = keyboard
        }
        touchEscapeButton?.isHidden = !visible
        touchKeyboardButton?.isHidden = !visible
    }

    func setDirectTouchEnabled(_ enabled: Bool, gui: Bool) {
        if directTouch && directGUI && (!enabled || !gui) {
            inputTextField?.resignFirstResponder()
        }
        if gui != directGUI {
            cancelDirectTouches()
            if directTouch { releaseControlButtons() }
            directGUI = gui
            if enabled == directTouch { updateControlHiddenState(toggleHidden) }
        }
        showTouchEscape(enabled && gui)
        if enabled == directTouch { return }
        if enabled {
            previousToggle = toggleHidden
            toggleHidden = false
            if let primaryTouch = primaryTouch { sendTouchEvent(primaryTouch, withUIEvent: nil, withEvent: ACTION_UP) }
            if let hotbarTouch = hotbarTouch { sendTouchEvent(hotbarTouch, withUIEvent: nil, withEvent: ACTION_UP) }
            primaryTouch = nil
            hotbarTouch = nil
        } else {
            cancelDirectTouches()
            toggleHidden = previousToggle
        }
        releaseControlButtons()
        directTouch = enabled
        if var items = menuArray {
            items[2] = enabled ? "game.menu.touch_shortcuts" : "game.menu.custom_controls"
            menuArray = items
            if enabled { menuArray = menuArray! + ["game.menu.touch_keyboard"] }
            else { menuArray = Array(menuArray![0..<(menuArray!.count - 1)]) }
        }
        menuView?.reloadData()
        loadCustomControls()
        mousePointerView?.isHidden = enabled || isGrabbing != 0 || !virtualMouseEnabled
        for g in [tapGesture, doubleTapGesture, longPressGesture,
                  longPressTwoGesture] as [UIGestureRecognizer?] {
            g?.isEnabled = !enabled
        }
        doubleTapGesture?.isEnabled = !enabled && enableHotbarGestures
        scrollPanGesture?.isEnabled = !enabled && isGrabbing == 0 && enableMouseGestures
    }

    func routeDirectTouch(_ touch: UITouch, action: Int32) -> Bool {
        if !directTouch || touch.type != .direct { return false }
        if view.window == nil || UIApplication.shared.applicationState != .active { return true }
        // Coordinates are relative to the rendered content, not the controls' safe-area inset.
        let view: UIView? = surfaceView?.window == touchView?.window ? surfaceView : touchView
        guard let view = view else { return true }
        let bounds = view.bounds
        let point = touch.location(in: view)
        if let c = contacts.update(key: UInt(bitPattern: Unmanaged.passUnretained(touch).toOpaque()),
                                   action: action,
                                   x: Double(point.x - bounds.origin.x), y: Double(point.y - bounds.origin.y),
                                   w: Double(bounds.size.width), h: Double(bounds.size.height)) {
            forwardContact(c, action: action)
        }
        return true
    }

    // Equals to Android ACTION_DOWN
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        for touch in touches {
            if routeDirectTouch(touch, action: Int32(AMDown)) { continue }
            if touch.type == .indirectPointer {
                // GCMouse delivers button events. Only synchronize the location here.
                syncSystemPointer(touch.location(in: touchView), event: ACTION_DOWN)
                continue
            }
            let locationInView = gamePoint(fromRootPoint: touch.location(in: rootView))
            currentHotbarSlot = hotbarSlot(forSurfacePoint: locationInView)
            if isTouchInactive(hotbarTouch) && currentHotbarSlot != -1 {
                hotbarTouch = touch
            }
            if isTouchInactive(primaryTouch) && currentHotbarSlot == -1 {
                primaryTouch = touch
            }
            sendTouchEvent(touch, withUIEvent: event, withEvent: ACTION_DOWN)
            break
        }
    }

    // Equals to Android ACTION_MOVE
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)

        for touch in touches {
            if routeDirectTouch(touch, action: Int32(AMMotion)) { continue }
            if touch.type == .indirectPointer {
                syncSystemPointer(touch.location(in: touchView), event: ACTION_MOVE)
                continue
            }
            if hotbarTouch != touch && isTouchInactive(primaryTouch) {
                // Replace the inactive touch with the current active touch
                primaryTouch = touch
                sendTouchEvent(touch, withUIEvent: event, withEvent: ACTION_DOWN)
            }
            sendTouchEvent(touch, withUIEvent: event, withEvent: ACTION_MOVE)
        }
    }

    // For ACTION_UP and ACTION_CANCEL
    func touchesEndedGlobal(_ touches: Set<UITouch>, withEvent event: UIEvent?) {
        for touch in touches {
            if routeDirectTouch(touch, action: touch.phase == .cancelled ? Int32(AMCancel) : Int32(AMUp)) { continue }
            if touch.type == .indirectPointer {
                if touch.phase == .ended {
                    syncSystemPointer(touch.location(in: touchView), event: ACTION_UP)
                }
                continue
            }
            sendTouchEvent(touch, withUIEvent: event, withEvent: ACTION_UP)
        }
    }

    // Equals to Android ACTION_UP
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        touchesEndedGlobal(touches, withEvent: event)
    }

    // Equals to Android ACTION_CANCEL
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        touchesEndedGlobal(touches, withEvent: event)
    }

    @objc class var isRunning: Bool {
        // UIWindow.mainWindow is UIWindow? (UIKit+hook.swift).
        return UIWindow.mainWindow?.rootViewController is SurfaceViewController
    }

    @objc class func surface() -> GameSurfaceView? {
        return pojavWindow
    }
}

// Equals to the file-scope `int touchesMovedCount;` in the original.
// Nothing else in the repo references it; plain Swift global.
var touchesMovedCount: Int32 = 0

// The original kept these as `static float` inside the scroll handler
// blocks, so they persist across mouse registrations.
private var pendingMouseScrollX: Float = 0
private var pendingMouseScrollY: Float = 0

// MARK: - JNI entry points (org.lwjgl.sdl.AmethystTouch)
// Activated only after the mod has installed its SDL event handler.

@_cdecl("Java_org_lwjgl_sdl_AmethystTouch_nativeEnable")
func Java_org_lwjgl_sdl_AmethystTouch_nativeEnable(_ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
                                                   _ cls: UnsafeMutableRawPointer?,
                                                   _ enabled: UInt8, _ gui: UInt8) {
    DispatchQueue.main.async {
        touchOwner?.setDirectTouchEnabled(enabled != 0, gui: gui != 0)
    }
}

@_cdecl("Java_org_lwjgl_sdl_AmethystTouch_nativeKeyboard")
func Java_org_lwjgl_sdl_AmethystTouch_nativeKeyboard(_ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
                                                     _ cls: UnsafeMutableRawPointer?,
                                                     _ visible: UInt8) {
    DispatchQueue.main.async {
        let owner = touchOwner
        if let owner = owner, (owner.inputTextField?.isFirstResponder ?? false) != (visible != 0) {
            owner.toggleTouchKeyboard()
        }
    }
}

@_cdecl("Java_org_lwjgl_sdl_AmethystTouch_nativeTextAreaChat")
func Java_org_lwjgl_sdl_AmethystTouch_nativeTextAreaChat(_ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
                                                         _ cls: UnsafeMutableRawPointer?,
                                                         _ known: UInt8, _ chat: UInt8) {
    DispatchQueue.main.async {
        touchOwner?.setTextAreaKnown(known != 0, isChat: chat != 0)
    }
}

// In-game copy/paste (chat Ctrl+C/Ctrl+V) goes through SDL's clipboard,
// which never reached UIPasteboard here. Bridge it directly so text copied
// in the game lands on the system pasteboard and paste reads it back.
@_cdecl("Java_org_lwjgl_sdl_AmethystTouch_nativeSetClipboard")
func Java_org_lwjgl_sdl_AmethystTouch_nativeSetClipboard(_ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
                                                         _ cls: UnsafeMutableRawPointer?,
                                                         _ text: UnsafeMutableRawPointer?) {
    var value: String? = nil
    if let text = text, let env = env, let table = env.pointee {
        if let utf8 = table.pointee.GetStringUTFChars?(env, text, nil) {
            value = String(cString: utf8)
            table.pointee.ReleaseStringUTFChars?(env, text, utf8)
        }
    }
    let apply = { UIPasteboard.general.string = value ?? "" }
    if Thread.isMainThread { apply() }
    else { DispatchQueue.main.sync(execute: apply) }
}

@_cdecl("Java_org_lwjgl_sdl_AmethystTouch_nativeGetClipboard")
func Java_org_lwjgl_sdl_AmethystTouch_nativeGetClipboard(_ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
                                                         _ cls: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    var value: String? = nil
    let read = { value = UIPasteboard.general.string }
    if Thread.isMainThread { read() }
    else { DispatchQueue.main.sync(execute: read) }
    guard let env = env, let table = env.pointee else { return nil }
    return (value ?? "").withCString { cString in
        table.pointee.NewStringUTF?(env, cString)
    }
}
