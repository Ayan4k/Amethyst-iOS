//
//  UIKit+hook.swift
//  Amethyst
//
//  Swift conversion of UIKit+hook.h/.m (the implementation; the
//  header's private-interface declarations stay). Same C symbols
//  (via @_cdecl), category selectors, strings and behaviour.
//
//  The bridging header must expose LauncherPreferences.h, utils.h and
//  a slimmed UIKit+hook.h keeping ONLY the private declarations this
//  file and the UI call: the private categories (UIDevice
//  buildVersion/_setActiveUserInterfaceIdiom:, UIScreen
//  _setUserInterfaceIdiom:, UIImage _imageWithSize:, UIBarButtonItem
//  view, UISegmentedControl _uiktest_labelsWithState:, UITextField
//  nonEditingLinebreakMode, UIPointerInteraction drivers/driver,
//  UIPopoverPresentationController _isDismissing,
//  UIContextMenuInteraction _presentMenuAtLocation:,
//  _UIContextMenuStyle, _UIPointerInteractionDriver), the weak-imported
//  _UISolariumEnabled and
//  UIPresentationControllerPresentationTransitionWillBeginNotification.
//  It must NOT declare the categories implemented below (UIDevice
//  completeOSVersion, UIImageView isSizeFixed, UIImage
//  hook_imageWithSize:, UIBarButtonItem buttonGlassView, UIWindow
//  mainWindow/externalWindow) or the mainWindow/externalWindow
//  globals, which are defined here.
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
//  - currentVC/init_hookUIKitConstructor are declared in utils.h,
//    which stays in the bridging header, so the @_cdecl definitions
//    use different Swift names to avoid a redeclaration; Swift
//    callers keep using the imported declarations, which link here.
//

import Foundation
import ObjectiveC
import UIKit

@_silgen_name("mainWindow") weak var mainWindow: UIWindow?
@_silgen_name("externalWindow") weak var externalWindow: UIWindow?

@_cdecl("swizzle")
func swizzle(_ cls: AnyClass, _ originalAction: Selector, _ swizzledAction: Selector) {
    method_exchangeImplementations(class_getInstanceMethod(cls, originalAction)!,
                                   class_getInstanceMethod(cls, swizzledAction)!)
}

@_cdecl("swizzleClass")
func swizzleClass(_ cls: AnyClass, _ originalAction: Selector, _ swizzledAction: Selector) {
    method_exchangeImplementations(class_getClassMethod(cls, originalAction)!,
                                   class_getClassMethod(cls, swizzledAction)!)
}

@_cdecl("swizzleUIImageMethod")
func swizzleUIImageMethod(_ originalAction: Selector, _ swizzledAction: Selector) {
    let cls: AnyClass = UIImage.self
    let originalMethod = class_getInstanceMethod(cls, originalAction)
    let swizzledMethod = class_getInstanceMethod(cls, swizzledAction)

    if let originalMethod = originalMethod, let swizzledMethod = swizzledMethod {
        method_exchangeImplementations(originalMethod, swizzledMethod)
    } else {
        NSLog("[UIKit+hook] Warning: Could not swizzle UIImage methods (%@ and %@)",
              NSStringFromSelector(originalAction),
              NSStringFromSelector(swizzledAction))
    }
}

// class_setSuperclass is deprecated and may not be imported into
// Swift; declare it under a private name with the exact C symbol.
@_silgen_name("class_setSuperclass")
private func amClassSetSuperclass(_ cls: AnyClass?, _ newSuper: AnyClass?) -> AnyClass?

// utils.h declares init_hookUIKitConstructor(); see header note.
@_cdecl("init_hookUIKitConstructor")
func amInitHookUIKitConstructor() {
    let idiom: UIUserInterfaceIdiom = getPrefBool("debug.debug_ipad_ui")
        ? .pad : UIDevice.current.userInterfaceIdiom
    UIDevice.current._setActiveUserInterfaceIdiom(idiom.rawValue)
    UIScreen.main._setUserInterfaceIdiom(idiom.rawValue)

    swizzle(UIImageView.self, #selector(setter: UIImageView.image),
            #selector(UIImageView.hook_setImage(_:)))
    if UIDevice.current.userInterfaceIdiom == .phone {
        swizzle(UIPointerInteraction.self, Selector(("_updateInteractionIsEnabled")),
                #selector(UIPointerInteraction.hook__updateInteractionIsEnabled))
    }

    // Add this line to swizzle the _imageWithSize: method
    swizzleUIImageMethod(NSSelectorFromString("_imageWithSize:"),
                         #selector(UIImage.hook_imageWithSize(_:)))

    // See the header note: category overrides in the original.
    swizzle(UITraitCollection.self, #selector(getter: UITraitCollection.horizontalSizeClass),
            #selector(UITraitCollection.hook_horizontalSizeClass))
    swizzle(UITraitCollection.self, #selector(getter: UITraitCollection.verticalSizeClass),
            #selector(UITraitCollection.hook_verticalSizeClass))

    if UIDevice.current.userInterfaceIdiom == .tv {
        if UIDevice.current.userInterfaceIdiom == .pad {
            // If you are about to test iPadOS idiom on tvOS, there's no better way for this
            _ = amClassSetSuperclass(NSClassFromString("UITableConstants_Pad"),
                                     NSClassFromString("UITableConstants_TV"))
        }
        swizzle(UINavigationController.self, Selector(("toolbar")),
                #selector(UINavigationController.hook_toolbar))
        swizzle(UINavigationController.self, Selector(("setToolbar:")),
                #selector(UINavigationController.hook_setToolbar(_:)))
        swizzleClass(UISwitch.self, Selector(("visualElementForTraitCollection:")),
                     #selector(UISwitch.hook_visualElement(forTraitCollection:)))
    }
}

extension UIBarButtonItem {
    @objc var buttonGlassView: UIView? {
        return view?.superview?.superview?.superview?.superview
    }
}

extension UIDevice {
    @objc var completeOSVersion: String {
        return "\(systemName) \(systemVersion) (\(buildVersion()))"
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
            let resizedImage = image?._image(withSize: frame.size)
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
        let enabled = self.enabled // && view.traitCollection.userInterfaceIdiom == .pad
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
                    name: UIPresentationControllerPresentationTransitionWillBeginNotification,
                    object: nil)
                observingPresentationNotification.pointee = false
            }
        }
    }
}

// utils.h declares currentVC(); see header note.
@_cdecl("currentVC")
func amCurrentVC() -> UIViewController? {
    return UIWindow.mainWindow?.visibleViewController
}
