//
//  JavaLauncher.swift
//  Amethyst-iOS
//
//  Swift conversion of JavaLauncher.h/.m. Same behaviour, strings,
//  environment variables, JVM arguments and constants. The C entry
//  points keep their exact symbols via @_cdecl:
//    launchJVM, launchHeadlessInstallerJVM,
//    AMRequiredJavaVersionForJar, AMRequiredJavaVersionForMinecraftVersion,
//    validateVirtualMemorySpace, init_loadDefaultEnv,
//    init_loadCustomEnv, init_loadCustomJvmFlags
//  pJLI_Launch is a C global (function pointer), which Swift cannot
//  export; it stays defined in SwiftInterop.m and declared in
//  SwiftInterop.h (main reads/calls it), and this file assigns it
//  from dlsym exactly like the original.
//  Assumes the bridging header exposes: LauncherPreferences.h
//  (getPrefObject/getPrefBool/getPrefFloat/getPrefInt/
//  getEntitlementValue/getSelectedJavaHome), PLProfiles.h, utils.h
//  (localize, DeviceGetJITFlags/DeviceHasJITFlags, JIT26*,
//  init_bypassDyldLibValidation), ios_uikit_bridge.h (showDialog,
//  UIKit_returnToSplitView, tmpRootVC), renderer_info.h
//  (ame_renderer_*), FPSImprovements.h (ame_swap_interval),
//  ctxbridges/vk_preflight.h (ame_vk_preflight), VulkanSurface.h
//  (AMConfigureVulkanSurface) and UnzipKit.h (UZKArchive).
//  It must NOT import JavaLauncher.h/LWJGLVersions.h (those classes
//  and functions now live in Swift in this module).
//

import Foundation
import UIKit

// RENDERER_NAME_* macros from renderer_info.h (string macros are not
// visible to Swift); values copied exactly.
private let RENDERER_NAME_MTL_ANGLE = "libtinygl4angle.dylib"
private let RENDERER_NAME_VK_ZINK = "libOSMesa.8.dylib"

// NSDebugLog macro from utils.h: logs only when debugLogEnabled is set.
private func NSDebugLog(_ format: String, _ args: CVarArg...) {
    if debugLogEnabled {
        withVaList(args) { NSLogv(format, $0) }
    }
}

// NSString.intValue for the id values read out of the version json /
// profile (NSNumber or NSString in practice, nil in the original
// messaged to 0).
private func amIntValue(_ value: Any?) -> Int32 {
    if let number = value as? NSNumber { return number.int32Value }
    if let string = value as? String { return (string as NSString).intValue }
    return 0
}

func amValidateVirtualMemorySpace(_ size: UInt) -> Bool {
    let size = size &<< 20 // convert to MB
    let map = mmap(nil, Int(bitPattern: size), PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0)
    // check if process successfully maps and unmaps a contiguous range
    if map == UnsafeMutableRawPointer(bitPattern: -1)
        || munmap(map, Int(bitPattern: size)) != 0 {
        return false
    }
    return true
}

func amInitLoadDefaultEnv() {
    /* Define default env */

    // Silent Caciocavallo NPE error in locating Android-only lib
    setenv("LD_LIBRARY_PATH", "", 1)

    // Ignore mipmap for performance(?) seems does not affect iOS
    //setenv("LIBGL_MIPMAP", "3", 1)

    // Disable overloaded functions hack for Minecraft 1.17+
    setenv("LIBGL_NOINTOVLHACK", "1", 1)

    // Fix white color on banner and sheep, since GL4ES 1.1.5
    setenv("LIBGL_NORMALIZE", "1", 1)

    // Override OpenGL version to 4.1 for Zink
    setenv("MESA_GL_VERSION_OVERRIDE", "4.1", 1)

    // MoltenVK 1.4.3 performance defaults for Apple GPUs.
    // Use setenv(..., 0) so per-profile/user Java environment overrides win.
    setenv("MVK_CONFIG_FAST_MATH_ENABLED", "2", 0)
    setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "1", 0)
    setenv("MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS", "0", 0)
    setenv("MVK_CONFIG_USE_COMMAND_POOLING", "1", 0)
    setenv("MVK_CONFIG_USE_MTLHEAP", "1", 0)
    setenv("MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS", "1", 0)
    setenv("MVK_CONFIG_VK_SEMAPHORE_SUPPORT_STYLE", "1", 0)
    setenv("MVK_CONFIG_RESUME_LOST_DEVICE", "1", 0)
    // errors only, the default info level dumps ~160 lines of extensions on every instance (the verbose graphics pref below raises it)
    setenv("MVK_CONFIG_LOG_LEVEL", "1", 0)

    // Runs JVM in a separate thread
    setenv("HACK_IGNORE_START_ON_FIRST_THREAD", "1", 1)
}

func amInitLoadCustomEnv() {
    guard let envvars = getPrefObject("java.env_variables") as? String else { return }
    NSLog("[JavaLauncher] Reading custom environment variables")
    for line in envvars.components(separatedBy: .whitespaces) {
        if !line.contains("=") {
            NSLog("[JavaLauncher] Warning: skipped empty value custom env variable: %@", line)
            continue
        }
        let range = (line as NSString).range(of: "=")
        let key = (line as NSString).substring(to: range.location)
        let value = (line as NSString).substring(from: range.location + range.length)
        setenv(key, value, 1)
        NSLog("[JavaLauncher] Added custom env variable: %@", line)
    }
}

// The original stored autoreleased NSStrings' UTF8String pointers in
// argv and relied on the caller's autorelease pool outliving the JVM
// launch. Swift has no such pool guarantee, so the flag strings are
// retained here for the life of the process (one launch per process).
private var retainedCustomJvmFlagStrings: [NSString] = []

func amInitLoadCustomJvmFlags(_ argc: UnsafeMutablePointer<Int32>,
                             _ argv: UnsafeMutablePointer<UnsafePointer<CChar>?>) {
    guard var jvmargs = PLProfiles.resolveKey(forCurrentProfile: "javaArgs") else { return }
    // Make the separator happy
    jvmargs = jvmargs.trimmingCharacters(in: .whitespaces)
    jvmargs = " " + jvmargs

    NSLog("[JavaLauncher] Reading custom JVM flags")
    let argsToPurge = ["Xms", "Xmx", "d32", "d64"]
    for arg in jvmargs.components(separatedBy: " -") {
        let jvmarg = arg.trimmingCharacters(in: .whitespaces)
        if jvmarg.isEmpty { continue }
        var ignore = false
        for argToPurge in argsToPurge {
            if jvmarg.hasPrefix(argToPurge) {
                NSLog("[JavaLauncher] Ignored JVM flag: -%@", jvmarg)
                ignore = true
                break
            }
        }
        if ignore { continue }

        argc.pointee += 1
        let flag = ("-" + jvmarg) as NSString
        retainedCustomJvmFlagStrings.append(flag)
        argv[Int(argc.pointee)] = flag.utf8String

        NSLog("[JavaLauncher] Added custom JVM flag: %s", argv[Int(argc.pointee)]!)
    }
}

private func versionAtLeast26(_ versionId: String?, _ minimumMinor: Int32) -> Bool {
    guard let versionId = versionId else { return false }
    guard let re = try? NSRegularExpression(
        pattern: "(?<![\\d.])(\\d{2})\\.(\\d+)", options: []) else { return false }
    var found = false
    re.enumerateMatches(in: versionId, options: [],
                        range: NSRange(location: 0, length: (versionId as NSString).length)) { m, _, stop in
        guard let m = m else { return }
        let major = (versionId as NSString).substring(with: m.range(at: 1))
        let minor = (versionId as NSString).substring(with: m.range(at: 2))
        let majorValue = (major as NSString).intValue
        let minorValue = (minor as NSString).intValue
        if majorValue > 26 || (majorValue == 26 && minorValue >= minimumMinor) {
            found = true
            stop.pointee = true
        }
    }
    return found
}

// the graphics api the game will actually boot with, read back from its own options.txt.
// 26.4 stores it under preferredGraphicsBackend (the label is options.graphicsApi, the key is not)
private func AMGameGraphicsApi(_ gameDir: String?, _ fallback: String?) -> String? {
    if (gameDir ?? "").isEmpty { return fallback }
    let path = (gameDir! as NSString).appendingPathComponent("options.txt")
    let text = try? String(contentsOfFile: path, encoding: .utf8)
    if (text ?? "").isEmpty {
        NSLog("[JavaLauncher] no options.txt at %@, graphics api falls back to %@",
              path, fallback ?? "(null)")
        return fallback
    }
    for line in text!.components(separatedBy: .newlines) {
        if !line.hasPrefix("preferredGraphicsBackend:") { continue }
        var value = (line as NSString).substring(from: "preferredGraphicsBackend:".count)
        value = value.trimmingCharacters(in: .whitespaces)
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        NSLog("[JavaLauncher] options.txt says preferredGraphicsBackend=%@ (%@)", value, path)
        return value.isEmpty ? fallback : value
    }
    NSLog("[JavaLauncher] options.txt has no preferredGraphicsBackend line (%@), graphics api falls back to %@",
          path, fallback ?? "(null)")
    return fallback
}

// The Main-Class an installer jar declares for itself. The headless installer
// runs this class directly instead of going through the game launcher
// bootstrap (PojavLauncher/UIKit/LWJGL), which an install does not need and
// which crashes the installer JVM on Java 25.
private func AMMainClassForJar(_ path: String?,
                               _ errorMessage: UnsafeMutablePointer<NSString?>?) -> String? {
    let archive: UZKArchive
    do {
        archive = try UZKArchive(path: path ?? "")
    } catch {
        errorMessage?.pointee = error.localizedDescription as NSString
        return nil
    }
    let manifestData: Data
    do {
        manifestData = try archive.extractData(fromFile: "META-INF/MANIFEST.MF")
    } catch {
        errorMessage?.pointee = error.localizedDescription as NSString
        return nil
    }
    var manifest = String(data: manifestData, encoding: .utf8) ?? ""
    manifest = manifest.replacingOccurrences(of: "\r\n", with: "\n")
    manifest = manifest.replacingOccurrences(of: "\r", with: "\n")
    // Manifest values can wrap onto continuation lines starting with a space.
    var logicalLines: [String] = []
    for line in manifest.components(separatedBy: "\n") {
        if line.hasPrefix(" ") && !logicalLines.isEmpty {
            logicalLines[logicalLines.count - 1] =
                logicalLines.last! + (line as NSString).substring(from: 1)
        } else {
            logicalLines.append(line)
        }
    }
    for line in logicalLines {
        if line.hasPrefix("Main-Class:") {
            let mainClass = (line as NSString).substring(from: "Main-Class:".count)
                .trimmingCharacters(in: .whitespaces)
            if !mainClass.isEmpty { return mainClass }
        }
    }
    errorMessage?.pointee = String(format: localize("java.error.missing_main_class", nil),
                                   ((path ?? "") as NSString).lastPathComponent) as NSString
    return nil
}

// Plain Swift entry point for Swift callers (LauncherNavigationController);
// the @_cdecl wrapper below exports the C symbol under a different Swift
// name, since @_cdecl functions cannot be called from Swift in this module.
func AMRequiredJavaVersionForJar(_ path: String?,
                                 _ errorMessage: UnsafeMutablePointer<NSString?>?) -> Int32 {
    guard let mainClass = AMMainClassForJar(path, errorMessage) else { return 0 }
    let archive: UZKArchive
    do {
        archive = try UZKArchive(path: path ?? "")
    } catch {
        errorMessage?.pointee = error.localizedDescription as NSString
        return 0
    }
    let classPath = String(format: "%@.class",
                           mainClass.replacingOccurrences(of: ".", with: "/"))
    let classData: Data
    do {
        classData = try archive.extractData(fromFile: classPath)
    } catch {
        errorMessage?.pointee = error.localizedDescription as NSString
        return 0
    }
    if classData.count < 8 {
        errorMessage?.pointee = "Invalid installer jar" as NSString
        return 0
    }
    let bytes = [UInt8](classData)
    // OSSwapConstInt32(*(uint32_t *)classData.bytes): big-endian magic.
    let magic = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
        | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
    if magic != 0xCAFEBABE {
        errorMessage?.pointee = String(format: "Invalid magic number: 0x%x", magic) as NSString
        return 0
    }
    // uint16_t *version = (uint16_t *)(bytes + sizeof(magic));
    // majorVersion = OSSwapConstInt16(version[1]) -> bytes 6..7 big-endian.
    let majorVersion = (UInt16(bytes[6]) << 8) | UInt16(bytes[7])
    NSLog("[ForgeInstaller] Main class version: %u", UInt32(majorVersion))
    return max(2, Int32(majorVersion) - 44)
}

// NSString? and UnsafeMutablePointer<NSString?> are not
// C-representable in an @_cdecl signature; raw pointers are the same
// one-pointer / pointer-to-pointer ABI (NSString* / NSString**).
// path is borrowed from the caller: takeUnretainedValue consumes no
// retain, and the strong String it bridges to is retained/released
// in balance around the call. The error out-pointer is rebound to
// the exact slot type the Swift implementation already wrote
// through, so its pointee assignment keeps the identical ownership
// semantics as before: the previous value in the slot is released
// and the new error string is retained (+1) into the caller's slot,
// with no extra retain, release or autorelease added here.
@_cdecl("AMRequiredJavaVersionForJar")
func AMRequiredJavaVersionForJarC(_ path: UnsafeRawPointer?,
                                  _ errorMessage: UnsafeMutablePointer<UnsafeRawPointer?>?) -> Int32 {
    let pathString = path.map {
        Unmanaged<NSString>.fromOpaque($0).takeUnretainedValue() as String
    }
    let errorSlot = errorMessage.map {
        UnsafeMutableRawPointer($0).assumingMemoryBound(to: NSString?.self)
    }
    return AMRequiredJavaVersionForJar(pathString, errorSlot)
}

func AMRequiredJavaVersionForMinecraftVersion(_ minecraftVersion: String?) -> Int32 {
    if (minecraftVersion ?? "").isEmpty { return 0 }
    let version = minecraftVersion!

    // Snapshot ids are yy w ww, e.g. 24w14a was the first 1.20.5 snapshot
    // and the first to require Java 21.
    if let snapshotRegex = try? NSRegularExpression(
        pattern: "^(\\d{2})w(\\d{2})", options: []),
       let snapshot = snapshotRegex.firstMatch(
        in: version, options: [],
        range: NSRange(location: 0, length: (version as NSString).length)) {
        let year = ((version as NSString).substring(with: snapshot.range(at: 1)) as NSString).intValue
        let week = ((version as NSString).substring(with: snapshot.range(at: 2)) as NSString).intValue
        if year >= 26 { return 25 }
        if year > 24 || (year == 24 && week >= 14) { return 21 }
        if year > 21 || (year == 21 && week >= 37) { return 17 }
        if year == 21 && week >= 19 { return 16 }
        return 8
    }

    let parts = version.components(separatedBy: ".")
    if parts.count < 2 { return 0 }
    let major = (parts[0] as NSString).intValue
    let minor = (parts[1] as NSString).intValue
    let patch = parts.count > 2 ? (parts[2] as NSString).intValue : 0

    // Minecraft dropped the leading 1. with 26.x, which needs Java 25.
    if major >= 26 { return 25 }
    if major != 1 { return 0 }
    if minor <= 16 { return 8 }
    if minor == 17 { return 16 }
    if minor <= 19 { return 17 }
    if minor == 20 { return patch >= 5 ? 21 : 17 }
    return 21
}

// Raw pointer for the NSString* ABI; the version string is borrowed
// (takeUnretainedValue, strong local retained/released in balance),
// so no ownership is transferred, exactly as with NSString? before.
@_cdecl("AMRequiredJavaVersionForMinecraftVersion")
func AMRequiredJavaVersionForMinecraftVersionC(_ minecraftVersion: UnsafeRawPointer?) -> Int32 {
    let versionString = minecraftVersion.map {
        Unmanaged<NSString>.fromOpaque($0).takeUnretainedValue() as String
    }
    return AMRequiredJavaVersionForMinecraftVersion(versionString)
}

// The TXM legacy-region probe result; the original kept it in a
// function-static so the region is only created once.
private var jit26LegacyResult: UnsafeMutableRawPointer?

private func launchJVMInternal(username: NSString?, launchTarget: Any?,
                               width: Int32, height: Int32, minVersion: Int32,
                               jarArguments: [String]?, headlessJar: Bool) -> Int32 {
    var minVersion = minVersion
    NSLog("[JavaLauncher] Beginning JVM launch")

    amInitLoadDefaultEnv()
    amInitLoadCustomEnv()

    _ = DeviceGetJITFlags(true) // refresh JIT flags right after loading env
    let requiresTXMWorkaround = DeviceHasJITFlags(
        JITFlags(rawValue: JIT_FLAG_FORCE_MIRRORED.rawValue | JIT_FLAG_HAS_TXM.rawValue))
    let jit26AlwaysAttached = getPrefBool("debug.debug_always_attached_jit")
    if requiresTXMWorkaround {
        if jit26LegacyResult == nil {
            jit26LegacyResult = JIT26CreateRegionLegacy(Int(getpagesize()))
        }
        if UInt32(truncatingIfNeeded: UInt(bitPattern: jit26LegacyResult)) != 0x690000E0 {
            munmap(jit26LegacyResult, Int(getpagesize()))
            // we can't continue since legacy script only allows calling breakpoint once
            let inBundleScriptPath = Bundle.main.path(forResource: "UniversalJIT26", ofType: "js")
            let lcAppInfoPath = (Bundle.main.bundlePath as NSString)
                .appendingPathComponent("LCAppInfo.plist")
            let lcAppInfo = NSMutableDictionary(contentsOfFile: lcAppInfoPath)
            if let lcAppInfo = lcAppInfo {
                // if this is inside LiveContainer, we assign script ourselves and prompt user to restart Amethyst
                let scriptData = inBundleScriptPath.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
                if let scriptData = scriptData {
                    lcAppInfo["jitLaunchScriptJs"] = scriptData.base64EncodedString(options: [])
                } else {
                    // assigning nil through the ObjC subscript removed the key
                    lcAppInfo.removeObject(forKey: "jitLaunchScriptJs")
                }
                if lcAppInfo.write(toFile: lcAppInfoPath, atomically: true) {
                    showDialog(localize("Error", nil), "Amethyst was launched with a legacy script. We have updated the script to Universal, please restart LiveContainer to continue.")
                    _ = PLLogOutputView.handleExitCode(1)
                    return 1
                }
            }
            try? FileManager.default.copyItem(
                atPath: inBundleScriptPath ?? "",
                toPath: String(format: "%@/UniversalJIT26.js",
                               getenv("AME_HOME").map { String(cString: $0) } ?? "(null)"))
            showDialog(localize("Error", nil), "Support for legacy script has been removed. Please switch to Universal JIT script. To import it, long-press on Amethyst when enabling JIT in StikDebug and tap \"Assign Script\", then go to Amethyst's Documents directory and pick it. (on sideloaded StikDebug, the builtin script is named Amethyst-MeloNX.js)")
            _ = PLLogOutputView.handleExitCode(1)
            return 1
        }
        let extensionScriptPath = Bundle.main.path(forResource: "UniversalJIT26Extension", ofType: "js")
        if let extensionScriptPath,
           let extensionScript = try? String(contentsOfFile: extensionScriptPath,
                                             encoding: .utf8) {
            JIT26SendJITScript(extensionScript)
        }
        JIT26SetDetachAfterFirstBr(!jit26AlwaysAttached)
        // make sure we don't get stuck in EXC_BAD_ACCESS
        // task_set_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS, 0,
        //                          EXCEPTION_DEFAULT, MACHINE_THREAD_STATE)
        // Mach exception-port calls are not exposed to Swift; the exact
        // call lives in SwiftInterop.m.
        amethystSetExceptionPortsBadAccess()
    }
    if !requiresTXMWorkaround || jit26AlwaysAttached {
        if jit26AlwaysAttached {
            // Only allow StikDebug to catch our breakpoints to prevent any stutters
            // task_set_exception_ports(mach_task_self(),
            //     EXC_MASK_ALL & ~EXC_MASK_BREAKPOINT, 0,
            //     EXCEPTION_DEFAULT, THREAD_STATE_NONE) — see SwiftInterop.m.
            amethystSetExceptionPortsAllExceptBreakpoint()
        }
        // Activate Library Validation bypass for external runtime and dylibs (JNA, etc)
        init_bypassDyldLibValidation()
    } else {
        NSLog("[DyldLVBypass] Hook disabled! Loading unsigned dylib will cause code signature error.")
    }

    var launchJar = false
    var gameDir: String?
    var defaultJRETag: String?
    var lwjgl: AMLWJGLVersion?
    var installerMainClass: String?
    var vulkanUnavailable = false
    var gameHasVulkanBackend = false
    var lwjglVersionMismatch = false
    assert(launchTarget != nil, "Unexpected nil launchTarget")
    // launchTarget is the version json (a dictionary) for a normal launch, and the jar path (an
    // NSString) when the mod installer runs an installer jar. every read of it has to go through
    // the dictionary case: reading a jar path directly sent objectForKeyedSubscript: to an
    // NSPathStore2 and killed the Forge/NeoForge installers before the JVM even started.
    let targetInfo = launchTarget as? NSDictionary
    func targetString(_ key: String) -> String? {
        return targetInfo?[key] as? String
    }
    let launchTargetPath = launchTarget as? String
    if targetInfo != nil {
        // Get preferred Java version from current profile
        let preferredJavaVersion = amIntValue(PLProfiles.resolveKey(forCurrentProfile: "javaVersion"))
        if preferredJavaVersion > 0 {
            if minVersion > preferredJavaVersion {
                NSLog("[JavaLauncher] Profile's preferred Java version (%d) does not meet the minimum version (%d), dropping request", preferredJavaVersion, minVersion)
            } else {
                NSDebugLog("[PLProfiles] Applying javaVersion")
                minVersion = preferredJavaVersion
            }
        }
        if minVersion <= 8 {
            defaultJRETag = "1_16_5_older"
        } else {
            defaultJRETag = "1_17_newer"
        }

        // inheritsFrom is the vanilla version behind a loader profile; the LWJGL
        // pick needs it to tell a modern game (1.21+) from an old one
        let lwjglPick = AMLWJGLVersions.select(
            forRequiredVersion: targetString("lwjglVersion"),
            versionId: targetString("inheritsFrom") ?? targetString("id"))
        lwjgl = lwjglPick?.version
        if let warning = lwjglPick?.warning {
            lwjglVersionMismatch = true
            NSLog("[LWJGL] %@", warning)
        }

        // Setup AME_RENDERER
        var renderer = PLProfiles.resolveKey(forCurrentProfile: "renderer") ?? ""
        gameHasVulkanBackend = versionAtLeast26(targetString("id"), 2)
            || versionAtLeast26(targetString("inheritsFrom"), 2)
        if ame_renderer_from_name(renderer) == AME_RENDERER_AUTO {
            // zink is the default: it serves GL itself and reaches Vulkan through the loader underneath,
            // so one renderer covers both a game on OpenGL and a game on Vulkan
            renderer = RENDERER_NAME_VK_ZINK
        }
        // Metallum (experimental Metal backend, 26.x only): needs the agent
        // jar and native libs packaged in the bundle. Until they are, or on
        // an older game, fall back to Zink loudly instead of failing obscure.
        unsetenv("AME_METALLUM")
        unsetenv("AMETHYST_METAL")
        if ame_renderer_from_name(renderer) == AME_RENDERER_METALLUM {
            let bundle = Bundle.main.bundlePath
            let agent = (bundle as NSString).appendingPathComponent("libs/metallum_agent.jar")
            let nativeLib = (bundle as NSString).appendingPathComponent("Frameworks/libmetallum.dylib")
            let spvcLib = (bundle as NSString).appendingPathComponent("Frameworks/libspvc.dylib")
            let glslangLib = (bundle as NSString).appendingPathComponent("Frameworks/libglslang.dylib")
            let files = FileManager.default
            // libglslang is deliberately NOT part of the packaged gate: only
            // the Fabric 26.4.1 Iris bridge mod needs it (GLSL -> SPIR-V for
            // shaderpacks), so a packaging regression there must not kill
            // Vanilla Metal, which never touches glslang.
            let packaged = files.fileExists(atPath: agent) && files.fileExists(atPath: nativeLib)
                && files.fileExists(atPath: spvcLib)
            // 26.1 has GpuBackend but predates Vulkan. Its agent transforms
            // Minecraft directly, so keep the Vulkan surface gate separate.
            let supportsMetal = gameHasVulkanBackend || versionAtLeast26(targetString("id"), 1)
                || versionAtLeast26(targetString("inheritsFrom"), 1)
            NSLog("[Metallum] selected gameHasBackendInterface=%@ agent=%@ libmetallum=%@ libspvc=%@ libglslang=%@",
                  supportsMetal ? "YES" : "NO",
                  files.fileExists(atPath: agent) ? "present" : "missing",
                  files.fileExists(atPath: nativeLib) ? "present" : "missing",
                  files.fileExists(atPath: spvcLib) ? "present" : "missing",
                  files.fileExists(atPath: glslangLib) ? "present" : "missing")
            if !supportsMetal {
                NSLog("[Metallum] fallback to Zink: metallum needs Minecraft 26.1+ (26.x graphics backend)")
                showDialog(localize("Error", nil),
                           "Metal (metallum) needs Minecraft 26.1 or newer. Launching with Zink instead.")
                renderer = RENDERER_NAME_VK_ZINK
            } else if !packaged {
                NSLog("[Metallum] fallback to Zink: metallum agent/native libraries are not packaged in this build")
                showDialog(localize("Error", nil),
                           "Metal (metallum) is not packaged in this build yet. Launching with Zink instead.")
                renderer = RENDERER_NAME_VK_ZINK
            } else {
                setenv("AME_METALLUM", "1", 1)
                setenv("AMETHYST_METAL", "1", 1)
                setenv("METALLUM_NATIVE_PATH",
                       (bundle as NSString).appendingPathComponent("Frameworks"), 1)
                // Load the Frameworks copies here, before the JVM starts,
                // and say so in the log. The agent otherwise extracts its
                // jar copies into tmp/$POJAV_HOME and System.load()s them
                // from there, which iOS refuses (code signature invalid)
                // when the dyld bypass cannot run -- that surfaced as
                // "SPIRV-Cross setup failed" on 26.4 and a tmp
                // libmetallum.dylib signature error on 26.2. If these
                // dlopens fail, the log now names the Frameworks copy and
                // the real dyld error instead of the tmp fallback.
                // libglslang rides along for the Fabric 26.4.1 Iris bridge
                // mod: its GlslangBridge tries System.loadLibrary("glslang")
                // (Frameworks is not on java.library.path, so that fails
                // harmlessly) and then falls back to SymbolLookup
                // .loaderLookup(), which only finds the glslang C API if
                // the dylib is already loaded into this process RTLD_GLOBAL.
                for lib in ["libspvc.dylib", "libglslang.dylib", "libmetallum.dylib", "libmetallum_iris.dylib"] {
                    let path = ((bundle as NSString).appendingPathComponent("Frameworks") as NSString)
                        .appendingPathComponent(lib)
                    _ = dlerror()
                    let handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL)
                    if handle != nil {
                        NSLog("[Metallum] dlopen Frameworks/%@ ok", lib)
                    } else {
                        NSLog("[Metallum] dlopen Frameworks/%@ FAILED: %s", lib, dlerror()!)
                        if lib == "libglslang.dylib" {
                            // Non-fatal by design (Vanilla Metal and Iris
                            // with shaders off never touch glslang), but
                            // make a packaging/signing miss impossible to
                            // miss at the top of the log: on Fabric
                            // 26.4.1 + Iris, shaderpacks will fail to
                            // compile without these symbols loaded.
                            NSLog("[Metallum] WARNING: libglslang.dylib missing/failed to load; Iris shaderpacks on Fabric 26.4.1 will fail to compile")
                        }
                    }
                }
                NSLog("[Metallum] active for 26.x (JIT required); PreferredGraphicsApi injection via agent/mod")
            }
        }
        NSLog("[JavaLauncher] RENDERER is set to %@\n", renderer)
        setenv("AME_RENDERER", renderer, 1)

        // A/B toggle (default off = current MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=1)
        if getPrefBool("video.mvk_sync_submits_off") {
            setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "0", 1)
        } else {
            setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "1", 1)
        }
        NSLog("[FPS] MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=%s",
              getenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS")!)

        // Vsync / frame pacing for the swap path
        do {
            let swapInterval = ame_swap_interval(getPrefBool("video.vsync"))
            let pacing = getPrefObject("video.frame_pacing") as? String ?? "stable"
            setenv("AME_SWAP_INTERVAL", String(format: "%d", swapInterval), 1)
            setenv("AME_FRAME_PACING", pacing, 1)
            NSLog("[FPS] vsync swapInterval=%d frame_pacing=%@", swapInterval, pacing)
        }

        // Apply Zink-specific environment variables if Zink renderer is selected
        if renderer.hasPrefix("libOSMesa") {
            ZinkConfig.applyZinkEnvironmentFromPreferences()
            let configSummary = ZinkConfig.activeConfigSummary()
            NSLog("[ZinkConfig] ========== Zink Renderer Active (Mesa 25) ==========")
            NSLog("[ZinkConfig] %@", configSummary)
            setenv("ZINK_ACTIVE_CONFIG", configSummary, 1)
        }

        if isMobileGLRenderer(renderer) {
            MobileGLConfig.applyEnvironmentFromPreferences()
            NSLog("[MobileGLConfig] %@", MobileGLConfig.activeConfigSummary())
        } else {
            unsetenv("MOBILEGL_BACKEND_TYPE")
            unsetenv("MOBILEGL_LOG_FILE_PATH")
        }

        let vulkanKind = ame_renderer_from_name(renderer)
        if ame_renderer_is_vulkan_native(vulkanKind) {
            // env first, the driver reads its config once when it is loaded
            let vulkanFile = ame_vulkan_library_file(vulkanKind)
            let vulkanPath = (Bundle.main.bundlePath as NSString).appendingPathComponent(
                "Frameworks/" + String(cString: vulkanFile!))
            if vulkanKind == AME_RENDERER_KOSMICKRISP {
                KosmicKrispConfig.applyEnvironmentFromPreferences()
            } else {
                MoltenVKConfig.applyEnvironmentFromPreferences()
            }

            var pf = ame_vk_preflight(vulkanPath)
            if pf.ok {
                NSLog("[Vulkan] %s Vulkan %u.%u.%u, %@", vulkanFile!,
                      pf.apiVersion >> 22, (pf.apiVersion >> 12) & 0x3ff, pf.apiVersion & 0xfff,
                      vulkanKind == AME_RENDERER_KOSMICKRISP ? KosmicKrispConfig.activeConfigSummary()
                                                             : MoltenVKConfig.activeConfigSummary())
            } else {
                withUnsafePointer(to: &pf.error) { errorPtr in
                    NSLog("[Vulkan] %s preflight failed: %s", vulkanFile!,
                          UnsafeRawPointer(errorPtr).assumingMemoryBound(to: CChar.self))
                }
                vulkanUnavailable = true
                renderer = "auto"
                setenv("AME_RENDERER", "auto", 1)
            }
        }

        // MobileGlues wants a writable dir for its log/cache, the default one is android's /sdcard
        if renderer == "libmobileglues.dylib", let ameHome = getenv("AME_HOME") {
            let mgDir = String(format: "%s/mobileglues", ameHome)
            try? FileManager.default.createDirectory(atPath: mgDir,
                                                     withIntermediateDirectories: true,
                                                     attributes: nil)
            setenv("MG_DIR_PATH", mgDir, 1)
        }

        // Pre-1.6 versions load window icons from assets/icons and abort
        // the whole launch when the files are missing (they are not part
        // of the normal download). Seed tiny placeholders if absent; the
        // icon is never visible on iOS.
        do {
            let iconPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
            let iconData = Data(base64Encoded: iconPNG, options: [])
            let iconDirs = [
                String(format: "%@/instances/%@/%@/assets/icons",
                       getenv("AME_HOME").map { String(cString: $0) } ?? "(null)",
                       getPrefObject("general.game_directory") as? String ?? "(null)",
                       PLProfiles.resolveKey(forCurrentProfile: "gameDir") ?? "(null)"),
                (NSHomeDirectory() as NSString)
                    .appendingPathComponent("Library/Application Support/minecraft/assets/icons"),
            ]
            for dir in iconDirs {
                try? FileManager.default.createDirectory(atPath: dir,
                                                         withIntermediateDirectories: true,
                                                         attributes: nil)
                for name in ["icon_16x16.png", "icon_32x32.png"] {
                    let path = (dir as NSString).appendingPathComponent(name)
                    if !FileManager.default.fileExists(atPath: path) {
                        try? iconData?.write(to: URL(fileURLWithPath: path), options: .atomic)
                        NSLog("[JavaLauncher] seeded missing window icon %@", path)
                    }
                }
            }
        }

        // Setup gameDir
        gameDir = (String(format: "%@/instances/%@/%@",
                          getenv("AME_HOME").map { String(cString: $0) } ?? "(null)",
                          getPrefObject("general.game_directory") as? String ?? "(null)",
                          PLProfiles.resolveKey(forCurrentProfile: "gameDir") ?? "(null)")
            as NSString).standardizingPath
    } else {
        defaultJRETag = "execute_jar"
        gameDir = getenv("GAME_DIR").map { String(cString: $0) }
        launchJar = true
        if headlessJar {
            // Run the installer's own main class on a classpath containing
            // only the installer jar. Routing it through PojavLauncher pulls
            // in launcher.jar (UIKit native registration) and LWJGL 3.3.3,
            // neither of which a console install needs, and the UIKit
            // RegisterNatives call segfaults the installer on Java 25.
            var mainClassError: NSString?
            installerMainClass = AMMainClassForJar(launchTargetPath, &mainClassError)
            if installerMainClass == nil {
                showDialog(localize("Error", nil),
                           (mainClassError as String?) ?? "Invalid installer jar")
                return 1
            }
            NSLog("[ForgeInstaller] running installer main class %@ directly, skipping launcher/LWJGL bootstrap",
                  installerMainClass!)
            unsetenv("AME_RENDERER")
            unsetenv("AME_LWJGL_NATIVE_SUBFOLDER")
        } else {
            // same default a game without lwjglVersion gets
            lwjgl = AMLWJGLVersions.select(forRequiredVersion: nil, versionId: nil)?.version
        }
    }
    if lwjgl == nil && !headlessJar {
        UIKit_returnToSplitView()
        showDialog(localize("Error", nil), "No LWJGL versions are listed in lwjgl_versions.txt, the app bundle is incomplete.")
        return 1
    }
    if let lwjgl = lwjgl { NSLog("[JavaLauncher] Using LWJGL from %@", lwjgl.folder) }
    NSLog("[JavaLauncher] Looking for Java %d or later", minVersion)
    let javaHome: String? = getSelectedJavaHome(defaultJRETag ?? "", minVersion)

    if javaHome == nil {
        if !headlessJar { UIKit_returnToSplitView() }
        let isExecuteJar = defaultJRETag == "execute_jar"
        let selected = PLProfiles.current.selectedProfile
        let selectedVersion = selected?["lastVersionId"] as? String
        showDialog(localize("Error", nil), String(format: localize("java.error.missing_runtime", nil),
            isExecuteJar ? ((launchTargetPath ?? "") as NSString).lastPathComponent : (selectedVersion ?? "-"),
            minVersion))
        return 1
    } else if !headlessJar, let ameHome = getenv("AME_HOME"),
              javaHome!.hasPrefix(String(cString: ameHome)) {
        // Copy libawt_xawt.dylib (the headless installer never opens AWT)
        let dest = String(format: "%@/lib/libawt_xawt.dylib", javaHome!)
        let source = String(format: "%@/Frameworks/libawt_xawt.dylib", Bundle.main.bundlePath)
        try? FileManager.default.removeItem(atPath: dest)
        do {
            try FileManager.default.copyItem(atPath: source, toPath: dest)
        } catch {
            NSLog("[JavaLauncher] Copy libawt_xawt.dylib failed: %@", error.localizedDescription)
        }
    }
    let javaHomePath = javaHome!

    setenv("JAVA_HOME", javaHomePath, 1)
    NSLog("[JavaLauncher] JAVA_HOME has been set to %@", javaHomePath)

    var allocmem: Int32
    if getPrefBool("java.auto_ram") {
        let autoRatio: CGFloat = getEntitlementValue("com.apple.private.memorystatus") ? 0.4 : 0.25
        allocmem = Int32(roundf(Float(Double(ProcessInfo.processInfo.physicalMemory >> 20)
                                      * Double(autoRatio))))
    } else {
        allocmem = Int32(truncatingIfNeeded: getPrefInt("java.allocated_memory"))
    }
    NSLog("[JavaLauncher] Max RAM allocation is set to %d MB", allocmem)
    if !amValidateVirtualMemorySpace(UInt(bitPattern: Int(allocmem))) {
        if !headlessJar { UIKit_returnToSplitView() }
        if getEntitlementValue("com.apple.developer.kernel.increased-memory-limit") {
            showDialog(localize("Error", nil), "Insufficient contiguous virtual memory space. Lower memory allocation and try again.")
        } else {
            showDialog(localize("Error", nil), "Insufficient contiguous virtual memory space. Increased Memory Limit entitlement is missing, please add it via GetMoreRam app.")
        }
        return 1
    }

    var graphicsBackend: String?
    if gameHasVulkanBackend {
        let vulkanRuns = !vulkanUnavailable
            && ame_renderer_is_vulkan_native(ame_renderer_from_name(getenv("AME_RENDERER")))
        if vulkanRuns {
            // Vulkan-only renderers have no GL to fall back to
            graphicsBackend = "vulkan"
        } else if vulkanUnavailable {
            // the Vulkan driver failed its preflight, a saved "vulkan" could never start
            graphicsBackend = "opengl"
        }
        // any other renderer (MobileGL, Zink, ...): leave options.txt alone so the in-game
        // Graphics API choice is kept between launches (#42)
        NSLog("[JavaLauncher] preferredGraphicsBackend=%@", graphicsBackend ?? "(untouched)")
    }
    // the SDL shims read this: a Vulkan run must not create a GL window or a GL context
    if let graphicsBackend = graphicsBackend {
        setenv("AME_GRAPHICS_BACKEND", graphicsBackend, 1)
    } else {
        unsetenv("AME_GRAPHICS_BACKEND")
    }
    if headlessJar {
        // The installer has no window: setupOptions asserts windowWidth/windowHeight
        // and writes game options, neither of which a console install needs.
        NSLog("[ForgeInstaller] skipping game options setup for headless install")
    } else {
        MinecraftOptionUtils.setupOptions(atGameDir: gameDir ?? "",
                                          graphicsBackend: graphicsBackend)
    }

    /*
     * What the game itself asks for decides how a GL context is served. MinecraftOptionUtils only
     * fills a missing graphicsApi, so a saved "opengl" survives a Vulkan-only renderer preference.
     */
    let gameApi = headlessJar ? nil : AMGameGraphicsApi(gameDir, graphicsBackend ?? "default")
    if let gameApi = gameApi { setenv("AME_GAME_GRAPHICS_API", gameApi, 1) }
    else { unsetenv("AME_GAME_GRAPHICS_API") }
    let gameWantsOpenGL = gameApi?.caseInsensitiveCompare("opengl") == .orderedSame
    let rendererIsVulkanDriver = ame_renderer_is_vulkan_native(
        ame_renderer_from_name(getenv("AME_RENDERER")))
    if gameWantsOpenGL && rendererIsVulkanDriver {
        // a Vulkan driver has no GL of its own, zink is the only way to give the game a real context
        setenv("AME_GL_FROM_ZINK", "1", 1)
        // the same environment the renderer-is-Zink path applies, before any OSMesa call happens
        ZinkConfig.applyZinkEnvironmentFromPreferences()
        let zinkSummary = ZinkConfig.activeConfigSummary()
        NSLog("[ZinkConfig] ========== Zink GL bridge for OpenGL mode ==========")
        NSLog("[ZinkConfig] %@", zinkSummary)
        setenv("ZINK_ACTIVE_CONFIG", zinkSummary, 1)
        NSLog("[JavaLauncher] game wants OpenGL on a Vulkan driver, serving GL from Zink")
    } else {
        unsetenv("AME_GL_FROM_ZINK")
    }

    var margc: Int32 = -1
    var margv: [UnsafePointer<CChar>?] = Array(repeating: nil, count: 1000)
    // The original stored autoreleased NSStrings' UTF8String pointers in
    // margv; retain every argument string here so the pointers stay
    // valid until JLI_Launch returns.
    var retainedArgStrings: [NSString] = []
    func pushArg(_ string: String) {
        let nsString = string as NSString
        retainedArgStrings.append(nsString)
        margc += 1
        margv[Int(margc)] = nsString.utf8String
    }
    func pushArg(cString: UnsafePointer<CChar>) {
        margc += 1
        margv[Int(margc)] = cString
    }
    // [string UTF8String] in the original: NULL when the string is nil.
    func pushArg(optional string: String?) {
        if let string = string {
            pushArg(string)
        } else {
            margc += 1
            margv[Int(margc)] = nil
        }
    }

    pushArg(String(format: "%@/bin/java", javaHomePath))
    if !headlessJar { pushArg(cString: "-XstartOnFirstThread") }
    if !launchJar {
        pushArg(cString: "-Djava.system.class.loader=net.kdt.pojavlaunch.PojavClassLoader")
    }
    pushArg(cString: "-Xms128M")
    pushArg(String(format: "-Xmx%dM", allocmem))

    let frameworksPath = (Bundle.main.bundlePath as NSString).appendingPathComponent("Frameworks")
    let lwjglNativeSubfolder = lwjgl?.nativeSubfolder as String?
    var javaLibraryPath = frameworksPath
    if let lwjglNativeSubfolder = lwjglNativeSubfolder {
        javaLibraryPath = String(format: "%@:%@",
                                 (frameworksPath as NSString)
                                    .appendingPathComponent(lwjglNativeSubfolder),
                                 frameworksPath)
        // sdl3_hook finds libSDL3 through this
        setenv("AME_LWJGL_NATIVE_SUBFOLDER", lwjglNativeSubfolder, 1)
    }
    pushArg(String(format: "-Djava.library.path=%@", javaLibraryPath))

    // JNA unpacks libjnidispatch into a cache directory outside the app bundle and iOS will not dlopen
    // it from there ("code signature invalid"), which is what happens whenever the dyld library
    // validation bypass cannot run (TXM devices). The dispatch library in Frameworks is already part of
    // the bundle, so hand that one to JNA instead. Older games keep the old path: they ask for a JNA we
    // still substitute with the 5.13.0 jar and never hit this.
    let jnaVersion = targetString("jnaVersion")
    if !(jnaVersion ?? "").isEmpty {
        let jnaParts = jnaVersion!.components(separatedBy: ".")
        let jnaMajor = jnaParts.count > 0 ? (jnaParts[0] as NSString).intValue : 0
        let jnaMinor = jnaParts.count > 1 ? (jnaParts[1] as NSString).intValue : 0
        if jnaMajor > 5 || (jnaMajor == 5 && jnaMinor > 13) {
            pushArg(cString: "-Djna.nounpack=true")
            pushArg(String(format: "-Djna.boot.library.path=%@", frameworksPath))
            NSLog("[JavaLauncher] JNA %@ keeps its own jar, loading the bundled dispatch library from Frameworks", jnaVersion!)
        }
    }

    // Distant Horizons shades three native libraries and unpacks them into tmp at runtime, which iOS
    // refuses to dlopen for the same reason as JNA above. The app ships iOS builds of all three in
    // Frameworks, so point every loader at the bundled copy and nothing gets extracted.
    let frameworksContents = headlessJar ? []
        : ((try? FileManager.default.contentsOfDirectory(atPath: frameworksPath)) ?? [])
    for candidate in frameworksContents {
        if candidate.hasPrefix("libzstd-jni_dh-") && candidate.hasSuffix(".dylib") {
            pushArg(String(format: "-DZstdNativePath=%@/%@", frameworksPath, candidate))
            NSLog("[JavaLauncher] zstd-jni loads %@ from Frameworks", candidate)
            break
        }
    }
    // dh_sqlite is a repackaged sqlite-jdbc loader and honours the same lib.path/lib.name properties
    if !headlessJar && FileManager.default.fileExists(
        atPath: (frameworksPath as NSString).appendingPathComponent("libsqlitejdbc.dylib")) {
        pushArg(String(format: "-Ddh_sqlite.lib.path=%@", frameworksPath))
        pushArg(cString: "-Ddh_sqlite.lib.name=libsqlitejdbc.dylib")
        NSLog("[JavaLauncher] dh_sqlite loads libsqlitejdbc.dylib from Frameworks")
    }
    // lz4-java only asks System.loadLibrary("lz4-java"), and Frameworks is already on java.library.path

    // Simple Voice Chat's opus4j/rnnoise4j/speex4j/lame4j extract mac-aarch64
    // natives into tmp and System.load them from there; the mac Opus copy
    // crashes inside the encoder on mic audio and the others can be rejected
    // for their signature. The app ships iOS arm64 builds of all four in
    // Frameworks and the patchjna agent rewrites each LibraryLoader's
    // System.load to open the bundled copy (VoiceNativeRemap). Point it at
    // Frameworks explicitly; it falls back to java.library.path, which
    // already contains Frameworks, and to the mod's own library if a bundled
    // copy is missing. Audio only, so this applies to every renderer.
    if !headlessJar && FileManager.default.fileExists(
        atPath: (frameworksPath as NSString).appendingPathComponent("libopus4j.dylib")) {
        pushArg(String(format: "-Damethyst.voicechat.libs=%@", frameworksPath))
        NSLog("[JavaLauncher] voicechat natives load from Frameworks")
    }

    if !headlessJar {
        // video.resolution (percent) for the SDL path, java shrinks the pixel size it reports to minecraft
        pushArg(String(format: "-Damethyst.resolutionScale=%.3f",
                       Double(getPrefFloat("video.resolution")) / 100.0))

        pushArg(cString: "-Damethyst.noUpcalls=true")
    }

    if let lwjglNativeSubfolder = lwjglNativeSubfolder {
        let sdlDylibPath = ((frameworksPath as NSString)
            .appendingPathComponent(lwjglNativeSubfolder) as NSString)
            .appendingPathComponent("libSDL3_controlify.dylib")
        if FileManager.default.fileExists(atPath: sdlDylibPath) {
            pushArg(String(format: "-Ddev.isxander.sdl.library=%@", sdlDylibPath))
        }
    }
    if !headlessJar {
        pushArg(String(format: "-Dpojav.lwjglVersion=%@", lwjgl?.folder ?? "(null)"))
    }
    pushArg(String(format: "-Duser.dir=%@", gameDir ?? "(null)"))
    pushArg(String(format: "-Duser.home=%@",
                   getenv("AME_HOME").map { String(cString: $0) } ?? "(null)"))
    pushArg(String(format: "-Duser.timezone=%@", TimeZone.current.identifier))
    if !headlessJar {
        pushArg(String(format: "-DUIScreen.maximumFramesPerSecond=%d",
                       Int32(UIScreen.main.maximumFramesPerSecond)))
        pushArg(cString: "-Dorg.lwjgl.glfw.checkThread0=false")
        pushArg(cString: "-Dorg.lwjgl.system.allocator=system")
    }
    //pushArg(cString: "-Dorg.lwjgl.util.NoChecks=true")
    pushArg(cString: "-Dlog4j2.formatMsgNoLookups=true")

    // minecraft runs with no log4j config here so everything under ERROR vanishes, give it a plain console one
    do {
        let logCfg = String(format: "%@/log4j2-ame.xml",
                            getenv("AME_HOME").map { String(cString: $0) } ?? "(null)")
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            + "<Configuration status=\"WARN\">\n"
            + "<Appenders><Console name=\"Console\" target=\"SYSTEM_OUT\" direct=\"true\">\n"
            + "<PatternLayout pattern=\"[%d{HH:mm:ss}] [%t/%level] (%logger{1}) %msg{nolookups}%n\"/>\n"
            + "</Console></Appenders>\n"
            + "<Loggers><Root level=\"info\"><AppenderRef ref=\"Console\"/></Root></Loggers>\n"
            + "</Configuration>\n"
        if (try? xml.write(toFile: logCfg, atomically: true, encoding: .utf8)) != nil {
            pushArg(String(format: "-Dlog4j.configurationFile=%@", logCfg))
            pushArg(String(format: "-Damethyst.log4jConfig=%@", logCfg))
        }
    }

    // Preset OpenGL libname
    var glLibName: String? = headlessJar ? nil
        : getenv("AME_RENDERER").map { String(cString: $0) }
    if let glLibNameValue = glLibName {
        if glLibNameValue == "auto"
            || ame_renderer_is_vulkan_native(ame_renderer_from_name(glLibNameValue))
            || ame_renderer_from_name(glLibNameValue) == AME_RENDERER_METALLUM {
            // workaround only applies to 1.20.2+, MoltenVK games that ask for GL land here too
            glLibName = RENDERER_NAME_MTL_ANGLE
        }
        pushArg(String(format: "-Dorg.lwjgl.opengl.libname=%@", glLibName!))
    }

    // DEFAULT can select Vulkan at runtime. The bridge also checks the SDL
    // window flags and the actual loader before binding a host surface.
    let allowHostSurface = !headlessJar && gameHasVulkanBackend && !vulkanUnavailable
        && ame_renderer_from_name(getenv("AME_RENDERER")) != AME_RENDERER_KOSMICKRISP
    if !headlessJar { AMConfigureVulkanSurface(allowHostSurface) }
    if allowHostSurface { pushArg(cString: "-Damethyst.vulkanGeometry=true") }
    // read by GLFWVulkan.glfwVulkanSupported, absent means yes
    if vulkanUnavailable { pushArg(cString: "-Dame.vulkan.available=false") }

    // LWJGL's bare dylib lookup does not search Frameworks, so give it the bundled path of the selected driver
    let lwjglVulkanKind = ame_renderer_from_name(getenv("AME_RENDERER"))
    let bundledVulkan = (Bundle.main.bundlePath as NSString).appendingPathComponent(
        "Frameworks/" + String(cString: ame_vulkan_library_file(lwjglVulkanKind)!))
    if !headlessJar && FileManager.default.fileExists(atPath: bundledVulkan) {
        pushArg(String(format: "-Dame.vulkan.libpath=%@", bundledVulkan))
    }

    let librariesPath = String(format: "%@/libs", Bundle.main.bundlePath)
    if lwjglVersionMismatch {
        // Sodium refuses to start when the game asks for a newer LWJGL than the bundled one (#48)
        pushArg(cString: "-Dsodium.checks.issue2561=false")
    }
    if headlessJar {
        // Game agents are not needed to install Forge/NeoForge, and the DNS
        // injector is incompatible with newer Java (it crashes the installer
        // on Java 25). Keep the installer JVM clean.
        NSLog("[ForgeInstaller] skipping game javaagents for headless install")
    } else {
        pushArg(String(format: "-javaagent:%@/patchjna_agent.jar=", librariesPath))
        if getenv("AME_METALLUM") == nil {
            for staleName in ["MetalUniversal-1.0.4.jar",
                              "MetalUniversal-1.0.2+mc26.4.1.jar"] {
                let staleMod = ((gameDir ?? "") as NSString).appendingPathComponent("mods")
                let staleModPath = (staleMod as NSString).appendingPathComponent(staleName)
                if FileManager.default.fileExists(atPath: staleModPath) {
                    try? FileManager.default.removeItem(atPath: staleModPath)
                    NSLog("[Metallum] removed bundled Fabric mod (renderer is not Metal): %@", staleModPath)
                }
            }
        }
        if getenv("AME_METALLUM") != nil {
            // Decision table (Metal selected):
            //   Fabric + 26.4.1+ (26.4.x patch >= 1): no javaagent at all;
            //     the bundled MetalUniversal 1.0.2+mc26.4.1 Fabric mod is
            //     the Metal backend and carries the Iris bridge. The agent
            //     has no 26.4 Iris class set and does not stand aside
            //     usefully there, so adding it only breaks Iris.
            //   Fabric + 26.2: unchanged -- agent added (it detects Fabric
            //     Loader and steps aside) + MetalUniversal 1.0.4 mod.
            //   Vanilla / other loaders / other 26.x: agent path as
            //     before, and both bundled mods are removed from mods/ so
            //     a profile switch cannot inherit the wrong one. Iris on
            //     those versions stays blocked by the UI warning.
            let agent = String(format: "%@/metallum_agent.jar", librariesPath)
            // mcVersion stays truncated to 26.<minor>: the agent picks its
            // class set from metallum.mc.version and expects e.g. 26.4,
            // not 26.4.1. fullVersion keeps the patch level for gating
            // the bridge mod, whose fabric.mod.json requires ~26.4.1-
            // (bare 26.4 would stop Fabric at a dependency error).
            var mcVersion: String?
            var fullVersion: String?
            for candidate in [targetString("inheritsFrom") ?? "", targetString("id") ?? ""] {
                let r = (candidate as NSString).range(
                    of: "26\\.[0-9]+(\\.[0-9]+)?", options: .regularExpression)
                // Keep the longest match: inheritsFrom may carry the
                // truncated 26.4 while the Fabric id carries 26.4.1, and
                // the patch level is what gates the bridge mod.
                if r.location != NSNotFound
                    && r.length > ((fullVersion as NSString?)?.length ?? 0) {
                    fullVersion = (candidate as NSString).substring(with: r)
                    let parts = fullVersion!.components(separatedBy: ".")
                    mcVersion = String(format: "%@.%@", parts[0], parts[1])
                }
            }
            var isFabric = false
            for candidate in [targetString("id") ?? "",
                              targetString("inheritsFrom") ?? "",
                              targetString("mainClass") ?? ""] {
                if (candidate as NSString).range(
                    of: "fabric", options: .caseInsensitive).location != NSNotFound {
                    isFabric = true
                    break
                }
            }
            let fullParts = (fullVersion ?? "").components(separatedBy: ".")
            let is2641Plus = fullParts.count == 3
                && fullParts[0] == "26"
                && fullParts[1] == "4"
                && (fullParts[2] as NSString).intValue >= 1
            let fabricMod2641 = isFabric && is2641Plus
            let fabricMod262 = isFabric && mcVersion == "26.2"
            NSLog("[Metallum] path=%@ mc=%@ fabric=%@",
                  fabricMod2641 ? "fabric-mod-26.4.1"
                      : (fabricMod262 ? "fabric-mod-26.2" : "agent"),
                  fullVersion ?? "unknown",
                  isFabric ? "YES" : "NO")
            // without add-opens the agent/mod cannot define its classes
            // and the game silently stays on OpenGL
            pushArg(cString: "--add-opens=java.base/java.lang=ALL-UNNAMED")
            // Point LWJGL's SPIRV-Cross loader at the Frameworks copy.
            // The agent/mod configureBundledSpvcLibrary would otherwise
            // extract libspvc into $POJAV_HOME and set this property
            // to that path, and iOS refuses to dlopen it from there
            // (SPIRV-Cross setup failed). The embedded copy is also
            // stripped from the agent jar at build time, so this
            // property is what decides. Needed on the mod path too,
            // which is why it lives outside the agent block below.
            let spvcPath = ((Bundle.main.bundlePath as NSString)
                .appendingPathComponent("Frameworks") as NSString)
                .appendingPathComponent("libspvc.dylib")
            pushArg(String(format: "-Dorg.lwjgl.spvc.libname=%@", spvcPath))
            NSLog("[Metallum] org.lwjgl.spvc.libname=%@", spvcPath)
            if !fabricMod2641 && FileManager.default.fileExists(atPath: agent) {
                // The agent picks its class set from metallum.mc.version.
                // Without it, it cannot see renderpearl on the game
                // classloader, falls back to the 26.2 set, its Metal
                // classes fail to define (NoClassDefFoundError
                // GpuSurfaceBackend etc.) and the game boots on Vulkan.
                // The Iris bridge flag is agent-path only; the version
                // property is also set on the mod path below (full
                // version there) so logs and any future bridge check
                // see the same signal on every Metal path.
                if let mcVersion = mcVersion {
                    pushArg(String(format: "-Dmetallum.mc.version=%@", mcVersion))
                    NSLog("[Metallum] metallum.mc.version=%@", mcVersion)
                } else {
                    NSLog("[Metallum] WARNING: could not derive 26.x version from id=%@ inheritsFrom=%@",
                          targetString("id") ?? "(null)",
                          targetString("inheritsFrom") ?? "(null)")
                }
                // The agent defaults its Iris bridge on (the marker file
                // ships inside its jar), which swaps the 26.2 class set
                // for the Iris variant even when Iris is not installed.
                // Only enable the bridge when an Iris jar is actually in
                // the profile mods folder. The bridge only ships a 26.2
                // class set (classes262iris in the agent jar, marker
                // metallum_iris.mode says "26.2"), so on 26.3/26.4 there
                // is no Iris variant to swap in and Iris itself rejects
                // the Metal backend at renderer init. Keep the flag off
                // there so the log does not claim a bridge that cannot
                // run; the launcher blocks that combination up front
                // (except Fabric 26.4.1+, which never reaches this block).
                var irisInstalled = false
                let modsScanDir = ((gameDir ?? "") as NSString).appendingPathComponent("mods")
                for file in (try? FileManager.default.contentsOfDirectory(atPath: modsScanDir)) ?? [] {
                    let lower = file.lowercased()
                    if lower.hasPrefix("iris") && lower.hasSuffix(".jar") {
                        irisInstalled = true
                        break
                    }
                }
                let irisBridge = irisInstalled && mcVersion == "26.2"
                pushArg(irisBridge
                    ? "-Dmetallum.iris.bridge=1"
                    : "-Dmetallum.iris.bridge=0")
                NSLog("[Metallum] iris bridge=%@ (Iris mod %@, mc %@)",
                      irisBridge ? "on" : "off",
                      irisInstalled ? "installed" : "not installed",
                      mcVersion ?? "unknown")
                pushArg(String(format: "-javaagent:%@", agent))
                NSLog("[Metallum] javaagent added: %@", agent)
            } else if fabricMod2641 {
                NSLog("[Metallum] javaagent omitted: Fabric %@ uses the bundled MetalUniversal mod",
                      fullVersion ?? "(null)")
                // Zero-cost consistency with the agent path: the bridge
                // mod does not read this today, but logs and any future
                // bridge/diagnostic check should not have to guess the
                // version on the one path that omits the agent. Full
                // version here (26.4.1), unlike the agent's truncated
                // class-set key (26.4).
                pushArg(String(format: "-Dmetallum.mc.version=%@", fullVersion ?? "(null)"))
                NSLog("[Metallum] metallum.mc.version=%@", fullVersion ?? "(null)")
            }
            // Install exactly the bundled mod matching this path, remove
            // the other (and both on the plain agent path). 1.0.4 only
            // supports 26.2 and 1.0.2+mc26.4.1 only 26.4.1+; each jar's
            // fabric.mod.json would stop Fabric at a dependency error on
            // the wrong version, so a stale copy must never survive.
            let modsDir = ((gameDir ?? "") as NSString).appendingPathComponent("mods")
            let wantedMod: String? = fabricMod2641 ? "MetalUniversal-1.0.2+mc26.4.1.jar"
                : (fabricMod262 ? "MetalUniversal-1.0.4.jar" : nil)
            for modName in ["MetalUniversal-1.0.4.jar",
                            "MetalUniversal-1.0.2+mc26.4.1.jar"] {
                let installedMod = (modsDir as NSString).appendingPathComponent(modName)
                if modName == wantedMod {
                    let preloadMod = (Bundle.main.bundlePath as NSString)
                        .appendingPathComponent(
                            ("mods_preload" as NSString).appendingPathComponent(modName))
                    if FileManager.default.fileExists(atPath: preloadMod) {
                        try? FileManager.default.createDirectory(
                            atPath: modsDir, withIntermediateDirectories: true,
                            attributes: nil)
                        try? FileManager.default.removeItem(atPath: installedMod)
                        if (try? FileManager.default.copyItem(atPath: preloadMod,
                                                             toPath: installedMod)) != nil {
                            NSLog("[Metallum] Fabric mod installed (%@): %@",
                                  fullVersion ?? "(null)", installedMod)
                        } else {
                            NSLog("[Metallum] Fabric mod copy failed: %@", installedMod)
                        }
                    } else {
                        NSLog("[Metallum] WARNING: bundled Fabric mod missing from app: %@", preloadMod)
                    }
                } else if FileManager.default.fileExists(atPath: installedMod) {
                    try? FileManager.default.removeItem(atPath: installedMod)
                    NSLog("[Metallum] removed stale bundled Fabric mod (this is %@): %@",
                          fullVersion ?? "unknown", installedMod)
                }
            }
        }
        if getPrefBool("general.cosmetica") {
            pushArg(String(format: "-javaagent:%@/arc_dns_injector.jar=23.95.137.176", librariesPath))
        }
    }

    // Workaround random stack guard allocation crashes
    pushArg(cString: "-XX:+UnlockExperimentalVMOptions")
    pushArg(cString: "-XX:+DisablePrimordialThreadGuardPages")

    // On iOS 26, use mirror mapped JIT by default
    if #available(iOS 26.0, *) {
        pushArg(cString: "-XX:+MirrorMappedCodeCache")
    }

    // Disable Forge 1.16.x early progress window
    pushArg(cString: "-Dfml.earlyprogresswindow=false")

    // Load java
    let libjlipath8 = String(format: "%@/lib/jli/libjli.dylib", javaHomePath) // java 8
    let libjlipath11 = String(format: "%@/lib/libjli.dylib", javaHomePath) // java 11+
    let isJava8 = FileManager.default.fileExists(atPath: libjlipath8)
    setenv("INTERNAL_JLI_PATH", isJava8 ? libjlipath8 : libjlipath11, 1)
    let libjli = dlopen(getenv("INTERNAL_JLI_PATH"), RTLD_GLOBAL)

    if libjli == nil {
        let error = dlerror()
        NSLog("[Init] JLI lib = NULL: %s", error!)
        if !headlessJar { UIKit_returnToSplitView() }
        showDialog(localize("Error", nil), String(cString: error!))
        return 1
    }

    if headlessJar {
        // Forge/NeoForge client installation is a console action with
        // --installClient. True headless mode keeps Swing from ever opening
        // the black Java GUI / "Building Processor" window.
        pushArg(cString: "-Djava.awt.headless=true")
    } else {
        // Setup Caciocavallo
        pushArg(cString: "-Djava.awt.headless=false")
        pushArg(cString: "-Dcacio.font.fontmanager=sun.awt.X11FontManager")
        pushArg(cString: "-Dcacio.font.fontscaler=sun.font.FreetypeFontScaler")
        pushArg(String(format: "-Dcacio.managed.screensize=%dx%d", width, height))
        pushArg(cString: "-Dswing.defaultlaf=javax.swing.plaf.metal.MetalLookAndFeel")
        if isJava8 {
            // Setup Caciocavallo
            pushArg(cString: "-Dawt.toolkit=net.java.openjdk.cacio.ctc.CTCToolkit")
            pushArg(cString: "-Djava.awt.graphicsenv=net.java.openjdk.cacio.ctc.CTCGraphicsEnvironment")
        } else {
            // Required by Cosmetica to inject DNS
            pushArg(cString: "--add-opens=java.base/java.net=ALL-UNNAMED")

            // Setup Caciocavallo
            pushArg(cString: "-Dawt.toolkit=com.github.caciocavallosilano.cacio.ctc.CTCToolkit")
            pushArg(cString: "-Djava.awt.graphicsenv=com.github.caciocavallosilano.cacio.ctc.CTCGraphicsEnvironment")

            // Required by Caciocavallo17 to access internal API
            pushArg(cString: "--add-exports=java.desktop/java.awt=ALL-UNNAMED")
            pushArg(cString: "--add-exports=java.desktop/java.awt.peer=ALL-UNNAMED")
            pushArg(cString: "--add-exports=java.desktop/sun.awt.image=ALL-UNNAMED")
            pushArg(cString: "--add-exports=java.desktop/sun.java2d=ALL-UNNAMED")
            pushArg(cString: "--add-exports=java.desktop/java.awt.dnd.peer=ALL-UNNAMED")
            pushArg(cString: "--add-exports=java.desktop/sun.awt=ALL-UNNAMED")
            pushArg(cString: "--add-exports=java.desktop/sun.awt.event=ALL-UNNAMED")
            pushArg(cString: "--add-exports=java.desktop/sun.awt.datatransfer=ALL-UNNAMED")
            pushArg(cString: "--add-exports=java.desktop/sun.font=ALL-UNNAMED")
            pushArg(cString: "--add-exports=java.base/sun.security.action=ALL-UNNAMED")
            pushArg(cString: "--add-opens=java.base/java.util=ALL-UNNAMED")
            pushArg(cString: "--add-opens=java.desktop/java.awt=ALL-UNNAMED")
            pushArg(cString: "--add-opens=java.desktop/sun.font=ALL-UNNAMED")
            pushArg(cString: "--add-opens=java.desktop/sun.java2d=ALL-UNNAMED")
            pushArg(cString: "--add-opens=java.base/java.lang.reflect=ALL-UNNAMED")

            // TODO: workaround, will be removed once the startup part works without PLaunchApp
            pushArg(cString: "--add-exports=cpw.mods.bootstraplauncher/cpw.mods.bootstraplauncher=ALL-UNNAMED")
        }
    }

    if !headlessJar {
        // Add Caciocavallo bootclasspath
        var cacioClasspath = String(format: "-Xbootclasspath/%@", isJava8 ? "p" : "a")
        let cacioLibsPath = String(format: "%@/libs_caciocavallo%@",
                                   Bundle.main.bundlePath,
                                   isJava8 ? "" : "17")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: cacioLibsPath)) ?? []
        for file in files {
            if file.hasSuffix(".jar") {
                cacioClasspath = String(format: "%@:%@/%@", cacioClasspath, cacioLibsPath, file)
            }
        }
        pushArg(cacioClasspath)
    }

    // FIXME: the JVM arg is deprecated; and it is currently broken for Java 25
    if getenv("JVM_KEEP_UseCompressedClassPointers") == nil
        || !getEntitlementValue("com.apple.developer.kernel.extended-virtual-addressing") {
        // In jailed environment, where extended virtual addressing entitlement isn't
        // present (for free dev account), allocating compressed space fails.
        // FIXME: does extended VA allow allocating compressed class space?
        pushArg(cString: "-XX:-UseCompressedClassPointers")
    }

    if targetInfo != nil {
        let jvmProcessed = ((targetInfo?["arguments"] as? NSDictionary)?["jvm_processed"]
            as? [Any]) ?? []
        for arg in jvmProcessed {
            if let arg = arg as? String { pushArg(arg) }
        }
    }

    if headlessJar {
        NSLog("[ForgeInstaller] skipping custom JVM flags for headless install")
    } else {
        margv.withUnsafeMutableBufferPointer { buffer in
            amInitLoadCustomJvmFlags(&margc, buffer.baseAddress!)
        }
    }
    // Fabric 0.20.1 filters disabled IDs before discovering nested mods.
    // Preserve the effective user list and leave the instance files untouched.
    if targetInfo != nil
        && (targetString("id") == "26.4" || targetString("inheritsFrom") == "26.4") {
        if (getPrefObject("control.touch_input_mode") as? String) == "original" {
            let prefix = "-Dfabric.debug.disableModIds="
            var ids = ""
            var i = margc
            while i > 0 {
                if let arg = margv[Int(i)],
                   strncmp(arg, prefix, prefix.count) == 0 {
                    ids = String(cString: arg.advanced(by: prefix.count))
                    break
                }
                i -= 1
            }
            if !ids.components(separatedBy: ",").contains("touchcontroller") {
                let option = String(format: "%@%@%@touchcontroller",
                                    prefix, ids, ids.isEmpty ? "" : ",")
                pushArg(option)
            }
            pushArg(cString: "-Damethyst.sdl.directTouch=false")
        } else {
            // Keep the previous adapter JAR working during migration.
            pushArg(cString: "-Damethyst.sdl.directTouch=true")
        }
    }
    NSLog("[Init] Found JLI lib")

    if headlessJar {
        // Installer jar only on the classpath, its own main class, and just
        // the install arguments (--installClient <gameDir>). No libs/*
        // (launcher.jar/LWJGL) and no PojavLauncher in between.
        pushArg(cString: "-cp")
        pushArg(optional: launchTargetPath)
        pushArg(installerMainClass ?? "")
        for argument in jarArguments ?? [] {
            pushArg(argument)
        }
    } else {
        var classpath: String
        if let lwjglNativeSubfolder = lwjglNativeSubfolder {
            classpath = String(format: "%@/%@/*:%@/*",
                               librariesPath, lwjglNativeSubfolder, librariesPath)
        } else {
            classpath = String(format: "%@/*", librariesPath)
        }
        if launchJar {
            classpath += String(format: ":%@", launchTargetPath ?? "(null)")
        }
        pushArg(cString: "-cp")
        pushArg(classpath)
        pushArg(cString: "net.kdt.pojavlaunch.PojavLauncher")

        if launchJar {
            pushArg(cString: "-jar")
        } else if let username = username {
            retainedArgStrings.append(username)
            margc += 1
            margv[Int(margc)] = username.utf8String
        } else {
            // original stored username.UTF8String, NULL for a nil username
            margc += 1
            margv[Int(margc)] = nil
        }

        if targetInfo != nil {
            pushArg(optional: targetString("id"))
        } else {
            pushArg(optional: launchTargetPath)
            for argument in jarArguments ?? [] {
                pushArg(argument)
            }
        }
    }
    //pushArg(cString: "ghidra.GhidraRun")

    ame_set_pJLI_Launch(dlsym(libjli, "JLI_Launch"))

    if pJLI_Launch == nil {
        NSLog("[Init] JLI_Launch = NULL")
        return -2
    }

    NSLog("[Init] Calling JLI_Launch")

    // Cr4shed known issue: exit after crash dump,
    // reset signal handler so that JVM can catch them
    signal(SIGSEGV, SIG_DFL)
    signal(SIGPIPE, SIG_DFL)
    signal(SIGBUS, SIG_DFL)
    signal(SIGILL, SIG_DFL)
    signal(SIGFPE, SIG_DFL)

    // Free split VC
    tmpRootVC = nil

    margc += 1
    return withExtendedLifetime(retainedArgStrings) {
        margv.withUnsafeMutableBufferPointer { buffer in
            // These values are ignored in Java 17, so keep it anyways.
            // JNI_FALSE = 0, JNI_TRUE = 1 (jni.h).
            pJLI_Launch!(margc, buffer.baseAddress.map { UnsafeMutablePointer<UnsafePointer<CChar>?>(OpaquePointer($0)) },
                         0, nil, // sizeof(const_jargs) / sizeof(char *), const_jargs,
                         0, nil, // sizeof(const_appclasspath) / sizeof(char *), const_appclasspath,
                         "1.8.0-internal",
                         "1.8",
                         "java", "openjdk",
                         /* (const_jargs != NULL) ? JNI_TRUE : */ 0,
                         1, 0, 1)
        }
    }
}

// Plain Swift entry point for Swift callers (SurfaceViewController passes
// a version NSDictionary, JavaGUIViewController passes the jar filepath);
// the @_cdecl wrapper below exports the C symbol under a different Swift
// name, since @_cdecl functions cannot be called from Swift in this module.
func launchJVM(_ username: String?, _ launchTarget: Any?,
               _ width: Int32, _ height: Int32, _ minVersion: Int32) -> Int32 {
    return launchJVMInternal(username: username as NSString?,
                             launchTarget: launchTarget,
                             width: width, height: height, minVersion: minVersion,
                             jarArguments: nil, headlessJar: false)
}

// Raw pointers for the NSString* / id ABI. Both objects are borrowed
// from the caller: takeUnretainedValue consumes no retain, and the
// strong locals below retain them for exactly the duration of the
// (blocking) launch and release them in balance on return, so the
// caller keeps ownership just as it did with NSString?/AnyObject?.
@_cdecl("launchJVM")
func launchJVMC(_ username: UnsafeRawPointer?, _ launchTarget: UnsafeRawPointer?,
                _ width: Int32, _ height: Int32, _ minVersion: Int32) -> Int32 {
    let usernameString = username.map {
        Unmanaged<NSString>.fromOpaque($0).takeUnretainedValue() as String
    }
    let target: AnyObject? = launchTarget.map {
        Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue()
    }
    return launchJVM(usernameString, target,
                     width, height, minVersion)
}

func launchHeadlessInstallerJVM(_ jarPath: String?,
                                _ arguments: [String]?,
                                _ minVersion: Int32) -> Int32 {
    NSLog("[ForgeInstaller] headless install starting: %@ %@",
          jarPath ?? "(null)",
          arguments.map { "\($0)" } ?? "(null)")
    // AME_SKIP_JNI_GLFW is set by JavaGUIViewController for the GUI path;
    // the headless path never presents it, so set it here instead.
    setenv("AME_SKIP_JNI_GLFW", "1", 1)
    return launchJVMInternal(username: nil, launchTarget: jarPath as NSString?,
                             width: 0, height: 0, minVersion: minVersion,
                             jarArguments: arguments, headlessJar: true)
}

// Raw pointers for the NSString* / NSArray* ABI. Both objects are
// borrowed from the caller: takeUnretainedValue consumes no retain,
// and the strong locals retain them only until the bridged
// String/[String] values are built and the launch returns, then
// release in balance -- no ownership is transferred.
@_cdecl("launchHeadlessInstallerJVM")
func launchHeadlessInstallerJVMC(_ jarPath: UnsafeRawPointer?,
                                 _ arguments: UnsafeRawPointer?,
                                 _ minVersion: Int32) -> Int32 {
    let jarPathString = jarPath.map {
        Unmanaged<NSString>.fromOpaque($0).takeUnretainedValue() as String
    }
    let argumentsArray: NSArray? = arguments.map {
        Unmanaged<NSArray>.fromOpaque($0).takeUnretainedValue()
    }
    let jarArguments = (argumentsArray as? [Any])?.compactMap { $0 as? String }
    return launchHeadlessInstallerJVM(jarPathString, jarArguments,
                                      minVersion)
}


// C entry points: @_cdecl functions cannot be called from Swift in the
// same file (wrong linkage), so the implementations above stay plain
// Swift and these wrappers export the C symbols.
@_cdecl("validateVirtualMemorySpace")
func amValidateVirtualMemorySpaceC(_ size: UInt) -> Bool {
    return amValidateVirtualMemorySpace(size)
}

@_cdecl("init_loadDefaultEnv")
func amInitLoadDefaultEnvC() {
    amInitLoadDefaultEnv()
}

@_cdecl("init_loadCustomEnv")
func amInitLoadCustomEnvC() {
    amInitLoadCustomEnv()
}

@_cdecl("init_loadCustomJvmFlags")
func amInitLoadCustomJvmFlagsC(_ argc: UnsafeMutablePointer<Int32>,
                               _ argv: UnsafeMutablePointer<UnsafePointer<CChar>?>) {
    amInitLoadCustomJvmFlags(argc, argv)
}
