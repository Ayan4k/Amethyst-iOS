//
//  ZinkConfig.swift
//  Amethyst-iOS
//
//  Swift conversion of ZinkConfig.h/.m. Same behaviour, strings,
//  constants and environment variables; the Objective-C class name,
//  selectors and enum names/values are preserved via @objc.
//  ZinkPrefSection (NSString *const, @"zink") is a C global, which
//  Swift cannot export; it is defined in SwiftInterop.m and declared
//  in SwiftInterop.h with the exact symbol and value.
//  Assumes the bridging header exposes LauncherPreferences.h
//  (getPrefObject/getPrefBool), PLProfiles.h and FPSImprovements.h
//  (ame_mesa_cache_size_mb).
//

import Foundation

@objc enum ZinkOptimizationLevel: Int {
    case auto = -1
    case off = 0
    case safe = 1
    case low = 2
    case medium = 3
    case high = 4
    case ultra = 5
}

@objc struct ZinkAPIFeatures: OptionSet {
    let rawValue: UInt
    init(rawValue: UInt) { self.rawValue = rawValue }

    @objc(ZinkAPIFeatureNone) static let none = ZinkAPIFeatures([])
    @objc(ZinkAPIFeatureTransformFeedback) static let transformFeedback = ZinkAPIFeatures(rawValue: 1 << 0)
    @objc(ZinkAPIFeatureComputeShader) static let computeShader = ZinkAPIFeatures(rawValue: 1 << 1)
    @objc(ZinkAPIFeatureTessellationShader) static let tessellationShader = ZinkAPIFeatures(rawValue: 1 << 2)
    @objc(ZinkAPIFeatureGeometryShader) static let geometryShader = ZinkAPIFeatures(rawValue: 1 << 3)
    @objc(ZinkAPIFeatureMultiDrawIndirect) static let multiDrawIndirect = ZinkAPIFeatures(rawValue: 1 << 4)
    @objc(ZinkAPIFeatureDirectStateAccess) static let directStateAccess = ZinkAPIFeatures(rawValue: 1 << 5)
    @objc(ZinkAPIFeatureTextureAnisotropic) static let textureAnisotropic = ZinkAPIFeatures(rawValue: 1 << 6)
    @objc(ZinkAPIFeatureMax) static let max = ZinkAPIFeatures(rawValue: 1 << 7)
}

@objc enum AppleGPUGeneration: Int {
    case unknown = 0
    case a9 = 9
    case a10 = 10
    case a11 = 11
    case a12 = 12
    case a13 = 13
    case a14 = 14
    case a15 = 15
    case a16 = 16
    case a17 = 17
    case a18 = 18
    case a19 = 19
    case m1 = 101
    case m2 = 102
    case m3 = 103
    case m4 = 104
    case m5 = 105
}

// getPrefObject returns id; the original sent integerValue/boolValue to
// whatever was stored (NSNumber or NSString in practice).
private func prefIntegerValue(_ value: Any?) -> Int {
    if let number = value as? NSNumber { return number.intValue }
    if let string = value as? String { return (string as NSString).integerValue }
    return 0
}

private func prefBoolValue(_ value: Any?) -> Bool {
    if let number = value as? NSNumber { return number.boolValue }
    if let string = value as? String { return (string as NSString).boolValue }
    return false
}

@objc(ZinkConfig)
final class ZinkConfig: NSObject {

    private static var cachedGPUGeneration = AppleGPUGeneration.unknown

    // MARK: - Device Detection

    @objc(deviceGPUGeneration)
    class func deviceGPUGeneration() -> AppleGPUGeneration {
        if cachedGPUGeneration != .unknown {
            return cachedGPUGeneration
        }

        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafePointer(to: &systemInfo.machine) {
            String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
        }

        let deviceMap: [String: AppleGPUGeneration] = [
        "iPhone8,1": .a9,
        "iPhone8,2": .a9,
        "iPhone8,4": .a9,
        "iPhone9,1": .a10,
        "iPhone9,2": .a10,
        "iPhone9,3": .a10,
        "iPhone9,4": .a10,
        "iPhone10,1": .a11,
        "iPhone10,2": .a11,
        "iPhone10,3": .a11,
        "iPhone10,4": .a11,
        "iPhone10,5": .a11,
        "iPhone10,6": .a11,
        "iPhone11,2": .a12,
        "iPhone11,4": .a12,
        "iPhone11,6": .a12,
        "iPhone11,8": .a12,
        "iPhone12,1": .a13,
        "iPhone12,3": .a13,
        "iPhone12,5": .a13,
        "iPhone12,8": .a13,
        "iPhone13,1": .a14,
        "iPhone13,2": .a14,
        "iPhone13,3": .a14,
        "iPhone13,4": .a14,
        "iPhone14,2": .a15,
        "iPhone14,3": .a15,
        "iPhone14,4": .a15,
        "iPhone14,5": .a15,
        "iPhone14,6": .a15,
        "iPhone14,7": .a15,
        "iPhone14,8": .a15,
        "iPhone15,2": .a16,
        "iPhone15,3": .a16,
        "iPhone15,4": .a16,
        "iPhone15,5": .a16,
        "iPhone16,1": .a17,
        "iPhone16,2": .a17,
        "iPhone17,1": .a18,
        "iPhone17,2": .a18,
        "iPhone17,3": .a18,
        "iPhone17,4": .a18,
        "iPhone17,5": .a18,
        "iPhone18,1": .a19,
        "iPhone18,2": .a19,
        "iPhone18,3": .a19,
        "iPhone18,4": .a19,
        "iPad6,11": .a9,
        "iPad6,12": .a9,
        "iPad7,5": .a10,
        "iPad7,6": .a10,
        "iPad8,1": .a12,
        "iPad8,2": .a12,
        "iPad8,3": .a12,
        "iPad8,4": .a12,
        "iPad8,5": .a12,
        "iPad8,6": .a12,
        "iPad8,7": .a12,
        "iPad8,8": .a12,
        "iPad11,1": .a12,
        "iPad11,2": .a12,
        "iPad11,3": .a12,
        "iPad11,4": .a12,
        "iPad11,6": .a12,
        "iPad11,7": .a12,
        "iPad13,1": .a14,
        "iPad13,2": .a14,
        "iPad13,4": .m1,
        "iPad13,5": .m1,
        "iPad13,6": .m1,
        "iPad13,7": .m1,
        "iPad13,8": .m1,
        "iPad13,9": .m1,
        "iPad13,10": .m1,
        "iPad13,11": .m1,
        "iPad13,16": .m1,
        "iPad13,17": .m1,
        "iPad13,18": .a14,
        "iPad13,19": .a14,
        "iPad14,1": .a15,
        "iPad14,2": .a15,
        "iPad14,3": .m2,
        "iPad14,4": .m2,
        "iPad14,5": .m2,
        "iPad14,6": .m2,
        "iPad14,8": .m2,
        "iPad14,9": .m2,
        "iPad14,10": .m2,
        "iPad14,11": .m2,
        "iPad15,3": .m3,
        "iPad15,4": .m3,
        "iPad15,5": .m3,
        "iPad15,6": .m3,
        "iPad15,7": .a16,
        "iPad15,8": .a16,
        "iPad16,1": .a17,
        "iPad16,2": .a17,
        "iPad16,3": .m4,
        "iPad16,4": .m4,
        "iPad16,5": .m4,
        "iPad16,6": .m4,
        ]

        if let gen = deviceMap[machine] {
            cachedGPUGeneration = gen
        } else {
            // not in the table, usually a device newer than this list: go by the hardware family number
            let isPad = machine.hasPrefix("iPad")
            // sscanf(machine, isPad ? "iPad%d," : "iPhone%d,", &family)
            var family = 0
            let rest = machine.dropFirst(isPad ? 4 : 6)
            var digits = ""
            for ch in rest {
                if ch.isNumber { digits.append(ch) } else { break }
            }
            if !digits.isEmpty { family = Int(digits) ?? 0 }
            if isPad {
                if family >= 17 { cachedGPUGeneration = .m5 }
                else if family == 16 { cachedGPUGeneration = .m4 }
                else if family == 15 { cachedGPUGeneration = .m3 }
                else if family == 14 { cachedGPUGeneration = .m2 }
                else if family >= 8 { cachedGPUGeneration = .m1 }
                else { cachedGPUGeneration = .a12 }
            } else if family >= 18 {
                cachedGPUGeneration = .a19
            } else if family == 17 {
                cachedGPUGeneration = .a18
            } else {
                cachedGPUGeneration = .a14
            }
        }
        return cachedGPUGeneration
    }

    @objc(deviceGPUGenerationName)
    class func deviceGPUGenerationName() -> String {
        switch deviceGPUGeneration() {
        case .a9:  return "A9"
        case .a10: return "A10"
        case .a11: return "A11"
        case .a12: return "A12"
        case .a13: return "A13"
        case .a14: return "A14"
        case .a15: return "A15"
        case .a16: return "A16"
        case .a17: return "A17 Pro"
        case .a18: return "A18"
        case .a19: return "A19"
        case .m1:  return "M1"
        case .m2:  return "M2"
        case .m3:  return "M3"
        case .m4:  return "M4"
        case .m5:  return "M5"
        default: return "Unknown"
        }
    }

    // MARK: - API Support

    @objc(supportedAPIFeaturesForGPUGeneration:)
    class func supportedAPIFeatures(forGPUGeneration gen: AppleGPUGeneration) -> ZinkAPIFeatures {
        var features = ZinkAPIFeatures.none

        features.insert(.textureAnisotropic)

        switch gen {
        case .a9, .a10:
            features.insert(.tessellationShader)
            features.insert(.geometryShader)

        case .a11:
            features.insert(.tessellationShader)
            features.insert(.geometryShader)
            features.insert(.computeShader)
            features.insert(.multiDrawIndirect)

        case .a12, .a13:
            features.insert(.tessellationShader)
            features.insert(.geometryShader)
            features.insert(.computeShader)
            features.insert(.multiDrawIndirect)
            features.insert(.directStateAccess)

        case .a14, .a15, .a16:
            features.insert(.tessellationShader)
            features.insert(.geometryShader)
            features.insert(.computeShader)
            features.insert(.multiDrawIndirect)
            features.insert(.directStateAccess)

        case .a17, .a18, .a19, .m1, .m2, .m3, .m4, .m5:
            features.insert(.tessellationShader)
            features.insert(.geometryShader)
            features.insert(.computeShader)
            features.insert(.multiDrawIndirect)
            features.insert(.directStateAccess)

        default:
            features.insert(.directStateAccess)
        }

        return features
    }

    @objc(supportedAPIFeatures)
    class func supportedAPIFeatures() -> ZinkAPIFeatures {
        return supportedAPIFeatures(forGPUGeneration: deviceGPUGeneration())
    }

    // MARK: - Optimization Level

    @objc(recommendedOptimizationLevel)
    class func recommendedOptimizationLevel() -> ZinkOptimizationLevel {
        let gen = deviceGPUGeneration()
        switch gen {
        case .a9, .a10:
            return .low
        case .a11:
            return .medium
        case .a12, .a13:
            return .medium
        case .a14:
            return .high
        case .a15, .a16, .a17, .a18, .a19, .m1, .m2, .m3, .m4, .m5:
            return .ultra
        default:
            return .medium
        }
    }

    @objc(isZinkRenderSelected)
    class func isZinkRenderSelected() -> Bool {
        let renderer = PLProfiles.resolveKey(forCurrentProfile: "renderer") ?? ""
        return renderer.hasPrefix("libOSMesa")
    }

    // MARK: - Environment Setup

    @objc(applyZinkEnvironmentForOptimizationLevel:)
    class func applyZinkEnvironment(forOptimizationLevel level: ZinkOptimizationLevel) {
        var level = level
        if level == .auto {
            level = recommendedOptimizationLevel()
        }

        // GL 4.1 / GLSL 410 is used for Minecraft 1.21.4+'s core shader pipeline
        // which relies on GL_ARB_separate_shader_objects (glCreateShaderProgramv)
        // introduced in GL 4.1. Minecraft 1.17–1.21 also works at 4.1 without issue.
        // GL_ARB_shader_draw_parameters is force-enabled via MESA_EXTENSION_OVERRIDE
        // since Mesa 21.0.0 Zink does not expose it by default on Metal/MoltenVK.
        // If compatibility issues arise, users can set zink.gl_override to 3.3 or 4.0.
        var extOverrides = ""
        var enableGLThread = true
        var glslCacheSize: Int32 = 32

        let supported = supportedAPIFeatures()

        switch level {
        case .off:
            extOverrides = extensionDisableString(forLevel:
                            supported.subtracting(.transformFeedback))
            glslCacheSize = 128
            enableGLThread = true

        case .safe:
            extOverrides = extensionDisableString(forLevel: .none)
            glslCacheSize = 16
            enableGLThread = false

        case .low:
            extOverrides = extensionDisableString(forLevel:
                            supported.subtracting([.transformFeedback,
                                                   .computeShader,
                                                   .directStateAccess]))
            glslCacheSize = 32

        case .medium:
            extOverrides = extensionDisableString(forLevel:
                            supported.subtracting([.transformFeedback,
                                                   .computeShader]))
            glslCacheSize = 64

        case .high:
            extOverrides = extensionDisableString(forLevel:
                            supported.subtracting(.transformFeedback))
            glslCacheSize = 128

        case .ultra:
            extOverrides = extensionDisableString(forLevel:
                            supported.subtracting(.transformFeedback))
            glslCacheSize = 256

        default:
            extOverrides = extensionDisableString(forLevel:
                            supported.subtracting(.transformFeedback))
        }

        setenv("MESA_GL_VERSION_OVERRIDE", "4.1", 1)
        setenv("MESA_GLSL_VERSION_OVERRIDE", "410", 1)

        if !extOverrides.isEmpty {
            setenv("MESA_EXTENSION_OVERRIDE", extOverrides, 1)
        } else {
            unsetenv("MESA_EXTENSION_OVERRIDE")
        }

        if enableGLThread {
            setenv("mesa_glthread", "true", 1)
        } else {
            setenv("mesa_glthread", "false", 1)
        }

        setenv("MESA_GLSL_CACHE_MAX_SIZE", String(format: "%d", glslCacheSize), 1)
    }

    @objc(applyZinkAPIFeatureOverride:)
    class func applyZinkAPIFeatureOverride(_ enabledFeatures: ZinkAPIFeatures) {
        setenv("MESA_EXTENSION_OVERRIDE",
               extensionDisableString(forLevel: enabledFeatures), 1)
    }

    @objc(activeConfigSummary)
    class func activeConfigSummary() -> String {
        let genName = deviceGPUGenerationName()

        let rawLevel = getPrefObject("zink.optimization_level")
        var level = ZinkOptimizationLevel.auto
        if rawLevel != nil {
            level = ZinkOptimizationLevel(rawValue: prefIntegerValue(rawLevel)) ?? .auto
            if level.rawValue < ZinkOptimizationLevel.off.rawValue
                || level.rawValue > ZinkOptimizationLevel.ultra.rawValue {
                level = .auto
            }
        }

        let levelName: String
        switch level {
        case .auto:   levelName = "Auto"
        case .off:    levelName = "Off (0)"
        case .safe:   levelName = "Safe (1)"
        case .low:    levelName = "Low (2)"
        case .medium: levelName = "Medium (3)"
        case .high:   levelName = "High (4)"
        case .ultra:  levelName = "Ultra (5)"
        }

        var resolvedLevel = level
        if resolvedLevel == .auto {
            resolvedLevel = recommendedOptimizationLevel()
        }

        let resolvedLevelName: String
        switch resolvedLevel {
        case .off:    resolvedLevelName = "Off (0)"
        case .safe:   resolvedLevelName = "Safe (1)"
        case .low:    resolvedLevelName = "Low (2)"
        case .medium: resolvedLevelName = "Medium (3)"
        case .high:   resolvedLevelName = "High (4)"
        case .ultra:  resolvedLevelName = "Ultra (5)"
        case .auto:   resolvedLevelName = "Unknown"
        }

        let glOverride = getPrefObject("zink.gl_override") as? String
        let glVer = (glOverride != nil && !glOverride!.isEmpty && glOverride! != "0")
            ? glOverride! : "4.1 (from level)"

        let glThread = getPrefObject("zink.enable_gl_thread")
        let glThreadStr = glThread != nil ? (prefBoolValue(glThread) ? "YES" : "NO") : "YES"

        let cacheSize = getPrefObject("zink.glsl_cache_size")
        let cacheStr = String(format: "%ld MB",
                              ame_mesa_cache_size_mb(cacheSize != nil ? prefIntegerValue(cacheSize) : 0))

        let apiFeatures = getPrefObject("zink.api_features")
        let apiStr: String
        if apiFeatures != nil {
            let apiVal = prefIntegerValue(apiFeatures)
            switch apiVal {
            case 0: apiStr = "Minimal"
            case 1: apiStr = "Basic"
            case 2: apiStr = "Standard"
            case 3: apiStr = "Full"
            default: apiStr = "Full (default)"
            }
        } else {
            apiStr = "Full (default)"
        }

        let renderer = PLProfiles.resolveKey(forCurrentProfile: "renderer") ?? "(null)"

        return String(format:
            "[Zink Config]\n" +
            "Renderer: %@\n" +
            "GPU: %@ (recommended: %@)\n" +
            "Setting / Resolved: %@ / %@\n" +
            "GL: %@ / GL Thread: %@\n" +
            "Cache: %@ / API: %@",
            renderer, genName, deviceRecommendationString(),
            levelName, resolvedLevelName,
            glVer, glThreadStr,
            cacheStr, apiStr)
    }

    @objc(applyZinkEnvironmentFromPreferences)
    class func applyZinkEnvironmentFromPreferences() {
        let rawLevel = getPrefObject("zink.optimization_level")
        var level = ZinkOptimizationLevel.auto
        if rawLevel != nil {
            level = ZinkOptimizationLevel(rawValue: prefIntegerValue(rawLevel)) ?? .auto
            if level.rawValue < ZinkOptimizationLevel.off.rawValue
                || level.rawValue > ZinkOptimizationLevel.ultra.rawValue {
                level = .auto
            }
        }

        var resolvedLevel = level
        if resolvedLevel == .auto {
            resolvedLevel = recommendedOptimizationLevel()
        }

        applyZinkEnvironment(forOptimizationLevel: level)

        // Store active config for in-game display (available via System.getenv in Java)
        let summary = activeConfigSummary()
        setenv("ZINK_ACTIVE_CONFIG", summary, 1)
        NSLog("[ZinkConfig] %@", summary)

        if let verStr = getPrefObject("zink.gl_override") as? String {
            if verStr == "3.3" {
                setenv("MESA_GL_VERSION_OVERRIDE", "3.3", 1)
                setenv("MESA_GLSL_VERSION_OVERRIDE", "330", 1)
            } else if verStr == "4.0" {
                setenv("MESA_GL_VERSION_OVERRIDE", "4.0", 1)
                setenv("MESA_GLSL_VERSION_OVERRIDE", "400", 1)
            } else if verStr == "4.1" {
                setenv("MESA_GL_VERSION_OVERRIDE", "4.1", 1)
                setenv("MESA_GLSL_VERSION_OVERRIDE", "410", 1)
            }
        }

        let enableGLThread = getPrefObject("zink.enable_gl_thread")
        if enableGLThread != nil {
            setenv("mesa_glthread", prefBoolValue(enableGLThread) ? "true" : "false", 1)
        } else {
            // Disable glthread on A11 and older to reduce memory pressure
            let gen = deviceGPUGeneration()
            if gen.rawValue <= AppleGPUGeneration.a11.rawValue {
                setenv("mesa_glthread", "false", 1)
            }
        }

        // On A11 and older: disable MoltenVK command buffer prefilling to reduce GPU memory pressure
        let gen = deviceGPUGeneration()
        if gen.rawValue <= AppleGPUGeneration.a11.rawValue {
            setenv("MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS", "0", 0)
        }

        // A/B toggle (default off = current behaviour): lazy descriptors can cut
        // CPU overhead on some scenes and stutter on others; device-test it.
        if getPrefBool("video.zink_descriptors_lazy") {
            setenv("ZINK_DESCRIPTORS", "lazy", 1)
        } else {
            unsetenv("ZINK_DESCRIPTORS")
        }
        if let zinkDescriptors = getenv("ZINK_DESCRIPTORS") {
            NSLog("[FPS] ZINK_DESCRIPTORS=%s", zinkDescriptors)
        } else {
            NSLog("[FPS] ZINK_DESCRIPTORS=%s", ("(auto)" as NSString).utf8String)
        }

        // Shader disk cache in a versioned dir so a stale cache from an older
        // Mesa build cannot poison this one. Bump the suffix when Mesa changes.
        let docPaths = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true)
        var cacheDir: String? = nil
        if !docPaths.isEmpty {
            cacheDir = (docPaths[0] as NSString)
                .appendingPathComponent(".mesa_shader_cache/mesa25-v1")
            do {
                try FileManager.default.createDirectory(atPath: cacheDir!,
                                                        withIntermediateDirectories: true,
                                                        attributes: nil)
                setenv("MESA_SHADER_CACHE_DIR", cacheDir!, 1)
                setenv("MESA_GLSL_CACHE_DIR", cacheDir!, 1)
            } catch {
                // original only set the env vars when creation reported no error
            }
        }

        let cacheSize = getPrefObject("zink.glsl_cache_size")
        let cacheMB = ame_mesa_cache_size_mb(cacheSize != nil ? prefIntegerValue(cacheSize) : 0)
        setenv("MESA_GLSL_CACHE_MAX_SIZE", String(format: "%ld", cacheMB), 1)
        setenv("MESA_SHADER_CACHE_MAX_SIZE", String(format: "%ld", cacheMB), 1)
        setenv("MESA_SHADER_CACHE_DISABLE", "false", 1)
        NSLog("[FPS] mesa disk cache enabled dir=%@ max=%ldMB", cacheDir ?? "(unavailable)", cacheMB)

        let customAPIOverride = getPrefObject("zink.api_features")
        if customAPIOverride != nil {
            let apiVal = prefIntegerValue(customAPIOverride)
            let baseFeatures = supportedAPIFeatures()
            var enabledFeatures: ZinkAPIFeatures

            switch apiVal {
            case 0: // Minimal
                enabledFeatures = .textureAnisotropic
            case 1: // Basic
                enabledFeatures = [.textureAnisotropic,
                                   .tessellationShader,
                                   .geometryShader]
            case 2: // Standard
                enabledFeatures = baseFeatures.subtracting(.transformFeedback)
                if resolvedLevel.rawValue <= ZinkOptimizationLevel.low.rawValue {
                    enabledFeatures.subtract(.computeShader)
                }
                if resolvedLevel.rawValue <= ZinkOptimizationLevel.safe.rawValue {
                    enabledFeatures.subtract([.directStateAccess, .multiDrawIndirect])
                }
            default: // Full (3 and anything else, as in the original)
                enabledFeatures = baseFeatures.subtracting(.transformFeedback)
            }
            applyZinkAPIFeatureOverride(enabledFeatures)
        }
    }

    // Not in ZinkConfig.h, but it was a class method in the .m, so the
    // selector is kept for any dynamic caller.
    @objc(extensionDisableStringForLevel:)
    class func extensionDisableString(forLevel enabledFeatures: ZinkAPIFeatures) -> String {
        var disableExts: [String] = []

        // Force-enable GL_ARB_shader_draw_parameters (required by Minecraft 1.17+
        // rendering pipeline). Zink/Mesa 21.0.0 does not expose this extension by
        // default even when the underlying Vulkan/Metal supports it.
        disableExts.append("+GL_ARB_shader_draw_parameters")

        if !enabledFeatures.contains(.transformFeedback) {
            disableExts.append("-GL_ARB_transform_feedback")
            disableExts.append("-GL_ARB_transform_feedback2")
            disableExts.append("-GL_ARB_transform_feedback3")
            disableExts.append("-GL_NV_transform_feedback")
        }

        if !enabledFeatures.contains(.computeShader) {
            disableExts.append("-GL_ARB_compute_shader")
        }

        if !enabledFeatures.contains(.tessellationShader) {
            disableExts.append("-GL_ARB_tessellation_shader")
        }

        if !enabledFeatures.contains(.geometryShader) {
            disableExts.append("-GL_ARB_geometry_shader4")
        }

        if !enabledFeatures.contains(.multiDrawIndirect) {
            disableExts.append("-GL_ARB_multi_draw_indirect")
            disableExts.append("-GL_ARB_draw_indirect")
        }

        if !enabledFeatures.contains(.directStateAccess) {
            disableExts.append("-GL_ARB_direct_state_access")
        }

        if !enabledFeatures.contains(.textureAnisotropic) {
            disableExts.append("-GL_EXT_texture_filter_anisotropic")
        }

        return disableExts.joined(separator: " ")
    }

    // MARK: - Info Strings

    @objc(deviceRecommendationString)
    class func deviceRecommendationString() -> String {
        let rec = recommendedOptimizationLevel()

        let genName = deviceGPUGenerationName()
        let levelName: String
        switch rec {
        case .safe:   levelName = "Safe (1)"
        case .low:    levelName = "Low (2)"
        case .medium: levelName = "Medium (3)"
        case .high:   levelName = "High (4)"
        case .ultra:  levelName = "Ultra (5)"
        default:      levelName = "Auto"
        }

        return String(format: "%@ GPU → Recommended: %@", genName, levelName)
    }

    @objc(apiSupportSummaryForGPUGeneration:)
    class func apiSupportSummary(forGPUGeneration gen: AppleGPUGeneration) -> String {
        let features = supportedAPIFeatures(forGPUGeneration: gen)
        var summary = ""

        // The original printed the current device's generation name here,
        // not the passed-in gen; kept as-is.
        summary += String(format: "%@ GPU:\n", deviceGPUGenerationName())
        summary += String(format: "✓ Transform Feedback: %@\n",
            features.contains(.transformFeedback) ? "OFF (forced)" : "OFF (unsupported)")
        summary += String(format: "✓ Compute Shader: %@\n",
            features.contains(.computeShader) ? "ON" : "OFF")
        summary += String(format: "✓ Tessellation: %@\n",
            features.contains(.tessellationShader) ? "ON" : "OFF")
        summary += String(format: "✓ Multi Draw Indirect: %@\n",
            features.contains(.multiDrawIndirect) ? "ON" : "OFF")
        summary += String(format: "✓ Direct State Access: %@\n",
            features.contains(.directStateAccess) ? "ON" : "OFF")

        return summary
    }
}
