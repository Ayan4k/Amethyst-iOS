//
//  LauncherSplitViewController.swift
//
//  Swift port of LauncherSplitViewController.m. Same layout, order,
//  constants and notification names; no redesign.
//  Assumes the bridging header imports the Objective-C core headers
//  (LauncherMenuViewController.h, LauncherProfilesViewController.h,
//  LauncherPreferences.h, utils.h). The Objective-C file also declared
//  `extern NSMutableDictionary *prefDict;` but never used it.
//

import UIKit
import QuartzCore

@objc(LauncherSplitViewController)
class LauncherSplitViewController: UISplitViewController, UISplitViewControllerDelegate {

    private var customBackgroundView: UIImageView!
    private var customBackgroundOverlay: UIVisualEffectView!
    private var themeGradientView: UIView!
    private var themeGradientLayer: CAGradientLayer!
    private var starsView: UIView!
    private var starsEmitter: CAEmitterLayer!
    private var starsTint: UIColor?
    private var snowView: UIView!
    private var snowEmitter: CAEmitterLayer!

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        if (getPrefObject("control.control_safe_area") as? String)?.isEmpty ?? true {
            setPrefObject("control.control_safe_area",
                          NSStringFromUIEdgeInsets(getDefaultSafeArea()))
        }

        delegate = self

        let masterVc = UINavigationController(rootViewController: LauncherMenuViewController())
        let detailVc = LauncherNavigationController(rootViewController: LauncherProfilesViewController())
        detailVc.isToolbarHidden = false

        viewControllers = [masterVc, detailVc]

        // Custom background sits behind everything; the blur overlay keeps
        // sidebar/settings text readable over any photo. Both stay hidden
        // until the user picks an image, so the default look is unchanged.
        customBackgroundView = UIImageView()
        customBackgroundView.accessibilityIdentifier = "custom-background"
        customBackgroundView.contentMode = .scaleAspectFill
        customBackgroundView.clipsToBounds = true
        customBackgroundView.isUserInteractionEnabled = false
        customBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(customBackgroundView, at: 0)
        customBackgroundOverlay = UIVisualEffectView(
            effect: UIBlurEffect(style: .systemUltraThinMaterial))
        customBackgroundOverlay.accessibilityIdentifier = "custom-background"
        customBackgroundOverlay.isUserInteractionEnabled = false
        customBackgroundOverlay.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(customBackgroundOverlay, aboveSubview: customBackgroundView)
        for background in [customBackgroundView!, customBackgroundOverlay!] {
            NSLayoutConstraint.activate([
                background.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                background.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                background.topAnchor.constraint(equalTo: view.topAnchor),
                background.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
        }
        // Theme-pack gradient sits behind the custom background image (a
        // chosen photo always wins over the pack) and stays hidden when no
        // pack is selected, so the default look is unchanged.
        themeGradientView = UIView()
        themeGradientView.accessibilityIdentifier = "custom-background"
        themeGradientView.isUserInteractionEnabled = false
        themeGradientView.backgroundColor = .clear
        themeGradientView.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(themeGradientView, at: 0)
        themeGradientLayer = CAGradientLayer()
        themeGradientView.layer.addSublayer(themeGradientLayer)
        NSLayoutConstraint.activate([
            themeGradientView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            themeGradientView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            themeGradientView.topAnchor.constraint(equalTo: view.topAnchor),
            themeGradientView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        // Calm animated stars behind the menu: a cheap, non-interactive
        // particle layer above the background (image/gradient) but below
        // the split content, whose page backgrounds are cleared while it
        // runs. Coexists with the snow, which falls above everything.
        starsView = UIView()
        starsView.accessibilityIdentifier = "animated-background"
        starsView.isUserInteractionEnabled = false
        starsView.backgroundColor = .clear
        starsView.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(starsView, aboveSubview: customBackgroundOverlay)
        NSLayoutConstraint.activate([
            starsView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            starsView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            starsView.topAnchor.constraint(equalTo: view.topAnchor),
            starsView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        starsEmitter = CAEmitterLayer()
        starsEmitter.emitterShape = .rectangle
        starsView.layer.addSublayer(starsEmitter)

        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshCustomBackground),
            name: LauncherThemeDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshAnimatedBackground),
            name: LauncherThemeDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshAnimatedBackground),
            name: UIApplication.didBecomeActiveNotification, object: nil)
        refreshCustomBackground()
        refreshAnimatedBackground()

        // Christmas snow: a non-interactive particle layer above everything
        // (including the custom background), cheap enough to leave running
        // in the launcher and paused whenever it is not on screen.
        snowView = UIView()
        snowView.accessibilityIdentifier = "christmas-snow"
        snowView.isUserInteractionEnabled = false
        snowView.backgroundColor = .clear
        snowView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(snowView)
        NSLayoutConstraint.activate([
            snowView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            snowView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            snowView.topAnchor.constraint(equalTo: view.topAnchor),
            snowView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        snowEmitter = CAEmitterLayer()
        // Spawn across the whole screen (rectangle), not only from a line
        // at the top: flakes are everywhere from the first frame and fall
        // down through the full height, instead of clustering at the top.
        snowEmitter.emitterShape = .rectangle
        snowEmitter.emitterCells = [
            // Far, mid and near layers: small slow flakes behind, bigger
            // faster ones in front, like real snowfall depth.
            snowCell(birthRate: 18, scale: 0.10, velocity: 34, drift: -4),
            snowCell(birthRate: 14, scale: 0.16, velocity: 52, drift: 3),
            snowCell(birthRate: 8, scale: 0.24, velocity: 74, drift: 6),
        ]
        snowView.layer.addSublayer(snowEmitter)
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshChristmasSnow),
            name: LauncherThemeDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshChristmasSnow),
            name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(pauseChristmasSnow),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        refreshChristmasSnow()
        changeDisplayMode(for: view.frame.size)

        maximumPrimaryColumnWidth = view.bounds.size.width * 0.95
    }

    func splitViewController(_ svc: UISplitViewController,
                             willChangeTo displayMode: UISplitViewController.DisplayMode) {
        if preferredDisplayMode != displayMode && self.displayMode != .secondaryOnly {
            DispatchQueue.main.async { [weak self] in
                self?.preferredDisplayMode = .secondaryOnly
            }
        }
    }

    override func viewWillTransition(to size: CGSize,
                                     with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        changeDisplayMode(for: size)
    }

    @objc(changeDisplayModeForSize:)
    func changeDisplayMode(for size: CGSize) {
        let isPortrait = size.height > size.width
        if preferredDisplayMode.rawValue == 0 || displayMode != .secondaryOnly {
            if !getPrefBool("general.hidden_sidebar") {
                preferredDisplayMode = isPortrait ? .oneOverSecondary : .oneBesideSecondary
            } else {
                preferredDisplayMode = .secondaryOnly
            }
        }
        preferredSplitBehavior = isPortrait ? .overlay : .tile
    }

    @objc(refreshCustomBackground)
    func refreshCustomBackground() {
        let image = getCustomBackgroundImage()
        customBackgroundView.image = image
        customBackgroundView.isHidden = image == nil
        customBackgroundOverlay.isHidden = image == nil || !isBackgroundBlurEnabled()
        // A custom photo wins over the theme-pack gradient.
        let dark = traitCollection.userInterfaceStyle == .dark
        let gradient: [UIColor]? = image != nil ? nil : getThemeGradientColors(dark)
        themeGradientView.isHidden = gradient == nil
        if let gradient = gradient {
            themeGradientLayer.colors = gradient.map { $0.cgColor }
        }
        view.backgroundColor = (image != nil || gradient != nil)
            ? .clear : .systemBackground
        // Clear (or restore) the page/table backgrounds above the themed
        // background (photo, gradient, or star layer).
        applyCustomBackgroundToViewTree(view)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            // Light/dark flip (system, or the Appearance setting): the pack
            // gradient has a palette per appearance.
            refreshCustomBackground()
        }
    }

    private static var starImage: CGImage?

    @objc(starCellWithTint:)
    func starCell(withTint tint: UIColor) -> CAEmitterCell {
        // One soft round star drawn once and reused by every particle;
        // the cell colour tints it towards the accent colour.
        if LauncherSplitViewController.starImage == nil {
            UIGraphicsBeginImageContextWithOptions(CGSize(width: 8, height: 8), false, 0)
            let ctx = UIGraphicsGetCurrentContext()
            ctx?.setFillColor(UIColor(white: 1.0, alpha: 0.9).cgColor)
            ctx?.fillEllipse(in: CGRect(x: 1, y: 1, width: 6, height: 6))
            LauncherSplitViewController.starImage =
                UIGraphicsGetImageFromCurrentImageContext()?.cgImage
            UIGraphicsEndImageContext()
        }
        let cell = CAEmitterCell()
        cell.contents = LauncherSplitViewController.starImage
        cell.color = tint.cgColor
        cell.birthRate = 5
        cell.lifetime = 7
        cell.velocity = 7 // slow upward drift
        cell.velocityRange = 4
        cell.emissionLongitude = -.pi / 2 // straight up
        cell.emissionRange = 0.35
        cell.scale = 0.35
        cell.scaleRange = 0.2
        cell.alphaRange = 0.3
        cell.alphaSpeed = -0.06 // gentle fade, twinkle-like
        return cell
    }

    @objc(refreshAnimatedBackground)
    func refreshAnimatedBackground() {
        let enabled = isAnimatedBackgroundEnabled() &&
            !isBatterySaverActive() &&
            UIApplication.shared.applicationState == .active &&
            view.window != nil
        starsView.isHidden = !enabled
        starsEmitter.birthRate = enabled ? 1 : 0
        if enabled {
            // Recreate the cell only when the tint actually changes, so
            // battery-level notifications do not restart the particles.
            let tint = getAccentColor().withAlphaComponent(0.55)
            if tint != starsTint {
                starsTint = tint
                starsEmitter.emitterCells = [starCell(withTint: tint)]
            }
        }
    }

    private static var flakeImage: CGImage?

    @objc(snowCellWithBirthRate:scale:velocity:drift:)
    func snowCell(birthRate: Float, scale: CGFloat, velocity: CGFloat,
                  drift: CGFloat) -> CAEmitterCell {
        // One soft round flake drawn once and reused by every particle:
        // a radial gradient, bright core fading to a transparent edge,
        // like a real out-of-focus snowflake instead of a hard disc.
        if LauncherSplitViewController.flakeImage == nil {
            UIGraphicsBeginImageContextWithOptions(CGSize(width: 24, height: 24), false, 0)
            let ctx = UIGraphicsGetCurrentContext()
            let space = CGColorSpaceCreateDeviceRGB()
            let colors = [
                UIColor(white: 1.0, alpha: 0.95).cgColor,
                UIColor(white: 1.0, alpha: 0.55).cgColor,
                UIColor(white: 1.0, alpha: 0.0).cgColor,
            ] as CFArray
            let locations: [CGFloat] = [0.0, 0.55, 1.0]
            if let gradient = CGGradient(colorsSpace: space, colors: colors,
                                         locations: locations) {
                ctx?.drawRadialGradient(gradient,
                                        startCenter: CGPoint(x: 12, y: 12), startRadius: 0,
                                        endCenter: CGPoint(x: 12, y: 12), endRadius: 12,
                                        options: [])
            }
            LauncherSplitViewController.flakeImage =
                UIGraphicsGetImageFromCurrentImageContext()?.cgImage
            UIGraphicsEndImageContext()
        }
        let cell = CAEmitterCell()
        cell.contents = LauncherSplitViewController.flakeImage
        // Without contentsScale the flake renders at pixel size (3x too
        // big on Retina) as a huge blob; with it, scale is in points.
        cell.contentsScale = UIScreen.main.scale
        cell.birthRate = birthRate
        cell.lifetime = 18
        cell.lifetimeRange = 6
        cell.velocity = velocity
        cell.velocityRange = velocity * 0.35
        cell.emissionLongitude = .pi / 2 // straight down
        cell.emissionRange = 0.18 // slight sideways wander while falling
        cell.xAcceleration = drift
        cell.scale = scale
        cell.scaleRange = scale * 0.45
        cell.alphaRange = 0.25
        cell.alphaSpeed = -0.015 // fade gently as it falls
        cell.spinRange = 0.4
        return cell
    }

    @objc(refreshChristmasSnow)
    func refreshChristmasSnow() {
        let enabled = isChristmasThemeEnabled() &&
            !isBatterySaverActive() &&
            UIApplication.shared.applicationState == .active &&
            view.window != nil
        snowView.isHidden = !enabled
        snowEmitter.birthRate = enabled ? 1 : 0
        if enabled {
            view.bringSubviewToFront(snowView)
        }
    }

    @objc(pauseChristmasSnow)
    func pauseChristmasSnow() {
        // Background / in game: pause snow and stars together; both resume
        // through their refresh methods when the launcher returns.
        snowEmitter.birthRate = 0
        starsEmitter.birthRate = 0
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        snowEmitter.frame = snowView.bounds
        snowEmitter.emitterPosition = CGPoint(
            x: view.bounds.size.width / 2, y: view.bounds.size.height / 2)
        snowEmitter.emitterSize = view.bounds.size
        themeGradientLayer.frame = themeGradientView.bounds
        starsEmitter.emitterPosition = CGPoint(
            x: view.bounds.size.width / 2, y: view.bounds.size.height / 2)
        starsEmitter.emitterSize = view.bounds.size
        // Screens pushed after the theme was applied arrive with opaque
        // page backgrounds; re-clear on layout so the background covers
        // every screen in the app, not only the first one shown. Applied
        // unconditionally so every card keeps its glass border even
        // without a wallpaper; page backgrounds restore themselves when
        // no themed background is set.
        applyCustomBackgroundToViewTree(view)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyCustomTheme()
        refreshCustomBackground()
        refreshAnimatedBackground()
        refreshChristmasSnow()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        refreshAnimatedBackground()
        refreshChristmasSnow()
        // Brief logo intro over the already-loaded menu (tap to skip, ~1.1s
        // max, skipped in Low Power Mode / Reduce Motion / when toggled
        // off), then the What's New splash once per version.
        showIntroAnimationIfNeeded(view) { [weak self] in
            guard let strongSelf = self else { return }
            strongSelf.refreshChristmasSnow()
            DispatchQueue.main.async {
                presentWhatsNewIfNeeded(strongSelf)
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Game launching (or any cover) pauses the snow; it resumes on return.
        pauseChristmasSnow()
    }

    @objc(dismissViewController)
    func dismissViewController() {
        dismiss(animated: true, completion: nil)
    }
}
