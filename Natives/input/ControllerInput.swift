//
//  ControllerInput.swift
//  Amethyst
//
//  Swift conversion of input/ControllerInput.h/.m. Same class name,
//  selectors, constants and behaviour; no redesign.
//
//  The bridging header exposes utils.h (which pulls environ.h and
//  jni.h), glfw_keycodes.h and SwiftInterop.h. The C globals
//  AMControllerPassthrough (written by sdl3_hook.c) and
//  leftShiftHeld/lastXValue/lastYValue (also used by
//  ControlJoystick) are defined in SwiftInterop.c and declared
//  extern in SwiftInterop.h; this file uses those imported
//  declarations directly, under their real names.
//

import Foundation
import GameController
import QuartzCore
import UIKit

// Left thumbstick directions
private let DIRECTION_EAST: Int8 = 0
private let DIRECTION_NORTH_EAST: Int8 = 1
//private let DIRECTION_NORTH: Int8 = 2
private let DIRECTION_NORTH_WEST: Int8 = 3
//private let DIRECTION_WEST: Int8 = 4
private let DIRECTION_SOUTH_WEST: Int8 = 5
//private let DIRECTION_SOUTH: Int8 = 6
private let DIRECTION_SOUTH_EAST: Int8 = 7
private let MOUSE_MAX_ACCELERATION: Double = 2

// AMControllerPassthrough / lastXValue / lastYValue / leftShiftHeld
// are the C globals defined in SwiftInterop.c (declared in
// SwiftInterop.h, in the bridging header); see the header note.
// The globals below are Swift-only (no C/ObjC/Java reference in
// this repo), so plain Swift globals. The mapping lists are JSON
// arrays of dictionaries at runtime (typed NSMutableDictionary* in
// the original).
var lastFrameTime: CFAbsoluteTime = 0
var gameMap: NSArray? = nil
var menuMap: NSArray? = nil

// static char lastLThumbDirection inside the left-thumbstick block.
private var lastLThumbDirection: Int8 = -2

@objc(ControllerInput)
class ControllerInput: NSObject {

    @objc class func initKeycodeTable() {
        if gameMap != nil && menuMap != nil {
            return
        }

        let controlFile = PLProfiles.resolveKey(forCurrentProfile: "defaultGamepadCtrl")
        // "%s/controlmap/gamepads/%@" with getenv("AME_HOME"); a nil
        // value printed as "(null)" in the original format.
        let home = getenv("AME_HOME").map { String(cString: $0) } ?? "(null)"
        let gamepadPath = "\(home)/controlmap/gamepads/\(controlFile ?? "(null)")"
        let gamepadJSON = parseJSONFromFile(gamepadPath)

        gameMap = gamepadJSON?["mGameMappingList"] as? NSArray
        menuMap = gamepadJSON?["mMenuMappingList"] as? NSArray
    }

    @objc(sendKeyEvent:pressed:)
    class func sendKeyEvent(_ controllerKeycode: Int32, pressed: Bool) {
        if AMControllerPassthrough {
            return
        }
        var keycode: Int32 = GLFW_KEY_UNKNOWN
        let mapping: NSArray?
        if isGrabbing != 0 {
            mapping = gameMap
        } else {
            mapping = menuMap
        }

        if let mapping = mapping {
            for case let buttonDict as NSDictionary in mapping {
                // [nil intValue] is 0 in the original.
                if controllerKeycode == ((buttonDict["gamepad_button"] as? NSNumber)?.int32Value ?? 0) {
                    keycode = (buttonDict["keycode"] as? NSNumber)?.int32Value ?? 0
                }
            }
        }

        switch keycode {
        case GLFW_KEY_UNKNOWN:
            // Do nothing
            break
        case -GLFW_KEY_LEFT_SHIFT:
            if !pressed {
                leftShiftHeld = !leftShiftHeld
                CallbackBridge_nativeSendKey(GLFW_KEY_LEFT_SHIFT, 0, leftShiftHeld ? 1 : 0, 0)
            }
        case SPECIALBTN_MOUSEPRI:
            CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_LEFT, pressed ? 1 : 0, 0)
        case SPECIALBTN_MOUSEMID:
            CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_MIDDLE, pressed ? 1 : 0, 0)
        case SPECIALBTN_MOUSESEC:
            CallbackBridge_nativeSendMouseButton(GLFW_MOUSE_BUTTON_RIGHT, pressed ? 1 : 0, 0)
        case SPECIALBTN_SCROLLUP:
            CallbackBridge_nativeSendScroll(0, pressed ? 1 : 0)
        case SPECIALBTN_SCROLLDOWN:
            CallbackBridge_nativeSendScroll(0, pressed ? -1 : 0)
        default:
            if keycode == GLFW_KEY_LEFT_SHIFT {
                leftShiftHeld = pressed
            }
            CallbackBridge_nativeSendKey(keycode, 0, pressed ? 1 : 0, 0)
        }
    }

    @objc(registerControllerCallbacks:)
    class func registerControllerCallbacks(_ controller: GCController) {
        // Messaging a nil extendedGamepad was a no-op in the original.
        guard let gamepad = controller.extendedGamepad else { return }

        gamepad.leftShoulder.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_LEFT_BUMPER, pressed: pressed)
        }
        gamepad.rightShoulder.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_RIGHT_BUMPER, pressed: pressed)
        }

        // GLFW_GAMEPAD_BUTTON_LEFT_TRIGGER / _RIGHT_TRIGGER are
        // GLFW_KEY_LAST+1 / +2 in glfw_keycodes.h (expression macros,
        // so they are not imported into Swift); GLFW_KEY_MENU is
        // GLFW_KEY_LAST. Same spelling as CustomControlsUtils.
        gamepad.leftTrigger.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_KEY_MENU + 1, pressed: pressed)
        }
        gamepad.rightTrigger.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_KEY_MENU + 2, pressed: pressed)
        }
        gamepad.buttonOptions?.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_BACK, pressed: pressed)
        }
        gamepad.buttonMenu.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_START, pressed: pressed)
        }
        gamepad.buttonHome?.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_GUIDE, pressed: pressed)
        }

        gamepad.buttonA.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_A, pressed: pressed)
        }
        gamepad.buttonB.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_B, pressed: pressed)
        }
        gamepad.buttonX.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_X, pressed: pressed)
        }
        gamepad.buttonY.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_Y, pressed: pressed)
        }

        gamepad.dpad.up.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_DPAD_UP, pressed: pressed)
        }
        gamepad.dpad.down.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_DPAD_DOWN, pressed: pressed)
        }
        gamepad.dpad.left.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_DPAD_LEFT, pressed: pressed)
        }
        gamepad.dpad.right.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_DPAD_RIGHT, pressed: pressed)
        }

        gamepad.leftThumbstick.valueChangedHandler = { _, xValue, yValue in
            if AMControllerPassthrough {
                lastXValue = 0
                lastYValue = 0
                return
            }
            if isGrabbing == 0 {
                // Update virtual mouse position
                lastXValue = CGFloat(xValue)
                lastYValue = CGFloat(yValue)
                return
            }

            var direction: Int8 = -1
            if xValue != 0 && yValue != 0 {
                var degree = CGFloat(atan2f(yValue, xValue)) * (180.0 / CGFloat.pi)
                if degree < 0 {
                    degree += 360
                }
                direction = Int8(Int((degree + 22.5) / 45.0) % 8)
            }
            if lastLThumbDirection == direction {
                return
            }

            // Update WASD states
            CallbackBridge_nativeSendKey(GLFW_KEY_W, 0,
                (direction >= DIRECTION_NORTH_EAST &&
                 direction <= DIRECTION_NORTH_WEST) ? 1 : 0, 0)
            CallbackBridge_nativeSendKey(GLFW_KEY_A, 0,
                (direction >= DIRECTION_NORTH_WEST &&
                 direction <= DIRECTION_SOUTH_WEST) ? 1 : 0, 0)
            CallbackBridge_nativeSendKey(GLFW_KEY_S, 0,
                (direction >= DIRECTION_SOUTH_WEST &&
                 direction <= DIRECTION_SOUTH_EAST) ? 1 : 0, 0)
            CallbackBridge_nativeSendKey(GLFW_KEY_D, 0,
                (direction == DIRECTION_SOUTH_EAST ||
                 direction == DIRECTION_EAST ||
                 direction == DIRECTION_NORTH_EAST) ? 1 : 0, 0)

            lastLThumbDirection = direction
        }
        gamepad.rightThumbstick.valueChangedHandler = { _, xValue, yValue in
            if AMControllerPassthrough {
                return
            }
            if isGrabbing != 0 {
                lastXValue = CGFloat(xValue)
                lastYValue = CGFloat(yValue)
            }
        }
        gamepad.leftThumbstickButton?.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_LEFT_THUMB, pressed: pressed)
        }
        gamepad.rightThumbstickButton?.pressedChangedHandler = { _, _, pressed in
            sendKeyEvent(GLFW_GAMEPAD_BUTTON_RIGHT_THUMB, pressed: pressed)
        }
    }

    /**
     * Send the new mouse position, computing the delta
     */
    @objc class func tick() {
        if AMControllerPassthrough {
            lastXValue = 0
            lastYValue = 0
            lastFrameTime = 0
            return
        }
        // There isn't a convenient way to get ns, use ms at this point
        let frameTime = CACurrentMediaTime()
        // GameController automatically performs deadzone calculations
        // so we just take the raw input
        if lastFrameTime != 0 && (lastXValue != 0 || lastYValue != 0) {
            var acceleration = pow(MathUtils_dist(0, 0, lastXValue, lastYValue),
                                   MOUSE_MAX_ACCELERATION) // magnitude
            if acceleration > 1 { acceleration = 1 }

            // Compute delta since last tick time
            var deltaX = lastXValue * acceleration * 18
            var deltaY = -lastYValue * acceleration * 18
            let deltaTimeScale = (frameTime - lastFrameTime) / (1.0 / 60.0) // Scale of 1 = 60Hz
            deltaX *= deltaTimeScale
            deltaY *= deltaTimeScale

            let vc = UIWindow.mainWindow?.rootViewController as? SurfaceViewController
            vc?.sendTouchPoint(CGPoint(x: deltaX, y: deltaY), withEvent: ACTION_MOVE_MOTION)
        }
        lastFrameTime = frameTime
    }

    @objc(unregisterControllerCallbacks:)
    class func unregisterControllerCallbacks(_ controller: GCController) {
        guard let gamepad = controller.extendedGamepad else { return }
        gamepad.leftShoulder.pressedChangedHandler = nil
        gamepad.rightShoulder.pressedChangedHandler = nil
        gamepad.leftTrigger.pressedChangedHandler = nil
        gamepad.rightTrigger.pressedChangedHandler = nil
        gamepad.buttonOptions?.pressedChangedHandler = nil
        gamepad.buttonMenu.pressedChangedHandler = nil
        gamepad.buttonHome?.pressedChangedHandler = nil
        gamepad.buttonA.pressedChangedHandler = nil
        gamepad.buttonB.pressedChangedHandler = nil
        gamepad.buttonX.pressedChangedHandler = nil
        gamepad.buttonY.pressedChangedHandler = nil
        gamepad.dpad.up.pressedChangedHandler = nil
        gamepad.dpad.down.pressedChangedHandler = nil
        gamepad.dpad.left.pressedChangedHandler = nil
        gamepad.dpad.right.pressedChangedHandler = nil
        gamepad.leftThumbstick.valueChangedHandler = nil
        gamepad.rightThumbstick.valueChangedHandler = nil
        gamepad.leftThumbstickButton?.pressedChangedHandler = nil
        gamepad.rightThumbstickButton?.pressedChangedHandler = nil
    }
}
