import UIKit

// Converted from ControlSubButton.h/.m (Objective-C) to Swift (UIKit).

@objc(ControlSubButton)
class ControlSubButton: ControlButton {

    // The Objective-C version overrode setParentDrawer: to copy the
    // visibility properties and re-process the button's properties;
    // didSet preserves that (including messaging a nil drawer, which
    // copied NO/NO).
    @objc weak var parentDrawer: ControlDrawer? {
        didSet {
            // Copy visibility properties
            displayInGame = parentDrawer?.displayInGame ?? false
            displayInMenu = parentDrawer?.displayInMenu ?? false

            preProcessProperties()
            //NSLog(@"DEBUG: SubButton properties %@", self.properties);
        }
    }

    // filterProperties
    override func preProcessProperties() {
        if let parentDrawer = parentDrawer,
           parentDrawer.drawerData.ccString("orientation") != "FREE" {
            properties.ccSet("width", parentDrawer.properties.ccValue("width"))
            properties.ccSet("height", parentDrawer.properties.ccValue("height"))
        }
    }
}
