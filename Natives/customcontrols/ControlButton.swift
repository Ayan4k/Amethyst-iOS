import UIKit
import ObjectiveC

// Converted from ControlButton.h/.m (Objective-C) to Swift (UIKit).
// Same class name, selectors, layout-JSON keys and constants as the original.
//
// Custom controls have similar format as Android.
//
// Android       - iOS:
// ControlButton - same
// ControlData   - NSDictionary

private let MIN_DISTANCE: CGFloat = 8.0

@objc(ControlButton)
class ControlButton: UIButton {

    @objc var canBeHidden: Bool = false
    @objc var displayInGame: Bool = false
    @objc var displayInMenu: Bool = false
    @objc var isToggleOn: Bool = false
    @objc var properties: NSMutableDictionary!
    @objc var savedBackgroundColor: UIColor?

    // The Objective-C version used +load to copy the class methods of
    // NSPredicateUtilitiesExternal onto the private _NSPredicateUtilities
    // class, so NSExpression can evaluate cbrt:/ceil:/sin:/... in dynamic
    // positions. Swift allows neither overriding +load nor +initialize,
    // so the same copy lives in a static let: Swift initializes it exactly
    // once, thread-safely, on first access. It is touched from
    // button(withProperties:) -- the factory every ControlButton,
    // ControlSubButton, ControlJoystick (via super) and ControlDrawer
    // (via button(withProperties:)) is created through -- and again at the
    // top of calculateDynamicPos, the only NSExpression consumer, so the
    // methods are installed before the first dynamic-position evaluation
    // even for an instance created some other way.
    private static let predicateUtilitiesInstalled: Void = {
        guard let nspredicateUtilities = objc_getMetaClass("_NSPredicateUtilities") as? AnyClass else {
            return
        }

        var count: UInt32 = 0
        guard let list = class_copyMethodList(object_getClass(NSPredicateUtilitiesExternal.self), &count) else {
            return
        }
        for i in 0..<Int(count) {
            let method = list[i]
            class_addMethod(nspredicateUtilities,
                            method_getName(method),
                            method_getImplementation(method),
                            method_getTypeEncoding(method))
        }
        free(list)
    }()

    private static func installPredicateUtilitiesIfNeeded() {
        _ = predicateUtilitiesInstalled
    }

    @objc(buttonWithProperties:)
    class func button(withProperties propArray: NSMutableDictionary) -> Self {
        ControlButton.installPredicateUtilitiesIfNeeded()
        // [self buttonWithType:UIButtonTypeSystem] in the original, so that
        // subclasses (ControlDrawer, ControlJoystick, ControlSubButton)
        // get an instance of their own class.
        let instance = (self as UIButton.Type).init(type: .system) as! Self
        instance.autoresizingMask = .flexibleWidth
        instance.clipsToBounds = true
        instance.tintColor = .white
        instance.titleLabel?.adjustsFontSizeToFitWidth = true
        instance.titleLabel?.lineBreakMode = .byCharWrapping
        instance.titleLabel?.numberOfLines = 0
        instance.titleLabel?.textAlignment = .center
        instance.properties = propArray

        return instance
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if !isControlModifiable && properties.ccBool("passThruEnabled") {
            currentVC().touchesBegan(touches, with: event)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        if !isControlModifiable && properties.ccBool("passThruEnabled") {
            currentVC().touchesMoved(touches, with: event)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        if !isControlModifiable && properties.ccBool("passThruEnabled") {
            currentVC().touchesEnded(touches, with: event)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        if !isControlModifiable && properties.ccBool("passThruEnabled") {
            currentVC().touchesCancelled(touches, with: event)
        }
    }

    @objc func preProcessProperties() {
        let currentScale = CGFloat(((superview as? ControlLayout)?.layoutDictionary?.ccFloat("scaledAt")) ?? 0)
        let savedScale = CGFloat(getPrefFloat("control.button_scale"))
        if currentScale != savedScale {
            properties.ccSet("width", NSNumber(value: Double(properties.ccFloat("width") * savedScale / currentScale)))
            properties.ccSet("height", NSNumber(value: Double(properties.ccFloat("height") * savedScale / currentScale)))
        }
    }

    private func processFunctions(_ string: String) -> String {
        var tmpStr: String
        let screenScale = UIScreen.main.scale

        // FIXME: on certain iOS versions, we cannot invoke dp: and px: in _NSPredicateUtilities
        // we gotta do direct replaces here

        // float dp(float px) => px / screenScale
        tmpStr = string.replacingOccurrences(of: "dp(", with: String(format: "(1.0 / %f * ", Double(screenScale)))

        // float px(float dp) => screenScale * dp
        tmpStr = tmpStr.replacingOccurrences(of: "px(", with: String(format: "(%f * ", Double(screenScale)))
        return tmpStr
    }

    @objc func calculateDynamicPos(_ string: String) -> CGFloat {
        ControlButton.installPredicateUtilitiesIfNeeded()
        let screenBounds = superview!.bounds
        assert(superview != nil, "Why is it null")
        let screenScale = UIScreen.main.scale

        let screenWidth = dpToPx(screenBounds.size.width)
        let screenHeight = dpToPx(screenBounds.size.height)

        let width = properties.ccFloat("width")
        let height = properties.ccFloat("height")

        // Insert value to ${variable}
        var string = string
        string = string.replacingOccurrences(of: "${top}", with: "0")
        string = string.replacingOccurrences(of: "${left}", with: "0")
        string = string.replacingOccurrences(of: "${right}", with: String(format: "%f", Double(screenWidth - dpToPx(width))))
        string = string.replacingOccurrences(of: "${bottom}", with: String(format: "%f", Double(screenHeight - dpToPx(height))))
        string = string.replacingOccurrences(of: "${width}", with: String(format: "%f", Double(width * screenScale)))
        string = string.replacingOccurrences(of: "${height}", with: String(format: "%f", Double(height * screenScale)))
        string = string.replacingOccurrences(of: "${screen_width}", with: String(format: "%f", Double(screenWidth)))
        string = string.replacingOccurrences(of: "${screen_height}", with: String(format: "%f", Double(screenHeight)))
        string = string.replacingOccurrences(of: "${margin}", with: String(format: "%f", Double(2.0 * screenScale)))
        string = string.replacingOccurrences(of: "${preferred_scale}", with: String(format: "%f", Double(getPrefFloat("control.button_scale"))))

        string = processFunctions(string)
        // NSLog(@"After insert: %@", string);

        // Calculate, since the dynamic position contains some math equations
        let expression = NSExpression(format: string)
        let variables: [String: NSNumber] = ["pi": NSNumber(value: Double.pi)]
        let result = expression.expressionValue(with: variables, context: nil) as? NSNumber
        return CGFloat(result?.floatValue ?? 0) / screenScale
    }

    // NOTE: Unlike Android's impl, this method uses dp instead of px (no call to dpToPx)
    @objc func generateDynamicX(_ x: CGFloat) -> String {
        let physicalWidth = superview!.bounds.size.width

        if x + (properties.ccFloat("width") / 2.0) > physicalWidth / 2.0 {
            return String(format: "%f  * ${screen_width} - ${width}", Double((x + properties.ccFloat("width")) / physicalWidth))
        } else {
            return String(format: "%f  * ${screen_width}", Double(x / physicalWidth))
        }
    }

    // NOTE: Unlike Android's impl, this method uses dp instead of px (no call to dpToPx)
    @objc func generateDynamicY(_ y: CGFloat) -> String {
        let physicalHeight = superview!.bounds.size.height

        if y + (properties.ccFloat("height") / 2.0) > physicalHeight / 2.0 {
            return String(format: "%f  * ${screen_height} - ${height}", Double((y + properties.ccFloat("height")) / physicalHeight))
        } else {
            return String(format: "%f  * ${screen_height}", Double(y / physicalHeight))
        }
    }

    @objc func update() {
        assert(superview != nil, "should not be nil")

        displayInGame = properties.ccBool("displayInGame")
        displayInMenu = properties.ccBool("displayInMenu")

        // net/kdt/pojavlaunch/customcontrols/ControlData.update()
        preProcessProperties()

        let propDynamicX = properties.ccString("dynamicX")
        let propDynamicY = properties.ccString("dynamicY")

        let propW = properties.ccFloat("width")
        let propH = properties.ccFloat("height")
        let propCornerRadius = Float(properties.ccFloat("cornerRadius"))
        let propStrokeWidth = Float(properties.ccFloat("strokeWidth"))
        let propBackgroundColor = properties.ccInt32("bgColor")
        let propStrokeColor = properties.ccInt32("strokeColor")

        // Calculate dynamic position
        let propX = calculateDynamicPos(propDynamicX)
        let propY = calculateDynamicPos(propDynamicY)

        // Update other properties
        frame = CGRect(x: propX, y: propY, width: propW, height: propH)
        alpha = properties.ccFloat("opacity")
        alpha = max(alpha, isControlModifiable ? 0.1 : 0.01)
        backgroundColor = convertARGB2UIColor(propBackgroundColor)
        if properties.ccBool("isToggle") {
            savedBackgroundColor = backgroundColor
        }

        layer.borderColor = convertARGB2UIColor(propStrokeColor).cgColor
        layer.cornerRadius = min(frame.size.width, frame.size.height) / 200.0 * CGFloat(propCornerRadius)
        layer.borderWidth = CGFloat(propStrokeWidth)

        UIView.performWithoutAnimation {
            self.setTitle(self.properties.ccStringOrNil("name"), for: .normal)
            self.layoutIfNeeded()
        }
    }

    // NOTE: Unlike Android's impl, this method uses dp instead of px (no call to dpToPx), "view.center" instead of "view.pos + view.size/2"
    @objc func canSnap(_ button: ControlButton) -> Bool {
        return button != self &&
            MathUtils_dist(button.center.x, button.center.y, center.x, center.y)
                <= max(button.frame.size.width / 2.0 + frame.size.width / 2.0,
                       button.frame.size.height / 2.0 + frame.size.height / 2.0) + MIN_DISTANCE
    }

    /**
     * Try to snap, then align to neighboring buttons, given the provided coordinates.
     * The new position is automatically applied to the View,
     * regardless of if the View snapped or not.
     *
     * The new position is always dynamic, thus replacing previous dynamic positions
     *
     * @param x Coordinate on the x axis
     * @param y Coordinate on the y axis
     */
    @objc(snapAndAlignX:Y:)
    func snapAndAlignX(_ x: CGFloat, Y y: CGFloat) {
        var dynamicX = generateDynamicX(x)
        var dynamicY = generateDynamicY(y)

        var frame = self.frame
        frame.origin.x = x
        frame.origin.y = y
        self.frame = frame

        for case let button as ControlButton in superview!.subviews {
            //Step 1: Filter unwanted buttons
            if !canSnap(button) { continue }

            //Step 2: Get Coordinates
            let button_top = button.frame.origin.y
            let button_bottom = button_top + button.frame.size.height
            let button_left = button.frame.origin.x
            let button_right = button_left + button.frame.size.width

            let top = y
            let bottom = y + frame.size.height
            let left = x
            let right = x + frame.size.width

            //Step 3: For each axis, we try to snap to the nearest
            if fabs(top - button_bottom) < MIN_DISTANCE { // Bottom snap
                // dynamicY = applySize(button.properties[@"dynamicY"], button) + applySize(@" + ${height}", button) + @" + ${margin}" ;
                dynamicY = String(format: "%@%@%@",
                                  applySize(button.properties.ccString("dynamicY"), button: button),
                                  applySize(" + ${height}", button: button),
                                  " + ${margin}")
            } else if fabs(button_top - bottom) < MIN_DISTANCE { //Top snap
                // dynamicY = applySize(button.properties[@"dynamicY"], button) + @" - ${height} - ${margin}";
                dynamicY = String(format: "%@%@",
                                  applySize(button.properties.ccString("dynamicY"), button: button),
                                  " - ${height} - ${margin}")
            }
            if dynamicY != generateDynamicY(y) { //If we snapped
                if fabs(button_left - left) < MIN_DISTANCE { //Left align snap
                    dynamicX = applySize(button.properties.ccString("dynamicX"), button: button)
                } else if fabs(button_right - right) < MIN_DISTANCE { //Right align snap
                    // dynamicX = applySize(button.getProperties().dynamicX, button) + applySize(@" + ${width}", button) + @" - ${width}";
                    dynamicX = String(format: "%@%@%@",
                                      applySize(button.properties.ccString("dynamicX"), button: button),
                                      applySize(" + ${width}", button: button),
                                      " - ${width}")
                }
            }

            if fabs(button_left - right) < MIN_DISTANCE { //Left snap
                // dynamicX = applySize(button.getProperties().dynamicX, button) + @" - ${width} - ${margin}";
                dynamicX = String(format: "%@%@",
                                  applySize(button.properties.ccString("dynamicX"), button: button),
                                  " - ${width} - ${margin}")
            } else if fabs(left - button_right) < MIN_DISTANCE { //Right snap
                // dynamicX = applySize(button.getProperties().dynamicX, button) + applySize(@" + ${width}", button) + @" + ${margin}";
                dynamicX = String(format: "%@%@%@",
                                  applySize(button.properties.ccString("dynamicX"), button: button),
                                  applySize(" + ${width}", button: button),
                                  " + ${margin}")
            }
            if dynamicX != generateDynamicX(x) { //If we snapped
                if fabs(button_top - top) < MIN_DISTANCE { //Top align snap
                    // dynamicY = applySize(button.getProperties().dynamicY, button);
                    dynamicY = applySize(button.properties.ccString("dynamicY"), button: button)
                } else if fabs(button_bottom - bottom) < MIN_DISTANCE { //Bottom align snap
                    // dynamicY = applySize(button.getProperties().dynamicY, button) + applySize(@" + ${height}", button) + @" - ${height}";
                    dynamicY = String(format: "%@%@%@",
                                      applySize(button.properties.ccString("dynamicY"), button: button),
                                      applySize(" + ${height}", button: button),
                                      " - ${height}")
                }
            }
        }

        properties.ccSet("dynamicX", dynamicX as NSString)
        properties.ccSet("dynamicY", dynamicY as NSString)
        frame.origin.x = calculateDynamicPos(dynamicX)
        frame.origin.y = calculateDynamicPos(dynamicY)
        self.frame = frame
    }

    /**
     * Do a pre-conversion of an equation using values from a button,
     * so the variables can be used for another button
     *
     * Internal use only.
     * @param equation The dynamic position as a String
     * @param button The button to get the values from.
     * @return The pre-processed equation as a String.
     */
    func applySize(_ equation: String, button: ControlButton) -> String {
        var str = equation.replacingOccurrences(of: "${right}", with: "(${screen_width} - ${width})")
        str = str.replacingOccurrences(of: "${bottom}", with: "(${screen_height} - ${height})")
        // "(px(" + Tools.pxToDp(button.getProperties().getHeight()) + ") /" + PREF_BUTTONSIZE + " * ${preferred_scale})"
        str = str.replacingOccurrences(of: "${height}", with: String(format: "(px(%f) / %f * ${preferred_scale})", Double(button.frame.size.height), Double(getPrefFloat("control.button_scale"))))
        // "(px(" + Tools.pxToDp(button.getProperties().getWidth()) + ") / " + PREF_BUTTONSIZE + " * ${preferred_scale})"
        str = str.replacingOccurrences(of: "${width}", with: String(format: "(px(%f) / %f * ${preferred_scale})", Double(button.frame.size.width), Double(getPrefFloat("control.button_scale"))))
        return str
    }
}
