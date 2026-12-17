#import "AMDiagnostics.h"

#import "AMIdeas.h"
#import "jit/BuiltinJIT.h"
#import "HostManagerBridge.h"
#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "UIKit+hook.h"
#import "config.h"
#import "utils.h"

static NSString *const kSessionsFile = @"amethyst_sessions.json";
static NSString *const kJITAttemptsFile = @"amethyst_jit_attempts.json";

@implementation AMSessionRecord
@end

@interface AMDiagnostics ()
+ (NSString *)sessionsPath;
+ (NSString *)latestLogPath;
+ (NSArray<NSString *> *)modFileNamesInInstance:(NSString *)instanceDir;
+ (NSString *)jitAttemptsPath;
+ (NSString *)exitCodeExplanation:(int)code;
+ (NSString *)reportTextForInstance:(NSString *)instanceDir;
+ (NSMutableArray<NSMutableDictionary *> *)loadSessions;
+ (void)saveSessions:(NSArray<NSDictionary *> *)sessions;
@end

@implementation AMDiagnostics

#pragma mark - Session journal

+ (NSString *)sessionsPath {
    return [AMIdeasHome() stringByAppendingPathComponent:kSessionsFile];
}

+ (NSMutableArray<NSMutableDictionary *> *)loadSessions {
    NSMutableDictionary *root = AMIdeasReadJSON([self sessionsPath]);
    NSArray *sessions = root[@"sessions"];
    return [sessions isKindOfClass:NSArray.class] ? [sessions mutableCopy] : [NSMutableArray new];
}

+ (void)saveSessions:(NSArray<NSDictionary *> *)sessions {
    AMIdeasWriteJSON(@{@"sessions": sessions}, [self sessionsPath]);
}

+ (NSArray<NSString *> *)modFileNamesInInstance:(NSString *)instanceDir {
    NSString *modsDir = [instanceDir stringByAppendingPathComponent:@"mods"];
    NSMutableArray<NSString *> *names = [NSMutableArray new];
    for (NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:modsDir error:nil]) {
        NSString *lower = entry.lowercaseString;
        if ([lower hasSuffix:@".jar"] || [lower hasSuffix:@".jar.disabled"]) {
            [names addObject:entry];
        }
    }
    return [names sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

+ (void)beginSessionForInstance:(NSString *)instanceDir
                       renderer:(NSString *)renderer
                      mcVersion:(NSString *)mcVersion
                       modCount:(NSInteger)modCount {
    NSString *dir = instanceDir.length ? instanceDir : AMIdeasCurrentInstanceDir();
    NSMutableArray<NSMutableDictionary *> *sessions = [self loadSessions];
    NSMutableDictionary *entry = [@{
        @"date": AMIdeasTimestamp(),
        @"startedAt": @([NSDate.date timeIntervalSince1970]),
        @"instance": dir.lastPathComponent ?: @"",
        @"instancePath": dir ?: @"",
        @"renderer": renderer ?: @"",
        @"mcVersion": mcVersion ?: @"",
        @"loaderVersion": [AMModsAudit detectLoaderVersionForInstance:dir] ?: @"",
        @"modCount": @(modCount),
        @"exitCode": @(0),
        @"duration": @(0),
        @"crashed": @NO,
        @"pending": @YES,
        @"mods": [self modFileNamesInInstance:dir],
    } mutableCopy];
    [sessions addObject:entry];
    while (sessions.count > 20) [sessions removeObjectAtIndex:0];
    [self saveSessions:sessions];
}

+ (void)endSessionWithExitCode:(int)code {
    NSMutableArray<NSMutableDictionary *> *sessions = [self loadSessions];
    NSMutableDictionary *entry = nil;
    for (NSMutableDictionary *candidate in sessions.reverseObjectEnumerator) {
        if ([candidate[@"pending"] boolValue]) {
            entry = candidate;
            break;
        }
    }
    if (!entry) return;
    double started = [entry[@"startedAt"] doubleValue];
    entry[@"pending"] = @NO;
    entry[@"exitCode"] = @(code);
    entry[@"duration"] = @(MAX(0.0, [NSDate.date timeIntervalSince1970] - started));
    entry[@"crashed"] = @(code != 0);
    entry[@"summary"] = code == 0 ? localize(@"ideas.diag.session.ok", nil) : [self exitCodeExplanation:code];
    [self saveSessions:sessions];
}

+ (NSArray<AMSessionRecord *> *)recentSessionsForInstance:(NSString *)instanceDir limit:(NSUInteger)limit {
    NSMutableArray<AMSessionRecord *> *records = [NSMutableArray new];
    NSString *wanted = instanceDir.lastPathComponent;
    NSArray<NSDictionary *> *sessions = [self loadSessions];
    for (NSDictionary *entry in sessions.reverseObjectEnumerator) {
        if ([entry[@"pending"] boolValue]) continue;
        if (wanted.length && entry[@"instance"] && ![entry[@"instance"] isEqualToString:wanted]) continue;
        AMSessionRecord *record = [AMSessionRecord new];
        record.date = entry[@"date"] ?: @"";
        record.instance = entry[@"instance"] ?: @"";
        record.renderer = entry[@"renderer"] ?: @"";
        record.mcVersion = entry[@"mcVersion"] ?: @"";
        record.loaderVersion = entry[@"loaderVersion"] ?: @"";
        record.exitCode = [entry[@"exitCode"] integerValue];
        record.duration = [entry[@"duration"] doubleValue];
        record.modCount = [entry[@"modCount"] integerValue];
        record.crashed = [entry[@"crashed"] boolValue];
        record.summary = entry[@"summary"] ?: @"";
        [records addObject:record];
        if (records.count >= limit) break;
    }
    return records;
}

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)changesSinceLastGoodLaunch:(NSString *)instanceDir {
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *changes = [NSMutableArray new];
    NSString *dir = instanceDir.length ? instanceDir : AMIdeasCurrentInstanceDir();
    NSArray<NSDictionary *> *sessions = [self loadSessions];
    NSDictionary *lastGood = nil;
    for (NSDictionary *entry in sessions.reverseObjectEnumerator) {
        if ([entry[@"pending"] boolValue]) continue;
        if ([entry[@"exitCode"] integerValue] != 0) continue;
        if (![entry[@"mods"] isKindOfClass:NSArray.class]) continue;
        lastGood = entry;
        break;
    }
    if (!lastGood) return changes;

    NSSet<NSString *> *before = [NSSet setWithArray:lastGood[@"mods"] ?: @[]];
    NSSet<NSString *> *after = [NSSet setWithArray:[self modFileNamesInInstance:dir]];
    NSMutableSet<NSString *> *added = [after mutableCopy];
    [added minusSet:before];
    NSMutableSet<NSString *> *removed = [before mutableCopy];
    [removed minusSet:after];
    for (NSString *name in added) {
        [changes addObject:@{@"title": localize(@"ideas.diag.change.mod_added", nil), @"detail": name}];
    }
    for (NSString *name in removed) {
        [changes addObject:@{@"title": localize(@"ideas.diag.change.mod_removed", nil), @"detail": name}];
    }

    NSString *renderer = [PLProfiles resolveKeyForCurrentProfile:@"renderer"] ?: @"";
    NSString *beforeRenderer = lastGood[@"renderer"] ?: @"";
    if (beforeRenderer.length && ![renderer isEqualToString:beforeRenderer]) {
        [changes addObject:@{@"title": localize(@"ideas.diag.change.renderer", nil),
                             @"detail": [NSString stringWithFormat:@"%@ → %@", beforeRenderer, renderer]}];
    }
    return changes;
}

+ (BOOL)crashLoopDetectedForInstance:(NSString *)instanceDir {
    NSArray<AMSessionRecord *> *records = [self recentSessionsForInstance:instanceDir limit:3];
    if (records.count < 2) return NO;
    NSMutableArray<NSNumber *> *failureTimes = [NSMutableArray new];
    for (AMSessionRecord *record in records) {
        if (!record.crashed) return NO;
        [failureTimes addObject:@(record.duration)];
    }
    // Two failures whose runs together were short: the classic crash-on-start loop.
    double total = 0;
    for (NSNumber *duration in failureTimes) total += duration.doubleValue;
    return total < 600;
}

#pragma mark - Log

+ (NSString *)latestLogPath {
    return [AMIdeasHome() stringByAppendingPathComponent:@"latestlog.txt"];
}

static NSString *AMTailOfFile(NSString *path, NSUInteger bytes) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return nil;
    unsigned long long size = [handle seekToEndOfFile];
    unsigned long long start = size > bytes ? size - bytes : 0;
    [handle seekToFileOffset:start];
    NSData *data = [handle readDataToEndOfFile];
    [handle closeFile];
    if (!data.length) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)findingsForLogAtPath:(NSString *)path
                                                                     mods:(NSArray<AMModInfo *> *)mods {
    NSString *logPath = path.length ? path : [self latestLogPath];
    NSString *text = AMTailOfFile(logPath, 512 * 1024);
    if (!text.length) {
        return @[@{@"title": localize(@"ideas.diag.log.missing", nil), @"detail": logPath ?: @"-"}];
    }

    NSMutableArray<NSDictionary<NSString *, NSString *> *> *findings = [NSMutableArray new];
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];

    void (^addFinding)(NSString *, NSString *) = ^(NSString *title, NSString *detail) {
        [findings addObject:@{@"title": title, @"detail": detail ?: @""}];
    };

    NSString *firstException = nil;
    NSString *mixinClass = nil;
    BOOL sawOOM = NO, sawLoaderDep = NO, sawClassVersion = NO, sawLoopback = NO, sawGL = NO;
    for (NSString *line in lines) {
        if (!firstException && [line containsString:@"Exception in thread"]) {
            firstException = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        }
        if ([line containsString:@"Mixin apply failed"] || [line containsString:@"MixinApplyError"]) {
            if (!mixinClass) mixinClass = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        }
        if ([line containsString:@"OutOfMemoryError"]) sawOOM = YES;
        if ([line containsString:@"Missing or unsupported mandatory dependencies"]
            || [line containsString:@"requires version"]) sawLoaderDep = YES;
        if ([line containsString:@"UnsupportedClassVersionError"]) sawClassVersion = YES;
        if ([line containsString:@"ConnectionReset"] || [line containsString:@"10.7.0.1"]) sawLoopback = YES;
        if ([line containsString:@"GL_INVALID"] || [line containsString:@"GL error"]) sawGL = YES;
    }

    if (sawLoopback) {
        addFinding(localize(@"ideas.diag.log.jit_loopback", nil), localize(@"ideas.diag.log.jit_loopback.detail", nil));
    }
    if (sawLoaderDep) {
        addFinding(localize(@"ideas.diag.log.loader_dep", nil), localize(@"ideas.diag.log.loader_dep.detail", nil));
    }
    if (sawOOM) {
        addFinding(localize(@"ideas.diag.log.oom", nil), localize(@"ideas.diag.log.oom.detail", nil));
    }
    if (sawClassVersion) {
        addFinding(localize(@"ideas.diag.log.class_version", nil), localize(@"ideas.diag.log.class_version.detail", nil));
    }
    if (mixinClass.length) {
        addFinding(localize(@"ideas.diag.log.mixin", nil), mixinClass);
    }
    if (sawGL) {
        addFinding(localize(@"ideas.diag.log.gl", nil), localize(@"ideas.diag.log.gl.detail", nil));
    }
    if (firstException.length) {
        addFinding(localize(@"ideas.diag.log.exception", nil), firstException);
    }
    if (findings.count == 0) {
        addFinding(localize(@"ideas.diag.log.clean", nil), localize(@"ideas.diag.log.clean.detail", nil));
    }
    return findings;
}

+ (NSString *)exitCodeExplanation:(int)code {
    switch (code) {
        case 0: return localize(@"ideas.diag.exit.0", nil);
        case 1: return localize(@"ideas.diag.exit.1", nil);
        case 134: return localize(@"ideas.diag.exit.134", nil);
        case 137: return localize(@"ideas.diag.exit.137", nil);
        case 139: return localize(@"ideas.diag.exit.139", nil);
        case 143: return localize(@"ideas.diag.exit.143", nil);
        default: return [NSString stringWithFormat:localize(@"ideas.diag.exit.other", nil), code];
    }
}

#pragma mark - Report

+ (NSString *)reportTextForInstance:(NSString *)instanceDir {
    NSString *dir = instanceDir.length ? instanceDir : AMIdeasCurrentInstanceDir();
    NSMutableString *text = [NSMutableString string];
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    [text appendFormat:@"Angel Aura Amethyst %@ (%s/%s)\n",
        info[@"CFBundleShortVersionString"] ?: @"?", CONFIG_BRANCH, CONFIG_COMMIT];
    [text appendFormat:@"device: %@ / %@ / %@\n", [HostManager GetModelName],
        UIDevice.currentDevice.completeOSVersion ?: UIDevice.currentDevice.systemVersion,
        NSProcessInfo.processInfo.operatingSystemVersionString ?: @""];
    [text appendFormat:@"instance: %@\n", dir.lastPathComponent ?: @"-"];
    [text appendFormat:@"renderer: %@\n", [PLProfiles resolveKeyForCurrentProfile:@"renderer"] ?: @"-"];
    [text appendFormat:@"mc: %@ loader: %@\n",
        [AMModsAudit detectMCVersionForInstance:dir] ?: @"-",
        [AMModsAudit detectLoaderVersionForInstance:dir] ?: @"-"];
    [text appendFormat:@"memory: %ld MB (auto: %@) entitlement: %@\n",
        (long)getPrefInt(@"java.allocated_memory"),
        getPrefBool(@"java.auto_ram") ? @"on" : @"off",
        getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit") ? @"yes" : @"no"];

    AMModsAuditResult *audit = [AMModsAudit auditInstance:dir mcVersion:nil renderer:nil];
    [text appendFormat:@"mods: %lu\n", (unsigned long)audit.mods.count];
    for (AMModIssue *issue in audit.issues) {
        [text appendFormat:@"- [%ld] %@: %@\n", (long)issue.severity, issue.title, issue.detail];
    }

    [text appendString:@"\nsessions:\n"];
    for (AMSessionRecord *record in [self recentSessionsForInstance:dir limit:5]) {
        [text appendFormat:@"- %@ %@ %@ exit=%ld %.0fs mods=%ld\n", record.date, record.renderer,
            record.crashed ? @"FAIL" : @"ok", (long)record.exitCode, record.duration, (long)record.modCount];
    }

    [text appendString:@"\nfindings:\n"];
    for (NSDictionary *finding in [self findingsForLogAtPath:nil mods:audit.mods]) {
        [text appendFormat:@"- %@: %@\n", finding[@"title"], finding[@"detail"]];
    }
    return text;
}

+ (NSURL *)writeReportForInstance:(NSString *)instanceDir error:(NSError **)error {
    NSString *dir = instanceDir.length ? instanceDir : AMIdeasCurrentInstanceDir();
    NSString *text = [self reportTextForInstance:dir];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"yyyyMMdd-HHmm";
    NSString *name = [NSString stringWithFormat:@"amethyst-report-%@.txt", [formatter stringFromDate:NSDate.date]];
    NSString *path = [dir stringByAppendingPathComponent:name];
    if (![text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:error]) {
        return nil;
    }
    return [NSURL fileURLWithPath:path];
}

#pragma mark - Installation health

+ (NSArray<NSDictionary<NSString *, id> *> *)installationChecks {
    NSMutableArray<NSDictionary<NSString *, id> *> *checks = [NSMutableArray new];
    void (^add)(NSString *, BOOL, NSString *) = ^(NSString *title, BOOL ok, NSString *detail) {
        [checks addObject:@{@"title": title, @"ok": @(ok), @"detail": detail ?: @""}];
    };

    add(localize(@"ideas.diag.check.jit_entitlement", nil), getEntitlementValue(@"get-task-allow"),
        getEntitlementValue(@"get-task-allow") ? localize(@"ideas.diag.check.present", nil) : localize(@"ideas.diag.check.missing", nil));

    NSURL *helper = [NSBundle.mainBundle.builtInPlugInsURL URLByAppendingPathComponent:@"AmethystJITHelper.appex"];
    BOOL helperOK = [NSBundle bundleWithURL:helper].bundleIdentifier.length > 0;
    add(localize(@"ideas.diag.check.jit_helper", nil), helperOK,
        helperOK ? localize(@"ideas.diag.check.present", nil) : localize(@"ideas.diag.check.missing", nil));

    BOOL pairing = BuiltinJIT.shared.hasPairingFile;
    add(localize(@"ideas.diag.check.pairing", nil), pairing,
        pairing ? (BuiltinJIT.shared.pairingFileName ?: localize(@"ideas.diag.check.present", nil))
                : localize(@"ideas.diag.check.missing", nil));

    NSString *runtimeDir = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"java_runtimes"];
    NSArray *runtimes = [NSFileManager.defaultManager contentsOfDirectoryAtPath:runtimeDir error:nil];
    add(localize(@"ideas.diag.check.runtime", nil), runtimes.count > 0,
        runtimes.count ? [runtimes componentsJoinedByString:@", "] : localize(@"ideas.diag.check.missing", nil));

    BOOL memoryEntitlement = getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit");
    add(localize(@"ideas.diag.check.memory_entitlement", nil), memoryEntitlement,
        memoryEntitlement ? localize(@"ideas.diag.check.present", nil) : localize(@"ideas.diag.check.missing", nil));

    NSString *controlName = getPrefObject(@"control.default_ctrl") ?: @"";
    NSString *controlPath = [NSString stringWithFormat:@"%s/controlmap/%@", getenv("AME_HOME"), controlName];
    NSMutableDictionary *controlJSON = AMIdeasReadJSON(controlPath);
    add(localize(@"ideas.diag.check.controls", nil), controlJSON != nil, controlPath);

    NSError *error = nil;
    NSDictionary *fs = [NSFileManager.defaultManager attributesOfFileSystemForPath:AMIdeasHome() error:&error];
    unsigned long long freeBytes = [fs[NSFileSystemFreeSize] unsignedLongLongValue];
    add(localize(@"ideas.diag.check.disk", nil), freeBytes > 1024ULL * 1024 * 1024,
        AMIdeasHumanBytes(freeBytes));

    return checks;
}

#pragma mark - JIT attempts

+ (NSString *)jitAttemptsPath {
    return [AMIdeasHome() stringByAppendingPathComponent:kJITAttemptsFile];
}

+ (void)recordJITAttempt:(BOOL)success duration:(NSTimeInterval)duration note:(NSString *)note {
    NSMutableDictionary *root = AMIdeasReadJSON([self jitAttemptsPath]) ?: [NSMutableDictionary new];
    NSMutableArray *attempts = [root[@"attempts"] isKindOfClass:NSArray.class] ? [root[@"attempts"] mutableCopy] : [NSMutableArray new];
    [attempts addObject:@{
        @"date": AMIdeasTimestamp(),
        @"ok": @(success),
        @"seconds": @(round(duration * 10) / 10.0),
        @"note": note ?: @"",
    }];
    while (attempts.count > 20) [attempts removeObjectAtIndex:0];
    root[@"attempts"] = attempts;
    AMIdeasWriteJSON(root, [self jitAttemptsPath]);
}

+ (NSArray<NSDictionary<NSString *, id> *> *)jitAttempts {
    NSDictionary *root = AMIdeasReadJSON([self jitAttemptsPath]);
    NSArray *attempts = root[@"attempts"];
    return [attempts isKindOfClass:NSArray.class] ? attempts.reverseObjectEnumerator.allObjects : @[];
}

#pragma mark - Verdicts

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)slowVerdictForInstance:(NSString *)instanceDir {
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *verdicts = [NSMutableArray new];
    NSString *dir = instanceDir.length ? instanceDir : AMIdeasCurrentInstanceDir();

    if (!isJITEnabled(NO)) {
        [verdicts addObject:@{@"title": localize(@"ideas.diag.slow.no_jit", nil),
                              @"detail": localize(@"ideas.diag.slow.no_jit.detail", nil)}];
    }
    if (!getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit")) {
        [verdicts addObject:@{@"title": localize(@"ideas.diag.slow.no_memory_entitlement", nil),
                              @"detail": localize(@"ideas.diag.slow.no_memory_entitlement.detail", nil)}];
    }
    NSInteger allocated = getPrefInt(@"java.allocated_memory");
    unsigned long long physical = NSProcessInfo.processInfo.physicalMemory >> 20;
    if (getPrefBool(@"java.auto_ram")) {
        [verdicts addObject:@{@"title": localize(@"ideas.diag.slow.auto_ram", nil),
                              @"detail": [NSString stringWithFormat:localize(@"ideas.diag.slow.auto_ram.detail", nil), (long)physical]}];
    } else if (allocated > (NSInteger)(physical * 0.45)) {
        [verdicts addObject:@{@"title": localize(@"ideas.diag.slow.high_ram", nil),
                              @"detail": [NSString stringWithFormat:localize(@"ideas.diag.slow.high_ram.detail", nil), (long)allocated, (long)physical]}];
    }
    NSInteger resolution = getPrefInt(@"video.resolution");
    if (resolution >= 125) {
        [verdicts addObject:@{@"title": localize(@"ideas.diag.slow.resolution", nil),
                              @"detail": [NSString stringWithFormat:localize(@"ideas.diag.slow.resolution.detail", nil), (long)resolution]}];
    }
    NSString *renderer = [PLProfiles resolveKeyForCurrentProfile:@"renderer"] ?: @"";
    if ([renderer.lowercaseString containsString:@"gl4es"]) {
        [verdicts addObject:@{@"title": localize(@"ideas.diag.slow.gl4es", nil),
                              @"detail": localize(@"ideas.diag.slow.gl4es.detail", nil)}];
    }
    AMModsAuditResult *audit = [AMModsAudit auditInstance:dir mcVersion:nil renderer:renderer];
    NSUInteger enabledMods = 0;
    for (AMModInfo *mod in audit.mods) if (mod.enabled) enabledMods++;
    if (enabledMods > 40) {
        [verdicts addObject:@{@"title": localize(@"ideas.diag.slow.many_mods", nil),
                              @"detail": [NSString stringWithFormat:localize(@"ideas.diag.slow.many_mods.detail", nil), (unsigned long)enabledMods]}];
    }
    if (verdicts.count == 0) {
        [verdicts addObject:@{@"title": localize(@"ideas.diag.slow.none", nil),
                              @"detail": localize(@"ideas.diag.slow.none.detail", nil)}];
    }
    return verdicts;
}

+ (NSString *)ramGuardMessageForAllocatedMB:(NSInteger)allocatedMB {
    unsigned long long physicalMB = NSProcessInfo.processInfo.physicalMemory >> 20;
    if (allocatedMB <= 0) return nil;
    // The JVM needs room for the heap plus metaspace, code cache and the game's own buffers.
    double ceiling = physicalMB * (getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit") ? 0.55 : 0.35);
    if (allocatedMB <= ceiling) return nil;
    return [NSString stringWithFormat:localize(@"ideas.diag.ram_guard", nil), (long)allocatedMB, (long)physicalMB, (long)ceiling];
}

@end
