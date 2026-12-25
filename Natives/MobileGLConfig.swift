//
//  MobileGLConfig.swift
//  Amethyst-iOS
//
//  Swift conversion of MobileGLConfig.h/.m. Same behaviour, strings
//  and environment variables; the Objective-C class name and selectors
//  are preserved via @objc. Assumes the bridging header exposes
//  LauncherPreferences.h (getPrefBool) and SwiftInterop.h (environ).
//

import Foundation
import Darwin

// pref, env var, value it gets when the pref is on
private func envTable() -> [[String]] {
    return [
        ["video.mobilegl_fast_shader_load", "MOBILEGL_ASYNC_OPTIMISTIC_SHADER_STATUS", "1"],
        ["video.mobilegl_buffer_compat", "MOBILEGL_COHERENT_AS_FLUSH", "1"],
        ["video.mobilegl_relaxed", "MOBILEGL_RELAXED_SEMANTICS", "1"],
    ]
}

@objc(MobileGLConfig)
final class MobileGLConfig: NSObject {

    @objc(applyEnvironmentFromPreferences)
    class func applyEnvironmentFromPreferences() {
        setenv("MOBILEGL_BACKEND_TYPE", "DirectVulkan", 1)

        if let home = getenv("AME_HOME"), home.pointee != 0 {
            let log = String(format: "%s/mobilegl.log", home)
            setenv("MOBILEGL_LOG_FILE_PATH", log, 1)
        }

        // overwrite = 0, whatever's in the java env vars field wins
        for row in envTable() {
            if getPrefBool(row[0]) { setenv(row[1], row[2], 0) }
        }
    }

    @objc(activeConfigSummary)
    class func activeConfigSummary() -> String {
        var vars: [String] = []
        var cursor = Darwin.environ
        while let entry = cursor.pointee {
            if strncmp(entry, "MOBILEGL_", 9) == 0 { vars.append(String(cString: entry)) }
            cursor = cursor.advanced(by: 1)
        }
        vars.sort()
        return vars.joined(separator: " ")
    }
}
