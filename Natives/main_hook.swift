//
//  main_hook.swift
//
//  Swift conversion of main_hook.m. Same behaviour, strings and
//  constants; C symbols keep their exact names via @_cdecl/@_silgen_name
//  (Swift names differ where utils.h, in the bridging header, already
//  declares the plain name).
//
//  Staying in SwiftInterop.m, not here: hooked_open (C-variadic, with
//  orig_open) and hooked_dlopen/hooked_dlopen_26_ppl/exception_handler
//  (musttail caller-address semantics for @loader_path that Swift
//  cannot express). The libmcmetal decision those hooks call is Swift
//  below (amethystMcmetalPath).
//

import Darwin
import Foundation
import UIKit

// Globals from main_hook.m. orig_open and the
// hooked_open/hooked_dlopen family live in SwiftInterop.c (see
// above); excPort and orig_dlopen are real C globals defined there
// (SwiftInterop.c calls orig_dlopen and uses excPort) and declared
// in SwiftInterop.h, so orig_dlopen below is that imported global
// and excPort needs no Swift declaration here. orig_abort/orig_exit
// are only used in this file (fishhook writes through the pointers
// passed in init_hookFunctions), so plain Swift globals.
var orig_abort: (@convention(c) () -> Void)? = nil
var orig_exit: (@convention(c) (Int32) -> Void)? = nil

// MARK: - Headless installer exit interception

private var headlessInstallerCompletion: ((Int32) -> Void)?
private let headlessInstallerLock = NSLock()

@_cdecl("AMBeginHeadlessInstaller")
func amBeginHeadlessInstaller(_ completion: @escaping @convention(block) (Int32) -> Void) {
    // Original: @synchronized([NSObject class]).
    headlessInstallerLock.lock()
    headlessInstallerCompletion = completion
    headlessInstallerLock.unlock()
}

@_cdecl("AMHeadlessInstallerIsActive")
func amHeadlessInstallerIsActive() -> Bool {
    headlessInstallerLock.lock()
    defer { headlessInstallerLock.unlock() }
    return headlessInstallerCompletion != nil
}

func amFinishHeadlessInstaller(_ exitCode: Int32) -> Bool {
    headlessInstallerLock.lock()
    let completion = headlessInstallerCompletion
    headlessInstallerCompletion = nil
    headlessInstallerLock.unlock()
    guard let completion = completion else { return false }
    NSLog("[ForgeInstaller] headless installer finished with code %d", exitCode)
    DispatchQueue.main.async {
        completion(exitCode)
    }
    return true
}

private func parkHeadlessInstallerThread() {
    if Thread.isMainThread { return }
    // The installer JVM stays resident after this point; parking its exit
    // thread keeps the launcher UI alive to report success or failure.
    while true { sleep(UInt32(Int32.max)) } // sleep(INT_MAX) in the original
}

// MARK: - Fatal exit

func amHandleFatalExit(_ code: Int32) {
    if Thread.isMainThread {
        return
    }

    if !PLLogOutputView.handleExitCode(code) {
        return
    }

    if fatalExitGroup != nil {
        // Likely other threads are crashing, put them to sleep
        sleep(UInt32(Int32.max))
    }
    fatalExitGroup = DispatchGroup()
    fatalExitGroup?.enter()
    fatalExitGroup?.wait()
}

// MARK: - abort / assert / exit hooks

func amHookedAbort() {
    NSLog("abort() called")
    PLProfiles.checkpointPlaytimeSession()
    if amFinishHeadlessInstaller(SIGABRT) {
        parkHeadlessInstallerThread()
        return
    }
    amHandleFatalExit(SIGABRT)
    orig_abort?()
}

@_cdecl("hooked___assert_rtn")
func amHookedAssertRtn(_ funcName: UnsafePointer<CChar>?,
                       _ file: UnsafePointer<CChar>?,
                       _ line: Int32,
                       _ failedexpr: UnsafePointer<CChar>?) {
    if funcName == nil {
        fputs(String(format: "Assertion failed: (%@), file %@, line %d.\n",
                     failedexpr.map { String(cString: $0) } ?? "(null)",
                     file.map { String(cString: $0) } ?? "(null)", line), stderr)
    } else {
        fputs(String(format: "Assertion failed: (%@), function %@, file %@, line %d.\n",
                     failedexpr.map { String(cString: $0) } ?? "(null)",
                     String(cString: funcName!),
                     file.map { String(cString: $0) } ?? "(null)", line), stderr)
    }
    amHookedAbort()
}

@_cdecl("hooked_exit")
func amHookedExit(_ code: Int32) {
    NSLog("exit(%d) called", code)
    // The game ends the process from here, so persist playtime before exit.
    PLProfiles.endPlaytimeSession()
    if amFinishHeadlessInstaller(code) {
        parkHeadlessInstallerThread()
        return
    }
    if code == 0 {
        DispatchQueue.main.async {
            UIApplication.shared.perform(Selector(("suspend")))
        }
        usleep(100 * 1000)
        orig_exit?(0)
        return
    }
    amHandleFatalExit(code)

    orig_exit?(code)
}

// MARK: - libmcmetal substitution (called by hooked_dlopen)
//
// mcopt's macOS libmcmetal won't load on iOS, hand it the one we bundle.

// Every _mc_ name in theirs has to be in ours too. `missing` receives
// the first absent name, as in the original.
private func mcmetalOK(theirs: String, ours: String, missing: inout String) -> Bool {
    var contents: [Data?] = [nil, nil]
    for (index, path) in [theirs, ours].enumerated() {
        let fd = open(path, O_RDONLY)
        var st = stat()
        if fd < 0 || fstat(fd, &st) != 0 || st.st_size <= 0 {
            if fd >= 0 { close(fd) }
            continue
        }
        let mapped = mmap(nil, Int(st.st_size), PROT_READ, MAP_PRIVATE, fd, 0)
        close(fd)
        if mapped == MAP_FAILED { continue }
        contents[index] = Data(bytes: mapped!, count: Int(st.st_size))
        munmap(mapped, Int(st.st_size))
    }
    guard let theirBytes = contents[0], let ourBytes = contents[1] else {
        return false
    }
    let theirsArray = [UInt8](theirBytes)
    let oursArray = [UInt8](ourBytes)

    var i = 1
    while i + 4 < theirsArray.count {
        if theirsArray[i - 1] != 0 || Array(theirsArray[i..<(i + 4)]) != Array("_mc_".utf8) {
            i += 1
            continue
        }
        // strnlen from i, bounded by the mapping
        var len = 0
        while i + len < theirsArray.count && theirsArray[i + len] != 0 {
            len += 1
        }
        if i + len >= theirsArray.count || len > 250 {
            i += len
            continue
        }
        // key is "\0" + name + "\0" (len + 2 bytes searched in ours)
        var key: [UInt8] = [0]
        key.append(contentsOf: theirsArray[i..<(i + len)])
        key.append(0)
        if !containsSubsequence(oursArray, key) {
            missing = String(bytes: theirsArray[i..<(i + len)], encoding: .utf8) ?? ""
            return false
        }
        i += len
    }
    return true
}

private func containsSubsequence(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
    if needle.isEmpty || needle.count > haystack.count { return false }
    // memmem equivalent; first-byte scan keeps this linear-ish in practice.
    var start = 0
    let lastStart = haystack.count - needle.count
    while start <= lastStart {
        if haystack[start] == needle[0],
           Array(haystack[start..<(start + needle.count)]) == needle {
            return true
        }
        start += 1
    }
    return false
}

private var bundledMcmetalPath: String?
private var bundledMcmetalPathResolved = false
private let mcmetalLock = NSLock()
// The returned C string must outlive the call (the original returned a
// static buffer); keep the storage here.
private var bundledMcmetalCString: [CChar] = []

@_cdecl("amethystMcmetalPath")
func amMcmetalPath(_ path: UnsafePointer<CChar>?) -> UnsafePointer<CChar>? {
    guard let path = path else { return nil }
    let pathString = String(cString: path)
    let base = (pathString as NSString).lastPathComponent
    if base != "libmcmetal.dylib" { return nil }
    // Bundled libmcmetal is built for iOS 18+ (unguarded post-14 Metal
    // APIs); on older iOS dyld would refuse it, so keep the requested
    // path instead of substituting ours.
    if #available(iOS 18.0, *) {} else { return nil }

    mcmetalLock.lock()
    if !bundledMcmetalPathResolved {
        bundledMcmetalPathResolved = true
        if let frameworksPath = Bundle.main.privateFrameworksPath {
            let candidate = (frameworksPath as NSString)
                .appendingPathComponent("libmcmetal.dylib")
            if access(candidate, R_OK) == 0 {
                bundledMcmetalPath = candidate
                bundledMcmetalCString = Array(candidate.utf8CString)
            }
        }
    }
    let ours = bundledMcmetalPath
    mcmetalLock.unlock()

    guard let ours = ours, pathString != ours else { return nil }

    var missing = ""
    if !mcmetalOK(theirs: pathString, ours: ours, missing: &missing) {
        NSLog("[Amethyst] mcopt: not using bundled libmcmetal, %@",
              missing.isEmpty ? "couldn't read it" : missing)
        return nil
    }
    NSLog("[Amethyst] mcopt: using bundled libmcmetal for %@", pathString)
    return bundledMcmetalCString.withUnsafeBufferPointer { $0.baseAddress }
}

// MARK: - Mach exception handlers (dyld bypass 26 PPL)
//
// exception_handler/hooked_dlopen_26_ppl stay in SwiftInterop.m; the
// MIG catch_* callbacks it dispatches to are here, exact symbols.

@_cdecl("catch_mach_exception_raise_state")
func amCatchMachExceptionRaiseState(_ exceptionPort: mach_port_t,
                                    _ exception: exception_type_t,
                                    _ code: UnsafeMutablePointer<mach_exception_data_type_t>?,
                                    _ codeCnt: mach_msg_type_number_t,
                                    _ flavor: UnsafeMutablePointer<Int32>?,
                                    _ oldState: thread_state_t?,
                                    _ oldStateCnt: mach_msg_type_number_t,
                                    _ newState: thread_state_t?,
                                    _ newStateCnt: UnsafeMutablePointer<mach_msg_type_number_t>?) -> kern_return_t {
    guard let oldState = oldState, let newState = newState else { return KERN_FAILURE }
    let pc = amethystThreadState64GetPC(oldState)
    for i in 0..<6 {
        let orig = amethystHWRedirectOrig(Int32(i))
        if orig == 0 { break }
        if pc == orig {
            // *new = *old (arm_thread_state64_t), *newStateCnt = oldStateCnt
            memcpy(newState, oldState, Int(oldStateCnt) * MemoryLayout<natural_t>.size)
            newStateCnt?.pointee = oldStateCnt
            amethystThreadState64SetPCFPtr(newState, amethystHWRedirectTarget(Int32(i)))
            return KERN_SUCCESS
        }
    }
    NSLog("[DyldLVBypass] Unknown breakpoint at pc: 0x%llx", pc)
    return KERN_FAILURE
}

@_cdecl("catch_mach_exception_raise")
func amCatchMachExceptionRaise(_ exceptionPort: mach_port_t,
                               _ thread: mach_port_t,
                               _ task: mach_port_t,
                               _ exception: exception_type_t,
                               _ code: UnsafeMutablePointer<mach_exception_data_type_t>?,
                               _ codeCnt: mach_msg_type_number_t) -> kern_return_t {
    abort()
}

@_cdecl("catch_mach_exception_raise_state_identity")
func amCatchMachExceptionRaiseStateIdentity(_ exceptionPort: mach_port_t,
                                            _ thread: mach_port_t,
                                            _ task: mach_port_t,
                                            _ exception: exception_type_t,
                                            _ code: UnsafeMutablePointer<mach_exception_data_type_t>?,
                                            _ codeCnt: mach_msg_type_number_t,
                                            _ flavor: UnsafeMutablePointer<Int32>?,
                                            _ oldState: thread_state_t?,
                                            _ oldStateCnt: mach_msg_type_number_t,
                                            _ newState: thread_state_t?,
                                            _ newStateCnt: UnsafeMutablePointer<mach_msg_type_number_t>?) -> kern_return_t {
    abort()
}

// MARK: - Hook installation

@_cdecl("init_hookFunctions")
func amInitHookFunctions() {
    // hooked_dlopen/hooked_open addresses come from SwiftInterop.m;
    // the rest are the @_cdecl functions above. Table order and names
    // are exactly the original rebinding list.
    var rebindings: [AMRebinding] = [
        AMRebinding(name: "abort",
                    replacement: unsafeBitCast(amHookedAbort as @convention(c) () -> Void,
                                               to: UnsafeMutableRawPointer.self),
                    replaced: withUnsafeMutablePointer(to: &orig_abort) {
                        UnsafeMutablePointer<UnsafeMutableRawPointer?>(
                            OpaquePointer($0))
                    }),
        AMRebinding(name: "__assert_rtn",
                    replacement: unsafeBitCast(
                        amHookedAssertRtn as @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32, UnsafePointer<CChar>?) -> Void,
                        to: UnsafeMutableRawPointer.self),
                    replaced: nil),
        AMRebinding(name: "exit",
                    replacement: unsafeBitCast(amHookedExit as @convention(c) (Int32) -> Void,
                                               to: UnsafeMutableRawPointer.self),
                    replaced: withUnsafeMutablePointer(to: &orig_exit) {
                        UnsafeMutablePointer<UnsafeMutableRawPointer?>(
                            OpaquePointer($0))
                    }),
        AMRebinding(name: "dlopen",
                    replacement: amethystHookedDlopenPtr(),
                    replaced: withUnsafeMutablePointer(to: &orig_dlopen) {
                        UnsafeMutablePointer<UnsafeMutableRawPointer?>(
                            OpaquePointer($0))
                    }),
        AMRebinding(name: "open",
                    replacement: amethystHookedOpenPtr(),
                    replaced: amethystOrigOpenSlot()),
    ]
    rebind_symbols(&rebindings, rebindings.count)
}

@_cdecl("AMFinishHeadlessInstaller")
func amFinishHeadlessInstallerC(_ exitCode: Int32) -> Bool {
    return amFinishHeadlessInstaller(exitCode)
}

@_cdecl("handle_fatal_exit")
func amHandleFatalExitC(_ code: Int32) {
    amHandleFatalExit(code)
}

@_cdecl("hooked_abort")
func amHookedAbortC() {
    amHookedAbort()
}
