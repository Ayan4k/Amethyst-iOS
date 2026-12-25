//
//  MoltenVKConfig.swift
//  Amethyst-iOS
//
//  Swift conversion of MoltenVKConfig.h/.m. Same behaviour, strings
//  and environment variables; the Objective-C class name and selectors
//  are preserved via @objc. Assumes the bridging header exposes
//  LauncherPreferences.h (getPrefObject/getPrefBool) and
//  SwiftInterop.h (environ).
//

import Foundation
import Darwin

// pref, env var, value when the pref is on, value when it is off
private func envTable() -> [[String]] {
    return [
        ["video.moltenvk_fast_math", "MVK_CONFIG_FAST_MATH_ENABLED", "2", "0"],
        ["video.moltenvk_argument_buffers", "MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS", "1", "0"],
        // MoltenVK's default is nearest, which is what the launcher has always used
        ["video.moltenvk_smooth_scaling", "MVK_CONFIG_SWAPCHAIN_MIN_MAG_FILTER_USE_NEAREST", "0", "1"],
    ]
}

@objc(MoltenVKConfig)
final class MoltenVKConfig: NSObject {

    @objc(applyEnvironmentFromPreferences)
    class func applyEnvironmentFromPreferences() {
        let custom = getPrefObject("java.env_variables") as? String ?? ""
        for row in envTable() {
            // a value typed into the java env vars field wins over the toggle
            if custom.contains(row[1] + "=") { continue }
            setenv(row[1], getPrefBool(row[0]) ? row[2] : row[3], 1)
        }
    }

    @objc(activeConfigSummary)
    class func activeConfigSummary() -> String {
        var vars: [String] = []
        var cursor = Darwin.environ
        while let entry = cursor.pointee {
            if strncmp(entry, "MVK_", 4) == 0 { vars.append(String(cString: entry)) }
            cursor = cursor.advanced(by: 1)
        }
        vars.sort()
        return vars.joined(separator: " ")
    }
}
