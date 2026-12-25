//
//  main.swift
//
//  Swift conversion of main.m. Startup order and hooks are preserved
//  exactly; see amMain at the bottom for the step-by-step sequence.
//
//  Entry point: AppDelegate.swift has no @main (it is a plain
//  @objc(AppDelegate) UIApplicationDelegate), and @main on it would let
//  UIKit call UIApplicationMain directly, skipping everything main.m
//  does first (JLI_Launch re-entry, ptrace JIT child, env setup,
//  stdio redirect, preference load, fishhook/UIKit hooks, foreground
//  observers, game-dir setup, no-sandbox JIT spawn). So this file keeps
//  a minimal explicit main: @_cdecl("main") with -parse-as-library
//  (CMakeLists.txt), ending in the same UIApplicationMain call with
//  NSStringFromClass(AppDelegate.self). Do not add @main anywhere and
//  do not drop -parse-as-library: either would generate a second entry
//  point or bypass this sequence.
//
//  Staying in SwiftInterop.m: amethystCheckForSubstrated (sysctl /
//  kinfo_proc not exposed to Swift) and amethystPtrace (ptrace is not
//  declared in the iOS SDK). pJLI_Launch/environ are declared in
//  SwiftInterop.h with their exact C types.
//

import Darwin
import Foundation
import UIKit

// dyld.h is not exposed to Swift; declare the two exact C symbols.
@_silgen_name("_dyld_image_count")
private func _dyld_image_count() -> UInt32
@_silgen_name("_dyld_get_image_name")
private func _dyld_get_image_name(_ imageIndex: UInt32) -> UnsafePointer<CChar>?

private let CS_PLATFORM_BINARY: UInt32 = 0x4000000
private let PT_TRACE_ME: Int32 = 0
private let PT_DETACH: Int32 = 11

// getenv() as the original used it: AME_HOME/HOME are set by
// init_setupHomeDirectory before any of these reads.
private func ameEnv(_ name: String) -> String {
    guard let value = getenv(name) else { return "" }
    return String(cString: value)
}

private func printEntitlementAvailability(_ key: String) {
    NSLog("* %@: %@", key, getEntitlementValue(key) ? "YES" : "NO")
}

private func uncaughtExceptionHandler(_ exception: NSException) {
    NSLog("Uncaught exception: %@", exception.description)
    NSLog("Call stack: %@", exception.callStackSymbols)
    usleep(10000)
    handle_fatal_exit(SIGABRT)
}

private func init_checkForJailbreak() -> Bool {
    if ProcessInfo.processInfo.isMacCatalystApp {
        // macOS doesn't automatically enable JIT.
        return false
    } else if amethystCheckForSubstrated() {
        return true
    }

    // Check if posix_spawn is hooked
    for i in 0..<_dyld_image_count() {
        guard let imageName = _dyld_get_image_name(i) else { continue }
        let name = String(cString: imageName)
        if name == "/usr/lib/pspawn_payload-stg2.dylib" ||
            name.contains("/systemhook.dylib") {
            return true
        }
    }

    // Check if we have platform bit set
    var flags: UInt32 = 0
    csops(0, 0, &flags, MemoryLayout<UInt32>.size) // CS_OPS_STATUS
    if (flags & CS_PLATFORM_BINARY) != 0 {
        return true
    }

    if let dir = opendir("/Applications") {
        closedir(dir)
        return true
    }
    return false
}

// LiveContainer sets LC_HOME_PATH in the guest process (same check as
// BuiltinJIT.isRunningInLiveContainer). NSBundle.mainBundle is swapped to the
// guest bundle, so the host version comes from dyld image 0, which is still
// the LiveContainer executable (or LiveProcess.appex inside it in multitask
// mode): walk up to the outermost .app and read its Info.plist.
private func liveContainerVersion() -> String? {
    guard let lcHomePtr = getenv("LC_HOME_PATH") else { return nil }
    let lcHome = String(cString: lcHomePtr)
    if !lcHome.hasPrefix("/") {
        return nil
    }
    var result: String?
    let exception = amethystTryCatch {
        guard let image0Ptr = _dyld_get_image_name(0) else {
            result = "unknown"
            return
        }
        let path = String(cString: image0Ptr)
        // Never report the guest bundle stored under LiveContainer as the host.
        let guestApps = (lcHome as NSString)
            .appendingPathComponent("Documents/Applications")
        if path.hasPrefix(guestApps) {
            result = "unknown"
            return
        }
        var appPath: String?
        var current = path
        while (current as NSString).length > 1 {
            if (current as NSString).pathExtension == "app" {
                appPath = current // keep walking: outermost .app is the host
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current {
                break
            }
            current = parent
        }
        guard let appPath = appPath else {
            result = "unknown"
            return
        }
        let info = NSDictionary(contentsOfFile:
            (appPath as NSString).appendingPathComponent("Info.plist"))
        let version = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        if let version = version, !version.isEmpty,
           let build = build, !build.isEmpty, version != build {
            result = "\(version) (\(build))"
            return
        }
        result = (version?.isEmpty == false) ? version : "unknown"
    }
    if exception != nil {
        return "unknown"
    }
    return result
}

private func init_logDeviceAndVer(_ argument: UnsafeMutablePointer<CChar>?) {
    // Amethyst version
    NSLog("[Pre-Init] Amethyst INIT!")
    NSLog("[Pre-Init] Version: %@-%@",
          Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "(null)",
          AMConfigType)
    NSLog("[Pre-Init] Commit: %@ (%@)", AMConfigCommit, AMConfigBranch)

    let tsPath = String(format: "%@/../_TrollStore", Bundle.main.bundlePath)
    let type: String
    if access(tsPath, F_OK) == 0 {
        type = "TrollStore"
    } else if isJailbroken {
        type = "Jailbroken"
    } else {
        type = "Unjailbroken"
    }
    setenv("AME_DETECTEDINST", type, 1)

    NSLog("[Pre-Init] Device: %@", HostManager.GetModelName() ?? "(null)")
    NSLog("[Pre-Init] %@ (%@)", UIDevice.current.completeOSVersion, type)
    if let lcVersion = liveContainerVersion() {
        NSLog("[Pre-Init] LiveContainer version: %@", lcVersion)
    } else {
        NSLog("[Pre-Init] LiveContainer: not detected (standalone)")
    }

    NSLog("[Pre-init] Entitlements availability:")
    printEntitlementAvailability("com.apple.developer.kernel.extended-virtual-addressing")
    printEntitlementAvailability("com.apple.developer.kernel.increased-memory-limit")
    printEntitlementAvailability("com.apple.private.security.no-sandbox")
    //printEntitlementAvailability("dynamic-codesigning")
}

private func init_redirectStdio() {
    if getenv("LOG_TO_CONSOLE") != nil {
        NSLog("[Pre-init] LOG_TO_CONSOLE is set, not logging to latestlog.txt")
        return
    }

    NSLog("[Pre-init] Starting logging STDIO to latestlog.txt\n")

    let fm = FileManager.default
    let home = ameEnv("AME_HOME")
    let currName = (home as NSString).appendingPathComponent("latestlog.txt")
    let oldName = (home as NSString).appendingPathComponent("latestlog.old.txt")
    try? fm.removeItem(atPath: oldName)
    try? fm.moveItem(atPath: currName, toPath: oldName)

    fm.createFile(atPath: currName, contents: nil, attributes: nil)
    guard let file = FileHandle(forWritingAtPath: currName) else {
        NSLog("[Pre-init] Error: failed to open %@", currName)
        assert(false, "Failed to open latestlog.txt. Check oslog for more details.")
        return
    }

    setvbuf(stdout, nil, _IOLBF, 0) // make stdout line-buffered
    setvbuf(stderr, nil, _IONBF, 0) // make stderr unbuffered

    /* create the pipe and redirect stdout and stderr */
    var pfd: [Int32] = [0, 0]
    pipe(&pfd)
    dup2(pfd[1], fileno(stdout))
    dup2(pfd[1], fileno(stderr))

    /* create the logging thread */
    let readFD = pfd[0]
    DispatchQueue.global(qos: .default).async {
        var filteredSessionID = false
        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            var rsize = read(readFD, &buf, buf.count - 1)
            if rsize <= 0 { break }
            if rsize < 2048 {
                buf[rsize] = 0
            }
            // Filter out Session ID here
            if !filteredSessionID {
                let text = String(decoding: buf.prefix { $0 != 0 }, as: UTF8.self)
                if let range = text.range(of: "(Session ID is ") {
                    let censored = String(text[..<range.lowerBound])
                        + "(Session ID is <censored>)\n"
                    let bytes = Array(censored.utf8)
                    for i in 0..<min(bytes.count, buf.count - 1) {
                        buf[i] = bytes[i]
                    }
                    buf[min(bytes.count, buf.count - 1)] = 0
                    rsize = bytes.count
                    filteredSessionID = true
                }
            }
            if canAppendToLog {
                PLLogOutputView.appendToLog(String(decoding: buf.prefix { $0 != 0 }, as: UTF8.self))
            }
            file.write(Data(bytes: buf, count: rsize))
            file.synchronizeFile()
        }
        file.closeFile()
    }

    // We can start catching exception right now
    NSSetUncaughtExceptionHandler(uncaughtExceptionHandler)
}

private func init_setupAccounts() {
    let fm = FileManager.default
    let controlPath = (ameEnv("AME_HOME") as NSString)
        .appendingPathComponent("accounts")
    try? fm.createDirectory(atPath: controlPath,
                            withIntermediateDirectories: false,
                            attributes: nil)
}

private func init_setupCustomControls() {
    let fm = FileManager.default
    let controlPath = (ameEnv("AME_HOME") as NSString)
        .appendingPathComponent("controlmap")
    try? fm.createDirectory(atPath: controlPath,
                            withIntermediateDirectories: false,
                            attributes: nil)
    generateAndSaveDefaultControl()
    generateTouchShortcuts()
    let gamepadControlPath = (controlPath as NSString)
        .appendingPathComponent("gamepads")
    try? fm.createDirectory(atPath: gamepadControlPath,
                            withIntermediateDirectories: false,
                            attributes: nil)
    generateAndSaveDefaultControlForGamepad()
}

func amInitSetupMultiDir() {
    var multidir = getPrefObject("general.game_directory") as? String
    if multidir?.isEmpty != false {
        multidir = "default"
        setPrefObject("general.game_directory", multidir)
        NSLog("[Pre-init] Game directory was not set. Defaulting to %@ for future use.\n", multidir!)
    } else {
        NSLog("[Pre-init] Restored game directory preference (%@)\n", multidir!)
    }

    let fm = FileManager.default
    let home = ameEnv("AME_HOME")
    let lasmPath = String(format: "%@/Library/Application Support/minecraft", home)
    let multidirPath = String(format: "%@/instances/%@", home, multidir!)

    let dirsToCreate = [
        String(format: "%@/.demo", home),
        String(format: "%@/java_runtimes", home),
        (lasmPath as NSString).deletingLastPathComponent,
        multidirPath,
    ]
    for dir in dirsToCreate {
        try? fm.createDirectory(atPath: dir,
                                withIntermediateDirectories: true,
                                attributes: nil)
    }
    try? fm.removeItem(atPath: lasmPath)
    try? fm.createSymbolicLink(atPath: lasmPath, withDestinationPath: multidirPath)
    fm.changeCurrentDirectoryPath(lasmPath)
    setenv("GAME_DIR", lasmPath, 1)
}

private func init_setupResolvConf() {
    // Write known DNS servers to the config
    let fm = FileManager.default
    let path = String(format: "%@/resolv.conf", ameEnv("AME_HOME"))
    if !fm.fileExists(atPath: path) {
        try? ("nameserver 8.8.8.8\n" + "nameserver 8.8.4.4")
            .write(toFile: path, atomically: true, encoding: .utf8)
    }
}

private func init_setupHomeDirectory() {
    let fm = FileManager.default
    let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).last
    setenv("HOME",
           (documents?.path as NSString?)?.deletingLastPathComponent ?? "",
           1)
    var homeDir: String
    var homeError: NSError?

    let homeEnv = ameEnv("HOME")
    let isNotSandboxed = (homeEnv as NSString).lastPathComponent == NSUserName()
    homeDir = String(format: "%@/Documents%@",
                     homeEnv,
                     isNotSandboxed ? "/AngelAuraAmethyst" : "")

    if !fm.fileExists(atPath: homeDir) {
        do {
            try fm.createDirectory(atPath: homeDir,
                                   withIntermediateDirectories: false,
                                   attributes: nil)
        } catch let error as NSError {
            homeError = error
        }
    }

    if homeError != nil {
        // TODO: Persistent storage
        homeError = nil
        homeDir = NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true).last ?? ""
        do {
            try fm.createDirectory(atPath: homeDir,
                                   withIntermediateDirectories: true,
                                   attributes: nil)
        } catch let error as NSError {
            homeError = error
        }
    }

    if let resolved = realpath(homeDir, nil) {
        setenv("AME_HOME", resolved, 1)
        free(resolved)
    } else {
        // Keep a usable AME_HOME: later reads assume it is set.
        setenv("AME_HOME", homeDir, 1)
    }
}

// Retained for the app lifetime, as the static observers in main.m were.
private var resignActiveObserver: NSObjectProtocol?
private var didBecomeActiveObserver: NSObjectProtocol?

@_cdecl("main")
func amMain(_ argc: Int32,
            _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32 {
    if let pJLI_Launch = pJLI_Launch {
        return pJLI_Launch(argc, UnsafeMutablePointer<UnsafePointer<CChar>?>(OpaquePointer(argv)),
                           0, nil, // sizeof(const_jargs) / sizeof(char *), const_jargs,
                           0, nil, // sizeof(const_appclasspath) / sizeof(char *), const_appclasspath,
                           "1.8.0-internal",
                           "1.8",
                           "java", "openjdk",
                           /* (const_jargs != NULL) ? JNI_TRUE : */ 0, // JNI_FALSE
                           1, 0, 1) // JNI_TRUE, JNI_FALSE, JNI_TRUE
    }

    if !isJITEnabled(true) && argc == 2 {
        NSLog("calling ptrace(PT_TRACE_ME)")
        // Child process can call to PT_TRACE_ME
        // then both parent and child processes get CS_DEBUGGED
        let ret = amethystPtrace(PT_TRACE_ME, 0)
        return ret
    }

    if let argv0 = argv[0], let copy = strdup(argv0) {
        setenv("BUNDLE_PATH", dirname(copy), 1)
        free(copy)
    }
    isJailbroken = init_checkForJailbreak()
    init_setupHomeDirectory()
    init_redirectStdio()
    init_logDeviceAndVer(argv[0])

    loadPreferences(false)
    init_hookFunctions()
    init_hookUIKitConstructor()

    // Track foreground/background state so the render thread can pause while the
    // app is inactive or in the background. Metal rejects command buffer
    // submissions from the background
    // (kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted), which
    // MoltenVK converts into VK_ERROR_DEVICE_LOST and which crashes the Zink /
    // OSMesa renderer. We start foregrounded and let the notifications drive it;
    // the swap bridges block on pojavWaitForAppForeground() while it's NO.
    pojavSetAppForeground(true)
    resignActiveObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.willResignActiveNotification, object: nil, queue: nil
    ) { _ in pojavSetAppForeground(false) }
    didBecomeActiveObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
    ) { _ in pojavSetAppForeground(true) }

    debugLogEnabled = getPrefBool("general.debug_logging")
    NSLog("[Debugging] Debug log enabled: %@", debugLogEnabled ? "YES" : "NO")

    init_setupResolvConf()
    amInitSetupMultiDir()
    toggleIsolatedPref(false)
    PLProfiles.updateCurrent()
    init_setupAccounts()
    init_setupCustomControls()

    // If sandbox is disabled, W^X JIT can be enabled by Amethyst itself
    if !isJITEnabled(true) && getEntitlementValue("com.apple.private.security.no-sandbox") {
        NSLog("[Pre-init] no-sandbox: YES, trying to enable JIT")
        var pid: pid_t = 0
        var spawnArgv: [UnsafeMutablePointer<CChar>?] = [argv[0], strdup(""), nil]
        let ret = posix_spawnp(&pid, argv[0], nil, nil, &spawnArgv, Darwin.environ)
        free(spawnArgv[1])
        if ret == 0 {
            // Cleanup child process
            var status: Int32 = 0
            waitpid(pid, &status, 2) // WUNTRACED
            _ = amethystPtrace(PT_DETACH, pid)
            kill(pid, SIGTERM)
            wait(nil)

            if isJITEnabled(true) {
                NSLog("[Pre-init] JIT has been enabled with PT_TRACE_ME")
            } else {
                NSLog("[Pre-init] Failed to enable JIT: unknown reason")
            }
        } else {
            NSLog("[Pre-init] Failed to enable JIT: posix_spawn() failed errno %d", errno)
        }
    }

    return autoreleasepool {
        UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.self))
    }
}

@_cdecl("init_setupMultiDir")
func amInitSetupMultiDirC() {
    amInitSetupMultiDir()
}
