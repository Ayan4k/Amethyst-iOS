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
//  - currentVC/init_hookUIKitConstructor are declared in utils.h,
//    which stays in the bridging header, so the @_cdecl definitions
//    use different Swift names to avoid a redeclaration; Swift
//    callers keep using the imported declarations, which link here.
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

// The private selectors are reached through objc_msgSend / perform
// (not the UIKit+hook.h category declarations), with
// the exact argument types the header declared:
//   UIDevice  -_setActiveUserInterfaceIdiom:(NSInteger)
//   UIScreen  -_setUserInterfaceIdiom:(NSInteger)
//   UIDevice  -buildVersion -> NSString *
//   UIImage   -_imageWithSize:(CGSize) -> UIImage *
//   UIBarButtonItem -view -> UIView *
@_silgen_name("objc_msgSend")
private func amMsgSendSetIdiom(_ target: AnyObject, _ selector: Selector, _ idiom: Int)

// -_imageWithSize: returns an object, so it cannot go through an
// @_silgen_name objc_msgSend declaration (function type mismatch);
// call it through its IMP, same as the other _imageWithSize: callers.
private func amMsgSendImageWithSize(_ target: UIImage, _ selector: Selector,
                                    _ size: CGSize) -> UIImage? {
    typealias Fn = @convention(c) (AnyObject, Selector, CGSize) -> UIImage?
    guard target.responds(to: selector),
          let imp = target.method(for: selector) else { return nil }
    return unsafeBitCast(imp, to: Fn.self)(target, selector, size)
}

// UIPresentationControllerPresentationTransitionWillBeginNotification
// is declared `extern NSNotificationName const ...` in UIKit+hook.h,
// which the bridging header imports, so Swift sees it directly as a
// Notification.Name constant; no @_silgen_name var (not allowed on
// a var) and no guessed raw string are needed.

func swizzle(_ cls: AnyClass, _ originalAction: Selector, _ swizzledAction: Selector) {
    let originalMethod: Method = class_getInstanceMethod(cls, originalAction)!
    let swizzledMethod: Method = class_getInstanceMethod(cls, swizzledAction)!
    method_exchangeImplementations(originalMethod, swizzledMethod)
}

func swizzleClass(_ cls: AnyClass, _ originalAction: Selector, _ swizzledAction: Selector) {
    let originalMethod: Method = class_getClassMethod(cls, originalAction)!
    let swizzledMethod: Method = class_getClassMethod(cls, swizzledAction)!
    method_exchangeImplementations(originalMethod, swizzledMethod)
}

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

// C-symbol wrappers for the three functions above. Swift callers in
// this module call the plain Swift implementations; calling an
// @_cdecl function from Swift in the same module is the linkage
// failure the 122-129 builds hit, so the @_cdecl entry points get
// their own Swift names and forward.
//
// AnyClass/Selector are not C-representable in an @_cdecl signature.
// The class crosses as Unmanaged<AnyObject> (identical pointer ABI
// to Class), borrowed and taken unretained -- class objects are
// immortal, so no retain is taken or owed -- and is bit-cast back to
// AnyClass. A Selector is not an object and is not reference-counted
// (interned SEL pointers are immortal too), so it crosses as a raw
// pointer, the same one-pointer ABI as SEL, bit-cast back.
@_cdecl("swizzle")
func amSwizzle(_ cls: Unmanaged<AnyObject>,
               _ originalAction: UnsafeRawPointer,
               _ swizzledAction: UnsafeRawPointer) {
    swizzle(unsafeBitCast(cls.takeUnretainedValue(), to: AnyClass.self),
            unsafeBitCast(originalAction, to: Selector.self),
            unsafeBitCast(swizzledAction, to: Selector.self))
}

@_cdecl("swizzleClass")
func amSwizzleClass(_ cls: Unmanaged<AnyObject>,
                    _ originalAction: UnsafeRawPointer,
                    _ swizzledAction: UnsafeRawPointer) {
    swizzleClass(unsafeBitCast(cls.takeUnretainedValue(), to: AnyClass.self),
                 unsafeBitCast(originalAction, to: Selector.self),
                 unsafeBitCast(swizzledAction, to: Selector.self))
}

@_cdecl("swizzleUIImageMethod")
func amSwizzleUIImageMethod(_ originalAction: UnsafeRawPointer,
                            _ swizzledAction: UnsafeRawPointer) {
    swizzleUIImageMethod(unsafeBitCast(originalAction, to: Selector.self),
                         unsafeBitCast(swizzledAction, to: Selector.self))
}

// class_setSuperclass is deprecated and may not be imported into
// Swift; declare it under a private name with the exact C symbol.
@_silgen_name("class_setSuperclass")
private func amClassSetSuperclass(_ cls: AnyClass?, _ newSuper: AnyClass?) -> AnyClass?

// utils.h declares init_hookUIKitConstructor(); see header note.
//
// Test build 135: swift-frontend crashed (signal 11, IRGen) in this
// function, so it is split into small plain-Swift steps with plain
// NSSelectorFromString selectors (no #selector(getter:)/#selector
// expressions, no ternary) and the @_cdecl entry point is a thin
// wrapper that only forwards. Same calls, same order, same result.
private func amHookSetIdiom() {
    let device: UIDevice = UIDevice.current
    var idiom: UIUserInterfaceIdiom = device.userInterfaceIdiom
    if getPrefBool("debug.debug_ipad_ui") {
        idiom = UIUserInterfaceIdiom.pad
    }
    let rawIdiom: Int = idiom.rawValue
    amMsgSendSetIdiom(device, NSSelectorFromString("_setActiveUserInterfaceIdiom:"), rawIdiom)
    amMsgSendSetIdiom(UIScreen.main, NSSelectorFromString("_setUserInterfaceIdiom:"), rawIdiom)
}

private func amHookSwizzleImageView() {
    swizzle(UIImageView.self, NSSelectorFromString("setImage:"),
            NSSelectorFromString("hook_setImage:"))
}

private func amHookSwizzleImage() {
    // Add this line to swizzle the _imageWithSize: method
    swizzleUIImageMethod(NSSelectorFromString("_imageWithSize:"),
                         NSSelectorFromString("hook_imageWithSize:"))
}

private func amHookSwizzlePointer() {
    let idiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom
    if idiom == UIUserInterfaceIdiom.phone {
        swizzle(UIPointerInteraction.self,
                NSSelectorFromString("_updateInteractionIsEnabled"),
                NSSelectorFromString("hook__updateInteractionIsEnabled"))
    }
}

private func amHookSwizzleTraitCollection() {
    // See the header note: category overrides in the original.
    swizzle(UITraitCollection.self, NSSelectorFromString("horizontalSizeClass"),
            NSSelectorFromString("hook_horizontalSizeClass"))
    swizzle(UITraitCollection.self, NSSelectorFromString("verticalSizeClass"),
            NSSelectorFromString("hook_verticalSizeClass"))
}

private func amHookSwizzleTV() {
    let idiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom
    if idiom != UIUserInterfaceIdiom.tv {
        return
    }
    if idiom == UIUserInterfaceIdiom.pad {
        // If you are about to test iPadOS idiom on tvOS, there's no better way for this
        _ = amClassSetSuperclass(NSClassFromString("UITableConstants_Pad"),
                                 NSClassFromString("UITableConstants_TV"))
    }
    swizzle(UINavigationController.self, NSSelectorFromString("toolbar"),
            NSSelectorFromString("hook_toolbar"))
    swizzle(UINavigationController.self, NSSelectorFromString("setToolbar:"),
            NSSelectorFromString("hook_setToolbar:"))
    swizzleClass(UISwitch.self, NSSelectorFromString("visualElementForTraitCollection:"),
                 NSSelectorFromString("hook_visualElementForTraitCollection:"))
}

private func amInitHookUIKitConstructorImpl() {
    amHookSetIdiom()
    amHookSwizzleImageView()
    amHookSwizzlePointer()
    amHookSwizzleImage()
    amHookSwizzleTraitCollection()
    amHookSwizzleTV()
}

@_cdecl("init_hookUIKitConstructor")
func amInitHookUIKitConstructor() {
    amInitHookUIKitConstructorImpl()
}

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
                amMsgSendImageWithSize($0, Selector(("_imageWithSize:")), frame.size)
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
