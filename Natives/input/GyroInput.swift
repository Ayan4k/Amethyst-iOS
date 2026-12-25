//
//  GyroInput.swift
//  Amethyst
//
//  Swift conversion of input/GyroInput.h/.m. Same class name,
//  selectors, constants and behaviour; no redesign.
//
//  The bridging header must expose utils.h (isGrabbing, windowWidth,
//  windowHeight via environ.h). It must NOT import input/GyroInput.h
//  (this file now defines the class).
//

import CoreMotion
import Foundation
import QuartzCore
import UIKit

// File statics from the original .m (no C symbols exported).
private var gyroLastXValue: CGFloat = 0
private var gyroLastYValue: CGFloat = 0
private var gyroLastFrameTime: CGFloat = 0
private var gyroSensitivity: CGFloat = 0
private var gyroInvertX: Int32 = 0
private var gyroInvertAxis = false
private var gyroSwapAxis = false
private var cmInstance: CMMotionManager?

@objc(GyroInput)
class GyroInput: NSObject {

    @objc class func updateOrientation() {
        // windows[0] in the original; a nil scene gave
        // UIInterfaceOrientationUnknown there.
        let orientation = UIApplication.shared.windows[0].windowScene?.interfaceOrientation ?? .unknown
        gyroInvertAxis =
            orientation == .portraitUpsideDown ||
            orientation == .landscapeLeft
        gyroSwapAxis = orientation.isPortrait
        // FIXME: camera jumps upon rotating screen
    }

    @objc(updateSensitivity:invertXAxis:)
    class func updateSensitivity(_ sensitivity: Int32, invertXAxis invertX: Bool) {
        if cmInstance == nil {
            cmInstance = CMMotionManager()
        }
        gyroSensitivity = CGFloat(sensitivity) / 100.0
        if sensitivity > 0 {
            gyroInvertX = invertX ? 1 : -1
            updateOrientation()
            cmInstance?.startDeviceMotionUpdates()
        } else {
            gyroLastXValue = 0
            gyroLastYValue = 0
            gyroLastFrameTime = 0
            cmInstance?.stopDeviceMotionUpdates()
        }
    }

    @objc class func tick() {
        if isGrabbing == 0 || gyroSensitivity == 0 {
            gyroLastFrameTime = 0
            return
        }

        // Compute delta since last tick time
        let frameTime = CACurrentMediaTime()
        var factor = gyroSensitivity
        if gyroLastFrameTime != 0 {
            let deltaTimeScale = (frameTime - gyroLastFrameTime) / (1.0 / 60.0) // Scale of 1 = 60Hz
            factor *= CGFloat(deltaTimeScale)
        }

        // 100% sensitivity -> 1:1 ratio between real world and ingame camera
        if gyroInvertAxis {
            factor *= -1
        }
        // Messaging a nil deviceMotion gave a zero rotationRate in
        // the original.
        let rotationRate = cmInstance?.deviceMotion?.rotationRate ?? CMRotationRate(x: 0, y: 0, z: 0)
        if gyroSwapAxis {
            gyroLastXValue = CGFloat(rotationRate.y / (Double.pi * 90)) * CGFloat(windowWidth) * factor * CGFloat(gyroInvertX)
            gyroLastYValue = -CGFloat(rotationRate.x / (Double.pi * 180)) * CGFloat(windowHeight) * factor
        } else {
            gyroLastXValue = CGFloat(rotationRate.x / (Double.pi * 180)) * CGFloat(windowWidth) * factor * CGFloat(gyroInvertX)
            gyroLastYValue = CGFloat(rotationRate.y / (Double.pi * 90)) * CGFloat(windowHeight) * factor
        }

        let vc = UIWindow.mainWindow?.rootViewController as? SurfaceViewController
        vc?.sendTouchPoint(CGPoint(x: gyroLastXValue, y: gyroLastYValue), withEvent: ACTION_MOVE_MOTION)

        gyroLastFrameTime = CGFloat(frameTime)
    }
}
