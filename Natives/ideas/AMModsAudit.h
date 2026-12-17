#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, AMModLoader) {
    AMModLoaderUnknown = 0,
    AMModLoaderFabric,
    AMModLoaderQuilt,
    AMModLoaderForge,
    AMModLoaderNeoForge,
};

/// One jar in a mods folder, with whatever its metadata declares.
@interface AMModInfo : NSObject
@property(nonatomic, copy) NSString *path;
@property(nonatomic, copy) NSString *fileName;
@property(nonatomic, copy) NSString *modId;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *version;
@property(nonatomic, assign) AMModLoader loader;
@property(nonatomic, assign) BOOL enabled;
@property(nonatomic, assign) unsigned long long size;
/// declared dependency id -> version range ("*" when unconstrained)
@property(nonatomic, strong) NSDictionary<NSString *, NSString *> *depends;
/// game versions the jar says it accepts (empty when it declares none)
@property(nonatomic, strong) NSArray<NSString *> *minecraftRange;
@property(nonatomic, copy, nullable) NSString *problem;
- (NSString *)loaderName;
- (NSString *)displayName;
@end

typedef NS_ENUM(NSInteger, AMModIssueSeverity) {
    AMModIssueSeverityInfo = 0,
    AMModIssueSeverityWarning = 1,
    AMModIssueSeverityBlocking = 2,
};

@interface AMModIssue : NSObject
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *detail;
@property(nonatomic, assign) AMModIssueSeverity severity;
@property(nonatomic, strong) NSArray<NSString *> *paths;
/// Short label for the row's action button, nil when the user has to fix it by hand.
@property(nonatomic, copy, nullable) NSString *fixTitle;
/// A Modrinth search term that would resolve the issue (missing dependency), nil when none.
@property(nonatomic, copy, nullable) NSString *modrinthQuery;
@end

@interface AMModsAuditResult : NSObject
@property(nonatomic, strong) NSArray<AMModInfo *> *mods;
@property(nonatomic, strong) NSArray<AMModIssue *> *issues;
@property(nonatomic, copy) NSString *mcVersion;
@property(nonatomic, copy) NSString *loaderVersion;
@property(nonatomic, copy) NSString *renderer;
@property(nonatomic, readonly) BOOL blocking;
@property(nonatomic, readonly) BOOL hasIssues;
@end

@interface AMModsAudit : NSObject

/// Full pass over <instanceDir>/mods. mcVersion/loaderVersion are detected when nil.
+ (AMModsAuditResult *)auditInstance:(NSString *)instanceDir
                           mcVersion:(nullable NSString *)mcVersion
                          renderer:(nullable NSString *)renderer;

+ (nullable NSString *)detectMCVersionForInstance:(NSString *)instanceDir;
+ (nullable NSString *)detectLoaderVersionForInstance:(NSString *)instanceDir;
+ (nullable NSString *)detectLoaderNameForInstance:(NSString *)instanceDir;

/// Version helpers, shared with the diagnostics screen.
+ (NSComparisonResult)compareVersion:(NSString *)left to:(NSString *)right;
+ (BOOL)version:(NSString *)version satisfiesRange:(NSString *)range;

#pragma mark - Fixes

/// Rename one jar to .disabled or back.
+ (BOOL)setMod:(AMModInfo *)mod enabled:(BOOL)enabled error:(NSError **)error;

/// Move every jar in mods/ into mods_disabled/safemode/ and leave a marker.
+ (BOOL)enterSafeModeForInstance:(NSString *)instanceDir error:(NSError **)error;
+ (BOOL)leaveSafeModeForInstance:(NSString *)instanceDir error:(NSError **)error;
+ (BOOL)safeModeActiveForInstance:(NSString *)instanceDir;

#pragma mark - Mod sets

/// Named sets of enabled jar file names, stored in the instance sidecar.
+ (NSArray<NSString *> *)modSetNamesForInstance:(NSString *)instanceDir;
+ (BOOL)saveModSet:(NSString *)name forInstance:(NSString *)instanceDir error:(NSError **)error;
+ (BOOL)applyModSet:(NSString *)name forInstance:(NSString *)instanceDir error:(NSError **)error;
+ (BOOL)deleteModSet:(NSString *)name forInstance:(NSString *)instanceDir;

/// Names of the jars that a mod set would enable, for a preview before switching.
+ (NSArray<NSString *> *)enabledFilesInModSet:(NSString *)name forInstance:(NSString *)instanceDir;

@end

NS_ASSUME_NONNULL_END
