import Foundation

// Swift port of ModpackUtils.m. Same class name, selectors, keys,
// strings and path-safety rules. UZKArchive/UZKFileInfo (UnzipKit) and
// MinecraftResourceDownloadTask stay Objective-C via the bridging header.

// A pack is untrusted input and its loader version ends up in a download
// URL and in file paths, so only plain version characters may pass.
private func modpackVersionStringIsSafe(_ value: Any?) -> Bool {
    guard let value = value as? String, !value.isEmpty else { return false }
    let allowed = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._+-")
    return value.rangeOfCharacter(from: allowed.inverted) == nil
        && !value.contains("..")
}

@objc(ModpackUtils)
class ModpackUtils: NSObject {

    // Joins a pack-supplied relative path onto a destination directory,
    // or returns nil when it would escape it (absolute paths, ".."
    // components). A .mrpack is untrusted input, so every files[] path
    // and every override entry goes through here before anything is
    // written.
    @objc(safePathForRelativePath:withinDirectory:)
    class func safePath(forRelativePath relativePath: String?,
                        withinDirectory directory: String) -> String? {
        guard let relativePath = relativePath, !relativePath.isEmpty,
              !relativePath.hasPrefix("/"), !relativePath.hasPrefix("~") else {
            return nil
        }
        for component in (relativePath as NSString).pathComponents {
            if component == ".." { return nil }
        }
        let base = (directory as NSString).standardizingPath
        let joined = ((base as NSString).appendingPathComponent(relativePath) as NSString)
            .standardizingPath
        if joined != base && !joined.hasPrefix(base + "/") {
            return nil
        }
        return joined
    }

    @objc(archive:extractDirectory:toPath:error:)
    class func archive(_ archive: UZKArchive, extractDirectory dir: String,
                       toPath path: String) throws {
        let prefix = dir + "/"
        var thrownError: NSError?
        do {
            try archive.performOnFilesInArchive { fileInfo, stop in
            guard fileInfo.filename.hasPrefix(prefix) else {
                return
            }
            let fileName = String(fileInfo.filename.dropFirst(prefix.count))
            if fileName.isEmpty { return }
            guard let destItemPath = safePath(forRelativePath: fileName,
                                              withinDirectory: path) else {
                thrownError = NSError(domain: "Modpack", code: 10, userInfo: [
                    NSLocalizedDescriptionKey: String(
                        format: "Modpack entry escapes the profile folder: %@",
                        fileInfo.filename),
                ])
                stop.pointee = ObjCBool(true)
                return
            }
            let destDirPath = fileInfo.isDirectory
                ? destItemPath
                : (destItemPath as NSString).deletingLastPathComponent
            do {
                try FileManager.default.createDirectory(
                    atPath: destDirPath, withIntermediateDirectories: true,
                    attributes: nil)
            } catch {
                thrownError = error as NSError
                stop.pointee = ObjCBool(true)
                return
            }
            if fileInfo.isDirectory {
                return
            }

            let data: Data?
            do {
                data = try archive.extractData(fileInfo)
            } catch {
                thrownError = error as NSError
                data = nil
            }
            var written = false
            if let data = data {
                do {
                    try data.write(to: URL(fileURLWithPath: destItemPath),
                                   options: [.atomic])
                    written = true
                } catch {
                    thrownError = error as NSError
                }
            }
            stop.pointee = ObjCBool(data == nil || !written)
            if !stop.pointee.boolValue {
                NSLog("[ModpackDL] Extracted %@", fileInfo.filename)
            }
            }
        } catch {
            if thrownError == nil { thrownError = error as NSError }
        }
        if let thrownError = thrownError {
            throw thrownError
        }
    }

    @objc(infoForDependencies:)
    class func info(forDependencies dependency: NSDictionary) -> NSDictionary {
        let info = NSMutableDictionary()
        guard let minecraftVersion = dependency["minecraft"] as? String,
              !minecraftVersion.isEmpty else {
            return info
        }
        if dependency["neoforge"] != nil {
            if !modpackVersionStringIsSafe(dependency["neoforge"])
                || !modpackVersionStringIsSafe(minecraftVersion) { return info }
            // Same version-id shape the NeoForge installer writes.
            info["id"] = String(format: "neoforge-%@",
                                dependency["neoforge"] as? String ?? "")
            info["vendor"] = "NeoForge"
            info["loaderVersion"] = dependency["neoforge"]
            info["minecraftVersion"] = minecraftVersion
            // Same installer endpoint the NeoForge screen downloads from.
            info["installer"] = String(
                format: "https://maven.neoforged.net/releases/net/neoforged/neoforge/%1$@/neoforge-%1$@-installer.jar",
                dependency["neoforge"] as? String ?? "")
        } else if dependency["forge"] != nil {
            if !modpackVersionStringIsSafe(dependency["forge"])
                || !modpackVersionStringIsSafe(minecraftVersion) { return info }
            info["id"] = String(format: "%@-forge-%@", minecraftVersion,
                                dependency["forge"] as? String ?? "")
            info["vendor"] = "Forge"
            info["loaderVersion"] = dependency["forge"]
            info["minecraftVersion"] = minecraftVersion
            // Same installer endpoint the Forge screen downloads from;
            // the maven version is "<minecraft>-<forge>".
            info["installer"] = String(
                format: "https://maven.minecraftforge.net/net/minecraftforge/forge/%1$@-%2$@/forge-%1$@-%2$@-installer.jar",
                minecraftVersion, dependency["forge"] as? String ?? "")
        } else if dependency["fabric-loader"] != nil {
            info["id"] = String(format: "fabric-loader-%@-%@",
                                dependency["fabric-loader"] as? String ?? "",
                                minecraftVersion)
            let endpoints = FabricUtils.endpoints()
            let fabric = endpoints["Fabric"] as? NSDictionary
            info["json"] = String(format: fabric?["json"] as? String ?? "",
                                  minecraftVersion,
                                  dependency["fabric-loader"] as? String ?? "")
        } else if dependency["quilt-loader"] != nil {
            info["id"] = String(format: "quilt-loader-%@-%@",
                                dependency["quilt-loader"] as? String ?? "",
                                minecraftVersion)
            let endpoints = FabricUtils.endpoints()
            let quilt = endpoints["Quilt"] as? NSDictionary
            info["json"] = String(format: quilt?["json"] as? String ?? "",
                                  minecraftVersion,
                                  dependency["quilt-loader"] as? String ?? "")
        } else if dependency.count == 1 {
            // Vanilla pack: no loader dependency at all.
            info["id"] = minecraftVersion
        }
        // Any other loader stays without an id; the caller reports it as
        // unsupported instead of creating a profile that cannot launch.
        return info
    }

    // Forge/NeoForge packs: when the loader version the pack needs is
    // not installed yet, download its official installer jar through the
    // same download task (progress/cancel like the pack files) and
    // record it as the task's pendingLoaderInstall. The navigation
    // controller runs it headless once every pack download has finished
    // -- the installer is a JVM program, so it cannot run inside the
    // download itself. No-op for Fabric/Quilt/Vanilla and when the
    // loader is already installed.
    @objc(queueLoaderInstallIfNeededForDepInfo:downloader:profileName:)
    class func queueLoaderInstallIfNeeded(
        forDepInfo depInfo: NSDictionary,
        downloader: MinecraftResourceDownloadTask,
        profileName: String?) {
        guard let vendor = depInfo["vendor"] as? String,
              depInfo["installer"] != nil else { return }
        let versionId = depInfo["id"] as? String ?? ""
        let gameDir = getenv("GAME_DIR").map { String(cString: $0) } ?? "(null)"
        let jsonPath = String(format: "%@/versions/%@/%@.json",
                              gameDir, versionId, versionId)
        if FileManager.default.fileExists(atPath: jsonPath) {
            NSLog("[ModpackDL] %@ %@ already installed, skipping loader install",
                  vendor, depInfo["loaderVersion"] as? String ?? "")
            return
        }
        // Unique name: a stale jar from an earlier attempt must never
        // count as this pack's installer (there is no SHA to check it
        // against).
        let jarPath = (NSTemporaryDirectory() as NSString).appendingPathComponent(
            String(format: "amethyst-%@-installer-%@.jar",
                   vendor.lowercased(), UUID().uuidString))
        NSLog("[ModpackDL] %@ %@ not installed, downloading installer %@",
              vendor, depInfo["loaderVersion"] as? String ?? "",
              depInfo["installer"] as? String ?? "")
        // Hold one progress unit until the jar lands: with size 0 the
        // task only joins progress when its response arrives, so a pack
        // whose files are all cached could otherwise report finished
        // (and the navigation controller would look for a jar that is
        // not there yet).
        downloader.progress.totalUnitCount += 1
        let task = downloader.createDownloadTask(
            depInfo["installer"] as? String ?? "", size: 0, sha: nil, altName: nil,
            toPath: jarPath, success: {
                downloader.progress.completedUnitCount += 1
            })
        if task == nil && (downloader.isCancelled || downloader.progress.isCancelled) {
            return // cancelled; nothing pending
        }
        // Record before resuming: progress can finish as soon as the
        // last pack file lands, and the navigation controller reads
        // this then.
        downloader.pendingLoaderInstall = [
            "path": jarPath,
            "vendor": vendor,
            "minecraftVersion": depInfo["minecraftVersion"] as Any,
            "loaderVersion": depInfo["loaderVersion"] as Any,
            "versionId": versionId,
            "profileName": profileName ?? "",
        ] as NSDictionary
        task?.resume()
    }
}
