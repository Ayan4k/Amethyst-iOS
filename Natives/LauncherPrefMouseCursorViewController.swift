//
//  LauncherPrefMouseCursorViewController.swift
//  Amethyst-iOS
//
//  Swift (UIKit) conversion of LauncherPrefMouseCursorViewController.m.
//  Same layout, order, strings and behaviour; no redesign.
//
//  Bridging header is assumed to expose the existing core headers:
//  LauncherPreferences.h (getPrefFloat/setPrefFloat/setPrefObject),
//  VirtualMouseCursor.h and utils.h (localize).
//

import UIKit

@objc(LauncherPrefMouseCursorViewController)
final class LauncherPrefMouseCursorViewController: UITableViewController,
    UIImagePickerControllerDelegate, UINavigationControllerDelegate {

    private var previewImageView: UIImageView?
    private var sizeLabel: UILabel?

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        // The Objective-C original used initWithStyle:UITableViewStyleInsetGrouped.
        super.init(style: .insetGrouped)
        title = localize("preference.title.mouse_cursor", nil)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        title = localize("preference.title.mouse_cursor", nil)
    }

    private var shapes: [String] { ["arrow", "dot", "cross", "custom"] }

    private func refreshPreview() {
        guard let previewImageView else { return }
        previewImageView.image = VirtualMouseCursor.currentCursorImage()
        let size = VirtualMouseCursor.currentCursorSize()
        previewImageView.removeConstraints(previewImageView.constraints)
        NSLayoutConstraint.activate([
            previewImageView.widthAnchor.constraint(equalToConstant: size.width),
            previewImageView.heightAnchor.constraint(equalToConstant: size.height),
        ])
        sizeLabel?.text = "\(Int(getPrefFloat("control.mouse_scale")))%"
    }

    // MARK: - UITableViewDataSource / Delegate

    override func numberOfSections(in tableView: UITableView) -> Int { 5 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 1 // preview
        case 1: return shapes.count
        case 2: return VirtualMouseCursor.colorNames().count
        case 3: return 1 // size slider
        default: return 2 // choose / remove custom image
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: return localize("mouse_cursor.preview", nil)
        case 1: return localize("mouse_cursor.shape", nil)
        case 2: return localize("mouse_cursor.color", nil)
        case 3: return localize("preference.title.mouse_scale", nil)
        default: return localize("mouse_cursor.custom_image", nil)
        }
    }

    override func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        return indexPath.section == 0 ? 120 : UITableView.automaticDimension
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        if indexPath.section == 0 {
            cell.selectionStyle = .none
            cell.backgroundColor = .secondarySystemBackground
            let previewImageView = UIImageView()
            previewImageView.contentMode = .scaleAspectFit
            previewImageView.translatesAutoresizingMaskIntoConstraints = false
            self.previewImageView = previewImageView
            cell.contentView.addSubview(previewImageView)
            NSLayoutConstraint.activate([
                previewImageView.centerXAnchor.constraint(equalTo: cell.contentView.centerXAnchor),
                previewImageView.centerYAnchor.constraint(equalTo: cell.contentView.centerYAnchor),
            ])
            refreshPreview()
            return cell
        }
        if indexPath.section == 1 {
            let shape = shapes[indexPath.row]
            cell.textLabel?.text = localize("mouse_cursor.shape." + shape, nil)
            cell.accessoryType = VirtualMouseCursor.currentShape() == shape ? .checkmark : .none
            if shape == "custom" && !VirtualMouseCursor.hasCustomImage() {
                cell.detailTextLabel?.text = localize("mouse_cursor.no_image", nil)
            }
            return cell
        }
        if indexPath.section == 2 {
            let name = VirtualMouseCursor.colorNames()[indexPath.row]
            cell.textLabel?.text = localize("mouse_cursor.color." + name, nil)
            cell.accessoryType = VirtualMouseCursor.currentColorName() == name ? .checkmark : .none
            let config = UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
            cell.imageView?.image = UIImage(systemName: "circle.fill", withConfiguration: config)?
                .withRenderingMode(.alwaysTemplate)
            cell.imageView?.tintColor = VirtualMouseCursor.colorNamed(name)
            return cell
        }
        if indexPath.section == 3 {
            cell.selectionStyle = .none
            let slider = UISlider()
            slider.minimumValue = 25
            slider.maximumValue = 300
            slider.value = getPrefFloat("control.mouse_scale")
            slider.translatesAutoresizingMaskIntoConstraints = false
            slider.addTarget(self, action: #selector(sizeChanged(_:)), for: .valueChanged)
            let sizeLabel = UILabel()
            sizeLabel.font = UIFont.preferredFont(forTextStyle: .body)
            sizeLabel.translatesAutoresizingMaskIntoConstraints = false
            self.sizeLabel = sizeLabel
            cell.contentView.addSubview(slider)
            cell.contentView.addSubview(sizeLabel)
            let margins = cell.contentView.layoutMarginsGuide
            NSLayoutConstraint.activate([
                slider.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
                slider.centerYAnchor.constraint(equalTo: cell.contentView.centerYAnchor),
                sizeLabel.leadingAnchor.constraint(equalTo: slider.trailingAnchor, constant: 12),
                sizeLabel.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
                sizeLabel.centerYAnchor.constraint(equalTo: cell.contentView.centerYAnchor),
                sizeLabel.widthAnchor.constraint(equalToConstant: 52),
            ])
            sizeLabel.text = "\(Int(slider.value))%"
            return cell
        }
        if indexPath.row == 0 {
            cell.textLabel?.text = localize("mouse_cursor.choose_image", nil)
            cell.textLabel?.textColor = view.tintColor
            cell.imageView?.image = UIImage(systemName: "photo")
        } else {
            cell.textLabel?.text = localize("mouse_cursor.remove_image", nil)
            let hasImage = VirtualMouseCursor.hasCustomImage()
            cell.textLabel?.textColor = hasImage ? .systemRed : .secondaryLabel
            cell.imageView?.image = UIImage(systemName: "trash")
            cell.imageView?.tintColor = cell.textLabel?.textColor
            cell.isUserInteractionEnabled = hasImage
        }
        return cell
    }

    @objc private func sizeChanged(_ slider: UISlider) {
        setPrefFloat("control.mouse_scale", Float(Int(slider.value)))
        refreshPreview()
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 1 {
            let shape = shapes[indexPath.row]
            if shape == "custom" && !VirtualMouseCursor.hasCustomImage() {
                chooseCustomImage()
                return
            }
            setPrefObject("control.mouse_cursor", shape)
            NSLog("[Amethyst] Virtual mouse cursor shape: %@", shape)
            tableView.reloadData()
        } else if indexPath.section == 2 {
            let name = VirtualMouseCursor.colorNames()[indexPath.row]
            setPrefObject("control.mouse_cursor_color", name)
            NSLog("[Amethyst] Virtual mouse cursor color: %@", name)
            tableView.reloadData()
        } else if indexPath.section == 4 && indexPath.row == 0 {
            chooseCustomImage()
        } else if indexPath.section == 4 && indexPath.row == 1 {
            VirtualMouseCursor.removeCustomImage()
            tableView.reloadData()
        }
    }

    private func chooseCustomImage() {
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        picker.allowsEditing = true
        picker.delegate = self
        picker.popoverPresentationController?.sourceView = view
        picker.popoverPresentationController?.sourceRect = CGRect(
            x: view.bounds.size.width / 2, y: view.bounds.size.height / 2, width: 1, height: 1)
        present(picker, animated: true, completion: nil)
    }

    // MARK: - UIImagePickerControllerDelegate

    func imagePickerController(_ picker: UIImagePickerController,
                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        let image = (info[.editedImage] as? UIImage) ?? (info[.originalImage] as? UIImage)
        picker.dismiss(animated: true) { [weak self] in
            guard let self, let image else { return }
            do {
                try VirtualMouseCursor.saveCustomImage(image)
            } catch {
                let alert = UIAlertController(
                    title: localize("Error", nil),
                    message: error.localizedDescription,
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: localize("OK", nil), style: .default, handler: nil))
                self.present(alert, animated: true, completion: nil)
                return
            }
            self.tableView.reloadData()
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true, completion: nil)
    }
}
