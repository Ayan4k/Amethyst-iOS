#pragma once

#import <Foundation/Foundation.h>

#import "AMModsAudit.h"

NS_ASSUME_NONNULL_BEGIN

/// One launch, as the journal remembers it.
@interface AMSessionRecord : NSObject
@property(nonatomic, copy) NSString *date;
@property(nonatomic, copy) NSString *instance;
@property(nonatomic, copy) NSString *renderer;
@property(nonatomic, copy) NSString *mcVersion;
@property(nonatomic, copy) NSString *loaderVersion;
@property(nonatomic, assign) NSInteger exitCode;
@property(nonatomic, assign) NSTimeInterval duration;
@property(nonatomic, assign) NSInteger modCount;
@property(nonatomic, assign) BOOL crashed;
@property(nonatomic, copy) NSString *summary;
@end

@interface AMDiagnostics : NSObject

#pragma mark - Session journal

+ (void)beginSessionForInstance:(NSString *)instanceDir
                       renderer:(NSString *)renderer
                      mcVersion:(nullable NSString *)mcVersion
                     modCount:(NSInteger)modCount;
+ (void)endSessionWithExitCode:(int)code;
+ (NSArray<AMSessionRecord *> *)recentSessionsForInstance:(nullable NSString *)instanceDir limit:(NSUInteger)limit;

/// What is different between the newest launch and the last one that ran fine.
/// Each entry is @{@"title": ..., @"detail": ...}.
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)changesSinceLastGoodLaunch:(NSString *)instanceDir;

/// YES when the last two launches both failed inside a few minutes.
+ (BOOL)crashLoopDetectedForInstance:(NSString *)instanceDir;

#pragma mark - Log

/// Reads <AME_HOME>/latestlog.txt (or the given path) and explains what went wrong.
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)findingsForLogAtPath:(nullable NSString *)path
                                                                     mods:(nullable NSArray<AMModInfo *> *)mods;
+ (NSString *)exitCodeExplanation:(int)code;

#pragma mark - Report

/// One plain-text report: device, build, instance, renderer, mods, last errors.
+ (NSString *)reportTextForInstance:(NSString *)instanceDir;
/// Writes the report into the instance folder and returns its URL.
+ (nullable NSURL *)writeReportForInstance:(NSString *)instanceDir error:(NSError **)error;

#pragma mark - Installation health

/// Each entry is @{@"title": ..., @"detail": ..., @"ok": @(BOOL)}.
+ (NSArray<NSDictionary<NSString *, id> *> *)installationChecks;

#pragma mark - JIT attempts

+ (void)recordJITAttempt:(BOOL)success duration:(NSTimeInterval)duration note:(nullable NSString *)note;
+ (NSArray<NSDictionary<NSString *, id> *> *)jitAttempts;

#pragma mark - Verdicts

/// Reasons the game may feel slow, with the fix for each.
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)slowVerdictForInstance:(NSString *)instanceDir;

/// Message to show before a launch when the allocation cannot fit, nil when it is fine.
+ (nullable NSString *)ramGuardMessageForAllocatedMB:(NSInteger)allocatedMB;

@end

NS_ASSUME_NONNULL_END
