//
//  SurfaceViewController+Navigation.swift
//  Amethyst
//
//  Swift (UIKit) conversion of SurfaceViewController+Navigation.m.
//  Same behaviour, order, texts and constants as the Objective-C
//  original; no redesign. Core code is called as-is through the
//  bridging header (CustomControlsViewController.h,
//  LauncherPreferences.h, LauncherPreferencesViewController.h,
//  PLProfiles.h, utils.h).
//
//  Note: prefersStatusBarHidden / prefersHomeIndicatorAutoHidden /
//  preferredScreenEdgesDeferringSystemGestures lived in this category
//  in Objective-C, but Swift extensions cannot override superclass
//  members, so those three overrides are in SurfaceViewController.swift
//  (main class body) with identical bodies.
//

import UIKit

// Declared (but shadowed by a local of the same name) in the original.
private var menuSwipeView: UIView?

private var lastCenterPoint = CGPoint.zero

extension SurfaceViewController: UITableViewDataSource, UITableViewDelegate {

    @objc func initCategory_Navigation() {
        let menuPanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleRightEdge(_:)))
        menuPanGesture.delegate = self

        let menuSwipeLineView = UIView(frame: CGRect(x: 11.0, y: view.frame.size.height / 2 - 100.0, width: 8.0, height: 200.0))
        menuSwipeLineView.autoresizingMask = [.flexibleTopMargin, .flexibleBottomMargin]
        menuSwipeLineView.backgroundColor = .white
        menuSwipeLineView.layer.cornerRadius = 4
        menuSwipeLineView.isUserInteractionEnabled = false

        let menuSwipeView = UIView(frame: CGRect(x: view.frame.size.width, y: 0, width: 30.0, height: view.frame.size.height))
        menuSwipeView.autoresizingMask = [.flexibleHeight, .flexibleLeftMargin]
        menuSwipeView.backgroundColor = UIColor(red: 0, green: 0, blue: 0, alpha: 0.1)
        menuSwipeView.addGestureRecognizer(menuPanGesture)
        menuSwipeView.addSubview(menuSwipeLineView)
        rootView!.addSubview(menuSwipeView)

        menuArray = ["game.menu.force_close", "game.menu.log_output", "game.menu.custom_controls", "Settings"]

        menuView = UITableView(frame: CGRect(x: view.frame.size.width + 30.0, y: 0,
            width: view.frame.size.width * 0.3 - 36.0 * 0.7, height: view.frame.size.height))

        //menuView.backgroundColor = UIColor(red: 240.0/255.0, green: 240.0/255.0, blue: 240.0/255.0, alpha: 1)
        menuView!.dataSource = self
        menuView!.delegate = self
        menuView!.isHidden = true
        menuView!.layer.cornerRadius = 12
        menuView!.isScrollEnabled = false
        menuView!.separatorInset = .zero
        view.addSubview(menuView!)
    }

    @objc func setupCategory_Navigation() {
        edgeGesture = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleRightEdge(_:)))
        edgeGesture!.edges = .right
        edgeGesture!.delegate = self
        touchView!.addGestureRecognizer(edgeGesture!)
    }

    func animateMenuScale(_ scale: CGFloat, duration: CGFloat) {
        let centerX = rootView!.bounds.size.width / 2
        let centerY = rootView!.bounds.size.height / 2
        UIView.animate(withDuration: duration, delay: 0, options: .curveEaseOut, animations: {
            lastCenterPoint.x = centerX * scale
            self.rootView!.center = CGPoint(x: lastCenterPoint.x, y: centerY)
            self.rootView!.transform = CGAffineTransform(scaleX: scale, y: scale)
            self.menuView!.transform = CGAffineTransform(scaleX: (1.1 - scale) * 2.5, y: (1.1 - scale) * 2.5)
            self.menuView!.frame = CGRect(x: self.rootView!.frame.size.width, y: self.rootView!.frame.origin.y, width: self.menuView!.frame.size.width, height: self.menuView!.contentSize.height)
        }, completion: { _ in
            // While the Settings panel occupies the side-menu area, the
            // menu table itself stays hidden behind it; closing the
            // panel brings the menu back (see actionCloseSettingsPanel).
            self.menuView!.isHidden = scale == 1.0 || self.settingsPanelController != nil
            self.setNeedsUpdateOfHomeIndicatorAutoHidden()
            self.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
            self.setNeedsStatusBarAppearanceUpdate()
        })
    }

    @objc func handleRightEdge(_ sender: UIPanGestureRecognizer) {
        // The Settings panel owns the side area while it is open; the
        // edge swipe must not rescale the game or close the menu under
        // it. The panel's Back button returns to the menu first.
        if settingsPanelController != nil {
            return
        }
        if lastCenterPoint.y == 0 {
            lastCenterPoint.x = rootView!.center.x
            lastCenterPoint.y = 1
        }

        let centerX = rootView!.bounds.size.width / 2
        let centerY = rootView!.bounds.size.height / 2

        let translation = sender.translation(in: sender.view)

        if sender.state == .began {
            menuView!.isHidden = false
        } else if sender.state == .changed {
            rootView!.center = CGPoint(x: lastCenterPoint.x + translation.x / 2, y: centerY + translation.y / 10.0)
            let scale = max(0.7, rootView!.center.x / centerX)
            rootView!.transform = CGAffineTransform(scaleX: scale, y: scale)

            menuView!.frame = CGRect(x: rootView!.frame.size.width, y: rootView!.frame.origin.y, width: menuView!.frame.size.width, height: menuView!.contentSize.height)
            // scale is in range of 0.7-1
            // 1.1 - scale produces in range of 0.4-0.1
            // result in transform scale range of 1-0.25
            menuView!.transform = CGAffineTransform(scaleX: (1.1 - scale) * 2.5, y: (1.1 - scale) * 2.5)
        } else {
            let velocity = sender.velocity(in: sender.view)
            let scale: CGFloat = (velocity.x >= 0) ? 1 : 0.7

            // calculate duration to produce smooth movement
            // FIXME: any better way?
            var duration = abs(rootView!.center.x - centerX * scale) / centerX + 0.1
            duration = min(0.4, duration)
            //(110 - min(100, abs(velocity.x))) / 100

            animateMenuScale(scale, duration: duration)
        }
    }

    @objc func actionForceClose() {
        let alert = UIAlertController(title: nil,
            message: localize("game.menu.confirm.force_close", nil),
            preferredStyle: .alert)

        let cancelAction = UIAlertAction(title: localize("Cancel", nil), style: .default, handler: nil)
        alert.addAction(cancelAction)

        let okAction = UIAlertAction(title: localize("OK", nil), style: .destructive, handler: { _ in
            UIView.animate(withDuration: 0.4, delay: 0, options: .curveEaseIn, animations: {
                self.rootView!.center = CGPoint(x: self.rootView!.bounds.size.width / -2, y: self.rootView!.center.y)
                self.menuView!.frame = CGRect(x: self.view.frame.size.width, y: 0, width: 0, height: 0)
            }, completion: { _ in
                if fatalExitGroup == nil {
                    exit(0)
                } else {
                    fatalExitGroup!.leave()
                }
            })
        })
        alert.addAction(okAction)

        present(alert, animated: true, completion: nil)
    }

    @objc func actionOpenCustomControls() {
        animateMenuScale(1, duration: 0.5)
        releaseControlButtons()
        ctrlView!.removeAllButtons()
        let vc = CustomControlsViewController()
        vc.modalPresentationStyle = .overFullScreen
        if usesTouchShortcuts() {
            let file = currentControlFile()
            vc.getDefaultCtrl = { return file! }
            vc.setDefaultCtrl = { name in setPrefObject("control.touch_layout", name) }
            vc.selectOnSave = true
            present(vc, animated: false, completion: nil)
            return
        }
        vc.setDefaultCtrl = { name in
            if PLProfiles.current.selectedProfile.object(forKey: "defaultTouchCtrl") != nil {
                // Save default to current profile
                PLProfiles.current.selectedProfile.setObject(name as NSString, forKey: "defaultTouchCtrl" as NSString)
            } else {
                // Save default to preferences
                setPrefObject("control.default_ctrl", name)
            }
        }
        vc.getDefaultCtrl = {
            return PLProfiles.resolveKey(forCurrentProfile: "defaultTouchCtrl") ?? ""
        }
        present(vc, animated: false, completion: nil)
    }

    // In-game Settings lives in the side-menu area instead of a centred
    // sheet: the game stays shrunk beside it and the menu stays where it
    // was, so Back returns to the menu and only closing the menu itself
    // returns the game to full-screen. The preferences controller is
    // embedded as a child without a navigation controller, exactly as
    // the old modal presentation had it, so its in-game behaviour
    // (disabled not-in-game rows, inline details, search header) is
    // unchanged.
    func settingsPanelWidth(for size: CGSize) -> CGFloat {
        // The menu column alone (30% of the width) is too narrow for
        // Settings rows on iPhone, so widen the panel a little; the
        // game shrinks by the same amount instead of being covered.
        // On iPad this is only slightly wider than the menu column.
        if size.width < size.height {
            // Portrait (rare in game): a readable panel matters more
            // than keeping the whole shrunk game visible beside it.
            return min(340.0, size.width - 50.0)
        }
        let width = min(360.0, size.width * 0.42)
        return max(width, size.width * 0.3)
    }

    func settingsPanelFrame(for size: CGSize) -> CGRect {
        let width = settingsPanelWidth(for: size)
        return CGRect(x: size.width - width, y: 0, width: width, height: size.height)
    }

    func layoutSettingsPanel() {
        if settingsPanelView == nil { return }
        settingsPanelView!.frame = settingsPanelFrame(for: view.bounds.size)
    }

    @objc func actionOpenPreferences() {
        if settingsPanelController != nil { return }

        let vc = LauncherPreferencesViewController()
        settingsPanelController = vc

        let panel = UIView(frame: settingsPanelFrame(for: view.bounds.size))
        panel.backgroundColor = .systemBackground
        panel.layer.cornerRadius = 12
        panel.layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        panel.clipsToBounds = true
        panel.autoresizingMask = [.flexibleHeight, .flexibleLeftMargin]
        settingsPanelView = panel

        // Header with a clear way back to the side menu.
        let headerHeight = 52 + view.safeAreaInsets.top
        let header = UIView(frame: CGRect(x: 0, y: 0, width: panel.bounds.size.width, height: headerHeight))
        header.autoresizingMask = .flexibleWidth
        header.backgroundColor = .systemBackground
        let backButton = UIButton(type: .system)
        backButton.setImage(UIImage(systemName: "chevron.left"), for: .normal)
        backButton.setTitle(" Back", for: .normal)
        backButton.titleLabel!.font = UIFont.systemFont(ofSize: 17)
        backButton.frame = CGRect(x: 8, y: headerHeight - 46, width: 90, height: 40)
        backButton.contentHorizontalAlignment = .left
        backButton.addTarget(self, action: #selector(actionCloseSettingsPanel), for: .touchUpInside)
        header.addSubview(backButton)
        let titleLabel = UILabel(frame: CGRect(x: 100, y: headerHeight - 46, width: panel.bounds.size.width - 108, height: 40))
        titleLabel.autoresizingMask = .flexibleWidth
        titleLabel.text = localize("Settings", nil)
        titleLabel.font = UIFont.boldSystemFont(ofSize: 17)
        titleLabel.textAlignment = .center
        header.addSubview(titleLabel)
        panel.addSubview(header)

        addChild(vc)
        vc.view.frame = CGRect(x: 0, y: headerHeight, width: panel.bounds.size.width, height: panel.bounds.size.height - headerHeight)
        vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        panel.addSubview(vc.view)
        view.addSubview(panel)
        vc.didMove(toParent: self)

        // Slide the panel in over the menu column and shrink the game
        // just enough to make room for the wider panel. The menu table
        // hides behind the panel; it comes back on Back.
        menuView!.isHidden = true
        let panelWidth = panel.bounds.size.width
        var scale = 1.0 - panelWidth / view.bounds.size.width
        scale = max(0.55, min(0.7, scale))
        panel.transform = CGAffineTransform(translationX: panelWidth, y: 0)
        UIView.animate(withDuration: 0.3, delay: 0, options: .curveEaseOut, animations: {
            panel.transform = .identity
        }, completion: nil)
        if abs(rootView!.transform.a - scale) > 0.01 {
            animateMenuScale(scale, duration: 0.3)
        }
        NSLog("[Surface] opened Settings panel in side menu (width=%.0f scale=%.2f)", panelWidth, scale)
    }

    @objc func actionCloseSettingsPanel() {
        guard let vc = settingsPanelController else { return }
        settingsPanelController = nil
        let panel = settingsPanelView
        settingsPanelView = nil

        vc.willMove(toParent: nil)
        UIView.animate(withDuration: 0.25, delay: 0, options: .curveEaseIn, animations: {
            panel!.transform = CGAffineTransform(translationX: panel!.bounds.size.width, y: 0)
        }, completion: { _ in
            vc.view.removeFromSuperview()
            vc.removeFromParent()
            panel!.removeFromSuperview()
        })

        // Back to the side menu exactly as it was: game shrunk to the
        // menu scale, menu visible. Closing the menu (edge swipe) is
        // what returns the game to full-screen.
        menuView!.isHidden = false
        animateMenuScale(0.7, duration: 0.3)
        // The old modal path applied preference changes from
        // viewWillDisappear via the presenting controller; the panel is
        // a child, so apply them explicitly here.
        updatePreferenceChanges()
        NSLog("[Surface] closed Settings panel, back to side menu")
    }

    @objc func actionOpenNavigationMenu() {
    }

    public func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return menuArray!.count
    }

    public func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        var cell = tableView.dequeueReusableCell(withIdentifier: "cell")

        if cell == nil {
            cell = UITableViewCell(style: .subtitle, reuseIdentifier: "cell")
        }
        cell!.backgroundColor = .systemFill

        cell!.textLabel!.text = localize(menuArray![indexPath.row], nil)

        return cell!
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        didSelectMenuItem(Int32(indexPath.row))
    }

    @objc func didSelectMenuItem(_ item: Int32) {
        switch item {
        case 0:
            actionForceClose()
        case 1:
            logOutputView!.actionToggleLogOutput()
        case 2:
            actionOpenCustomControls()
        case 4:
            keyboardGesture(nil)
        case 3:
            actionOpenPreferences()
        default:
            break
        }
    }

    @objc func viewWillTransitionToSize_Navigation(_ frame: CGRect) {
        if rootView!.transform.a != 0 {
            let centerX = rootView!.bounds.size.width / 2
            let centerY = rootView!.bounds.size.height / 2
            lastCenterPoint = CGPoint(x: centerX * rootView!.transform.a, y: centerY)
            rootView!.center = lastCenterPoint
        }

        menuView!.frame = CGRect(x: rootView!.frame.size.width, y: rootView!.frame.origin.y,
            width: frame.size.width * 0.3 - 30.0 * 0.7, height: menuView!.contentSize.height)

        if settingsPanelView != nil {
            settingsPanelView!.frame = settingsPanelFrame(for: frame.size)
        }
    }
}
