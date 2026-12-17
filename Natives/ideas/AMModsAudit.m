#import "AMModsAudit.h"

#import "AMIdeas.h"
#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "UnzipKit.h"
#import "utils.h"

#pragma mark - Version helpers

static NSArray<NSString *> *AMVersionTokens(NSString *version) {
    NSString *clean = [version stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if ([clean hasPrefix:@"v"] || [clean hasPrefix:@"V"]) clean = [clean substringFromIndex:1];
    NSMutableArray<NSString *> *tokens = [NSMutableArray new];
    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@".-+_"];
    for (NSString *piece in [clean componentsSeparatedByCharactersInSet:separators]) {
        if (piece.length) [tokens addObject:piece];
    }
    return tokens;
}

static NSComparisonResult AMCompareToken(NSString *left, NSString *right) {
    BOOL leftNumeric = left.length > 0 && [left rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound;
    BOOL rightNumeric = right.length > 0 && [right rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound;
    if (leftNumeric && rightNumeric) {
        NSInteger a = left.integerValue;
        NSInteger b = right.integerValue;
        if (a == b) return NSOrderedSame;
        return a < b ? NSOrderedAscending : NSOrderedDescending;
    }
    return [left compare:right options:NSCaseInsensitiveSearch];
}

static NSComparisonResult AMCompareVersionStrings(NSString *left, NSString *right) {
    NSArray<NSString *> *a = AMVersionTokens(left);
    NSArray<NSString *> *b = AMVersionTokens(right);
    NSUInteger count = MAX(a.count, b.count);
    for (NSUInteger i = 0; i < count; i++) {
        NSString *x = i < a.count ? a[i] : @"0";
        NSString *y = i < b.count ? b[i] : @"0";
        NSComparisonResult result = AMCompareToken(x, y);
        if (result != NSOrderedSame) return result;
    }
    return NSOrderedSame;
}

/// ">=1.20.1 <1.21", "[1.12.2,)", "1.20", "*", "1.20 || 1.21"
static BOOL AMVersionSatisfiesSingleRange(NSString *version, NSString *range) {
    NSString *trimmed = [range stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (trimmed.length == 0 || [trimmed isEqualToString:@"*"]) return YES;
    if ([trimmed isEqualToString:@"+"]) return YES;

    unichar first = [trimmed characterAtIndex:0];
    if (first == '[' || first == '(') {
        // Maven range, as Forge and NeoForge declare it.
        NSString *inner = [trimmed stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"[]()"]];
        NSArray<NSString *> *parts = [inner componentsSeparatedByString:@","];
        NSString *lower = parts.count > 0 ? [parts[0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] : @"";
        NSString *upper = parts.count > 1 ? [parts[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] : @"";
        if (lower.length && AMCompareVersionStrings(version, lower) == NSOrderedAscending) return NO;
        if (upper.length && AMCompareVersionStrings(version, upper) != NSOrderedAscending) return NO;
        return YES;
    }

    NSArray<NSString *> *tokens = [trimmed componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    for (NSString *token in tokens) {
        if (token.length == 0) continue;
        NSString *value = token;
        NSString *operator = @">=";
        for (NSString *candidate in @[@">=", @"<=", @">", @"<", @"=", @"~", @"^"]) {
            if ([token hasPrefix:candidate]) {
                operator = candidate;
                value = [[token substringFromIndex:candidate.length]
                    stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                break;
            }
        }
        NSComparisonResult result = AMCompareVersionStrings(version, value);
        if ([operator isEqualToString:@">="] && result == NSOrderedAscending) return NO;
        if ([operator isEqualToString:@"<="] && result == NSOrderedDescending) return NO;
        if ([operator isEqualToString:@">"] && result != NSOrderedDescending) return NO;
        if ([operator isEqualToString:@"<"] && result != NSOrderedAscending) return NO;
        if ([operator isEqualToString:@"="] && result != NSOrderedSame) return NO;
        if ([operator isEqualToString:@"~"]) {
            if (result == NSOrderedAscending) return NO;
            // ~1.20.1 -> anything below 1.21
            NSArray<NSString *> *parts = [value componentsSeparatedByString:@"."];
            if (parts.count >= 2) {
                NSString *ceiling = [NSString stringWithFormat:@"%@.%d", parts[0], parts[1].intValue + 1];
                if (AMCompareVersionStrings(version, ceiling) != NSOrderedAscending) return NO;
            }
        }
        if ([operator isEqualToString:@"^"]) {
            if (result == NSOrderedAscending) return NO;
            NSArray<NSString *> *parts = [value componentsSeparatedByString:@"."];
            if (parts.count >= 1) {
                NSString *ceiling = [NSString stringWithFormat:@"%d", parts[0].intValue + 1];
                if (AMCompareVersionStrings(version, ceiling) != NSOrderedAscending) return NO;
            }
        }
    }
    return YES;
}

#pragma mark - Mod info

@implementation AMModInfo

- (NSString *)loaderName {
    switch (self.loader) {
        case AMModLoaderFabric: return @"Fabric";
        case AMModLoaderQuilt: return @"Quilt";
        case AMModLoaderForge: return @"Forge";
        case AMModLoaderNeoForge: return @"NeoForge";
        default: return @"?";
    }
}

- (NSString *)displayName {
    if (self.name.length) return self.name;
    if (self.modId.length) return self.modId;
    return self.fileName ?: @"";
}

@end

@implementation AMModIssue
@end

@interface AMModsAuditResult ()
@property(nonatomic) BOOL blocking;
@property(nonatomic) BOOL hasIssues;
@end

@implementation AMModsAuditResult

- (void)setIssues:(NSArray<AMModIssue *> *)issues {
    _issues = issues;
    BOOL blocking = NO;
    for (AMModIssue *issue in issues) {
        if (issue.severity == AMModIssueSeverityBlocking) blocking = YES;
    }
    self.blocking = blocking;
    self.hasIssues = issues.count > 0;
}

@end

#pragma mark - Audit

@interface AMModsAudit ()
+ (nullable NSDictionary *)selectedProfile;
+ (nullable NSString *)selectedVersionId;
+ (NSArray<AMModInfo *> *)readModsInDirectory:(NSString *)modsDir;
@end

@implementation AMModsAudit

+ (NSComparisonResult)compareVersion:(NSString *)left to:(NSString *)right {
    return AMCompareVersionStrings(left ?: @"0", right ?: @"0");
}

+ (BOOL)version:(NSString *)version satisfiesRange:(NSString *)range {
    if (version.length == 0) return YES;
    if (range.length == 0) return YES;
    NSArray<NSString *> *alternatives = [range componentsSeparatedByString:@"||"];
    for (NSString *alternative in alternatives) {
        if (AMVersionSatisfiesSingleRange(version, alternative)) return YES;
    }
    return NO;
}

#pragma mark Instance detection

+ (nullable NSDictionary *)selectedProfile {
    id profile = PLProfiles.current.selectedProfile;
    return [profile isKindOfClass:NSDictionary.class] ? profile : nil;
}

+ (nullable NSString *)selectedVersionId {
    id value = [self selectedProfile][@"lastVersionId"];
    return [value isKindOfClass:NSString.class] ? value : nil;
}

+ (nullable NSString *)detectMCVersionForInstance:(NSString *)instanceDir {
    NSString *versionId = [self selectedVersionId];
    if (versionId.length == 0) return nil;
    NSRegularExpression *fabric = [NSRegularExpression regularExpressionWithPattern:@"^fabric-loader-[0-9.]+-(.+)$" options:0 error:nil];
    NSTextCheckingResult *match = [fabric firstMatchInString:versionId options:0 range:NSMakeRange(0, versionId.length)];
    if (match) return [versionId substringWithRange:[match rangeAtIndex:1]];
    NSRegularExpression *quilt = [NSRegularExpression regularExpressionWithPattern:@"^quilt-loader-[0-9.]+-(.+)$" options:0 error:nil];
    match = [quilt firstMatchInString:versionId options:0 range:NSMakeRange(0, versionId.length)];
    if (match) return [versionId substringWithRange:[match rangeAtIndex:1]];

    NSString *dir = instanceDir.length ? instanceDir : AMIdeasCurrentInstanceDir();
    NSString *jsonPath = [[dir stringByAppendingPathComponent:@"versions"]
        stringByAppendingPathComponent:[versionId stringByAppendingPathComponent:[versionId stringByAppendingPathExtension:@"json"]]];
    NSMutableDictionary *versionJSON = AMIdeasReadJSON(jsonPath);
    if (!versionJSON) {
        // A Forge or NeoForge profile carries the game version in its id, e.g. 1.12.2-forge-14.23.5.2860
        NSRegularExpression *loader = [NSRegularExpression regularExpressionWithPattern:@"^(\\d+\\.\\d+(\\.\\d+)?)-(forge|neoforge)-" options:0 error:nil];
        match = [loader firstMatchInString:versionId options:0 range:NSMakeRange(0, versionId.length)];
        if (match) return [versionId substringWithRange:[match rangeAtIndex:1]];
        return versionId;
    }
    id inherits = versionJSON[@"inheritsFrom"];
    if ([inherits isKindOfClass:NSString.class] && [inherits length]) {
        return inherits;
    }
    id ident = versionJSON[@"id"];
    return [ident isKindOfClass:NSString.class] ? ident : versionId;
}

+ (nullable NSString *)detectLoaderVersionForInstance:(NSString *)instanceDir {
    NSString *versionId = [self selectedVersionId];
    if (versionId.length == 0) return nil;
    NSRegularExpression *fabric = [NSRegularExpression regularExpressionWithPattern:@"^fabric-loader-([0-9.]+)-" options:0 error:nil];
    NSTextCheckingResult *match = [fabric firstMatchInString:versionId options:0 range:NSMakeRange(0, versionId.length)];
    if (match) return [versionId substringWithRange:[match rangeAtIndex:1]];
    NSRegularExpression *quilt = [NSRegularExpression regularExpressionWithPattern:@"^quilt-loader-([0-9.]+)-" options:0 error:nil];
    match = [quilt firstMatchInString:versionId options:0 range:NSMakeRange(0, versionId.length)];
    if (match) return [versionId substringWithRange:[match rangeAtIndex:1]];
    NSRegularExpression *forge = [NSRegularExpression regularExpressionWithPattern:@"-(?:forge|neoforge)-([0-9][0-9.]*)" options:0 error:nil];
    match = [forge firstMatchInString:versionId options:0 range:NSMakeRange(0, versionId.length)];
    if (match) return [versionId substringWithRange:[match rangeAtIndex:1]];
    return nil;
}

+ (nullable NSString *)detectLoaderNameForInstance:(NSString *)instanceDir {
    NSString *versionId = [self selectedVersionId] ?: @"";
    if ([versionId hasPrefix:@"fabric-loader-"]) return @"fabricloader";
    if ([versionId hasPrefix:@"quilt-loader-"]) return @"quilt_loader";
    if ([versionId containsString:@"-neoforge-"]) return @"neoforge";
    if ([versionId containsString:@"-forge-"]) return @"forge";
    return nil;
}

#pragma mark Metadata

static NSDictionary *AMJSONFromData(NSData *data) {
    if (!data.length) return nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [object isKindOfClass:NSDictionary.class] ? object : nil;
}

static NSString *AMStringValue(id value) {
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
    return nil;
}

static void AMFlushForgeDependency(NSString *depId, NSDictionary *block,
                                   NSMutableDictionary<NSString *, NSString *> *depends,
                                   NSMutableArray<NSString *> *mcRanges) {
    if (depId.length == 0) return;
    NSString *range = block[@"versionRange"] ?: @"*";
    NSString *mandatory = block[@"mandatory"] ?: @"true";
    if (![mandatory.lowercaseString isEqualToString:@"false"]) {
        depends[depId] = range;
    }
    if ([depId isEqualToString:@"minecraft"]) {
        [mcRanges addObject:range];
    }
}

/// Minimal reader for the parts of META-INF/mods.toml we care about: modId,
/// version, displayName and the [[dependencies.x]] blocks.
static void AMReadForgeMetadata(NSString *toml, AMModInfo *mod) {
    NSMutableDictionary<NSString *, NSString *> *depends = [NSMutableDictionary new];
    NSMutableArray<NSString *> *mcRanges = [NSMutableArray new];
    BOOL inDependencies = NO;
    NSString *pendingDependencyId = nil;
    NSMutableDictionary<NSString *, NSString *> *dependencyBlock = [NSMutableDictionary new];

    for (NSString *rawLine in [toml componentsSeparatedByString:@"\n"]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        if ([line hasPrefix:@"[[dependencies"]) {
            AMFlushForgeDependency(pendingDependencyId, dependencyBlock, depends, mcRanges);
            inDependencies = YES;
            dependencyBlock = [NSMutableDictionary new];
            pendingDependencyId = nil;
            continue;
        }
        if ([line hasPrefix:@"[["] || [line hasPrefix:@"["]) {
            AMFlushForgeDependency(pendingDependencyId, dependencyBlock, depends, mcRanges);
            inDependencies = NO;
            pendingDependencyId = nil;
            dependencyBlock = [NSMutableDictionary new];
            continue;
        }
        NSRange equals = [line rangeOfString:@"="];
        if (equals.location == NSNotFound) continue;
        NSString *key = [[line substringToIndex:equals.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSString *value = [[line substringFromIndex:equals.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([value hasPrefix:@"\""] && [value hasSuffix:@"\""] && value.length >= 2) {
            value = [value substringWithRange:NSMakeRange(1, value.length - 2)];
        }
        if (inDependencies) {
            if ([key isEqualToString:@"modId"]) {
                pendingDependencyId = value;
            } else {
                dependencyBlock[key] = value;
            }
            continue;
        }
        if ([key isEqualToString:@"modId"] && mod.modId.length == 0) mod.modId = value;
        else if ([key isEqualToString:@"version"] && mod.version.length == 0) mod.version = value;
        else if ([key isEqualToString:@"displayName"] && mod.name.length == 0) mod.name = value;
    }
    AMFlushForgeDependency(pendingDependencyId, dependencyBlock, depends, mcRanges);

    if (depends.count) mod.depends = depends;
    if (mcRanges.count) mod.minecraftRange = mcRanges;
}

static AMModInfo *AMReadModAtPath(NSString *path, BOOL enabled) {
    AMModInfo *mod = [AMModInfo new];
    mod.path = path;
    mod.fileName = path.lastPathComponent;
    mod.enabled = enabled;
    NSDictionary<NSString *, id> *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    mod.size = [attributes[NSFileSize] unsignedLongLongValue];

    NSError *error = nil;
    UZKArchive *archive = [[UZKArchive alloc] initWithPath:path error:&error];
    if (!archive) {
        mod.problem = localize(@"ideas.mods.unreadable", nil);
        return mod;
    }

    NSData *fabricData = [archive extractDataFromFile:@"fabric.mod.json" error:&error];
    NSDictionary *fabricJSON = AMJSONFromData(fabricData);
    if (fabricJSON) {
        mod.loader = AMModLoaderFabric;
        mod.modId = AMStringValue(fabricJSON[@"id"]) ?: @"";
        mod.version = AMStringValue(fabricJSON[@"version"]) ?: @"";
        mod.name = AMStringValue(fabricJSON[@"name"]) ?: mod.modId;
        id depends = fabricJSON[@"depends"];
        if ([depends isKindOfClass:NSDictionary.class]) {
            NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary new];
            NSMutableArray<NSString *> *mc = [NSMutableArray new];
            for (id key in depends) {
                NSString *range = AMStringValue(depends[key]);
                if (![key isKindOfClass:NSString.class] || !range) continue;
                map[key] = range;
                if ([key isEqualToString:@"minecraft"]) [mc addObject:range];
            }
            mod.depends = map;
            mod.minecraftRange = mc;
        }
        return mod;
    }

    NSData *quiltData = [archive extractDataFromFile:@"quilt.mod.json" error:&error];
    NSDictionary *quiltJSON = AMJSONFromData(quiltData);
    if (quiltJSON) {
        mod.loader = AMModLoaderQuilt;
        NSDictionary *loader = [quiltJSON[@"quilt_loader"] isKindOfClass:NSDictionary.class] ? quiltJSON[@"quilt_loader"] : nil;
        mod.modId = AMStringValue(loader[@"id"]) ?: @"";
        mod.version = AMStringValue(loader[@"version"]) ?: @"";
        mod.name = AMStringValue(loader[@"metadata"][@"name"]) ?: mod.modId;
        id depends = loader[@"depends"];
        if ([depends isKindOfClass:NSArray.class]) {
            NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary new];
            for (id entry in depends) {
                if (![entry isKindOfClass:NSDictionary.class]) continue;
                NSString *identifier = AMStringValue(entry[@"id"]);
                NSString *range = AMStringValue(entry[@"versions"]) ?: @"*";
                if (identifier.length) map[identifier] = range;
            }
            mod.depends = map;
        }
        return mod;
    }

    NSData *neoToml = [archive extractDataFromFile:@"META-INF/neoforge.mods.toml" error:&error];
    NSString *toml = neoToml.length ? [[NSString alloc] initWithData:neoToml encoding:NSUTF8StringEncoding] : nil;
    if (toml.length) {
        mod.loader = AMModLoaderNeoForge;
        AMReadForgeMetadata(toml, mod);
        return mod;
    }

    NSData *forgeToml = [archive extractDataFromFile:@"META-INF/mods.toml" error:&error];
    toml = forgeToml.length ? [[NSString alloc] initWithData:forgeToml encoding:NSUTF8StringEncoding] : nil;
    if (toml.length) {
        mod.loader = AMModLoaderForge;
        AMReadForgeMetadata(toml, mod);
        return mod;
    }

    NSData *legacyInfo = [archive extractDataFromFile:@"mcmod.info" error:&error];
    NSDictionary *legacyJSON = AMJSONFromData(legacyInfo);
    id firstLegacy = legacyJSON[@"modList"] ?: legacyJSON;
    if ([firstLegacy isKindOfClass:NSArray.class] && [firstLegacy count]) {
        firstLegacy = [firstLegacy firstObject];
    }
    if ([firstLegacy isKindOfClass:NSDictionary.class]) {
        mod.loader = AMModLoaderForge;
        mod.modId = AMStringValue([firstLegacy objectForKey:@"modid"]) ?: @"";
        mod.version = AMStringValue([firstLegacy objectForKey:@"version"]) ?: @"";
        mod.name = AMStringValue([firstLegacy objectForKey:@"name"]) ?: mod.modId;
        return mod;
    }

    mod.loader = AMModLoaderUnknown;
    mod.problem = localize(@"ideas.mods.unreadable", nil);
    return mod;
}

#pragma mark Audit

+ (NSArray<AMModInfo *> *)readModsInDirectory:(NSString *)modsDir {
    NSMutableArray<AMModInfo *> *mods = [NSMutableArray new];
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:modsDir error:nil];
    for (NSString *entry in [entries sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)]) {
        if ([entry hasPrefix:@"."]) continue;
        NSString *lower = entry.lowercaseString;
        if (![lower hasSuffix:@".jar"] && ![lower hasSuffix:@".jar.disabled"]) continue;
        NSString *path = [modsDir stringByAppendingPathComponent:entry];
        [mods addObject:AMReadModAtPath(path, AMIdeasModFileEnabled(entry))];
    }
    return mods;
}

+ (AMModsAuditResult *)auditInstance:(NSString *)instanceDir
                           mcVersion:(NSString *)mcVersion
                            renderer:(NSString *)renderer {
    AMModsAuditResult *result = [AMModsAuditResult new];
    NSString *dir = instanceDir.length ? instanceDir : AMIdeasCurrentInstanceDir();
    NSString *modsDir = [dir stringByAppendingPathComponent:@"mods"];

    result.mcVersion = mcVersion.length ? mcVersion : ([self detectMCVersionForInstance:dir] ?: @"");
    result.loaderVersion = [self detectLoaderVersionForInstance:dir] ?: @"";
    result.renderer = renderer.length ? renderer : ([PLProfiles resolveKeyForCurrentProfile:@"renderer"] ?: @"");
    result.mods = [self readModsInDirectory:modsDir];

    NSMutableArray<AMModIssue *> *issues = [NSMutableArray new];
    NSMutableDictionary<NSString *, AMModInfo *> *enabledById = [NSMutableDictionary new];
    NSMutableDictionary<NSString *, NSMutableArray<AMModInfo *> *> *allByFileName = [NSMutableDictionary new];

    for (AMModInfo *mod in result.mods) {
        NSString *baseName = mod.fileName;
        if ([baseName.lowercaseString hasSuffix:@".disabled"]) {
            baseName = [baseName substringToIndex:baseName.length - @".disabled".length];
        }
        if (!allByFileName[baseName]) allByFileName[baseName] = [NSMutableArray new];
        [allByFileName[baseName] addObject:mod];

        if (!mod.enabled) continue;
        if (mod.modId.length) {
            if (enabledById[mod.modId]) {
                AMModIssue *issue = [AMModIssue new];
                issue.title = [NSString stringWithFormat:localize(@"ideas.mods.dup_id", nil), mod.modId];
                issue.detail = [NSString stringWithFormat:@"%@\n%@", enabledById[mod.modId].fileName, mod.fileName];
                issue.severity = AMModIssueSeverityWarning;
                issue.paths = @[enabledById[mod.modId].path, mod.path];
                issue.fixTitle = localize(@"ideas.mods.disable_this", nil);
                [issues addObject:issue];
            } else {
                enabledById[mod.modId] = mod;
            }
        }
        if (mod.problem.length) {
            AMModIssue *issue = [AMModIssue new];
            issue.title = mod.fileName;
            issue.detail = mod.problem;
            issue.severity = AMModIssueSeverityInfo;
            issue.paths = @[mod.path];
            [issues addObject:issue];
        }
    }

    for (NSString *baseName in allByFileName) {
        NSArray<AMModInfo *> *copies = allByFileName[baseName];
        if (copies.count < 2) continue;
        NSMutableArray<NSString *> *paths = [NSMutableArray new];
        for (AMModInfo *copy in copies) [paths addObject:copy.path];
        AMModIssue *issue = [AMModIssue new];
        issue.title = [NSString stringWithFormat:localize(@"ideas.mods.dup_disabled", nil), baseName];
        issue.detail = localize(@"ideas.mods.dup_disabled.detail", nil);
        issue.severity = AMModIssueSeverityInfo;
        issue.paths = paths;
        [issues addObject:issue];
    }

    // Dependency pass: the loader floor is the one that stops a launch outright.
    NSString *loaderKey = [self detectLoaderNameForInstance:dir];
    for (AMModInfo *mod in result.mods) {
        if (!mod.enabled) continue;
        for (NSString *depId in mod.depends) {
            NSString *range = mod.depends[depId];
            if ([depId isEqualToString:@"java"]) continue;
            if ([depId isEqualToString:@"minecraft"]) {
                if (result.mcVersion.length && ![self version:result.mcVersion satisfiesRange:range]) {
                    AMModIssue *issue = [AMModIssue new];
                    issue.title = [NSString stringWithFormat:localize(@"ideas.mods.mc_mismatch", nil), mod.displayName];
                    issue.detail = [NSString stringWithFormat:localize(@"ideas.mods.mc_mismatch.detail", nil),
                                    result.mcVersion, range, mod.version ?: @"?"];
                    issue.severity = AMModIssueSeverityWarning;
                    issue.paths = @[mod.path];
                    issue.fixTitle = localize(@"ideas.mods.disable_this", nil);
                    [issues addObject:issue];
                }
                continue;
            }
            BOOL isLoader = [depId isEqualToString:@"fabricloader"] || [depId isEqualToString:@"forge"]
                || [depId isEqualToString:@"neoforge"] || [depId isEqualToString:@"quilt_loader"];
            if (isLoader && loaderKey.length && [depId isEqualToString:loaderKey] && result.loaderVersion.length) {
                if (![self version:result.loaderVersion satisfiesRange:range]) {
                    AMModIssue *issue = [AMModIssue new];
                    issue.title = [NSString stringWithFormat:localize(@"ideas.mods.loader_too_old", nil), mod.displayName];
                    issue.detail = [NSString stringWithFormat:localize(@"ideas.mods.loader_too_old.detail", nil),
                                    result.loaderVersion, range, mod.version ?: @"?"];
                    issue.severity = AMModIssueSeverityBlocking;
                    issue.paths = @[mod.path];
                    issue.fixTitle = localize(@"ideas.mods.disable_this", nil);
                    [issues addObject:issue];
                }
                continue;
            }
            if (isLoader) continue;
            if (enabledById[depId]) continue;
            // Anything the game itself provides, and the loaders' own modules, are not mods.
            if ([depId hasPrefix:@"minecraft"] || [depId hasPrefix:@"java"] || [depId hasPrefix:@"fabric"])
                continue;
            AMModIssue *issue = [AMModIssue new];
            issue.title = [NSString stringWithFormat:localize(@"ideas.mods.missing_dep", nil), mod.displayName];
            issue.detail = [NSString stringWithFormat:localize(@"ideas.mods.missing_dep.detail", nil), depId, range];
            issue.severity = AMModIssueSeverityWarning;
            issue.paths = @[mod.path];
            issue.modrinthQuery = depId;
            [issues addObject:issue];
        }
    }

    // Known conflicts that cost him real time before.
    AMModInfo *essential = enabledById[@"essential"] ?: enabledById[@"essential-container"];
    AMModInfo *mixinBooter = enabledById[@"mixinbooter"];
    if (essential && mixinBooter && [self compareVersion:mixinBooter.version to:@"12.7"] != NSOrderedAscending) {
        AMModIssue *issue = [AMModIssue new];
        issue.title = localize(@"ideas.mods.conflict.essential_mixinbooter", nil);
        issue.detail = [NSString stringWithFormat:localize(@"ideas.mods.conflict.essential_mixinbooter.detail", nil), mixinBooter.version];
        issue.severity = AMModIssueSeverityBlocking;
        issue.paths = @[essential.path, mixinBooter.path];
        issue.fixTitle = localize(@"ideas.mods.disable_this", nil);
        [issues addObject:issue];
    }
    AMModInfo *optifine = enabledById[@"optifine"] ?: enabledById[@"optifabric"];
    AMModInfo *sodium = enabledById[@"sodium"];
    if (optifine && sodium) {
        AMModIssue *issue = [AMModIssue new];
        issue.title = localize(@"ideas.mods.conflict.optifine_sodium", nil);
        issue.detail = localize(@"ideas.mods.conflict.optifine_sodium.detail", nil);
        issue.severity = AMModIssueSeverityWarning;
        issue.paths = @[optifine.path, sodium.path];
        issue.fixTitle = localize(@"ideas.mods.disable_this", nil);
        [issues addObject:issue];
    }
    AMModInfo *iris = enabledById[@"iris"] ?: enabledById[@"oculus"];
    if (iris && optifine) {
        AMModIssue *issue = [AMModIssue new];
        issue.title = localize(@"ideas.mods.conflict.iris_optifine", nil);
        issue.detail = localize(@"ideas.mods.conflict.iris_optifine.detail", nil);
        issue.severity = AMModIssueSeverityWarning;
        issue.paths = @[iris.path, optifine.path];
        issue.fixTitle = localize(@"ideas.mods.disable_this", nil);
        [issues addObject:issue];
    }
    // Shader packs need a GL 3.3 context; gl4es stops at 2.1 and MobileGL is GLES.
    BOOL rendererHasDesktopGL = [result.renderer containsString:@"OSMesa"] || [result.renderer.lowercaseString containsString:@"zink"];
    if (!rendererHasDesktopGL && (iris || optifine)) {
        AMModIssue *issue = [AMModIssue new];
        issue.title = localize(@"ideas.mods.shaders_on_gles", nil);
        issue.detail = [NSString stringWithFormat:localize(@"ideas.mods.shaders_on_gles.detail", nil), result.renderer ?: @"?"];
        issue.severity = AMModIssueSeverityInfo;
        issue.paths = @[];
        [issues addObject:issue];
    }

    result.issues = issues;
    return result;
}

#pragma mark Fixes

+ (BOOL)setMod:(AMModInfo *)mod enabled:(BOOL)enabled error:(NSError **)error {
    if (!mod.path.length) return NO;
    NSString *newPath = AMIdeasSetModFileEnabled(mod.path, enabled, error);
    if (!newPath) return NO;
    mod.path = newPath;
    mod.fileName = newPath.lastPathComponent;
    mod.enabled = enabled;
    return YES;
}

static NSString *AMSafeModeDirectory(NSString *instanceDir) {
    return [[instanceDir stringByAppendingPathComponent:@"mods_disabled"] stringByAppendingPathComponent:@"safemode"];
}

+ (BOOL)safeModeActiveForInstance:(NSString *)instanceDir {
    return [NSFileManager.defaultManager fileExistsAtPath:[AMSafeModeDirectory(instanceDir) stringByAppendingPathComponent:@".active"]];
}

+ (BOOL)enterSafeModeForInstance:(NSString *)instanceDir error:(NSError **)error {
    if (instanceDir.length == 0) return NO;
    NSString *modsDir = [instanceDir stringByAppendingPathComponent:@"mods"];
    NSString *target = AMSafeModeDirectory(instanceDir);
    if (!AMIdeasEnsureDirectory(target)) return NO;
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:modsDir error:nil];
    NSUInteger moved = 0;
    for (NSString *entry in entries) {
        if (![entry.lowercaseString hasSuffix:@".jar"]) continue;
        NSString *source = [modsDir stringByAppendingPathComponent:entry];
        NSString *dest = [target stringByAppendingPathComponent:entry];
        [NSFileManager.defaultManager removeItemAtPath:dest error:nil];
        if ([NSFileManager.defaultManager moveItemAtPath:source toPath:dest error:error]) moved++;
    }
    [[NSData data] writeToFile:[target stringByAppendingPathComponent:@".active"] atomically:YES];
    NSLog(@"[AMModsAudit] safe mode on, moved %lu jars", (unsigned long)moved);
    return moved > 0;
}

+ (BOOL)leaveSafeModeForInstance:(NSString *)instanceDir error:(NSError **)error {
    if (instanceDir.length == 0) return NO;
    NSString *modsDir = [instanceDir stringByAppendingPathComponent:@"mods"];
    NSString *source = AMSafeModeDirectory(instanceDir);
    AMIdeasEnsureDirectory(modsDir);
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:source error:nil];
    for (NSString *entry in entries) {
        if (![entry.lowercaseString hasSuffix:@".jar"]) continue;
        NSString *from = [source stringByAppendingPathComponent:entry];
        NSString *to = [modsDir stringByAppendingPathComponent:entry];
        [NSFileManager.defaultManager removeItemAtPath:to error:nil];
        [NSFileManager.defaultManager moveItemAtPath:from toPath:to error:error];
    }
    [NSFileManager.defaultManager removeItemAtPath:[source stringByAppendingPathComponent:@".active"] error:nil];
    return YES;
}

#pragma mark Mod sets

static NSString *const kModSetsKey = @"modSets";

+ (NSArray<NSString *> *)modSetNamesForInstance:(NSString *)instanceDir {
    NSDictionary *sets = AMIdeasInstanceMeta(instanceDir)[kModSetsKey];
    if (![sets isKindOfClass:NSDictionary.class]) return @[];
    return [sets.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

+ (BOOL)saveModSet:(NSString *)name forInstance:(NSString *)instanceDir error:(NSError **)error {
    if (name.length == 0) return NO;
    NSString *modsDir = [instanceDir stringByAppendingPathComponent:@"mods"];
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:modsDir error:nil];
    NSMutableDictionary<NSString *, NSNumber *> *state = [NSMutableDictionary new];
    for (NSString *entry in entries) {
        NSString *lower = entry.lowercaseString;
        if (![lower hasSuffix:@".jar"] && ![lower hasSuffix:@".jar.disabled"]) continue;
        state[entry] = @(AMIdeasModFileEnabled(entry));
    }
    NSMutableDictionary *meta = AMIdeasInstanceMeta(instanceDir);
    NSMutableDictionary *sets = [meta[kModSetsKey] isKindOfClass:NSDictionary.class]
        ? [meta[kModSetsKey] mutableCopy] : [NSMutableDictionary new];
    sets[name] = state;
    meta[kModSetsKey] = sets;
    AMIdeasWriteJSON(meta, [instanceDir stringByAppendingPathComponent:@"amethyst_instance.json"]);
    return YES;
}

+ (NSDictionary *)modSetState:(NSString *)name forInstance:(NSString *)instanceDir {
    NSDictionary *sets = AMIdeasInstanceMeta(instanceDir)[kModSetsKey];
    id state = sets[name];
    return [state isKindOfClass:NSDictionary.class] ? state : nil;
}

+ (NSArray<NSString *> *)enabledFilesInModSet:(NSString *)name forInstance:(NSString *)instanceDir {
    NSDictionary *state = [self modSetState:name forInstance:instanceDir];
    NSMutableArray<NSString *> *enabled = [NSMutableArray new];
    for (NSString *file in state) {
        if ([state[file] boolValue]) [enabled addObject:file];
    }
    return [enabled sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

+ (BOOL)applyModSet:(NSString *)name forInstance:(NSString *)instanceDir error:(NSError **)error {
    NSDictionary *state = [self modSetState:name forInstance:instanceDir];
    if (!state) return NO;
    NSString *modsDir = [instanceDir stringByAppendingPathComponent:@"mods"];
    for (NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:modsDir error:nil]) {
        NSString *lower = entry.lowercaseString;
        if (![lower hasSuffix:@".jar"] && ![lower hasSuffix:@".jar.disabled"]) continue;
        NSString *base = entry;
        if ([lower hasSuffix:@".disabled"]) base = [entry substringToIndex:entry.length - @".disabled".length];
        NSNumber *wanted = state[entry] ?: state[base];
        if (!wanted) continue;
        AMIdeasSetModFileEnabled([modsDir stringByAppendingPathComponent:entry], wanted.boolValue, error);
    }
    return YES;
}

+ (BOOL)deleteModSet:(NSString *)name forInstance:(NSString *)instanceDir {
    NSMutableDictionary *meta = AMIdeasInstanceMeta(instanceDir);
    NSMutableDictionary *sets = [meta[kModSetsKey] isKindOfClass:NSDictionary.class]
        ? [meta[kModSetsKey] mutableCopy] : [NSMutableDictionary new];
    if (!sets[name]) return NO;
    [sets removeObjectForKey:name];
    meta[kModSetsKey] = sets;
    return AMIdeasWriteJSON(meta, [instanceDir stringByAppendingPathComponent:@"amethyst_instance.json"]);
}

@end
