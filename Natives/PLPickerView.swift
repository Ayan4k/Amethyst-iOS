import UIKit

// Converted from PLPickerView.h/.m (Objective-C) to Swift/UIKit,
// preserving layout, behaviour, ordering, strings and constants exactly.
// Assumes the bridging header exposes the existing core headers
// (UIKit+hook.h for UIImageView.isSizeFixed).
//
// The two UIPickerView methods used here are private. They were declared
// in a category in PLPickerView.h; in Swift they are invoked through the
// superclass IMP so the exact private selectors are still used and the
// superclass implementation is reached without recursing into this class.

@objc(PLPickerViewDelegate)
protocol PLPickerViewDelegate: UIPickerViewDelegate {
    @objc func pickerView(_ pickerView: PLPickerView, enumerateImageView imageView: UIImageView, forRow row: Int, forComponent component: Int)

    // - (UIImage * _Nullable)pickerView:(PLPickerView * _Nonnull)pickerView imageForRow:(NSInteger)row forComponent:(NSInteger)component;
}

@objc(PLPickerView)
class PLPickerView: UIPickerView {

    // -[UIPickerView tableView:cellForRowAtIndexPath:] (private)
    @objc(tableView:cellForRowAtIndexPath:)
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        typealias SuperIMP = @convention(c) (AnyObject, Selector, UITableView, IndexPath) -> UITableViewCell
        let selector = Selector(("tableView:cellForRowAtIndexPath:"))
        let imp = class_getMethodImplementation(UIPickerView.self, selector)!
        let superImpl = unsafeBitCast(imp, to: SuperIMP.self)
        let cell = superImpl(self, selector, tableView, indexPath)
        // cell.imageView.image = [(id<PLPickerViewDelegate>)self.delegate pickerView:self imageForRow:indexPath.row forComponent:indexPath.section];
        cell.imageView?.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        cell.imageView?.isSizeFixed = true
        cell.imageView?.layer.magnificationFilter = .nearest
        if let imageView = cell.imageView {
            (delegate as? PLPickerViewDelegate)?.pickerView(self, enumerateImageView: imageView, forRow: indexPath.row, forComponent: indexPath.section)
        }
        return cell
    }

    @objc(imageAtRow:column:)
    func imageAtRow(_ row: Int, column: Int) -> UIImage? {
        let indexPath = IndexPath(row: row, section: column)
        // The original always asks for column 0's table view, whatever
        // column was requested; preserved as-is.
        typealias TableViewForColumnIMP = @convention(c) (AnyObject, Selector, Int) -> UITableView?
        let selector = Selector(("tableViewForColumn:"))
        let imp = class_getMethodImplementation(UIPickerView.self, selector)!
        let tableViewForColumn = unsafeBitCast(imp, to: TableViewForColumnIMP.self)
        guard let tableView = tableViewForColumn(self, selector, 0) else {
            return nil
        }
        return self.tableView(tableView, cellForRowAt: indexPath).imageView?.image
    }
}
