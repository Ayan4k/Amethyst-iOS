#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Posted (on the main queue) whenever the queue changes: a job was
// enqueued, started, finished, failed, was cancelled or reordered.
FOUNDATION_EXPORT NSNotificationName const DownloadQueueDidChangeNotification;

typedef NS_ENUM(NSInteger, DownloadQueueJobState) {
    DownloadQueueJobStateQueued = 0,
    DownloadQueueJobStateActive,
    DownloadQueueJobStateFinished,
    DownloadQueueJobStateFailed,
    DownloadQueueJobStateCancelled,
};

// One download in the global queue. Jobs run one at a time, in the order
// they were enqueued, and keep running while the player browses other
// screens: the queue (not the screen that started the download) owns them.
@interface DownloadQueueJob : NSObject
@property(nonatomic, copy, readonly) NSString *identifier;
@property(nonatomic, copy) NSString *title;
// e.g. "Minecraft version", "Modpack", "mods" — shown under the title.
@property(nonatomic, copy, nullable) NSString *subtitle;
// "version" / "modpack" / "mod" — lets callers find their own jobs.
@property(nonatomic, copy) NSString *kind;
@property(nonatomic, readonly) DownloadQueueJobState state;
// Live progress of the running download, when the starter exposes one.
// Queried on demand because some installers replace their NSProgress
// object when they start.
@property(nonatomic, copy, nullable) NSProgress * _Nullable (^progressProvider)(void);
// The underlying download object (MinecraftResourceDownloadTask for
// version/modpack jobs), used to open the per-file progress sheet.
@property(nonatomic, strong, nullable) id detailTask;
@property(nonatomic, copy, nullable) NSString *errorMessage;
@property(nonatomic, readonly) NSDate *createdDate;
// YES for jobs restored from disk after an app restart. They wait in the
// queue until the player resumes them, so reopening the app never starts
// a download (or a game launch) on its own.
@property(nonatomic, readonly) BOOL restoredPaused;
@property(nonatomic, readonly) BOOL canRetry;
@end

// Serial download queue shared by version, modpack and mod/resource/
// shader installs. The starter of a job supplies three blocks:
//   start  — begin the actual download (called when the job reaches the
//            front of the queue, possibly long after it was enqueued)
//   cancel — stop it; wasActive tells whether this job was the running
//            one (queued jobs are simply dropped and their cancel block
//            still runs so the starter can reset its UI, but it must not
//            cancel a different download that is actually running)
//   retry  — enqueue a fresh copy of the job (failed/cancelled jobs)
// and reports the outcome back with finishJob:/failJob:message:.
// A job whose start block never reports back blocks the queue, so every
// starter must report exactly one outcome.
@interface DownloadQueueManager : NSObject
+ (instancetype)sharedManager;
// All jobs in display order: active first, then queued in run order,
// then finished/failed/cancelled, newest last.
@property(nonatomic, readonly) NSArray<DownloadQueueJob *> *jobs;
@property(nonatomic, readonly, nullable) DownloadQueueJob *activeJob;
@property(nonatomic, readonly) NSUInteger pendingCount; // active + queued

- (DownloadQueueJob *)enqueueJobWithTitle:(NSString *)title
                                 subtitle:(nullable NSString *)subtitle
                                     kind:(NSString *)kind
                                    start:(void (^)(DownloadQueueJob *job))start
                                   cancel:(nullable void (^)(DownloadQueueJob *job, BOOL wasActive))cancel
                                    retry:(nullable void (^)(void))retry
                           retryPayload:(nullable NSDictionary *)retryPayload;

- (void)finishJob:(DownloadQueueJob *)job;
// suppressPump: the job finished by launching the game, so the next
// queued download must not start into a process that is becoming the game.
- (void)finishJob:(DownloadQueueJob *)job suppressPump:(BOOL)suppressPump;
- (void)failJob:(DownloadQueueJob *)job message:(nullable NSString *)message;

- (void)cancelJob:(DownloadQueueJob *)job;
- (void)cancelAllJobs;
// Failed/cancelled job: enqueue a fresh copy at the end of the queue.
// Restored (paused) job: resume it in place.
- (void)retryJob:(DownloadQueueJob *)job;
- (void)removeJob:(DownloadQueueJob *)job;
- (void)clearFinishedJobs;
// Reorder among queued jobs only; the active job keeps running.
- (BOOL)moveQueuedJob:(DownloadQueueJob *)job toQueuedIndex:(NSUInteger)index;
- (nullable DownloadQueueJob *)firstJobWithKind:(NSString *)kind
                                         states:(NSArray<NSNumber *> *)states;
@end

NS_ASSUME_NONNULL_END
