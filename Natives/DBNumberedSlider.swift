//
//  DBNumberedSlider.swift
//  Amethyst-iOS
//
//  Own Swift replacement for the DBNumberedSlider submodule
//  (immago/DBNumberedSlider, Objective-C). Same class name and API:
//  a UISlider subclass that shows the current value, formatted with
//  labelFormat (default "%.0f"), in a label centred inside the thumb.
//
//  Call sites (unchanged): CustomControlsViewController,
//  PLPrefTableViewController (typeSlider / sliderMoved) and
//  LauncherPreferencesViewController (allocated_memory warn check).
//  They only use init(frame:), minimumValue, maximumValue, value,
//  isContinuous, tag, autoresizingMask, setValue(_:animated:) and
//  .valueChanged targets -- all inherited from UISlider. The upstream
//  labelFormat / textColor / fontSize / fontName / font properties are
//  kept as well even though nothing in Amethyst sets them.
//
//  Approximation: the submodule was not present locally, so the label's
//  exact upstream font metrics could not be copied. The label here is a
//  centred UILabel sized to the thumb rect, black by default (UILabel's
//  default, readable on the light thumb in both appearances), system
//  font 12pt, shrinking to fit (minimumScaleFactor 0.4) so multi-digit
//  values such as allocated_memory in MB stay readable inside the thumb
//  instead of truncating. Everything else (track, thumb, value
//  handling, continuous updates) is plain UISlider.
//

import UIKit

@objc(DBNumberedSlider)
final class DBNumberedSlider: UISlider {

    /// Format string applied to the value, as in upstream
    /// (`stringWithFormat:labelFormat`). Default "%.0f".
    @objc var labelFormat: String = "%.0f" {
        didSet { updateLabel() }
    }

    /// Colour of the value label. Default black, as upstream.
    @objc var textColor: UIColor = .black {
        didSet { valueLabel.textColor = textColor }
    }

    /// Size of the label font; values <= 0 are ignored, as upstream
    /// documents ("Size of font (above 0)").
    @objc var fontSize: CGFloat = 12 {
        didSet {
            guard fontSize > 0 else { return }
            valueLabel.font = valueLabel.font.withSize(fontSize)
            updateLabel()
        }
    }

    /// Name of the label font (UIFont(name:size:)), e.g. "Menlo-BoldItalic".
    /// Setting nil, or a name UIKit cannot resolve, leaves the font alone.
    @objc var fontName: String? {
        didSet {
            guard let fontName,
                  let font = UIFont(name: fontName, size: fontSize > 0 ? fontSize : valueLabel.font.pointSize)
            else { return }
            valueLabel.font = font
            updateLabel()
        }
    }

    /// The label font directly. Setting nil restores the default.
    @objc var font: UIFont? {
        get { valueLabel.font }
        set {
            valueLabel.font = newValue ?? .systemFont(ofSize: fontSize > 0 ? fontSize : 12)
            updateLabel()
        }
    }

    private let valueLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        valueLabel.textAlignment = .center
        valueLabel.textColor = textColor
        valueLabel.font = .systemFont(ofSize: fontSize)
        valueLabel.adjustsFontSizeToFitWidth = true
        valueLabel.minimumScaleFactor = 0.4
        valueLabel.isUserInteractionEnabled = false
        addSubview(valueLabel)
        // Covers value changes made by dragging/tapping; programmatic
        // changes are covered by the value/minimum/maximum observers,
        // setValue(_:animated:) and layoutSubviews below.
        addTarget(self, action: #selector(valueDidChange), for: .valueChanged)
        updateLabel()
    }

    @objc private func valueDidChange() {
        updateLabel()
    }

    // UISlider's value properties are dynamic, so observers fire for
    // both user interaction and programmatic assignment (the call sites
    // truncate with `sender.value = Float(Int(sender.value))` inside
    // their .valueChanged handlers, after this class's own handler).
    override var value: Float {
        didSet { updateLabel() }
    }

    override var minimumValue: Float {
        didSet { updateLabel() }
    }

    override var maximumValue: Float {
        didSet { updateLabel() }
    }

    override func setValue(_ value: Float, animated: Bool) {
        super.setValue(value, animated: animated)
        updateLabel()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateLabel()
    }

    override func thumbRect(forBounds bounds: CGRect, trackRect rect: CGRect, value: Float) -> CGRect {
        let thumb = super.thumbRect(forBounds: bounds, trackRect: rect, value: value)
        // thumbRect is what UISlider itself uses to place the thumb, so
        // positioning the label here keeps it glued to the thumb during
        // drags and animated value changes alike.
        valueLabel.frame = thumb
        return thumb
    }

    private func updateLabel() {
        // No setNeedsLayout here: this runs from layoutSubviews, and
        // UISlider already schedules a layout pass whenever the thumb
        // (and therefore the label frame, set in thumbRect) must move.
        valueLabel.text = String(format: labelFormat, Double(value))
        // Keep the label on top of the thumb image UISlider manages.
        if valueLabel.superview === self, subviews.last !== valueLabel {
            bringSubviewToFront(valueLabel)
        }
    }
}
