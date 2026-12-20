#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "utils.h"
#import "UIKit+hook.h"
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
#import "UIKit+AFNetworking.h"
#pragma clang diagnostic pop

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

- (NSArray<NSString *> *)orderedProfileNames {
    NSDictionary *profiles = self.profiles;
    NSMutableArray<NSString *> *ordered = [NSMutableArray arrayWithCapacity:profiles.count];
    id saved = self.profileDict[@"profileOrder"];
    if ([saved isKindOfClass:NSArray.class]) {
        for (id name in saved) {
            if ([name isKindOfClass:NSString.class] && profiles[name] && ![ordered containsObject:name]) {
                [ordered addObject:name];
            }
        }
    }
    // New profiles (not in the saved order yet) go at the end, name-sorted so
    // several appearing at once (installers) still get a stable order.
    NSMutableArray<NSString *> *rest = profiles.allKeys.mutableCopy;
    [rest removeObjectsInArray:ordered];
    [rest sortUsingSelector:@selector(localizedStandardCompare:)];
    [ordered addObjectsFromArray:rest];
    // Favorites pinned on top, saved order kept inside each group.
    NSMutableArray<NSString *> *favorites = [NSMutableArray array];
    NSMutableArray<NSString *> *others = [NSMutableArray array];
    for (NSString *name in ordered) {
        if ([PLProfiles isFavoriteForProfile:profiles[name]]) {
            [favorites addObject:name];
        } else {
            [others addObject:name];
        }
    }
    [favorites addObjectsFromArray:others];
    return favorites;
}

- (void)setProfileOrder:(NSArray<NSString *> *)names {
    self.profileDict[@"profileOrder"] = names.copy;
    [self save];
    [NSNotificationCenter.defaultCenter postNotificationName:PLProfilesDidChangeNotification object:self];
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


#pragma mark - Playtime

static NSString *playtimeProfileName;
static NSDate *playtimeSegmentStart;
static NSTimeInterval playtimeBaseSeconds;
static dispatch_source_t playtimeTimer;
static BOOL playtimeObserversInstalled;

+ (BOOL)playtimeEnabledForProfile:(NSDictionary *)profile {
    if (!getPrefBool(@"general.playtime")) {
        return NO;
    }
    id enabled = [profile isKindOfClass:NSDictionary.class] ? profile[@"playtimeEnabled"] : nil;
    if ([enabled isKindOfClass:NSString.class]) {
        return ![enabled isEqualToString:@"false"];
    }
    if ([enabled isKindOfClass:NSNumber.class]) {
        return [enabled boolValue];
    }
    return YES;
}

+ (NSTimeInterval)playtimeSecondsForProfile:(NSDictionary *)profile {
    id value = [profile isKindOfClass:NSDictionary.class] ? profile[@"playtimeSeconds"] : nil;
    if ([value respondsToSelector:@selector(doubleValue)]) {
        return MAX(0, [value doubleValue]);
    }
    return 0;
}

+ (NSString *)formattedPlaytimeForProfile:(NSDictionary *)profile {
    if (![self playtimeEnabledForProfile:profile]) {
        return nil;
    }
    long long total = (long long)[self playtimeSecondsForProfile:profile];
    long long days = total / 86400;
    long long hours = (total % 86400) / 3600;
    long long minutes = (total % 3600) / 60;
    if (days > 0) {
        return [NSString stringWithFormat:@"%lldd %lldh", days, hours];
    }
    if (hours > 0) {
        return [NSString stringWithFormat:@"%lldh %lldm", hours, minutes];
    }
    return [NSString stringWithFormat:@"%lldm", minutes];
}

// Writes base + elapsed-so-far as an absolute total, so it is safe to call
// repeatedly (periodic checkpoint, backgrounding, exit hook) without
// double counting. Caller must hold @synchronized(PLProfiles.class).
+ (void)writePlaytimeCheckpointLocked {
    if (!playtimeProfileName) {
        return;
    }
    NSTimeInterval elapsed = playtimeSegmentStart ? -[playtimeSegmentStart timeIntervalSinceNow] : 0;
    PLProfiles *profiles = PLProfiles.current;
    NSMutableDictionary *profile = profiles.profiles[playtimeProfileName];
    if (![profile isKindOfClass:NSMutableDictionary.class]) {
        return;
    }
    // Stored as a string like every other profile value, so the profile
    // editor's string-typed preference accessors never see an NSNumber.
    profile[@"playtimeSeconds"] = [NSString stringWithFormat:@"%lld",
        (long long)(playtimeBaseSeconds + MAX(0, elapsed))];
    [profiles save];
}

+ (void)beginPlaytimeSessionForSelectedProfile {
    @synchronized (PLProfiles.class) {
        if (playtimeProfileName) {
            return;
        }
        PLProfiles *profiles = PLProfiles.current;
        NSDictionary *profile = profiles.selectedProfile;
        if (!profile) {
            return;
        }
        // Statistics / Recently Played: count this session and stamp
        // last played on every launch, whether or not playtime
        // tracking is enabled. Stored as strings in the profile like
        // playtimeSeconds, so they travel with it in
        // launcher_profiles.json ("lastPlayedAt" is epoch seconds).
        NSMutableDictionary *mutableProfile =
            profiles.profiles[profiles.selectedProfileName];
        if ([mutableProfile isKindOfClass:NSMutableDictionary.class]) {
            long long sessions = [mutableProfile[@"sessionCount"] longLongValue];
            mutableProfile[@"sessionCount"] = [NSString stringWithFormat:@"%lld", sessions + 1];
            mutableProfile[@"lastPlayedAt"] = [NSString stringWithFormat:@"%lld",
                (long long)NSDate.date.timeIntervalSince1970];
            [profiles save];
        }
        if (![self playtimeEnabledForProfile:profile]) {
            return;
        }
        playtimeProfileName = [profiles.selectedProfileName copy];
        playtimeBaseSeconds = [self playtimeSecondsForProfile:profile];
        playtimeSegmentStart = [NSDate date];

        if (!playtimeObserversInstalled) {
            playtimeObserversInstalled = YES;
            NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
            // Pause while backgrounded so suspended time is not counted.
            [center addObserverForName:UIApplicationWillResignActiveNotification
                                object:nil queue:nil usingBlock:^(NSNotification *note) {
                @synchronized (PLProfiles.class) {
                    if (playtimeProfileName && playtimeSegmentStart) {
                        playtimeBaseSeconds += MAX(0, -[playtimeSegmentStart timeIntervalSinceNow]);
                        playtimeSegmentStart = nil;
                        [PLProfiles writePlaytimeCheckpointLocked];
                    }
                }
            }];
            [center addObserverForName:UIApplicationDidBecomeActiveNotification
                                object:nil queue:nil usingBlock:^(NSNotification *note) {
                @synchronized (PLProfiles.class) {
                    if (playtimeProfileName && !playtimeSegmentStart) {
                        playtimeSegmentStart = [NSDate date];
                    }
                }
            }];
        }

        // Checkpoint every minute so a crash or kill loses at most a minute.
        playtimeTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(playtimeTimer,
            dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC),
            60 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(playtimeTimer, ^{
            [PLProfiles checkpointPlaytimeSession];
        });
        dispatch_resume(playtimeTimer);
        NSLog(@"[Playtime] Tracking session for profile %@", playtimeProfileName);
    }
}

+ (void)checkpointPlaytimeSession {
    @synchronized (PLProfiles.class) {
        [self writePlaytimeCheckpointLocked];
    }
}

+ (void)endPlaytimeSession {
    @synchronized (PLProfiles.class) {
        if (!playtimeProfileName) {
            return;
        }
        [self writePlaytimeCheckpointLocked];
        NSLog(@"[Playtime] Session ended for profile %@", playtimeProfileName);
        if (playtimeTimer) {
            dispatch_source_cancel(playtimeTimer);
            playtimeTimer = nil;
        }
        playtimeProfileName = nil;
        playtimeSegmentStart = nil;
        playtimeBaseSeconds = 0;
    }
}


#pragma mark - Favorites, last played, worlds and storage

+ (BOOL)isFavoriteForProfile:(NSDictionary *)profile {
    id value = [profile isKindOfClass:NSDictionary.class] ? profile[@"favorite"] : nil;
    if ([value isKindOfClass:NSString.class]) {
        return [value isEqualToString:@"true"];
    }
    if ([value isKindOfClass:NSNumber.class]) {
        return [value boolValue];
    }
    return NO;
}

- (void)setFavorite:(BOOL)favorite forProfileName:(NSString *)name {
    NSMutableDictionary *profile = self.profiles[name];
    if (![profile isKindOfClass:NSMutableDictionary.class]) {
        return;
    }
    // String like every other profile value, so the editor's string-typed
    // preference accessors never see an NSNumber.
    profile[@"favorite"] = favorite ? @"true" : @"false";
    [self save];
    [NSNotificationCenter.defaultCenter postNotificationName:PLProfilesDidChangeNotification object:self];
}

+ (NSDate *)lastPlayedDateForProfile:(NSDictionary *)profile {
    id value = [profile isKindOfClass:NSDictionary.class] ? profile[@"lastPlayedAt"] : nil;
    if ([value respondsToSelector:@selector(doubleValue)] && [value doubleValue] > 0) {
        return [NSDate dateWithTimeIntervalSince1970:[value doubleValue]];
    }
    return nil;
}

+ (NSString *)formattedLastPlayedForProfile:(NSDictionary *)profile {
    NSDate *date = [self lastPlayedDateForProfile:profile];
    if (!date) {
        return nil;
    }
    NSTimeInterval ago = MAX(0, -date.timeIntervalSinceNow);
    if (ago < 3600) {
        return localize(@"Last played just now", nil);
    }
    if (ago < 86400) {
        long long hours = (long long)(ago / 3600);
        return [NSString stringWithFormat:localize(@"Last played %lldh ago", nil), hours];
    }
    if (ago < 86400 * 30) {
        long long days = (long long)(ago / 86400);
        return [NSString stringWithFormat:localize(@"Last played %lldd ago", nil), days];
    }
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterNoStyle;
    return [NSString stringWithFormat:localize(@"Last played %@", nil),
        [formatter stringFromDate:date]];
}

- (NSString *)recentlyPlayedProfileName {
    NSString *bestName = nil;
    NSDate *bestDate = nil;
    for (NSString *name in self.profiles.allKeys) {
        NSDate *date = [PLProfiles lastPlayedDateForProfile:self.profiles[name]];
        if (date && (!bestDate || [date compare:bestDate] == NSOrderedDescending)) {
            bestName = name;
            bestDate = date;
        }
    }
    return bestName;
}

+ (NSString *)gameDirectoryForProfile:(NSDictionary *)profile {
    const char *gameDirEnv = getenv("GAME_DIR");
    NSString *base = gameDirEnv ? @(gameDirEnv) : @"";
    id value = [profile isKindOfClass:NSDictionary.class] ? profile[@"gameDir"] : nil;
    NSString *relative = [value isKindOfClass:NSString.class] && [value length] > 0 ? value : @".";
    return [base stringByAppendingPathComponent:relative].stringByStandardizingPath;
}

+ (NSDictionary<NSString *, NSString *> *)lastWorldInfoForProfile:(NSDictionary *)profile {
    NSString *gameDir = [self gameDirectoryForProfile:profile];
    if (gameDir.length == 0) {
        return nil;
    }
    // Cells ask for this on every reload; saves/ rarely changes while the
    // launcher is open, so cache per folder for a few seconds.
    static NSMutableDictionary<NSString *, NSDictionary *> *cache;
    static NSMutableDictionary<NSString *, NSDate *> *cacheDates;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
        cacheDates = [NSMutableDictionary dictionary];
    });
    @synchronized (PLProfiles.class) {
        NSDate *cachedAt = cacheDates[gameDir];
        if (cachedAt && -cachedAt.timeIntervalSinceNow < 20) {
            NSDictionary *cached = cache[gameDir];
            return cached.count > 0 ? cached : nil;
        }
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *savesDir = [gameDir stringByAppendingPathComponent:@"saves"];
    NSString *bestName = nil;
    NSDate *bestDate = nil;
    for (NSString *entry in [fm contentsOfDirectoryAtPath:savesDir error:nil]) {
        NSString *worldDir = [savesDir stringByAppendingPathComponent:entry];
        BOOL isDirectory = NO;
        if (![fm fileExistsAtPath:worldDir isDirectory:&isDirectory] || !isDirectory) {
            continue;
        }
        // level.dat is rewritten on save; folder mtime covers worlds that
        // were created but never saved cleanly.
        NSDate *date = [fm attributesOfItemAtPath:
            [worldDir stringByAppendingPathComponent:@"level.dat"] error:nil][NSFileModificationDate];
        NSDate *folderDate = [fm attributesOfItemAtPath:worldDir error:nil][NSFileModificationDate];
        if (!date || (folderDate && [folderDate compare:date] == NSOrderedDescending)) {
            date = folderDate;
        }
        if (date && (!bestDate || [date compare:bestDate] == NSOrderedDescending)) {
            bestName = entry;
            bestDate = date;
        }
    }

    NSDictionary *info = nil;
    if (bestName) {
        NSMutableDictionary *mutable = [@{@"name": bestName} mutableCopy];
        NSString *iconPath = [[savesDir stringByAppendingPathComponent:bestName]
            stringByAppendingPathComponent:@"icon.png"];
        if ([fm fileExistsAtPath:iconPath]) {
            mutable[@"iconPath"] = iconPath;
        }
        info = mutable.copy;
    }
    @synchronized (PLProfiles.class) {
        cache[gameDir] = info ?: @{};
        cacheDates[gameDir] = [NSDate date];
    }
    return info;
}

+ (NSString *)formattedSize:(unsigned long long)bytes {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes
                                          countStyle:NSByteCountFormatterCountStyleFile];
}

+ (unsigned long long)sizeOfDirectoryAtPath:(NSString *)path {
    if (path.length == 0) {
        return 0;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *rootAttrs = [fm attributesOfItemAtPath:path error:nil];
    if (!rootAttrs) {
        return 0;
    }
    if ([rootAttrs[NSFileType] isEqualToString:NSFileTypeRegular]) {
        return [rootAttrs[NSFileSize] unsignedLongLongValue];
    }
    unsigned long long total = 0;
    NSDirectoryEnumerator<NSString *> *enumerator = [fm enumeratorAtPath:path];
    for (NSString *entry in enumerator) {
        NSDictionary *attrs = enumerator.fileAttributes;
        NSString *type = attrs[NSFileType];
        if ([type isEqualToString:NSFileTypeSymbolicLink]) {
            // Never count (or descend into) whatever a link points at.
            [enumerator skipDescendants];
        } else if ([type isEqualToString:NSFileTypeRegular]) {
            total += [attrs[NSFileSize] unsignedLongLongValue];
        }
    }
    return total;
}

// The only folders cache cleanup may touch, relative to the profile folder.
// Deliberately no saves/, mods/, config/, resourcepacks/, shaderpacks/ or
// screenshots/ -- those are the player's data, not cache.
+ (NSArray<NSString *> *)cacheRelativePaths {
    return @[@".cache", @"cache", @"caches", @"tmp", @"temp", @".tmp",
             @"shadercache", @".shadercache", @"shaderpacks/.cache", @"mods/.cache"];
}

+ (NSArray<NSString *> *)existingCachePathsForProfile:(NSDictionary *)profile {
    NSString *gameDir = [self gameDirectoryForProfile:profile];
    if (gameDir.length == 0) {
        return @[];
    }
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *relative in [self cacheRelativePaths]) {
        NSString *path = [gameDir stringByAppendingPathComponent:relative].stringByStandardizingPath;
        // Belt and braces: the target must stay strictly inside the
        // profile folder, whatever gameDir was set to.
        if (![path hasPrefix:[gameDir stringByAppendingString:@"/"]]) {
            continue;
        }
        if ([NSFileManager.defaultManager fileExistsAtPath:path]) {
            [paths addObject:path];
        }
    }
    return paths;
}

+ (unsigned long long)cacheSizeForProfile:(NSDictionary *)profile {
    unsigned long long total = 0;
    for (NSString *path in [self existingCachePathsForProfile:profile]) {
        total += [self sizeOfDirectoryAtPath:path];
    }
    return total;
}

+ (unsigned long long)cleanCacheForProfile:(NSDictionary *)profile {
    unsigned long long freed = 0;
    for (NSString *path in [self existingCachePathsForProfile:profile]) {
        unsigned long long size = [self sizeOfDirectoryAtPath:path];
        // removeItemAtPath on a symlink removes the link itself, not its
        // target, so a linked cache folder cannot delete data elsewhere.
        if ([NSFileManager.defaultManager removeItemAtPath:path error:nil]) {
            freed += size;
        }
    }
    return freed;
}

- (NSDictionary<NSString *, NSNumber *> *)storageBreakdownForProfile:(NSDictionary *)profile {
    NSString *gameDir = [PLProfiles gameDirectoryForProfile:profile];
    return @{
        @"total": @([PLProfiles sizeOfDirectoryAtPath:gameDir]),
        @"mods": @([PLProfiles sizeOfDirectoryAtPath:[gameDir stringByAppendingPathComponent:@"mods"]]),
        @"saves": @([PLProfiles sizeOfDirectoryAtPath:[gameDir stringByAppendingPathComponent:@"saves"]]),
        @"cache": @([PLProfiles cacheSizeForProfile:profile]),
    };
}

#pragma mark - Profile icons

static UIColor *PLProfileIconColor(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xff) / 255.0
                           green:((hex >> 8) & 0xff) / 255.0
                            blue:(hex & 0xff) / 255.0
                           alpha:1.0];
}

static void PLProfileIconFillRect(CGRect rect, UIColor *color) {
    [color setFill];
    UIRectFill(rect);
}

static void PLProfileIconDrawSpeckles(CGRect bounds, uint32_t seed, NSArray<UIColor *> *colors) {
    CGFloat cell = bounds.size.width / 8.0;
    for (NSInteger y = 0; y < 8; y++) {
        for (NSInteger x = 0; x < 8; x++) {
            uint32_t value = seed ^ (uint32_t)(x * 374761393U) ^ (uint32_t)(y * 668265263U);
            value = (value ^ (value >> 13)) * 1274126177U;
            if ((value & 3) == 0) {
                PLProfileIconFillRect(CGRectMake(bounds.origin.x + x * cell,
                                                 bounds.origin.y + y * cell,
                                                 ceil(cell), ceil(cell)),
                                      colors[(value >> 8) % colors.count]);
            }
        }
    }
}

static void PLProfileIconDrawPixelMap(NSArray<NSString *> *rows,
                                      NSDictionary<NSString *, UIColor *> *palette,
                                      CGRect bounds) {
    if (rows.count == 0) return;
    CGFloat cellWidth = bounds.size.width / rows.firstObject.length;
    CGFloat cellHeight = bounds.size.height / rows.count;
    for (NSUInteger y = 0; y < rows.count; y++) {
        NSString *row = rows[y];
        for (NSUInteger x = 0; x < row.length; x++) {
            NSString *key = [row substringWithRange:NSMakeRange(x, 1)];
            UIColor *color = palette[key];
            if (color) {
                PLProfileIconFillRect(CGRectMake(bounds.origin.x + x * cellWidth,
                                                 bounds.origin.y + y * cellHeight,
                                                 ceil(cellWidth), ceil(cellHeight)), color);
            }
        }
    }
}

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)builtinProfileIcons {
    return @[
        @{@"id": @"grass_block", @"name": @"Grass Block"},
        @{@"id": @"dirt", @"name": @"Dirt"},
        @{@"id": @"stone", @"name": @"Stone"},
        @{@"id": @"cobblestone", @"name": @"Cobblestone"},
        @{@"id": @"sand", @"name": @"Sand"},
        @{@"id": @"oak_log", @"name": @"Oak Log"},
        @{@"id": @"oak_planks", @"name": @"Oak Planks"},
        @{@"id": @"leaves", @"name": @"Leaves"},
        @{@"id": @"crafting_table", @"name": @"Crafting Table"},
        @{@"id": @"furnace", @"name": @"Furnace"},
        @{@"id": @"chest", @"name": @"Chest"},
        @{@"id": @"tnt", @"name": @"TNT"},
        @{@"id": @"diamond_block", @"name": @"Diamond Block"},
        @{@"id": @"emerald_block", @"name": @"Emerald Block"},
        @{@"id": @"gold_block", @"name": @"Gold Block"},
        @{@"id": @"iron_block", @"name": @"Iron Block"},
        @{@"id": @"redstone_block", @"name": @"Redstone Block"},
        @{@"id": @"lapis_block", @"name": @"Lapis Block"},
        @{@"id": @"amethyst_block", @"name": @"Amethyst Block"},
        @{@"id": @"obsidian", @"name": @"Obsidian"},
        @{@"id": @"creeper", @"name": @"Creeper"},
        @{@"id": @"steve", @"name": @"Steve"},
        @{@"id": @"zombie", @"name": @"Zombie"},
        @{@"id": @"skeleton", @"name": @"Skeleton"},
        @{@"id": @"enderman", @"name": @"Enderman"},
        @{@"id": @"diamond_pickaxe", @"name": @"Diamond Pickaxe"},
        @{@"id": @"diamond_sword", @"name": @"Diamond Sword"},
        @{@"id": @"apple", @"name": @"Apple"},
        @{@"id": @"enchanted_book", @"name": @"Enchanted Book"},
        @{@"id": @"ender_pearl", @"name": @"Ender Pearl"},
        // Prism Launcher instance icons (Mohamed, 2026-12-20), shipped
        // as PNGs in profile_icons/ and stored as builtin:prism_<name>,
        // so existing builtin: values keep meaning what they meant.
        @{@"id": @"prism_bee", @"name": @"Bee"},
        @{@"id": @"prism_brick", @"name": @"Brick"},
        @{@"id": @"prism_chicken", @"name": @"Chicken"},
        @{@"id": @"prism_creeper", @"name": @"Creeper (Prism)"},
        @{@"id": @"prism_diamond", @"name": @"Diamond"},
        @{@"id": @"prism_dirt", @"name": @"Dirt (Prism)"},
        @{@"id": @"prism_enderman", @"name": @"Enderman (Prism)"},
        @{@"id": @"prism_enderpearl", @"name": @"Ender Pearl (Prism)"},
        @{@"id": @"prism_fabricmc", @"name": @"Fabric"},
        @{@"id": @"prism_flame", @"name": @"Flame"},
        @{@"id": @"prism_fox", @"name": @"Fox"},
        @{@"id": @"prism_ftb_logo", @"name": @"FTB"},
        @{@"id": @"prism_gear", @"name": @"Gear"},
        @{@"id": @"prism_gold", @"name": @"Gold"},
        @{@"id": @"prism_grass", @"name": @"Grass"},
        @{@"id": @"prism_herobrine", @"name": @"Herobrine"},
        @{@"id": @"prism_iron", @"name": @"Iron"},
        @{@"id": @"prism_magitech", @"name": @"Magitech"},
        @{@"id": @"prism_meat", @"name": @"Meat"},
        @{@"id": @"prism_modrinth", @"name": @"Modrinth"},
        @{@"id": @"prism_neoforged", @"name": @"NeoForge"},
        @{@"id": @"prism_netherstar", @"name": @"Nether Star"},
        @{@"id": @"prism_planks", @"name": @"Planks"},
        @{@"id": @"prism_prismlauncher", @"name": @"Prism Launcher"},
        @{@"id": @"prism_quiltmc", @"name": @"Quilt"},
        @{@"id": @"prism_skeleton", @"name": @"Skeleton (Prism)"},
        @{@"id": @"prism_squarecreeper", @"name": @"Square Creeper"},
        @{@"id": @"prism_steve", @"name": @"Steve (Prism)"},
        @{@"id": @"prism_stone", @"name": @"Stone (Prism)"},
        @{@"id": @"prism_tnt", @"name": @"TNT (Prism)"},
    ];
}

+ (UIImage *)builtinProfileIconImageForIdentifier:(NSString *)identifier size:(CGSize)size {
    if (identifier.length == 0 || size.width <= 0 || size.height <= 0) return nil;
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cache = [NSCache new]; });
    NSString *cacheKey = [NSString stringWithFormat:@"%@-%.0fx%.0f", identifier, size.width, size.height];
    UIImage *cached = [cache objectForKey:cacheKey];
    if (cached) return cached;

    if ([identifier hasPrefix:@"prism_"]) {
        // Prism Launcher instance icons, rasterised from the upstream
        // SVGs into profile_icons/ in the app bundle (resources are
        // copied into the bundle root by the payload step).
        NSString *path = [NSBundle.mainBundle pathForResource:identifier
                                                       ofType:@"png"
                                                  inDirectory:@"profile_icons"];
        UIImage *prism = path ? [UIImage imageWithContentsOfFile:path] : nil;
        if (!prism) return nil;
        UIGraphicsImageRendererFormat *prismFormat = [UIGraphicsImageRendererFormat defaultFormat];
        prismFormat.scale = 2.0;
        prismFormat.opaque = NO;
        UIGraphicsImageRenderer *prismRenderer =
            [[UIGraphicsImageRenderer alloc] initWithSize:size format:prismFormat];
        UIImage *image = [prismRenderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            CGFloat scale = MIN(size.width / prism.size.width,
                                size.height / prism.size.height);
            CGSize drawSize = CGSizeMake(prism.size.width * scale,
                                         prism.size.height * scale);
            [prism drawInRect:CGRectMake((size.width - drawSize.width) / 2.0,
                                         (size.height - drawSize.height) / 2.0,
                                         drawSize.width, drawSize.height)];
        }];
        if (image) [cache setObject:image forKey:cacheKey];
        return image;
    }

    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 2.0;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGRect bounds = CGRectMake(0, 0, size.width, size.height);
        CGFloat w = size.width;
        CGFloat h = size.height;
        CGContextRef ctx = context.CGContext;

        NSDictionary<NSString *, NSArray<UIColor *> *> *blockColors = @{
            @"dirt": @[PLProfileIconColor(0x8a5a32), PLProfileIconColor(0x6f4525), PLProfileIconColor(0xa06a3b)],
            @"stone": @[PLProfileIconColor(0x7d7d7d), PLProfileIconColor(0x686868), PLProfileIconColor(0x8f8f8f)],
            @"sand": @[PLProfileIconColor(0xdcd29b), PLProfileIconColor(0xcabf82), PLProfileIconColor(0xeee3ae)],
            @"leaves": @[PLProfileIconColor(0x2f6b24), PLProfileIconColor(0x1f4d1a), PLProfileIconColor(0x438534)],
            @"diamond_block": @[PLProfileIconColor(0x5ff2e2), PLProfileIconColor(0x35c9bd), PLProfileIconColor(0x9ffff2)],
            @"emerald_block": @[PLProfileIconColor(0x17c964), PLProfileIconColor(0x0b9448), PLProfileIconColor(0x4be38a)],
            @"gold_block": @[PLProfileIconColor(0xf6d13c), PLProfileIconColor(0xd9a91f), PLProfileIconColor(0xffe873)],
            @"iron_block": @[PLProfileIconColor(0xd8d8d8), PLProfileIconColor(0xbdbdbd), PLProfileIconColor(0xf2f2f2)],
            @"redstone_block": @[PLProfileIconColor(0xc41414), PLProfileIconColor(0x8f0d0d), PLProfileIconColor(0xe83a2d)],
            @"lapis_block": @[PLProfileIconColor(0x2456c8), PLProfileIconColor(0x173a8f), PLProfileIconColor(0x3d74e8)],
            @"amethyst_block": @[PLProfileIconColor(0x9b6dd6), PLProfileIconColor(0x7650ad), PLProfileIconColor(0xc49af2)],
            @"obsidian": @[PLProfileIconColor(0x1b102e), PLProfileIconColor(0x2b1b47), PLProfileIconColor(0x090611)],
        };

        if ([identifier isEqualToString:@"grass_block"]) {
            PLProfileIconFillRect(bounds, PLProfileIconColor(0x8a5a32));
            PLProfileIconDrawSpeckles(bounds, 17, @[PLProfileIconColor(0x6f4525), PLProfileIconColor(0xa06a3b)]);
            PLProfileIconFillRect(CGRectMake(0, 0, w, h * 0.30), PLProfileIconColor(0x55a630));
            for (NSInteger x = 0; x < 8; x++) {
                CGFloat depth = h * ((x % 3 == 0) ? 0.42 : 0.34);
                PLProfileIconFillRect(CGRectMake(x * w / 8.0, h * 0.28, ceil(w / 8.0), depth - h * 0.28),
                                      PLProfileIconColor(x % 2 ? 0x4c9630 : 0x62b83a));
            }
        } else if (blockColors[identifier]) {
            NSArray<UIColor *> *colors = blockColors[identifier];
            PLProfileIconFillRect(bounds, colors[0]);
            PLProfileIconDrawSpeckles(bounds, (uint32_t)identifier.hash, colors);
            if ([identifier hasSuffix:@"_block"]) {
                [colors[1] setStroke];
                CGContextSetLineWidth(ctx, MAX(2.0, w * 0.06));
                CGContextStrokeRect(ctx, CGRectInset(bounds, w * 0.08, h * 0.08));
            }
        } else if ([identifier isEqualToString:@"cobblestone"]) {
            PLProfileIconFillRect(bounds, PLProfileIconColor(0x555555));
            NSArray<UIColor *> *grays = @[PLProfileIconColor(0x7a7a7a), PLProfileIconColor(0x8c8c8c), PLProfileIconColor(0x666666)];
            for (NSInteger y = 0; y < 3; y++) {
                for (NSInteger x = 0; x < 3; x++) {
                    CGRect stone = CGRectInset(CGRectMake(x * w / 3.0, y * h / 3.0, w / 3.0, h / 3.0), w * 0.035, h * 0.035);
                    [grays[(x + y) % grays.count] setFill];
                    [[UIBezierPath bezierPathWithRoundedRect:stone cornerRadius:w * 0.09] fill];
                }
            }
        } else if ([identifier isEqualToString:@"oak_log"]) {
            PLProfileIconFillRect(bounds, PLProfileIconColor(0x6b4a26));
            for (NSInteger x = 0; x < 6; x++) {
                PLProfileIconFillRect(CGRectMake(x * w / 6.0, 0, w / 12.0, h),
                                      PLProfileIconColor(x % 2 ? 0x543818 : 0x7d5a30));
            }
        } else if ([identifier isEqualToString:@"oak_planks"]) {
            PLProfileIconFillRect(bounds, PLProfileIconColor(0xb58a4e));
            PLProfileIconDrawSpeckles(bounds, 41, @[PLProfileIconColor(0x9a713d), PLProfileIconColor(0xc79d5f)]);
            for (NSInteger y = 1; y < 4; y++) {
                PLProfileIconFillRect(CGRectMake(0, y * h / 4.0 - 1, w, 2), PLProfileIconColor(0x7a5a30));
            }
            PLProfileIconFillRect(CGRectMake(w * 0.48, 0, 2, h * 0.25), PLProfileIconColor(0x7a5a30));
            PLProfileIconFillRect(CGRectMake(w * 0.22, h * 0.50, 2, h * 0.25), PLProfileIconColor(0x7a5a30));
            PLProfileIconFillRect(CGRectMake(w * 0.72, h * 0.75, 2, h * 0.25), PLProfileIconColor(0x7a5a30));
        } else if ([identifier isEqualToString:@"crafting_table"]) {
            PLProfileIconFillRect(bounds, PLProfileIconColor(0xa67c44));
            PLProfileIconFillRect(CGRectInset(bounds, w * 0.14, h * 0.14), PLProfileIconColor(0xc49a5c));
            [PLProfileIconColor(0x6f4d26) setStroke];
            CGContextSetLineWidth(ctx, MAX(2.0, w * 0.045));
            CGContextStrokeRect(ctx, CGRectInset(bounds, w * 0.14, h * 0.14));
            CGContextMoveToPoint(ctx, w / 3.0, h * 0.14); CGContextAddLineToPoint(ctx, w / 3.0, h * 0.86);
            CGContextMoveToPoint(ctx, w * 2.0 / 3.0, h * 0.14); CGContextAddLineToPoint(ctx, w * 2.0 / 3.0, h * 0.86);
            CGContextMoveToPoint(ctx, w * 0.14, h / 3.0); CGContextAddLineToPoint(ctx, w * 0.86, h / 3.0);
            CGContextMoveToPoint(ctx, w * 0.14, h * 2.0 / 3.0); CGContextAddLineToPoint(ctx, w * 0.86, h * 2.0 / 3.0);
            CGContextStrokePath(ctx);
        } else if ([identifier isEqualToString:@"furnace"]) {
            PLProfileIconFillRect(bounds, PLProfileIconColor(0x777777));
            PLProfileIconDrawSpeckles(bounds, 73, @[PLProfileIconColor(0x606060), PLProfileIconColor(0x8a8a8a)]);
            PLProfileIconFillRect(CGRectMake(w * 0.20, h * 0.18, w * 0.60, h * 0.42), PLProfileIconColor(0x222222));
            PLProfileIconFillRect(CGRectMake(w * 0.28, h * 0.72, w * 0.44, h * 0.10), PLProfileIconColor(0x333333));
            PLProfileIconFillRect(CGRectMake(w * 0.36, h * 0.38, w * 0.28, h * 0.12), PLProfileIconColor(0xff7b24));
        } else if ([identifier isEqualToString:@"chest"]) {
            PLProfileIconFillRect(bounds, PLProfileIconColor(0x9a6a2f));
            PLProfileIconFillRect(CGRectMake(0, h * 0.30, w, h * 0.07), PLProfileIconColor(0x5d3d18));
            [PLProfileIconColor(0x5d3d18) setStroke];
            CGContextSetLineWidth(ctx, MAX(3.0, w * 0.07));
            CGContextStrokeRect(ctx, CGRectInset(bounds, w * 0.05, h * 0.05));
            PLProfileIconFillRect(CGRectMake(w * 0.42, h * 0.25, w * 0.16, h * 0.25), PLProfileIconColor(0xd8d8d8));
            PLProfileIconFillRect(CGRectMake(w * 0.47, h * 0.36, w * 0.06, h * 0.08), PLProfileIconColor(0x333333));
        } else if ([identifier isEqualToString:@"tnt"]) {
            PLProfileIconFillRect(bounds, PLProfileIconColor(0xd63a22));
            PLProfileIconDrawSpeckles(bounds, 97, @[PLProfileIconColor(0xb92c18), PLProfileIconColor(0xf05635)]);
            PLProfileIconFillRect(CGRectMake(0, h * 0.34, w, h * 0.32), PLProfileIconColor(0xf2ead8));
            NSDictionary *attrs = @{NSFontAttributeName: [UIFont boldSystemFontOfSize:h * 0.28],
                                    NSForegroundColorAttributeName: UIColor.blackColor};
            NSString *text = @"TNT";
            CGSize textSize = [text sizeWithAttributes:attrs];
            [text drawAtPoint:CGPointMake((w - textSize.width) / 2.0, (h - textSize.height) / 2.0) withAttributes:attrs];
        } else if ([identifier isEqualToString:@"creeper"]) {
            PLProfileIconDrawPixelMap(@[@"GLGGGLGG", @"GGGDGGGG", @"GKKGGKKG", @"GKKGGKKG",
                                        @"GGGK KGGG", @"GGKKKKGG", @"GGKGGKGG", @"GGKGGKGG"],
                @{@"G": PLProfileIconColor(0x43a832), @"L": PLProfileIconColor(0x62c94e),
                  @"D": PLProfileIconColor(0x2d7d22), @"K": PLProfileIconColor(0x101510),
                  @" ": PLProfileIconColor(0x101510)}, bounds);
        } else if ([identifier isEqualToString:@"steve"] || [identifier isEqualToString:@"zombie"]) {
            BOOL zombie = [identifier isEqualToString:@"zombie"];
            PLProfileIconDrawPixelMap(@[@"HHHHHHHH", @"HHHHHHHH", @"SSSSSSSS", @"SWPSSPWS",
                                        @"SSSSSSSS", @"SSNNNNSS", @"SSMMMMSS", @"SSSSSSSS"],
                @{@"H": PLProfileIconColor(zombie ? 0x24401f : 0x3a2415),
                  @"S": PLProfileIconColor(zombie ? 0x4d8a4a : 0xc98d64),
                  @"W": UIColor.whiteColor,
                  @"P": PLProfileIconColor(zombie ? 0x101510 : 0x4b2e83),
                  @"N": PLProfileIconColor(zombie ? 0x3d7040 : 0xb57a52),
                  @"M": PLProfileIconColor(zombie ? 0x24401f : 0x8a5638)}, bounds);
        } else if ([identifier isEqualToString:@"skeleton"]) {
            PLProfileIconDrawPixelMap(@[@"WWWWWWWW", @"WGGWWGGW", @"WKKWWKKW", @"WWWN NWWW",
                                        @"WWWWWWWW", @"WKWKWKWK", @"WWWWWWWW", @"GWGGGGWG"],
                @{@"W": PLProfileIconColor(0xd9d9d9), @"G": PLProfileIconColor(0xa8a8a8),
                  @"K": PLProfileIconColor(0x222222), @"N": PLProfileIconColor(0x777777),
                  @" ": PLProfileIconColor(0x777777)}, bounds);
        } else if ([identifier isEqualToString:@"enderman"]) {
            PLProfileIconFillRect(bounds, PLProfileIconColor(0x111111));
            PLProfileIconFillRect(CGRectMake(w * 0.08, h * 0.38, w * 0.34, h * 0.10), PLProfileIconColor(0xd86cff));
            PLProfileIconFillRect(CGRectMake(w * 0.58, h * 0.38, w * 0.34, h * 0.10), PLProfileIconColor(0xd86cff));
            PLProfileIconDrawSpeckles(bounds, 131, @[PLProfileIconColor(0x1d1d1d), PLProfileIconColor(0x050505)]);
        } else if ([identifier isEqualToString:@"diamond_pickaxe"]) {
            PLProfileIconDrawPixelMap(@[@"..DDDDDD..", @".DD....DD.", @"DD..HH..DD", @"....HH....",
                                        @"...HH.....", @"..HH......", @".HH.......", @"HH........"],
                @{@"D": PLProfileIconColor(0x4fe3d0), @"H": PLProfileIconColor(0x8a5a32)}, bounds);
        } else if ([identifier isEqualToString:@"diamond_sword"]) {
            PLProfileIconDrawPixelMap(@[@".......DDD", @"......DDDD", @".....DDD..", @"....DDD...",
                                        @"...DDD....", @"..GGG.....", @".HHG......", @"HH........"],
                @{@"D": PLProfileIconColor(0x4fe3d0), @"G": PLProfileIconColor(0xf6d13c),
                  @"H": PLProfileIconColor(0x8a5a32)}, bounds);
        } else if ([identifier isEqualToString:@"apple"]) {
            [PLProfileIconColor(0xd92323) setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w * 0.14, h * 0.24, w * 0.72, h * 0.68)] fill];
            [PLProfileIconColor(0xff6b5e) setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w * 0.27, h * 0.36, w * 0.20, h * 0.28)] fill];
            PLProfileIconFillRect(CGRectMake(w * 0.47, h * 0.10, w * 0.07, h * 0.20), PLProfileIconColor(0x6b4a26));
            [PLProfileIconColor(0x43a832) setFill];
            UIBezierPath *leaf = [UIBezierPath bezierPath];
            [leaf moveToPoint:CGPointMake(w * 0.52, h * 0.18)];
            [leaf addQuadCurveToPoint:CGPointMake(w * 0.82, h * 0.08) controlPoint:CGPointMake(w * 0.72, h * 0.02)];
            [leaf addQuadCurveToPoint:CGPointMake(w * 0.52, h * 0.18) controlPoint:CGPointMake(w * 0.66, h * 0.28)];
            [leaf fill];
        } else if ([identifier isEqualToString:@"enchanted_book"]) {
            PLProfileIconFillRect(CGRectMake(w * 0.16, h * 0.10, w * 0.68, h * 0.80), PLProfileIconColor(0x5b2a86));
            PLProfileIconFillRect(CGRectMake(w * 0.24, h * 0.18, w * 0.52, h * 0.64), PLProfileIconColor(0x7b3fb3));
            PLProfileIconFillRect(CGRectMake(w * 0.16, h * 0.10, w * 0.10, h * 0.80), PLProfileIconColor(0x3d1a5c));
            [PLProfileIconColor(0xd86cff) setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w * 0.40, h * 0.34, w * 0.24, h * 0.24)] fill];
            PLProfileIconFillRect(CGRectMake(w * 0.34, h * 0.68, w * 0.36, h * 0.06), PLProfileIconColor(0xf6d13c));
        } else if ([identifier isEqualToString:@"ender_pearl"]) {
            [PLProfileIconColor(0x0e6b63) setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectInset(bounds, w * 0.10, h * 0.10)] fill];
            [PLProfileIconColor(0x1fbfae) setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w * 0.22, h * 0.20, w * 0.46, h * 0.46)] fill];
            [UIColor.whiteColor setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(w * 0.30, h * 0.26, w * 0.16, h * 0.16)] fill];
        } else {
            PLProfileIconFillRect(bounds, PLProfileIconColor(0x9b6dd6));
            PLProfileIconDrawSpeckles(bounds, 149, @[PLProfileIconColor(0x7650ad), PLProfileIconColor(0xc49af2)]);
        }
    }];
    if (image) [cache setObject:image forKey:cacheKey];
    return image;
}

+ (void)loadIconForProfile:(NSDictionary *)profile intoImageView:(UIImageView *)imageView size:(CGSize)size {
    if (!imageView) return;
    [imageView cancelImageDownloadTask];
    imageView.contentMode = UIViewContentModeScaleAspectFill;
    imageView.clipsToBounds = YES;
    imageView.layer.cornerRadius = MIN(size.width, size.height) * 0.16;
    imageView.layer.magnificationFilter = kCAFilterNearest;

    UIImage *fallback = [[UIImage imageNamed:@"DefaultProfile"] _imageWithSize:size];
    id iconValue = [profile isKindOfClass:NSDictionary.class] ? profile[@"icon"] : nil;
    NSString *icon = [iconValue isKindOfClass:NSString.class] ? iconValue : nil;
    if (icon.length == 0) {
        imageView.image = fallback;
        return;
    }
    if ([icon hasPrefix:@"builtin:"]) {
        imageView.image = [self builtinProfileIconImageForIdentifier:[icon substringFromIndex:8] size:size] ?: fallback;
        return;
    }
    if ([icon hasPrefix:@"data:image/"]) {
        NSRange comma = [icon rangeOfString:@","];
        if (comma.location != NSNotFound) {
            NSData *data = [[NSData alloc] initWithBase64EncodedString:[icon substringFromIndex:comma.location + 1]
                                                               options:NSDataBase64DecodingIgnoreUnknownCharacters];
            UIImage *custom = data ? [UIImage imageWithData:data] : nil;
            if (custom) {
                UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
                imageView.image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
                    CGFloat scale = MAX(size.width / custom.size.width, size.height / custom.size.height);
                    CGSize drawSize = CGSizeMake(custom.size.width * scale, custom.size.height * scale);
                    [custom drawInRect:CGRectMake((size.width - drawSize.width) / 2.0,
                                                  (size.height - drawSize.height) / 2.0,
                                                  drawSize.width, drawSize.height)];
                }];
                return;
            }
        }
        imageView.image = fallback;
        return;
    }

    NSURL *url = [NSURL URLWithString:icon];
    if (!url) {
        imageView.image = fallback;
        return;
    }
    __weak UIImageView *weakImageView = imageView;
    [imageView setImageWithURLRequest:[NSURLRequest requestWithURL:url]
                     placeholderImage:fallback
                              success:^(NSURLRequest *request, NSHTTPURLResponse *response, UIImage *image) {
                                  weakImageView.image = [image _imageWithSize:size];
                              } failure:^(NSURLRequest *request, NSHTTPURLResponse *response, NSError *error) {
                                  weakImageView.image = fallback;
                              }];
}

@end
