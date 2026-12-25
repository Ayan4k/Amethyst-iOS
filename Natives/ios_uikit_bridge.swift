//
//  ios_uikit_bridge.swift
//  Amethyst
//
//  Swift conversion of ios_uikit_bridge.h/.m (the implementation).
//  Same C symbols (via @_cdecl), JNI entry-point symbol, strings,
//  constants and behaviour; no redesign.
//
//  The bridging header must expose authenticator/BaseAuthenticator.h,
//  LauncherPreferences.h and utils.h (localize, currentVC). It must
//  NOT import ios_uikit_bridge.h: the C functions it declares are
//  defined below with @_cdecl and a bridging declaration of the same
//  name would collide. Remaining Objective-C callers keep importing
//  ios_uikit_bridge.h themselves, with two fixes needed there:
//  `UIViewController *tmpRootVC;` must become `extern` (the
//  definition is below), and UIKit_accessClipboard's third parameter
//  is declared jstring in the header but defined/used as jbyteArray
//  (input_bridge_v3.m passes a byte array); the header should say
//  jbyteArray to match this definition.
//
//  AWTInputBridge_sendKey is only declared in ios_uikit_bridge.h; it
//  is defined in JavaGUIViewController.swift, not here.
//

import Darwin
import Foundation
import ObjectiveC
import UIKit

// CLIPBOARD_COPY / CLIPBOARD_PASTE from ios_uikit_bridge.h.
private let CLIPBOARD_COPY: Int32 = 2000
private let CLIPBOARD_PASTE: Int32 = 2001

@_silgen_name("tmpRootVC") var tmpRootVC: UIViewController?

// Associated-object key for the alert's window; the original used
// @selector(alertWindow), which Swift cannot form as a pointer. The
// object is only kept alive by this association, never looked up.
private var alertWindowKey: UInt8 = 0

@_cdecl("internal_showDialog")
func internal_showDialog(_ title: NSString, _ message: NSString) {
    NSLog("[UI] Dialog shown: %@: %@", title, message)

    let alert = UIAlertController(title: title as String,
                                  message: message as String,
                                  preferredStyle: .alert)
    //text.dataDetectorTypes = UIDataDetectorTypeLink;
    let okAction = UIAlertAction(title: localize("OK", nil), style: .default, handler: nil)
    alert.addAction(okAction)

    let alertWindow = UIWindow(windowScene: UIWindow.mainWindow!.windowScene!)
    alertWindow.frame = UIScreen.main.bounds
    alertWindow.rootViewController = UIViewController()
    alertWindow.windowLevel = UIWindow.Level(rawValue: 1000)
    alertWindow.makeKeyAndVisible()
    objc_setAssociatedObject(alert, &alertWindowKey, alertWindow,
                             .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

    alertWindow.rootViewController?.present(alert, animated: true, completion: nil)
}

@_cdecl("showDialog")
func showDialog(_ title: NSString, _ message: NSString) {
    DispatchQueue.main.async {
        internal_showDialog(title, message)
    }
}

@_cdecl("Java_net_kdt_pojavlaunch_uikit_UIKit_showError")
func Java_net_kdt_pojavlaunch_uikit_UIKit_showError(
    _ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
    _ clazz: UnsafeMutableRawPointer?,
    _ title: UnsafeMutableRawPointer?, _ message: UnsafeMutableRawPointer?,
    _ exitIfOk: UInt8) {
    func stringFromJNI(_ jstring: UnsafeMutableRawPointer?) -> String {
        guard let jstring = jstring, let env = env, let table = env.pointee,
              let utf8 = table.pointee.GetStringUTFChars?(env, jstring, nil) else {
            return ""
        }
        let string = String(cString: utf8)
        table.pointee.ReleaseStringUTFChars?(env, jstring, utf8)
        return string
    }
    let titleString = stringFromJNI(title)
    let messageString = stringFromJNI(message)

    if SurfaceViewController.isRunning {
        NSLog("%@\n%@", titleString, messageString)
        _ = PLLogOutputView.handleExitCode(1)
        return
    }

    DispatchQueue.main.async {
        let alert = UIAlertController(title: titleString, message: messageString,
                                      preferredStyle: .alert)
        let style = NSMutableParagraphStyle()
        style.alignment = .left

        let atrStr = NSMutableAttributedString(
            string: messageString,
            attributes: [.paragraphStyle: style,
                         .font: UIFont.systemFont(ofSize: 13.0)])

        alert.setValue(atrStr, forKey: "attributedMessage")

        let okAction = UIAlertAction(title: "OK", style: .default) { _ in
            if exitIfOk == 1 /* JNI_TRUE */ {
                exit(-1)
            }
        }
        alert.addAction(okAction)

        let copyAction = UIAlertAction(title: "Copy", style: .default) { _ in
            UIPasteboard.general.string = messageString
            if exitIfOk == 1 /* JNI_TRUE */ {
                exit(-1)
            }
        }
        alert.addAction(copyAction)

        currentVC()?.present(alert, animated: true, completion: nil)
    }
}

@_cdecl("UIKit_accessClipboard")
func UIKit_accessClipboard(
    _ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
    _ action: Int32,
    _ copySrc: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let env = env, let table = env.pointee else { return nil }
    if action == CLIPBOARD_PASTE {
        // paste request
        if UIPasteboard.general.hasStrings {
            return (UIPasteboard.general.string ?? "").withCString {
                table.pointee.NewStringUTF?(env, $0)
            }
        } else {
            return "".withCString {
                table.pointee.NewStringUTF?(env, $0)
            }
        }
    } else if action == CLIPBOARD_COPY {
        // copy request; copySrc is a jbyteArray whose bytes the
        // original read as a NUL-terminated C string.
        if let copySrc = copySrc,
           let copySrcC = table.pointee.GetByteArrayElements?(env, copySrc, nil) {
            UIPasteboard.general.string = String(cString: copySrcC)
            table.pointee.ReleaseByteArrayElements?(env, copySrc, copySrcC, 0)
        }
        return nil
    } else {
        // unknown request
        NSLog("Warning: unknown clipboard action: %x", UInt32(bitPattern: action))
        return nil
    }
}

@_cdecl("UIKit_launchMinecraftSurfaceVC")
func UIKit_launchMinecraftSurfaceVC(_ window: UIWindow?, _ metadata: NSDictionary?) {
    // Leave this pref, might be useful later for launching with Quick Actions/Shortcuts/URL Scheme
    //setPrefObject("internal_launch_on_boot", getPreference("restart_before_launch"))
    setPrefObject("internal.selected_account",
                  BaseAuthenticator.current.authData["username"])
    DispatchQueue.main.async {
        tmpRootVC = window?.rootViewController
        UIView.animate(withDuration: 0.2, animations: {
            window?.alpha = 0
        }, completion: { _ in
            window?.resignKey()
            window?.alpha = 1
            window?.rootViewController = SurfaceViewController(metadata: metadata)
            window?.makeKeyAndVisible()
        })
    }
}

@_cdecl("UIKit_returnToSplitView")
func UIKit_returnToSplitView() {
    // Researching memory-safe ways to return from SurfaceViewController to the split view
    // so that the app doesn't close when quitting the game (similar behaviour to Android)
    DispatchQueue.main.async {
        guard let window = UIWindow.mainWindow else { return }

        // Return from JavaGUIViewController
        if window.rootViewController is LauncherSplitViewController {
            currentVC()?.dismiss(animated: true, completion: nil)
            return
        }

        // Return from SurfaceViewController
        UIView.animate(withDuration: 0.2, animations: {
            window.alpha = 0
        }, completion: { _ in
            window.resignKey()
            window.alpha = 1
            if let tmpRootVC = tmpRootVC {
                window.rootViewController = tmpRootVC
                // Assign the global, not the shadowed local.
                AmethystTmpRootVC = nil
            } else {
                window.rootViewController = LauncherSplitViewController(style: .doubleColumn)
            }
            window.makeKeyAndVisible()
        })
    }
}

// See UIKit_returnToSplitView: assigning the global from inside the
// closure where a local of the same name is bound.
private var AmethystTmpRootVC: UIViewController? {
    get { tmpRootVC }
    set { tmpRootVC = newValue }
}

@_cdecl("launchInitialViewController")
func launchInitialViewController(_ window: UIWindow?) {
    // Already showing the launcher (scene reconnect on reopen from
    // LiveContainer): keep the existing hierarchy instead of stacking
    // a fresh copy of the whole UI over it.
    if window?.rootViewController is LauncherSplitViewController {
        return
    }
    window?.rootViewController = LauncherSplitViewController(style: .doubleColumn)
    // #if 0 in the original:
    // if getPrefBool("internal.internal_launch_on_boot") {
    //     window?.rootViewController = SurfaceViewController()
    // } else {
    //     window?.rootViewController = LauncherSplitViewController(style: .doubleColumn)
    // }
}
