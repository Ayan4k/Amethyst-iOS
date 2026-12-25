//
//  LWJGLVersions.swift
//  Amethyst-iOS
//
//  Swift conversion of LWJGLVersions.h/.m. Same behaviour, strings and
//  constants; the Objective-C class names, property names and selectors
//  are preserved via @objc.
//

import Foundation

private func parseVersion(_ string: String?) -> (major: Int32, minor: Int32, patch: Int32) {
    var parts: [Int32] = [0, 0, 0]
    let split = (string ?? "").components(separatedBy: ".")
    for i in 0..<min(split.count, 3) {
        let scanner = Scanner(string: split[i])
        if let value = scanner.scanInt() { parts[i] = Int32(truncatingIfNeeded: value) }
    }
    return (parts[0], parts[1], parts[2])
}

private func compareVersions(_ a: String?, _ b: String?) -> ComparisonResult {
    let a3 = parseVersion(a)
    let b3 = parseVersion(b)
    let aParts = [a3.major, a3.minor, a3.patch]
    let bParts = [b3.major, b3.minor, b3.patch]
    for i in 0..<3 {
        if aParts[i] != bParts[i] {
            return aParts[i] < bParts[i] ? .orderedAscending : .orderedDescending
        }
    }
    return .orderedSame
}

// Minecraft 1.13+ (and the 26.x line) is an LWJGL 3 game. The bundled 3.3.3
// carries the gl32compat shim for LWJGL 2-era games, which replaces GL32
// wholesale with a final class and deletes modern LWJGL 3 signatures such as
// GL32.glBindBufferRange(int,int,int,long,long) and glFenceSync returning
// long. LWJGL 3 games must never land on it: 1.21.11 declares LWJGL 3.3.3
// itself, and on 1.20.1 OptiFine dies with IncompatibleClassChangeError
// (GL33 cannot inherit from final GL32) when its shaders load. The shimmed
// build is only for LWJGL 2 games (pre-1.13).
// The opposite jump is just as fatal: sending every LWJGL 3 game to clean
// 3.4.1 crashed 1.18.2 (wants 3.2.2) on the removed
// STBIIOCallbacks.mallocStack and broke 1.20.1 (wants 3.3.1) image resizing
// (STBImageResize.nstbir_resize_uint8 changed signature in 3.4). So the
// bundle also carries 3.3.3-clean: the same 3.3.3 jars and natives with no
// lwjglx layer and no shim overlay. Routing is by the version the game
// asks for: 3.2.x/3.3.x get 3.3.3-clean (its API still has both removed
// methods), 3.4.x+ get 3.4.1 on the lwjgl34 natives (26.4.1 declares
// 3.4.3-mojang, but Mojang's 3.4.3 Java side calls native methods the
// bundled natives lack, e.g. MemoryUtil.ngetPageSize, so it stays on the
// 3.4.1 jars until the natives are updated), LWJGL 2 gets the shimmed build.
// versionId is the inherited vanilla id when there is one; loader ids such as
// fabric-loader-0.19.3-1.21.11 still parse because the last version token wins.
private func minecraftVersionUsesLWJGL3(_ versionId: String?) -> Bool {
    guard let versionId = versionId else { return false }
    guard let re = try? NSRegularExpression(
        pattern: "(?<![\\d.])(\\d+)\\.(\\d+)(?:\\.(\\d+))?", options: []) else { return false }
    var foundMajor: Int32 = 0
    var foundMinor: Int32 = 0
    var found = false
    re.enumerateMatches(in: versionId, options: [],
                        range: NSRange(location: 0, length: (versionId as NSString).length)) { m, _, _ in
        guard let m = m else { return }
        foundMajor = (versionId as NSString).substring(with: m.range(at: 1)).int32ValueForLWJGL
        foundMinor = (versionId as NSString).substring(with: m.range(at: 2)).int32ValueForLWJGL
        found = true
    }
    if !found { return false }
    return foundMajor >= 26 || (foundMajor == 1 && foundMinor >= 13)
}

private extension String {
    // NSString.intValue, without bridging the whole string first.
    var int32ValueForLWJGL: Int32 { (self as NSString).intValue }
}

@objc(AMLWJGLVersion)
final class AMLWJGLVersion: NSObject {
    @objc var version: String!
    @objc var nativeSubfolder: String!
    @objc var hasSDL = false
    @objc var hasLWJGL2 = false
    // jar folder name, same one JavaApp/libs and -Dpojav.lwjglVersion use
    @objc var folder: String {
        return "lwjgl-" + (version ?? "")
    }
}

@objc(AMLWJGLSelection)
final class AMLWJGLSelection: NSObject {
    @objc var version: AMLWJGLVersion!
    // shown to the user when set, the pick is a stretch for this game
    @objc var warning: String?
}

@objc(AMLWJGLVersions)
final class AMLWJGLVersions: NSObject {

    // parsed from lwjgl_versions.txt in the bundle, oldest first
    private static let cachedBundledVersions: [AMLWJGLVersion] = {
        let path = (Bundle.main.bundlePath as NSString)
            .appendingPathComponent("lwjgl_versions.txt")
        let text = try? String(contentsOfFile: path, encoding: .utf8)
        var list: [AMLWJGLVersion] = []
        for line in (text ?? "").components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            var fields = trimmed.components(separatedBy: .whitespaces)
            fields = fields.filter { !$0.isEmpty }
            if fields.count < 2 {
                NSLog("[LWJGL] skipped malformed line in lwjgl_versions.txt: %@", trimmed)
                continue
            }
            let entry = AMLWJGLVersion()
            entry.version = fields[0]
            entry.nativeSubfolder = fields[1]
            for i in 2..<fields.count {
                if fields[i] == "sdl" { entry.hasSDL = true }
                else if fields[i] == "lwjgl2" { entry.hasLWJGL2 = true }
            }
            list.append(entry)
        }
        list.sort { compareVersions($0.version, $1.version) == .orderedAscending }
        if list.isEmpty { NSLog("[LWJGL] no versions listed in %@", path) }
        return list
    }()

    @objc(bundledVersions)
    class func bundledVersions() -> [AMLWJGLVersion] {
        return cachedBundledVersions
    }

    // requiredVersion is the game's lwjglVersion, versionId is only used when that is missing
    @objc(selectForRequiredVersion:versionId:)
    class func select(forRequiredVersion requiredVersion: String?,
                      versionId: String?) -> AMLWJGLSelection? {
        let table = bundledVersions()
        if table.isEmpty { return nil }

        let result = AMLWJGLSelection()
        let hasRequired = !(requiredVersion ?? "").isEmpty

        if !hasRequired {
            // no lwjglVersion in the json: 26.x needs the SDL build, everything else runs on the LWJGL 2 compatible one
            var idMajor: Int32 = 0
            if versionId != nil { idMajor = parseVersion(versionId).major }
            let wantsSDL = idMajor >= 26
            let lwjgl3 = minecraftVersionUsesLWJGL3(versionId)
            if wantsSDL || !lwjgl3 {
                for entry in table.reversed() {
                    if wantsSDL ? entry.hasSDL : entry.hasLWJGL2 {
                        result.version = entry
                        break
                    }
                }
            } else {
                // LWJGL 3 game with no declared version: the oldest clean build
                // is the safest landing spot, never the gl32compat shim and not
                // the SDL build whose API dropped the old signatures.
                for entry in table {
                    if !entry.hasLWJGL2 && !entry.hasSDL {
                        result.version = entry
                        break
                    }
                }
            }
            if result.version == nil { result.version = wantsSDL ? table.last : table.first }
            NSLog("[LWJGL] no lwjglVersion for %@, using %@",
                  versionId ?? "(null)", result.version.version ?? "(null)")
            return result
        }

        let req = parseVersion(requiredVersion)
        let reqMajor = req.major
        let reqMinor = req.minor
        if reqMajor < 3 {
            // LWJGL 2 games run through the lwjglx layer
            for entry in table.reversed() {
                if entry.hasLWJGL2 {
                    result.version = entry
                    break
                }
            }
            if result.version != nil {
                NSLog("[LWJGL] game wants LWJGL %@, using the lwjglx layer in %@",
                      requiredVersion ?? "(null)", result.version.version ?? "(null)")
            } else {
                result.version = table.first
                result.warning = String(format: "This version wants LWJGL %@, but this build has no LWJGL 2 compatibility layer. It will start with LWJGL %@ and may not work.",
                                        requiredVersion ?? "(null)",
                                        result.version.version ?? "(null)")
            }
            return result
        }

        // Oldest bundled version that is not older than the request. The game
        // asked for LWJGL 3, so always skip the gl32compat-shimmed build, even
        // if the version id does not parse (see minecraftVersionUsesLWJGL3).
        for entry in table {
            if entry.hasLWJGL2 { continue }
            if compareVersions(entry.version, requiredVersion) != .orderedAscending {
                result.version = entry
                break
            }
        }
        if result.version != nil {
            NSLog("[LWJGL] LWJGL 3 game %@ wants LWJGL %@, using clean %@ (shimmed build skipped)",
                  versionId ?? "(null)", requiredVersion ?? "(null)",
                  result.version.version ?? "(null)")
        }
        if result.version != nil {
            let bundled = parseVersion(result.version.version)
            if bundled.major != reqMajor || bundled.minor != reqMinor {
                NSLog("[LWJGL] game wants LWJGL %@, no %d.%d build is bundled, using %@",
                      requiredVersion ?? "(null)", reqMajor, reqMinor,
                      result.version.version ?? "(null)")
            }
            return result
        }

        result.version = table.last
        result.warning = String(format: "This version wants LWJGL %@, which is newer than the newest bundled one (%@). It will start with %@ and may not work.",
                                requiredVersion ?? "(null)",
                                result.version.version ?? "(null)",
                                result.version.version ?? "(null)")
        NSLog("[LWJGL] %@", result.warning ?? "(null)")
        return result
    }
}
