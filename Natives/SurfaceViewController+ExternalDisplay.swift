//
//  SurfaceViewController+ExternalDisplay.swift
//  Amethyst
//
//  Swift (UIKit) conversion of SurfaceViewController+ExternalDisplay.m.
//  Same behaviour, order, texts and constants as the Objective-C
//  original; no redesign. Core code is called as-is through the
//  bridging header (SceneExternalDelegate.h, utils.h for localize,
//  UIKit+hook.h for UIWindow.externalWindow).
//

import UIKit

extension SurfaceViewController {

    @objc func switchToExternalDisplay() {
        surfaceView!.removeFromSuperview()
        mousePointerView!.removeFromSuperview()

        let noteLabel = UILabel(frame: view.frame)
        noteLabel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        noteLabel.numberOfLines = 0
        noteLabel.textAlignment = .center
        noteLabel.textColor = .white
        noteLabel.text = localize("game.note.airplay", nil)
        touchView!.addSubview(noteLabel)

        let secondWindow = UIWindow.externalWindow!
        secondWindow.rootViewController = UIViewController()
        secondWindow.rootViewController!.view.addSubview(surfaceView!)
        secondWindow.rootViewController!.view.addSubview(mousePointerView!)

        secondWindow.isHidden = false
        updateSavedResolution()
    }

    @objc func switchToInternalDisplay() {
        surfaceView!.removeFromSuperview()
        mousePointerView!.removeFromSuperview()

        let secondWindow = UIWindow.externalWindow!
        secondWindow.isHidden = true

        touchView!.subviews[0].removeFromSuperview()
        touchView!.addSubview(surfaceView!)
        touchView!.addSubview(mousePointerView!)
        updateSavedResolution()
    }
}
