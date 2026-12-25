import Foundation

// Swift port of ModrinthSearchFilters.m. Kept independent of UIKit so
// profile resolution and API filters can be tested on macOS, exactly
// like the original. Same class name, selectors, keys and strings.

private func mrString(_ value: Any?) -> String {
    return value as? String ?? ""
}

private func mrCapture(_ value: String, _ pattern: String) -> String {
    guard let regex = try? NSRegularExpression(
        pattern: pattern, options: [.caseInsensitive]) else { return "" }
    let nsValue = value as NSString
    guard let match = regex.firstMatch(
        in: value, options: [],
        range: NSRange(location: 0, length: nsValue.length)),
        match.numberOfRanges > 1 else { return "" }
    return nsValue.substring(with: match.range(at: 1))
}

private func mrLoader(_ identifier: String, _ metadata: NSDictionary) -> String {
    var hints = identifier.lowercased()
    hints += " " + mrString(metadata["mainClass"]).lowercased()
    if let libraries = metadata["libraries"] as? NSArray {
        for library in libraries {
            if let library = library as? NSDictionary {
                hints += " " + mrString(library["name"]).lowercased()
            }
        }
    }
    // Quilt can include Fabric libraries and NeoForge can contain Forge names.
    if hints.contains("quilt-loader") || hints.contains("org.quiltmc") { return "quilt" }
    if hints.contains("neoforge") || hints.contains("net.neoforged") { return "neoforge" }
    if hints.contains("fabric-loader") || hints.contains("net.fabricmc") { return "fabric" }
    if hints.contains("net.minecraftforge") || hints.contains("cpw.mods.modlauncher")
        || hints.contains("cpw.mods.fml")
        || !mrCapture(identifier, "(?:^|[-_])(forge)(?:[-_]|$)").isEmpty { return "forge" }
    if hints.contains("liteloader") { return "liteloader" }
    return ""
}

private func mrGameVersion(_ identifier: String) -> String {
    var game = mrCapture(identifier, "^(?:fabric|quilt)-loader-[0-9.]+-(.+)$")
    if game.isEmpty {
        game = mrCapture(identifier, "^(?:forge-)?([0-9]+\\.[0-9]+(?:\\.[0-9]+)?)-forge(?:-|$)")
    }
    if game.isEmpty {
        game = mrCapture(identifier, "^forge-([0-9]+\\.[0-9]+(?:\\.[0-9]+)?)-")
    }
    if !game.isEmpty { return game }
    // Only recognize actual Minecraft IDs; a custom profile name is not a version.
    return mrCapture(identifier, "^((?:[0-9]+\\.[0-9]+(?:\\.[0-9]+)?(?:[- ](?:pre|rc|snapshot)(?:[- ]?[0-9]+))?|[0-9]{2}w[0-9]{2}[a-z]|[ab][0-9]+\\.[0-9]+(?:\\.[0-9]+)?))$")
}

private func mrJSON(_ value: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: []),
          let string = String(data: data, encoding: .utf8) else { return "" }
    return string
}

@objc(ModrinthSearchFilters)
class ModrinthSearchFilters: NSObject {

    @objc(defaultsForProfile:instanceRoot:latestVersions:)
    class func defaults(forProfile profile: [AnyHashable: Any],
                        instanceRoot root: String?,
                        latestVersions latest: [AnyHashable: Any]) -> [AnyHashable: Any] {
        var identifier = mrString(profile["lastVersionId"])
        if identifier == "latest-release" { identifier = mrString(latest["release"]) }
        if identifier == "latest-snapshot" { identifier = mrString(latest["snapshot"]) }
        var loader = ""
        var game = ""
        var visited = Set<String>()
        while !identifier.isEmpty && !visited.contains(identifier) && visited.count < 64 {
            visited.insert(identifier)
            var metadata = NSDictionary()
            if identifier == (identifier as NSString).lastPathComponent,
               let root = root, !root.isEmpty {
                let path = ((root as NSString).appendingPathComponent("versions") as NSString)
                    .appendingPathComponent(identifier)
                let data = try? Data(contentsOf: URL(fileURLWithPath:
                    (path as NSString).appendingPathComponent(identifier + ".json")))
                if let data = data,
                   let parsed = (try? JSONSerialization.jsonObject(with: data, options: []))
                       as? NSDictionary {
                    metadata = parsed
                }
            }
            if loader.isEmpty { loader = mrLoader(identifier, metadata) }
            var parent = mrString(metadata["inheritsFrom"])
            if parent.isEmpty { parent = mrString(metadata["jar"]) }
            // An explicit base version takes precedence over heuristics in a custom ID.
            if parent.isEmpty || parent == identifier {
                if game.isEmpty { game = mrGameVersion(identifier) }
                break
            }
            identifier = parent
        }
        return ["isModpack": false, "name": "", "mcVersion": game,
                "loader": loader, "categories": [Any](), "index": "relevance"]
    }

    @objc(modCategoriesFromTags:)
    class func modCategories(fromTags tags: [Any]) -> [String] {
        return categories(fromTags: tags, contentType: "mod")
    }

    @objc(contentTypeForFilters:)
    class func contentType(forFilters filters: [AnyHashable: Any]) -> String {
        let type = mrString(filters["contentType"])
        if ["mod", "resourcepack", "shader", "modpack"].contains(type) { return type }
        let isModpack = (filters["isModpack"] as? NSNumber)?.boolValue
            ?? (filters["isModpack"] as? NSString)?.boolValue ?? false
        return isModpack ? "modpack" : "mod"
    }

    @objc(defaultsForProfile:instanceRoot:latestVersions:contentType:)
    class func defaults(forProfile profile: [AnyHashable: Any],
                        instanceRoot root: String?,
                        latestVersions latest: [AnyHashable: Any],
                        contentType type: String) -> [AnyHashable: Any] {
        var defaults = defaults(forProfile: profile, instanceRoot: root,
                                latestVersions: latest)
        defaults["contentType"] = type
        if type != "mod" { defaults["loader"] = "" }
        return defaults
    }

    @objc(categoriesFromTags:contentType:)
    class func categories(fromTags tags: [Any], contentType type: String) -> [String] {
        var names = [String]()
        for tag in tags {
            guard let tag = tag as? NSDictionary,
                  (tag["project_type"] as? String) == type,
                  (tag["header"] as? String) == "categories" else { continue }
            let name = mrString(tag["name"])
            if !name.isEmpty && !names.contains(name) { names.append(name) }
        }
        return names.sorted { ($0 as NSString).compare($1) == .orderedAscending }
    }

    @objc(searchParameters:offset:limit:)
    class func searchParameters(_ filters: [AnyHashable: Any],
                                offset: UInt, limit: UInt) -> [AnyHashable: Any] {
        let type = contentType(forFilters: filters)
        var facets: [[String]] = [["project_type:\(type)"]]
        let game = mrString(filters["mcVersion"])
        let loader = mrString(filters["loader"])
        if !game.isEmpty { facets.append(["versions:\(game)"]) }
        if !loader.isEmpty && type == "mod" { facets.append(["categories:\(loader)"]) }
        // The website intersects selected content categories with one
        // another and the loader.
        var seen = Set<String>()
        if let categories = filters["categories"] as? NSArray {
            for category in categories {
                let name = mrString(category)
                if name.isEmpty || seen.contains(name) { continue }
                seen.insert(name)
                facets.append(["categories:\(name)"])
            }
        }
        var index = mrString(filters["index"])
        if !["relevance", "downloads", "follows", "newest", "updated"].contains(index) {
            index = "relevance"
        }
        // The HTTP client encodes query parameters. Replacing spaces
        // with '+' changes the search text.
        return ["query": mrString(filters["name"]), "facets": mrJSON(facets),
                "index": index, "offset": NSNumber(value: offset),
                "limit": NSNumber(value: max(1, min(limit, 100)))]
    }

    @objc(versionParameters:)
    class func versionParameters(_ filters: [AnyHashable: Any]) -> [AnyHashable: Any] {
        var params: [AnyHashable: Any] = ["include_changelog": "false"]
        let game = mrString(filters["mcVersion"])
        let loader = mrString(filters["loader"])
        if !game.isEmpty { params["game_versions"] = mrJSON([game]) }
        if !loader.isEmpty && contentType(forFilters: filters) == "mod" {
            params["loaders"] = mrJSON([loader])
        }
        return params
    }

    @objc(versions:matchingFilters:)
    class func versions(_ versions: [Any],
                        matchingFilters filters: [AnyHashable: Any]) -> [NSDictionary] {
        let game = mrString(filters["mcVersion"])
        let loader = mrString(filters["loader"])
        var matches = [NSDictionary]()
        for version in versions {
            guard let version = version as? NSDictionary else { continue }
            let games = version["game_versions"]
            let loaders = version["loaders"]
            if !game.isEmpty {
                guard let games = games as? NSArray, games.contains(game) else { continue }
            }
            if !loader.isEmpty && contentType(forFilters: filters) == "mod" {
                guard let loaders = loaders as? NSArray, loaders.contains(loader) else { continue }
            }
            if mrString(version["id"]).isEmpty { continue }
            matches.append(version)
        }
        return matches
    }
}
