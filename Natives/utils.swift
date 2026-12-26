//
//  utils.swift
//
//  Swift conversion of utils.m. Same behaviour, strings and constants;
//  every C symbol from utils.h keeps its exact name via @_cdecl (the
//  Swift names differ because utils.h is in the bridging header, so the
//  imported C declarations already own the plain names in this module;
//  Swift callers keep calling localize()/dpToPx()/... and link here).
//
//  Staying in SwiftInterop.m, not here: customNSLog (C-variadic) and the
//  naked-asm JIT26 trampolines (JIT26CreateRegionLegacy,
//  JIT26PrepareRegion, BreakSendJITScript, JIT26SetDetachAfterFirstBr,
//  JIT26PrepareRegionForPatching). debugLogEnabled/isJailbroken are
//  defined there too and declared extern in utils.h.
//

import CoreImage
import Darwin
import Foundation
import SafariServices
import UIKit

// MARK: - Foreground/background gate
//
// appIsForeground lives in environ.h (shared with the render bridges)
// but all writes/waits go through these functions so the render thread
// can block until the app is active again without a busy loop. The
// original pthread mutex/cond pair is an NSCondition here; the atomic
// flag access goes through SwiftInterop (Swift has no __atomic).
private let foregroundCondition = NSCondition()

@_cdecl("pojavSetAppForeground")
func amPojavSetAppForeground(_ foreground: Bool) {
    foregroundCondition.lock()
    amethystSetAppIsForeground(foreground)
    foregroundCondition.broadcast()
    foregroundCondition.unlock()
}

@_cdecl("pojavWaitForAppForeground")
func amPojavWaitForAppForeground() {
    // runs once per swap, skip the mutex while the app is active
    if amethystAppIsForeground() { return }
    foregroundCondition.lock()
    while !amethystAppIsForeground() {
        foregroundCondition.wait()
    }
    foregroundCondition.unlock()
}

// MARK: - Entitlements / JIT state

// Create/Copy-rule results cross as Unmanaged and are taken with
// takeRetainedValue(), so ARC owns the +1 and releases it exactly
// once (same pattern as HostManagerBridge.swift). Returning CFTypeRef
// directly and also calling CFRelease by hand double-released both
// objects: ARC released them again at scope exit, which crashed
// Test build 147 at launch in swift_unknownObjectRelease right after
// "[Pre-init] Entitlements availability:".
@_silgen_name("SecTaskCreateFromSelf")
private func SecTaskCreateFromSelf(_ allocator: CFAllocator?) -> Unmanaged<CFTypeRef>?
@_silgen_name("SecTaskCopyValueForEntitlement")
private func SecTaskCopyValueForEntitlement(_ task: CFTypeRef,
                                            _ entitlement: NSString,
                                            _ error: UnsafeMutablePointer<CFError?>?) -> Unmanaged<CFTypeRef>?

func amGetEntitlementValue(_ key: NSString) -> ObjCBool {
    guard let secTask = SecTaskCreateFromSelf(nil)?.takeRetainedValue() else {
        return ObjCBool(false)
    }
    guard let value = SecTaskCopyValueForEntitlement(secTask, key, nil)?
        .takeRetainedValue() else {
        return ObjCBool(false)
    }
    let object = value as AnyObject
    let result = !(object is NSNumber) || (object as! NSNumber).boolValue
    return ObjCBool(result)
}

// Swift-side name for the module's callers: the old declaration lived
// in LauncherPreferences.h, which the Swift conversion deleted, and
// the @_cdecl above exports only the C symbol.
func getEntitlementValue(_ key: String) -> Bool {
    return amGetEntitlementValue(key as NSString).boolValue
}

@_cdecl("isJITEnabled")
func amIsJITEnabled(_ checkCSFlags: Bool) -> Bool {
    if !checkCSFlags && (amGetEntitlementValue("dynamic-codesigning").boolValue || isJailbroken) {
        return true
    }

    var flags: Int32 = 0
    csops(getpid(), 0, &flags, MemoryLayout<Int32>.size)
    if (flags & 0x10000000) == 0 { // CS_DEBUGGED (utils.h macro)
        return false
    }
    if !amDeviceHasJITFlags(JITFlags(rawValue: JIT_FLAG_FORCE_MIRRORED.rawValue | JIT_FLAG_HAS_TXM.rawValue)) {
        // Device below iOS 26 or without TXM is sufficient at this point
        return true
    }
    // Device with iOS 26+ and TXM requires a debugger attached for JIT script to bypass TXM restrictions
    return amJIT26IsLikelyDebuggerKeepAttached()
}

// MARK: - Links

// @_cdecl signatures must be C-representable, so Objective-C objects
// cross as Unmanaged<T> (identical pointer ABI) here and in the
// functions below. Parameters keep the original ARC convention:
// borrowed (+0), taken unretained, so no ownership is transferred.
// Object returns keep the +0 convention too: passRetained's +1 is
// handed straight to the autorelease pool, exactly as ARC returned
// it, so callers must not release it.
@_cdecl("openLink")
func amOpenLink(_ sender: Unmanaged<UIViewController>,
                _ link: Unmanaged<NSURL>) {
    let sender = sender.takeUnretainedValue()
    let link = link.takeUnretainedValue()
    if NSClassFromString("SFSafariViewController") == nil {
        let data = (link.absoluteString ?? "").data(using: .utf8)
        let filter = CIFilter(name: "CIQRCodeGenerator")
        filter?.setValue(data, forKey: "inputMessage")
        let image = filter?.outputImage.map {
            UIImage(ciImage: $0, scale: 1.0, orientation: .up)
        }
        UIGraphicsBeginImageContextWithOptions(CGSize(width: 300, height: 300), false, 0.0)
        let frame = CGRect(x: 0, y: 0, width: 300, height: 300)
        image?.draw(in: frame)
        let imageView = UIImageView(frame: frame)
        imageView.image = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()

        let alert = UIAlertController(title: nil,
                                      message: link.absoluteString,
                                      preferredStyle: .alert)

        let vc = UIViewController()
        vc.view = imageView
        alert.setValue(vc, forKey: "contentViewController")

        let doneAction = UIAlertAction(title: amLocalize("Done", nil) as String, style: .cancel, handler: nil)
        alert.addAction(doneAction)
        sender.present(alert, animated: true, completion: nil)
    } else {
        let vc = SFSafariViewController(url: link as URL)
        sender.present(vc, animated: true, completion: nil)
    }
}

// MARK: - JSON files

@_cdecl("parseJSONFromFile")
func amParseJSONFromFile(_ path: Unmanaged<NSString>)
    -> Unmanaged<NSMutableDictionary> {
    let path = path.takeUnretainedValue()
    var error: NSError?
    let content: String?
    do {
        content = try String(contentsOfFile: path as String, encoding: .utf8)
    } catch let readError as NSError {
        error = readError
        content = nil
    }
    guard let content = content else {
        NSLog("[ParseJSON] Error: could not read %@: %@", path, error?.localizedDescription ?? "(null)")
        return Unmanaged.passRetained(
            NSMutableDictionary(dictionary: ["NSErrorObject": error as Any])
        ).autorelease()
    }

    let data = content.data(using: .utf8) ?? Data()
    var dict: NSMutableDictionary?
    do {
        dict = try JSONSerialization.jsonObject(with: data, options: .mutableContainers) as? NSMutableDictionary
    } catch let parseError as NSError {
        error = parseError
    }
    if let error = error {
        NSLog("[ParseJSON] Error: could not parse JSON: %@", error.localizedDescription)
        return Unmanaged.passRetained(
            NSMutableDictionary(dictionary: ["NSErrorObject": error])
        ).autorelease()
    }
    return Unmanaged.passRetained(dict ?? NSMutableDictionary()).autorelease()
}

@_cdecl("saveJSONToFile")
func amSaveJSONToFile(_ dict: Unmanaged<NSDictionary>,
                      _ path: Unmanaged<NSString>) -> Unmanaged<NSError>? {
    let dict = dict.takeUnretainedValue()
    let path = path.takeUnretainedValue()
    // TODO: handle rename
    let jsonData: Data
    do {
        jsonData = try JSONSerialization.data(withJSONObject: dict, options: .prettyPrinted)
    } catch let error as NSError {
        return Unmanaged.passRetained(error).autorelease()
    }
    do {
        try jsonData.write(to: URL(fileURLWithPath: path as String), options: .atomic)
    } catch let error as NSError {
        return Unmanaged.passRetained(error).autorelease()
    }
    return nil
}

// MARK: - Localization

func amLocalize(_ key: NSString, _ comment: NSString?) -> NSString {
    var value = NSLocalizedString(key as String, comment: "")
    if Locale.preferredLanguages.first != "en" && value == key as String {
        if let path = Bundle.main.path(forResource: "en", ofType: "lproj"),
           let languageBundle = Bundle(path: path) {
            value = languageBundle.localizedString(forKey: key as String, value: nil, table: nil)
        }

        if value == key as String,
           let uiKitBundle = Bundle(identifier: "com.apple.UIKit") {
            value = uiKitBundle.localizedString(forKey: key as String, value: nil, table: nil)
        }
    }

    return value as NSString
}

func localize(_ key: String?, _ comment: String?) -> String {
    guard let key else { return "" }
    return amLocalize(key as NSString, comment as NSString?) as String
}

// MARK: - Math / display

@_cdecl("MathUtils_dist")
func amMathUtilsDist(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) -> CGFloat {
    let x = x2 - x1
    let y = y2 - y1
    return CGFloat(hypot(Double(x), Double(y)))
}

// Ported from https://www.arduino.cc/reference/en/language/functions/math/map/
@_cdecl("MathUtils_map")
func amMathUtilsMap(_ x: CGFloat, _ inMin: CGFloat, _ inMax: CGFloat,
                    _ outMin: CGFloat, _ outMax: CGFloat) -> CGFloat {
    return (x - inMin) * (outMax - outMin) / (inMax - inMin) + outMin
}

@_cdecl("dpToPx")
func amDpToPx(_ dp: CGFloat) -> CGFloat {
    let screenScale = UIScreen.main.scale
    return dp * screenScale
}

@_cdecl("pxToDp")
func amPxToDp(_ px: CGFloat) -> CGFloat {
    let screenScale = UIScreen.main.scale
    return px / screenScale
}

func setButtonPointerInteraction(_ button: UIButton) {
    amSetButtonPointerInteraction(button)
}

@_cdecl("setButtonPointerInteraction")
func amSetButtonPointerInteractionC(_ button: Unmanaged<UIButton>) {
    amSetButtonPointerInteraction(button.takeUnretainedValue())
}

func amSetButtonPointerInteraction(_ button: UIButton) {
    button.isPointerInteractionEnabled = true
    button.pointerStyleProvider = { button, proposedEffect, proposedShape in
        let preview = UITargetedPreview(view: button)
        // Same runtime lookup as the original (UIPointerStyle /
        // UIPointerHighlightEffect by name).
        let highlightEffectClass = NSClassFromString("UIPointerHighlightEffect") as? NSObject.Type
        let effect = highlightEffectClass?
            .perform(Selector(("effectWithPreview:")), with: preview)?
            .takeUnretainedValue() as? UIPointerEffect
        let styleClass = NSClassFromString("UIPointerStyle") as? NSObject.Type
        let style = styleClass?
            .perform(Selector(("styleWithEffect:shape:")), with: effect, with: proposedShape)?
            .takeUnretainedValue() as? UIPointerStyle
        return style
    }
}

// MARK: - JIT26 script channel
//
// The naked trampolines themselves stay in SwiftInterop.m (see header
// note); these two wrappers were plain C in utils.m.

@_cdecl("JIT26SendJITScript")
func amJIT26SendJITScript(_ script: Unmanaged<NSString>?) {
    guard let script = script?.takeUnretainedValue() else { return }
    (script as String).withCString { cString in
        // BreakSendJITScript reads len bytes from the UTF-8 C string;
        // NSString.length is UTF-16 code units, which truncates any
        // non-ASCII script.
        BreakSendJITScript(UnsafeMutablePointer(mutating: cString),
                           strlen(cString))
    }
}

func amJIT26IsLikelyDebuggerKeepAttached() -> Bool {
    // getppid() always return launchd PID (1) unless debugger is actively attached
    return getppid() != 1
}

// MARK: - Device JIT flags

func amDeviceCanCreateRXMap() -> Bool {
    // This is only guaranteed to be accurate when JIT is already enabled. Obviously this is only useful for vphone and similar internal environments where JIT is always enabled.
    let pageSize = getpagesize()
    let map = mmap(nil, Int(pageSize), PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0)
    guard let map, map != MAP_FAILED else { return false }
    map.assumingMemoryBound(to: UInt32.self).pointee = 0xFFFFFFFF
    let ret = mprotect(map, Int(pageSize), PROT_READ | PROT_EXEC)
    munmap(map, Int(pageSize))
    return ret == 0
}

func amDeviceHasTXMReal() -> Bool {
    guard let dir = opendir("/private/preboot") else {
        // /private/preboot is not accessible in 27.0 and 26.6?, fallback to speculation
        // MGGetSInt64Answer(CFStringRef question, SInt64 defaultValue)
        typealias MGGetSInt64AnswerFunc = @convention(c) (CFString, Int64) -> Int64
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "MGGetSInt64Answer") // RTLD_DEFAULT
        else { return false }
        let mgGetSInt64Answer = unsafeBitCast(symbol, to: MGGetSInt64AnswerFunc.self)
        let chipID = mgGetSInt64Answer("ChipID" as CFString, 0)
        switch chipID {
        case 0x8020: // A12
            return false
        case 0x8027: // A12X/Z
            return false
        case 0x8030: // A13
            fallthrough
        case 0x8101: // A14
            fallthrough
        case 0x8103: // M1
            if #available(iOS 27.0, *) { return true }
            return false
        default:
            if #available(iOS 19.0, *) { return true }
            return false
        }
    }
    // deterministically detect TXM for 17.0-26.5?
    var txmPath = ""
    while let entry = readdir(dir) {
        let name = withUnsafeBytes(of: entry.pointee.d_name) { raw -> String in
            let bytes = raw.bindMemory(to: CChar.self)
            return String(cString: bytes.baseAddress!)
        }
        if name.count == 96 {
            txmPath = "/private/preboot/\(name)/usr/standalone/firmware/FUD/Ap,TrustedExecutionMonitor.img4"
            break
        }
    }
    closedir(dir)
    return access(txmPath, F_OK) == 0
}

// Thin wrapper of DeviceHasJITFlags to respect overriden flag.
// __exported in the original; @_cdecl keeps the symbol global, and the
// executable links with -export_dynamic, so it stays exported.
@_cdecl("DeviceHasTXM")
func amDeviceHasTXM() -> Bool {
    return amDeviceHasJITFlags(JIT_FLAG_HAS_TXM)
}

private let jitFlagsLock = NSLock()
private var cachedJITFlags: JITFlags = JITFlags(rawValue: 0)
private var jitFlagsComputed = false

func amDeviceGetJITFlags(_ refresh: Bool) -> JITFlags {
    jitFlagsLock.lock()
    defer { jitFlagsLock.unlock() }
    // Original: refresh reset the dispatch_once token and recomputed
    // (into the same cachedFlags, without clearing it first).
    if refresh {
        jitFlagsComputed = false
    }
    if !jitFlagsComputed {
        jitFlagsComputed = true
        if let override = getenv("JIT_FLAGS") {
            let text = String(cString: override)
            if text.hasPrefix("0b") || text.hasPrefix("0B") {
                cachedJITFlags = JITFlags(rawValue: UInt32(strtoul(String(text.dropFirst(2)), nil, 2)))
            } else {
                cachedJITFlags = JITFlags(rawValue: UInt32(strtoul(text, nil, 0)))
            }
            NSLog("[JIT] Using overridden JIT flags: 0x%X", cachedJITFlags.rawValue)
            return cachedJITFlags
        }

        if #available(iOS 26.0, *) {
            cachedJITFlags = JITFlags(rawValue: cachedJITFlags.rawValue | JIT_FLAG_IS_IOS_26.rawValue)
            if !amDeviceCanCreateRXMap() {
                cachedJITFlags = JITFlags(rawValue: cachedJITFlags.rawValue | JIT_FLAG_FORCE_MIRRORED.rawValue)
            }
        }
        if amDeviceHasTXMReal() {
            cachedJITFlags = JITFlags(rawValue: cachedJITFlags.rawValue | JIT_FLAG_HAS_TXM.rawValue)
        }

        if refresh {
            NSLog("[JIT] Using computed JIT flags: 0x%X", cachedJITFlags.rawValue)
        }
    }
    return cachedJITFlags
}

func amDeviceHasJITFlags(_ flags: JITFlags) -> Bool {
    return (amDeviceGetJITFlags(false).rawValue & flags.rawValue) == flags.rawValue
}

// C entry points: @_cdecl functions cannot be called from Swift in the
// same file (wrong linkage), so the implementations above stay plain
// Swift and these wrappers export the C symbols.
@_cdecl("localize")
func amLocalizeC(_ key: Unmanaged<NSString>?,
                 _ comment: Unmanaged<NSString>?) -> Unmanaged<NSString> {
    guard let key = key else {
        return Unmanaged.passRetained("" as NSString).autorelease()
    }
    return Unmanaged.passRetained(
        amLocalize(key.takeUnretainedValue(),
                   comment?.takeUnretainedValue())
    ).autorelease()
}

@_cdecl("JIT26IsLikelyDebuggerKeepAttached")
func amJIT26IsLikelyDebuggerKeepAttachedC() -> Bool {
    return amJIT26IsLikelyDebuggerKeepAttached()
}

@_cdecl("DeviceGetJITFlags")
func amDeviceGetJITFlagsC(_ refresh: Bool) -> JITFlags {
    return amDeviceGetJITFlags(refresh)
}

@_cdecl("DeviceHasJITFlags")
func amDeviceHasJITFlagsC(_ flags: JITFlags) -> Bool {
    return amDeviceHasJITFlags(flags)
}

// NSString/ObjCBool are not C-representable in an @_cdecl signature.
// The raw pointer is the same one-pointer ABI as NSString*, and Int8
// is BOOL's signed-char ABI on arm64 (YES == 1, NO == 0). The key is
// borrowed from the caller exactly as before: takeUnretainedValue
// does not consume a retain, and the strong local it feeds is
// retained/released in balance around the call, so no ownership is
// transferred in either direction.
@_cdecl("getEntitlementValue")
func amGetEntitlementValueC(_ key: UnsafeRawPointer?) -> Int8 {
    guard let key else { return 0 }
    let keyString = Unmanaged<NSString>.fromOpaque(key).takeUnretainedValue()
    return amGetEntitlementValue(keyString).boolValue ? 1 : 0
}

@_cdecl("DeviceCanCreateRXMap")
func amDeviceCanCreateRXMapC() -> Bool {
    return amDeviceCanCreateRXMap()
}

@_cdecl("DeviceHasTXMReal")
func amDeviceHasTXMRealC() -> Bool {
    return amDeviceHasTXMReal()
}
