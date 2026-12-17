#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface AMWorlds : NSObject

/// Worlds in <instance>/saves. Each entry: name, path, size (NSNumber), modified (NSDate).
+ (NSArray<NSDictionary<NSString *, id> *> *)worldsForInstance:(NSString *)instanceDir;

/// Copies a world folder into <instance>/world_backups and returns the copy's path.
+ (nullable NSString *)backupWorldAtPath:(NSString *)worldPath error:(NSError **)error;

/// Backups for an instance, newest first. Each entry: name, path, date (NSDate), size (NSNumber).
+ (NSArray<NSDictionary<NSString *, id> *> *)backupsForInstance:(NSString *)instanceDir;

+ (BOOL)restoreBackupAtPath:(NSString *)backupPath error:(NSError **)error;
+ (BOOL)deleteBackupAtPath:(NSString *)backupPath error:(NSError **)error;
/// Drops the oldest backups beyond keep, returns how many were removed.
+ (NSInteger)pruneBackupsForInstance:(NSString *)instanceDir keep:(NSInteger)keep;

/// Automatic backup before every launch, on by default.
+ (BOOL)autoBackupEnabled;
+ (void)setAutoBackupEnabled:(BOOL)enabled;
/// Backs up every world once, skipping worlds that are already backed up today.
+ (NSInteger)backupAllWorldsForInstance:(NSString *)instanceDir;

@end

NS_ASSUME_NONNULL_END
