import UIKit

// Converted from CustomControlsViewController+UndoManager.m (the
// CustomControlsViewController(UndoManager) category) to Swift.
//
// The original registered inverse operations with
// [[undo prepareWithInvocationTarget:self] ...]; the Swift version uses
// registerUndo(withTarget:handler:), which has the same undo/redo and
// setActionName semantics.

extension CustomControlsViewController {

    @objc(doAddButton:atIndex:)
    func doAddButton(_ button: ControlButton, atIndex index: NSNumber) {
        let undo = undoManager

        if let subButton = button as? ControlSubButton {
            undo?.setActionName(localize("custom_controls.button_menu.add_subbutton", nil))

            ctrlView.addSubview(button)
            let drawer = subButton.parentDrawer!
            drawer.buttons.insert(button, at: index.intValue)
            drawer.drawerData.ccMutableArray("buttonProperties")?.insert(button.properties!, at: index.intValue)
            drawer.syncButtons()
        } else if let drawer = button as? ControlDrawer {
            undo?.setActionName(localize("custom_controls.control_menu.add_drawer", nil))

            for case let subButton as ControlSubButton in drawer.buttons {
                ctrlView.addSubview(subButton)
            }
            ctrlView.layoutDictionary.ccMutableArray("mDrawerDataList")?.insert(drawer.drawerData!, at: index.intValue)
            ctrlView.addSubview(button)
        } else if button is ControlJoystick {
            undo?.setActionName(localize("custom_controls.control_menu.add_joystick", nil))
            ctrlView.layoutDictionary.ccMutableArray("mJoystickDataList")?.insert(button.properties!, at: index.intValue)
            ctrlView.addSubview(button)
        } else {
            undo?.setActionName(localize("custom_controls.control_menu.add_button", nil))
            ctrlView.layoutDictionary.ccMutableArray("mControlDataList")?.insert(button.properties!, at: index.intValue)
            ctrlView.addSubview(button)
        }

        undo?.registerUndo(withTarget: self) { target in
            target.doRemoveButton(button)
        }
        if undo?.isUndoing == true {
            undo?.setActionName(localize("Remove", nil))
        }
    }

    @objc func doRemoveButton(_ button: ControlButton) {
        let index: NSNumber
        if let subButton = button as? ControlSubButton {
            let parent = subButton.parentDrawer!
            index = NSNumber(value: parent.drawerData.ccMutableArray("buttonProperties")?.index(of: button.properties!) ?? NSNotFound)
            parent.buttons.remove(button)
            parent.drawerData.ccMutableArray("buttonProperties")?.remove(button.properties!)
            parent.syncButtons()
        } else if let drawer = button as? ControlDrawer {
            index = NSNumber(value: ctrlView.layoutDictionary.ccMutableArray("mDrawerDataList")?.index(of: drawer.drawerData!) ?? NSNotFound)
            for case let subButton as ControlSubButton in drawer.buttons {
                subButton.removeFromSuperview()
            }
            ctrlView.layoutDictionary.ccMutableArray("mDrawerDataList")?.remove(drawer.drawerData!)
        } else if button is ControlJoystick {
            index = NSNumber(value: ctrlView.layoutDictionary.ccMutableArray("mJoystickDataList")?.index(of: button.properties!) ?? NSNotFound)
            ctrlView.layoutDictionary.ccMutableArray("mJoystickDataList")?.remove(button.properties!)
        } else {
            index = NSNumber(value: ctrlView.layoutDictionary.ccMutableArray("mControlDataList")?.index(of: button.properties!) ?? NSNotFound)
            ctrlView.layoutDictionary.ccMutableArray("mControlDataList")?.remove(button.properties!)
        }
        button.removeFromSuperview()
        resizeView.isHidden = true

        let undo = undoManager
        undo?.registerUndo(withTarget: self) { target in
            target.undoRemoveButton(button, atIndex: index)
        }
        if undo?.isUndoing != true {
            undo?.setActionName(localize("Remove", nil))
        }
    }

    @objc(undoRemoveButton:atIndex:)
    func undoRemoveButton(_ button: ControlButton, atIndex index: NSNumber) {
        let undo = undoManager
        if undo?.isUndoing != true {
            undo?.setActionName(localize("Remove", nil))
        }
        doAddButton(button, atIndex: index)
    }

    @objc(doMoveOrResizeButton:from:to:)
    func doMoveOrResizeButton(_ button: ControlButton, from: CGRect, to: CGRect) {
        let undo = undoManager
        undo?.registerUndo(withTarget: self) { target in
            target.doMoveOrResizeButton(button, from: to, to: from)
        }
        if undo?.isUndoing != true {
            if from.size == to.size {
                undo?.setActionName(localize("Move", nil))
            } else {
                undo?.setActionName(localize("Resize", nil))
            }
        }

        button.snapAndAlignX(to.origin.x, Y: to.origin.y)
        button.properties.ccSet("width", NSNumber(value: Double(to.size.width)))
        button.properties.ccSet("height", NSNumber(value: Double(to.size.height)))
        button.update()
        resizeView.frame = CGRect(x: button.frame.maxX, y: button.frame.maxY,
                                  width: resizeView.frame.size.width,
                                  height: resizeView.frame.size.height)
    }

    @objc(doUpdateButton:from:to:)
    func doUpdateButton(_ button: ControlButton, from: NSMutableDictionary, to: NSMutableDictionary) {
        let undo = undoManager
        undo?.registerUndo(withTarget: self) { target in
            target.doUpdateButton(button, from: to, to: from)
        }
        if undo?.isUndoing != true {
            undo?.setActionName(localize("Edit", nil))
        }

        for case let key as String in to.allKeys {
            button.properties.ccSet(key, to.ccValue(key))
        }

        // @try { [button update]; } @catch (NSException *exception) { ... @throw; }
        if let exception = amethystTryCatch({
            button.update()
        }) {
            button.properties.ccSet("dynamicX", from.ccValue("dynamicX"))
            to.ccSet("dynamicX", from.ccValue("dynamicX"))
            button.properties.ccSet("dynamicY", from.ccValue("dynamicY"))
            to.ccSet("dynamicY", from.ccValue("dynamicY"))
            exception.raise()
        }
    }
}
