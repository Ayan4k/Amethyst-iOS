#import "AMWorlds.h"

#import "AMIdeas.h"
#import "LauncherPreferences.h"
#import "utils.h"

static NSString *const kAutoBackupKey = @"ideas.auto_world_backup";
static NSString *const kBackupsFolder = @"world_backups";

@implementation AMWorlds

+ (NSString *)backupsDirectoryForInstance:(NSString *)instanceDir {
    return [instanceDir stringByAppendingPathComponent:kBackupsFolder];
}

+ (unsigned long long)sizeOfDirectory:(NSString *)path {
    unsigned long long total = 0;
    NSArray<NSString *> *entries = [NSFileManager.defaultManager subpathsAtPath:path];
    for (NSString *entry in entries) {
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:
            [path stringByAppendingPathComponent:entry] error:nil];
        if ([attributes[NSFileType] isEqualToString:NSFileTypeRegular]) {
            total += [attributes[NSFileSize] unsignedLongLongValue];
        }
    }
    return total;
}

+ (NSArray<NSDictionary<NSString *, id> *> *)worldsForInstance:(NSString *)instanceDir {
    NSString *dir = instanceDir.length ? instanceDir : AMIdeasCurrentInstanceDir();
    NSString *saves = [dir stringByAppendingPathComponent:@"saves"];
    NSMutableArray<NSDictionary<NSString *, id> *> *worlds = [NSMutableArray new];
    for (NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:saves error:nil]) {
        if ([entry hasPrefix:@"."]) continue;
        NSString *path = [saves stringByAppendingPathComponent:entry];
        BOOL isDir = NO;
        if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] || !isDir) continue;
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        [worlds addObject:@{
            @"name": entry,
            @"path": path,
            @"size": @([self sizeOfDirectory:path]),
            @"modified": attributes[NSFileModificationDate] ?: NSDate.date,
        }];
    }
    [worlds sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [right[@"modified"] compare:left[@"modified"]];
    }];
    return worlds;
}

+ (NSString *)backupWorldAtPath:(NSString *)worldPath error:(NSError **)error {
    if (worldPath.length == 0) return nil;
    NSString *instanceDir = worldPath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    NSString *backups = [self backupsDirectoryForInstance:instanceDir];
    if (!AMIdeasEnsureDirectory(backups)) return nil;

    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *name = [NSString stringWithFormat:@"%@-%@", worldPath.lastPathComponent,
        [formatter stringFromDate:NSDate.date]];
    NSString *dest = [backups stringByAppendingPathComponent:name];
    if ([NSFileManager.defaultManager copyItemAtPath:worldPath toPath:dest error:error]) {
        NSLog(@"[AMWorlds] backed up %@", name);
        return dest;
    }
    return nil;
}

+ (NSArray<NSDictionary<NSString *, id> *> *)backupsForInstance:(NSString *)instanceDir {
    NSString *dir = instanceDir.length ? instanceDir : AMIdeasCurrentInstanceDir();
    NSString *backups = [self backupsDirectoryForInstance:dir];
    NSMutableArray<NSDictionary<NSString *, id> *> *list = [NSMutableArray new];
    for (NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:backups error:nil]) {
        if ([entry hasPrefix:@"."]) continue;
        NSString *path = [backups stringByAppendingPathComponent:entry];
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        [list addObject:@{
            @"name": entry,
            @"path": path,
            @"date": attributes[NSFileModificationDate] ?: NSDate.date,
            @"size": @([self sizeOfDirectory:path]),
        }];
    }
    [list sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [right[@"date"] compare:left[@"date"]];
    }];
    return list;
}

+ (BOOL)restoreBackupAtPath:(NSString *)backupPath error:(NSError **)error {
    if (backupPath.length == 0) return NO;
    NSString *backupsDir = backupPath.stringByDeletingLastPathComponent;
    NSString *instanceDir = backupsDir.stringByDeletingLastPathComponent;
    NSString *saves = [instanceDir stringByAppendingPathComponent:@"saves"];
    AMIdeasEnsureDirectory(saves);

    // The backup name is <world>-<yyyyMMdd-HHmmss>; drop the timestamp to get the world name back.
    NSString *name = backupPath.lastPathComponent;
    NSRange dash = [name rangeOfString:@"-" options:NSBackwardsSearch];
    NSString *worldName = dash.location != NSNotFound ? [name substringToIndex:dash.location] : name;
    NSString *dest = [saves stringByAppendingPathComponent:worldName];
    if ([NSFileManager.defaultManager fileExistsAtPath:dest]) {
        NSString *moved = [dest stringByAppendingString:@" (before restore)"];
        [NSFileManager.defaultManager removeItemAtPath:moved error:nil];
        if (![NSFileManager.defaultManager moveItemAtPath:dest toPath:moved error:error]) return NO;
    }
    return [NSFileManager.defaultManager copyItemAtPath:backupPath toPath:dest error:error];
}

+ (BOOL)deleteBackupAtPath:(NSString *)backupPath error:(NSError **)error {
    return [NSFileManager.defaultManager removeItemAtPath:backupPath error:error];
}

+ (NSInteger)pruneBackupsForInstance:(NSString *)instanceDir keep:(NSInteger)keep {
    NSArray<NSDictionary *> *backups = [self backupsForInstance:instanceDir];
    NSInteger removed = 0;
    for (NSInteger i = keep; i < (NSInteger)backups.count; i++) {
        if ([NSFileManager.defaultManager removeItemAtPath:backups[i][@"path"] error:nil]) removed++;
    }
    return removed;
}

+ (BOOL)autoBackupEnabled {
    id value = getPrefObject(@"ideas.auto_world_backup");
    if (value == nil) return YES;
    return [value boolValue];
}

+ (void)setAutoBackupEnabled:(BOOL)enabled {
    setPrefBool(kAutoBackupKey, enabled);
}

+ (NSInteger)backupAllWorldsForInstance:(NSString *)instanceDir {
    if (![self autoBackupEnabled]) return 0;
    NSString *dir = instanceDir.length ? instanceDir : AMIdeasCurrentInstanceDir();
    NSDateFormatter *day = [NSDateFormatter new];
    day.dateFormat = @"yyyyMMdd";
    NSString *today = [day stringFromDate:NSDate.date];

    NSInteger made = 0;
    for (NSDictionary *world in [self worldsForInstance:dir]) {
        NSString *prefix = [NSString stringWithFormat:@"%@-%@", world[@"name"], today];
        BOOL alreadyToday = NO;
        for (NSDictionary *backup in [self backupsForInstance:dir]) {
            if ([backup[@"name"] hasPrefix:prefix]) {
                alreadyToday = YES;
                break;
            }
        }
        if (alreadyToday) continue;
        if ([self backupWorldAtPath:world[@"path"] error:nil]) made++;
    }
    if (made > 0) {
        [self pruneBackupsForInstance:dir keep:5];
        NSLog(@"[AMWorlds] automatic backup made %ld copies", (long)made);
    }
    return made;
}

@end
