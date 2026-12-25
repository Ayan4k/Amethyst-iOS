//
//  HostManagerBridge.swift
//  Amethyst-iOS
//
//  Own Swift replacement for external/ballpa1n: both the Objective-C
//  HostManager bridge (wrapped/HostManagerBridge.{h,m}) and the C
//  implementation under it (HostManager.{h,c} plus its private
//  IOKit/CoreFoundation headers). Same class, same selectors, same C
//  symbols, same data sources:
//
//    GetModelName          IODeviceTree:/product "product-description",
//                          falling back to the "CPU Names" entry of
//                          ~/Library/Preferences/com.apple.SystemProfiler.plist
//    GetModelIdentifier    sysctl hw.product
//    GetModelArchitecture  sysctl hw.optional.arm64 /
//                          hw.optional.arm.FEAT_PAuth / hw.optional.x86_64
//    GetModelNumber        IODeviceTree:/ "regulatory-model-number"
//    GetModelBoard         sysctl hw.target
//    GetModelChip          IODeviceTree:/ "platform-name", capitalised
//    GetPlatformName       _CFCopySystemVersionDictionary ProductName
//                          ("iPhone OS" reported as "iOS")
//    GetPlatformVersion    ... ProductVersion
//    GetPlatformIdentifier ... ProductBuildVersion
//    GetKernelName         sysctl kern.ostype
//    GetKernelVersion      sysctl kern.osrelease
//    GetKernelIdentifier   sysctl kern.version, between "xnu-" and "~"
//
//  Only GetModelName() is called from Swift (main.swift,
//  LauncherMenuViewController, LauncherPreferencesViewController, all
//  as `HostManager.GetModelName() ?? "(null)"`); the other eleven
//  bridge methods and the fourteen HostManager* C functions are kept
//  so nothing that linked against ballpa1n breaks. As in the original
//  bridge, a missing or empty value comes back as nil.
//
//  Differences from the C original, all on paths that used to crash:
//  the SystemProfiler fallback no longer dereferences keys[0] of an
//  empty dictionary (and picks an arbitrary key, as the original's
//  unordered keys[0] did), and GetKernelIdentifier returns nil instead
//  of doing pointer arithmetic on a failed strstr when kern.version
//  has no "xnu-...~" part. The IOKit main port is passed as 0, which
//  is kIOMasterPortDefault/kIOMainPortDefault's value.
//

import Darwin
import Foundation

// MARK: - Private IOKit / CoreFoundation entry points
// (declared by ballpa1n's include/IOKitLib.h and include/CoreFoundation.h;
// IOKit itself is not importable from iOS Swift.)

@_silgen_name("IORegistryEntryFromPath")
private func ioRegistryEntryFromPath(_ mainPort: mach_port_t,
                                     _ path: UnsafePointer<CChar>) -> mach_port_t

@_silgen_name("IOObjectRelease")
private func ioObjectRelease(_ object: mach_port_t) -> Int32

@_silgen_name("IORegistryEntryCreateCFProperty")
private func ioRegistryEntryCreateCFProperty(_ entry: mach_port_t,
                                             _ key: CFString,
                                             _ allocator: CFAllocator?,
                                             _ options: UInt32) -> Unmanaged<CFTypeRef>?

@_silgen_name("CFCopyHomeDirectoryURLForUser")
private func cfCopyHomeDirectoryURLForUser(_ user: CFString?) -> Unmanaged<CFURL>?

@_silgen_name("_CFCopySystemVersionDictionary")
private func cfCopySystemVersionDictionary() -> Unmanaged<CFDictionary>?

// MARK: - Implementation (the old HostManager.c)

private enum HostManagerImpl {

    /// sysctlbyname string value, or nil on error.
    static func sysctlString(_ key: String) -> String? {
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(key, &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        return String(cString: buffer)
    }

    /// sysctlbyname integer value; 0 on error, as the original treated it.
    static func sysctlInt(_ key: String) -> Int32 {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(key, &value, &size, nil, 0) == 0 else {
            return 0
        }
        return value
    }

    /// UTF-8 string stored as data in an IODeviceTree property.
    /// The original built a CFString over the full data and the bridge
    /// then read it as a C string, so anything from the first NUL byte
    /// on (the usual terminator) is dropped here too.
    static func registryString(path: String, key: String) -> String? {
        let registry = ioRegistryEntryFromPath(0, path)
        guard registry != 0 else { return nil }
        defer { _ = ioObjectRelease(registry) }

        // nil allocator == kCFAllocatorDefault, as the original passed.
        guard let property = ioRegistryEntryCreateCFProperty(
                registry, key as CFString, nil, 0)?.takeRetainedValue(),
              let data = property as? Data else {
            return nil
        }
        let bytes = data.prefix { $0 != 0 }
        guard !bytes.isEmpty,
              let string = String(bytes: bytes, encoding: .utf8),
              !string.isEmpty else {
            return nil
        }
        return string
    }

    static func modelNamePrimary() -> String? {
        registryString(path: "IODeviceTree:/product", key: "product-description")
    }

    static func modelNameSecondary() -> String? {
        guard let homeCFURL = cfCopyHomeDirectoryURLForUser(nil)?.takeRetainedValue() else {
            return nil
        }
        let homeURL = homeCFURL as URL
        let plistURL = homeURL.appendingPathComponent(
            "Library/Preferences/com.apple.SystemProfiler.plist")
        guard let cpuNames = CFPreferencesCopyAppValue(
                "CPU Names" as CFString, plistURL.path as CFString) as? NSDictionary,
              let key = cpuNames.allKeys.first,
              let value = cpuNames[key] as? String,
              !value.isEmpty else {
            return nil
        }
        return value
    }

    static func modelName() -> String? {
        modelNamePrimary() ?? modelNameSecondary()
    }

    static func modelIdentifier() -> String? {
        sysctlString("hw.product")
    }

    static func modelArchitecture() -> String? {
        if sysctlInt("hw.optional.arm64") == 1 {
            return sysctlInt("hw.optional.arm.FEAT_PAuth") == 1 ? "arm64e" : "arm64"
        }
        if sysctlInt("hw.optional.x86_64") == 1 {
            return "x86_64"
        }
        return nil
    }

    static func modelNumber() -> String? {
        registryString(path: "IODeviceTree:/", key: "regulatory-model-number")
    }

    static func modelBoard() -> String? {
        sysctlString("hw.target")
    }

    static func modelChip() -> String? {
        guard let platformName = registryString(path: "IODeviceTree:/", key: "platform-name") else {
            return nil
        }
        // CFStringCapitalize: uppercase the first letter of each word,
        // leave the rest as-is ("t8140" -> "T8140").
        var result = ""
        var atWordStart = true
        for character in platformName {
            if character.isWhitespace {
                atWordStart = true
                result.append(character)
            } else if atWordStart {
                result += character.uppercased()
                atWordStart = false
            } else {
                result.append(character)
            }
        }
        return result
    }

    static func systemVersionValue(_ key: String) -> String? {
        guard let cfDictionary = cfCopySystemVersionDictionary()?.takeRetainedValue(),
              let value = (cfDictionary as NSDictionary)[key] as? String,
              !value.isEmpty else {
            return nil
        }
        return value
    }

    static func platformName() -> String? {
        guard let name = systemVersionValue("ProductName") else { return nil }
        return name == "iPhone OS" ? "iOS" : name
    }

    static func platformVersion() -> String? {
        systemVersionValue("ProductVersion")
    }

    static func platformIdentifier() -> String? {
        systemVersionValue("ProductBuildVersion")
    }

    static func kernelName() -> String? {
        sysctlString("kern.ostype")
    }

    static func kernelVersion() -> String? {
        sysctlString("kern.osrelease")
    }

    static func kernelIdentifier() -> String? {
        guard let version = sysctlString("kern.version"),
              let begin = version.range(of: "xnu-")?.upperBound,
              let end = version[begin...].firstIndex(of: "~") else {
            return nil
        }
        return String(version[begin..<end])
    }
}

// MARK: - Objective-C bridge (the old HostManagerBridge.{h,m})

@objc(HostManager)
final class HostManager: NSObject {

    /// The original bridge returned nil for both failure and "".
    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    @objc class func GetModelName() -> String? {
        nonEmpty(HostManagerImpl.modelName())
    }

    @objc class func GetModelIdentifier() -> String? {
        nonEmpty(HostManagerImpl.modelIdentifier())
    }

    @objc class func GetModelArchitecture() -> String? {
        nonEmpty(HostManagerImpl.modelArchitecture())
    }

    @objc class func GetModelNumber() -> String? {
        nonEmpty(HostManagerImpl.modelNumber())
    }

    @objc class func GetModelBoard() -> String? {
        nonEmpty(HostManagerImpl.modelBoard())
    }

    @objc class func GetModelChip() -> String? {
        nonEmpty(HostManagerImpl.modelChip())
    }

    @objc class func GetPlatformName() -> String? {
        nonEmpty(HostManagerImpl.platformName())
    }

    @objc class func GetPlatformVersion() -> String? {
        nonEmpty(HostManagerImpl.platformVersion())
    }

    @objc class func GetPlatformIdentifier() -> String? {
        nonEmpty(HostManagerImpl.platformIdentifier())
    }

    @objc class func GetKernelName() -> String? {
        nonEmpty(HostManagerImpl.kernelName())
    }

    @objc class func GetKernelVersion() -> String? {
        nonEmpty(HostManagerImpl.kernelVersion())
    }

    @objc class func GetKernelIdentifier() -> String? {
        nonEmpty(HostManagerImpl.kernelIdentifier())
    }
}

// MARK: - C API (the old HostManager.h)
// 0 on success with a malloc'd string the caller frees, 1 on failure
// with *out set to NULL -- the original contract. Nothing in Amethyst
// calls these any more; they are kept so the ballpa1n directory can be
// deleted without losing symbols.

private func hostManagerWriteOut(_ value: String?,
                                 _ out: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    guard let out else { return 1 }
    guard let value, let copy = strdup(value) else {
        out.pointee = nil
        return 1
    }
    out.pointee = copy
    return 0
}

@_cdecl("HostManagerModelName")
func hostManagerModelName(_ name: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.modelName(), name)
}

@_cdecl("HostManagerModelNamePrimary")
func hostManagerModelNamePrimary(_ name: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.modelNamePrimary(), name)
}

@_cdecl("HostManagerModelNameSecondary")
func hostManagerModelNameSecondary(_ name: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.modelNameSecondary(), name)
}

@_cdecl("HostManagerModelIdentifier")
func hostManagerModelIdentifier(_ identifier: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.modelIdentifier(), identifier)
}

@_cdecl("HostManagerModelArchitecture")
func hostManagerModelArchitecture(_ architecture: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.modelArchitecture(), architecture)
}

@_cdecl("HostManagerModelNumber")
func hostManagerModelNumber(_ number: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.modelNumber(), number)
}

@_cdecl("HostManagerModelBoard")
func hostManagerModelBoard(_ board: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.modelBoard(), board)
}

@_cdecl("HostManagerModelChip")
func hostManagerModelChip(_ chip: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.modelChip(), chip)
}

@_cdecl("HostManagerPlatformName")
func hostManagerPlatformName(_ name: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.platformName(), name)
}

@_cdecl("HostManagerPlatformVersion")
func hostManagerPlatformVersion(_ version: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.platformVersion(), version)
}

@_cdecl("HostManagerPlatformIdentifier")
func hostManagerPlatformIdentifier(_ identifier: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.platformIdentifier(), identifier)
}

@_cdecl("HostManagerKernelName")
func hostManagerKernelName(_ name: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.kernelName(), name)
}

@_cdecl("HostManagerKernelVersion")
func hostManagerKernelVersion(_ version: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.kernelVersion(), version)
}

@_cdecl("HostManagerKernelIdentifier")
func hostManagerKernelIdentifier(_ identifier: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    hostManagerWriteOut(HostManagerImpl.kernelIdentifier(), identifier)
}
