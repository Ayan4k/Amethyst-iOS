//
//  PLPreferences.swift
//  Amethyst-iOS
//
//  Swift conversion of PLPreferences.h/.m. Same defaults, keys,
//  strings and behaviour; the Objective-C class name and selectors are
//  preserved via @objc.
//
//  Bridging header is assumed to expose utils.h (debugLogEnabled).
//  CONFIG_RELEASE (config.h macro) is wrapped as AMConfigRelease in
//  SwiftInterop.h/.m; RENDERER_NAME_VK_ZINK (renderer_info.h) and
//  realUIIdiom (UIKit+hook.h) are inlined at their macro values.
//

import Foundation
import UIKit

// NSDebugLog macro from utils.h: logs only when debugLogEnabled is set.
private func NSDebugLog(_ format: String, _ args: CVarArg...) {
    if debugLogEnabled {
        withVaList(args) { NSLogv(format, $0) }
    }
}

@objc(PLPreferences)
final class PLPreferences: NSObject {

    @objc var globalPath: String?
    @objc var instancePath: String?

    private var _globalPref: NSMutableDictionary?
    private var _instancePref: NSMutableDictionary?

    // The original custom setters ran every assigned dictionary through
    // setDefaultsForPref:global: before storing it.
    @objc var globalPref: NSMutableDictionary? {
        get { return _globalPref }
        set { _globalPref = setDefaultsForPref(newValue, global: true) }
    }

    @objc var instancePref: NSMutableDictionary? {
        get { return _instancePref }
        set { _instancePref = setDefaultsForPref(newValue, global: false) }
    }

    @objc class func defaultPrefForGlobal(_ global: Bool) -> NSMutableDictionary {
        // Preferences that can be isolated
        let defaults: NSMutableDictionary = [
            "general": NSMutableDictionary(dictionary: [
                "check_sha": true,
                "auto_resolve_dependencies": true,
                "cosmetica": true,
                "debug_logging": !AMConfigRelease,
            ]),
            "video": NSMutableDictionary(dictionary: [ // Video & Audio
                // RENDERER_NAME_VK_ZINK
                "renderer": "libOSMesa.8.dylib",
                "resolution": 100,
                "max_framerate": true,
                "dynamic_resolution": false,
                "dynamic_resolution_target": 60,
                "vsync": true,
                "frame_pacing": "stable",
                "zink_descriptors_lazy": false,
                "mvk_sync_submits_off": false,
                "performance_hud": false,
                "mobilegl_fast_shader_load": false,
                "mobilegl_buffer_compat": false,
                "mobilegl_relaxed": false,
                "moltenvk_fast_math": true,
                "moltenvk_argument_buffers": true,
                "moltenvk_smooth_scaling": false,
                "fullscreen_airplay": true,
                "silence_other_audio": false,
                "silence_with_switch": false,
                "allow_microphone": false,
            ]),
            "control": NSMutableDictionary(dictionary: [
                "default_ctrl": "default.json",
                "control_safe_area": NSStringFromUIEdgeInsets(getDefaultSafeArea()),
                "default_gamepad_ctrl": "default.json",
                "controller_type": "xbox",
                "hardware_hide": true,
                "recording_hide": true,
                "touch_input_mode": "auto",
                "touch_layout": "TouchController.json",
                "touch_shortcuts": true,
                "controller_navigation": true,
                "gesture_mouse": true,
                "gesture_hotbar": true,
                "disable_haptics": false,
                "slideable_hotbar": false,
                "press_duration": 400,
                "button_scale": 100,
                "mouse_scale": 100,
                "mouse_cursor": "arrow",
                "mouse_cursor_color": "white",
                "mouse_speed": 100,
                "virtmouse_enable": false,
                "gyroscope_enable": false,
                "gyroscope_invert_x_axis": false,
                "gyroscope_sensitivity": 100,
            ]),
            "java": NSMutableDictionary(dictionary: [
                "java_homes": NSMutableDictionary(dictionary: [
                    "0": NSMutableDictionary(dictionary: [
                        "1_16_5_older": "8",
                        "1_17_newer": "17",
                        "execute_jar": "8",
                    ]),
                    "8": "internal",
                    "17": "internal",
                    "21": "internal",
                    "25": "internal",
                ]),
                "java_args": "",
                "env_variables": "",
                "auto_ram": !getEntitlementValue("com.apple.private.memorystatus"),
                "allocated_memory": NSNumber(value: roundf(
                    Float(ProcessInfo.processInfo.physicalMemory / 1048576) * 0.25)),
            ]),
            "internal": NSMutableDictionary(dictionary: [
                "isolated": false,
                "latest_version": NSDictionary(),
            ]),
        ]

        if global {
            // Preferences that cannot be isolated
            let general: [String: Any] = [
                "game_directory": "default",
                "playtime": true,
                "world_backup_reminder": true,
                "prelaunch_check": true,
                // realUIIdiom
                "hidden_sidebar": UIDevice.current.userInterfaceIdiom == .phone,
                "appicon": "AppIcon-Light",
                // New users start on the Amethyst Geode built-in wallpaper
                // (Mohamed, 2026-12-19); the image is generated on first
                // launch. Existing preference files keep their own choice:
                // setDefaultsForPref: pre-fills the old no-background
                // values when these keys are missing from a saved file, so
                // nobody who removed their background gets it back.
                "custom_background": true,
                "background_blur": true,
                "custom_color": "",
                "christmas_theme": true,
                "theme_pack": "None",
                "appearance": "Auto",
                "animated_background": true,
                "tinted_glass": true,
                "battery_saver": true,
                "intro_animation": true,
                "ui_sounds": true,
                "haptics": true,
                "news_card": true,
                "news_dismissed_tag": "",
                "wallpaper_id": "amethyst_geode",
                "whats_new_seen_version": "",
                "storage_warning": true,
                "storage_warning_dismissed": "",
                "jit_setup": "",
            ]
            (defaults.object(forKey: "general") as? NSMutableDictionary)?
                .addEntries(from: general)

            (defaults.object(forKey: "java") as? NSMutableDictionary)?
                .setObject("", forKey: "manage_runtime" as NSString) // stub
            defaults.setObject(NSMutableDictionary(dictionary: [
                "method": "builtin",
                "force_script": false,
            ]), forKey: "jit" as NSString)
            defaults.setObject(NSMutableDictionary(dictionary: [
                "debug_always_attached_jit": false,
                "debug_skip_wait_jit": false,
                "debug_hide_home_indicator": false,
                // realUIIdiom
                "debug_ipad_ui": UIDevice.current.userInterfaceIdiom == .pad,
                "debug_auto_correction": true,
                "debug_show_layout_bounds": false,
                "debug_show_layout_overlap": false,
            ]), forKey: "debug" as NSString)
            defaults.setObject(NSMutableDictionary(dictionary: [
                "local_warn": true,
                "mem_warn": true,
                "auto_ram_warn": true,
                "limited_ram_warn": true,
            ]), forKey: "warnings" as NSString)
            // TODO: isolate this or add account picker into profile editor(?)
            let internalSection = defaults.object(forKey: "internal")
                as? NSMutableDictionary
            internalSection?.setObject("", forKey: "selected_account" as NSString)
            internalSection?.setObject("", forKey: "last_launch_profile" as NSString)
            internalSection?.setObject("", forKey: "last_launch_world" as NSString)
            internalSection?.setObject("", forKey: "last_launch_date" as NSString)
        }

        return defaults
    }

    @objc class func getPreference(_ key: String,
                                   from pref: NSDictionary) -> Any? {
        for section in pref.allValues {
            if let section = section as? NSDictionary,
               let value = section.object(forKey: key) {
                return value
            }
        }
        return nil
    }

    @objc class func getOldLayoutPreference(_ key: String,
                                            from pref: NSDictionary) -> Any? {
        // Find preference in the root dictionary first
        if let value = pref.object(forKey: key) {
            return value
        }
        // Find preference in subdictionaries
        let value = getPreference(key, from: pref)
        if value == nil {
            NSLog("[PLPreferences] Migrator could not find preference %@", key)
        }
        return value
    }

    @objc(initWithGlobalPath:)
    convenience init(globalPath path: String) {
        self.init()
        globalPath = path
        globalPref = NSMutableDictionary(contentsOfFile: path)
        saveGlobalPref()
    }

    @objc(initWithAutomaticMigrator)
    convenience init(automaticMigrator: Bool = true) {
        self.init()
        let ameHome = getenv("AME_HOME").map { String(cString: $0) } ?? "(null)"
        globalPath = (ameHome as NSString)
            .appendingPathComponent("launcher_preferences_v2.plist")
        let pref = NSMutableDictionary(contentsOfFile: globalPath!)

        let oldPath = (ameHome as NSString)
            .appendingPathComponent("launcher_preferences.plist")
        let oldPref = NSMutableDictionary(contentsOfFile: oldPath)

        if pref != nil || oldPref?.object(forKey: "env_vars") == nil {
            // Initialize or load existing v2 layout
            globalPref = pref
        } else {
            NSDebugLog("[PLPreferences] Migrating to %@",
                       (globalPath! as NSString).lastPathComponent)
            // Perform migration from v1 layout
            globalPref = NSMutableDictionary()
            for case let section as String in globalPref?.allKeys ?? [] {
                let sectionDict = mutableSection(section, in: globalPref)
                for case let key as String in sectionDict?.allKeys ?? [] {
                    let value = PLPreferences.getOldLayoutPreference(
                        key, from: oldPref!)
                    if let value {
                        sectionDict?.setObject(value, forKey: key as NSString)
                    }
                }
            }
        }

        saveGlobalPref()
    }

    // Nested plist dictionaries can come back immutable; the original
    // mutated them in place. Swap in a mutable copy where needed so the
    // same writes land instead of raising.
    private func mutableSection(_ section: String,
                                in pref: NSMutableDictionary?)
        -> NSMutableDictionary? {
        guard let pref else { return nil }
        if let dict = pref.object(forKey: section) as? NSMutableDictionary {
            return dict
        }
        guard let dict = pref.object(forKey: section) as? NSDictionary
        else { return nil }
        let copy = NSMutableDictionary(dictionary: dict as [AnyHashable: Any])
        pref.setObject(copy, forKey: section as NSString)
        return copy
    }

    @objc func setDefaultsForPref(_ pref: NSMutableDictionary?,
                                  global: Bool) -> NSMutableDictionary {
        let defaults = PLPreferences.defaultPrefForGlobal(global)
        guard let pref else {
            NSLog("[PLPreferences] Initializing default values for %@ preferences",
                  global ? "global" : "isolated")
            return defaults
        }

        if global {
            // Amethyst Geode is the default wallpaper for new users only.
            // A saved preference file that predates these keys belongs to
            // an existing user who never picked a background, so keep the
            // old no-background values instead of filling in the new
            // defaults below.
            let general = mutableSection("general", in: pref)
                ?? NSMutableDictionary()
            if general.object(forKey: "custom_background") == nil {
                general.setObject(false, forKey: "custom_background" as NSString)
            }
            if general.object(forKey: "wallpaper_id") == nil {
                general.setObject("", forKey: "wallpaper_id" as NSString)
            }
            pref.setObject(general, forKey: "general" as NSString)
        }

        for case let section as String in defaults.allKeys {
            if pref.object(forKey: section) == nil {
                NSDebugLog("[PLPreferences] Set default values for section %@",
                           section)
                pref.setObject(defaults.object(forKey: section)!,
                               forKey: section as NSString)
                continue
            }
            let defaultSection = defaults.object(forKey: section)
                as? NSDictionary
            let prefSection = mutableSection(section, in: pref)
            for case let key as String in defaultSection?.allKeys ?? [] {
                if prefSection?.object(forKey: key) != nil { continue }
                let value = defaultSection?.object(forKey: key)
                NSDebugLog("[PLPreferences] Set default vaule: %@: %@",
                           key, value as? NSObject ?? "(null)" as NSString)
                if let value {
                    prefSection?.setObject(value, forKey: key as NSString)
                }
            }
        }
        if global {
            // External/wait JIT methods were removed; migrate any saved
            // selection to Built-in StikJIT, the only remaining method.
            let jit = mutableSection("jit", in: pref) ?? NSMutableDictionary()
            if (jit.object(forKey: "method") as? String) != "builtin" {
                jit.setObject("builtin", forKey: "method" as NSString)
                pref.setObject(jit, forKey: "jit" as NSString)
            }
            // Java 25 ships in the bundle for Minecraft 26.x; preferences written
            // before it existed have no java_homes entry for it.
            let java = mutableSection("java", in: pref)
            var javaHomes = java?.object(forKey: "java_homes")
                as? NSMutableDictionary
            if javaHomes == nil,
               let immutable = java?.object(forKey: "java_homes")
                as? NSDictionary {
                javaHomes = NSMutableDictionary(
                    dictionary: immutable as [AnyHashable: Any])
            }
            if let javaHomes, javaHomes.object(forKey: "25") == nil {
                javaHomes.setObject("internal", forKey: "25" as NSString)
                java?.setObject(javaHomes, forKey: "java_homes" as NSString)
                if let java {
                    pref.setObject(java, forKey: "java" as NSString)
                }
            }
        }
        return pref
    }

    @objc func toggleIsolationForced(_ force: Bool) {
        let loadedInstancePref = instancePath.flatMap {
            NSMutableDictionary(contentsOfFile: $0)
        }
        let isolated = ((loadedInstancePref?.object(forKey: "internal")
            as? NSDictionary)?.object(forKey: "isolated") as? NSNumber)?
            .boolValue ?? false
        if force || isolated {
            NSLog("[PLPreferences] Using isolated preferences from %@",
                  (instancePath as NSString?)?.resolvingSymlinksInPath
                    ?? "(null)")
            instancePref = loadedInstancePref
            if loadedInstancePref == nil {
                // Copy preferences from the global one
                for case let section as String in instancePref?.allKeys ?? [] {
                    let instanceSection = mutableSection(section,
                                                         in: instancePref)
                    let globalSection = globalPref?.object(forKey: section)
                        as? NSDictionary
                    for case let key as String
                        in instanceSection?.allKeys ?? [] {
                        // Assigning nil removed the key in the original.
                        if let value = globalSection?.object(forKey: key) {
                            instanceSection?.setObject(
                                value, forKey: key as NSString)
                        } else {
                            instanceSection?.removeObject(forKey: key)
                        }
                    }
                }
            }

            // Declare that itself is isolated
            mutableSection("internal", in: instancePref)?
                .setObject(true, forKey: "isolated" as NSString)

            saveInstancePref()
        } else if instancePref != nil {
            NSLog("[PLPreferences] Using global preferences")
            _instancePref = nil
        }
    }

    @objc func getObject(_ key: String) -> Any? {
        var value = instancePref?.value(forKeyPath: key)
        if value == nil {
            value = globalPref?.value(forKeyPath: key)
        }
        if value == nil {
            NSLog("[PLPreferences] Getter could not find preference %@", key)
        }
        return value
    }

    @objc func setObject(_ key: String, value: Any?) -> Bool {
        if instancePref?.value(forKeyPath: key) != nil {
            instancePref?.setValue(value, forKeyPath: key)
            saveInstancePref()
            return true
        } else if globalPref?.value(forKeyPath: key) != nil {
            globalPref?.setValue(value, forKey: key)
            saveGlobalPref()
            return true
        }
        NSLog("[PLPreferences] Setter could not find preference %@", key)
        return false
    }

    @objc func reset() {
        if instancePref != nil {
            if let instancePath {
                try? FileManager.default.removeItem(atPath: instancePath)
            }
            toggleIsolationForced(true)
            // Only reset isolated values
            return
        }

        globalPref = nil
        saveGlobalPref()
    }

    @objc func saveGlobalPref() {
        if let globalPath {
            globalPref?.write(toFile: globalPath, atomically: true)
        }
    }

    @objc func saveInstancePref() {
        if let instancePath {
            instancePref?.write(toFile: instancePath, atomically: true)
        }
    }
}
