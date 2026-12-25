import UIKit

// Converted from CustomControlsUtils.h/.m (Objective-C) to Swift (UIKit).
// The C functions declared in CustomControlsUtils.h keep their exact names
// and signatures via @_cdecl, so existing Objective-C callers
// (main.m, JavaGUIViewController, ...) link unchanged.

// Set by CustomControlsViewController (true while the editor is
// open), read by the control views and SurfaceViewController.
// Swift-only (no C/ObjC/Java reference in this repo), so a plain
// Swift global.
var isControlModifiable: Bool = false

// #define BTN_RECT 80.0, 30.0 / BTN_SQUARE 50.0, 50.0 in the original header;
// comma macros are not imported into Swift, so they are spelled out here.
let BTN_RECT: (CGFloat, CGFloat) = (80.0, 30.0)
let BTN_SQUARE: (CGFloat, CGFloat) = (50.0, 50.0)

// MARK: - NSMutableDictionary access helpers
//
// The layout JSON is kept as NSMutableDictionary/NSMutableArray exactly as
// in the Objective-C version (identity matters: the same dictionaries are
// inserted into the layout lists and serialized back to JSON). These
// helpers mirror Objective-C messaging semantics: a missing key reads as
// 0/false/nil, and floatValue/intValue/boolValue work on both NSNumber
// and NSString values.

extension NSMutableDictionary {
    func ccValue(_ key: String) -> Any? {
        return object(forKey: key)
    }

    func ccSet(_ key: String, _ value: Any?) {
        if let value = value {
            setObject(value, forKey: key as NSString)
        } else {
            removeObject(forKey: key)
        }
    }

    func ccFloat(_ key: String) -> CGFloat {
        if let number = object(forKey: key) as? NSNumber {
            return CGFloat(number.floatValue)
        }
        if let string = object(forKey: key) as? NSString {
            return CGFloat(string.floatValue)
        }
        return 0
    }

    func ccInt32(_ key: String) -> Int32 {
        if let number = object(forKey: key) as? NSNumber {
            return number.int32Value
        }
        if let string = object(forKey: key) as? NSString {
            return string.intValue
        }
        return 0
    }

    func ccBool(_ key: String) -> Bool {
        if let number = object(forKey: key) as? NSNumber {
            return number.boolValue
        }
        if let string = object(forKey: key) as? NSString {
            return string.boolValue
        }
        return false
    }

    func ccString(_ key: String) -> String {
        return (object(forKey: key) as? NSString) as String? ?? ""
    }

    func ccStringOrNil(_ key: String) -> String? {
        return (object(forKey: key) as? NSString) as String?
    }

    func ccMutableArray(_ key: String) -> NSMutableArray? {
        return object(forKey: key) as? NSMutableArray
    }

    func ccMutableDictionary(_ key: String) -> NSMutableDictionary? {
        return object(forKey: key) as? NSMutableDictionary
    }
}

// getenv("AME_HOME"), as used all over the original code.
func ameHome() -> String {
    guard let value = getenv("AME_HOME") else { return "" }
    return String(cString: value)
}

// MARK: - Button creation

func createButton(_ name: NSString, _ keycodes: UnsafeMutablePointer<Int32>, _ dynamicX: NSString, _ dynamicY: NSString, _ width: CGFloat, _ height: CGFloat) -> NSMutableDictionary {
    let dict = NSMutableDictionary()
    dict.ccSet("name", name)
    dict.ccSet("keycodes", NSMutableArray(capacity: 4))
    for i in 0..<4 {
        dict.ccMutableArray("keycodes")?.add(NSNumber(value: keycodes[i]))
    }
    dict.ccSet("dynamicX", dynamicX)
    dict.ccSet("dynamicY", dynamicY)
    dict.ccSet("width", NSNumber(value: Double(width)))
    dict.ccSet("height", NSNumber(value: Double(height)))
    dict.ccSet("opacity", NSNumber(value: 1))
    dict.ccSet("cornerRadius", NSNumber(value: 0))
    dict.ccSet("bgColor", NSNumber(value: Int32(bitPattern: 0x4d000000)))
    dict.ccSet("displayInGame", NSNumber(value: true))
    dict.ccSet("displayInMenu", NSNumber(value: true))
    return dict
}

private func createDefaultControlButton(_ name: NSString, _ keycodes: UnsafeMutablePointer<Int32>, _ dynamicX: NSString, _ dynamicY: NSString, _ width: CGFloat, _ height: CGFloat, _ isToggle: Bool, _ isSwipeable: Bool, _ displayInGame: Bool, _ displayInMenu: Bool, _ strokeWidth: CGFloat) -> NSMutableDictionary {
    let dict = createButton(name, keycodes, dynamicX, dynamicY, width, height)
    dict.ccSet("cornerRadius", NSNumber(value: 100))
    dict.ccSet("isToggle", NSNumber(value: isToggle))
    dict.ccSet("isSwipeable", NSNumber(value: isSwipeable))
    dict.ccSet("displayInGame", NSNumber(value: displayInGame))
    dict.ccSet("displayInMenu", NSNumber(value: displayInMenu))
    dict.ccSet("passThruEnabled", NSNumber(value: false))
    dict.ccSet("strokeColor", NSNumber(value: -1))
    dict.ccSet("strokeWidth", NSNumber(value: Double(strokeWidth)))
    return dict
}

func createGamepadButton(_ name: NSString, _ gamepad_button: Int32, _ keycode: Int32) -> NSMutableDictionary {
    let dict = NSMutableDictionary()
    dict.ccSet("name", name)
    dict.ccSet("gamepad_button", NSNumber(value: gamepad_button))
    dict.ccSet("keycode", NSNumber(value: keycode))
    return dict
}

// MARK: - Color conversion

func convertARGB2UIColor(_ argb: Int32) -> UIColor {
    return UIColor(
        red: CGFloat((argb >> 16) & 0xFF) / 255.0,
        green: CGFloat((argb >> 8) & 0xFF) / 255.0,
        blue: CGFloat((argb >> 0) & 0xFF) / 255.0,
        alpha: CGFloat((argb >> 24) & 0xFF) / 255.0)
}

func convertUIColor2ARGB(_ color: UIColor) -> Int32 {
    let rgba = color.cgColor.components!
    let a = Int32(rgba[3] * 255)
    let r = Int32(rgba[0] * 255)
    let g = Int32(rgba[1] * 255)
    let b = Int32(rgba[2] * 255)
    return (a << 24) | (r << 16) | (g << 8) | (b << 0)
}

func convertUIColor2RGB(_ color: UIColor) -> Int32 {
    let rgb = color.cgColor.components!
    let r = Int32(rgb[0] * 255)
    let g = Int32(rgb[1] * 255)
    let b = Int32(rgb[2] * 255)
    // 0xFF << 24 does not fit in Int32 (compile-time overflow).
    return Int32(bitPattern: 0xFF000000) | (r << 16) | (g << 8) | (b << 0)
}

private func computeStrokeWidth(_ widthInPercent: Float, _ width: Float, _ height: Float) -> Int32 {
    let maxSize = max(width, height)
    return Int32((maxSize / 2) * (widthInPercent / 100))
}

// MARK: - Layout version conversion

// Normalize the layout to v8 from v6/7
private func convertV6_7Layout(_ dict: NSMutableDictionary) {
    for case let data as NSMutableDictionary in dict.ccMutableArray("mJoystickDataList") ?? NSMutableArray() {
        if data.ccFloat("height") > data.ccFloat("width") {
            // Make the size square, adjust the dynamic position related to height
            let ratio = data.ccFloat("height") / data.ccFloat("width")
            data.ccSet("dynamicX", data.ccString("dynamicX").replacingOccurrences(of: "${height}", with: String(format: "(%f * ${height})", Double(ratio))) as NSString)
            data.ccSet("dynamicY", data.ccString("dynamicY").replacingOccurrences(of: "${height}", with: String(format: "(%f * ${height})", Double(ratio))) as NSString)
            data.ccSet("height", data.ccValue("width"))
        }
    }

    dict.ccSet("version", NSNumber(value: 8))
}

private func convertV3_4Layout(_ dict: NSMutableDictionary) {
    // Convert the layout stroke width to the V5 form
    for case let button as NSMutableDictionary in dict.ccMutableArray("mControlDataList") ?? NSMutableArray() {
        button.ccSet("strokeWidth", NSNumber(value: computeStrokeWidth(Float(button.ccInt32("strokeWidth")), Float(button.ccInt32("width")), Float(button.ccInt32("height")))))
    }

    // Add default values
    for key in ["mControlDataList", "mDrawerDataList"] {
        for case let button as NSMutableDictionary in dict.ccMutableArray(key) ?? NSMutableArray() {
            button.ccSet("displayInGame", NSNumber(value: true))
            button.ccSet("displayInMenu", NSNumber(value: true))
        }
    }

    dict.ccSet("version", NSNumber(value: 7))
}

private func convertV2Layout(_ dict: NSMutableDictionary) {
    let screenBounds = UIScreen.main.bounds
    let screenScale = UIScreen.main.scale
    let insets = UIApplication.shared.windows.first?.safeAreaInsets ?? .zero

    // width: offset the notch parts
    let screenWidth = (screenBounds.size.width - insets.left - insets.right) * screenScale

    for case let button as NSMutableDictionary in dict.ccMutableArray("mControlDataList") ?? NSMutableArray() {
        if !button.ccBool("isDynamicBtn") {
            button.ccSet("dynamicX", String(format: "%f * ${screen_width}", Double(button.ccFloat("x") / screenWidth)) as NSString)
            button.ccSet("dynamicY", String(format: "%f * ${screen_height}", Double(button.ccFloat("y") / screenBounds.size.height)) as NSString)
            button.removeObject(forKey: "x")
            button.removeObject(forKey: "y")
        }
    }
    for case let button as NSMutableDictionary in dict.ccMutableArray("mDrawerDataList") ?? NSMutableArray() {
        guard let buttonProp = button.ccMutableDictionary("properties") else { continue }
        if !buttonProp.ccBool("isDynamicBtn") {
            buttonProp.ccSet("dynamicX", String(format: "%f * ${screen_width}", Double(buttonProp.ccFloat("x") / screenWidth)) as NSString)
            buttonProp.ccSet("dynamicY", String(format: "%f * ${screen_height}", Double(buttonProp.ccFloat("y") / screenBounds.size.height)) as NSString)
            buttonProp.removeObject(forKey: "x")
            buttonProp.removeObject(forKey: "y")
        }
    }

    dict.ccSet("version", NSNumber(value: 5))
    convertV3_4Layout(dict)
}

private func convertV1Layout(_ dict: NSMutableDictionary) {
    for case let btnDict as NSMutableDictionary in dict.ccMutableArray("mControlDataList") ?? NSMutableArray() {
        let keycodes = NSMutableArray(capacity: 4)
        let scale = dict.ccFloat("scaledAt")

        // default values
        btnDict.ccSet("bgColor", NSNumber(value: Int32(bitPattern: 0x4d000000)))
        btnDict.ccSet("strokeWidth", NSNumber(value: 0))

        // opacity -> reverse transparency
        btnDict.ccSet("opacity", NSNumber(value: (100.0 - Double(btnDict.ccInt32("transparency"))) / 100.0))
        btnDict.removeObject(forKey: "transparency")

        // pixel of width, height -> dp
        btnDict.ccSet("width", NSNumber(value: Double(btnDict.ccFloat("width") / scale * 50.0)))
        btnDict.ccSet("height", NSNumber(value: Double(btnDict.ccFloat("height") / scale * 50.0)))

        // isRound -> cornerRadius 35%
        if btnDict.ccBool("isRound") == true {
            btnDict.ccSet("cornerRadius", NSNumber(value: Float(35.0)))
        }
        btnDict.removeObject(forKey: "isRound")

        // keycode -> keycodes[0]
        if let keycode = btnDict.ccValue("keycode") {
            keycodes.add(keycode)
        }
        btnDict.removeObject(forKey: "keycode")

        // alt -> keycodes[i++]
        if dict.ccBool("holdAlt") == true {
            keycodes.add(NSNumber(value: GLFW_KEY_LEFT_ALT))
        }
        btnDict.removeObject(forKey: "holdAlt")

        // ctrl -> keycodes[i++]
        if dict.ccBool("holdCtrl") == true {
            keycodes.add(NSNumber(value: GLFW_KEY_LEFT_CONTROL))
        }
        btnDict.removeObject(forKey: "holdCtrl")

        // shift -> keycodes[i++]
        if dict.ccBool("holdShift") == true {
            keycodes.add(NSNumber(value: GLFW_KEY_LEFT_SHIFT))
        }
        btnDict.removeObject(forKey: "holdShift")

        // set final keycode array
        btnDict.ccSet("keycodes", keycodes)

        btnDict.ccSet("mDrawerDataList", NSMutableArray())
    }

    dict.ccSet("scaledAt", NSNumber(value: 100))
    dict.ccSet("version", NSNumber(value: 2))

    convertV2Layout(dict)
}

func convertLayoutIfNecessary(_ dict: NSMutableDictionary) -> Bool {
    let version = dict.ccInt32("version")
    switch version {
    case 0, 1:
        convertV1Layout(dict)
    case 2:
        convertV2Layout(dict)
    case 3, 4, 5:
        convertV3_4Layout(dict)
    case 6, 7:
        convertV6_7Layout(dict)
        // fallthrough to 8, as in the original
    case 8:
        break
    default:
        showDialog(localize("custom_controls.control_menu.save.error.json", nil),
                   String(format: localize("custom_controls.error.incompatible", nil), version))
        return false
    }
    return true
}

// MARK: - Default layouts

func generateTouchShortcuts() {
    let path = (ameHome() as NSString).appendingPathComponent("controlmap/TouchController.json")
    if FileManager.default.fileExists(atPath: path) { return }
    var keycodes: [Int32] = [GLFW_KEY_F3, GLFW_KEY_L, 0, 0]
    let button = keycodes.withUnsafeMutableBufferPointer { buffer in
        createDefaultControlButton("F3+L", buffer.baseAddress!,
                                   "${right} - 12 * ${margin}", "4 * ${margin}", 68, 44, false, false, true, false, 2)
    }
    let layout: [String: Any] = ["version": 8, "scaledAt": 100, "mControlDataList": [button],
                                 "mDrawerDataList": [Any](), "mJoystickDataList": [Any]()]
    do {
        let data = try JSONSerialization.data(withJSONObject: layout, options: .prettyPrinted)
        try (data as NSData).write(toFile: path, options: .withoutOverwriting)
    } catch {
        NSLog("Could not create touch shortcuts: %@", (error as NSError).localizedDescription)
    }
}

func generateAndSaveDefaultControl() {
    let defaultPath = String(format: "%@/controlmap/default.json", ameHome())
    if FileManager.default.fileExists(atPath: defaultPath) {
        return
    }

    // Default layout imported from Old.json. Upgrade the v5 layout to the current v8 schema.
    let layoutJSON = #"{"scaledAt":100,"mDrawerDataList":[],"mControlDataList":[{"height":30,"displayInGame":true,"dynamicX":"${margin} * 3 + ${width} * 2","displayInMenu":true,"keycodes":[-1,0,0,0],"width":80,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"Keyboard","dynamicY":"${margin}"},{"height":50,"displayInGame":true,"dynamicX":"${margin}","displayInMenu":true,"keycodes":[-2,0,0,0],"width":50,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"GUI","dynamicY":"${bottom} - ${margin}"},{"height":50,"displayInGame":true,"dynamicX":"${margin}","displayInMenu":true,"keycodes":[-3,0,0,0],"width":50,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"PRI","dynamicY":"${screen_height} - ${margin} * 3 - ${height} * 3"},{"height":50,"displayInGame":true,"dynamicX":"${margin} * 3 + ${width} * 2","displayInMenu":true,"keycodes":[-4,0,0,0],"width":50,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"SEC","dynamicY":"${screen_height} - ${margin} * 3 - ${height} * 3"},{"height":30,"displayInGame":true,"dynamicX":"${right} - ${margin}","displayInMenu":true,"keycodes":[-5,0,0,0],"width":80,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"Mouse","dynamicY":"${margin}"},{"height":30,"displayInGame":true,"dynamicX":"${margin}","displayInMenu":true,"keycodes":[292,0,0,0],"width":80,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"Debug","dynamicY":"${margin}"},{"height":30,"displayInGame":true,"dynamicX":"${margin} * 2 + ${width}","displayInMenu":true,"keycodes":[84,0,0,0],"width":80,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"Chat","dynamicY":"${margin}"},{"height":30,"displayInGame":true,"dynamicX":"${margin} * 4 + ${width} * 3","displayInMenu":true,"keycodes":[258,0,0,0],"width":80,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"Tab","dynamicY":"${margin}"},{"height":30,"displayInGame":true,"dynamicX":"${margin} * 5 + ${width} * 4","displayInMenu":true,"keycodes":[67,0,0,0],"width":80,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"Opti-Zoom","dynamicY":"${margin}"},{"height":30,"displayInGame":true,"dynamicX":"${margin} * 6 + ${width} * 5","displayInMenu":true,"keycodes":[70,0,0,0],"width":80,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"Offhand","dynamicY":"${margin}"},{"height":30,"displayInGame":true,"dynamicX":"${margin}","displayInMenu":true,"keycodes":[294,0,0,0],"width":80,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"3rd","dynamicY":"${margin} * 2 + ${height}"},{"height":50,"displayInGame":true,"dynamicX":"${margin} * 2 + ${width}","displayInMenu":true,"keycodes":[87,0,0,0],"width":50,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"▲","dynamicY":"${bottom} - ${margin} * 3 - ${height} * 2"},{"height":50,"displayInGame":true,"dynamicX":"${margin}","displayInMenu":true,"keycodes":[65,0,0,0],"width":50,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"◀","dynamicY":"${bottom} - ${margin} * 2 - ${height}"},{"height":50,"displayInGame":true,"dynamicX":"${margin} * 2 + ${width}","displayInMenu":true,"keycodes":[83,0,0,0],"width":50,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"▼","dynamicY":"${bottom} - ${margin}"},{"height":50,"displayInGame":true,"dynamicX":"${margin} * 3 + ${width} * 2","displayInMenu":true,"keycodes":[68,0,0,0],"width":50,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"▶","dynamicY":"${bottom} - ${margin} * 2 - ${height}"},{"height":50,"displayInGame":true,"dynamicX":"${margin} * 3 + ${width} * 2","displayInMenu":true,"keycodes":[69,0,0,0],"width":50,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"Inv","dynamicY":"${bottom} - ${margin}"},{"height":50,"displayInGame":true,"dynamicX":"${margin} * 2 + ${width}","displayInMenu":true,"keycodes":[340,0,0,0],"width":50,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"◇","dynamicY":"${screen_height} - ${margin} * 2 - ${height} * 2"},{"height":50,"displayInGame":true,"dynamicX":"${right} - ${margin} * 2 - ${width}","displayInMenu":true,"keycodes":[32,0,0,0],"width":50,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"⬛","dynamicY":"${bottom} - ${margin} * 2 - ${height}"},{"height":30,"displayInGame":true,"dynamicX":"${right} - ${margin}","displayInMenu":true,"keycodes":[256,0,0,0],"width":80,"cornerRadius":0,"bgColor":1291845632,"opacity":1,"name":"Esc","dynamicY":"${bottom} - ${margin}"}],"mJoystickDataList":[],"version":5}"#
    let jsonData = layoutJSON.data(using: .utf8)!
    var error: NSError?
    let dict: NSMutableDictionary?
    do {
        dict = try JSONSerialization.jsonObject(with: jsonData, options: .mutableContainers) as? NSMutableDictionary
    } catch let parseError as NSError {
        error = parseError
        dict = nil
    }
    // Two calls on purpose, not a duplicate: the built-in layout is
    // version 5, one convertLayoutIfNecessary step takes it to
    // version 7 (convertV3_4Layout), the second to version 8
    // (convertV6_7Layout). Removing one would ship a v7 layout.
    guard let dict = dict, convertLayoutIfNecessary(dict), convertLayoutIfNecessary(dict) else {
        NSLog("Failed to load built-in default control layout: %@", error?.localizedDescription ?? "")
        return
    }

    let os = OutputStream(toFileAtPath: defaultPath, append: false)!
    os.open()
    JSONSerialization.writeJSONObject(dict, to: os, options: .prettyPrinted, error: &error)
    os.close()
    if let error = error {
        NSLog("Failed to save built-in default control layout: %@", error.localizedDescription)
    }
}

func generateAndSaveDefaultControlForGamepad() {
    let gamepadPath = String(format: "%@/controlmap/gamepads/default.json", ameHome())
    if FileManager.default.fileExists(atPath: gamepadPath) {
        return
    }

    let dict = NSMutableDictionary()
    dict.ccSet("version", NSNumber(value: 1))

    dict.ccSet("mGameMappingList", NSMutableArray())

    // GLFW_GAMEPAD_BUTTON_LEFT_TRIGGER / _RIGHT_TRIGGER are
    // GLFW_KEY_LAST+1 / +2 in glfw_keycodes.h (expression macros, so they
    // are not imported into Swift); GLFW_KEY_MENU is GLFW_KEY_LAST.
    let gamepadButtonLeftTrigger = GLFW_KEY_MENU + 1
    let gamepadButtonRightTrigger = GLFW_KEY_MENU + 2

    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("bumper_left", GLFW_GAMEPAD_BUTTON_LEFT_BUMPER, SPECIALBTN_SCROLLUP))
    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("bumper_right", GLFW_GAMEPAD_BUTTON_RIGHT_BUMPER, SPECIALBTN_SCROLLDOWN))

    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("trigger_left", gamepadButtonLeftTrigger, SPECIALBTN_MOUSESEC))
    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("trigger_right", gamepadButtonRightTrigger, SPECIALBTN_MOUSEPRI))

    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("named_back", GLFW_GAMEPAD_BUTTON_BACK, GLFW_KEY_TAB))
    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("named_start", GLFW_GAMEPAD_BUTTON_START, GLFW_KEY_ESCAPE))

    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("named_a", GLFW_GAMEPAD_BUTTON_A, GLFW_KEY_SPACE))
    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("named_b", GLFW_GAMEPAD_BUTTON_B, GLFW_KEY_Q))
    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("named_x", GLFW_GAMEPAD_BUTTON_X, GLFW_KEY_E))
    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("named_y", GLFW_GAMEPAD_BUTTON_Y, GLFW_KEY_F))

    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("dpad_up", GLFW_GAMEPAD_BUTTON_DPAD_UP, GLFW_KEY_LEFT_SHIFT))
    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("dpad_down", GLFW_GAMEPAD_BUTTON_DPAD_DOWN, GLFW_KEY_O))
    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("dpad_left", GLFW_GAMEPAD_BUTTON_DPAD_LEFT, GLFW_KEY_J))
    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("dpad_right", GLFW_GAMEPAD_BUTTON_DPAD_RIGHT, GLFW_KEY_K))

    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("thumb_left", GLFW_GAMEPAD_BUTTON_LEFT_THUMB, GLFW_KEY_LEFT_CONTROL))
    dict.ccMutableArray("mGameMappingList")?.add(createGamepadButton("thumb_right", GLFW_GAMEPAD_BUTTON_RIGHT_THUMB, GLFW_KEY_LEFT_SHIFT))

    dict.ccSet("mMenuMappingList", NSMutableArray())

    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("bumper_left", GLFW_GAMEPAD_BUTTON_LEFT_BUMPER, SPECIALBTN_SCROLLUP))
    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("bumper_right", GLFW_GAMEPAD_BUTTON_RIGHT_BUMPER, SPECIALBTN_SCROLLDOWN))

    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("trigger_left", gamepadButtonLeftTrigger, GLFW_KEY_UNKNOWN))
    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("trigger_right", gamepadButtonRightTrigger, GLFW_KEY_UNKNOWN))

    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("named_back", GLFW_GAMEPAD_BUTTON_BACK, GLFW_KEY_UNKNOWN))
    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("named_start", GLFW_GAMEPAD_BUTTON_START, GLFW_KEY_UNKNOWN))

    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("named_a", GLFW_GAMEPAD_BUTTON_A, SPECIALBTN_MOUSEPRI))
    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("named_b", GLFW_GAMEPAD_BUTTON_B, GLFW_KEY_ESCAPE))
    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("named_x", GLFW_GAMEPAD_BUTTON_X, SPECIALBTN_MOUSESEC))
    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("named_y", GLFW_GAMEPAD_BUTTON_Y, GLFW_KEY_LEFT_SHIFT))

    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("dpad_up", GLFW_GAMEPAD_BUTTON_DPAD_UP, GLFW_KEY_UNKNOWN))
    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("dpad_down", GLFW_GAMEPAD_BUTTON_DPAD_DOWN, GLFW_KEY_O))
    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("dpad_left", GLFW_GAMEPAD_BUTTON_DPAD_LEFT, GLFW_KEY_J))
    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("dpad_right", GLFW_GAMEPAD_BUTTON_DPAD_RIGHT, GLFW_KEY_K))

    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("thumb_left", GLFW_GAMEPAD_BUTTON_LEFT_THUMB, GLFW_KEY_UNKNOWN))
    dict.ccMutableArray("mMenuMappingList")?.add(createGamepadButton("thumb_right", GLFW_GAMEPAD_BUTTON_RIGHT_THUMB, GLFW_KEY_UNKNOWN))

    let os = OutputStream(toFileAtPath: gamepadPath, append: false)!
    os.open()
    JSONSerialization.writeJSONObject(dict, to: os, options: .prettyPrinted, error: nil)
    os.close()
}

// MARK: - Loading a layout into a view

func loadControlObject(_ targetView: UIView, _ controlDictionary: NSMutableDictionary) {
    let errorString = NSMutableString()

    if convertLayoutIfNecessary(controlDictionary) {
        let controlDataList = controlDictionary.ccMutableArray("mControlDataList")
        //setPrefObject(@"internal.internal_current_button_scale", controlDictionary[@"scaledAt"]);
        for case let buttonDict as NSMutableDictionary in controlDataList ?? NSMutableArray() {
            //APPLY_SCALE(buttonDict[@"strokeWidth"]);
            if let exception = amethystTryCatch({
                let button = ControlButton.button(withProperties: buttonDict)
                targetView.addSubview(button)
                button.update()
            }) {
                errorString.append("\(buttonDict.ccString("name")): \(exception.reason ?? "")\n")
            }
            //NSLog(@"DBG Added button=%@", button);
        }

        let drawerDataList = controlDictionary.ccMutableArray("mDrawerDataList")
        for case let drawerData as NSMutableDictionary in drawerDataList ?? NSMutableArray() {
            var drawer: ControlDrawer!
            if let exception = amethystTryCatch({
                drawer = ControlDrawer.button(withData: drawerData)
            }) {
                errorString.append("\(drawerData.ccString("name")): \(exception.reason ?? "")\n")
            }
            if isControlModifiable { drawer.areButtonsVisible = true }
            targetView.addSubview(drawer)
            //NSLog(@"DBG Added drawer=%@", drawer);

            for case let subButton as NSMutableDictionary in drawerData.ccMutableArray("buttonProperties") ?? NSMutableArray() {
                let subView = ControlSubButton.button(withProperties: subButton)
                drawer.addButton(subView)
                targetView.addSubview(subView)
            }
            drawer.update()
        }

        var joystickDataList = controlDictionary.ccMutableArray("mJoystickDataList")
        if joystickDataList == nil {
            joystickDataList = NSMutableArray()
            controlDictionary.ccSet("mJoystickDataList", joystickDataList)
        }
        for case let joystickDict as NSMutableDictionary in joystickDataList ?? NSMutableArray() {
            if let exception = amethystTryCatch({
                let button = ControlJoystick.button(withProperties: joystickDict)
                targetView.addSubview(button)
                button.update()
            }) {
                errorString.append("ControlJoystick: \(exception.reason ?? "")\n")
            }
        }

        controlDictionary.ccSet("scaledAt", getPrefObject("control.button_scale"))

        if errorString.length > 0 {
            showDialog("Error processing dynamic position", errorString as String)
        }
    }
}

// MARK: - Keycode table

func initKeycodeTable(_ keyCodeMap: NSMutableArray, _ keyValueMap: NSMutableArray) {
    // #define GLFW_KEY_NONE 0 in the original .m
    func addkey(_ name: String, _ value: Int32) {
        keyCodeMap.add(name as NSString)
        keyValueMap.add(NSNumber(value: value))
    }
    func addspec(_ name: String, _ value: Int32) {
        keyCodeMap.add(name as NSString)
        keyValueMap.add(NSNumber(value: value))
    }

    addspec("SPECIALBTN_MENU", SPECIALBTN_MENU)
    addspec("SPECIALBTN_SCROLLDOWN", SPECIALBTN_SCROLLDOWN)
    addspec("SPECIALBTN_SCROLLUP", SPECIALBTN_SCROLLUP)
    addspec("SPECIALBTN_VIRTUALMOUSE", SPECIALBTN_VIRTUALMOUSE)
    addspec("SPECIALBTN_MOUSEMID", SPECIALBTN_MOUSEMID)
    addspec("SPECIALBTN_MOUSESEC", SPECIALBTN_MOUSESEC)
    addspec("SPECIALBTN_MOUSEPRI", SPECIALBTN_MOUSEPRI)
    addspec("SPECIALBTN_TOGGLECTRL", SPECIALBTN_TOGGLECTRL)
    addspec("SPECIALBTN_KEYBOARD", SPECIALBTN_KEYBOARD)

    addkey("NONE", 0)
    addkey("HOME", GLFW_KEY_HOME)
    addkey("ESCAPE", GLFW_KEY_ESCAPE)

    // 0-9 keys
    addkey("0", GLFW_KEY_0); addkey("1", GLFW_KEY_1); addkey("2", GLFW_KEY_2); addkey("3", GLFW_KEY_3); addkey("4", GLFW_KEY_4)
    addkey("5", GLFW_KEY_5); addkey("6", GLFW_KEY_6); addkey("7", GLFW_KEY_7); addkey("8", GLFW_KEY_8); addkey("9", GLFW_KEY_9)
    //addkey(POUND)

    // Arrow keys
    addkey("DPAD_UP", GLFW_KEY_DPAD_UP); addkey("DPAD_DOWN", GLFW_KEY_DPAD_DOWN); addkey("DPAD_LEFT", GLFW_KEY_DPAD_LEFT); addkey("DPAD_RIGHT", GLFW_KEY_DPAD_RIGHT)

    // A-Z keys
    addkey("A", GLFW_KEY_A); addkey("B", GLFW_KEY_B); addkey("C", GLFW_KEY_C); addkey("D", GLFW_KEY_D); addkey("E", GLFW_KEY_E)
    addkey("F", GLFW_KEY_F); addkey("G", GLFW_KEY_G); addkey("H", GLFW_KEY_H); addkey("I", GLFW_KEY_I); addkey("J", GLFW_KEY_J)
    addkey("K", GLFW_KEY_K); addkey("L", GLFW_KEY_L); addkey("M", GLFW_KEY_M); addkey("N", GLFW_KEY_N); addkey("O", GLFW_KEY_O)
    addkey("P", GLFW_KEY_P); addkey("Q", GLFW_KEY_Q); addkey("R", GLFW_KEY_R); addkey("S", GLFW_KEY_S); addkey("T", GLFW_KEY_T)
    addkey("U", GLFW_KEY_U); addkey("V", GLFW_KEY_V); addkey("W", GLFW_KEY_W); addkey("X", GLFW_KEY_X); addkey("Y", GLFW_KEY_Y)
    addkey("Z", GLFW_KEY_Z)

    addkey("COMMA", GLFW_KEY_COMMA)
    addkey("PERIOD", GLFW_KEY_PERIOD)

    // Alt keys
    addkey("LEFT_ALT", GLFW_KEY_LEFT_ALT)
    addkey("RIGHT_ALT", GLFW_KEY_RIGHT_ALT)

    // Shift keys
    addkey("LEFT_SHIFT", GLFW_KEY_LEFT_SHIFT)
    addkey("RIGHT_SHIFT", GLFW_KEY_RIGHT_SHIFT)

    addkey("TAB", GLFW_KEY_TAB)
    addkey("SPACE", GLFW_KEY_SPACE)
    addkey("ENTER", GLFW_KEY_ENTER)
    addkey("BACKSPACE", GLFW_KEY_BACKSPACE)
    addkey("DELETE", GLFW_KEY_DELETE)
    addkey("GRAVE_ACCENT", GLFW_KEY_GRAVE_ACCENT)
    addkey("MINUS", GLFW_KEY_MINUS)
    addkey("EQUAL", GLFW_KEY_EQUAL)
    addkey("LEFT_BRACKET", GLFW_KEY_LEFT_BRACKET); addkey("RIGHT_BRACKET", GLFW_KEY_RIGHT_BRACKET)
    addkey("BACKSLASH", GLFW_KEY_BACKSLASH)
    addkey("SEMICOLON", GLFW_KEY_SEMICOLON)
    addkey("SLASH", GLFW_KEY_SLASH)
    //addkey(AT) //@

    // Page keys
    addkey("PAGE_UP", GLFW_KEY_PAGE_UP); addkey("PAGE_DOWN", GLFW_KEY_PAGE_DOWN)

    // Control keys
    addkey("LEFT_CONTROL", GLFW_KEY_LEFT_CONTROL)
    addkey("RIGHT_CONTROL", GLFW_KEY_RIGHT_CONTROL)

    addkey("CAPS_LOCK", GLFW_KEY_CAPS_LOCK)
    addkey("PAUSE", GLFW_KEY_PAUSE)
    addkey("INSERT", GLFW_KEY_INSERT)

    // Fn keys
    addkey("F1", GLFW_KEY_F1); addkey("F2", GLFW_KEY_F2); addkey("F3", GLFW_KEY_F3); addkey("F4", GLFW_KEY_F4)
    addkey("F5", GLFW_KEY_F5); addkey("F6", GLFW_KEY_F6); addkey("F7", GLFW_KEY_F7); addkey("F8", GLFW_KEY_F8)
    addkey("F9", GLFW_KEY_F9); addkey("F10", GLFW_KEY_F10); addkey("F11", GLFW_KEY_F11); addkey("F12", GLFW_KEY_F12)

    // Num keys
    addkey("NUM_LOCK", GLFW_KEY_NUM_LOCK)
    addkey("NUMPAD_0", GLFW_KEY_NUMPAD_0)
    addkey("NUMPAD_1", GLFW_KEY_NUMPAD_1); addkey("NUMPAD_2", GLFW_KEY_NUMPAD_2); addkey("NUMPAD_3", GLFW_KEY_NUMPAD_3)
    addkey("NUMPAD_4", GLFW_KEY_NUMPAD_4); addkey("NUMPAD_5", GLFW_KEY_NUMPAD_5); addkey("NUMPAD_6", GLFW_KEY_NUMPAD_6)
    addkey("NUMPAD_7", GLFW_KEY_NUMPAD_7); addkey("NUMPAD_8", GLFW_KEY_NUMPAD_8); addkey("NUMPAD_9", GLFW_KEY_NUMPAD_9)
    addkey("NUMPAD_DECIMAL", GLFW_KEY_NUMPAD_DECIMAL)
    addkey("NUMPAD_DIVIDE", GLFW_KEY_NUMPAD_DIVIDE)
    addkey("NUMPAD_MULTIPLY", GLFW_KEY_NUMPAD_MULTIPLY)
    addkey("NUMPAD_SUBTRACT", GLFW_KEY_NUMPAD_SUBTRACT)
    addkey("NUMPAD_ADD", GLFW_KEY_NUMPAD_ADD)
    addkey("NUMPAD_ENTER", GLFW_KEY_NUMPAD_ENTER)
    addkey("NUMPAD_EQUAL", GLFW_KEY_NUMPAD_EQUAL)

    //addkey(APOSTROPHE)
    //addkey(WORLD_1) addkey(WORLD_2)
    //addkey(END)
    //addkey(SCROLL_LOCK)
    //addkey(PRINT_SCREEN)
    //addkey(LEFT_SUPER) addkey(RIGHT_ENTER)
    //addkey(MENU)
}

// MARK: - C entry points (CustomControlsUtils.h symbols)
//
// Plain Swift implementations above keep the names Swift callers
// use; these @_cdecl wrappers carry the C symbols. Calling an
// @_cdecl function from Swift in the same module is the linkage
// failure the 122-129 builds hit.
//
// @_cdecl signatures must be C-representable, so Objective-C objects
// cross as Unmanaged<T> (identical pointer ABI). Parameters keep the
// original ARC convention: borrowed (+0), taken unretained. The
// create* returns keep the Create rule (+1, caller releases);
// convertARGB2UIColor keeps the original +0 convention by
// autoreleasing the retained reference.
@_silgen_name("objc_autorelease")
private func amObjcAutorelease(_ value: UnsafeMutableRawPointer?)
    -> UnsafeMutableRawPointer?

private func amAutoreleasedNonNil<T: AnyObject>(_ object: T)
    -> Unmanaged<T> {
    let ptr = Unmanaged.passRetained(object).toOpaque()
    _ = amObjcAutorelease(ptr)
    return Unmanaged<T>.fromOpaque(ptr)
}

@_cdecl("createButton")
func amCreateButton(_ name: Unmanaged<NSString>,
                    _ keycodes: UnsafeMutablePointer<Int32>,
                    _ dynamicX: Unmanaged<NSString>,
                    _ dynamicY: Unmanaged<NSString>,
                    _ width: CGFloat, _ height: CGFloat)
    -> Unmanaged<NSMutableDictionary> {
    // Create rule: +1, the caller releases.
    return Unmanaged.passRetained(createButton(
        name.takeUnretainedValue(), keycodes,
        dynamicX.takeUnretainedValue(), dynamicY.takeUnretainedValue(),
        width, height))
}

@_cdecl("createGamepadButton")
func amCreateGamepadButton(_ name: Unmanaged<NSString>,
                           _ gamepad_button: Int32,
                           _ keycode: Int32)
    -> Unmanaged<NSMutableDictionary> {
    // Create rule: +1, the caller releases.
    return Unmanaged.passRetained(createGamepadButton(
        name.takeUnretainedValue(), gamepad_button, keycode))
}

@_cdecl("convertARGB2UIColor")
func amConvertARGB2UIColor(_ argb: Int32) -> Unmanaged<UIColor> {
    return amAutoreleasedNonNil(convertARGB2UIColor(argb))
}

@_cdecl("convertUIColor2ARGB")
func amConvertUIColor2ARGB(_ color: Unmanaged<UIColor>) -> Int32 {
    return convertUIColor2ARGB(color.takeUnretainedValue())
}

@_cdecl("convertUIColor2RGB")
func amConvertUIColor2RGB(_ color: Unmanaged<UIColor>) -> Int32 {
    return convertUIColor2RGB(color.takeUnretainedValue())
}

@_cdecl("convertLayoutIfNecessary")
func amConvertLayoutIfNecessary(_ dict: Unmanaged<NSMutableDictionary>)
    -> Bool {
    return convertLayoutIfNecessary(dict.takeUnretainedValue())
}

@_cdecl("generateTouchShortcuts")
func amGenerateTouchShortcuts() {
    generateTouchShortcuts()
}

@_cdecl("generateAndSaveDefaultControl")
func amGenerateAndSaveDefaultControl() {
    generateAndSaveDefaultControl()
}

@_cdecl("generateAndSaveDefaultControlForGamepad")
func amGenerateAndSaveDefaultControlForGamepad() {
    generateAndSaveDefaultControlForGamepad()
}

@_cdecl("loadControlObject")
func amLoadControlObject(_ targetView: Unmanaged<UIView>,
                         _ controlDictionary: Unmanaged<NSMutableDictionary>) {
    loadControlObject(targetView.takeUnretainedValue(),
                      controlDictionary.takeUnretainedValue())
}

@_cdecl("initKeycodeTable")
func amInitKeycodeTable(_ keyCodeMap: Unmanaged<NSMutableArray>,
                        _ keyValueMap: Unmanaged<NSMutableArray>) {
    initKeycodeTable(keyCodeMap.takeUnretainedValue(),
                     keyValueMap.takeUnretainedValue())
}
