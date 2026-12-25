//
//  SurfaceViewController+LogView.swift
//  Amethyst
//
//  Swift (UIKit) conversion of SurfaceViewController+LogView.m.
//  Same behaviour, order and constants as the Objective-C original;
//  no redesign. Core/graphics code is called as-is through the
//  bridging header (PLLogOutputView.h).
//

import UIKit

extension SurfaceViewController {

    @objc func initCategory_LogView() {
        logOutputView = PLLogOutputView(frame: view.frame)
        logOutputView!.navController.additionalSafeAreaInsets = view.safeAreaInsets
        addChild(logOutputView!.navController)
        rootView!.addSubview(logOutputView!.navController.view)
    }
}
