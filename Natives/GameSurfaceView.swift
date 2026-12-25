//
//  GameSurfaceView.swift
//  Amethyst
//
//  Swift conversion of GameSurfaceView.h/.m. Same class name and
//  behaviour; no redesign.
//
//  The bridging header must expose PLProfiles.h. It must NOT import
//  GameSurfaceView.h or VulkanSurface.h (this file and
//  VulkanSurface.swift now define them; AMUpdateVulkanSurfaceGeometry
//  is the @_cdecl function in VulkanSurface.swift).
//

import MetalKit
import QuartzCore
import UIKit

@objc(GameSurfaceView)
class GameSurfaceView: UIView {

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.drawsAsynchronously = true
        layer.isOpaque = true
    }

    required init?(coder: NSCoder) {
        // The original only overrode initWithFrame:; initWithCoder:
        // fell through to UIView without the layer setup above.
        super.init(coder: coder)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        AMUpdateVulkanSurfaceGeometry(self)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        AMUpdateVulkanSurfaceGeometry(self)
    }

    override class var layerClass: AnyClass {
        // ame_renderer_from_name(renderer) == AME_RENDERER_ZINK in the
        // original (renderer_info.h): Zink is exactly the renderer
        // names starting with "libOSMesa" (RENDERER_NAME_VK_ZINK is
        // "libOSMesa.8.dylib"); a nil renderer name was UNKNOWN.
        let renderer = PLProfiles.resolveKey(forCurrentProfile: "renderer")
        if renderer?.hasPrefix("libOSMesa") == true {
            return CALayer.self
        } else {
            return CAMetalLayer.self
        }
    }
}
