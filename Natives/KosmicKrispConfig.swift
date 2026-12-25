//
//  KosmicKrispConfig.swift
//  Amethyst-iOS
//
//  Swift conversion of KosmicKrispConfig.h/.m. Same behaviour, strings
//  and environment variables; the Objective-C class name and selectors
//  are preserved via @objc. Assumes the bridging header exposes
//  LauncherPreferences.h (getPrefObject) and SwiftInterop.h (environ).
//

import Foundation
import Darwin

// Kosmic Krisp is Mesa code, so its knobs are MESA_* variables. The MVK_CONFIG_* toggles
// in MoltenVKConfig do nothing for this driver, so there is no matching preference here.
@objc(KosmicKrispConfig)
final class KosmicKrispConfig: NSObject {

    @objc(applyEnvironmentFromPreferences)
    class func applyEnvironmentFromPreferences() {
        let custom = getPrefObject("java.env_variables") as? String ?? ""

        // Shader cache lives in the app's own support dir so it survives launches and is easy to clear
        let home = getenv("AME_HOME").map { String(cString: $0) } ?? ""
        if !home.isEmpty && !custom.contains("MESA_SHADER_CACHE_DIR=") {
            let cacheDir = (home as NSString).appendingPathComponent("mesa_shader_cache")
            try? FileManager.default.createDirectory(atPath: cacheDir,
                                                     withIntermediateDirectories: true,
                                                     attributes: nil)
            setenv("MESA_SHADER_CACHE_DIR", cacheDir, 1)
        }

        if !custom.contains("MESA_SHADER_CACHE_MAX_SIZE=") {
            setenv("MESA_SHADER_CACHE_MAX_SIZE", "512M", 1)
        }

        // MESA_VK_ABORT_ON_DEVICE_LOSS is deliberately never set here, it kills the process on
        // device loss and would hide the log we want to read.
    }

    @objc(activeConfigSummary)
    class func activeConfigSummary() -> String {
        var vars: [String] = []
        var cursor = Darwin.environ
        while let entry = cursor.pointee {
            if strncmp(entry, "MESA_", 5) == 0 { vars.append(String(cString: entry)) }
            cursor = cursor.advanced(by: 1)
        }
        vars.sort()
        return vars.joined(separator: " ")
    }
}
