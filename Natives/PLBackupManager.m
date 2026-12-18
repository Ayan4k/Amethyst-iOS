#import "PLBackupManager.h"

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "ios_uikit_bridge.h"
#import "installer/modpack/InstalledModsManager.h"
#import "utils.h"

// One JSON file per export. The format marker inside the file (not the file
// name) decides what an import does, so renaming a file cannot turn a shared
// profile into a full restore or the other way round.
static NSString *const PLBackupFormat = @"amethyst-backup";
static NSString *const PLProfileFormat = @"amethyst-profile";
static const NSInteger PLBackupFormatVersion = 1;
// Settings + profiles are small; anything bigger is not one of our files
// (a custom profile icon data URI is the largest legitimate value).
static const unsigned long long PLBackupMaxImportBytes = 10ULL * 1024 * 1024;
static const NSUInteger PLBackupMaxStringLength = 2 * 1024 * 1024;

static NSString *const PLWorldReminderLastShownKey = @"amethyst.worldBackup.lastReminder";
static NSString *const PLWorldReminderLastBackupKey = @"amethyst.worldBackup.lastBackup";
static const NSTimeInterval PLWorldReminderInterval = 7 * 24 * 60 * 60;
static const NSTimeInterval PLWorldReminderSnooze = 3 * 24 * 60 * 60;
static const NSTimeInterval PLWorldReminderRecentPlay = 14 * 24 * 60 * 60;

static NSString *PLString(id value) {
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static NSError *PLBackupError(NSString *message) {
    return [NSError errorWithDomain:@"PLBackupManager" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @""}];
}

static NSString *PLAMEHome(void) {
    const char *home = getenv("AME_HOME");
    return home ? @(home) : nil;
}

static NSString *PLGameDir(void) {
    const char *dir = getenv("GAME_DIR");
    return dir ? @(dir) : nil;
}

static NSString *PLGlobalPreferencesPath(void) {
    return [PLAMEHome() stringByAppendingPathComponent:@"launcher_preferences_v2.plist"];
}

static NSString *PLInstancePreferencesPath(void) {
    return [PLGameDir() stringByAppendingPathComponent:@"launcher_preferences.plist"];
}

static NSString *PLProfilesPath(void) {
    return PLProfiles.current.profilePath
        ?: [PLGameDir() stringByAppendingPathComponent:@"launcher_profiles.json"];
}

static NSString *PLDateStamp(NSDate *date) {
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd-HHmm";
    return [formatter stringFromDate:date];
}

static NSString *PLISODate(NSDate *date) {
    NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
    return [formatter stringFromDate:date];
}

// A profile's game folder: GAME_DIR/<gameDir>, "." (or empty) is GAME_DIR
// itself. Imported gameDir values are sanitised before they ever reach here.
static NSString *PLProfileGamePath(NSDictionary *profile) {
    NSString *root = PLProfilesPath().stringByDeletingLastPathComponent;
    NSString *gameDir = PLString(profile[@"gameDir"]);
    if (gameDir.length == 0) gameDir = @".";
    return [root stringByAppendingPathComponent:gameDir].stringByStandardizingPath;
}

static UIViewController *PLTopViewController(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) { window = candidate; break; }
            if (!window) window = candidate;
        }
        if (window.isKeyWindow) break;
    }
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    return top;
}

static void PLPresentShareSheet(UIViewController *presenter, NSURL *file, UIView *sourceView) {
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[file] applicationActivities:nil];
    share.popoverPresentationController.sourceView = sourceView ?: presenter.view;
    share.popoverPresentationController.sourceRect =
        sourceView ? sourceView.bounds
                   : CGRectMake(CGRectGetMidX(presenter.view.bounds),
                                CGRectGetMidY(presenter.view.bounds), 1, 1);
    [presenter presentViewController:share animated:YES completion:nil];
}

static void PLShowError(NSError *error) {
    showDialog(localize(@"Error", nil),
               error.localizedDescription ?: localize(@"backup.error.generic", nil));
}

#pragma mark - JSON-safe conversion and validation

// Preferences live in a plist, which can hold NSData/NSDate. Convert those
// to tagged dictionaries so the backup stays plain JSON, and convert back
// on restore. Anything else unrecognised is dropped, never guessed at.
static id PLJSONSafeValue(id value, NSUInteger depth) {
    if (depth > 8) return nil;
    if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class]) {
        return value;
    }
    if ([value isKindOfClass:NSData.class]) {
        return @{@"__amethyst_data": [(NSData *)value base64EncodedStringWithOptions:0]};
    }
    if ([value isKindOfClass:NSDate.class]) {
        return @{@"__amethyst_date": PLISODate(value)};
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *result = [NSMutableArray arrayWithCapacity:[value count]];
        for (id item in value) {
            id converted = PLJSONSafeValue(item, depth + 1);
            if (converted) [result addObject:converted];
        }
        return result;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *result = [NSMutableDictionary dictionaryWithCapacity:[value count]];
        for (id key in value) {
            if (![key isKindOfClass:NSString.class]) continue;
            id converted = PLJSONSafeValue(value[key], depth + 1);
            if (converted) result[key] = converted;
        }
        return result;
    }
    return nil;
}

static id PLPlistValue(id value, NSUInteger depth) {
    if (depth > 8) return nil;
    if ([value isKindOfClass:NSString.class]) {
        return [(NSString *)value length] <= PLBackupMaxStringLength ? value : nil;
    }
    if ([value isKindOfClass:NSNumber.class]) return value;
    if ([value isKindOfClass:NSArray.class]) {
        if ([value count] > 10000) return nil;
        NSMutableArray *result = [NSMutableArray arrayWithCapacity:[value count]];
        for (id item in value) {
            id converted = PLPlistValue(item, depth + 1);
            if (!converted) return nil;
            [result addObject:converted];
        }
        return result;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        if ([value count] > 10000) return nil;
        NSString *data = PLString(value[@"__amethyst_data"]);
        if (data) {
            return [[NSData alloc] initWithBase64EncodedString:data
                                                       options:NSDataBase64DecodingIgnoreUnknownCharacters];
        }
        NSString *date = PLString(value[@"__amethyst_date"]);
        if (date) {
            return [[NSISO8601DateFormatter new] dateFromString:date];
        }
        NSMutableDictionary *result = [NSMutableDictionary dictionaryWithCapacity:[value count]];
        for (id key in value) {
            if (![key isKindOfClass:NSString.class] || [key length] > 256) return nil;
            id converted = PLPlistValue(value[key], depth + 1);
            if (!converted) return nil;
            result[key] = converted;
        }
        return result;
    }
    return nil;
}

// gameDir comes from the imported file, so it must never escape the game
// folder: relative paths only, no ".." or empty components, no backslashes.
static BOOL PLIsSafeRelativePath(NSString *path) {
    if (path.length == 0 || path.length > 512) return NO;
    if ([path hasPrefix:@"/"] || [path containsString:@"\\"] || [path containsString:@"\0"]) return NO;
    for (NSString *component in [path componentsSeparatedByString:@"/"]) {
        if ([component isEqualToString:@".."] || component.length == 0) return NO;
    }
    return YES;
}

// Returns a cleaned copy of one profile, or nil when it is not usable.
// Every value in launcher_profiles.json is a string; anything else is
// dropped rather than trusted, and playtime is personal, so it never
// travels in a shared profile.
static NSMutableDictionary *PLSanitisedProfile(id value, BOOL keepPlaytime) {
    if (![value isKindOfClass:NSDictionary.class]) return nil;
    NSMutableDictionary *profile = [NSMutableDictionary new];
    for (id key in value) {
        if (![key isKindOfClass:NSString.class] || [key length] > 128) continue;
        NSString *string = PLString(value[key]);
        if (!string || string.length > PLBackupMaxStringLength) continue;
        if (!keepPlaytime && ([key isEqualToString:@"playtimeSeconds"] ||
                              [key isEqualToString:@"playtimeEnabled"])) continue;
        profile[key] = string;
    }
    if (PLString(profile[@"name"]).length == 0) return nil;
    NSString *gameDir = PLString(profile[@"gameDir"]);
    if (gameDir.length && ![gameDir isEqualToString:@"."] && !PLIsSafeRelativePath(gameDir)) {
        profile[@"gameDir"] = @".";
    }
    return profile;
}

// Validates a whole launcher_profiles.json dictionary. Returns a cleaned,
// mutable copy, or nil with an error. Nothing is written by this function.
static NSMutableDictionary *PLValidatedProfiles(id value, NSError **error) {
    NSDictionary *root = [value isKindOfClass:NSDictionary.class] ? value : nil;
    NSDictionary *profiles = [root[@"profiles"] isKindOfClass:NSDictionary.class]
        ? root[@"profiles"] : nil;
    if (profiles.count == 0 || profiles.count > 500) {
        if (error) *error = PLBackupError(localize(@"backup.error.no_profiles", nil));
        return nil;
    }
    NSMutableDictionary *cleaned = [NSMutableDictionary new];
    for (id key in profiles) {
        NSString *name = PLString(key);
        if (name.length == 0 || name.length > 128) continue;
        NSMutableDictionary *profile = PLSanitisedProfile(profiles[key], YES);
        if (!profile) continue;
        profile[@"name"] = name;
        cleaned[name] = profile;
    }
    if (cleaned.count == 0) {
        if (error) *error = PLBackupError(localize(@"backup.error.no_profiles", nil));
        return nil;
    }
    NSMutableDictionary *result = [NSMutableDictionary new];
    result[@"profiles"] = cleaned;
    NSString *selected = PLString(root[@"selectedProfile"]);
    result[@"selectedProfile"] = cleaned[selected] ? selected
        : [cleaned.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)].firstObject;
    if ([root[@"profileOrder"] isKindOfClass:NSArray.class]) {
        NSMutableArray *order = [NSMutableArray new];
        for (id name in root[@"profileOrder"]) {
            if ([name isKindOfClass:NSString.class] && cleaned[name] &&
                ![order containsObject:name]) {
                [order addObject:name];
            }
        }
        if (order.count) result[@"profileOrder"] = order;
    }
    return result;
}

// Validates a preferences dictionary (section -> key -> value). Returns a
// plist-ready mutable copy, or nil with an error.
static NSMutableDictionary *PLValidatedPreferences(id value, NSError **error) {
    if (![value isKindOfClass:NSDictionary.class] || [value count] > 64) {
        if (error) *error = PLBackupError(localize(@"backup.error.bad_preferences", nil));
        return nil;
    }
    NSMutableDictionary *result = [NSMutableDictionary new];
    for (id section in value) {
        if (![section isKindOfClass:NSString.class] ||
            ![value[section] isKindOfClass:NSDictionary.class]) {
            if (error) *error = PLBackupError(localize(@"backup.error.bad_preferences", nil));
            return nil;
        }
        id converted = PLPlistValue(value[section], 0);
        if (![converted isKindOfClass:NSMutableDictionary.class]) {
            if (error) *error = PLBackupError(localize(@"backup.error.bad_preferences", nil));
            return nil;
        }
        result[section] = converted;
    }
    // Account selection and the cached latest-version lookup belong to this
    // device/install, not to a backup. The CurseForge API key is in the
    // Keychain and is never part of a backup at all.
    [result[@"internal"] removeObjectForKey:@"selected_account"];
    [result[@"internal"] removeObjectForKey:@"latest_version"];
    return result;
}

#pragma mark - Export

static NSURL *PLWriteExportFile(NSDictionary *payload, NSString *fileName, NSError **error) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload
                                                   options:NSJSONWritingPrettyPrinted |
                                                           NSJSONWritingSortedKeys
                                                     error:error];
    if (!data) return nil;
    NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:@"AmethystExports"];
    if (![NSFileManager.defaultManager createDirectoryAtPath:directory
                                 withIntermediateDirectories:YES attributes:nil error:error]) {
        return nil;
    }
    NSString *path = [directory stringByAppendingPathComponent:fileName];
    if (![data writeToFile:path options:NSDataWritingAtomic error:error]) return nil;
    return [NSURL fileURLWithPath:path];
}

static NSDictionary *PLExportHeader(NSString *format) {
    return @{
        @"format": format,
        @"formatVersion": @(PLBackupFormatVersion),
        @"exportedAt": PLISODate([NSDate date]),
        @"appVersion": NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"",
    };
}

static NSString *PLLoaderForVersionID(NSString *versionID) {
    NSString *lower = versionID.lowercaseString ?: @"";
    if ([lower containsString:@"fabric"]) return @"fabric";
    if ([lower containsString:@"quilt"]) return @"quilt";
    if ([lower containsString:@"neoforge"]) return @"neoforge";
    if ([lower containsString:@"forge"]) return @"forge";
    if ([lower containsString:@"liteloader"]) return @"liteloader";
    return @"vanilla";
}

// Best-effort Minecraft version from a version id such as
// "fabric-loader-0.16.9-1.21.1" or "1.12.2-forge-14.23.5.2860". The full
// lastVersionId is exported as well, so nothing depends on this guess.
static NSString *PLGameVersionForVersionID(NSString *versionID) {
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:@"\\b(\\d+\\.\\d+(?:\\.\\d+)?)\\b" options:0 error:nil];
    NSArray<NSTextCheckingResult *> *matches =
        [regex matchesInString:versionID ?: @"" options:0
                         range:NSMakeRange(0, versionID.length)];
    // Loader ids put the game version last; Forge ids put it first.
    BOOL loaderFirst = [PLLoaderForVersionID(versionID) isEqualToString:@"fabric"] ||
                       [PLLoaderForVersionID(versionID) isEqualToString:@"quilt"];
    NSTextCheckingResult *match = loaderFirst ? matches.lastObject : matches.firstObject;
    return match ? [versionID substringWithRange:[match rangeAtIndex:1]] : @"";
}

// Mod list for a profile, from the installed-mods index (no network: a mod
// the launcher cannot identify is still listed by file name).
static NSArray<NSDictionary *> *PLModListForProfile(NSDictionary *profile) {
    NSString *modsDirectory = [PLProfileGamePath(profile) stringByAppendingPathComponent:@"mods"];
    NSError *error;
    NSArray<NSDictionary *> *entries =
        [InstalledModsManager entriesInDirectory:modsDirectory identify:NO error:&error];
    if (!entries) {
        NSLog(@"[Backup] Could not list mods in %@: %@", modsDirectory, error);
        return @[];
    }
    NSMutableArray *mods = [NSMutableArray arrayWithCapacity:entries.count];
    for (NSDictionary *entry in entries) {
        NSDictionary *version = [entry[@"version"] isKindOfClass:NSDictionary.class]
            ? entry[@"version"] : @{};
        NSDictionary *project = [entry[@"project"] isKindOfClass:NSDictionary.class]
            ? entry[@"project"] : @{};
        NSMutableDictionary *mod = [NSMutableDictionary new];
        mod[@"filename"] = PLString(entry[@"filename"]) ?: @"";
        mod[@"enabled"] = @([entry[@"enabled"] boolValue]);
        mod[@"source"] = PLString(entry[@"provider"]) ?: @"";
        mod[@"name"] = PLString(project[@"title"]) ?: mod[@"filename"];
        mod[@"projectId"] = PLString(version[@"project_id"]) ?: PLString(project[@"id"]) ?: @"";
        mod[@"versionId"] = PLString(version[@"id"]) ?: @"";
        mod[@"version"] = PLString(version[@"version_number"]) ?: PLString(version[@"name"]) ?: @"";
        [mods addObject:mod];
    }
    return mods;
}

@interface PLBackupManager () <UIDocumentPickerDelegate>
@property(nonatomic, weak) UIViewController *importPresenter;
@property(nonatomic, copy) void (^importCompletion)(void);
@property(nonatomic) BOOL worldBackupCancelled;
@end

@implementation PLBackupManager

+ (instancetype)shared {
    static PLBackupManager *shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ shared = [PLBackupManager new]; });
    return shared;
}

+ (void)exportBackupFromViewController:(UIViewController *)presenter sourceView:(UIView *)sourceView {
    NSError *error;
    NSDictionary *globalPreferences =
        [NSDictionary dictionaryWithContentsOfFile:PLGlobalPreferencesPath()];
    if (!globalPreferences) {
        PLShowError(PLBackupError(localize(@"backup.error.no_preferences", nil)));
        return;
    }
    NSDictionary *profiles = PLValidatedProfiles(PLProfiles.current.profileDict, &error);
    if (!profiles) {
        PLShowError(error);
        return;
    }

    NSMutableDictionary *preferences = [NSMutableDictionary new];
    preferences[@"global"] = PLJSONSafeValue(globalPreferences, 0);
    NSDictionary *instancePreferences =
        [NSDictionary dictionaryWithContentsOfFile:PLInstancePreferencesPath()];
    if (instancePreferences) {
        preferences[@"instance"] = PLJSONSafeValue(instancePreferences, 0);
    }
    // Same exclusions as on restore, applied at export time too so the file
    // itself never carries them.
    [preferences[@"global"][@"internal"] removeObjectForKey:@"selected_account"];
    [preferences[@"global"][@"internal"] removeObjectForKey:@"latest_version"];

    NSMutableArray *metadata = [NSMutableArray new];
    for (NSString *name in [profiles[@"profiles"] allKeys]) {
        NSDictionary *profile = profiles[@"profiles"][name];
        [metadata addObject:@{
            @"name": name,
            @"lastVersionId": PLString(profile[@"lastVersionId"]) ?: @"",
            @"gameVersion": PLGameVersionForVersionID(profile[@"lastVersionId"]),
            @"loader": PLLoaderForVersionID(profile[@"lastVersionId"]),
            @"gameDir": PLString(profile[@"gameDir"]) ?: @".",
        }];
    }

    NSMutableDictionary *payload = PLExportHeader(PLBackupFormat).mutableCopy;
    payload[@"scope"] = @"Settings and profiles only. Worlds, mods, resource packs, "
                         "shader packs and game files are not included.";
    payload[@"preferences"] = preferences;
    payload[@"profiles"] = profiles;
    payload[@"profileMetadata"] = metadata;

    NSString *fileName = [NSString stringWithFormat:@"AmethystBackup-%@.json",
                          PLDateStamp([NSDate date])];
    NSURL *file = PLWriteExportFile(payload, fileName, &error);
    if (!file) {
        PLShowError(error);
        return;
    }
    NSLog(@"[Backup] Exported settings + %lu profiles to %@",
          (unsigned long)metadata.count, fileName);
    PLPresentShareSheet(presenter, file, sourceView);
}

+ (void)shareProfileNamed:(NSString *)name
       fromViewController:(UIViewController *)presenter
               sourceView:(UIView *)sourceView {
    NSDictionary *stored = PLProfiles.current.profiles[name];
    NSMutableDictionary *profile = PLSanitisedProfile(stored, NO);
    if (!profile) {
        PLShowError(PLBackupError(localize(@"backup.error.no_profiles", nil)));
        return;
    }
    profile[@"name"] = name;
    NSString *versionID = PLString(profile[@"lastVersionId"]) ?: @"";

    // Listing mods hashes every jar; keep it off the main thread.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSDictionary *> *mods = PLModListForProfile(stored);
        NSMutableDictionary *payload = PLExportHeader(PLProfileFormat).mutableCopy;
        payload[@"scope"] = @"One profile's settings and mod list only. Mod files, "
                             "worlds and game files are not included, and mods are "
                             "not downloaded automatically on import.";
        payload[@"profile"] = profile;
        payload[@"gameVersion"] = PLGameVersionForVersionID(versionID);
        payload[@"loader"] = PLLoaderForVersionID(versionID);
        payload[@"mods"] = mods;

        NSString *safeName = [[name componentsSeparatedByCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|"]]
            componentsJoinedByString:@"-"];
        NSString *fileName = [NSString stringWithFormat:@"%@.amethystprofile.json",
                              safeName.length ? safeName : @"profile"];
        NSError *error;
        NSURL *file = PLWriteExportFile(payload, fileName, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!file) {
                PLShowError(error);
                return;
            }
            NSLog(@"[Backup] Shared profile %@ with %lu mods listed",
                  name, (unsigned long)mods.count);
            PLPresentShareSheet(presenter, file, sourceView);
        });
    });
}

#pragma mark - Import

+ (void)importFromViewController:(UIViewController *)presenter
                      completion:(void (^)(void))completion {
    PLBackupManager *manager = PLBackupManager.shared;
    manager.importPresenter = presenter;
    manager.importCompletion = completion;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeJSON, UTTypeData] asCopy:YES];
    picker.delegate = manager;
    picker.allowsMultipleSelection = NO;
    [presenter presentViewController:picker animated:YES completion:nil];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.importCompletion = nil;
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    UIViewController *presenter = self.importPresenter ?: PLTopViewController();
    void (^completion)(void) = self.importCompletion;
    self.importCompletion = nil;

    // Parse and validate on a worker queue; nothing is written until the
    // user confirms, and a bad file only ever produces an error message.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error;
        NSDictionary *payload = [self validatedPayloadAtURL:url error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!payload) {
                PLShowError(error);
                if (completion) completion();
                return;
            }
            if ([payload[@"format"] isEqualToString:PLBackupFormat]) {
                [self confirmRestoreBackup:payload presenter:presenter completion:completion];
            } else {
                [self confirmImportProfile:payload presenter:presenter completion:completion];
            }
        });
    });
}

- (NSDictionary *)validatedPayloadAtURL:(NSURL *)url error:(NSError **)error {
    NSNumber *size;
    if (![url getResourceValue:&size forKey:NSURLFileSizeKey error:error]) return nil;
    if (size.unsignedLongLongValue > PLBackupMaxImportBytes) {
        if (error) *error = PLBackupError(localize(@"backup.error.too_large", nil));
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:error];
    if (!data) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        if (error && !*error) {
            *error = PLBackupError(localize(@"backup.error.not_backup", nil));
        }
        return nil;
    }
    NSDictionary *payload = parsed;
    NSString *format = PLString(payload[@"format"]);
    if (![format isEqualToString:PLBackupFormat] &&
        ![format isEqualToString:PLProfileFormat]) {
        if (error) *error = PLBackupError(localize(@"backup.error.not_backup", nil));
        return nil;
    }
    NSInteger version = [payload[@"formatVersion"] respondsToSelector:@selector(integerValue)]
        ? [payload[@"formatVersion"] integerValue] : 0;
    if (version < 1 || version > PLBackupFormatVersion) {
        if (error) *error = PLBackupError(localize(@"backup.error.newer_version", nil));
        return nil;
    }
    return payload;
}

#pragma mark Restore a full backup

- (void)confirmRestoreBackup:(NSDictionary *)payload
                   presenter:(UIViewController *)presenter
                  completion:(void (^)(void))completion {
    NSError *error;
    NSDictionary *preferences = [payload[@"preferences"] isKindOfClass:NSDictionary.class]
        ? payload[@"preferences"] : nil;
    NSMutableDictionary *globalPreferences =
        PLValidatedPreferences(preferences[@"global"], &error);
    NSMutableDictionary *profiles = globalPreferences
        ? PLValidatedProfiles(payload[@"profiles"], &error) : nil;
    NSMutableDictionary *instancePreferences = nil;
    if (profiles && preferences[@"instance"]) {
        instancePreferences = PLValidatedPreferences(preferences[@"instance"], &error);
        if (!instancePreferences) profiles = nil;
    }
    if (!profiles) {
        PLShowError(error);
        if (completion) completion();
        return;
    }

    NSString *message = [NSString stringWithFormat:localize(@"backup.restore.confirm", nil),
        (unsigned long)[profiles[@"profiles"] count],
        PLString(payload[@"exportedAt"]) ?: @"?"];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"backup.restore.title", nil)
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) {
        if (completion) completion();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"backup.restore.action", nil)
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        NSError *restoreError;
        BOOL restored = [self restoreGlobalPreferences:globalPreferences
                                 instancePreferences:instancePreferences
                                            profiles:profiles
                                               error:&restoreError];
        if (restored) {
            // Refresh everything that reads preferences/profiles so the
            // restored values are live without restarting the app.
            loadPreferences(NO);
            toggleIsolatedPref(NO);
            [PLProfiles updateCurrent];
            applyCustomTheme();
            showDialog(localize(@"backup.restore.done.title", nil),
                       localize(@"backup.restore.done", nil));
        } else {
            PLShowError(restoreError);
        }
        if (completion) completion();
    }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

// Writes the restored files only after copying the current ones aside.
// If any write fails, the copies are put back, so a restore is never
// half-applied.
- (BOOL)restoreGlobalPreferences:(NSDictionary *)globalPreferences
           instancePreferences:(NSDictionary *)instancePreferences
                      profiles:(NSDictionary *)profiles
                         error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *stamp = PLDateStamp([NSDate date]);
    NSString *safetyDirectory = [[PLAMEHome() stringByAppendingPathComponent:@"BackupBeforeRestore"]
        stringByAppendingPathComponent:stamp];
    if (![fm createDirectoryAtPath:safetyDirectory
       withIntermediateDirectories:YES attributes:nil error:error]) {
        return NO;
    }

    // (destination, safety copy) pairs for every file we may replace.
    NSMutableArray<NSArray<NSString *> *> *pairs = [NSMutableArray new];
    void (^addPair)(NSString *) = ^(NSString *path) {
        if (path) [pairs addObject:@[path, [safetyDirectory
            stringByAppendingPathComponent:path.lastPathComponent]]];
    };
    addPair(PLGlobalPreferencesPath());
    if (instancePreferences) addPair(PLInstancePreferencesPath());
    addPair(PLProfilesPath());

    for (NSArray<NSString *> *pair in pairs) {
        if ([fm fileExistsAtPath:pair[0]] &&
            ![fm copyItemAtPath:pair[0] toPath:pair[1] error:error]) {
            return NO;
        }
    }
    NSLog(@"[Backup] Current settings/profiles copied to %@", safetyDirectory);

    BOOL ok = [globalPreferences writeToFile:PLGlobalPreferencesPath() atomically:YES];
    if (ok && instancePreferences) {
        ok = [instancePreferences writeToFile:PLInstancePreferencesPath() atomically:YES];
    }
    if (ok) {
        NSError *profilesError = saveJSONToFile(profiles, PLProfilesPath());
        ok = profilesError == nil;
        if (!ok && error) *error = profilesError;
    }
    if (!ok) {
        // Roll back from the safety copies.
        for (NSArray<NSString *> *pair in pairs) {
            if ([fm fileExistsAtPath:pair[1]]) {
                [fm removeItemAtPath:pair[0] error:nil];
                [fm copyItemAtPath:pair[1] toPath:pair[0] error:nil];
            }
        }
        if (error && !*error) {
            *error = PLBackupError(localize(@"backup.error.restore_failed", nil));
        }
        NSLog(@"[Backup] Restore failed and was rolled back");
        return NO;
    }
    NSLog(@"[Backup] Restore finished; previous files kept in %@", safetyDirectory);
    return YES;
}

#pragma mark Import a shared profile

- (void)confirmImportProfile:(NSDictionary *)payload
                   presenter:(UIViewController *)presenter
                  completion:(void (^)(void))completion {
    NSMutableDictionary *profile = PLSanitisedProfile(payload[@"profile"], NO);
    if (!profile) {
        PLShowError(PLBackupError(localize(@"backup.error.no_profiles", nil)));
        if (completion) completion();
        return;
    }
    NSArray *rawMods = [payload[@"mods"] isKindOfClass:NSArray.class] ? payload[@"mods"] : @[];
    NSMutableArray<NSDictionary *> *mods = [NSMutableArray new];
    for (id mod in rawMods) {
        if (![mod isKindOfClass:NSDictionary.class] || mods.count >= 1000) continue;
        NSMutableDictionary *cleaned = [NSMutableDictionary new];
        for (NSString *key in @[@"filename", @"name", @"source",
                                @"projectId", @"versionId", @"version"]) {
            cleaned[key] = PLString(mod[key]) ?: @"";
        }
        cleaned[@"enabled"] = @([mod[@"enabled"] boolValue]);
        if ([cleaned[@"filename"] length] || [cleaned[@"name"] length]) {
            [mods addObject:cleaned];
        }
    }

    NSString *name = profile[@"name"];
    NSString *message = [NSString stringWithFormat:localize(@"backup.profile.confirm", nil),
        name,
        PLString(payload[@"gameVersion"]) ?: @"?",
        PLString(payload[@"loader"]) ?: @"?",
        (unsigned long)mods.count];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"backup.profile.title", nil)
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) {
        if (completion) completion();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"backup.profile.action", nil)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSError *importError;
        NSString *created = [self createProfile:profile mods:mods error:&importError];
        if (created) {
            [PLProfiles updateCurrent];
            showDialog(localize(@"backup.profile.done.title", nil),
                [NSString stringWithFormat:localize(@"backup.profile.done", nil),
                    created, (unsigned long)mods.count]);
        } else {
            PLShowError(importError);
        }
        if (completion) completion();
    }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

// Creates a brand-new profile; an existing profile is never overwritten.
// The new profile gets its own empty game folder (worlds/mods are not in
// the file), and the mod list is saved there as a readable text file
// because the existing installer installs one project at a time with
// dependency resolution, so bulk auto-download is not offered.
- (NSString *)createProfile:(NSMutableDictionary *)profile
                       mods:(NSArray<NSDictionary *> *)mods
                      error:(NSError **)error {
    PLProfiles *profiles = PLProfiles.current;
    NSString *baseName = profile[@"name"];
    NSString *name = baseName;
    for (NSUInteger suffix = 2; profiles.profiles[name]; suffix++) {
        name = [NSString stringWithFormat:@"%@ %lu", baseName, (unsigned long)suffix];
    }
    profile[@"name"] = name;

    NSString *folder = [[name componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|"]]
        componentsJoinedByString:@"-"];
    NSString *gameDir = folder.length ? folder : @"imported-profile";
    NSString *root = PLProfilesPath().stringByDeletingLastPathComponent;
    for (NSUInteger suffix = 2;
         [NSFileManager.defaultManager fileExistsAtPath:
             [root stringByAppendingPathComponent:gameDir]]; suffix++) {
        gameDir = [NSString stringWithFormat:@"%@-%lu", folder, (unsigned long)suffix];
    }
    profile[@"gameDir"] = gameDir;

    NSString *gamePath = [root stringByAppendingPathComponent:gameDir];
    if (![NSFileManager.defaultManager createDirectoryAtPath:
            [gamePath stringByAppendingPathComponent:@"mods"]
        withIntermediateDirectories:YES attributes:nil error:error]) {
        return nil;
    }

    NSMutableString *list = [NSMutableString stringWithFormat:
        @"Mods for profile \"%@\" (%@, %@)\n"
         "These were listed in the shared profile file. They were not "
         "downloaded automatically; install them from the Mods tab.\n\n",
        name, PLString(profile[@"lastVersionId"]) ?: @"",
        PLLoaderForVersionID(profile[@"lastVersionId"])];
    for (NSDictionary *mod in mods) {
        [list appendFormat:@"- %@%@%@%@%@\n",
            [mod[@"name"] length] ? mod[@"name"] : mod[@"filename"],
            [mod[@"version"] length] ? [@" " stringByAppendingString:mod[@"version"]] : @"",
            [mod[@"source"] length] ? [NSString stringWithFormat:@" (%@)", mod[@"source"]] : @"",
            [mod[@"filename"] length] ? [NSString stringWithFormat:@" [%@]", mod[@"filename"]] : @"",
            [mod[@"enabled"] boolValue] ? @"" : @" (disabled)"];
    }
    [list writeToFile:[gamePath stringByAppendingPathComponent:@"shared-profile-mods.txt"]
           atomically:YES encoding:NSUTF8StringEncoding error:nil];

    profiles.profiles[name] = profile;
    [profiles save];
    NSLog(@"[Backup] Imported shared profile as %@ with %lu mods listed",
          name, (unsigned long)mods.count);
    return name;
}

#pragma mark - World backup

// Every saves folder that actually contains a world, across all profiles
// (deduplicated: several profiles can share one game folder).
static NSArray<NSDictionary *> *PLWorldFolders(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *result = [NSMutableArray new];
    NSMutableSet *seen = [NSMutableSet set];
    NSMutableDictionary *candidates = [NSMutableDictionary new];
    for (NSString *name in PLProfiles.current.profiles) {
        NSDictionary *profile = PLProfiles.current.profiles[name];
        if (![profile isKindOfClass:NSDictionary.class]) continue;
        NSString *saves = [PLProfileGamePath(profile) stringByAppendingPathComponent:@"saves"];
        if (!candidates[saves]) candidates[saves] = name;
    }
    NSString *defaultSaves = [PLGameDir() stringByAppendingPathComponent:@"saves"];
    if (defaultSaves && !candidates[defaultSaves]) candidates[defaultSaves] = @"(Default)";

    for (NSString *saves in candidates) {
        NSArray<NSString *> *worlds = [fm contentsOfDirectoryAtPath:saves error:nil];
        for (NSString *world in worlds) {
            NSString *path = [saves stringByAppendingPathComponent:world];
            NSString *standardised = path.stringByStandardizingPath;
            if ([seen containsObject:standardised]) continue;
            BOOL isDirectory = NO;
            if (![fm fileExistsAtPath:path isDirectory:&isDirectory] || !isDirectory) continue;
            if (![fm fileExistsAtPath:[path stringByAppendingPathComponent:@"level.dat"]]) continue;
            [seen addObject:standardised];
            NSDate *modified = [fm attributesOfItemAtPath:
                [path stringByAppendingPathComponent:@"level.dat"] error:nil][NSFileModificationDate];
            [result addObject:@{
                @"path": path,
                @"world": world,
                @"profile": candidates[saves],
                @"modified": modified ?: [NSDate distantPast],
            }];
        }
    }
    return result;
}

static unsigned long long PLDirectorySize(NSString *path, NSUInteger *fileCount) {
    unsigned long long total = 0;
    NSUInteger count = 0;
    NSDirectoryEnumerator *enumerator =
        [NSFileManager.defaultManager enumeratorAtPath:path];
    for (NSString *relative in enumerator) {
        NSDictionary *attributes = enumerator.fileAttributes;
        if ([attributes[NSFileType] isEqualToString:NSFileTypeRegular]) {
            total += [attributes[NSFileSize] unsignedLongLongValue];
            count++;
        }
    }
    if (fileCount) *fileCount = count;
    return total;
}

+ (void)backupWorldsNowFromViewController:(UIViewController *)presenter {
    [PLBackupManager.shared backupWorldsFromViewController:presenter];
}

- (void)backupWorldsFromViewController:(UIViewController *)presenter {
    UIAlertController *progress = [UIAlertController
        alertControllerWithTitle:localize(@"backup.worlds.progress.title", nil)
                         // Trailing blank lines leave room for the spinner.
                         message:[localize(@"backup.worlds.checking", nil)
                             stringByAppendingString:@"\n\n"]
                  preferredStyle:UIAlertControllerStyleAlert];
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [spinner startAnimating];
    [progress.view addSubview:spinner];
    [NSLayoutConstraint activateConstraints:@[
        [spinner.centerXAnchor constraintEqualToAnchor:progress.view.centerXAnchor],
        [spinner.bottomAnchor constraintEqualToAnchor:progress.view.bottomAnchor constant:-16],
    ]];
    self.worldBackupCancelled = NO;
    __weak PLBackupManager *weakSelf = self;
    [progress addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
                                                 style:UIAlertActionStyleCancel
                                               handler:^(UIAlertAction *action) {
        weakSelf.worldBackupCancelled = YES;
    }]];
    [presenter presentViewController:progress animated:YES completion:nil];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSDictionary *> *worlds = PLWorldFolders();
        NSUInteger totalFiles = 0;
        unsigned long long totalBytes = 0;
        for (NSDictionary *world in worlds) {
            NSUInteger files = 0;
            totalBytes += PLDirectorySize(world[@"path"], &files);
            totalFiles += files;
        }

        NSString *destination = nil;
        NSError *error;
        if (worlds.count == 0) {
            error = PLBackupError(localize(@"backup.worlds.none", nil));
        } else {
            // Size check before copying anything.
            NSURL *home = [NSURL fileURLWithPath:PLAMEHome()];
            NSNumber *available;
            [home getResourceValue:&available
                            forKey:NSURLVolumeAvailableCapacityForImportantUsageKey
                             error:nil];
            if (available && available.unsignedLongLongValue < totalBytes) {
                error = PLBackupError([NSString stringWithFormat:
                    localize(@"backup.worlds.no_space", nil),
                    [NSByteCountFormatter stringFromByteCount:(long long)totalBytes
                                                   countStyle:NSByteCountFormatterCountStyleFile],
                    [NSByteCountFormatter stringFromByteCount:available.longLongValue
                                                   countStyle:NSByteCountFormatterCountStyleFile]]);
            }
        }

        NSUInteger copiedFiles = 0;
        if (!error) {
            NSFileManager *fm = NSFileManager.defaultManager;
            NSString *base = [[PLAMEHome() stringByAppendingPathComponent:@"WorldBackups"]
                stringByAppendingPathComponent:PLDateStamp([NSDate date])];
            destination = base;
            for (NSUInteger suffix = 2; [fm fileExistsAtPath:destination]; suffix++) {
                destination = [NSString stringWithFormat:@"%@-%lu", base, (unsigned long)suffix];
            }
            if (![fm createDirectoryAtPath:destination
               withIntermediateDirectories:YES attributes:nil error:&error]) {
                destination = nil;
            }
        }
        if (destination) {
            error = [self copyWorlds:worlds toDestination:destination
                          totalFiles:totalFiles copiedFiles:&copiedFiles
                            progress:progress];
            if (error) {
                // Never leave a half-written folder looking like a backup.
                NSString *partial = [destination stringByAppendingString:@"-incomplete"];
                [NSFileManager.defaultManager moveItemAtPath:destination
                                                      toPath:partial error:nil];
                destination = partial;
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            [progress dismissViewControllerAnimated:YES completion:^{
                if (error) {
                    PLShowError(error);
                    return;
                }
                NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
                [defaults setObject:[NSDate date] forKey:PLWorldReminderLastBackupKey];
                [defaults setObject:[NSDate date] forKey:PLWorldReminderLastShownKey];
                showDialog(localize(@"backup.worlds.done.title", nil),
                    [NSString stringWithFormat:localize(@"backup.worlds.done", nil),
                        (unsigned long)worlds.count,
                        [NSByteCountFormatter stringFromByteCount:(long long)totalBytes
                                                       countStyle:NSByteCountFormatterCountStyleFile],
                        destination.lastPathComponent]);
            }];
        });
    });
}

// File-by-file copy so progress and cancellation are real. Symlinks and
// other special files are skipped rather than followed out of the world.
- (NSError *)copyWorlds:(NSArray<NSDictionary *> *)worlds
          toDestination:(NSString *)destination
             totalFiles:(NSUInteger)totalFiles
            copiedFiles:(NSUInteger *)copiedFiles
               progress:(UIAlertController *)progress {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSDictionary *world in worlds) {
        NSString *folderName = [NSString stringWithFormat:@"%@ - %@",
                                world[@"profile"], world[@"world"]];
        folderName = [[folderName componentsSeparatedByCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|"]]
            componentsJoinedByString:@"-"];
        NSString *target = [destination stringByAppendingPathComponent:folderName];
        for (NSUInteger suffix = 2; [fm fileExistsAtPath:target]; suffix++) {
            target = [destination stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@-%lu", folderName, (unsigned long)suffix]];
        }
        NSError *error;
        if (![fm createDirectoryAtPath:target withIntermediateDirectories:YES
                            attributes:nil error:&error]) {
            return error;
        }
        NSString *source = world[@"path"];
        NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:source];
        for (NSString *relative in enumerator) {
            if (self.worldBackupCancelled) {
                return PLBackupError(localize(@"backup.worlds.cancelled", nil));
            }
            NSDictionary *attributes = enumerator.fileAttributes;
            NSString *from = [source stringByAppendingPathComponent:relative];
            NSString *to = [target stringByAppendingPathComponent:relative];
            if ([attributes[NSFileType] isEqualToString:NSFileTypeDirectory]) {
                if (![fm createDirectoryAtPath:to withIntermediateDirectories:YES
                                    attributes:nil error:&error]) {
                    return error;
                }
            } else if ([attributes[NSFileType] isEqualToString:NSFileTypeRegular]) {
                if (![fm copyItemAtPath:from toPath:to error:&error]) return error;
                (*copiedFiles)++;
                if (*copiedFiles % 25 == 0 || *copiedFiles == totalFiles) {
                    NSUInteger done = *copiedFiles;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        progress.message = [[NSString stringWithFormat:
                            localize(@"backup.worlds.progress", nil),
                            (unsigned long)done, (unsigned long)totalFiles,
                            totalFiles ? (unsigned long)(done * 100 / totalFiles) : 100UL]
                            stringByAppendingString:@"\n\n"];
                    });
                }
            }
        }
    }
    return nil;
}

#pragma mark - World backup reminder

// Registered once from +load so no menu/screen file has to change. The
// check runs at most once per launch, and only when the reminder is due.
+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            static BOOL checkedThisLaunch = NO;
            if (checkedThisLaunch) return;
            checkedThisLaunch = YES;
            // Let the launcher finish appearing first.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                [PLBackupManager.shared maybeShowWorldBackupReminder];
            });
        }];
    });
}

- (void)maybeShowWorldBackupReminder {
    if (!getPrefBool(@"general.world_backup_reminder")) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSDate *now = [NSDate date];
    NSDate *lastShown = [defaults objectForKey:PLWorldReminderLastShownKey];
    NSDate *lastBackup = [defaults objectForKey:PLWorldReminderLastBackupKey];
    NSDate *lastActivity = [lastShown laterDate:lastBackup ?: [NSDate distantPast]];
    if (lastShown && [now timeIntervalSinceDate:lastActivity] < PLWorldReminderInterval) {
        return;
    }
    // Only remind people who actually have worlds and played recently;
    // scanning saves folders is cheap but still kept off the main thread.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray<NSDictionary *> *worlds = PLWorldFolders();
        NSDate *newest = [NSDate distantPast];
        for (NSDictionary *world in worlds) {
            newest = [newest laterDate:world[@"modified"]];
        }
        BOOL due = worlds.count > 0 &&
            [now timeIntervalSinceDate:newest] < PLWorldReminderRecentPlay;
        if (!due) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showWorldBackupReminderForWorldCount:worlds.count];
        });
    });
}

- (void)showWorldBackupReminderForWorldCount:(NSUInteger)worldCount {
    UIViewController *presenter = PLTopViewController();
    if (!presenter || presenter.presentedViewController) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    // Record the reminder as soon as it is shown, so dismissing it by any
    // route still snoozes it for a week instead of nagging next launch.
    [defaults setObject:[NSDate date] forKey:PLWorldReminderLastShownKey];

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"backup.reminder.title", nil)
                         message:[NSString stringWithFormat:
                             localize(@"backup.reminder.message", nil),
                             (unsigned long)worldCount]
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak PLBackupManager *weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"backup.reminder.backup_now", nil)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf backupWorldsFromViewController:presenter];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"backup.reminder.later", nil)
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) {
        // "Later" snoozes for 3 days instead of the full week.
        NSDate *snoozed = [[NSDate date] dateByAddingTimeInterval:
            -(PLWorldReminderInterval - PLWorldReminderSnooze)];
        [NSUserDefaults.standardUserDefaults setObject:snoozed
                                                forKey:PLWorldReminderLastShownKey];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"backup.reminder.turn_off", nil)
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        setPrefBool(@"general.world_backup_reminder", NO);
    }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

@end
