//
//  non_darwin_utils.swift
//
//  Swift conversion of non_darwin_utils.m. This is only compiled when
//  building on non-Apple platforms (CMakeLists.txt keeps the same
//  Linux-host condition the .m had): on macOS builds compiler-rt
//  provides __isPlatformVersionAtLeast, and defining it here too would
//  duplicate the symbol.
//

import Foundation

@_cdecl("__isPlatformVersionAtLeast")
func amIsPlatformVersionAtLeast(_ platform: Int32,
                                _ major: Int32,
                                _ minor: Int32,
                                _ patch: Int32) -> Int32 {
    let version = OperatingSystemVersion(majorVersion: Int(major),
                                         minorVersion: Int(minor),
                                         patchVersion: Int(patch))
    return ProcessInfo.processInfo.isOperatingSystemAtLeast(version) ? 1 : 0
}
