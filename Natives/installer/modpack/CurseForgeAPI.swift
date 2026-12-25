import Foundation
import Security

// Swift port of CurseForgeAPI.m. Same class name, selectors, endpoints,
// keys, strings and .zip modpack install flow. PLProfiles,
// MinecraftResourceDownloadTask and UnzipKit stay Objective-C via the
// bridging header; localize() is the existing C helper.
//
// Key handling is identical to the original: a user-supplied key in
// Settings (Keychain, service "Amethyst.CurseForge", account "api-key")
// overrides the bundled default, and neither key is ever logged. The
// bundled default below.

private func cfString(_ value: Any?) -> String {
    return value as? String ?? ""
}

// Bundled default key (publicly published, per owner) so CurseForge uses
// the official API instead of the slow MCIM mirror out of the box. A
// user-supplied key in Settings overrides it. Never log either key.
//
private func cfBundledKey() -> String { return "$2a$10$bL4bIL5pUWqfcO7KQtnMReakwtfHbNKh6v1uTpKlzhwoueEJQnPnm" }

private func cfKey() -> String {
    let user = CurseForgeAPI.apiKey() ?? ""
    return user.isEmpty ? cfBundledKey() : user
}

// JSON null arrives as NSNull, and NSNull answers no selector at all:
// -[NSNull boolValue] is a crash, not a NO. Every scalar read from an
// API response goes through these.
private func cfBool(_ value: Any?) -> Bool {
    if let number = value as? NSNumber { return number.boolValue }
    if let string = value as? NSString { return string.boolValue }
    return false
}

private func cfUnsigned(_ value: Any?) -> UInt {
    if let number = value as? NSNumber { return number.uintValue }
    if let string = value as? NSString {
        return string.integerValue > 0 ? UInt(string.integerValue) : 0
    }
    return 0
}

private func cfIdentifier(_ value: Any?) -> String {
    if let number = value as? NSNumber { return number.stringValue }
    return cfString(value)
}

// MCIM exposes a keyless CurseForge-compatible API and file proxy.
// Keep the original path, query, and fragment while changing only the host.
private func cfMirrorDownloadURL(_ value: String?) -> String {
    guard let value = value, !value.isEmpty else { return value ?? "" }
    guard var components = URLComponents(string: value) else { return value }
    let host = components.host?.lowercased()
    let cdnHosts: Set<String> = ["edge.forgecdn.net", "mediafilez.forgecdn.net",
                                 "media.forgecdn.net"]
    if cfKey().isEmpty, let host = host, cdnHosts.contains(host) {
        components.host = "mod.mcimirror.top"
        return components.url?.absoluteString ?? value
    }
    return value
}

// CurseForge withholds downloadUrl when the author turned off
// third-party distribution, but the file itself still sits on the Forge
// CDN at a path built from the file id and the file name:
// files/<id / 1000>/<id % 1000>/<fileName>. The file only lives on one
// host, so the rest are kept as fallbacks rather than assumed dead.
private func cfCDNURLs(_ fileID: NSNumber?, _ fileName: String) -> [String] {
    guard let fileID = fileID, !fileName.isEmpty else { return [] }
    let identifier = fileID.int64Value
    if identifier <= 0 { return [] }
    let allowed = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    let encoded = fileName.addingPercentEncoding(withAllowedCharacters: allowed)
        ?? fileName
    let path = String(format: "files/%lld/%lld/%@",
                      identifier / 1000, identifier % 1000, encoded)
    var urls = [String]()
    for host in ["mediafilez.forgecdn.net", "media.forgecdn.net",
                 "edge.forgecdn.net"] {
        urls.append(String(format: "https://%@/%@", host, path))
    }
    return urls
}

private func cfLoader(_ filters: [AnyHashable: Any]) -> NSNumber? {
    if ModrinthSearchFilters.contentType(forFilters: filters) != "mod" {
        return nil
    }
    let loaders: [String: NSNumber] = [
        "forge": 1, "liteloader": 3, "fabric": 4, "quilt": 5, "neoforge": 6,
    ]
    return loaders[cfString(filters["loader"])]
}

@objc(CurseForgeAPI)
class CurseForgeAPI: ModpackAPI {

    @objc class func keyQuery() -> NSDictionary {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Amethyst.CurseForge",
            kSecAttrAccount as String: "api-key",
        ] as NSDictionary
    }

    // The user-supplied key only (Settings UI); empty means the bundled
    // default key is used for transport.
    @objc class func apiKey() -> String? {
        let query = NSMutableDictionary(dictionary: keyQuery())
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return ""
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    @objc(setAPIKey:error:)
    class func setAPIKey(_ key: String) throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = keyQuery()
        var status: OSStatus
        if key.isEmpty {
            status = SecItemDelete(query as CFDictionary)
            if status == errSecItemNotFound { status = errSecSuccess }
        } else {
            let values = [
                kSecValueData as String: key.data(using: .utf8) as Any,
            ] as NSDictionary
            status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
            if status == errSecItemNotFound {
                let item = NSMutableDictionary(dictionary: query)
                item.addEntries(from: values as! [AnyHashable: Any])
                item[kSecAttrAccessible as String] =
                    kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(item as CFDictionary, nil)
            }
        }
        if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [
                            NSLocalizedDescriptionKey: NSLocalizedString(
                                "content.curseforge.key_error", comment: ""),
                          ])
        }
        NotificationCenter.default.post(
            name: Notification.Name("CurseForgeConfigurationDidChange"),
            object: nil)
    }

    override init() {
        // Official CurseForge API by default via the bundled key; the
        // MCIM mirror remains only as a no-key fallback path.
        let baseURL = cfKey().isEmpty
            ? "https://mod.mcimirror.top/curseforge/v1"
            : "https://api.curseforge.com/v1"
        super.init(url: baseURL)
    }

    @objc class func isConfigured() -> Bool { return true }

    @objc func checkConfiguration() -> Bool {
        return true
    }

    override func requestHeaders() -> [String: String] {
        let key = cfKey()
        return key.isEmpty ? [:] : ["x-api-key": key]
    }

    override func getEndpoint(_ endpoint: String,
                              params: [AnyHashable: Any]?) -> Any? {
        if !checkConfiguration() { return nil }
        // List and detail requests are allowed to run until they answer:
        // the keyless mirror can take 20-60s and used to be cut off at
        // 30s. Categories stay short so a dead mirror still fails
        // visibly instead of hanging.
        requestTimeout = endpoint.hasPrefix("mods") ? 120 : 20
        return super.getEndpoint(endpoint, params: params)
    }

    override func postEndpoint(_ endpoint: String,
                               params: [AnyHashable: Any]?) -> Any? {
        return checkConfiguration()
            ? super.postEndpoint(endpoint, params: params) : nil
    }

    @objc(listFromResponse:)
    func list(fromResponse response: Any?) -> NSArray? {
        guard let response = response else { return nil }
        if let dict = response as? NSDictionary,
           let data = dict["data"] as? NSArray {
            return data
        }
        lastError = NSError(domain: "CurseForge", code: 1, userInfo: [
            NSLocalizedDescriptionKey: NSLocalizedString(
                "content.invalid_response", comment: ""),
        ])
        return nil
    }

    private static var classIDsStorage: [String: NSNumber]?

    @objc(classIDForType:)
    func classID(forType type: String) -> NSNumber? {
        // Discover section IDs instead of embedding IDs that may change
        // on CurseForge.
        objc_sync_enter(CurseForgeAPI.self)
        let cached = CurseForgeAPI.classIDsStorage?[type]
        objc_sync_exit(CurseForgeAPI.self)
        if let cached = cached { return cached }
        // The mirror rejects a boolean query value that is not the
        // literal "true"/"false" (AFNetworking serialises @YES as "1"
        // and the request comes back 400).
        guard let classes = list(fromResponse: getEndpoint(
            "categories",
            params: ["gameId": 432, "classesOnly": "true"])) else {
            return nil
        }
        var ids = [String: NSNumber]()
        let types = ["mc-mods": "mod", "mods": "mod",
                     "texture-packs": "resourcepack",
                     "resource-packs": "resourcepack",
                     "shaders": "shader", "modpacks": "modpack"]
        for itemObject in classes {
            guard let item = itemObject as? NSDictionary,
                  let id = item["id"] as? NSNumber else { continue }
            if let kind = types[cfString(item["slug"])] {
                ids[kind] = id
            }
        }
        objc_sync_enter(CurseForgeAPI.self)
        CurseForgeAPI.classIDsStorage = ids
        objc_sync_exit(CurseForgeAPI.self)
        if ids[type] == nil {
            lastError = NSError(domain: "CurseForge", code: 2, userInfo: [
                NSLocalizedDescriptionKey: NSLocalizedString(
                    "content.section_unavailable", comment: ""),
            ])
        }
        return ids[type]
    }

    override func categories(forContentType type: String) -> [NSDictionary]? {
        guard let classID = classID(forType: type) else { return nil }
        guard let categories = list(fromResponse: getEndpoint(
            "categories", params: ["gameId": 432, "classId": classID])) else {
            return nil
        }
        var records = [NSDictionary]()
        for itemObject in categories {
            guard let item = itemObject as? NSDictionary,
                  item["id"] is NSNumber, !cfBool(item["isClass"]),
                  (item["classId"] as? NSNumber)?.isEqual(classID) == true
            else { continue }
            records.append([
                "id": cfIdentifier(item["id"]),
                "name": cfString(item["name"]),
                "slug": cfString(item["slug"]),
            ] as NSDictionary)
        }
        return records.sorted {
            cfString($0["name"]).localizedCaseInsensitiveCompare(
                cfString($1["name"])) == .orderedAscending
        }
    }

    @objc(searchParameters:classID:offset:)
    class func searchParameters(_ filters: [AnyHashable: Any],
                                classID: NSNumber,
                                offset: UInt) -> [AnyHashable: Any] {
        let sorts: [String: NSNumber] = [
            "relevance": 2, "downloads": 6, "newest": 11, "updated": 3,
        ]
        let sort = sorts[cfString(filters["index"])] ?? 2
        // pageSize 20 instead of 50 and no empty searchFilter: measured
        // against the mirror, that is 20s instead of 56s for the same
        // first page.
        var params: [AnyHashable: Any] = [
            "gameId": 432, "classId": classID,
            "index": NSNumber(value: offset), "pageSize": 20,
            "sortField": sort, "sortOrder": "desc",
        ]
        let searchFilter = cfString(filters["name"])
        if !searchFilter.isEmpty { params["searchFilter"] = searchFilter }
        let game = cfString(filters["mcVersion"])
        if !game.isEmpty { params["gameVersion"] = game }
        // CurseForge requires a game version together with the search
        // loader parameter.
        if let loader = cfLoader(filters), !game.isEmpty {
            params["modLoaderType"] = loader
        }
        let categories = filters["categories"] as? NSArray ?? []
        var ids = [NSNumber]()
        for category in categories {
            let value = cfString(category)
            if (value as NSString).integerValue > 0 && ids.count < 10
                && !ids.contains(NSNumber(value: (value as NSString).integerValue)) {
                ids.append(NSNumber(value: (value as NSString).integerValue))
            }
        }
        if !ids.isEmpty {
            params["categoryIds"] = String(
                data: (try? JSONSerialization.data(
                    withJSONObject: ids, options: [])) ?? Data(),
                encoding: .utf8) ?? ""
        }
        return params
    }

    override func searchMod(withFilters filters: [AnyHashable: Any],
                            previousPageResult previous: NSMutableArray?)
        -> NSMutableArray? {
        guard let classID = classID(forType: ModrinthSearchFilters
            .contentType(forFilters: filters)) else { return nil }
        if (previous?.count ?? 0) >= 10000 {
            reachedLastPage = true
            return previous?.mutableCopy() as? NSMutableArray
        }
        let response = getEndpoint(
            "mods/search",
            params: CurseForgeAPI.searchParameters(
                filters, classID: classID,
                offset: UInt(previous?.count ?? 0)))
        guard let hits = list(fromResponse: response) else { return nil }
        let result = previous != nil
            ? (previous!.mutableCopy() as! NSMutableArray) : NSMutableArray()
        for itemObject in hits {
            guard let item = itemObject as? NSDictionary,
                  item["id"] is NSNumber,
                  (item["classId"] as? NSNumber)?.isEqual(classID) == true
            else { continue }
            var authors = [String]()
            if let authorList = item["authors"] as? NSArray {
                for authorObject in authorList {
                    if let author = authorObject as? NSDictionary,
                       !cfString(author["name"]).isEmpty {
                        authors.append(author["name"] as? String ?? "")
                    }
                }
            }
            let logo = item["logo"] as? NSDictionary ?? NSDictionary()
            let links = item["links"] as? NSDictionary ?? NSDictionary()
            // Mutable like Modrinth hits: the modpack screen stores
            // loaded version details back into the item it was given.
            result.add([
                "id": cfIdentifier(item["id"]),
                "provider": "curseforge",
                "contentType": ModrinthSearchFilters.contentType(
                    forFilters: filters),
                "title": cfString(item["name"]),
                "description": cfString(item["summary"]),
                "author": authors.joined(separator: ", "),
                "imageUrl": cfString(logo["thumbnailUrl"]),
                "websiteUrl": cfString(links["websiteUrl"]),
            ] as NSMutableDictionary)
        }
        let pagination = (response as? NSDictionary)?["pagination"]
            as? NSDictionary ?? NSDictionary()
        reachedLastPage = hits.count == 0
            || (previous?.count ?? 0) + hits.count
                >= min(10000, Int(cfUnsigned(pagination["totalCount"])))
        return result
    }

    @objc(versionFromFile:)
    class func version(fromFile file: NSDictionary?) -> NSDictionary? {
        guard let file = file,
              file["id"] is NSNumber, file["modId"] is NSNumber else {
            return nil
        }
        var sha1 = ""
        if let hashes = file["hashes"] as? NSArray {
            for hashObject in hashes {
                if let hash = hashObject as? NSDictionary,
                   (hash["algo"] as? NSNumber)?.isEqual(NSNumber(value: 1)) == true {
                    sha1 = cfString(hash["value"])
                }
            }
        }
        let games = file["gameVersions"] as? NSArray ?? []
        var loaders = [String]()
        var versions = [String]()
        for gameObject in games {
            guard let game = gameObject as? String else { continue }
            if ["forge", "fabric", "quilt", "neoforge", "liteloader"]
                .contains(game.lowercased()) {
                loaders.append(game.lowercased())
            } else {
                versions.append(game)
            }
        }
        // An empty downloadUrl means the author turned off third-party
        // distribution, not that the file is gone: the CDN path is
        // derivable from the id and the file name, so keep it
        // downloadable and let the installer walk the candidate hosts.
        let downloadURL = cfString(file["downloadUrl"])
        var urls = [String]()
        if !downloadURL.isEmpty { urls.append(cfMirrorDownloadURL(downloadURL)) }
        for candidate in cfCDNURLs(file["id"] as? NSNumber,
                                   cfString(file["fileName"])) {
            if !urls.contains(candidate) { urls.append(candidate) }
        }
        let download: NSDictionary = [
            "filename": cfString(file["fileName"]),
            "url": urls.first ?? "",
            "urls": urls,
            "size": file["fileLength"] as? NSNumber ?? 0,
            "hashes": ["sha1": sha1],
            "primary": true,
        ]
        // isEarlyAccessContent is null for ordinary files on the mirror,
        // which is what crashed the versions screen: [NSNull boolValue]
        // is an unrecognized selector.
        let available = cfBool(file["isAvailable"])
            && !cfBool(file["isServerPack"])
            && !cfBool(file["isEarlyAccessContent"]) && !urls.isEmpty
        var dependencies = [NSDictionary]()
        let depList = file["dependencies"] as? NSArray ?? []
        for depObject in depList {
            guard let dep = depObject as? NSDictionary else { continue }
            let types: [NSNumber: String] = [3: "required", 5: "incompatible"]
            let type = (dep["relationType"] as? NSNumber).flatMap { types[$0] }
            if let type = type, !cfIdentifier(dep["modId"]).isEmpty {
                dependencies.append([
                    "project_id": cfIdentifier(dep["modId"]),
                    "dependency_type": type,
                ] as NSDictionary)
            }
        }
        let releaseTypes: [NSNumber: String] = [
            1: "release", 2: "beta", 3: "alpha",
        ]
        return [
            "id": cfIdentifier(file["id"]),
            "project_id": cfIdentifier(file["modId"]),
            "provider": "curseforge",
            "name": cfString(file["displayName"]),
            "version_number": cfString(file["displayName"]),
            "date_published": cfString(file["fileDate"]),
            "game_versions": versions,
            "loaders": loaders,
            "version_type": (file["releaseType"] as? NSNumber)
                .flatMap { releaseTypes[$0] } ?? "",
            "files": [download],
            "downloadUnavailable": !available,
            "dependencies": dependencies,
        ] as NSDictionary
    }

    override func versions(forProject projectID: String,
                           filters: [AnyHashable: Any]) -> [NSDictionary]? {
        var versions = [NSDictionary]()
        var params: [AnyHashable: Any] = ["pageSize": 50]
        if !cfString(filters["mcVersion"]).isEmpty {
            params["gameVersion"] = filters["mcVersion"]
        }
        if let loader = cfLoader(filters) {
            params["modLoaderType"] = loader
        }
        var offset = 0
        while offset < 10000 {
            params["index"] = NSNumber(value: offset)
            let response = getEndpoint(
                String(format: "mods/%@/files", projectID), params: params)
            guard let files = list(fromResponse: response) else { return nil }
            for file in files {
                if let version = CurseForgeAPI.version(
                    fromFile: file as? NSDictionary) {
                    versions.append(version)
                }
            }
            let pagination = (response as? NSDictionary)?["pagination"]
                as? NSDictionary ?? NSDictionary()
            if files.count == 0
                || offset + files.count >= Int(cfUnsigned(pagination["totalCount"])) {
                break
            }
            offset += 50
        }
        let matched = ModrinthSearchFilters.versions(
            versions, matchingFilters: filters)
        return matched.sorted {
            cfString($0["date_published"]) > cfString($1["date_published"])
        }
    }

    override func project(forID projectID: String) -> NSDictionary? {
        let response = getEndpoint("mods/" + projectID, params: nil)
        let item = (response as? NSDictionary)?["data"] as? NSDictionary
        guard let item = item, item["id"] is NSNumber else { return nil }
        let logo = item["logo"] as? NSDictionary ?? NSDictionary()
        let links = item["links"] as? NSDictionary ?? NSDictionary()
        return [
            "id": cfIdentifier(item["id"]),
            "provider": "curseforge",
            "contentType": "mod",
            "title": cfString(item["name"]),
            "description": cfString(item["summary"]),
            "imageUrl": cfString(logo["thumbnailUrl"]),
            "author": "",
            "websiteUrl": cfString(links["websiteUrl"]),
        ] as NSDictionary
    }

    override func version(forID versionID: String,
                          projectID: String) -> NSDictionary? {
        let response = getEndpoint(
            String(format: "mods/%@/files/%@", projectID, versionID),
            params: nil)
        guard let responseDict = response as? NSDictionary else { return nil }
        return CurseForgeAPI.version(
            fromFile: responseDict["data"] as? NSDictionary)
    }

    // MARK: - Modpacks

    // Same detail shape ModrinthAPI fills in, so the modpack screen and
    // the download task do not care which provider a pack came from.
    override func loadDetails(ofMod item: NSMutableDictionary) {
        let projectID = cfIdentifier(item["id"])
        if projectID.isEmpty {
            lastError = NSError(domain: "CurseForge", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "This modpack could not be opened.",
            ])
            return
        }
        guard let versions = versions(
            forProject: projectID, filters: ["contentType": "modpack"]) else {
            return
        }

        let names = NSMutableArray()
        let mcNames = NSMutableArray()
        let sizes = NSMutableArray()
        let urls = NSMutableArray()
        let hashes = NSMutableArray()
        for version in versions {
            let file = (version["files"] as? NSArray)?.firstObject
                as? NSDictionary
            let url = cfString(file?["url"])
            // Server packs and files CurseForge will not hand out never
            // reach the version menu; picking one could only fail later.
            if file == nil || url.isEmpty
                || cfBool(version["downloadUnavailable"]) {
                continue
            }
            var name = cfString(version["name"])
            if name.isEmpty { name = cfString(version["version_number"]) }
            if name.isEmpty { name = cfString(file?["filename"]) }
            let games = version["game_versions"] as? NSArray ?? []
            let hashMap = file?["hashes"] as? NSDictionary ?? NSDictionary()
            names.add(name.isEmpty ? "Modpack" : name)
            mcNames.add(cfString(games.firstObject))
            sizes.add(file?["size"] as? NSNumber ?? 0)
            urls.add(url)
            // Empty, not NSNull: the download task reads sha.length directly.
            hashes.add(cfString(hashMap["sha1"]))
        }
        if names.count == 0 {
            lastError = NSError(domain: "CurseForge", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "This modpack has no downloadable versions.",
            ])
            return
        }
        item["versionNames"] = names
        item["mcVersionNames"] = mcNames
        item["versionSizes"] = sizes
        item["versionUrls"] = urls
        item["versionHashes"] = hashes
        item["versionDetailsLoaded"] = true
    }

    // Resolve manifest files[] entries (projectID + fileID) to
    // downloadable files. Batch first so a 200-mod pack is a couple of
    // requests, not 200; a batch the mirror refuses falls back to one
    // request per file, but a batch that timed out does not (that would
    // multiply an already long wait).
    @objc(resolvePackFiles:downloader:)
    func resolvePackFiles(_ entries: [NSDictionary],
                          downloader: MinecraftResourceDownloadTask)
        -> [NSNumber: NSDictionary]? {
        var resolved = [NSNumber: NSDictionary]()
        let chunkSize = 100
        var start = 0
        while start < entries.count {
            if downloader.isCancelled || downloader.progress.isCancelled {
                return nil
            }
            let chunk = Array(entries[start..<min(chunkSize, entries.count - start) + start])
            var fileIDs = [NSNumber]()
            for entry in chunk {
                if let fileID = entry["fileID"] as? NSNumber {
                    fileIDs.append(fileID)
                }
            }

            // Above 120 so the shared request layer does not retry a timeout.
            requestTimeout = 121
            let files = list(fromResponse: postEndpoint(
                "mods/files", params: ["fileIds": fileIDs]))
            let timedOut = lastError?.domain == NSURLErrorDomain
                && lastError?.code == NSURLErrorTimedOut
            if let files = files {
                for fileObject in files {
                    let file = fileObject as? NSDictionary
                    let version = CurseForgeAPI.version(fromFile: file)
                    let fileID = file?["id"] as? NSNumber
                    if let version = version, let fileID = fileID {
                        resolved[fileID] = version
                    }
                }
            } else if timedOut {
                return nil
            }
            for entry in chunk {
                guard let entryFileID = entry["fileID"] as? NSNumber,
                      resolved[entryFileID] == nil else { continue }
                if downloader.isCancelled || downloader.progress.isCancelled {
                    return nil
                }
                let version = version(
                    forID: cfIdentifier(entry["fileID"]),
                    projectID: cfIdentifier(entry["projectID"]))
                if let version = version {
                    resolved[entryFileID] = version
                }
            }
            start += chunkSize
        }
        return resolved
    }

    override func downloader(_ downloader: MinecraftResourceDownloadTask,
                             submitDownloadTasksFromPackage packagePath: String,
                             toPath destPath: String) {
        let archive: UZKArchive
        do {
            archive = try UZKArchive(path: packagePath)
        } catch {
            downloader.finishDownloadWithErrorString(String(
                format: localize("content.modpack.error_open", nil),
                (error as NSError).localizedDescription))
            return
        }

        let manifestData = try? archive.extractData(fromFile: "manifest.json")
        let manifest = manifestData.flatMap {
            (try? JSONSerialization.jsonObject(with: $0, options: [])) as? NSDictionary
        }
        guard let manifest = manifest,
              cfString(manifest["manifestType"]) == "minecraftModpack" else {
            downloader.finishDownloadWithErrorString(
                "This file is not a valid CurseForge modpack: manifest.json is missing or is not a Minecraft modpack manifest.")
            return
        }

        // A local pack is untrusted input: validate everything the
        // install relies on, and resolve every file, before downloading
        // or writing anything.
        var packName = cfString(manifest["name"])
        if packName.isEmpty {
            packName = (destPath as NSString).lastPathComponent
        }
        let minecraft = manifest["minecraft"] as? NSDictionary
        let minecraftVersion = cfString(minecraft?["version"])
        let manifestFiles = manifest["files"] as? NSArray
        guard !minecraftVersion.isEmpty, let manifestFiles = manifestFiles else {
            downloader.finishDownloadWithErrorString(
                "This CurseForge modpack is missing its Minecraft version or file list.")
            return
        }

        let dependencies = NSMutableDictionary()
        dependencies["minecraft"] = minecraftVersion
        let modLoaders = minecraft?["modLoaders"]
        if modLoaders != nil && !(modLoaders is NSArray) {
            downloader.finishDownloadWithErrorString(
                "This CurseForge modpack has an invalid mod loader list.")
            return
        }
        var loaderID: String?
        for loaderObject in (modLoaders as? NSArray) ?? [] {
            guard let loader = loaderObject as? NSDictionary else { continue }
            let candidate = cfString(loader["id"])
            if candidate.isEmpty { continue }
            if loaderID == nil { loaderID = candidate }
            if cfBool(loader["primary"]) { loaderID = candidate; break }
        }
        if ((modLoaders as? NSArray)?.count ?? 0) > 0 && loaderID == nil {
            downloader.finishDownloadWithErrorString(
                "This CurseForge modpack does not name a mod loader Amethyst can install.")
            return
        }
        if let loaderID = loaderID {
            // Loader ids look like forge-47.2.0 / fabric-0.15.11;
            // translate to the dependency keys ModpackUtils already
            // understands.
            let separator = (loaderID as NSString).range(of: "-")
            let loaderName = separator.location == NSNotFound
                ? loaderID.lowercased()
                : (loaderID as NSString).substring(to: separator.location).lowercased()
            let loaderVersion = separator.location == NSNotFound
                ? ""
                : (loaderID as NSString).substring(from: separator.location + 1)
            let dependencyKeys = ["forge": "forge", "neoforge": "neoforge",
                                  "fabric": "fabric-loader",
                                  "quilt": "quilt-loader"]
            guard let dependencyKey = dependencyKeys[loaderName],
                  !loaderVersion.isEmpty else {
                downloader.finishDownloadWithErrorString(String(
                    format: "This modpack needs a loader Amethyst does not install from modpacks yet: %@",
                    loaderID))
                return
            }
            dependencies[dependencyKey] = loaderVersion
        }
        let depInfo = ModpackUtils.info(forDependencies: dependencies)
        if depInfo["id"] == nil {
            downloader.finishDownloadWithErrorString(String(
                format: "This modpack needs a loader Amethyst does not install from modpacks yet: %@",
                loaderID ?? "unknown"))
            return
        }

        var overrides = cfString(manifest["overrides"])
        if overrides.isEmpty { overrides = "overrides" }
        if overrides.hasPrefix("/")
            || (overrides as NSString).pathComponents.contains("..") {
            downloader.finishDownloadWithErrorString(
                "This CurseForge modpack has an invalid overrides folder.")
            return
        }

        // Optional files (required: false) install too, like Modrinth
        // packs: the whole pack the author shipped, no questions asked.
        var entries = [NSDictionary]()
        var seenFileIDs = Set<NSNumber>()
        for entryObject in manifestFiles {
            guard let entry = entryObject as? NSDictionary else {
                downloader.finishDownloadWithErrorString(
                    "This CurseForge modpack has an invalid file entry.")
                return
            }
            let projectID = Int64(cfUnsigned(entry["projectID"]))
            let fileID = Int64(cfUnsigned(entry["fileID"]))
            if projectID <= 0 || fileID <= 0 {
                downloader.finishDownloadWithErrorString(
                    "This CurseForge modpack has an invalid file entry.")
                return
            }
            if seenFileIDs.contains(NSNumber(value: fileID)) { continue }
            seenFileIDs.insert(NSNumber(value: fileID))
            entries.append([
                "projectID": NSNumber(value: projectID),
                "fileID": NSNumber(value: fileID),
            ] as NSDictionary)
        }

        let resolved = resolvePackFiles(entries, downloader: downloader)
        if downloader.isCancelled || downloader.progress.isCancelled { return }
        guard let resolved = resolved else {
            downloader.finishDownloadWithErrorString(String(
                format: "Could not get this modpack's file list from CurseForge: %@",
                lastError?.localizedDescription ?? "unknown error"))
            return
        }

        // Download URLs come from the CurseForge API only, never from
        // the zip, so a local file cannot point downloads anywhere
        // else. Files whose downloadUrl CurseForge withholds already
        // carry CDN candidates from versionFromFile:.
        var plan = [NSDictionary]()
        var seenPaths = Set<String>()
        for entry in entries {
            let version = (entry["fileID"] as? NSNumber).flatMap { resolved[$0] }
            let file = (version?["files"] as? NSArray)?.firstObject
                as? NSDictionary
            let fileName = cfString(file?["filename"])
            let url = cfString(file?["url"])
            if version == nil
                || cfString(version?["project_id"]) != cfIdentifier(entry["projectID"])
                || file == nil || url.isEmpty
                || cfBool(version?["downloadUnavailable"]) {
                downloader.finishDownloadWithErrorString(String(
                    format: "A file in this modpack is not available for download: %@",
                    fileName.isEmpty ? cfIdentifier(entry["fileID"]) : fileName))
                return
            }
            if fileName.isEmpty
                || (fileName as NSString).lastPathComponent != fileName
                || fileName == "." || fileName == ".."
                || fileName.contains("\\") {
                downloader.finishDownloadWithErrorString(String(
                    format: "This modpack has an invalid file name: %@",
                    fileName.isEmpty ? "(no name)" : fileName))
                return
            }
            let relativePath = ("mods" as NSString)
                .appendingPathComponent(fileName)
            guard let path = ModpackUtils.safePath(
                forRelativePath: relativePath, withinDirectory: destPath) else {
                downloader.finishDownloadWithErrorString(String(
                    format: "This modpack has an invalid file entry: %@",
                    relativePath))
                return
            }
            if seenPaths.contains(path.lowercased()) { continue }
            seenPaths.insert(path.lowercased())
            let hashMap = file?["hashes"] as? NSDictionary ?? NSDictionary()
            plan.append([
                "url": url,
                "size": file?["size"] as? NSNumber ?? 0,
                "sha": cfString(hashMap["sha1"]),
                "path": path,
                "relativePath": relativePath,
            ] as NSDictionary)
        }

        downloader.progress.totalUnitCount = Int64(plan.count)
        // Profile name decided up front: the loader install queued below
        // needs it, and it must be queued before any file download can
        // finish the progress (a fully cached pack finishes instantly).
        let profiles = PLProfiles.current!
        var profileName = packName
        var suffix = 2
        while profiles.profiles.object(forKey: profileName) != nil {
            profileName = String(format: "%@ %lu", packName, suffix)
            suffix += 1
        }
        ModpackUtils.queueLoaderInstallIfNeeded(
            forDepInfo: depInfo, downloader: downloader,
            profileName: profileName)
        for item in plan {
            if downloader.isCancelled || downloader.progress.isCancelled {
                return
            }
            let sha = cfString(item["sha"])
            let task = downloader.createDownloadTask(
                item["url"] as? String ?? "",
                size: UInt((item["size"] as? NSNumber)?.uint64Value ?? 0),
                sha: sha.isEmpty ? nil : sha, altName: nil,
                toPath: item["path"] as? String ?? "")
            if let task = task {
                downloader.fileList.add(item["relativePath"] as Any)
                task.resume()
            } else if !downloader.progress.isCancelled {
                downloader.progress.completedUnitCount += 1
            } else {
                return // cancelled
            }
        }

        do {
            try ModpackUtils.archive(archive, extractDirectory: overrides,
                                     toPath: destPath)
        } catch {
            downloader.finishDownloadWithErrorString(String(
                format: localize("content.modpack.error_overrides", nil),
                (error as NSError).localizedDescription))
            return
        }

        // Delete package cache
        try? FileManager.default.removeItem(atPath: packagePath)

        // Download dependency client json (if available)
        if let json = depInfo["json"] as? String {
            let gameDir = getenv("GAME_DIR").map { String(cString: $0) } ?? "(null)"
            let depID = depInfo["id"] as? String ?? ""
            let jsonPath = String(format: "%@/versions/%@/%@.json",
                                  gameDir, depID, depID)
            let task = downloader.createDownloadTask(
                json, size: 0, sha: nil, altName: nil, toPath: jsonPath)
            task?.resume()
        }
        // Forge/NeoForge: the loader installer jar was queued with the
        // pack files above and runs headless after every download
        // finishes.

        // Create profile under the name decided above.
        let profile = NSMutableDictionary()
        profile["gameDir"] = String(
            format: "./custom_gamedir/%@",
            (destPath as NSString).lastPathComponent)
        profile["name"] = profileName
        profile["lastVersionId"] = depInfo["id"]
        // The online flow drops the pack icon in tmp; a local pack has
        // none, so only attach an icon when that file really exists.
        let iconData = try? Data(contentsOf: URL(fileURLWithPath:
            (NSTemporaryDirectory() as NSString).appendingPathComponent("icon.png")))
        if let iconData = iconData, !iconData.isEmpty {
            profile["icon"] = String(
                format: "data:image/png;base64,%@",
                iconData.base64EncodedString(options: []))
        }
        profiles.profiles.setObject(profile, forKey: profileName as NSString)
        profiles.selectedProfileName = profileName
        NSLog("[ModpackDL] Installed %@ as profile %@ (%@)",
              packName, profileName, depInfo["id"] as? String ?? "")
    }
}
