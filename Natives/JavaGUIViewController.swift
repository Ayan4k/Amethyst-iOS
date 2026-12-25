import UIKit
import QuartzCore

// Converted from JavaGUIViewController.h/.m (Objective-C) to Swift/UIKit,
// preserving layout, behaviour, ordering, strings and constants exactly.
// Assumes the bridging header exposes the existing core headers
// (customcontrols/ControlLayout.h, customcontrols/CustomControlsUtils.h,
// JavaLauncher.h, LauncherPreferences.h, PLLogOutputView.h,
// TrackedTextField.h, VirtualMouseCursor.h, external/UnzipKit,
// ios_uikit_bridge.h, utils.h, environ.h, jni.h).
//
// Macros do not reach Swift; the constants below are copied from
// utils.h / glfw_keycodes.h. The variadic JNI calls
// (CallStaticVoidMethod / CallStaticObjectMethod) cannot be called from
// Swift, so the equivalent ...A forms with a jvalue array are used.

private let SPECIALBTN_LOGOUTPUT: Int32 = -100

// utils.h
private let amACTION_DOWN: Int32 = 0
private let amACTION_UP: Int32 = 1
private let BUTTON1_DOWN_MASK: Int32 = 1 << 10 // left btn
private let BUTTON2_DOWN_MASK: Int32 = 1 << 11 // mid btn
private let BUTTON3_DOWN_MASK: Int32 = 1 << 12 // right btn
private let EVENT_TYPE_CHAR: Int32 = 1000
private let EVENT_TYPE_CURSOR_POS: Int32 = 1003
private let EVENT_TYPE_KEY: Int32 = 1005
private let EVENT_TYPE_MOUSE_BUTTON: Int32 = 1006
private let SPECIALBTN_KEYBOARD: Int32 = -1
private let SPECIALBTN_MOUSEPRI: Int32 = -3
private let SPECIALBTN_MOUSESEC: Int32 = -4
private let SPECIALBTN_VIRTUALMOUSE: Int32 = -5
private let SPECIALBTN_MOUSEMID: Int32 = -6

// glfw_keycodes.h
private let amGLFW_KEY_ENTER: Int32 = 257
private let amGLFW_KEY_BACKSPACE: Int32 = 259
private let amGLFW_KEY_DPAD_RIGHT: Int32 = 262
private let amGLFW_KEY_DPAD_LEFT: Int32 = 263

private var shouldHitEnterAfterWindowShown = false
private var surfaceView: SurfaceView?

private var class_CTCAndroidInput: jclass?
private var method_ReceiveInput: jmethodID?

@_cdecl("AWTInputBridge_nativeSendData")
func amAWTInputBridge_nativeSendData(_ type: Int32, _ i1: Int32, _ i2: Int32, _ i3: Int32, _ i4: Int32) {
    guard let env = runtimeJNIEnvPtr else {
        return
    }

    if method_ReceiveInput == nil {
        class_CTCAndroidInput = env.pointee!.pointee.FindClass!(env, "net/java/openjdk/cacio/ctc/CTCAndroidInput")
        if env.pointee!.pointee.ExceptionCheck!(env) == 1 /* JNI_TRUE */ {
            env.pointee!.pointee.ExceptionClear!(env)
            class_CTCAndroidInput = env.pointee!.pointee.FindClass!(env, "com/github/caciocavallosilano/cacio/ctc/CTCAndroidInput")
        }
        assert(class_CTCAndroidInput != nil)
        method_ReceiveInput = env.pointee!.pointee.GetStaticMethodID!(env, class_CTCAndroidInput, "receiveData", "(IIIII)V")
        assert(method_ReceiveInput != nil)
    }

    var args = [jvalue(), jvalue(), jvalue(), jvalue(), jvalue()]
    args[0].i = type
    args[1].i = i1
    args[2].i = i2
    args[3].i = i3
    args[4].i = i4
    env.pointee!.pointee.CallStaticVoidMethodA!(env, class_CTCAndroidInput, method_ReceiveInput, args)
}

@_cdecl("AWTInputBridge_sendChar")
func amAWTInputBridge_sendChar(_ keychar: UInt16) {
    amAWTInputBridge_nativeSendData(EVENT_TYPE_CHAR, Int32(keychar), 0, 0, 0)
}

@_cdecl("AWTInputBridge_sendKey")
func amAWTInputBridge_sendKey(_ keycode: Int32) {
    // iOS -> AWT keycode mapping is not implemented in the original either.
    amAWTInputBridge_nativeSendData(EVENT_TYPE_KEY, Int32(UInt8(ascii: " ")), keycode, 1, 0)
    amAWTInputBridge_nativeSendData(EVENT_TYPE_KEY, Int32(UInt8(ascii: " ")), keycode, 0, 0)
}

@objc(SurfaceView)
class SurfaceView: UIView {

    private var surfaceJNIEnv: UnsafeMutablePointer<JNIEnv?>?
    private var class_CTCScreen: jclass?
    private var method_GetRGB: jmethodID?
    private var rgbArray: UnsafeMutablePointer<Int32>?
    private var colorSpace: CGColorSpace!

    @objc func refreshBuffer() {
        guard let vm = runtimeJavaVMPtr else {
            // JVM is not ready yet
            return
        }
        if surfaceJNIEnv == nil {
            // Obtain JNIEnvs
            var rawSurfaceEnv: UnsafeMutablePointer<JNIEnv?>?
            _ = vm.pointee!.pointee.AttachCurrentThread!(vm, &rawSurfaceEnv, nil)
            surfaceJNIEnv = rawSurfaceEnv
            assert(surfaceJNIEnv != nil)
            DispatchQueue.main.async {
                var rawRuntimeEnv: UnsafeMutablePointer<JNIEnv?>?
                _ = vm.pointee!.pointee.AttachCurrentThread!(vm, &rawRuntimeEnv, nil)
                runtimeJNIEnvPtr = rawRuntimeEnv
                assert(runtimeJNIEnvPtr != nil)
            }

            // Obtain CTCScreen.getCurrentScreenRGB()
            let env = surfaceJNIEnv!
            class_CTCScreen = env.pointee!.pointee.FindClass!(env, "net/java/openjdk/cacio/ctc/CTCScreen")
            if env.pointee!.pointee.ExceptionCheck!(env) == 1 /* JNI_TRUE */ {
                env.pointee!.pointee.ExceptionClear!(env)
                class_CTCScreen = env.pointee!.pointee.FindClass!(env, "com/github/caciocavallosilano/cacio/ctc/CTCScreen")
            }
            assert(class_CTCScreen != nil)
            method_GetRGB = env.pointee!.pointee.GetStaticMethodID!(env, class_CTCScreen, "getCurrentScreenRGB", "()[I")
            assert(method_GetRGB != nil)
            rgbArray = calloc(4, Int(windowWidth * windowHeight))!.assumingMemoryBound(to: Int32.self)
        }

        let env = surfaceJNIEnv!
        let jreRgbArray = env.pointee!.pointee.CallStaticObjectMethodA!(env, class_CTCScreen, method_GetRGB, nil)
        guard let jreRgbArray = jreRgbArray else {
            return
        }
        let tmpArray = env.pointee!.pointee.GetIntArrayElements!(env, jreRgbArray, nil)
        memcpy(rgbArray!, tmpArray!, Int(windowWidth * windowHeight * 4))
        env.pointee!.pointee.ReleaseIntArrayElements!(env, jreRgbArray, tmpArray, 2 /* JNI_ABORT */)
        DispatchQueue.main.async {
            surfaceView?.displayLayer()
        }

        // Wait until something renders at the middle
        if shouldHitEnterAfterWindowShown
            && rgbArray![Int(windowWidth / 2 + windowWidth * windowHeight / 2)] != 0 {
            shouldHitEnterAfterWindowShown = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                // Auto hit Enter to install immediately
                amAWTInputBridge_sendKey(Int32(UInt8(ascii: "\n")))
            }
        }
    }

    @objc func displayLayer() {
        let bitmapProvider = CGDataProvider(dataInfo: nil, data: rgbArray!,
            size: Int(windowWidth * windowHeight * 4), releaseData: { _, _, _ in })
        let bitmap = CGImage(width: Int(windowWidth), height: Int(windowHeight),
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: Int(4 * windowWidth),
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: bitmapProvider!, decode: nil, shouldInterpolate: false,
            intent: .defaultIntent)

        layer.contents = bitmap
        // CGColorSpaceRelease(colorSpace);
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.isOpaque = true
        colorSpace = CGColorSpaceCreateDeviceRGB()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }
}

@objc(ScrollableSurfaceView)
class ScrollableSurfaceView: UIScrollView, UIScrollViewDelegate {

    var clickRange: CGRect = .zero
    var virtualMouseFrame: CGRect = .zero
    var mousePointerView: UIImageView!
    var shouldTriggerClick = false

    override init(frame: CGRect) {
        // The original assigns the file-static surfaceView before
        // [super initWithFrame:]; same order here.
        let newSurfaceView = SurfaceView(frame: frame)
        surfaceView = newSurfaceView
        super.init(frame: frame)
        addSubview(newSurfaceView)
        delegate = self

        let cursorSize = VirtualMouseCursor.currentCursorSize()
        virtualMouseFrame = CGRect(x: frame.size.width / 2, y: frame.size.height / 2, width: cursorSize.width, height: cursorSize.height)
        mousePointerView = UIImageView(frame: virtualMouseFrame)
        mousePointerView.isHidden = !virtualMouseEnabled
        VirtualMouseCursor.applyCurrentCursor(to: mousePointerView)
        newSurfaceView.addSubview(mousePointerView)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        let location = touches.first!.location(in: self)
        clickRange = CGRect(x: location.x - 2, y: location.y - 2, width: 5, height: 5)
        shouldTriggerClick = true
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        let touchEvent = touches.first!
        var location = touchEvent.location(in: self)
        if shouldTriggerClick && !clickRange.contains(location) {
            shouldTriggerClick = false
        }

        if virtualMouseEnabled {
            let prevLocation = touchEvent.previousLocation(in: self)
            // Calculate delta
            location.x = (location.x - prevLocation.x) / zoomScale
            location.y = (location.y - prevLocation.y) / zoomScale
            // Update cursor's origin
            virtualMouseFrame.origin.x = clamp(virtualMouseFrame.origin.x + location.x, 0, frame.size.width * zoomScale)
            virtualMouseFrame.origin.y = clamp(virtualMouseFrame.origin.y + location.y, 0, frame.size.height * zoomScale)
            mousePointerView.frame = virtualMouseFrame
            location = virtualMouseFrame.origin

            let minimumContentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
            let maximumContentOffset = CGPoint(
                x: max(minimumContentOffset.x, contentSize.width + contentInset.right - frame.size.width),
                y: max(minimumContentOffset.y, contentSize.height + contentInset.bottom - frame.size.height))
            // Focus scroll view's content area on virtual mouse
            contentOffset = CGPoint(
                x: clamp(virtualMouseFrame.origin.x * zoomScale - center.x, minimumContentOffset.x, maximumContentOffset.x),
                y: clamp(virtualMouseFrame.origin.y * zoomScale - center.y, minimumContentOffset.y, maximumContentOffset.y))
        }

        // Send cursor position to AWT
        let screenScale = UIScreen.main.scale * CGFloat(getPrefFloat("video.resolution")) / 100.0
        amAWTInputBridge_nativeSendData(EVENT_TYPE_CURSOR_POS, Int32(location.x * screenScale), Int32(location.y * screenScale), 0, 0)
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        if virtualMouseEnabled {
            // Keep virtual mouse in the middle of screen while zooming
            virtualMouseFrame.origin.x = (contentOffset.x + center.x) / zoomScale
            virtualMouseFrame.origin.y = (contentOffset.y + center.y) / zoomScale
            mousePointerView.frame = virtualMouseFrame
            // Send cursor position to AWT
            let screenScale = UIScreen.main.scale * CGFloat(getPrefFloat("video.resolution")) / 100.0
            amAWTInputBridge_nativeSendData(EVENT_TYPE_CURSOR_POS, Int32(virtualMouseFrame.origin.x * screenScale), Int32(virtualMouseFrame.origin.y * screenScale), 0, 0)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        return surfaceView
    }
}

@objc(JavaGUIViewController)
class JavaGUIViewController: UIViewController, UIGestureRecognizerDelegate, UITextFieldDelegate {

    @objc var filepath: String?

    private var _requiredJavaVersion: Int32 = 0

    @objc var requiredJavaVersion: Int32 {
        if _requiredJavaVersion != 0 {
            return _requiredJavaVersion
        }

        let archive: UZKArchive
        do {
            archive = try UZKArchive(path: filepath ?? "")
        } catch {
            showErrorMessage(error.localizedDescription)
            _requiredJavaVersion = 0
            return _requiredJavaVersion
        }

        let manifestData: Data
        do {
            manifestData = try archive.extractData(fromFile: "META-INF/MANIFEST.MF")
        } catch {
            showErrorMessage(error.localizedDescription)
            _requiredJavaVersion = 0
            return _requiredJavaVersion
        }

        let manifestStr = String(data: manifestData, encoding: .utf8) ?? ""
        let manifestLines = manifestStr.components(separatedBy: .newlines)
        var mainClass: String?
        for line in manifestLines {
            if line.hasPrefix("Main-Class: ") {
                mainClass = (line as NSString).substring(from: 12)
                break
            }
        }
        guard var mainClass = mainClass else {
            showErrorMessage(String(format:
                localize("java.error.missing_main_class", nil), ((filepath ?? "") as NSString).lastPathComponent))
            _requiredJavaVersion = 0
            return _requiredJavaVersion
        }
        mainClass = String(format: "%@.class",
            mainClass.replacingOccurrences(of: ".", with: "/"))

        let mainClassData: Data
        do {
            mainClassData = try archive.extractData(fromFile: mainClass)
        } catch {
            showErrorMessage(error.localizedDescription)
            _requiredJavaVersion = 0
            return _requiredJavaVersion
        }

        // OSSwapConstInt32 of the first word: the big-endian magic.
        var magic: UInt32 = 0
        if mainClassData.count >= 4 {
            magic = mainClassData.withUnsafeBytes {
                UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))
            }
        }
        if magic != 0xCAFEBABE {
            showErrorMessage(String(format: "Invalid magic number: 0x%x", magic))
            _requiredJavaVersion = 0
            return _requiredJavaVersion
        }

        var minorVer: UInt16 = 0
        var majorVer: UInt16 = 0
        if mainClassData.count >= 8 {
            mainClassData.withUnsafeBytes { bytes in
                minorVer = UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt16.self))
                majorVer = UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: 6, as: UInt16.self))
            }
        }
        NSLog("[ModInstaller] Main class version: %u.%u", majorVer, minorVer)

        _requiredJavaVersion = max(2, Int32(majorVer) - 44)
        return _requiredJavaVersion
    }

    private var inputTextField: TrackedTextField!
    private var ctrlView: ControlLayout!
    private var logOutputView: PLLogOutputView!
    private var surfaceScrollView: ScrollableSurfaceView!

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        navigationController?.setNavigationBarHidden(true, animated: false)
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        virtualMouseEnabled = getPrefBool("control.virtmouse_enable")

        let screenBounds = view.bounds
        let screenScale = UIScreen.main.scale * CGFloat(getPrefFloat("video.resolution")) / 100.0
        windowWidth = Int32(roundf(Float(screenBounds.size.width * screenScale)))
        windowHeight = Int32(roundf(Float(screenBounds.size.height * screenScale)))
        // Resolution should not be odd
        if (windowWidth % 2) != 0 {
            windowWidth -= 1
        }
        if (windowHeight % 2) != 0 {
            windowHeight -= 1
        }

        surfaceScrollView = ScrollableSurfaceView(frame: view.frame)
        surfaceScrollView.autoresizingMask = [.flexibleHeight, .flexibleWidth]
        surfaceScrollView.minimumZoomScale = 1
        surfaceScrollView.maximumZoomScale = 5
        surfaceScrollView.isScrollEnabled = false
        view.addSubview(surfaceScrollView)

        inputTextField = TrackedTextField(frame: CGRect(x: 0, y: -32.0, width: view.frame.size.width, height: 30.0))
        inputTextField.backgroundColor = .secondarySystemBackground
        inputTextField.delegate = self
        inputTextField.font = UIFont(name: "Menlo-Regular", size: 20)
        inputTextField.clearsOnBeginEditing = true
        inputTextField.textAlignment = .center
        inputTextField.sendChar = { keychar in
            amAWTInputBridge_sendChar(keychar)
        }
        inputTextField.sendKey = { key, _, action, _ in
            if action == 0 { return }
            switch key {
            case amGLFW_KEY_BACKSPACE:
                amAWTInputBridge_sendKey(Int32(UInt8(ascii: "\u{08}"))) // VK_BACK_SPACE
            case amGLFW_KEY_ENTER:
                amAWTInputBridge_sendKey(Int32(UInt8(ascii: "\n"))) // VK_ENTER;
            case amGLFW_KEY_DPAD_LEFT:
                amAWTInputBridge_sendKey(0xE2) // VK_KP_LEFT;
            case amGLFW_KEY_DPAD_RIGHT:
                amAWTInputBridge_sendKey(0xE3) // VK_KP_RIGHT;
            default:
                break
            }
        }
        view.addSubview(inputTextField)

        let tapGesture = UITapGestureRecognizer(
            target: self, action: #selector(surfaceOnClick(_:)))
        tapGesture.delegate = self
        tapGesture.numberOfTapsRequired = 1
        tapGesture.numberOfTouchesRequired = 1
        tapGesture.cancelsTouchesInView = false
        surfaceView?.addGestureRecognizer(tapGesture)

        // Borrowing custom controls, might be useful later (full-blown jar launcher with control support?)
        ctrlView = ControlLayout(frame: view.frame.inset(by: view.safeAreaInsets))
        view.addSubview(ctrlView)
        loadCustomControls()

        logOutputView = PLLogOutputView(frame: view.frame)
        logOutputView.navController.additionalSafeAreaInsets = view.safeAreaInsets
        addChild(logOutputView.navController)
        view.addSubview(logOutputView.navController.view)

        setenv("AME_SKIP_JNI_GLFW", "1", 1)

        // Register the display loop
        DispatchQueue.global(qos: .default).async {
            let displayLink = CADisplayLink(target: surfaceView!, selector: #selector(SurfaceView.refreshBuffer))
            if #available(iOS 15.0, tvOS 15.0, *) {
                if getPrefBool("video.max_framerate") {
                    displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
                } else {
                    displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
                }
            }
            displayLink.add(to: RunLoop.current, forMode: .common)
            RunLoop.current.run()
        }

        DispatchQueue.global(qos: .default).async {
            _ = launchJVM(nil, self.filepath, windowWidth, windowHeight, self._requiredJavaVersion)
            self._requiredJavaVersion = 0
        }
    }

    private func loadCustomControls() {
        let dict = NSMutableDictionary()
        dict["version"] = 4
        dict["scaledAt"] = 100
        dict["mControlDataList"] = NSMutableArray()
        // dict["mDrawerDataList"] = NSMutableArray()
        let controlDataList = dict["mControlDataList"] as! NSMutableArray
        // BTN_RECT is 80.0, 30.0 (CustomControlsUtils.h).
        var keyboardKeycodes: [Int32] = [SPECIALBTN_KEYBOARD, 0, 0, 0]
        controlDataList.add(createButton("Keyboard",
            &keyboardKeycodes,
            "${margin}", "${margin}",
            80.0, 30.0
        ))
        var logOutputKeycodes: [Int32] = [SPECIALBTN_LOGOUTPUT, 0, 0, 0]
        controlDataList.add(createButton(localize("game.menu.log_output", nil) as NSString,
            &logOutputKeycodes,
            "${right} - ${margin}", "${margin}",
            80.0, 30.0
        ))
        var mouseKeycodes: [Int32] = [SPECIALBTN_VIRTUALMOUSE, 0, 0, 0]
        controlDataList.add(createButton("Mouse",
            &mouseKeycodes,
            "${right} - ${margin}", "${margin} * 2 + ${height}",
            80.0, 30.0
        ))
        var priKeycodes: [Int32] = [SPECIALBTN_MOUSEPRI, 0, 0, 0]
        controlDataList.add(createButton("PRI",
            &priKeycodes,
            "${margin}", "${bottom} - ${margin}",
            80.0, 30.0
        ))
        var secKeycodes: [Int32] = [SPECIALBTN_MOUSESEC, 0, 0, 0]
        controlDataList.add(createButton("SEC",
            &secKeycodes,
            "${margin} * 2 + ${width}", "${bottom} - ${margin}",
            80.0, 30.0
        ))
        ctrlView.loadControlLayout(dict)

        // Implement a subset of custom controls functionalites enough for few buttons
        for case let button as ControlButton in ctrlView.subviews {
            button.addTarget(self, action: #selector(executebtn_down(_:)), for: .touchDown)
            button.addTarget(self, action: #selector(executebtn_up(_:)), for: [.touchUpInside, .touchUpOutside])
        }
    }

    private func showErrorMessage(_ message: String) {
        surfaceView = nil
        showDialog(localize("Error", nil), message)
    }

    @objc(setHitEnterAfterWindowShown:)
    func setHitEnterAfterWindowShown(_ hitEnter: Bool) {
        shouldHitEnterAfterWindowShown = hitEnter
    }

    private func executebtn(_ sender: ControlButton, withAction action: Int32) {
        let held = action == amACTION_DOWN
        for i in 0..<4 {
            let keycode = ((sender.properties["keycodes"] as! [NSNumber])[i]).int32Value
            if keycode < 0 {
                switch keycode {
                case SPECIALBTN_KEYBOARD:
                    if held { return }
                    toggleSoftKeyboard()

                case SPECIALBTN_MOUSEPRI:
                    amAWTInputBridge_nativeSendData(EVENT_TYPE_MOUSE_BUTTON, BUTTON1_DOWN_MASK, held ? 1 : 0, 0, 0)

                case SPECIALBTN_MOUSEMID:
                    amAWTInputBridge_nativeSendData(EVENT_TYPE_MOUSE_BUTTON, BUTTON2_DOWN_MASK, held ? 1 : 0, 0, 0)

                case SPECIALBTN_MOUSESEC:
                    amAWTInputBridge_nativeSendData(EVENT_TYPE_MOUSE_BUTTON, BUTTON3_DOWN_MASK, held ? 1 : 0, 0, 0)

                case SPECIALBTN_VIRTUALMOUSE:
                    if held { break }
                    virtualMouseEnabled = !virtualMouseEnabled
                    surfaceScrollView.mousePointerView.isHidden = !virtualMouseEnabled
                    setPrefBool("control.virtmouse_enable", virtualMouseEnabled)

                case SPECIALBTN_LOGOUTPUT:
                    if held { break }
                    logOutputView.actionToggleLogOutput()

                default:
                    NSLog("Warning: button %@ sent unknown special keycode: %d", sender.titleLabel?.text ?? "(null)", keycode)
                }
            } else if keycode > 0 {
                // unimplemented
            }
        }
    }

    @objc(executebtn_down:)
    private func executebtn_down(_ button: ControlButton) {
        executebtn(button, withAction: amACTION_DOWN)
    }

    @objc(executebtn_up:)
    private func executebtn_up(_ button: ControlButton) {
        executebtn(button, withAction: amACTION_UP)
    }

    @objc private func surfaceOnClick(_ sender: UITapGestureRecognizer) {
        if !surfaceScrollView.shouldTriggerClick { return }
        if sender.state == .recognized {
            let screenScale = UIScreen.main.scale * CGFloat(getPrefFloat("video.resolution")) / 100.0
            let location = virtualMouseEnabled ?
                surfaceScrollView.virtualMouseFrame.origin :
                sender.location(in: sender.view)
            let x = location.x * screenScale
            let y = location.y * screenScale
            amAWTInputBridge_nativeSendData(EVENT_TYPE_CURSOR_POS, Int32(x), Int32(y), 0, 0)
            amAWTInputBridge_nativeSendData(EVENT_TYPE_MOUSE_BUTTON, BUTTON1_DOWN_MASK, 1, 0, 0)
            amAWTInputBridge_nativeSendData(EVENT_TYPE_MOUSE_BUTTON, BUTTON1_DOWN_MASK, 0, 0, 0)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return true
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        inputTextField.sendKey!(amGLFW_KEY_ENTER, 0, 1, 0)
        // inputTextField.sendKey!(amGLFW_KEY_ENTER, 0, 0, 0)
        textField.text = ""
        return true
    }

    private func toggleSoftKeyboard() {
        if inputTextField.isFirstResponder {
            inputTextField.resignFirstResponder()
        } else {
            inputTextField.becomeFirstResponder()
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        coordinator.animate(alongsideTransition: { _ in
            self.ctrlView.frame = self.view.frame.inset(by: self.view.safeAreaInsets)
            for subview in self.ctrlView.subviews {
                subview.perform(Selector(("update")))
            }
        }, completion: { _ in
            self.surfaceScrollView.virtualMouseFrame = CGRect(
                x: self.surfaceScrollView.mousePointerView.center.x - self.surfaceScrollView.mousePointerView.bounds.size.width / 2,
                y: self.surfaceScrollView.mousePointerView.center.y - self.surfaceScrollView.mousePointerView.bounds.size.height / 2,
                width: self.surfaceScrollView.mousePointerView.bounds.size.width,
                height: self.surfaceScrollView.mousePointerView.bounds.size.height)
        })
        super.viewWillTransition(to: size, with: coordinator)
    }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        return .bottom
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        return false
    }

    override var prefersStatusBarHidden: Bool {
        return true
    }
}
