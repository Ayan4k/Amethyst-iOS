import UIKit

// Converted from FileListViewController.h/.m (Objective-C) to Swift/UIKit,
// preserving layout, behaviour, ordering, strings and constants exactly.
// Assumes the bridging header exposes the existing core headers.

@objc(FileListViewController)
class FileListViewController: UITableViewController {

    @objc var listPath: String!
    @objc var whenDelete: ((String) -> Void)?
    @objc var whenItemSelected: ((String) -> Void)?

    private var fileList: [String] = []

    override func viewDidLoad() {
        super.viewDidLoad()

        fileList.removeAll()

        // List files
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(atPath: listPath)) ?? []
        for file in files {
            let path = (listPath as NSString).appendingPathComponent(file)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: path, isDirectory: &isDir)
            if !isDir.boolValue && file.hasSuffix(".json") {
                fileList.append((file as NSString).deletingPathExtension)
            }
        }

        tableView.separatorStyle = .singleLine
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return fileList.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        var cell = tableView.dequeueReusableCell(withIdentifier: "cell")

        if cell == nil {
            cell = UITableViewCell(style: .default, reuseIdentifier: "cell")
        }

        cell!.textLabel?.text = fileList[indexPath.row]
        return cell!
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        dismiss(animated: true, completion: nil)

        // The original calls the block unguarded (a nil block would crash).
        whenItemSelected!(fileList[indexPath.row])
    }

    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        if editingStyle == .delete {
            let str = fileList[indexPath.row]
            let fm = FileManager.default
            let path = "\(listPath!)/\(str).json"
            if whenDelete != nil {
                whenDelete!(path)
            }
            try? fm.removeItem(atPath: path)
            fileList.remove(at: indexPath.row)
            tableView.deleteRows(at: [indexPath], with: .fade)
        }
    }
}
