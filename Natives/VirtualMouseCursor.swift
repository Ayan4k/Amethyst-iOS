//
//  VirtualMouseCursor.swift
//  Amethyst
//
//  Swift conversion of VirtualMouseCursor.h/.m. Same class name,
//  selectors, strings, sizes and behaviour; no redesign.
//
//  The bridging header must expose LauncherPreferences.h
//  (getPrefObject/getPrefFloat/setPrefObject). It must NOT import
//  VirtualMouseCursor.h (this file now defines the class).
//

import Foundation
import UIKit

// Shared rendering for the virtual mouse cursor, used by the game surface,
// the Java GUI surface and the Settings preview so all three always show
// exactly the cursor the user picked.
//
// Preferences (control section):
//   mouse_cursor       arrow | dot | cross | custom
//   mouse_cursor_color white | black | red | orange | yellow | green |
//                      blue | purple | pink
//   mouse_scale        existing size slider, percent (25-300)
// A custom image lives at $AME_HOME/virtual_mouse_cursor.png.
@objc(VirtualMouseCursor)
class VirtualMouseCursor: NSObject {

    @objc class func currentShape() -> String {
        let shape = getPrefObject("control.mouse_cursor") as? String
        if shape == "dot" || shape == "cross" || shape == "custom" { return shape! }
        return "arrow"
    }

    @objc class func colorNames() -> [String] {
        return ["white", "black", "red", "orange", "yellow", "green", "blue", "purple", "pink"]
    }

    @objc(colorNamed:)
    class func colorNamed(_ name: String) -> UIColor {
        let colors: [String: UIColor] = [
            "white": .white,
            "black": .black,
            "red": .systemRed,
            "orange": .systemOrange,
            "yellow": .systemYellow,
            "green": .systemGreen,
            "blue": .systemBlue,
            "purple": .systemPurple,
            "pink": .systemPink,
        ]
        return colors[name] ?? .white
    }

    @objc class func currentColorName() -> String {
        let name = getPrefObject("control.mouse_cursor_color") as? String
        return (name != nil && colorNames().contains(name!)) ? name! : "white"
    }

    @objc class func currentColor() -> UIColor {
        return colorNamed(currentColorName())
    }

    @objc(baseSizeForShape:)
    class func baseSize(forShape shape: String) -> CGSize {
        if shape == "dot" { return CGSize(width: 18, height: 18) }
        if shape == "cross" { return CGSize(width: 24, height: 24) }
        if shape == "custom" { return CGSize(width: 27, height: 27) }
        return CGSize(width: 18, height: 27)
    }

    // Base size for the current shape multiplied by control.mouse_scale.
    @objc class func currentCursorSize() -> CGSize {
        var scale = CGFloat(getPrefFloat("control.mouse_scale")) / 100.0
        if scale <= 0 { scale = 1 }
        let base = baseSize(forShape: currentShape())
        return CGSize(width: base.width * scale, height: base.height * scale)
    }

    // Sets image and hotspot alignment: arrow tip at the frame origin,
    // dot/cross/custom centered on it.
    @objc(applyCurrentCursorToImageView:)
    class func applyCurrentCursor(to imageView: UIImageView) {
        imageView.contentMode = .scaleAspectFit
        imageView.image = currentCursorImage()
        if currentShape() == "arrow" {
            imageView.layer.transform = CATransform3DIdentity
        } else {
            let size = currentCursorSize()
            imageView.layer.transform = CATransform3DMakeTranslation(-size.width / 2, -size.height / 2, 0)
        }
    }

    @objc class func customImagePath() -> String {
        let base = getenv("AME_HOME").map { String(cString: $0) } ?? NSTemporaryDirectory()
        return (base as NSString).appendingPathComponent("virtual_mouse_cursor.png")
    }

    @objc class func hasCustomImage() -> Bool {
        return FileManager.default.fileExists(atPath: customImagePath())
    }

    // Saves the image as the custom cursor and selects the custom shape.
    // Selector: saveCustomImage:error:
    @objc class func saveCustomImage(_ image: UIImage) throws {
        guard let data = image.pngData(), !data.isEmpty else {
            throw NSError(domain: "VirtualMouseCursor", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Could not encode the selected image as PNG."])
        }
        try data.write(to: URL(fileURLWithPath: customImagePath()), options: .atomic)
        setPrefObject("control.mouse_cursor", "custom")
        NSLog("[Amethyst] Virtual mouse custom cursor saved: %@", customImagePath())
    }

    // Deletes the custom image and falls back to the arrow shape.
    @objc class func removeCustomImage() {
        try? FileManager.default.removeItem(atPath: customImagePath())
        if currentShape() == "custom" { setPrefObject("control.mouse_cursor", "arrow") }
        NSLog("[Amethyst] Virtual mouse custom cursor removed")
    }

    // Rendered at the current shape/color, sized for currentCursorSize.
    @objc class func currentCursorImage() -> UIImage {
        var shape = currentShape()
        if shape == "custom" {
            if let custom = UIImage(contentsOfFile: customImagePath()) {
                return custom
            }
            shape = "arrow" // selected custom image is gone; never show nothing
        }

        let color = currentColor()
        // Outline in the opposite tone so the cursor stays visible on any scene.
        let outline: UIColor = currentColorName() == "black" ? .white : .black
        let size = baseSize(forShape: shape)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        format.scale = 3
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let ctx = context.cgContext
            if shape == "dot" {
                let rect = CGRect(x: 0, y: 0, width: size.width, height: size.height)
                    .insetBy(dx: 2, dy: 2)
                color.setFill()
                outline.setStroke()
                ctx.setLineWidth(2)
                ctx.fillEllipse(in: rect)
                ctx.strokeEllipse(in: rect)
            } else if shape == "cross" {
                let midX = size.width / 2
                let midY = size.height / 2
                let gap: CGFloat = 3
                ctx.setLineCap(.round)
                for pass in 0..<2 {
                    (pass == 0 ? outline : color).setStroke()
                    ctx.setLineWidth(pass == 0 ? 5 : 2.5)
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: midX, y: 1))
                    ctx.addLine(to: CGPoint(x: midX, y: midY - gap))
                    ctx.move(to: CGPoint(x: midX, y: midY + gap))
                    ctx.addLine(to: CGPoint(x: midX, y: size.height - 1))
                    ctx.move(to: CGPoint(x: 1, y: midY))
                    ctx.addLine(to: CGPoint(x: midX - gap, y: midY))
                    ctx.move(to: CGPoint(x: midX + gap, y: midY))
                    ctx.addLine(to: CGPoint(x: size.width - 1, y: midY))
                    ctx.strokePath()
                }
            } else {
                // Classic arrow, tip at the top-left origin (the hotspot).
                let path = UIBezierPath()
                path.move(to: CGPoint(x: 1, y: 1))
                path.addLine(to: CGPoint(x: 1, y: size.height - 2))
                path.addLine(to: CGPoint(x: size.width * 0.38, y: size.height * 0.72))
                path.addLine(to: CGPoint(x: size.width * 0.58, y: size.height - 1))
                path.addLine(to: CGPoint(x: size.width * 0.78, y: size.height * 0.92))
                path.addLine(to: CGPoint(x: size.width * 0.58, y: size.height * 0.62))
                path.addLine(to: CGPoint(x: size.width - 1, y: size.height * 0.62))
                path.close()
                path.lineJoinStyle = .round
                color.setFill()
                path.fill()
                outline.setStroke()
                path.lineWidth = 1.5
                path.stroke()
            }
        }
    }
}
