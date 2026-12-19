#import "LauncherPreferences.h"
#import "PLPreferences.h"
#import "UIKit+hook.h"
#import "config.h"
#import "utils.h"
#import "renderer_info.h"

@interface PLPreferences()
@end

@implementation PLPreferences

+ (id)defaultPrefForGlobal:(BOOL)global {
    // Preferences that can be isolated
    NSMutableDictionary<NSString *, NSMutableDictionary *> *defaults = @{
        @"general": @{
            @"check_sha": @YES,
            @"auto_resolve_dependencies": @YES,
            @"cosmetica": @YES,
            @"debug_logging": @(!CONFIG_RELEASE),
        }.mutableCopy,
        @"video": @{ // Video & Audio
            @"renderer": @RENDERER_NAME_VK_ZINK,
            @"resolution": @(100),
            @"max_framerate": @YES,
            @"dynamic_resolution": @NO,
            @"dynamic_resolution_target": @(60),
            @"vsync": @YES,
            @"frame_pacing": @"stable",
            @"zink_descriptors_lazy": @NO,
            @"mvk_sync_submits_off": @NO,
            @"performance_hud": @NO,
            @"mobilegl_fast_shader_load": @NO,
            @"mobilegl_buffer_compat": @NO,
            @"mobilegl_relaxed": @NO,
            @"moltenvk_fast_math": @YES,
            @"moltenvk_argument_buffers": @YES,
            @"moltenvk_smooth_scaling": @NO,
            @"fullscreen_airplay": @YES,
            @"silence_other_audio": @NO,
            @"silence_with_switch": @NO,
            @"allow_microphone": @NO
        }.mutableCopy,
        @"control": @{
            @"default_ctrl": @"default.json",
            @"control_safe_area": UIApplication.sharedApplication ? NSStringFromUIEdgeInsets(getDefaultSafeArea()) : @"",
            @"default_gamepad_ctrl": @"default.json",
            @"controller_type": @"xbox",
            @"hardware_hide": @YES,
            @"recording_hide": @YES,
            @"touch_input_mode": @"auto",
            @"touch_layout": @"TouchController.json",
            @"touch_shortcuts": @YES,
            @"controller_navigation": @YES,
            @"gesture_mouse": @YES,
            @"gesture_hotbar": @YES,
            @"disable_haptics": @NO,
            @"slideable_hotbar": @NO,
            @"press_duration": @(400),
            @"button_scale": @(100),
            @"mouse_scale": @(100),
            @"mouse_cursor": @"arrow",
            @"mouse_cursor_color": @"white",
            @"mouse_speed": @(100),
            @"virtmouse_enable": @NO,
            @"gyroscope_enable": @NO,
            @"gyroscope_invert_x_axis": @NO,
            @"gyroscope_sensitivity": @(100)
        }.mutableCopy,
        @"java": @{
            @"java_homes": @{
                @"0": @{
                    @"1_16_5_older": @"8",
                    @"1_17_newer": @"17",
                    @"execute_jar": @"8"
                }.mutableCopy,
                @"8": @"internal",
                @"17": @"internal",
                @"21": @"internal",
                @"25": @"internal"
            }.mutableCopy,
            @"java_args": @"",
            @"env_variables": @"",
            @"auto_ram": @(!getEntitlementValue(@"com.apple.private.memorystatus")),
            @"allocated_memory": [NSNumber numberWithFloat:roundf((NSProcessInfo.processInfo.physicalMemory / 1048576) * 0.25)]
        }.mutableCopy,
        @"internal": @{
            @"isolated": @NO,
            @"latest_version": [NSDictionary new]
        }.mutableCopy
    }.mutableCopy;

    if (global) {
        // Preferences that cannot be isolated
        NSDictionary *general = @{
            @"game_directory": @"default",
            @"playtime": @YES,
            @"world_backup_reminder": @YES,
            @"prelaunch_check": @YES,
            @"hidden_sidebar": @(realUIIdiom == UIUserInterfaceIdiomPhone),
            @"appicon": @"AppIcon-Light",
            // New users start on the Amethyst Geode built-in wallpaper
            // (Mohamed, 2026-12-19); the image is generated on first
            // launch. Existing preference files keep their own choice:
            // setDefaultsForPref: pre-fills the old no-background
            // values when these keys are missing from a saved file, so
            // nobody who removed their background gets it back.
            @"custom_background": @YES,
            @"background_blur": @YES,
            @"custom_color": @"",
            @"christmas_theme": @YES,
            @"theme_pack": @"None",
            @"appearance": @"Auto",
            @"animated_background": @YES,
            @"tinted_glass": @YES,
            @"battery_saver": @YES,
            @"intro_animation": @YES,
            @"ui_sounds": @YES,
            @"haptics": @YES,
            @"news_card": @YES,
            @"news_dismissed_tag": @"",
            @"wallpaper_id": @"amethyst_geode",
            @"whats_new_seen_version": @"",
            @"storage_warning": @YES,
            @"storage_warning_dismissed": @"",
            @"jit_setup": @""
        };
        [defaults[@"general"] addEntriesFromDictionary:general];

        defaults[@"java"][@"manage_runtime"] = @""; // stub
        defaults[@"jit"] = @{
            @"method": @"builtin",
            @"force_script": @NO
        }.mutableCopy;
        defaults[@"debug"] = @{
            @"debug_always_attached_jit": @NO,
            @"debug_skip_wait_jit": @NO,
            @"debug_hide_home_indicator": @NO,
            @"debug_ipad_ui": @(realUIIdiom == UIUserInterfaceIdiomPad),
            @"debug_auto_correction": @YES,
            @"debug_show_layout_bounds": @NO,
            @"debug_show_layout_overlap": @NO
        }.mutableCopy;
        defaults[@"warnings"] = @{
            @"local_warn": @YES,
            @"mem_warn": @YES,
            @"auto_ram_warn": @YES,
            @"limited_ram_warn": @YES
        }.mutableCopy;
        // TODO: isolate this or add account picker into profile editor(?)
        defaults[@"internal"][@"selected_account"] = @"";
        defaults[@"internal"][@"last_launch_profile"] = @"";
        defaults[@"internal"][@"last_launch_world"] = @"";
        defaults[@"internal"][@"last_launch_date"] = @"";
    }

    return defaults;
}

+ (id)getPreference:(NSString *)key from:(NSDictionary *)pref {
    for (NSDictionary *section in pref.allValues) {
        if ([section isKindOfClass:NSDictionary.class] && section[key]) {
            return section[key];
        }
    }
    return nil;
}

+ (id)getOldLayoutPreference:(NSString *)key from:(NSDictionary *)pref {
    // Find preference in the root dictionary first
    if (pref[key]) {
        return pref[key];
    }
    // Find preference in subdictionaries
    id value = [self getPreference:key from:pref];
    if (!value) {
        NSLog(@"[PLPreferences] Migrator could not find preference %@", key);
    }
    return value;
}

- (id)initWithGlobalPath:(NSString *)path {
    self = [super init];
    self.globalPath = path;
    self.globalPref = [NSMutableDictionary dictionaryWithContentsOfFile:path];
    [self saveGlobalPref];
    return self;
}

- (id)initWithAutomaticMigrator {
    self = [super init];
    self.globalPath = [@(getenv("AME_HOME")) stringByAppendingPathComponent:@"launcher_preferences_v2.plist"];
    NSMutableDictionary *pref = [NSMutableDictionary dictionaryWithContentsOfFile:self.globalPath];

    NSString *oldPath = [@(getenv("AME_HOME")) stringByAppendingPathComponent:@"launcher_preferences.plist"];
    NSMutableDictionary *oldPref = [NSMutableDictionary dictionaryWithContentsOfFile:oldPath];

    if (pref || !oldPref[@"env_vars"]) {
        // Initialize or load existing v2 layout
        self.globalPref = pref;
    } else {
        NSDebugLog(@"[PLPreferences] Migrating to %@", self.globalPath.lastPathComponent);
        // Perform migration from v1 layout
        self.globalPref = [NSMutableDictionary new];
        for (NSString *section in self.globalPref.allKeys) {
            for (NSString *key in self.globalPref[section].allKeys) {
                id value = [PLPreferences getOldLayoutPreference:key from:oldPref];
                if (value) {
                    self.globalPref[section][key] = value;
                }
            }
        }
    }

    [self saveGlobalPref];
    return self;
}

- (id)setDefaultsForPref:(NSMutableDictionary *)pref global:(BOOL)global {
    NSMutableDictionary<NSString *, NSMutableDictionary *> *defaults = [PLPreferences defaultPrefForGlobal:global];
    if (!pref) {
        NSLog(@"[PLPreferences] Initializing default values for %@ preferences", global ? @"global" : @"isolated");
        return defaults;
    }

    if (global) {
        // Amethyst Geode is the default wallpaper for new users only.
        // A saved preference file that predates these keys belongs to
        // an existing user who never picked a background, so keep the
        // old no-background values instead of filling in the new
        // defaults below.
        NSMutableDictionary *general = [pref[@"general"] mutableCopy];
        if (!general) {
            general = [NSMutableDictionary new];
        }
        if (!general[@"custom_background"]) {
            general[@"custom_background"] = @NO;
        }
        if (!general[@"wallpaper_id"]) {
            general[@"wallpaper_id"] = @"";
        }
        pref[@"general"] = general;
    }

    for (NSString *section in defaults.allKeys) {
        if (!pref[section]) {
            NSDebugLog(@"[PLPreferences] Set default values for section %@", section);
            pref[section] = defaults[section];
            continue;
        }
        for (NSString *key in defaults[section].allKeys) {
            if (pref[section][key]) continue;
            id value = defaults[section][key];
            NSDebugLog(@"[PLPreferences] Set default vaule: %@: %@", key, value);
            pref[section][key] = value;
        }
    }
    if (global) {
        // External/wait JIT methods were removed; migrate any saved
        // selection to Built-in StikJIT, the only remaining method.
        NSMutableDictionary *jit = [pref[@"jit"] mutableCopy] ?: [NSMutableDictionary new];
        if (![jit[@"method"] isEqual:@"builtin"]) {
            jit[@"method"] = @"builtin";
            pref[@"jit"] = jit;
        }
        // Java 25 ships in the bundle for Minecraft 26.x; preferences written
        // before it existed have no java_homes entry for it.
        NSMutableDictionary *java = [pref[@"java"] mutableCopy];
        NSMutableDictionary *javaHomes = [java[@"java_homes"] mutableCopy];
        if (javaHomes && !javaHomes[@"25"]) {
            javaHomes[@"25"] = @"internal";
            java[@"java_homes"] = javaHomes;
            pref[@"java"] = java;
        }
    }
    return pref;
}

- (void)setGlobalPref:(NSMutableDictionary *)pref {
    _globalPref = [self setDefaultsForPref:pref global:YES];
}

- (void)setInstancePref:(NSMutableDictionary *)pref {
    _instancePref = [self setDefaultsForPref:pref global:NO];
}

- (void)toggleIsolationForced:(BOOL)force {
    NSMutableDictionary *instancePref = [NSMutableDictionary dictionaryWithContentsOfFile:self.instancePath];
    if (force || [instancePref[@"internal"][@"isolated"] boolValue]) {
        NSLog(@"[PLPreferences] Using isolated preferences from %@", self.instancePath.stringByResolvingSymlinksInPath);
        self.instancePref = instancePref;
        if (!instancePref) {
            // Copy preferences from the global one
            for (NSString *section in self.instancePref) {
                for (NSString *key in self.instancePref[section].allKeys) {
                    self.instancePref[section][key] = self.globalPref[section][key];
                }
            }
        }

        // Declare that itself is isolated
        self.instancePref[@"internal"][@"isolated"] = @YES;

        [self saveInstancePref];
    } else if (self.instancePref) {
        NSLog(@"[PLPreferences] Using global preferences");
        _instancePref = nil;
    }
}

- (id)getObject:(NSString *)key {
    id value = [self.instancePref valueForKeyPath:key];
    if (!value) {
        value = [self.globalPref valueForKeyPath:key];
    }
    if (!value) {
        NSLog(@"[PLPreferences] Getter could not find preference %@", key);
    }
    return value;
}

- (BOOL)setObject:(NSString *)key value:(id)value {
    if ([self.instancePref valueForKeyPath:key]) {
        [self.instancePref setValue:value forKeyPath:key];
        [self saveInstancePref];
        return YES;
    } else if ([self.globalPref valueForKeyPath:key]) {
        [self.globalPref setValue:value forKeyPath:key];
        [self saveGlobalPref];
        return YES;
    }
    NSLog(@"[PLPreferences] Setter could not find preference %@", key);
    return NO;
}

- (void)reset {
    if (self.instancePref) {
        [NSFileManager.defaultManager removeItemAtPath:self.instancePath error:nil];
        [self toggleIsolationForced:YES];
        // Only reset isolated values
        return;
    }

    self.globalPref = nil;
    [self saveGlobalPref];
}

- (void)saveGlobalPref {
    [self.globalPref writeToFile:self.globalPath atomically:YES];
}

- (void)saveInstancePref {
    [self.instancePref writeToFile:self.instancePath atomically:YES];
}

@end
