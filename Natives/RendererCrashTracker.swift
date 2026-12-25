//
//  RendererCrashTracker.swift
//  Amethyst-iOS
//
//  Swift conversion of RendererCrashTracker.h/.m. Same behaviour,
//  strings and constants; the Objective-C class name and selectors are
//  preserved via @objc.
//

import Foundation

private let kHealthFileName = "renderer_health.plist"
private let kRendererKey = "renderer"
private let kFailureCountKey = "pendingFailureCount"

@objc(RendererCrashTracker)
final class RendererCrashTracker: NSObject {

    private class func healthFilePath() -> String? {
        guard let home = getenv("AME_HOME"), home.pointee != 0 else { return nil }
        return (String(cString: home) as NSString)
            .appendingPathComponent(kHealthFileName)
    }

    private class func loadState() -> NSDictionary {
        guard let path = healthFilePath() else { return NSDictionary() }
        return NSDictionary(contentsOfFile: path) ?? NSDictionary()
    }

    private class func saveState(_ state: NSDictionary) {
        guard let path = healthFilePath() else { return }
        _ = state.write(toFile: path, atomically: true)
    }

    @objc(consecutiveFailuresForRenderer:)
    class func consecutiveFailures(forRenderer renderer: String?) -> UInt {
        guard let renderer = renderer else { return 0 }
        let state = loadState()
        let trackedRenderer = state[kRendererKey] as? String
        if trackedRenderer != renderer {
            return 0
        }
        let count = state[kFailureCountKey] as? NSNumber
        return count?.uintValue ?? 0
    }

    @objc(recordLaunchAttemptForRenderer:)
    class func recordLaunchAttempt(forRenderer renderer: String?) {
        guard let renderer = renderer else { return }
        let state = loadState()
        let trackedRenderer = state[kRendererKey] as? String
        var currentCount: UInt = 0
        if trackedRenderer == renderer {
            let count = state[kFailureCountKey] as? NSNumber
            currentCount = count?.uintValue ?? 0
        }
        saveState([
            kRendererKey: renderer,
            kFailureCountKey: NSNumber(value: currentCount + 1),
        ] as NSDictionary)
    }

    @objc(markLaunchStableForRenderer:)
    class func markLaunchStable(forRenderer renderer: String?) {
        guard let renderer = renderer else { return }
        let state = loadState()
        let trackedRenderer = state[kRendererKey] as? String
        // Only clear if this is still the same renderer that was recorded - this
        // stops a stale delayed block from an earlier launch clearing a count
        // that belongs to a renderer the user has since switched to.
        if trackedRenderer != renderer { return }
        saveState([
            kRendererKey: renderer,
            kFailureCountKey: NSNumber(value: 0),
        ] as NSDictionary)
    }
}
