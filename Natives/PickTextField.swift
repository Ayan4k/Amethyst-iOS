import UIKit
import Darwin

// Converted from PickTextField.h/.m (Objective-C) to Swift/UIKit,
// preserving layout, behaviour, ordering, strings and constants exactly.
// Assumes the bridging header exposes the existing core headers.

@objc(PickViewController)
class PickViewController: UIViewController {
    // Declared `assign` in the original.
    weak var textField: UITextField!

    override func loadView() {
        super.loadView()
        if let accessoryView = textField.inputAccessoryView {
            view.addSubview(accessoryView)
        }
        if let inputView = textField.inputView {
            view.addSubview(inputView)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let frame = CGRect(
            x: view.safeAreaInsets.left,
            y: view.safeAreaInsets.top,
            width: min(view.frame.size.width - view.safeAreaInsets.right, preferredContentSize.width),
            height: min(view.frame.size.height - view.safeAreaInsets.bottom, preferredContentSize.height))
        let accessoryFrame = CGRect(x: frame.origin.x, y: frame.origin.y, width: frame.size.width, height: textField.inputAccessoryView?.frame.size.height ?? 0)
        textField.inputAccessoryView?.frame = accessoryFrame
        // As in the original, the height subtracts the maxY of this view
        // controller's own inputAccessoryView frame, not the text field's.
        textField.inputView?.frame = CGRect(x: frame.origin.x, y: accessoryFrame.maxY, width: frame.size.width, height: frame.size.height - (inputAccessoryView?.frame.maxY ?? 0))
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        textField.delegate?.textFieldDidEndEditing?(textField)
    }
}

@objc(PickTextField)
class PickTextField: UITextField {

    private var vc: PickViewController?
    private var doneButton: UIButton?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        return false
    }

    override func caretRect(for position: UITextPosition) -> CGRect {
        return .null
    }

    override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        // The original returns nil; the Swift override cannot, so an
        // empty array stands in for it.
        return []
    }

    private func prefersPopoverPresentation() -> Bool {
        // _UISolariumEnabled is a weak-imported private function
        // (declared in UIKit+hook.h); the original checks it for NULL
        // before calling it, so it is looked up dynamically here.
        typealias SolariumEnabled = @convention(c) () -> Bool
        var hasLiquidGlass = false
        if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_UISolariumEnabled") {
            // RTLD_DEFAULT is (void *)-2 on Darwin.
            let solariumEnabled = unsafeBitCast(symbol, to: SolariumEnabled.self)
            hasLiquidGlass = solariumEnabled()
        }
        return hasLiquidGlass || ProcessInfo.processInfo.isMacCatalystApp
    }

    @objc(setupDoneButtonWithTarget:action:)
    func setupDoneButton(target: Any?, action: Selector?) {
        if prefersPopoverPresentation() { return }
        var toolbar = inputAccessoryView as? UIToolbar
        if toolbar == nil {
            let btnFlexibleSpace = UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil)
            toolbar = UIToolbar(frame: CGRect(x: 0.0, y: 0.0, width: frame.size.width, height: 44.0))
            toolbar!.items = [btnFlexibleSpace]
            inputAccessoryView = toolbar
        }
        let editDoneButton = UIBarButtonItem(barButtonSystemItem: .done, target: target, action: action)
        toolbar!.items = (toolbar!.items ?? []) + [editDoneButton]
    }

    override func becomeFirstResponder() -> Bool {
        // iOS 26 uses popover aswell
        if !prefersPopoverPresentation() {
            return super.becomeFirstResponder()
        }

        vc = PickViewController()
        vc!.modalPresentationStyle = .popover
        let windowFrame = window?.frame ?? .zero
        let width = min(400, min(windowFrame.size.width, windowFrame.size.height))
        vc!.preferredContentSize = CGSize(width: width, height: 250)
        vc!.textField = self

        let popoverController = vc!.popoverPresentationController
        popoverController?.sourceView = self
        popoverController?.sourceRect = frame

        var showingVC: UIResponder? = next
        while !(showingVC is UIViewController) {
            guard let nextResponder = showingVC?.next else { break }
            showingVC = nextResponder
        }
        (showingVC as? UIViewController)?.present(vc!, animated: true, completion: nil)
        delegate?.textFieldDidBeginEditing?(self)

        return true
    }

    override func endEditing(_ force: Bool) -> Bool {
        if !ProcessInfo.processInfo.isMacCatalystApp {
            return super.endEditing(force)
        }

        vc?.dismiss(animated: true, completion: nil)
        delegate?.textFieldDidEndEditing?(self)
        vc = nil
        return true
    }
}
