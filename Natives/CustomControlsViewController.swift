import UIKit

// Converted from CustomControlsViewController.h/.m (Objective-C) to Swift
// (UIKit). Same class names, selectors (note the no-colon menu actions),
// texts, order and constants as the original; no redesign.
//
// typedef NSString* (^GetDefaultCtrlBlock)();
// typedef void (^SetDefaultCtrlBlock)(NSString *);

@objc(ControlHandleView)
class ControlHandleView: UIView {
    @objc weak var target: ControlButton?
}

@objc(CustomControlsViewController)
class CustomControlsViewController: UIViewController, UIGestureRecognizerDelegate, UIPopoverPresentationControllerDelegate {

    @objc var selectOnSave: Bool = false
    @objc var getDefaultCtrl: (() -> String?)!
    @objc var setDefaultCtrl: ((String) -> Void)!

    @objc var currentGesture: UIGestureRecognizer!

    @objc var ctrlView: ControlLayout!
    @objc var resizeView: ControlHandleView!

    private var currentFileName: String!
    private var selectedPoint: CGRect = .zero
    private var navigationBar: UINavigationBar!

    // static CGPoint previous in panControlArea:/pinchControlArea:,
    // static CGRect origButtonRect in onTouch:/onTouchButtonHandleView:
    private static var panPrevious: CGPoint = .zero
    private static var pinchPrevious: CGPoint = .zero
    private static var onTouchOrigButtonRect: CGRect = .zero
    private static var onTouchButtonHandleOrigButtonRect: CGRect = .zero

    // #define isInGame [self.presentingViewController respondsToSelector:@selector(loadCustomControls)]
    private var isInGame: Bool {
        return presentingViewController?.responds(to: Selector("loadCustomControls")) ?? false
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        undoManager?.removeAllActions()
        view.backgroundColor = UIColor(white: 0.2, alpha: 0.5)
        isControlModifiable = true

        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        setNeedsUpdateOfHomeIndicatorAutoHidden()

        let insets = UIApplication.shared.windows.first?.safeAreaInsets ?? .zero

        let guideLabel = UILabel(frame: view.frame)
        guideLabel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        guideLabel.numberOfLines = 0
        guideLabel.textAlignment = .center
        guideLabel.textColor = .white
        guideLabel.text = localize("custom_controls.hint", nil)
        view.addSubview(guideLabel)

        ctrlView = ControlLayout(frame: getSafeArea(view.frame))
        ctrlView.layer.borderColor = UIColor.label.cgColor
        view.addSubview(ctrlView)

        // Prepare the navigation bar for safe area customization
        let navigationItem = UINavigationItem()
        let segmentedControl = UISegmentedControl(items: ["None", "Default", "Custom"])
        segmentedControl.addTarget(self, action: #selector(changeSafeAreaSelection(_:)), for: .valueChanged)
        segmentedControl.setEnabled((insets.left + insets.right) > 0, forSegmentAt: 1)
        loadSafeAreaSelection(for: segmentedControl)
        navigationItem.titleView = segmentedControl
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(actionMenuSafeAreaCancel))
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(actionMenuSafeAreaDone))
        navigationBar = UINavigationBar(frame: CGRect(x: 0, y: 0, width: view.frame.size.width, height: 44.0))
        navigationBar.autoresizingMask = .flexibleWidth
        navigationBar.isHidden = true
        navigationBar.items = [navigationItem]
        navigationBar.isTranslucent = true
        view.addSubview(navigationBar)

        // Unused in the original, kept for parity.
        let buttonScale = CGFloat(getPrefFloat("control.button_scale")) / 100.0
        _ = buttonScale

        resizeView = ControlHandleView(frame: CGRect(x: 0, y: 0, width: 30, height: 30))
        resizeView.backgroundColor = view.tintColor
        resizeView.layer.cornerRadius = resizeView.frame.size.width / 2
        resizeView.clipsToBounds = true
        resizeView.isHidden = true
        resizeView.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(onTouch(_:))))
        view.addSubview(resizeView)

        let panGesture = UIPanGestureRecognizer(target: self, action: #selector(panControlArea(_:)))
        panGesture.delegate = self
        panGesture.maximumNumberOfTouches = 1
        ctrlView.addGestureRecognizer(panGesture)

        let pinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(pinchControlArea(_:)))
        pinchGesture.delegate = self
        ctrlView.addGestureRecognizer(pinchGesture)

        let longpressGesture = UILongPressGestureRecognizer(target: self, action: #selector(showControlPopover(_:)))
        longpressGesture.minimumPressDuration = 0.5
        ctrlView.addGestureRecognizer(longpressGesture)
        let fileName = getDefaultCtrl()
        currentFileName = fileName.map { ($0 as NSString).deletingPathExtension }
        // [NSString stringWithFormat:@"%@"] of a nil file name in the
        // original produced "(null)" in the controlmap path.
        loadControlFile(fileName ?? "(null)")
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isControlModifiable = false
        if isInGame {
            _ = presentingViewController?.perform(Selector("loadCustomControls"))
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        return gestureRecognizer.view != view || !resizeView.frame.contains(gestureRecognizer.location(in: view))
    }

    /*
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return true
    }
    */

    @objc func panControlArea(_ sender: UIPanGestureRecognizer) {
        if sender.state == .began {
            setButtonMenuVisible(for: nil)
            resizeView.isHidden = ctrlView.layer.borderWidth == 0
            resizeView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner]
            CustomControlsViewController.panPrevious = sender.location(in: view)
            return
        } else if navigationBar.isHidden {
            return
        }

        let current = sender.location(in: view)

        var rect = ctrlView.frame
        rect.origin.x = clamp(rect.origin.x + current.x - CustomControlsViewController.panPrevious.x, 0, view.frame.size.width - rect.size.width)
        rect.origin.y = clamp(rect.origin.y + current.y - CustomControlsViewController.panPrevious.y, 0, view.frame.size.height - rect.size.height)
        ctrlView.frame = rect

        resizeView.frame = CGRect(x: ctrlView.frame.maxX - resizeView.frame.size.width,
                                  y: ctrlView.frame.maxY - resizeView.frame.size.height,
                                  width: resizeView.frame.size.width,
                                  height: resizeView.frame.size.height)

        CustomControlsViewController.panPrevious = current
    }

    @objc func pinchControlArea(_ sender: UIPinchGestureRecognizer) {
        if sender.numberOfTouches < 2 || navigationBar.isHidden {
            return
        }

        let current = sender.location(in: view)
        if sender.state == .began {
            CustomControlsViewController.pinchPrevious = current
            return
        }

        ctrlView.frame = CGRect(
            x: clamp(ctrlView.frame.origin.x + current.x - CustomControlsViewController.pinchPrevious.x, 0, view.frame.size.width - ctrlView.frame.size.width),
            y: clamp(ctrlView.frame.origin.y + current.y - CustomControlsViewController.pinchPrevious.y, 0, view.frame.size.height - ctrlView.frame.size.height),
            width: clamp(ctrlView.frame.size.width * sender.scale, view.frame.size.width / 2, view.frame.size.width),
            height: clamp(ctrlView.frame.size.height * sender.scale, view.frame.size.height / 2, view.frame.size.height))
        resizeView.frame = CGRect(x: ctrlView.frame.maxX, y: ctrlView.frame.maxY,
                                  width: resizeView.frame.size.width,
                                  height: resizeView.frame.size.height)

        CustomControlsViewController.pinchPrevious = current

        sender.scale = 1.0
    }

    @objc func loadControlFile(_ file: String) {
        ctrlView.loadControlFile(file)
        for case let button as ControlButton in ctrlView.subviews {
            button.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(showControlPopover(_:))))
            button.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(onTouch(_:))))
        }
    }

    override func viewDidLayoutSubviews() {
        if navigationBar.isHidden {
            ctrlView.frame = getSafeArea(view.frame)
        }

        // Update dynamic position for each view
        for view in ctrlView.subviews {
            if let button = view as? ControlButton {
                button.update()
            }
        }
    }

    @objc func changeSafeAreaSelection(_ sender: UISegmentedControl) {
        switch sender.selectedSegmentIndex {
        case 0:
            ctrlView.frame = view.frame
        case 1:
            ctrlView.frame = view.frame.inset(by: getDefaultSafeArea())
        case 2:
            ctrlView.frame = getSafeArea(view.frame)
        default:
            break
        }
        ctrlView.isUserInteractionEnabled = sender.selectedSegmentIndex == 2
        resizeView.isHidden = sender.selectedSegmentIndex != 2
    }

    @objc(loadSafeAreaSelectionFor:)
    func loadSafeAreaSelection(for control: UISegmentedControl) {
        if ctrlView.frame == UIScreen.main.bounds {
            control.selectedSegmentIndex = 0
        } else {
            control.selectedSegmentIndex = (ctrlView.frame != view.frame.inset(by: getDefaultSafeArea()) ? 1 : 0) + 1
        }
    }

    @objc func showControlPopover(_ sender: UIGestureRecognizer) {
        currentGesture = sender

        if sender.state != .began && sender.state != .ended {
            return
        }

        let menuController = UIMenuController.shared

        if !(sender.view is ControlButton) {
            let actionExit = UIMenuItem(title: localize("custom_controls.control_menu.exit", nil), action: #selector(actionMenuExit))
            let actionSave = UIMenuItem(title: localize("custom_controls.control_menu.save", nil), action: #selector(actionMenuSave))
            let actionLoad = UIMenuItem(title: localize("custom_controls.control_menu.load", nil), action: #selector(actionMenuLoad))
            let actionSafeArea = UIMenuItem(title: localize("custom_controls.control_menu.safe_area", nil), action: #selector(actionMenuSafeArea))
            let actionAddButton = UIMenuItem(title: localize("custom_controls.control_menu.add_button", nil), action: #selector(actionMenuAddButton))
            let actionAddDrawer = UIMenuItem(title: localize("custom_controls.control_menu.add_drawer", nil), action: #selector(actionMenuAddDrawer))
            let actionAddJoystick = UIMenuItem(title: localize("custom_controls.control_menu.add_joystick", nil), action: #selector(actionMenuAddJoystick))
            menuController.menuItems = [actionExit, actionSave, actionLoad, actionSafeArea, actionAddButton, actionAddDrawer, actionAddJoystick]

            let point = sender.location(in: sender.view)
            selectedPoint = CGRect(x: point.x, y: point.y, width: 1.0, height: 1.0)
        } else {
            let actionEdit = UIMenuItem(title: localize("Edit", nil), action: #selector(actionMenuBtnEdit))
            let actionDuplicate = UIMenuItem(title: localize("Duplicate", nil), action: #selector(actionMenuBtnDuplicate))
            let actionDelete = UIMenuItem(title: localize("Remove", nil), action: #selector(actionMenuBtnDelete))
            if sender.view is ControlDrawer {
                let actionAddSubButton = UIMenuItem(title: localize("custom_controls.button_menu.add_subbutton", nil), action: #selector(actionMenuAddSubButton))
                menuController.menuItems = [actionEdit, actionDuplicate, actionDelete, actionAddSubButton]
            } else {
                menuController.menuItems = [actionEdit, actionDuplicate, actionDelete]
            }
            selectedPoint = sender.view!.bounds
        }

        if sender.view != ctrlView {
            _ = ctrlView.becomeFirstResponder()
        }
        _ = sender.view?.becomeFirstResponder()

        resizeView.isHidden = sender.view == ctrlView
        setButtonMenuVisible(for: sender.view)
    }

    @objc func actionMenuExit() {
        if undoManager?.canUndo == true {
            actionMenuSave(withExit: true)
            return
        }
        dismiss(animated: !isInGame, completion: nil)
    }

    @objc(actionMenuSaveWithExit:)
    func actionMenuSave(withExit exit: Bool) {
        let controller = UIAlertController(title: localize("custom_controls.control_menu.save", nil),
                                           message: exit ? localize("custom_controls.control_menu.exit.warn", nil) : "",
                                           preferredStyle: .alert)
        controller.addTextField { textField in
            textField.placeholder = "Name"
            textField.text = self.currentFileName
            textField.clearButtonMode = .whileEditing
            textField.borderStyle = .roundedRect
        }
        controller.addAction(UIAlertAction(title: localize("OK", nil), style: .default) { _ in
            let textFields = controller.textFields!
            let field = textFields[0]
            let jsonData: Data
            do {
                jsonData = try JSONSerialization.data(withJSONObject: self.ctrlView.layoutDictionary!, options: .prettyPrinted)
            } catch {
                showDialog(localize("custom_controls.control_menu.save.error.json", nil), (error as NSError).localizedDescription)
                return
            }
            do {
                try (jsonData as NSData).write(toFile: String(format: "%@/controlmap/%@.json", ameHome(), field.text ?? ""), options: .atomic)
            } catch {
                showDialog(localize("custom_controls.control_menu.save.error.write", nil), (error as NSError).localizedDescription)
                return
            }

            if self.selectOnSave {
                self.setDefaultCtrl((field.text! as NSString).appendingPathExtension("json")!)
            }
            if exit {
                self.dismiss(animated: !self.isInGame, completion: nil)
            }

            self.currentFileName = field.text
            self.undoManager?.removeAllActions()
        })
        if exit {
            controller.addAction(UIAlertAction(title: localize("custom_controls.control_menu.discard_changes", nil), style: .destructive) { _ in
                self.dismiss(animated: !self.isInGame, completion: nil)
            })
        }
        controller.addAction(UIAlertAction(title: localize("Cancel", nil), style: .cancel, handler: nil))
        present(controller, animated: true, completion: nil)
    }

    @objc func actionMenuSave() {
        actionMenuSave(withExit: false)
    }

    @objc(actionOpenFilePicker:)
    func actionOpenFilePicker(_ handler: @escaping (String) -> Void) {
        let vc = FileListViewController()
        vc.listPath = String(format: "%@/controlmap", ameHome())
        vc.whenItemSelected = handler
        vc.modalPresentationStyle = .popover
        vc.preferredContentSize = CGSize(width: 350, height: 250)

        let popoverController = vc.popoverPresentationController!
        popoverController.sourceView = view
        popoverController.sourceRect = selectedPoint
        popoverController.permittedArrowDirections = .any
        popoverController.delegate = self
        present(vc, animated: true, completion: nil)
    }

    @objc func actionMenuLoad() {
        actionOpenFilePicker { name in
            self.currentFileName = name
            let name = String(format: "%@.json", name)
            self.loadControlFile(name)
            self.setDefaultCtrl(name)
        }
    }

    @objc func actionMenuSafeArea() {
        // Set _UIBarBackground alpha to 0.8
        navigationBar.subviews[0].alpha = 0.8

        let isCustom = (navigationBar.items![0].titleView as! UISegmentedControl).selectedSegmentIndex == 2

        navigationBar.isHidden = !navigationBar.isHidden
        ctrlView.layer.borderWidth = navigationBar.isHidden ? 0 : 2
        ctrlView.isUserInteractionEnabled = navigationBar.isHidden || isCustom
        resizeView.frame = CGRect(x: ctrlView.frame.maxX, y: ctrlView.frame.maxY,
                                  width: resizeView.frame.size.width,
                                  height: resizeView.frame.size.height)
        resizeView.isHidden = navigationBar.isHidden || !isCustom
        resizeView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner]
        resizeView.target = nil
    }

    @objc func actionMenuSafeAreaCancel() {
        ctrlView.frame = getSafeArea(view.frame)
        actionMenuSafeArea()
    }

    @objc func actionMenuSafeAreaDone() {
        setSafeArea(view.frame.size, ctrlView.frame)
        actionMenuSafeArea()
    }

    @objc(actionMenuAddButtonWithDrawer:)
    func actionMenuAddButton(withDrawer drawer: ControlDrawer?) {
        let dict = NSMutableDictionary()
        dict.ccSet("name", "New" as NSString)
        dict.ccSet("keycodes", NSMutableArray(array: [0, 0, 0, 0]))
        dict.ccSet("dynamicX", "0" as NSString)
        dict.ccSet("dynamicY", "0" as NSString)
        dict.ccSet("width", NSNumber(value: 50.0))
        dict.ccSet("height", NSNumber(value: 50.0))
        dict.ccSet("opacity", NSNumber(value: 1))
        dict.ccSet("cornerRadius", NSNumber(value: 0))
        dict.ccSet("bgColor", NSNumber(value: Int32(bitPattern: 0x4d000000)))
        let button: ControlButton
        if drawer == nil {
            dict.ccSet("displayInGame", NSNumber(value: true))
            dict.ccSet("displayInMenu", NSNumber(value: true))
            button = ControlButton.button(withProperties: dict)
            doAddButton(button, atIndex: NSNumber(value: ctrlView.layoutDictionary.ccMutableArray("mControlDataList")?.count ?? 0))
            button.snapAndAlignX(selectedPoint.origin.x - 25.0, Y: selectedPoint.origin.y - 25.0)
            button.update()
        } else {
            button = ControlSubButton.button(withProperties: dict)
            (button as! ControlSubButton).parentDrawer = drawer
            doAddButton(button, atIndex: NSNumber(value: drawer!.buttons.count))
            button.snapAndAlignX(selectedPoint.origin.x - 25.0, Y: selectedPoint.origin.y - 25.0)
            button.update()
            drawer!.syncButtons()
        }

        button.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(showControlPopover(_:))))
        button.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(onTouch(_:))))
    }

    @objc func actionMenuAddButton() {
        actionMenuAddButton(withDrawer: nil)
    }

    @objc func actionMenuAddDrawer() {
        let properties = NSMutableDictionary()
        properties.ccSet("name", "New" as NSString)
        properties.ccSet("dynamicX", "0" as NSString)
        properties.ccSet("dynamicY", "0" as NSString)
        properties.ccSet("width", NSNumber(value: 50.0))
        properties.ccSet("height", NSNumber(value: 50.0))
        properties.ccSet("opacity", NSNumber(value: 1))
        properties.ccSet("cornerRadius", NSNumber(value: 0))
        properties.ccSet("bgColor", NSNumber(value: Int32(bitPattern: 0x4d000000)))
        properties.ccSet("displayInGame", NSNumber(value: true))
        properties.ccSet("displayInMenu", NSNumber(value: true))
        let data = NSMutableDictionary()
        data.ccSet("orientation", "FREE" as NSString)
        data.ccSet("properties", properties)
        data.ccSet("buttonProperties", NSMutableArray())
        let button = ControlDrawer.button(withData: data)
        doAddButton(button, atIndex: NSNumber(value: ctrlView.layoutDictionary.ccMutableArray("mDrawerDataList")?.count ?? 0))
        button.snapAndAlignX(selectedPoint.origin.x - 25.0, Y: selectedPoint.origin.y - 25.0)
        button.update()

        button.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(showControlPopover(_:))))
        button.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(onTouch(_:))))
    }

    @objc func actionMenuAddSubButton() {
        selectedPoint = CGRect(x: currentGesture.view!.frame.origin.x + 25.0,
                               y: currentGesture.view!.frame.origin.y + 25.0,
                               width: 1.0, height: 1.0)
        actionMenuAddButton(withDrawer: currentGesture.view as? ControlDrawer)
    }

    @objc func actionMenuAddJoystick() {
        let dict = NSMutableDictionary()
        dict.ccSet("dynamicX", "0" as NSString)
        dict.ccSet("dynamicY", "0" as NSString)
        dict.ccSet("width", NSNumber(value: 100.0))
        dict.ccSet("height", NSNumber(value: 100.0))
        dict.ccSet("opacity", NSNumber(value: 1))
        dict.ccSet("bgColor", NSNumber(value: Int32(bitPattern: 0x4d000000)))
        dict.ccSet("strokeColor", NSNumber(value: Int32(bitPattern: 0xffffffff)))
        dict.ccSet("displayInGame", NSNumber(value: true))
        dict.ccSet("displayInMenu", NSNumber(value: true))
        dict.ccSet("forwardLock", NSNumber(value: false))
        let button = ControlJoystick.button(withProperties: dict)
        doAddButton(button, atIndex: NSNumber(value: ctrlView.layoutDictionary.ccMutableArray("mJoystickDataList")?.count ?? 0))
        button.snapAndAlignX(selectedPoint.origin.x - 25.0, Y: selectedPoint.origin.y - 25.0)
        button.update()
        button.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(showControlPopover(_:))))
        button.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(onTouch(_:))))
    }

    // Deep-copy a button's saved data. The layout is JSON, so a JSON round
    // trip copies every nested dictionary/array (keycodes, drawer sub-buttons)
    // instead of sharing them with the original button.
    @objc func deepCopyControlData(_ data: NSDictionary) -> NSMutableDictionary {
        guard let json = try? JSONSerialization.data(withJSONObject: data, options: []),
              let copy = (try? JSONSerialization.jsonObject(with: json, options: .mutableContainers)) as? NSMutableDictionary else {
            return data.mutableCopy() as! NSMutableDictionary
        }
        return copy
    }

    @objc(addEditorGesturesToButton:)
    func addEditorGestures(to button: ControlButton) {
        button.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(showControlPopover(_:))))
        button.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(onTouch(_:))))
    }

    @objc func actionMenuBtnDuplicate() {
        guard let source = currentGesture.view as? ControlButton else { return }

        let button: ControlButton
        if let sourceDrawer = source as? ControlDrawer {
            let data = deepCopyControlData(sourceDrawer.drawerData)
            if !(data.ccValue("buttonProperties") is NSMutableArray) {
                data.ccSet("buttonProperties", NSMutableArray())
            }
            let drawer = ControlDrawer.button(withData: data)
            drawer.areButtonsVisible = true
            for case let subProperties as NSMutableDictionary in data.ccMutableArray("buttonProperties") ?? NSMutableArray() {
                let subButton = ControlSubButton.button(withProperties: subProperties)
                drawer.addButton(subButton)
                addEditorGestures(to: subButton)
            }
            button = drawer
            doAddButton(button, atIndex: NSNumber(value: ctrlView.layoutDictionary.ccMutableArray("mDrawerDataList")?.count ?? 0))
        } else if let sourceSubButton = source as? ControlSubButton {
            guard let parent = sourceSubButton.parentDrawer else { return }
            button = ControlSubButton.button(withProperties: deepCopyControlData(source.properties))
            (button as! ControlSubButton).parentDrawer = parent
            doAddButton(button, atIndex: NSNumber(value: parent.buttons.count))
            parent.syncButtons()
        } else if source is ControlJoystick {
            button = ControlJoystick.button(withProperties: deepCopyControlData(source.properties))
            doAddButton(button, atIndex: NSNumber(value: ctrlView.layoutDictionary.ccMutableArray("mJoystickDataList")?.count ?? 0))
        } else {
            button = ControlButton.button(withProperties: deepCopyControlData(source.properties))
            doAddButton(button, atIndex: NSNumber(value: ctrlView.layoutDictionary.ccMutableArray("mControlDataList")?.count ?? 0))
        }
        undoManager?.actionName = localize("Duplicate", nil)

        // Offset the copy from the original so it is visible, staying on screen.
        // A sub-button in a non-FREE drawer is positioned by the drawer instead.
        let drawerPositionsButton = button is ControlSubButton &&
            (button as! ControlSubButton).parentDrawer?.drawerData.ccString("orientation") != "FREE"
        if !drawerPositionsButton {
            let maxX = max(0, ctrlView.bounds.size.width - source.frame.size.width)
            let maxY = max(0, ctrlView.bounds.size.height - source.frame.size.height)
            var x = source.frame.origin.x + 20.0
            var y = source.frame.origin.y + 20.0
            if x > maxX { x = source.frame.origin.x - 20.0 }
            if y > maxY { y = source.frame.origin.y - 20.0 }
            button.snapAndAlignX(clamp(x, 0, maxX), Y: clamp(y, 0, maxY))
        }
        button.update()
        if let drawer = button as? ControlDrawer,
           drawer.drawerData.ccString("orientation") == "FREE" {
            // FREE sub-buttons keep their own positions, so move them with the drawer.
            let dx = button.frame.origin.x - source.frame.origin.x
            let dy = button.frame.origin.y - source.frame.origin.y
            for case let subButton as ControlSubButton in drawer.buttons {
                let maxX = max(0, ctrlView.bounds.size.width - subButton.frame.size.width)
                let maxY = max(0, ctrlView.bounds.size.height - subButton.frame.size.height)
                subButton.snapAndAlignX(clamp(subButton.frame.origin.x + dx, 0, maxX),
                                        Y: clamp(subButton.frame.origin.y + dy, 0, maxY))
                subButton.update()
            }
        }
        addEditorGestures(to: button)

        selectedPoint = button.bounds
        setButtonMenuVisible(for: button)
    }

    @objc func actionMenuBtnDelete() {
        resizeView.isHidden = true
        let button = currentGesture.view as! ControlButton
        doRemoveButton(button)
    }

    @objc func actionMenuBtnEdit() {
        let vc = CCMenuViewController()
        vc.modalPresentationStyle = .overFullScreen
        vc.modalTransitionStyle = .crossDissolve
        vc.preferredContentSize = view.frame.size
        if !(currentGesture is UILongPressGestureRecognizer) {
            vc.targetButton = currentGesture.view as? ControlButton
        }
        present(vc, animated: true, completion: nil)
    }

    @objc(setButtonMenuVisibleForView:)
    func setButtonMenuVisible(for view: UIView?) {
        resizeView.layer.maskedCorners = [.layerMaxXMaxYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner]
        resizeView.target = view as? ControlButton
        let menuController = UIMenuController.shared
        if let view = view {
            menuController.showMenu(from: view, rect: selectedPoint)
        } else {
            menuController.hideMenu()
        }

        if let view = view {
            let origin = ctrlView.convert(view.frame.origin, to: self.view)
            resizeView.frame = CGRect(x: origin.x + view.frame.size.width,
                                      y: origin.y + view.frame.size.height,
                                      width: resizeView.frame.size.width,
                                      height: resizeView.frame.size.height)
        }
    }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        return .all
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        return getPrefBool("debug.debug_hide_home_indicator")
    }

    override var prefersStatusBarHidden: Bool {
        return true
    }

    @objc func onTouchAreaHandleView(_ sender: UIPanGestureRecognizer) {
        if sender.state != .changed { return }
        let translation = sender.translation(in: sender.view)

        // Perform safe area resize
        var targetFrame = ctrlView.frame
        targetFrame.size.width += translation.x
        targetFrame.size.height += translation.y
        ctrlView.frame = targetFrame

        // Keep track of handle view location
        targetFrame = resizeView.frame
        targetFrame.origin.x = ctrlView.frame.maxX - targetFrame.size.width
        targetFrame.origin.y = ctrlView.frame.maxY - targetFrame.size.height
        resizeView.frame = targetFrame

        sender.setTranslation(.zero, in: sender.view)
    }

    @objc func onTouchButtonHandleView(_ sender: UIPanGestureRecognizer) {
        let translation = sender.translation(in: sender.view)

        switch sender.state {
        case .began:
            // Save old button frame
            CustomControlsViewController.onTouchButtonHandleOrigButtonRect = resizeView.target!.frame
        case .changed:
            // Perform button resize
            let width = max(10, resizeView.target!.properties.ccFloat("width") + translation.x)
            let height = max(10, resizeView.target!.properties.ccFloat("height") + translation.y)
            resizeView.target!.properties.ccSet("width", NSNumber(value: Double(width)))
            resizeView.target!.properties.ccSet("height", NSNumber(value: Double(height)))
            resizeView.target!.update()
            sender.setTranslation(.zero, in: sender.view)

            // Keep track of handle view location
            resizeView.frame = CGRect(x: resizeView.target!.frame.maxX, y: resizeView.target!.frame.maxY,
                                      width: resizeView.frame.size.width,
                                      height: resizeView.frame.size.height)
        case .cancelled, .ended:
            doMoveOrResizeButton(resizeView.target!,
                                 from: CustomControlsViewController.onTouchButtonHandleOrigButtonRect,
                                 to: resizeView.target!.frame)
        default:
            break
        }
    }

    @objc func onTouch(_ sender: UIPanGestureRecognizer) {
        if sender.view is ControlHandleView {
            if resizeView.target == nil {
                onTouchAreaHandleView(sender)
            } else if resizeView.target is ControlButton {
                onTouchButtonHandleView(sender)
            }
            return
        }

        let translation = sender.translation(in: sender.view)

        let button = sender.view as! ControlButton
        if let subButton = button as? ControlSubButton,
           subButton.parentDrawer?.drawerData.ccString("orientation") != "FREE" {
            return
        }

        switch sender.state {
        case .began:
            CustomControlsViewController.onTouchOrigButtonRect = button.frame
            setButtonMenuVisible(for: nil)
            resizeView.isHidden = false
            resizeView.target = button
        case .changed:
            //button.center = CGPointMake(button.center.x + translation.x, button.center.y + translation.y);
            button.snapAndAlignX(clamp(button.frame.origin.x + translation.x, 0, ctrlView.frame.size.width - button.frame.size.width),
                                 Y: clamp(button.frame.origin.y + translation.y, 0, ctrlView.frame.size.height - button.frame.size.height))
            sender.setTranslation(.zero, in: button)
            resizeView.frame = CGRect(x: button.frame.maxX, y: button.frame.maxY,
                                      width: resizeView.frame.size.width,
                                      height: resizeView.frame.size.height)
        case .cancelled, .ended:
            doMoveOrResizeButton(button,
                                 from: CustomControlsViewController.onTouchOrigButtonRect,
                                 to: button.frame)
        default:
            break
        }
    }

    // MARK: - UIPopoverPresentationControllerDelegate

    func adaptivePresentationStyle(for controller: UIPresentationController, traitCollection: UITraitCollection) -> UIModalPresentationStyle {
        return .none
    }
}

// MARK: - CCMenuViewController

private let TAG_SLIDER_STROKEWIDTH = 10

private let VISIBILITY_ALWAYS = 0
private let VISIBILITY_IN_GAME = 1
private let VISIBILITY_IN_MENU = 2

// CGFloat currentY; in the original (file-scope layout cursor)
private var currentY: CGFloat = 0

@objc(CCMenuViewController)
class CCMenuViewController: UIViewController, UIPickerViewDataSource, UIPickerViewDelegate {

    @objc var targetButton: ControlButton?

    private var keyCodeMap: NSMutableArray!
    private var keyValueMap: NSMutableArray!
    private var arrOrientation: [String]!
    private var arrVisibility: [String]!
    private var oldProperties: NSMutableDictionary?

    private var activeField: UITextField?
    private var scrollView: UIScrollView!
    private var editName: UITextField?
    private var editSizeWidth: UITextField?
    private var editSizeHeight: UITextField?
    private var editMapping: UITextView?
    private var pickerMapping: UIPickerView?
    private var ctrlOrientation: UISegmentedControl?
    private var ctrlVisibility: UISegmentedControl?
    private var switchFwdLock: UISwitch?
    private var switchToggleable: UISwitch?
    private var switchMousePass: UISwitch?
    private var switchSwipeable: UISwitch?
    private var colorWellBackground: UIColorWell!
    private var colorWellStroke: UIColorWell!
    private var sliderStrokeWidth: DBNumberedSlider!
    private var sliderCornerRadius: DBNumberedSlider?
    private var sliderOpacity: DBNumberedSlider!

    // static CGPoint lastPoint in dragViewController:
    private static var dragLastPoint: CGPoint = .zero

    @objc func addLabel(_ name: String) -> UILabel {
        let label = UILabel(frame: CGRect(x: 0.0, y: currentY, width: 0.0, height: 0.0))
        label.text = name
        label.numberOfLines = 0
        label.sizeToFit()
        scrollView.addSubview(label)
        return label
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        keyCodeMap = NSMutableArray()
        keyValueMap = NSMutableArray()
        initKeycodeTable(keyCodeMap, keyValueMap)

        oldProperties = targetButton?.properties.mutableCopy() as? NSMutableDictionary
        currentY = 6.0

        let shortest = min(view.frame.size.width, view.frame.size.height)
        let tempW = min(view.frame.size.width * 0.75, shortest)
        let tempH = min(view.frame.size.height * 0.6, shortest)

        let blurStyle = UIBlurEffect.Style.systemMaterial
        let blurView = UIVisualEffectView(effect: UIBlurEffect(style: blurStyle))
        blurView.autoresizingMask = [.flexibleLeftMargin, .flexibleTopMargin, .flexibleRightMargin, .flexibleBottomMargin]
        blurView.frame = CGRect(
            x: (view.frame.size.width - max(tempW, tempH)) / 2,
            y: (view.frame.size.height - min(tempW, tempH)) / 2,
            width: max(tempW, tempH), height: min(tempW, tempH))
        blurView.layer.cornerRadius = 10.0
        blurView.clipsToBounds = true
        view.addSubview(blurView)

        let btnFlexibleSpace = UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: self, action: nil)

        let popoverToolbar = UIToolbar(frame: CGRect(x: 0.0, y: 0.0, width: blurView.frame.size.width, height: 44.0))
        let dragVCGesture = UIPanGestureRecognizer(target: self, action: #selector(dragViewController(_:)))
        dragVCGesture.minimumNumberOfTouches = 1
        dragVCGesture.maximumNumberOfTouches = 1
        popoverToolbar.addGestureRecognizer(dragVCGesture)

        let popoverCancelButton = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(actionEditCancel))
        let popoverDoneButton = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(actionEditFinish))
        popoverToolbar.items = [popoverCancelButton, btnFlexibleSpace, popoverDoneButton]
        blurView.contentView.addSubview(popoverToolbar)

        scrollView = UIScrollView(frame: CGRect(x: 5.0, y: popoverToolbar.frame.size.height,
                                                width: blurView.frame.size.width - 10.0,
                                                height: blurView.frame.size.height - popoverToolbar.frame.size.height))
        scrollView.keyboardDismissMode = .interactive
        blurView.contentView.addSubview(scrollView)

        let editPickToolbar = UIToolbar(frame: CGRect(x: 0.0, y: 0.0, width: blurView.frame.size.width, height: 44.0))

        let editDoneButton = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(closeTextField))
        editPickToolbar.items = [btnFlexibleSpace, editDoneButton]

        let width = blurView.frame.size.width - 10.0
        // CGFloat height = blurView.frame.size.height - 10.0; (unused in the original)
        _ = blurView.frame.size.height - 10.0

        // Property: Name
        if !(targetButton is ControlJoystick) {
            let labelName = addLabel(localize("custom_controls.button_edit.name", nil))
            editName = UITextField(frame: CGRect(x: labelName.frame.size.width + 5.0, y: currentY,
                                                 width: width - labelName.frame.size.width - 5.0,
                                                 height: labelName.frame.size.height))
            editName?.addTarget(self, action: #selector(textFieldEditingChanged), for: .editingChanged)
            editName?.addTarget(editName, action: #selector(UIResponder.resignFirstResponder), for: .editingDidEndOnExit)
            editName?.placeholder = localize("custom_controls.button_edit.name", nil)
            editName?.returnKeyType = .done
            editName?.text = targetButton?.properties.ccStringOrNil("name")
            scrollView.addSubview(editName!)
            currentY += labelName.frame.size.height + 15.0
        }

        if !(targetButton is ControlSubButton) ||
            (targetButton as? ControlSubButton)?.parentDrawer?.drawerData.ccString("orientation") == "FREE" {
            // Property: Size
            let labelSize = addLabel(localize("custom_controls.button_edit.size", nil))
            // width / 2.0 + (labelSize.frame.size.width + 4.0) / 2.0
            let editSizeWidthValue = (width - labelSize.frame.size.width) / 2 - labelSize.frame.size.height / 2
            let labelSizeX = UILabel(frame: CGRect(x: labelSize.frame.size.width + editSizeWidthValue,
                                                   y: labelSize.frame.origin.y,
                                                   width: labelSize.frame.size.height,
                                                   height: labelSize.frame.size.height))
            labelSizeX.text = "x"
            scrollView.addSubview(labelSizeX)
            editSizeWidth = UITextField(frame: CGRect(x: labelSize.frame.size.width, y: labelSize.frame.origin.y,
                                                      width: editSizeWidthValue, height: labelSize.frame.size.height))
            editSizeWidth?.addTarget(self, action: #selector(textFieldEditingChanged), for: .editingChanged)
            editSizeWidth?.addTarget(editSizeWidth, action: #selector(UIResponder.resignFirstResponder), for: .editingDidEndOnExit)
            editSizeWidth?.keyboardType = .decimalPad
            editSizeWidth?.placeholder = "width"
            editSizeWidth?.returnKeyType = .done
            editSizeWidth?.text = (targetButton?.properties.ccValue("width") as? NSNumber)?.stringValue
            editSizeWidth?.textAlignment = .center
            scrollView.addSubview(editSizeWidth!)
            editSizeHeight = UITextField(frame: CGRect(x: labelSizeX.frame.origin.x + labelSizeX.frame.size.width,
                                                       y: labelSize.frame.origin.y,
                                                       width: editSizeWidthValue, height: labelSize.frame.size.height))
            editSizeHeight?.addTarget(self, action: #selector(textFieldEditingChanged), for: .editingChanged)
            editSizeHeight?.addTarget(editSizeHeight, action: #selector(UIResponder.resignFirstResponder), for: .editingDidEndOnExit)
            editSizeHeight?.keyboardType = .decimalPad
            editSizeHeight?.placeholder = "height"
            editSizeHeight?.returnKeyType = .done
            editSizeHeight?.text = (targetButton?.properties.ccValue("height") as? NSNumber)?.stringValue
            editSizeHeight?.textAlignment = .center
            scrollView.addSubview(editSizeHeight!)
            currentY += labelSize.frame.size.height + 15.0
        }

        if let drawer = targetButton as? ControlDrawer {
            // Property: Orientation
            arrOrientation = ["DOWN", "LEFT", "UP", "RIGHT", "FREE"]
            let labelOrientation = addLabel(localize("custom_controls.button_edit.orientation", nil))
            ctrlOrientation = UISegmentedControl(items: arrOrientation)
            ctrlOrientation?.addTarget(self, action: #selector(orientationValueChanged(_:)), for: .valueChanged)
            ctrlOrientation?.frame = CGRect(x: labelOrientation.frame.size.width + 5.0, y: currentY - 5.0,
                                            width: width - labelOrientation.frame.size.width - 5.0, height: 30.0)
            ctrlOrientation?.selectedSegmentIndex = arrOrientation.firstIndex(of: drawer.drawerData.ccString("orientation")) ?? NSNotFound
            scrollView.addSubview(ctrlOrientation!)
            currentY += labelOrientation.frame.size.height + 15.0
        } else if targetButton is ControlJoystick {
            // Property: Forward lock
            let labelFwdLock = addLabel(localize("custom_controls.button_edit.forward_lock", nil))
            switchFwdLock = UISwitch(frame: CGRect(x: width - 62.0, y: currentY - 5.0, width: 50.0, height: 30))
            switchFwdLock?.setOn(targetButton?.properties.ccBool("forwardLock") ?? false, animated: false)
            scrollView.addSubview(switchFwdLock!)
            currentY += labelFwdLock.frame.size.height + 15.0
        } else {
            // Property: Mapping
            let labelMapping = addLabel(localize("custom_controls.button_edit.mapping", nil))

            editMapping = UITextView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            editMapping?.text = "\n\n\n"
            editMapping?.sizeToFit()
            editMapping?.isScrollEnabled = false
            editMapping?.frame = CGRect(x: labelMapping.frame.size.width + 5.0, y: labelMapping.frame.origin.y,
                                        width: width - labelMapping.frame.size.width - 5.0,
                                        height: editMapping!.frame.size.height)

            pickerMapping = UIPickerView()
            pickerMapping?.delegate = self
            pickerMapping?.dataSource = self
            pickerMapping?.reloadAllComponents()
            for i in 0..<4 {
                let keycode = (targetButton?.properties.ccValue("keycodes") as? NSArray)?[i]
                pickerMapping?.selectRow(keyValueMap.index(of: keycode as Any), inComponent: i, animated: false)
            }
            pickerView(pickerMapping!, didSelectRow: 0, inComponent: 0)

            editMapping?.inputAccessoryView = editPickToolbar
            editMapping?.inputView = pickerMapping
            scrollView.addSubview(editMapping!)
            currentY += editMapping!.frame.size.height + 15.0
        }

        if !(targetButton is ControlJoystick) {
            // Property: Toggleable
            let labelToggleable = addLabel(localize("custom_controls.button_edit.toggleable", nil))
            switchToggleable = UISwitch(frame: CGRect(x: width - 62.0, y: currentY - 5.0, width: 50.0, height: 30))
            switchToggleable?.setOn(targetButton?.properties.ccBool("isToggle") ?? false, animated: false)
            scrollView.addSubview(switchToggleable!)
            currentY += labelToggleable.frame.size.height + 15.0

            // Property: Mouse pass
            let labelMousePass = addLabel(localize("custom_controls.button_edit.mouse_pass", nil))
            switchMousePass = UISwitch(frame: CGRect(x: width - 62.0, y: currentY - 5.0, width: 50.0, height: 30))
            switchMousePass?.isOn = targetButton?.properties.ccBool("passThruEnabled") ?? false
            scrollView.addSubview(switchMousePass!)
            currentY += labelMousePass.frame.size.height + 15.0

            // Property: Swipeable
            let labelSwipeable = addLabel(localize("custom_controls.button_edit.swipeable", nil))
            switchSwipeable = UISwitch(frame: CGRect(x: width - 62.0, y: currentY - 5.0, width: 50.0, height: 30))
            switchSwipeable?.isOn = targetButton?.properties.ccBool("isSwipeable") ?? false
            scrollView.addSubview(switchSwipeable!)
            currentY += labelSwipeable.frame.size.height + 15.0
        }

        // Property: Background color
        let labelBGColor = addLabel(localize("custom_controls.button_edit.bg_color", nil))
        colorWellBackground = UIColorWell(frame: CGRect(x: width - 42.0, y: currentY - 5.0, width: 30.0, height: 30.0))
        colorWellBackground.addTarget(self, action: #selector(colorWellChanged), for: .valueChanged)
        colorWellBackground.selectedColor = convertARGB2UIColor(targetButton?.properties.ccInt32("bgColor") ?? 0)
        scrollView.addSubview(colorWellBackground)
        currentY += labelBGColor.frame.size.height + 15.0

        // Property: Stroke width
        let labelStrokeWidth = addLabel(localize("custom_controls.button_edit.stroke_width", nil))
        sliderStrokeWidth = DBNumberedSlider(frame: CGRect(x: labelStrokeWidth.frame.size.width + 5.0, y: currentY - 5.0,
                                                           width: width - labelStrokeWidth.frame.size.width - 5.0, height: 30.0))
        sliderStrokeWidth.isContinuous = true
        sliderStrokeWidth.maximumValue = Float(max(targetButton?.properties.ccInt32("width") ?? 0,
                                                   targetButton?.properties.ccInt32("height") ?? 0) / 2)
        sliderStrokeWidth.tag = TAG_SLIDER_STROKEWIDTH
        sliderStrokeWidth.value = Float(targetButton?.properties.ccInt32("strokeWidth") ?? 0)
        sliderStrokeWidth.addTarget(self, action: #selector(sliderValueChanged(_:)), for: .valueChanged)
        scrollView.addSubview(sliderStrokeWidth)
        currentY += labelStrokeWidth.frame.size.height + 15.0

        // Property: Stroke color
        let labelStrokeColor = addLabel(localize("custom_controls.button_edit.stroke_color", nil))
        colorWellStroke = UIColorWell(frame: CGRect(x: width - 42.0, y: currentY - 5.0, width: 30.0, height: 30.0))
        colorWellStroke.addTarget(self, action: #selector(colorWellChanged), for: .valueChanged)
        colorWellStroke.selectedColor = convertARGB2UIColor(targetButton?.properties.ccInt32("strokeColor") ?? 0)
        scrollView.addSubview(colorWellStroke)
        currentY += labelStrokeColor.frame.size.height + 15.0

        // Property: Corner radius
        if !(targetButton is ControlJoystick) {
            let labelCornerRadius = addLabel(localize("custom_controls.button_edit.corner_radius", nil))
            sliderCornerRadius = DBNumberedSlider(frame: CGRect(x: labelCornerRadius.frame.size.width + 5.0, y: currentY - 5.0,
                                                                width: width - labelCornerRadius.frame.size.width - 5.0, height: 30.0))
            sliderCornerRadius?.isContinuous = true
            sliderCornerRadius?.maximumValue = 100
            sliderCornerRadius?.value = Float(targetButton?.properties.ccInt32("cornerRadius") ?? 0)
            sliderCornerRadius?.addTarget(self, action: #selector(sliderValueChanged(_:)), for: .valueChanged)
            scrollView.addSubview(sliderCornerRadius!)
            currentY += labelCornerRadius.frame.size.height + 15.0
        }

        // Property: Button Opacity
        let labelOpacity = addLabel(localize("custom_controls.button_edit.opacity", nil))
        sliderOpacity = DBNumberedSlider(frame: CGRect(x: labelOpacity.frame.size.width + 5.0, y: currentY - 5.0,
                                                       width: width - labelOpacity.frame.size.width - 5.0, height: 30.0))
        sliderOpacity.isContinuous = true
        sliderOpacity.minimumValue = 1
        sliderOpacity.maximumValue = 100
        sliderOpacity.value = Float(targetButton?.properties.ccFloat("opacity") ?? 0) * 100.0
        sliderOpacity.addTarget(self, action: #selector(sliderValueChanged(_:)), for: .valueChanged)
        scrollView.addSubview(sliderOpacity)
        currentY += labelOpacity.frame.size.height + 15.0

        // Property: Visibility
        arrVisibility = [localize("Always", nil), localize("In game", nil), localize("In menu", nil)]
        let labelVisibility = addLabel(localize("custom_controls.button_edit.visibility", nil))
        ctrlVisibility = UISegmentedControl(items: arrVisibility)
        ctrlVisibility?.addTarget(self, action: #selector(visibilityValueChanged(_:)), for: .valueChanged)
        ctrlVisibility?.frame = CGRect(x: labelVisibility.frame.size.width + 5.0, y: currentY - 5.0,
                                       width: width - labelVisibility.frame.size.width - 5.0, height: 30.0)
        let displayInGame = targetButton?.properties.ccBool("displayInGame") ?? false
        let displayInMenu = targetButton?.properties.ccBool("displayInMenu") ?? false
        if displayInGame && displayInMenu {
            ctrlVisibility?.selectedSegmentIndex = VISIBILITY_ALWAYS
        } else if displayInGame {
            ctrlVisibility?.selectedSegmentIndex = VISIBILITY_IN_GAME
        } else if displayInMenu {
            ctrlVisibility?.selectedSegmentIndex = VISIBILITY_IN_MENU
        } // else the segment is not chosen
        scrollView.addSubview(ctrlVisibility!)
        currentY += labelVisibility.frame.size.height + 15.0

        scrollView.contentSize = CGSize(width: scrollView.contentSize.width, height: currentY)
    }

    // MARK: - Gesture callback

    @objc func dragViewController(_ sender: UIPanGestureRecognizer) {
        let point = sender.translation(in: view)
        if sender.state != .began {
            var rect = view.subviews[0].frame
            rect.origin.x = clamp(rect.origin.x - CCMenuViewController.dragLastPoint.x + point.x,
                                  -view.frame.size.width / 2,
                                  view.frame.size.width - sender.view!.frame.size.width / 2)
            rect.origin.y = clamp(rect.origin.y - CCMenuViewController.dragLastPoint.y + point.y,
                                  0,
                                  view.frame.size.height - sender.view!.frame.size.height)
            view.subviews[0].frame = rect
        }
        CCMenuViewController.dragLastPoint = point
    }

    // MARK: - Color picker functions

    @objc func colorWellChanged() {
        targetButton?.properties.ccSet("bgColor", NSNumber(value: convertUIColor2ARGB(colorWellBackground.selectedColor!)))
        targetButton?.properties.ccSet("strokeColor", NSNumber(value: convertUIColor2ARGB(colorWellStroke.selectedColor!)))
        targetButton?.update()
    }

    @objc func textFieldEditingChanged() {
        targetButton?.properties.ccSet("name", editName?.text as NSString?)
        targetButton?.properties.ccSet("width", NSNumber(value: (editSizeWidth?.text as NSString?)?.floatValue ?? 0))
        targetButton?.properties.ccSet("height", NSNumber(value: (editSizeHeight?.text as NSString?)?.floatValue ?? 0))
        targetButton?.update()
    }

    // MARK: - Control editor

    @objc func actionEditCancel() {
        targetButton?.properties = oldProperties
        targetButton?.update()
        dismiss(animated: true, completion: nil)
    }

    @objc func actionEditFinish() {
        if let switchFwdLock = switchFwdLock {
            targetButton?.properties.ccSet("forwardLock", NSNumber(value: switchFwdLock.isOn))
        }
        targetButton?.properties.ccSet("isToggle", NSNumber(value: switchToggleable?.isOn ?? false))
        targetButton?.properties.ccSet("passThruEnabled", NSNumber(value: switchMousePass?.isOn ?? false))
        targetButton?.properties.ccSet("isSwipeable", NSNumber(value: switchSwipeable?.isOn ?? false))

        let newProperties = targetButton?.properties.mutableCopy() as? NSMutableDictionary ?? NSMutableDictionary()

        if let oldProperties = oldProperties {
            for case let key as String in oldProperties.allKeys {
                if (oldProperties.ccValue(key) as? NSObject)?.isEqual(newProperties.ccValue(key)) == true {
                    newProperties.removeObject(forKey: key)
                }
            }
        }

        if let targetButton = targetButton, let oldProperties = oldProperties {
            (presentingViewController as? CustomControlsViewController)?
                .doUpdateButton(targetButton, from: oldProperties, to: newProperties)
        }
        oldProperties = nil
        dismiss(animated: true, completion: nil)
    }

    @objc func orientationValueChanged(_ sender: UISegmentedControl) {
        (targetButton as? ControlDrawer)?.drawerData.ccSet("orientation",
                                                           arrOrientation[sender.selectedSegmentIndex] as NSString)
        (targetButton as? ControlDrawer)?.syncButtons()
    }

    @objc func sliderValueChanged(_ sender: DBNumberedSlider) {
        if sender.tag == TAG_SLIDER_STROKEWIDTH {
            colorWellStroke.isEnabled = sender.value != 0
            targetButton?.properties.ccSet("strokeWidth", NSNumber(value: Int(sliderStrokeWidth.value)))
        } else {
            sender.setValue(Float(Int(sender.value)), animated: false)
            targetButton?.properties.ccSet("cornerRadius", NSNumber(value: Int(sliderCornerRadius?.value ?? 0)))
            targetButton?.properties.ccSet("opacity", NSNumber(value: sliderOpacity.value / 100.0))
        }
        targetButton?.update()
    }

    @objc func visibilityValueChanged(_ sender: UISegmentedControl) {
        targetButton?.properties.ccSet("displayInGame", NSNumber(value: sender.selectedSegmentIndex != VISIBILITY_IN_MENU))
        targetButton?.properties.ccSet("displayInMenu", NSNumber(value: sender.selectedSegmentIndex != VISIBILITY_IN_GAME))
    }

    // MARK: - UIPickerView stuff

    func pickerView(_ pickerView: UIPickerView, viewForRow row: Int, forComponent component: Int, reusing view: UIView?) -> UIView {
        let label = (view as? UILabel) ?? {
            let label = UILabel()
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.5
            label.textAlignment = .center
            return label
        }()
        label.text = self.pickerView(pickerView, titleForRow: row, forComponent: component)

        return label
    }

    func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int) {
        editMapping?.text = String(format: "1: %@\n2: %@\n3: %@\n4: %@",
                                   keyCodeMap[pickerView.selectedRow(inComponent: 0)] as! NSString,
                                   keyCodeMap[pickerView.selectedRow(inComponent: 1)] as! NSString,
                                   keyCodeMap[pickerView.selectedRow(inComponent: 2)] as! NSString,
                                   keyCodeMap[pickerView.selectedRow(inComponent: 3)] as! NSString)

        for i in 0..<4 {
            (targetButton?.properties.ccValue("keycodes") as? NSMutableArray)?
                .replaceObject(at: i, with: keyValueMap[pickerMapping!.selectedRow(inComponent: i)])
        }
    }

    func numberOfComponents(in pickerView: UIPickerView) -> Int {
        return 4
    }

    func pickerView(_ pickerView: UIPickerView, numberOfRowsInComponent component: Int) -> Int {
        return keyCodeMap.count
    }

    func pickerView(_ pickerView: UIPickerView, titleForRow row: Int, forComponent component: Int) -> String? {
        return keyCodeMap[row] as? String
    }

    @objc func closeTextField() {
        editMapping?.endEditing(true)
    }
}
