//
//  MinecraftResourceDownloadTask.swift
//  Amethyst-iOS
//
//  Swift conversion of MinecraftResourceDownloadTask.h/.m. Same
//  behaviour, strings and constants; the Objective-C class name and
//  selectors are preserved via @objc so the modpack APIs keep working
//  against the generated Swift header. SHA1 uses CryptoKit instead of
//  CommonCrypto (same digest).
//
//  Bridging header is assumed to expose AFURLSessionManager.h,
//  authenticator/BaseAuthenticator.h, installer/modpack/ModpackAPI.h
//  (which imports UnzipKit.h for UZKArchive), CurseForgeAPI.h,
//  ModrinthAPI.h, ios_uikit_bridge.h (showDialog) and utils.h
//  (localize, parseJSONFromFile).
//

import CryptoKit
import Foundation

@objc(MinecraftResourceDownloadTask)
final class MinecraftResourceDownloadTask: NSObject {

    @objc var progress: Progress!
    @objc var textProgress: Progress!
    @objc var fileList: NSMutableArray = NSMutableArray()
    @objc var progressList: NSMutableArray = NSMutableArray()
    @objc var metadata: NSMutableDictionary?
    @objc var handleError: (() -> Void)?
    @objc var handleCancel: (() -> Void)?
    // The message finishDownloadWithErrorString: last reported, so the
    // download queue can show/log it instead of a nil failure reason.
    @objc private(set) var lastErrorMessage: String?
    // Set by ModpackUtils when a modpack needs Forge/NeoForge installed:
    // @{path, vendor, minecraftVersion, loaderVersion, versionId,
    // profileName} for the downloaded installer jar. The navigation
    // controller runs it headless after the downloads finish (it needs JIT
    // and a JVM, so it cannot run inside the download task). Cleared on
    // cancel/error so a failed pack never triggers a loader install.
    @objc var pendingLoaderInstall: NSDictionary?

    private var manager: AFURLSessionManager!
    @objc private(set) var isCancelled: Bool = false
    // Destination paths that did not exist before this download. On cancel
    // they are removed again; pre-existing files are never touched.
    private var cleanupPaths: NSMutableSet = NSMutableSet()

    override init() {
        super.init()
        // TODO: implement background download
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 86400
        //backgroundSessionConfigurationWithIdentifier:@"net.kdt.pojavlauncher.downloadtask"];
        manager = AFURLSessionManager(sessionConfiguration: configuration)
        fileList = NSMutableArray()
        progressList = NSMutableArray()
        cleanupPaths = NSMutableSet()
    }

    private var gameDir: String {
        return getenv("GAME_DIR").map { String(cString: $0) } ?? "(null)"
    }

    // Add file to the queue
    @objc func createDownloadTask(_ url: String, size: UInt, sha: String?,
                                  altName: String?, toPath path: String,
                                  success: (() -> Void)?)
        -> URLSessionDownloadTask? {
        if isCancelled {
            return nil
        }
        let fileExists = FileManager.default.fileExists(atPath: path)
        // logSuccess?
        if fileExists && checkSHA(sha, forFile: path, altName: altName) {
            success?()
            return nil
        } else if !checkAccessWithDialog(true) {
            return nil
        }

        let name = altName ?? (path as NSString).lastPathComponent
        let request = URLRequest(url: URL(string: url)!)
        var downloadProgress: Progress?
        var task: URLSessionDownloadTask?
        task = manager.downloadTask(
            with: request, progress: nil,
            destination: { [self] _, response in
                NSLog("[MCDL] Downloading %@", name)
                downloadProgress = manager.downloadProgress(for: task!)
                if size == 0, let task {
                    addDownloadTaskToProgress(
                        task, size: Int(response.expectedContentLength))
                    fileList.add(name)
                }
                try? FileManager.default.createDirectory(
                    atPath: (path as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true, attributes: nil)
                try? FileManager.default.removeItem(atPath: path)
                if !fileExists {
                    objc_sync_enter(cleanupPaths)
                    cleanupPaths.add(path)
                    objc_sync_exit(cleanupPaths)
                }
                return URL(fileURLWithPath: path)
            },
            completionHandler: { [self] _, _, error in
                if isCancelled || (progress?.isCancelled ?? false) {
                    // Cancelled (or errored out): if this file was newly created by
                    // this download and raced past the cancel cleanup, remove it
                    // now so no partial install is left behind.
                    objc_sync_enter(cleanupPaths)
                    let shouldClean = cleanupPaths.contains(path)
                    objc_sync_exit(cleanupPaths)
                    if isCancelled && shouldClean {
                        removeDownloadedFile(atPath: path)
                    }
                } else if let error {
                    finishDownloadWithError(error as NSError, file: name)
                } else if !checkSHA(sha, forFile: path, altName: altName) {
                    finishDownloadWithErrorString(String(
                        format: "Failed to verify file %@: SHA1 mismatch",
                        (path as NSString).lastPathComponent))
                } else {
                    if let downloadProgress {
                        downloadProgress.totalUnitCount =
                            downloadProgress.completedUnitCount
                    }
                    success?()
                }
            })

        if size != 0, let task {
            addDownloadTaskToProgress(task, size: Int(size))
            fileList.add(name)
        }

        return task
    }

    @objc func createDownloadTask(_ url: String, size: UInt, sha: String?,
                                  altName: String?, toPath path: String)
        -> URLSessionDownloadTask? {
        return createDownloadTask(url, size: size, sha: sha,
                                  altName: altName, toPath: path,
                                  success: nil)
    }

    @objc func addDownloadTaskToProgress(_ task: URLSessionDownloadTask,
                                         size: Int) {
        let childProgress = manager.downloadProgress(for: task)
        let fileSize: Int64 = size > 0 ? Int64(size) : 1
        childProgress.kind = .file
        if size > 0 {
            childProgress.totalUnitCount = fileSize
        }
        progressList.add(childProgress)
        progress.addChild(childProgress, withPendingUnitCount: fileSize)
        progress.totalUnitCount += fileSize
        textProgress.totalUnitCount = progress.totalUnitCount
    }

    @objc func downloadVersionMetadata(_ version: NSDictionary,
                                       success: @escaping () -> Void) {
        // Download base json
        var versionStr = version.object(forKey: "id") as? String
        if versionStr == "latest-release" {
            versionStr = getPrefObject("internal.latest_version.release")
                as? String
        } else if versionStr == "latest-snapshot" {
            versionStr = getPrefObject("internal.latest_version.snapshot")
                as? String
        }

        if versionStr == nil
            || versionStr!.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty {
            // No version id (empty profile version, or latest-* with no
            // resolved latest yet): building versions//.json from it only
            // produced a raw file-not-found dialog. Fail clearly instead.
            finishDownloadWithErrorString("No Minecraft version is selected for this profile. Edit the profile and choose a version, then try again.")
            return
        }

        var path = "\(gameDir)/versions/\(versionStr!)/\(versionStr!).json"
        // Find it again to resolve latest-*
        var resolvedVersion = MinecraftResourceUtils.findVersion(
            versionStr, in: remoteVersionList) as? NSDictionary

        let completionBlock: () -> Void = { [self] in
            metadata = parseJSONFromFile(path)
            if let error = metadata?.object(forKey: "NSErrorObject")
                as? NSError {
                finishDownloadWithErrorString(error.localizedDescription)
                return
            }
            if let inheritsFrom = metadata?.object(forKey: "inheritsFrom")
                as? String {
                let inheritsFromDict = parseJSONFromFile(
                    "\(gameDir)/versions/\(inheritsFrom)/\(inheritsFrom).json")
                if let inheritsFromDict {
                    MinecraftResourceUtils.processVersion(
                        metadata!, inheritsFrom: inheritsFromDict)
                    metadata = inheritsFromDict
                }
            }
            MinecraftResourceUtils.tweakVersionJson(metadata!)
            success()
        }

        if resolvedVersion == nil {
            // This is likely local version, check if json exists and has inheritsFrom
            let json = parseJSONFromFile(path)
            if let error = json?.object(forKey: "NSErrorObject") as? NSError {
                finishDownloadWithErrorString(error.localizedDescription)
                return
            } else if let inheritsFrom = json?.object(forKey: "inheritsFrom")
                as? String {
                resolvedVersion = MinecraftResourceUtils.findVersion(
                    inheritsFrom, in: remoteVersionList) as? NSDictionary
                path = "\(gameDir)/versions/\(inheritsFrom)/\(inheritsFrom).json"
            } else {
                completionBlock()
                return
            }
        }

        versionStr = resolvedVersion?.object(forKey: "id") as? String
        let url = resolvedVersion?.object(forKey: "url") as? String
        let sha = ((url as NSString?)?.deletingLastPathComponent
            as NSString?)?.lastPathComponent
        let size = (resolvedVersion?.object(forKey: "size") as? NSNumber)?
            .uintValue ?? 0

        let task = createDownloadTask(url!, size: size, sha: sha,
                                      altName: nil, toPath: path,
                                      success: completionBlock)
        task?.resume()
    }

    // MARK: - Minecraft installation

    @objc func downloadAssetMetadataWithSuccess(
        _ success: @escaping () -> Void) {
        guard let assetIndex = metadata?.object(forKey: "assetIndex")
            as? NSDictionary else {
            success()
            return
        }
        let name = "assets/indexes/\(assetIndex.object(forKey: "id") as? String ?? "(null)").json"
        let path = (gameDir as NSString).appendingPathComponent(name)
        let url = assetIndex.object(forKey: "url") as? String
        let sha = ((url as NSString?)?.deletingLastPathComponent
            as NSString?)?.lastPathComponent
        let size = (assetIndex.object(forKey: "size") as? NSNumber)?
            .uintValue ?? 0
        let task = createDownloadTask(url!, size: size, sha: sha,
                                      altName: name, toPath: path,
                                      success: { [self] in
            // metadata[@"assetIndexObj"] = parseJSONFromFile(path)
            // (nil removed the key in the original)
            if let parsed = parseJSONFromFile(path) {
                metadata?.setObject(parsed, forKey: "assetIndexObj" as NSString)
            } else {
                metadata?.removeObject(forKey: "assetIndexObj")
            }
            success()
        })
        task?.resume()
    }

    @objc func downloadClientLibraries() -> [URLSessionDownloadTask]? {
        var tasks: [URLSessionDownloadTask] = []
        let libraries = (metadata?.object(forKey: "libraries") as? NSArray)
            ?? []
        for case let library as NSDictionary in libraries {
            let name = library.object(forKey: "name") as? String

            var artifact = (library.object(forKey: "downloads")
                as? NSDictionary)?.object(forKey: "artifact")
                as? NSMutableDictionary
            if artifact == nil && (name?.contains(":") ?? false) {
                NSLog("[MCDL] Unknown artifact object for %@, attempting to generate one",
                      name ?? "(null)")
                artifact = NSMutableDictionary()
                let libraryURL = library.object(forKey: "url") as? String
                let prefix = libraryURL == nil
                    ? "https://libraries.minecraft.net/"
                    : libraryURL!.replacingOccurrences(
                        of: "http://", with: "https://")
                let libParts = name!.components(separatedBy: ":")
                let artifactPath = "\(libParts[0].replacingOccurrences(of: ".", with: "/"))/\(libParts[1])/\(libParts[2])/\(libParts[1])-\(libParts[2]).jar"
                artifact?.setObject(artifactPath, forKey: "path" as NSString)
                artifact?.setObject("\(prefix)\(artifactPath)",
                                    forKey: "url" as NSString)
                // artifact[@"sha1"] = library[@"checksums"][0]
                // (nil removed the key in the original)
                if let checksum = (library.object(forKey: "checksums")
                    as? NSArray)?.firstObject {
                    artifact?.setObject(checksum, forKey: "sha1" as NSString)
                }
            }

            let path = "\(gameDir)/libraries/\(artifact?.object(forKey: "path") as? String ?? "(null)")"
            let sha = artifact?.object(forKey: "sha1") as? String
            let size = (artifact?.object(forKey: "size") as? NSNumber)?
                .uintValue ?? 0
            let url = artifact?.object(forKey: "url") as? String
            if (library.object(forKey: "skip") as? NSNumber)?.boolValue
                ?? false {
                NSLog("[MDCL] Skipped library %@", name ?? "(null)")
                continue
            }

            let task = createDownloadTask(url!, size: size, sha: sha,
                                          altName: name, toPath: path)
            if let task {
                tasks.append(task)
            } else if isCancelled || (progress?.isCancelled ?? false) {
                return nil
            }
        }
        return tasks
    }

    @objc func downloadClientAssets() -> [URLSessionDownloadTask]? {
        var tasks: [URLSessionDownloadTask] = []
        guard let assets = metadata?.object(forKey: "assetIndexObj")
            as? NSDictionary else {
            return []
        }
        let objects = (assets.object(forKey: "objects") as? NSDictionary)
            ?? NSDictionary()
        for case let name as String in objects.allKeys {
            let object = objects.object(forKey: name) as? NSDictionary
            let hash = object?.object(forKey: "hash") as? String
            let pathname = "\(String(hash!.prefix(2)))/\(hash!)"
            let size = (object?.object(forKey: "size") as? NSNumber)?
                .uintValue ?? 0

            let path: String
            if (assets.object(forKey: "map_to_resources") as? NSNumber)?
                .boolValue ?? false {
                path = "\(gameDir)/resources/\(name)"
            } else {
                path = "\(gameDir)/assets/objects/\(pathname)"
            }

            /* Special case for 1.19+
             * Since 1.19-pre1, setting the window icon on macOS invokes ObjC.
             * However, if an IOException occurs, it won't try to set.
             * We skip downloading the icon file to workaround this. */
            if name.hasSuffix("/minecraft.icns") {
                try? FileManager.default.removeItem(atPath: path)
                continue
            }

            let url = "https://resources.download.minecraft.net/\(pathname)"
            let task = createDownloadTask(url, size: size, sha: hash,
                                          altName: name, toPath: path)
            if let task {
                tasks.append(task)
            } else if isCancelled || (progress?.isCancelled ?? false) {
                return nil
            }
        }
        return tasks
    }

    @objc func downloadVersion(_ version: NSDictionary) {
        if isCancelled { return }
        prepareForDownload()
        downloadVersionMetadata(version, success: { [self] in
            if isCancelled { return }
            downloadAssetMetadataWithSuccess({ [self] in
                if isCancelled { return }
                let libTasks = downloadClientLibraries()
                let assetTasks = downloadClientAssets()
                // Drop the 1 byte we set initially
                progress.totalUnitCount -= 1
                textProgress.totalUnitCount -= 1
                if progress.totalUnitCount == 0 {
                    // We have nothing to download, invoke completion observer
                    progress.totalUnitCount = 1
                    progress.completedUnitCount = 1
                    textProgress.totalUnitCount = 1
                    textProgress.completedUnitCount = 1
                    return
                }
                libTasks?.forEach { $0.resume() }
                assetTasks?.forEach { $0.resume() }
                metadata?.removeObject(forKey: "assetIndexObj")
            })
        })
    }

    // MARK: - Modpack installation

    @objc func downloadModpack(fromAPI api: ModpackAPI?,
                               detail modDetail: NSDictionary?,
                               at selectedVersion: UInt) {
        if isCancelled { return }
        prepareForDownload()

        let url = (modDetail?.object(forKey: "versionUrls") as? NSArray)?
            .object(at: Int(selectedVersion)) as? String
        let size = ((modDetail?.object(forKey: "versionSizes") as? NSArray)?
            .object(at: Int(selectedVersion)) as? NSNumber)?.uintValue ?? 0
        var sha = (modDetail?.object(forKey: "versionHashes") as? NSArray)?
            .object(at: Int(selectedVersion)) as? String
        if sha == nil { sha = nil }
        var name = ((modDetail?.object(forKey: "title") as? String)?
            .lowercased() ?? "")
            .trimmingCharacters(in: .whitespaces)
        name = name.replacingOccurrences(of: " ", with: "_")
        let packagePath = NSTemporaryDirectory() + "/\(name).zip"
        if sha?.isEmpty ?? true {
            // Without a hash, an old package with the same name in tmp would
            // count as already downloaded and the wrong pack would install.
            try? FileManager.default.removeItem(atPath: packagePath)
        }

        let task = createDownloadTask(url!, size: size, sha: sha,
                                      altName: nil, toPath: packagePath,
                                      success: { [self] in
            if isCancelled { return }
            let path = "\(gameDir)/custom_gamedir/\(name)"
            api?.downloader(self, submitDownloadTasksFromPackage: packagePath,
                            toPath: path)
        })
        task?.resume()
    }

    // Install a local modpack file the user picked: a Modrinth .mrpack or a
    // CurseForge .zip, told apart by the manifest inside, not the extension.
    // The package itself is already on device; its files still download
    // through this task, so progress, SHA checks and cancel behave like the
    // online flow.
    @objc func installLocalModpack(atPath packagePath: String) {
        if isCancelled { return }
        prepareForDownload()

        // Tell the pack apart by what is inside it, not by its extension:
        // a CurseForge pack renamed .mrpack (or the other way round) still
        // installs, and anything else gets a clear answer instead of a
        // confusing failure deep inside one of the installers.
        let archive: UZKArchive
        do {
            archive = try UZKArchive(path: packagePath)
        } catch {
            finishDownloadWithErrorString(String(
                format: "Could not open this file as a modpack: %@",
                (error as NSError).localizedDescription))
            return
        }
        var api: ModpackAPI?
        let indexData = try? archive.extractData(
            fromFile: "modrinth.index.json")
        if indexData != nil {
            api = ModrinthAPI()
        } else {
            let manifestData = try? archive.extractData(
                fromFile: "manifest.json")
            let manifest = manifestData.flatMap {
                try? JSONSerialization.jsonObject(with: $0, options: [])
            } as? NSDictionary
            if (manifest?.object(forKey: "manifestType") as? String)
                == "minecraftModpack" {
                api = CurseForgeAPI()
            } else if manifest != nil
                && (manifest?.object(forKey: "format_version") != nil
                    || manifest?.object(forKey: "modules") != nil) {
                finishDownloadWithErrorString(
                    "This is a Bedrock pack (.mcpack). Amethyst runs Minecraft Java Edition, so Bedrock packs cannot be installed. Import a Modrinth .mrpack or a CurseForge modpack .zip instead.")
                return
            }
        }
        guard let api else {
            finishDownloadWithErrorString(
                "This file is not a supported modpack. Import a Modrinth .mrpack or a CurseForge modpack .zip.")
            return
        }
        if isCancelled { return }

        // Folder name from the file name, numbered when it is taken so an
        // import never merges into another pack's game directory.
        var base = ((packagePath as NSString).lastPathComponent as NSString)
            .deletingPathExtension.lowercased()
        base = base.replacingOccurrences(of: " ", with: "_")
        if base.isEmpty { base = "modpack" }
        let customDir = "\(gameDir)/custom_gamedir"
        var name = base
        var suffix: UInt = 2
        while FileManager.default.fileExists(
            atPath: (customDir as NSString).appendingPathComponent(name)) {
            name = "\(base)-\(suffix)"
            suffix += 1
        }
        let path = (customDir as NSString).appendingPathComponent(name)
        // The installer deletes the package it was given; hand it a copy so
        // the picked file survives for a retry from the Downloads list.
        var extension_ = (packagePath as NSString).pathExtension.lowercased()
        if !["mrpack", "zip"].contains(extension_) { extension_ = "zip" }
        let copyPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent(
                "\(name)-\(UUID().uuidString).\(extension_)")
        do {
            try FileManager.default.copyItem(atPath: packagePath,
                                             toPath: copyPath)
        } catch {
            finishDownloadWithErrorString(String(
                format: "Could not read the modpack file: %@",
                (error as NSError).localizedDescription))
            return
        }
        api.downloader(self, submitDownloadTasksFromPackage: copyPath,
                       toPath: path)
    }

    // MARK: - Utilities

    @objc func prepareForDownload() {
        // Create a fake progress which is used to update completedUnitCount properly
        // (completedUnitCount does not update unless subprogress completes)
        textProgress = Progress()
        textProgress.kind = .file
        textProgress.fileOperationKind = .downloading
        textProgress.totalUnitCount = -1

        pendingLoaderInstall = nil
        progress = Progress()
        // Push 1 byte so it won't accidentally finish after downloading assets index
        progress.totalUnitCount = 1
        fileList.removeAllObjects()
        progressList.removeAllObjects()
        objc_sync_enter(cleanupPaths)
        cleanupPaths.removeAllObjects()
        objc_sync_exit(cleanupPaths)
    }

    // Remove a file this download newly created, plus any parent directories
    // it leaves empty inside the game dir (an empty versions/<id> folder would
    // otherwise make a cancelled version look installed).
    @objc func removeDownloadedFile(atPath path: String) {
        try? FileManager.default.removeItem(atPath: path)
        let gameDir = getenv("GAME_DIR").map { String(cString: $0) } ?? ""
        var parent = (path as NSString).deletingLastPathComponent
        while !gameDir.isEmpty && parent.hasPrefix(gameDir)
            && parent != gameDir {
            let contents = try? FileManager.default
                .contentsOfDirectory(atPath: parent)
            if (contents?.count ?? 0) > 0 {
                break
            }
            try? FileManager.default.removeItem(atPath: parent)
            parent = (parent as NSString).deletingLastPathComponent
        }
    }

    // Stop all downloads, remove files this download newly created (so a
    // wrong-version pick leaves no half-installed version behind), and invoke
    // handleCancel. Files that already existed before the download are kept.
    @objc func cancelDownload() {
        if isCancelled || (progress?.isFinished ?? false) {
            return
        }
        isCancelled = true
        pendingLoaderInstall = nil
        NSLog("[MCDL] Download cancelled by user")
        progress?.cancel()
        manager.invalidateSessionCancelingTasks(true, resetSession: true)
        // Remove everything this download newly created. Files still in flight
        // never reach their destination (NSURLSession discards the partial
        // temp file), and any completion that races past this point removes
        // its own file in the completion handler above.
        objc_sync_enter(cleanupPaths)
        let paths = cleanupPaths.allObjects
        objc_sync_exit(cleanupPaths)
        for case let path as String in paths {
            removeDownloadedFile(atPath: path)
        }
        handleCancel?()
    }

    @objc func finishDownloadWithErrorString(_ error: String?) {
        if isCancelled {
            // User cancelled: no error dialog, handleCancel already reset the UI
            return
        }
        lastErrorMessage = error
        pendingLoaderInstall = nil
        progress?.cancel()
        manager.invalidateSessionCancelingTasks(true, resetSession: true)
        showDialog(localize("Error", nil), error)
        // The original called handleError() unconditionally (crashing if
        // unset); every caller sets it, so keep the force call.
        handleError!()
    }

    @objc func finishDownloadWithError(_ error: NSError, file: String) {
        let errorStr = String(
            format: localize("launcher.mcl.error_download", nil),
            file, error.localizedDescription)
        NSLog("[MCDL] Error: %@ %@", errorStr, Thread.callStackSymbols)
        finishDownloadWithErrorString(errorStr)
    }

    // Check if the account has permission to download
    @objc func checkAccessWithDialog(_ show: Bool) -> Bool {
        // for now
        let authData = BaseAuthenticator.current?.authData
        let accessible = ((authData?.object(forKey: "username") as? String)?
            .hasPrefix("Demo.") ?? false)
            || authData?.object(forKey: "xboxGamertag") != nil
        if !accessible {
            progress?.cancel()
            if show {
                finishDownloadWithErrorString("Minecraft can't be legally installed when logged in with a local account. Please switch to an online account to continue.")
            }
        }
        return accessible
    }

    // Check SHA of the file
    @objc func checkSHAIgnorePref(_ sha: String?, forFile path: String,
                                  altName: String?,
                                  logSuccess: Bool) -> Bool {
        if sha?.isEmpty ?? true {
            // When sha = skip, only check for file existence
            let existence = FileManager.default.fileExists(atPath: path)
            if existence {
                NSLog("[MCDL] Warning: couldn't find SHA for %@, have to assume it's good.",
                      path)
            }
            return existence
        }

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path))
        else {
            NSLog("[MCDL] SHA1 checker: file doesn't exist: %@",
                  altName ?? (path as NSString).lastPathComponent)
            return false
        }

        let localSHA = Insecure.SHA1.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()

        let check = sha == localSHA
        if !check || (getPrefBool("general.debug_logging") && logSuccess) {
            NSLog("[MCDL] SHA1 %@ for %@%@",
                  check ? "passed" : "failed",
                  altName ?? (path as NSString).lastPathComponent,
                  check ? "" : String(format: " (expected: %@, got: %@)",
                                      sha!, localSHA))
        }
        return check
    }

    @objc func checkSHA(_ sha: String?, forFile path: String,
                        altName: String?, logSuccess: Bool) -> Bool {
        if getPrefBool("general.check_sha") {
            return checkSHAIgnorePref(sha, forFile: path, altName: altName,
                                      logSuccess: logSuccess)
        } else {
            return FileManager.default.fileExists(atPath: path)
        }
    }

    @objc func checkSHA(_ sha: String?, forFile path: String,
                        altName: String?) -> Bool {
        return checkSHA(sha, forFile: path, altName: altName,
                        logSuccess: altName == nil)
    }
}
