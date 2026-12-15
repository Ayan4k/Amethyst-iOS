#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "utils.h"

static PLProfiles* current;
NSNotificationName const PLProfilesDidChangeNotification = @"PLProfilesDidChange";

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
    // the launcher profiles file is the only source of profiles: the Forge and NeoForge
    // installers write their own entry in their last step, the same way a Fabric install ends up
    // with one, so reading it here is all that is needed. the adoption pass that used to run here
    // only papered over the installer never starting (it crashed in launchJVM before the JVM ran).
    current = [[PLProfiles alloc] initWithCurrentInstance];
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
