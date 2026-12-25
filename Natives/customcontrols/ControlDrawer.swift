import UIKit

// Converted from ControlDrawer.h/.m (Objective-C) to Swift (UIKit).

@objc(ControlDrawer)
class ControlDrawer: ControlButton {

    @objc var drawerData: NSMutableDictionary!
    @objc var buttons: NSMutableArray!
    @objc var areButtonsVisible: Bool = false

    @objc(buttonWithData:)
    class func button(withData drawerData: NSMutableDictionary) -> Self {
        let instance = button(withProperties: drawerData.ccMutableDictionary("properties")!)
        instance.buttons = NSMutableArray()
        instance.drawerData = drawerData

        return instance
    }

    @objc @discardableResult
    func addButton(_ button: ControlSubButton) -> ControlSubButton {
        buttons.add(button)
        button.parentDrawer = self
        button.isHidden = !isControlModifiable
        return button
    }

    @objc func restoreButtonVisibility() {
        for case let button as ControlButton in buttons {
            button.isHidden = !areButtonsVisible
        }
    }

    @objc func switchButtonVisibility() {
        areButtonsVisible = !areButtonsVisible
        restoreButtonVisibility()
    }

    // NOTE: Unlike Android's impl, this method uses dp instead of px (no call to dpToPx)
    @objc func alignButtons() {
        let orientation = drawerData.ccString("orientation")

        for i in 0..<buttons.count {
            let button = buttons[i] as! ControlButton
            if orientation == "FREE" {
                // Do nothing but call update
            } else if orientation == "RIGHT" {
                button.properties.ccSet("dynamicX", generateDynamicX(frame.origin.x + (properties.ccFloat("width") + 2.0) * CGFloat(i + 1)) as NSString)
                button.properties.ccSet("dynamicY", generateDynamicY(frame.origin.y) as NSString)
            } else if orientation == "LEFT" {
                button.properties.ccSet("dynamicX", generateDynamicX(frame.origin.x - (properties.ccFloat("width") + 2.0) * CGFloat(i + 1)) as NSString)
                button.properties.ccSet("dynamicY", generateDynamicY(frame.origin.y) as NSString)
            } else if orientation == "UP" {
                button.properties.ccSet("dynamicY", generateDynamicY(frame.origin.y - (properties.ccFloat("height") + 2.0) * CGFloat(i + 1)) as NSString)
                button.properties.ccSet("dynamicX", generateDynamicX(frame.origin.x) as NSString)
            } else if orientation == "DOWN" {
                button.properties.ccSet("dynamicY", generateDynamicY(frame.origin.y + (properties.ccFloat("height") + 2.0) * CGFloat(i + 1)) as NSString)
                button.properties.ccSet("dynamicX", generateDynamicX(frame.origin.x) as NSString)
            } else {
                NSLog("DEBUG: %s: Unsupported button orientation %@", #file, orientation)
            }
            button.update()
        }
    }

    @objc func resizeButtons() {
        let orientation = drawerData.ccString("orientation")
        if orientation == "FREE" {
            return
        }

        for case let button as ControlButton in buttons {
            button.properties.ccSet("width", properties.ccValue("width"))
            button.properties.ccSet("height", properties.ccValue("height"))
            button.update()
        }
    }

    @objc func syncButtons() {
        alignButtons()
        resizeButtons()
    }

    override func update() {
        super.update()
        syncButtons()
    }

    @objc func containsChild(_ button: ControlButton) -> Bool {
        return buttons.contains(button)
    }

    override func preProcessProperties() {
        super.preProcessProperties()
    }

    /*
    override var isHidden: Bool {
        get { super.isHidden }
        set { super.isHidden = newValue }
    }
    */

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        if !isControlModifiable {
            switchButtonVisibility()
        }
    }

    override func canSnap(_ button: ControlButton) -> Bool {
        return super.canSnap(button) && !containsChild(button)
    }

    override func snapAndAlignX(_ x: CGFloat, Y y: CGFloat) {
        super.snapAndAlignX(x, Y: y)
        alignButtons()
    }
}
