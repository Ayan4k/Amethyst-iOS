//
//  MinecraftOptionUtils.swift
//  Amethyst-iOS
//
//  Swift conversion of MinecraftOptionUtils.h/.m. Same behaviour,
//  strings and constants; the Objective-C class name and selectors are
//  preserved via @objc so JavaLauncher.m / input_bridge_v3.m keep
//  working against the generated Swift header.
//
//  Bridging header is assumed to expose environ.h (windowWidth,
//  windowHeight, guiScale globals).
//

import Foundation

@objc(MinecraftOptionUtils)
final class MinecraftOptionUtils: NSObject {

    @objc var optionsPath: String = ""

    private var lineList: NSMutableArray?

    @objc class func setupOptions(atGameDir gameDir: String) {
        setupOptions(atGameDir: gameDir, graphicsBackend: nil)
    }

    @objc class func setupOptions(atGameDir gameDir: String,
                                  graphicsBackend: String?) {
        assert(windowWidth > 0 && windowHeight > 0,
               "called before setting windowWidth/windowHeight?")
        let options = MinecraftOptionUtils.sharedInstance()
        options.optionsPath = (gameDir as NSString)
            .appendingPathComponent("options.txt")
        // initial gui scale, also implicitly calls load
        options.updateMCGuiScale()
        options.setKey("fullscreen", value: "false")
        // The original passed @(windowWidth)/@(windowHeight) NSNumbers
        // through the NSString* parameter; "%@:%@" printed the number.
        options.setKey("overrideWidth", value: "\(windowWidth)")
        options.setKey("overrideHeight", value: "\(windowHeight)")
        if let graphicsBackend, !graphicsBackend.isEmpty {
            // only on first creation of options.txt, never overwrite what the player or a mod (MetalUniversal) set (#44)
            options.setDefaultForKey("preferredGraphicsBackend",
                                     value: "\"\(graphicsBackend)\"")
        }
        // Default settings for performance
        options.setDefaultForKey("mipmapLevels", value: "0")
        options.setDefaultForKey("particles", value: "1")
        options.setDefaultForKey("renderDistance", value: "2")
        options.setDefaultForKey("simulationDistance", value: "5")
        // Lighter defaults for fresh options.txt only; existing players keep theirs.
        options.setDefaultForKey("graphicsMode", value: "0") // fast
        // Let Minecraft choose its cloud quality on Metal. Never override a saved choice.
        if getenv("AME_METALLUM") == nil {
            options.setDefaultForKey("renderClouds", value: "\"false\"")
        }
        options.setDefaultForKey("entityShadows", value: "false")
        options.setDefaultForKey("biomeBlendRadius", value: "0")
        options.setDefaultForKey("entityDistanceScaling", value: "0.5")
        options.setDefaultForKey("enableVsync", value: "true")
        options.save()
    }

    @objc class func sharedInstance() -> MinecraftOptionUtils {
        return shared
    }

    private static let shared = MinecraftOptionUtils()

    // Declared in the original header but never implemented in the .m;
    // implemented here as the header promised (set path, then load).
    @objc func loadFromPath(_ optionsPath: String) {
        self.optionsPath = optionsPath
        load()
    }

    @objc func load() {
        assert(!optionsPath.isEmpty, "optionsPath is not set")
        lineList = NSMutableArray()

        do {
            let contents = try String(contentsOfFile: optionsPath,
                                      encoding: .utf8)
            lineList = NSMutableArray(array: contents.components(
                separatedBy: CharacterSet.newlines))
        } catch {
            NSLog("Could not load options.txt: %@", error as NSError)
            return
        }
    }

    @objc func ensureLoaded() {
        assert(lineList != nil, "Unitialized MinecraftOptionUtils")
    }

    @objc func setKey(_ key: String, value: String) {
        ensureLoaded()

        let prefix = key + ":"

        for i in 0..<(lineList?.count ?? 0) {
            let line = lineList![i] as! String

            if line.hasPrefix(prefix) {
                lineList![i] = "\(key):\(value)"
                return
            }
        }

        lineList?.add("\(key):\(value)")
    }

    @objc func setDefaultForKey(_ key: String, value: String) {
        if getValueForKey(key) == nil {
            lineList?.add("\(key):\(value)")
        }
    }

    @objc func getValueForKey(_ key: String) -> String? {
        ensureLoaded()

        let prefix = key + ":"

        for case let line as String in lineList ?? [] {
            if line.hasPrefix(prefix) {
                if let range = line.range(of: ":") {
                    return String(line[range.upperBound...])
                }
            }
        }

        return nil
    }

    @objc func removeValueForKey(_ key: String) {
        ensureLoaded()

        let prefix = key + ":"

        let indexes = lineList?.indexesOfObjects(passingTest: { obj, _, _ in
            return (obj as? String)?.hasPrefix(prefix) ?? false
        })

        if let indexes, indexes.count > 0 {
            lineList?.removeObjects(at: indexes)
        }
    }

    @objc func updateMCGuiScale() {
        load()
        guiScale = Int32((getValueForKey("guiScale") as NSString?)?.intValue ?? 0)
        //guiScale = (str == null ? 0 :Integer.parseInt(str));

        let scale = max(min(windowWidth / 320, windowHeight / 240), 1)
        if scale < guiScale || guiScale == 0 {
            guiScale = scale
        }
    }

    @objc func save() {
        ensureLoaded()

        if optionsPath.isEmpty {
            NSLog("Could not save options.txt: optionsPath is not set")
            return
        }

        let result = (lineList as? [String] ?? []).joined(separator: "\n")

        do {
            try result.write(toFile: optionsPath, atomically: true,
                             encoding: .utf8)
        } catch {
            NSLog("Could not save options.txt: %@", error as NSError)
        }

        lineList = nil
    }
}
