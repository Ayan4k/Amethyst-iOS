import Foundation

// Swift port of ModrinthAPI.m. Same class name, selectors, endpoints,
// keys, strings and .mrpack install flow. PLProfiles,
// MinecraftResourceDownloadTask and UnzipKit stay Objective-C via the
// bridging header; localize() is the existing C helper.

// JSON null arrives as NSNull, which answers no numeric selector at all.
private func mrUnsigned(_ value: Any?) -> UInt64 {
    if let number = value as? NSNumber { return number.uint64Value }
    if let string = value as? NSString {
        return string.longLongValue > 0 ? UInt64(string.longLongValue) : 0
    }
    return 0
}

@objc(ModrinthAPI)
class ModrinthAPI: ModpackAPI {

    override init() {
        super.init(url: "https://api.modrinth.com/v2")
    }

    @objc func modCategories() -> [String]? {
        guard let records = categories(forContentType: "mod") else { return nil }
        // Original: [records valueForKey:@"id"]
        return records.map { $0["id"] as? String ?? "" }
    }

    override func categories(forContentType type: String) -> [NSDictionary]? {
        guard let response = getEndpoint("tag/category", params: nil) else {
            return nil
        }
        guard let responseArray = response as? NSArray else {
            lastError = NSError(domain: "Modrinth", code: 4, userInfo: [
                NSLocalizedDescriptionKey: localize(
                    "content.modrinth.invalid_categories", nil) as Any,
            ])
            return nil
        }
        var records = [NSDictionary]()
        for name in ModrinthSearchFilters.categories(
            fromTags: responseArray as [Any], contentType: type) {
            records.append(["id": name, "slug": name] as NSDictionary)
        }
        return records
    }

    override func searchMod(withFilters searchFilters: [AnyHashable: Any],
                            previousPageResult modrinthSearchResult: NSMutableArray?)
        -> NSMutableArray? {
        let limit = 50

        let params = ModrinthSearchFilters.searchParameters(
            searchFilters, offset: UInt(modrinthSearchResult?.count ?? 0),
            limit: UInt(limit))
        guard let response = getEndpoint("search", params: params) else {
            return nil
        }

        guard let responseDict = response as? NSDictionary,
              let hits = responseDict["hits"] as? NSArray else {
            lastError = NSError(domain: "Modrinth", code: 1, userInfo: [
                NSLocalizedDescriptionKey: localize(
                    "content.modrinth.invalid_search", nil) as Any,
            ])
            return nil
        }
        let result = modrinthSearchResult != nil
            ? (modrinthSearchResult!.mutableCopy() as! NSMutableArray)
            : NSMutableArray()
        for hitObject in hits {
            guard let hit = hitObject as? NSDictionary,
                  let projectID = hit["project_id"] as? String else { continue }
            let isModpack = (hit["project_type"] as? String) == "modpack"
            let contentType = ModrinthSearchFilters.contentType(
                forFilters: searchFilters)
            result.add([
                "apiSource": 1, // Constant MODRINTH
                "isModpack": isModpack,
                "id": projectID,
                "provider": "modrinth",
                "contentType": contentType,
                "websiteUrl": String(format: "https://modrinth.com/%@/%@",
                                     contentType, projectID),
                "title": hit["title"] as? String ?? "",
                "description": hit["description"] as? String ?? "",
                "imageUrl": hit["icon_url"] as? String ?? "",
                "author": hit["author"] as? String ?? "",
            ] as NSMutableDictionary)
        }
        reachedLastPage = UInt64(result.count) >= mrUnsigned(responseDict["total_hits"])
        return result
    }

    override func versions(forProject projectID: String,
                           filters: [AnyHashable: Any]) -> [NSDictionary]? {
        guard let response = getEndpoint(
            String(format: "project/%@/version", projectID),
            params: ModrinthSearchFilters.versionParameters(filters)) else {
            return nil
        }
        guard let responseArray = response as? NSArray else {
            lastError = NSError(domain: "Modrinth", code: 2, userInfo: [
                NSLocalizedDescriptionKey: localize(
                    "content.modrinth.invalid_versions", nil) as Any,
            ])
            return nil
        }
        // Search facets describe projects; only version tags prove this
        // particular version matches both filters.
        return ModrinthSearchFilters.versions(
            responseArray as [Any], matchingFilters: filters)
    }

    @objc(versionsForFileHashes:)
    func versions(forFileHashes hashes: [String]) -> [String: NSDictionary]? {
        if hashes.isEmpty { return [:] }
        guard let response = postEndpoint(
            "version_files",
            params: ["hashes": hashes, "algorithm": "sha1"]) else {
            return nil
        }
        guard let responseDict = response as? NSDictionary else {
            lastError = NSError(domain: "Modrinth", code: 3, userInfo: [
                NSLocalizedDescriptionKey: localize(
                    "content.modrinth.invalid_files", nil) as Any,
            ])
            return nil
        }
        var result = [String: NSDictionary]()
        for (key, value) in responseDict {
            if let key = key as? String, let value = value as? NSDictionary {
                result[key] = value
            }
        }
        return result
    }

    override func project(forID projectID: String) -> NSDictionary? {
        let item = getEndpoint("project/" + projectID, params: nil)
        guard let item = item as? NSDictionary,
              let id = item["id"] as? String else { return nil }
        return [
            "id": id,
            "provider": "modrinth",
            "contentType": "mod",
            "title": item["title"] ?? projectID,
            "description": item["description"] ?? "",
            "imageUrl": item["icon_url"] as? String ?? "",
            "author": "",
            "websiteUrl": "https://modrinth.com/mod/" + projectID,
        ] as NSDictionary
    }

    override func version(forID versionID: String,
                          projectID: String) -> NSDictionary? {
        let item = getEndpoint("version/" + versionID, params: nil)
        guard let item = item as? NSDictionary,
              item["id"] is String else { return nil }
        return item
    }

    override func loadDetails(ofMod item: NSMutableDictionary) {
        guard let response = getEndpoint(
            String(format: "project/%@/version",
                   item["id"] as? String ?? ""), params: nil) as? NSArray else {
            return
        }
        // Original: [response valueForKey:@"name"]
        var names = [Any]()
        let mcNames = NSMutableArray()
        let urls = NSMutableArray()
        let hashes = NSMutableArray()
        let sizes = NSMutableArray()
        response.enumerateObjects { object, _, _ in
            let version = object as? NSDictionary
            let file = (version?["files"] as? NSArray)?.firstObject as? NSDictionary
            names.append(version?["name"] ?? NSNull())
            mcNames.add((version?["game_versions"] as? NSArray)?.firstObject ?? NSNull())
            sizes.add(file?["size"] ?? NSNull())
            urls.add(file?["url"] ?? NSNull())
            let hashesMap = file?["hashes"] as? NSDictionary
            hashes.add(hashesMap?["sha1"] ?? NSNull())
        }
        item["versionNames"] = names
        item["mcVersionNames"] = mcNames
        item["versionSizes"] = sizes
        item["versionUrls"] = urls
        item["versionHashes"] = hashes
        item["versionDetailsLoaded"] = true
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

        var error: NSError?
        var indexData: Data?
        do {
            indexData = try archive.extractData(fromFile: "modrinth.index.json")
        } catch let extractError {
            error = extractError as NSError
        }
        var indexDict: NSDictionary?
        if let indexData = indexData {
            do {
                indexDict = try JSONSerialization.jsonObject(
                    with: indexData, options: []) as? NSDictionary
            } catch let parseError {
                error = parseError as NSError
            }
        }
        guard let indexDict = indexDict else {
            downloader.finishDownloadWithErrorString(String(
                format: localize("content.modpack.error_index", nil),
                error?.localizedDescription
                    ?? "modrinth.index.json is missing or not a JSON object"))
            return
        }
        // A local .mrpack is untrusted input: validate the shape the
        // rest of this method relies on before downloading or writing
        // anything.
        let packName = indexDict["name"] as? String
        let indexFiles = indexDict["files"] as? NSArray
        let dependencies = indexDict["dependencies"] as? NSDictionary
        guard let packName = packName, !packName.isEmpty,
              let indexFiles = indexFiles,
              let dependencies = dependencies,
              dependencies["minecraft"] is String else {
            downloader.finishDownloadWithErrorString(
                "This file is not a valid Modrinth modpack: modrinth.index.json is missing its name, files or Minecraft version.")
            return
        }
        let depInfo = ModpackUtils.info(forDependencies: dependencies)
        if depInfo["id"] == nil {
            let loaders = NSMutableArray(array: dependencies.allKeys)
            loaders.remove("minecraft")
            downloader.finishDownloadWithErrorString(String(
                format: "This modpack needs a loader Amethyst does not install from modpacks yet: %@",
                loaders.count > 0
                    ? loaders.componentsJoined(by: ", ") : "unknown"))
            return
        }

        let profiles = PLProfiles.current!
        // Profile name decided up front: the loader install queued below
        // needs it, and it must be queued before any file download can
        // finish the progress (a fully cached pack finishes instantly).
        // Never overwrite an existing profile that shares the pack's
        // name; number the new one instead.
        var profileName = packName
        var suffix = 2
        while profiles.profiles.object(forKey: profileName) != nil {
            profileName = String(format: "%@ %lu", packName, suffix)
            suffix += 1
        }

        downloader.progress.totalUnitCount = Int64(indexFiles.count)
        ModpackUtils.queueLoaderInstallIfNeeded(
            forDepInfo: depInfo, downloader: downloader,
            profileName: profileName)
        for indexFileObject in indexFiles {
            guard let indexFile = indexFileObject as? NSDictionary else { continue }
            // Server-only files never belong in a client profile.
            let clientEnv = (indexFile["env"] as? NSDictionary)?["client"] as? String
            if clientEnv == "unsupported" {
                downloader.progress.completedUnitCount += 1
                continue
            }
            let relativePath = indexFile["path"] as? String
            let path = ModpackUtils.safePath(
                forRelativePath: relativePath, withinDirectory: destPath)
            let downloads = indexFile["downloads"] as? NSArray
            let url = downloads?.firstObject as? String
            guard let path = path, let url = url, !url.isEmpty else {
                downloader.finishDownloadWithErrorString(String(
                    format: "This modpack has an invalid file entry: %@",
                    relativePath ?? "(no path)"))
                return
            }
            let sha = (indexFile["hashes"] as? NSDictionary)?["sha1"] as? String
            let size = mrUnsigned(indexFile["fileSize"])
            let task = downloader.createDownloadTask(
                url, size: UInt(size), sha: sha, altName: nil, toPath: path)
            if let task = task {
                downloader.fileList.add(indexFile["path"] as Any)
                task.resume()
            } else if !downloader.progress.isCancelled {
                downloader.progress.completedUnitCount += 1
            } else {
                return // cancelled
            }
        }

        do {
            try ModpackUtils.archive(archive, extractDirectory: "overrides",
                                     toPath: destPath)
        } catch {
            downloader.finishDownloadWithErrorString(String(
                format: localize("content.modpack.error_overrides", nil),
                (error as NSError).localizedDescription))
            return
        }

        do {
            try ModpackUtils.archive(archive,
                                     extractDirectory: "client-overrides",
                                     toPath: destPath)
        } catch {
            downloader.finishDownloadWithErrorString(String(
                format: localize("content.modpack.error_client_overrides", nil),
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
        // The online flow drops the pack icon in tmp; a local .mrpack
        // has none, so only attach an icon when that file really exists.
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
