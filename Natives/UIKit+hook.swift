//
//  UIKit+hook.swift
//  Amethyst
//
//  Swift conversion of UIKit+hook.h/.m (the implementation; the
//  header's private-interface declarations stay). Same C symbols
//  (via @_cdecl), category selectors, strings and behaviour.
//
//  The bridging header imports UIKit+hook.h slimmed to the private
//  UIKit declarations only (it does not redeclare the categories
//  implemented below: UIDevice completeOSVersion, UIImageView
//  isSizeFixed, UIImage hook_imageWithSize:, UIBarButtonItem
//  buttonGlassView, UIWindow mainWindow/externalWindow). The
//  private selectors below are still reached through
//  objc_msgSend/perform/KVC; the presentation notification comes
//  from that header's extern NSNotificationName declaration.
//
//  Forced differences:
//  - UITraitCollection horizontal/verticalSizeClass were overridden
//    by a category (duplicate-method resolution is undefined in
//    Objective-C; in practice the category won). A Swift extension
//    cannot override, so hook_ versions are swizzled in from
//    init_hookUIKitConstructor instead: same result after that call
//    (main.m calls it during pre-init), deterministic instead of
//    load-order dependent.
//  - Associated-object keys were @selector(...) in the original;
//    Swift cannot form that pointer, so file-private key addresses
//    are used. All readers/writers go through the accessors below,
//    nothing else looked the objects up by selector key.
//  - currentVC is declared in utils.h, which stays in the bridging
//    header, so the @_cdecl definition uses a different Swift name
//    to avoid a redeclaration; Swift callers keep using the imported
//    declaration, which links here. init_hookUIKitConstructor is
//    implemented in SwiftInterop.c (see below).
//

import Foundation
import ObjectiveC
import UIKit

// Swift-only globals (SceneDelegate/SceneExternalDelegate write
// them, Swift reads them; the C bridges reach the windows through
// the @objc UIWindow.mainWindow/externalWindow class properties
// below, not through C symbols), so plain weak Swift globals --
// which also keep the original __weak zeroing semantics.
weak var mainWindow: UIWindow? = nil
weak var externalWindow: UIWindow? = nil

// The private selectors below are reached through perform/KVC.
// _imageWithSize: goes through ameImageWithSize in SwiftInterop.c
// (declared in SwiftInterop.h): the @_silgen_name("objc_msgSend")
// declaration that used to live here crashed swift-frontend in
// IRGen (Test builds 135/136), so no objc_msgSend silgen_name and
// no @convention(c) IMP cast remain in this file.

// UIPresentationControllerPresentationTransitionWillBeginNotification
// is declared `extern NSNotificationName const ...` in UIKit+hook.h,
// which the bridging header imports, so Swift sees it directly as a
// Notification.Name constant; no @_silgen_name var (not allowed on
// a var) and no guessed raw string are needed.

// swizzle/swizzleClass/swizzleUIImageMethod and
// init_hookUIKitConstructor live in SwiftInterop.c now (same C
// symbols, same calls, same order): swift-frontend crashed in
// IRGen on the Swift versions in Test builds 135 and 136, first in
// the whole constructor, then in amHookSetIdiom after splitting it
// into small steps, so the whole constructor moved to C.

extension UIBarButtonItem {
    @objc var buttonGlassView: UIView? {
        // Private -[UIBarButtonItem view] (declared in UIKit+hook.h).
        let itemView = perform(Selector(("view")))?.takeUnretainedValue() as? UIView
        return itemView?.superview?.superview?.superview?.superview
    }
}

extension UIDevice {
    @objc var completeOSVersion: String {
        // Private -[UIDevice buildVersion] (declared in UIKit+hook.h).
        let build = perform(Selector(("buildVersion")))?.takeUnretainedValue() as? String ?? ""
        return "\(systemName) \(systemVersion) (\(build))"
    }
}

// Patch: emulate scaleToFill for table views
private var isSizeFixedKey: UInt8 = 0

extension UIImageView {
    @objc var isSizeFixed: Bool {
        get {
            return (objc_getAssociatedObject(self, &isSizeFixedKey) as? NSNumber)?.boolValue ?? false
        }
        set {
            objc_setAssociatedObject(self, &isSizeFixedKey, NSNumber(value: newValue),
                                     .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    @objc(hook_setImage:)
    func hook_setImage(_ image: UIImage?) {
        // After swizzling, hook_setImage: is the original setImage:.
        // Go through perform so the call is an objc_msgSend and
        // cannot be devirtualized into a direct Swift call (which
        // would recurse into this method instead).
        if isSizeFixed {
            // Private -[UIImage _imageWithSize:] (UIKit+hook.h);
            // perform cannot pass the CGSize argument.
            let resizedImage = image.flatMap {
                ameImageWithSize($0, frame.size)
            }
            _ = perform(Selector(("hook_setImage:")), with: resizedImage)
        } else {
            _ = perform(Selector(("hook_setImage:")), with: image)
        }
    }
}

// Implementation of UIImage hook for proper sizing across iOS versions
extension UIImage {
    @objc(hook_imageWithSize:)
    func hook_imageWithSize(_ size: CGSize) -> UIImage {
        if self.size == size {
            return self
        }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = scale
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let newImage = renderer.image { _ in
            // Calculate proper proportions
            let widthRatio = size.width / self.size.width
            let heightRatio = size.height / self.size.height
            let ratio = min(widthRatio, heightRatio)

            let newWidth = self.size.width * ratio
            let newHeight = self.size.height * ratio

            // Center the image
            let x = (size.width - newWidth) / 2
            let y = (size.height - newHeight) / 2

            self.draw(in: CGRect(x: x, y: y, width: newWidth, height: newHeight))
        }

        return newImage.withRenderingMode(renderingMode)
    }
}

// Patch: unimplemented get/set UIToolbar functions on tvOS
private var toolbarKey: UInt8 = 0

extension UINavigationController {
    @objc func hook_toolbar() -> UIToolbar {
        if let toolbar = objc_getAssociatedObject(self, &toolbarKey) as? UIToolbar {
            return toolbar
        }
        let toolbar = UIToolbar(frame: CGRect(x: view.bounds.origin.x,
                                              y: view.bounds.size.height - 100,
                                              width: view.bounds.size.width, height: 100))
        toolbar.autoresizingMask = [.flexibleTopMargin, .flexibleWidth]
        toolbar.backgroundColor = .systemBackground
        objc_setAssociatedObject(self, &toolbarKey, toolbar, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        _ = perform(Selector(("_configureToolbar")))
        return toolbar
    }

    @objc(hook_setToolbar:)
    func hook_setToolbar(_ toolbar: UIToolbar?) {
        objc_setAssociatedObject(self, &toolbarKey, toolbar, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}

// Patch: UISwitch crashes if platform == tvOS
extension UISwitch {
    @objc(hook_visualElementForTraitCollection:)
    class func hook_visualElement(forTraitCollection collection: UITraitCollection) -> AnyObject? {
        // After swizzling, hook_visualElementForTraitCollection: is
        // the original class method; perform forces objc_msgSend
        // (see hook_setImage:).
        if collection.userInterfaceIdiom == .tv {
            let override = UITraitCollection(userInterfaceIdiom: .pad)
            let new = UITraitCollection(traitsFrom: [collection, override])
            return perform(Selector(("hook_visualElementForTraitCollection:")), with: new)?
                .takeUnretainedValue()
        }
        return perform(Selector(("hook_visualElementForTraitCollection:")), with: collection)?
            .takeUnretainedValue()
    }
}

extension UITraitCollection {
    @objc var hook_horizontalSizeClass: UIUserInterfaceSizeClass {
        return .regular
    }

    @objc var hook_verticalSizeClass: UIUserInterfaceSizeClass {
        return .regular
    }
}

extension UIWindow {
    @objc class var mainWindow: UIWindow? {
        return AmethystMainWindowGlobal
    }

    @objc class var externalWindow: UIWindow? {
        return AmethystExternalWindowGlobal
    }

    @objc var visibleViewController: UIViewController? {
        var current = rootViewController
        while let presented = current?.presentedViewController {
            if presented is UIAlertController ||
                (NSClassFromString("UIInputWindowController").map { presented.isKind(of: $0) } ?? false) {
                break
            }
            current = presented
        }
        if current is UINavigationController {
            return (rootViewController as? UINavigationController)?.visibleViewController
        } else {
            return current
        }
    }
}

// The globals above cannot be referenced as plain `mainWindow` inside
// the UIWindow extension (the class property shadows them).
private var AmethystMainWindowGlobal: UIWindow? { mainWindow }
private var AmethystExternalWindowGlobal: UIWindow? { externalWindow }

// This forces the navigation bar to keep its height (44dp) in landscape
extension UINavigationBar {
    @objc func forceFullHeightInLandscape() -> Bool {
        return true
        //UIScreen.main.traitCollection.userInterfaceIdiom == .phone
    }
}

// Patch: allow UIHoverGestureRecognizer on iPhone
// from TrollPad (https://github.com/khanhduytran0/TrollPad/commit/8eab1b20315e73ed7d5319ff0833564fe2819b30#diff-98dd369a9e94e4f3a4b45dc0288b6b5ec666b35eae93c9cde4375921cbb20e48)
// static ptrdiff_t ivarOff inside hook__updateInteractionIsEnabled.
private var observingPresentationNotificationIvarOff: Int = 0

extension UIPointerInteraction {
    @objc func hook__updateInteractionIsEnabled() {
        let view = self.view
        let enabled = self.isEnabled // && view.traitCollection.userInterfaceIdiom == .pad
        if responds(to: Selector(("drivers"))) {
            for driver in (value(forKey: "drivers") as? [NSObject]) ?? [] {
                driver.setValue(enabled ? view : nil, forKey: "view")
            }
        } else {
            (value(forKey: "driver") as? NSObject)?.setValue(enabled ? view : nil, forKey: "view")
        }
        // to keep it fast, ivar offset is cached for later direct access
        if observingPresentationNotificationIvarOff == 0 {
            if let ivar = class_getInstanceVariable(type(of: self),
                                                    "_observingPresentationNotification") {
                observingPresentationNotificationIvarOff = ivar_getOffset(ivar)
            }
        }

        // The original dereferenced self+ivarOff unconditionally; if
        // the ivar is absent (offset stays 0) that wrote over the isa
        // pointer, so that case is skipped here.
        if observingPresentationNotificationIvarOff != 0 {
            let observingPresentationNotification = Unmanaged.passUnretained(self).toOpaque()
                .advanced(by: observingPresentationNotificationIvarOff)
                .assumingMemoryBound(to: Bool.self)
            if !enabled && observingPresentationNotification.pointee {
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSNotification.Name.UIPresentationControllerPresentationTransitionWillBegin,
                    object: nil)
                observingPresentationNotification.pointee = false
            }
        }
    }
}

// utils.h declares currentVC(); see header note.
// UIViewController? is not C-representable in an @_cdecl signature;
// the raw pointer is the same one-pointer ABI as UIViewController*.
// Ownership matches the ARC convention of that header declaration
// (a non-Create/Copy/New return is autoreleased, the caller does not
// own it): passRetained's +1 is handed straight to the autorelease
// pool, so the caller receives an autoreleased pointer it must
// retain itself if it keeps it -- neither a +1 leak from a bare
// passRetained nor a dangling borrow from passUnretained if the
// window hierarchy drops the controller before the pool drains.
@_cdecl("currentVC")
func amCurrentVC() -> UnsafeRawPointer? {
    guard let viewController = UIWindow.mainWindow?.visibleViewController else {
        return nil
    }
    // toOpaque() is an UnsafeMutableRawPointer; the declared return
    // type is UnsafeRawPointer?, so convert explicitly.
    return UnsafeRawPointer(
        Unmanaged.passRetained(viewController).autorelease().toOpaque())
}
