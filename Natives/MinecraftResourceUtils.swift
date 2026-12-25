//
//  MinecraftResourceUtils.swift
//  Amethyst-iOS
//
//  Swift conversion of MinecraftResourceUtils.h/.m. Same behaviour,
//  strings and constants; the Objective-C class name and selectors are
//  preserved via @objc. The TYPE_* macros from the old header live on
//  as Swift constants below and as #defines in SwiftInterop.h for any
//  remaining Objective-C includer.
//
//  Bridging header is assumed to expose utils.h (parseJSONFromFile);
//  localVersionList/remoteVersionList are the globals declared in
//  LauncherNavigationController.swift.
//

import Foundation

private let TYPE_INSTALLED: Int32 = 0
private let TYPE_RELEASE: Int32 = 1
private let TYPE_SNAPSHOT: Int32 = 2
private let TYPE_OLDBETA: Int32 = 3
private let TYPE_OLDALPHA: Int32 = 4

@objc(MinecraftResourceUtils)
final class MinecraftResourceUtils: NSObject {

    // Handle inheritsFrom
    @objc class func processVersion(_ json: NSMutableDictionary,
                                    inheritsFrom: NSMutableDictionary) {
        insertSafety(inheritsFrom, from: json, arr: [
            "assetIndex", "assets", "id",
            "inheritsFrom",
            "mainClass", "minecraftArguments",
            "optifineLib", "releaseTime", "time", "type",
        ])
        // inheritsFrom[@"arguments"] = json[@"arguments"] (nil removes)
        if let arguments = json.object(forKey: "arguments") {
            inheritsFrom.setObject(arguments, forKey: "arguments" as NSString)
        } else {
            inheritsFrom.removeObject(forKey: "arguments")
        }

        let jsonLibraries = (json.object(forKey: "libraries") as? NSArray) ?? []
        let targetLibraries = inheritsFrom.object(forKey: "libraries")
            as? NSMutableArray
        for case let lib as NSMutableDictionary in jsonLibraries {
            let libFullName = lib.object(forKey: "name") as! NSString
            let libName = libFullName.substring(
                to: libFullName.range(of: ":", options: .backwards).location)
            var i = 0
            while i < (targetLibraries?.count ?? 0) {
                let libAdded = targetLibraries![i] as! NSMutableDictionary
                let libAddedFullName = libAdded.object(forKey: "name") as! NSString
                // Computed (and discarded) in the original, kept for parity.
                _ = libAddedFullName.substring(
                    to: libAddedFullName.range(of: ":", options: .backwards).location)

                if libAddedFullName.hasPrefix(libName) {
                    targetLibraries![i] = lib
                    i = -1
                    break
                }
                i += 1
            }

            if i != -1 {
                targetLibraries?.add(lib)
            }
        }

        //inheritsFrom[@"inheritsFrom"] = nil;
    }

    @objc class func insertSafety(_ targetVer: NSMutableDictionary,
                                  from fromVer: NSDictionary,
                                  arr: NSArray) {
        for case let key as String in arr {
            let value = fromVer.object(forKey: key)
            if ((value as? NSString)?.length ?? 0) > 0
                || targetVer.object(forKey: key) == nil {
                // targetVer[key] = fromVer[key] (nil removes)
                if let value {
                    targetVer.setObject(value, forKey: key as NSString)
                } else {
                    targetVer.removeObject(forKey: key)
                }
            } else {
                NSLog("[MCDL] insertSafety: how to insert %@?", key)
            }
        }
    }

    @objc class func numberOfArgsToSkip(forArg arg: Any?) -> Int {
        guard let arg = arg as? NSString else {
            // Skip non-string arg
            return 1
        }
        if arg.hasPrefix("-cp") {
            // Skip "-cp <classpath>"
            return 2
        } else if arg.hasPrefix("-Djava.library.path=") {
            return 1
        } else if arg.hasPrefix("-XX:HeapDumpPath") {
            return 1
        } else {
            return 0
        }
    }

    @objc class func tweakVersionJson(_ json: NSMutableDictionary) {
        // Exclude some libraries
        let libraries = (json.object(forKey: "libraries") as? NSMutableArray)
            ?? NSMutableArray()
        for case let library as NSMutableDictionary in libraries {
            let downloads = library.object(forKey: "downloads")
                as? NSMutableDictionary
            let name = library.object(forKey: "name") as? NSString
            library.setObject(NSNumber(value:
                // Exclude platform-dependant libraries
                downloads?.object(forKey: "classifiers") != nil ||
                library.object(forKey: "natives") != nil ||
                // Exclude LWJGL libraries
                (name?.hasPrefix("org.lwjgl") ?? false)
            ), forKey: "skip" as NSString)

            let versionStr = (name as String?)!
                .components(separatedBy: ":")[2]
            let version = versionStr.components(separatedBy: ".")
            if name?.hasPrefix("org.lwjgl:lwjgl:") ?? false {
                // Record actual LWJGL version for JavaLauncher.m to select the correct folder.
                // Avoids guessing from the unreliable Minecraft version ID.
                json.setObject(versionStr, forKey: "lwjglVersion" as NSString)
            }
            if name?.hasPrefix("net.java.dev.jna:jna:") ?? false {
                // Record the version the game asks for. JavaLauncher.m decides from it whether the bundled
                // libjnidispatch.dylib has to be used instead of unpacking one into a cache directory.
                json.setObject(versionStr, forKey: "jnaVersion" as NSString)
                // Special handling for LabyMod 1.8.9 and Forge 1.12.2(?)
                // we have libjnidispatch 5.13.0 in Frameworks directory
                let bundledVer: UInt32 = 5 << 16 | 13 << 8 | 0
                let requiredVer: UInt32 =
                    UInt32(bitPattern: Int32(Int8(truncatingIfNeeded:
                        (version[0] as NSString).intValue))) << 16 |
                    UInt32(bitPattern: Int32(Int8(truncatingIfNeeded:
                        (version[1] as NSString).intValue))) << 8 |
                    UInt32(bitPattern: Int32(Int8(truncatingIfNeeded:
                        (version[2] as NSString).intValue)))
                if requiredVer > bundledVer {
                    NSLog("[MCDL] JNA %@ needs %@, keeping the game's own jar; its dispatch library is loaded from Frameworks.",
                          json.object(forKey: "id") as? NSString ?? "(null)",
                          versionStr)
                    continue
                }
                library.setObject("net.java.dev.jna:jna:5.13.0",
                                  forKey: "name" as NSString)
                let artifact = downloads?.object(forKey: "artifact")
                    as? NSMutableDictionary
                artifact?.setObject("net/java/dev/jna/jna/5.13.0/jna-5.13.0.jar",
                                    forKey: "path" as NSString)
                artifact?.setObject("https://repo1.maven.org/maven2/net/java/dev/jna/jna/5.13.0/jna-5.13.0.jar",
                                    forKey: "url" as NSString)
                artifact?.setObject("1200e7ebeedbe0d10062093f32925a912020e747",
                                    forKey: "sha1" as NSString)
            } else if name?.hasPrefix("org.ow2.asm:asm-all:") ?? false {
                // Early versions of the ASM library get repalced with 5.0.4 because Pojav's LWJGL is compiled for
                // Java 8, which is not supported by old ASM versions. Mod loaders like Forge, which depend on this
                // library, often include lwjgl in their class transformations, which causes errors with old ASM versions.
                if (version[0] as NSString).intValue >= 5 { continue }
                library.setObject("org.ow2.asm:asm-all:5.0.4",
                                  forKey: "name" as NSString)
                let artifact = downloads?.object(forKey: "artifact")
                    as? NSMutableDictionary
                artifact?.setObject("org/ow2/asm/asm-all/5.0.4/asm-all-5.0.4.jar",
                                    forKey: "path" as NSString)
                artifact?.setObject("e6244859997b3d4237a552669279780876228909",
                                    forKey: "sha1" as NSString)
                artifact?.setObject("https://repo1.maven.org/maven2/org/ow2/asm/asm-all/5.0.4/asm-all-5.0.4.jar",
                                    forKey: "url" as NSString)
            }
        }

        // Add the client as a library
        let client = NSMutableDictionary()
        let clientDownloads = NSMutableDictionary()
        client.setObject(clientDownloads, forKey: "downloads" as NSString)
        let jsonClient = (json.object(forKey: "downloads")
            as? NSDictionary)?.object(forKey: "client")
        if jsonClient == nil {
            clientDownloads.setObject(NSMutableDictionary(),
                                      forKey: "artifact" as NSString)
            client.setObject(NSNumber(value: true), forKey: "skip" as NSString)
        } else {
            clientDownloads.setObject(jsonClient!,
                                      forKey: "artifact" as NSString)
        }
        let versionId = json.object(forKey: "id") as? NSString ?? "(null)"
        (clientDownloads.object(forKey: "artifact") as? NSMutableDictionary)?
            .setObject("../versions/\(versionId)/\(versionId).jar",
                       forKey: "path" as NSString)
        client.setObject("\(versionId).jar", forKey: "name" as NSString)
        (json.object(forKey: "libraries") as? NSMutableArray)?.add(client)

        // Parse Forge 1.17+ additional JVM Arguments
        let arguments = json.object(forKey: "arguments") as? NSMutableDictionary
        if json.object(forKey: "inheritsFrom") == nil
            || arguments?.object(forKey: "jvm") == nil {
            return
        }
        let jvmProcessed = NSMutableArray()
        arguments?.setObject(jvmProcessed, forKey: "jvm_processed" as NSString)
        let gameDir = getenv("GAME_DIR").map { String(cString: $0) } ?? "(null)"
        let varArgMap: [String: String] = [
            "${classpath_separator}": ":",
            "${library_directory}": "\(gameDir)/libraries",
            "${version_name}": json.object(forKey: "id") as! String,
        ]
        var argsToSkip = 0
        for arg in (arguments?.object(forKey: "jvm") as? NSArray) ?? [] {
            if argsToSkip == 0 {
                argsToSkip = numberOfArgsToSkip(forArg: arg)
            }
            if argsToSkip == 0 {
                var argStr = arg as! String
                for key in varArgMap.keys {
                    argStr = argStr.replacingOccurrences(
                        of: key, with: varArgMap[key]!)
                }
                jvmProcessed.add(argStr)
            } else {
                argsToSkip -= 1
            }
        }
    }

    @objc class func findVersion(_ version: String?,
                                 in list: NSArray?) -> NSObject? {
        // A nil version became a nil constant in the original predicate.
        let predicate = version.map {
            NSPredicate(format: "(id == %@)", $0 as NSString)
        } ?? NSPredicate(format: "(id == nil)")
        return list?.filtered(using: predicate).first as? NSObject
    }

    @objc class func findNearestVersion(_ version: NSObject?,
                                        expectedType type: Int32) -> NSObject? {
        if type != TYPE_RELEASE && type != TYPE_SNAPSHOT {
            // Only support finding for releases and snapshot for now
            return nil
        }

        if let version = version as? NSString {
            // Find in inheritsFrom
            let gameDir = getenv("GAME_DIR").map { String(cString: $0) }
                ?? "(null)"
            let versionDict = parseJSONFromFile(
                "\(gameDir)/versions/\(version)/\(version).json")
            assert(versionDict != nil, "version should not be null")
            if versionDict?.object(forKey: "inheritsFrom") == nil {
                // How then?
                return nil
            }
            let inheritsFrom = findVersion(
                versionDict?.object(forKey: "inheritsFrom") as? String,
                in: remoteVersionList)
            if type == TYPE_RELEASE {
                return inheritsFrom
            } else if type == TYPE_SNAPSHOT {
                return findNearestVersion(inheritsFrom, expectedType: type)
            }
        }

        let versionType = version?.value(forKey: "type") as? String
        // The original truncated indexOfObject:'s NSNotFound into an int.
        var index = Int32(truncatingIfNeeded:
            remoteVersionList?.index(of: version as Any) ?? NSNotFound)
        if versionType == "release" && type == TYPE_SNAPSHOT {
            // Returns the (possible) latest snapshot for the version
            let result = remoteVersionList![Int(index) + 1] as! NSDictionary
            // Sometimes, a release is followed with another release (1.16->1.16.1), go lower in this case
            if (result.object(forKey: "type") as? String) == "release" {
                return findNearestVersion(result, expectedType: type)
            }
            return result
        } else if versionType == "snapshot" && type == TYPE_RELEASE {
            while (remoteVersionList?.count ?? 0) > Int(abs(index)) {
                // In case the snapshot has yet attached to a release, perform a reverse find
                let result = remoteVersionList![Int(abs(index))] as! NSDictionary
                // Returns the corresponding release for the snapshot, or latest release if none found
                if (result.object(forKey: "type") as? String) == "release" {
                    return result
                }
                // Continue to decrement, later abs() it
                index -= 1
            }
        }

        // No idea on handling everything else
        return nil
    }
}
