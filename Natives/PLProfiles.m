#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "utils.h"

static PLProfiles* current;
NSNotificationName const PLProfilesDidChangeNotification = @"PLProfilesDidChange";

@interface PLProfiles()
- (void)adoptOrphanedModLoaderVersions;
@end

@implementation PLProfiles

+ (id)defaultProfiles {
    return @{
        @"profiles": @{
            @"(Default)": @{
                @"name": @"(Default)",
                @"lastVersionId": @"latest-release"
            }
        },
        @"selectedProfile": @"(Default)"
    }.mutableCopy;
}

+ (PLProfiles *)current {
    if (!current) {
        [self updateCurrent];
    }
    return current;
}

+ (void)updateCurrent {
    current = [[PLProfiles alloc] initWithCurrentInstance];
    [current adoptOrphanedModLoaderVersions];
    [NSNotificationCenter.defaultCenter postNotificationName:PLProfilesDidChangeNotification object:current];
}

+ (id)profile:(NSMutableDictionary *)profile resolveKey:(id)key {
    // a profile value that is not a dictionary (a stray string in launcher_profiles.json) used to
    // reach objectForKeyedSubscript on an NSString, so check the type before subscripting
    if (![profile isKindOfClass:NSDictionary.class]) {
        return nil;
    }
    NSString *value = profile[key];
    if (value.length > 0) {
        //NSDebugLog(@"[PLProfiles] Applying %@: \"%@\"", key, value);
        return value;
    }

    NSDictionary *valueDefaults = @{
        @"javaVersion": @"0",
        @"gameDir": @"."
    };
    if (valueDefaults[key]) {
        return valueDefaults[key];
    }

    NSDictionary *prefDefaults = @{
        @"defaultTouchCtrl": @"control.default_ctrl",
        @"defaultGamepadCtrl": @"control.default_gamepad_ctrl",
        @"javaArgs": @"java.java_args",
        @"renderer": @"video.renderer"
    };
    return getPrefObject(prefDefaults[key]);
}

+ (id)resolveKeyForCurrentProfile:(id)key {
    return [self profile:self.current.selectedProfile resolveKey:key];
}

- (id)initWithCurrentInstance {
    self = [super init];
    self.profilePath = [@(getenv("GAME_DIR")) stringByAppendingPathComponent:@"launcher_profiles.json"];
    self.profileDict = parseJSONFromFile(self.profilePath);
    if (self.profileDict[@"NSErrorObject"]) {
        self.profileDict = PLProfiles.defaultProfiles;
        [self save];
    }

    return self;
}

- (id)profiles {
    return self.profileDict[@"profiles"];
}

// The Forge and NeoForge installers only add their launcher profile in the last step of the
// install ("Injecting profile"), after the vanilla client, the mod loader libraries and the
// binary patchers. When that step never runs, the version is installed but no profile points at
// it, so it never shows up in the Profiles list. Adopt any installed Forge/NeoForge version that
// no profile references yet.
- (void)adoptOrphanedModLoaderVersions {
    if (![self.profileDict isKindOfClass:NSMutableDictionary.class]) {
        return;
    }
    NSMutableDictionary *profiles = self.profileDict[@"profiles"];
    if (![profiles isKindOfClass:NSMutableDictionary.class]) {
        return;
    }

    NSString *versionsPath = [@(getenv("GAME_DIR")) stringByAppendingPathComponent:@"versions"];
    NSArray<NSString *> *versionIds = [NSFileManager.defaultManager contentsOfDirectoryAtPath:versionsPath error:nil];
    NSArray *adopted = getPrefObject(@"internal.adopted_modloader_profiles");
    if (![adopted isKindOfClass:NSArray.class]) {
        adopted = @[];
    }
    NSMutableArray<NSString *> *adoptedIds = adopted.mutableCopy;
    BOOL didAdd = NO;

    for (NSString *versionId in versionIds) {
        if (![versionId.lowercaseString containsString:@"forge"]) {
            continue;
        }
        if ([adoptedIds containsObject:versionId]) {
            // Added here before, so the user deleted it on purpose. Do not bring it back.
            continue;
        }

        BOOL isProfiled = NO;
        for (id candidate in profiles.allValues) {
            if (![candidate isKindOfClass:NSDictionary.class]) {
                continue;
            }
            if ([candidate[@"lastVersionId"] isEqualToString:versionId]) {
                isProfiled = YES;
                break;
            }
        }
        if (isProfiled) {
            continue;
        }

        // A version directory without its json never finished installing, there is nothing to launch.
        NSString *versionJson = [[versionsPath stringByAppendingPathComponent:versionId]
            stringByAppendingPathComponent:[versionId stringByAppendingString:@".json"]];
        if (![NSFileManager.defaultManager fileExistsAtPath:versionJson]) {
            continue;
        }

        NSLog(@"[PLProfiles] Adding missing profile for installed version %@", versionId);
        profiles[versionId] = [@{
            @"name": versionId,
            @"type": @"custom",
            @"lastVersionId": versionId
        } mutableCopy];
        [adoptedIds addObject:versionId];
        didAdd = YES;
    }

    if (didAdd) {
        setPrefObject(@"internal.adopted_modloader_profiles", adoptedIds);
        [self save];
    }
}

- (id)selectedProfile {
    NSString *name = self.selectedProfileName;
    if (name.length == 0) {
        return nil;
    }
    return self.profiles[name];
}

- (NSString *)selectedProfileName {
    return (id)self.profileDict[@"selectedProfile"];
}

- (void)setSelectedProfileName:(NSString *)name {
    self.profileDict[@"selectedProfile"] = (id)name;
    [self save];
    [NSNotificationCenter.defaultCenter postNotificationName:PLProfilesDidChangeNotification object:self];
}

- (void)save {
    saveJSONToFile(self.profileDict, self.profilePath);
}

@end
