import UIKit

// Converted from ControlLayout.h/.m (Objective-C) to Swift (UIKit).
//
// The original header also declared a private CALayer category:
//   @interface CALayer(private)
//   @property(atomic, assign) NSUInteger disableUpdateMask;
//   @end
// which is used by hideViewFromCapture: below via KVC.

@objc(ControlLayout)
class ControlLayout: UIView {

    @objc var layoutDictionary: NSMutableDictionary!

    @objc func loadControlLayout(_ layoutDictionary: NSMutableDictionary) {
        self.layoutDictionary = layoutDictionary

        // CGFloat currentScale = [self.layoutDictionary[@"scaledAt"] floatValue];
        // (read but unused in the original)
        _ = self.layoutDictionary.ccFloat("scaledAt")
        let savedScale = getPrefFloat("control.button_scale")
        loadControlObject(self, self.layoutDictionary)

        self.layoutDictionary.ccSet("scaledAt", NSNumber(value: savedScale))
    }

    @objc func loadControlFile(_ name: String) {
        removeAllButtons()

        let controlFilePath = String(format: "%@/controlmap/%@", ameHome(), name)

        layoutDictionary = parseJSONFromFile(controlFilePath)
        if let errorObject = layoutDictionary.ccValue("NSErrorObject") as? NSError {
            showDialog(localize("Error", nil),
                       String(format: "Could not open %@: %@", controlFilePath, errorObject.localizedDescription))
            return
        }
        loadControlLayout(layoutDictionary)
    }

    @objc func removeAllButtons() {
        for subview in subviews {
            subview.removeFromSuperview()
        }
        layoutDictionary?.removeAllObjects()
    }

    // NOTE: preserved exactly as in the original, including the trailing
    // colons (the menu items themselves use the no-colon selectors) and
    // the actionMenuSetDef:/actionMenuBtnSafeArea: entries, which have no
    // matching method in CustomControlsViewController.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        return action == Selector("actionMenuExit:") ||
            action == Selector("actionMenuSave:") ||
            action == Selector("actionMenuLoad:") ||
            action == Selector("actionMenuSetDef:") ||
            action == Selector("actionMenuAddButton:") ||
            action == Selector("actionMenuAddDrawer:") ||
            action == Selector("actionMenuAddSubButton:") ||
            action == Selector("actionMenuBtnDuplicate:") ||
            action == Selector("actionMenuBtnDelete:") ||
            action == Selector("actionMenuBtnEdit:") ||
            action == Selector("actionMenuBtnSafeArea:")
    }

    override var canBecomeFirstResponder: Bool {
        return true
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let result = super.hitTest(point, with: event)
        if result == self && !isControlModifiable {
            return nil
        }
        return result
    }

    // The original overrode setFrame: to update every button and refresh
    // scaledAt; frame's didSet is the Swift equivalent.
    override var frame: CGRect {
        didSet {
            for view in subviews {
                guard let button = view as? ControlButton else {
                    continue
                }
                button.update()
            }

            let savedScale = getPrefFloat("control.button_scale")
            layoutDictionary?.ccSet("scaledAt", NSNumber(value: savedScale))
        }
    }

    // https://nsantoine.dev/posts/CALayerCaptureHiding
    @objc func hideViewFromCapture(_ hide: Bool) {
        if layer.responds(to: Selector("disableUpdateMask")) {
            let hideFlag: UInt = (1 << 1) | (1 << 4)
            layer.setValue(NSNumber(value: hide ? hideFlag : 0), forKey: "disableUpdateMask")
        }
    }
}
