import UIKit

// Converted from ControlJoystick.h/.m (Objective-C) to Swift (UIKit).

// Left thumbstick directions
private let DIRECTION_EAST: Int8 = 0
private let DIRECTION_NORTH_EAST: Int8 = 1
private let DIRECTION_NORTH: Int8 = 2
private let DIRECTION_NORTH_WEST: Int8 = 3
//private let DIRECTION_WEST: Int8 = 4
private let DIRECTION_SOUTH_WEST: Int8 = 5
//private let DIRECTION_SOUTH: Int8 = 6
private let DIRECTION_SOUTH_EAST: Int8 = 7

// extern BOOL leftShiftHeld;
// extern CGFloat lastXValue; // lastHorizontalValue
// extern CGFloat lastYValue; // lastVerticalValue
// (declared in the bridging header; defined in input/ControllerInput.m)

@objc(ControlJoystick)
class ControlJoystick: ControlButton {

    private var background: UIView!
    private var thumb: UIView!
    private var fwdLockView: UIButton?
    private var mCenter: CGPoint = .zero

    // static char lastDirection in callbackMoveX:Y:
    private static var lastDirection: Int8 = -2
    #if DEBUG_JOYSTICK
    // static UILabel *debugLabel in callbackMoveX:Y:
    private static var debugLabel: UILabel?
    #endif

    override class func button(withProperties propArray: NSMutableDictionary) -> Self {
        let instance = super.button(withProperties: propArray)
        instance.clipsToBounds = false
        instance.background = UIView()
        instance.thumb = UIView()
        instance.thumb.backgroundColor = .black
        instance.addSubview(instance.background)
        instance.addSubview(instance.thumb)

        if !isControlModifiable && propArray.ccBool("forwardLock") {
            instance.fwdLockView = UIButton(type: .custom)
            instance.fwdLockView?.isHidden = true
            instance.fwdLockView?.imageEdgeInsets = UIEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
            instance.fwdLockView?.tintColor = .white
            instance.fwdLockView?.isUserInteractionEnabled = false
            instance.addSubview(instance.fwdLockView!)
        }

        return instance
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if isControlModifiable || touches.count != 1 { return }
        if touches.first?.view == self {
            thumb.center = touches.first!.location(in: self)
        }
        if isGrabbing != 0 && fwdLockView != nil {
            fwdLockView?.center = CGPoint(x: mCenter.x, y: -mCenter.y)
        }
        // pass this touch through the move handler
        touchesMoved(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if isControlModifiable || touches.count != 1 { return }
        // let touch = touches.first!

        //CGPoint prev = [touches.anyObject previousLocationInView:self];
        //CGPoint loc = [touches.anyObject locationInView:self];

        var center = touches.first!.location(in: self)
        //self.thumb.center;
        //center.x += loc.x - prev.x;
        //center.y += loc.y - prev.y;

        let dirX = center.x - mCenter.x
        let dirY = center.y - mCenter.y
        let radius = sqrt(dirX * dirX + dirY * dirY)
        let maxRadius = min(mCenter.x, mCenter.y) - thumb.frame.size.width / 2
        if radius > maxRadius {
            center.x = dirX * maxRadius / radius + mCenter.x
            center.y = dirY * maxRadius / radius + mCenter.y
        }
        thumb.center = center

        let deadzone: CGFloat = 0.35
        if isGrabbing == 0 || radius >= maxRadius * deadzone {
            callbackMoveX((center.x / frame.size.width) * 2 - 1, Y: (-center.y / frame.size.height) * 2 + 1)
        }

        #if DEBUG_JOYSTICK
        UIView.performWithoutAnimation {
            self.setTitle(String(format: "rad=%f\nCX=%f\nCY=%f", Double(radius), Double(self.mCenter.x / radius), Double(self.mCenter.y / radius)), for: .normal)
            self.layoutIfNeeded()
        }
        #endif
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if isControlModifiable { return }

        lastXValue = 0
        lastYValue = 0
        if isGrabbing != 0 && fwdLockView != nil && fwdLockView!.frame.contains(touches.first!.location(in: self)) {
            fwdLockView?.center = thumb.center
        } else {
            thumb.center = mCenter
            callbackMoveX(0, Y: 0)
        }
    }

    @objc(callbackMoveX:Y:)
    func callbackMoveX(_ xValue: CGFloat, Y yValue: CGFloat) {
        #if DEBUG_JOYSTICK
        if ControlJoystick.debugLabel == nil {
            ControlJoystick.debugLabel = UILabel(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
            ControlJoystick.debugLabel?.lineBreakMode = .byWordWrapping
            ControlJoystick.debugLabel?.numberOfLines = 0
            ControlJoystick.debugLabel?.isUserInteractionEnabled = false
            UIWindow.mainWindow?.addSubview(ControlJoystick.debugLabel!)
        }
        #endif

        if isGrabbing == 0 {
            // Update virtual mouse position
            lastXValue = xValue
            lastYValue = yValue
            return
        }

        var direction: Int8 = -1
        if xValue != 0 && yValue != 0 {
            var degree = atan2f(Float(yValue), Float(xValue)) * (180.0 / Float.pi)
            if degree < 0 {
                degree += 360
            }
            direction = Int8(Int((degree + 22.5) / 45.0) % 8)
            #if DEBUG_JOYSTICK
            ControlJoystick.debugLabel?.text = String(format: "x=%f\ny=%f\natan=%f\ndeg=%f\ndirection=%d, last=%d\npressW=%d A=%d S=%d D=%d",
                Double(atan2f(Float(yValue), Float(xValue))), Double(xValue), Double(yValue), Double(degree),
                direction, ControlJoystick.lastDirection,
                (direction >= DIRECTION_NORTH_EAST && direction <= DIRECTION_NORTH_WEST) ? 1 : 0,
                (direction >= DIRECTION_NORTH_WEST && direction <= DIRECTION_SOUTH_WEST) ? 1 : 0,
                (direction >= DIRECTION_SOUTH_WEST && direction <= DIRECTION_SOUTH_EAST) ? 1 : 0,
                (direction == DIRECTION_SOUTH_EAST || direction == DIRECTION_EAST || direction == DIRECTION_NORTH_EAST) ? 1 : 0)
            #endif
        }
        if ControlJoystick.lastDirection == direction {
            return
        }

        // Update WASD states
        let mod: Int32 = leftShiftHeld ? GLFW_MOD_SHIFT : 0
        CallbackBridge_nativeSendKey(GLFW_KEY_W, 0,
            (direction >= DIRECTION_NORTH_EAST &&
             direction <= DIRECTION_NORTH_WEST) ? 1 : 0,
            mod)
        CallbackBridge_nativeSendKey(GLFW_KEY_A, 0,
            (direction >= DIRECTION_NORTH_WEST &&
             direction <= DIRECTION_SOUTH_WEST) ? 1 : 0,
            mod)
        CallbackBridge_nativeSendKey(GLFW_KEY_S, 0,
            (direction >= DIRECTION_SOUTH_WEST &&
             direction <= DIRECTION_SOUTH_EAST) ? 1 : 0,
            mod)
        CallbackBridge_nativeSendKey(GLFW_KEY_D, 0,
            (direction == DIRECTION_SOUTH_EAST ||
             direction == DIRECTION_EAST ||
             direction == DIRECTION_NORTH_EAST) ? 1 : 0,
            mod)

        fwdLockView?.isHidden = direction != DIRECTION_NORTH
        ControlJoystick.lastDirection = direction
    }

    // The original overrode setFrame: to keep the frame square and lay out
    // the background/thumb/fwdLock views; frame's didSet is the Swift
    // equivalent (assigning frame inside didSet does not re-trigger it).
    override var frame: CGRect {
        didSet {
            // Keep the frame square
            if oldValue.size.width != frame.size.width {
                frame.size.height = frame.size.width
            } else if oldValue.size.height != frame.size.height {
                frame.size.width = frame.size.height
            }

            mCenter = CGPoint(x: frame.size.width / 2, y: frame.size.height / 2)
            let minSize = min(frame.size.width, frame.size.height)

            fwdLockView?.frame = CGRect(x: 0, y: 0, width: minSize / 4, height: minSize / 4)
            fwdLockView?.setImage(UIImage(systemName: "lock"), for: .normal)
            fwdLockView?.layer.cornerRadius = (fwdLockView?.frame.size.width ?? 0) / 2

            thumb?.frame = CGRect(x: 0, y: 0, width: minSize / 4, height: minSize / 4)
            thumb?.center = mCenter
            thumb?.layer.cornerRadius = (thumb?.frame.size.width ?? 0) / 2

            let bgSize = minSize - (thumb?.frame.size.width ?? 0) + (background?.layer.borderWidth ?? 0) / 2
            background?.frame = CGRect(x: 0, y: 0, width: bgSize, height: bgSize)
            background?.layer.cornerRadius = bgSize / 2
            background?.center = mCenter
        }
    }

    override func update() {
        assert(superview != nil, "should not be nil")

        displayInGame = properties.ccBool("displayInGame")
        displayInMenu = properties.ccBool("displayInMenu")

        // net/kdt/pojavlaunch/customcontrols/ControlData.update()
        preProcessProperties()

        let propDynamicX = properties.ccString("dynamicX")
        let propDynamicY = properties.ccString("dynamicY")

        let propW = properties.ccFloat("width")
        let propH = properties.ccFloat("height")
        let propStrokeWidth = Float(properties.ccFloat("strokeWidth"))
        let propBackgroundColor = properties.ccInt32("bgColor")
        let propStrokeColor = properties.ccInt32("strokeColor")

        background.backgroundColor = convertARGB2UIColor(propBackgroundColor)
        fwdLockView?.backgroundColor = background.backgroundColor
        background.layer.borderColor = convertARGB2UIColor(propStrokeColor).cgColor
        background.layer.borderWidth = CGFloat(propStrokeWidth + 1)

        // Calculate dynamic position
        let propX = calculateDynamicPos(propDynamicX)
        let propY = calculateDynamicPos(propDynamicY)

        // Update other properties
        frame = CGRect(x: propX, y: propY, width: propW, height: propH)
        alpha = properties.ccFloat("opacity")
        alpha = max(alpha, isControlModifiable ? 0.1 : 0.01)
        layer.cornerRadius = min(frame.size.width, frame.size.height) / 2.0
    }
}
