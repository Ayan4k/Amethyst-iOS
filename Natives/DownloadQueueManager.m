#import "DownloadQueueManager.h"
#import "DownloadQueueViewController.h"
#import "installer/modpack/ModrinthModInstallation.h"
#import "utils.h"

NSNotificationName const DownloadQueueDidChangeNotification = @"DownloadQueueDidChange";

@interface DownloadQueueJob ()
@property(nonatomic, copy, readwrite) NSString *identifier;
@property(nonatomic, readwrite) DownloadQueueJobState state;
@property(nonatomic, readwrite) NSDate *createdDate;
@property(nonatomic, readwrite) BOOL restoredPaused;
@property(nonatomic, copy) void (^startBlock)(DownloadQueueJob *job);
@property(nonatomic, copy) void (^cancelBlock)(DownloadQueueJob *job, BOOL wasActive);
@property(nonatomic, copy) void (^retryBlock)(void);
@property(nonatomic, copy) NSDictionary *retryPayload;
@end

@implementation DownloadQueueJob
- (BOOL)canRetry {
    return self.retryBlock != nil || self.restoredPaused;
}
@end

@interface DownloadQueueManager ()
@property(nonatomic) NSMutableArray<DownloadQueueJob *> *allJobs;
@property(nonatomic) BOOL pumping;
// Global progress pill shown over whatever screen is up.
@property(nonatomic) UIButton *bannerButton;
@property(nonatomic) NSTimer *bannerTimer;
@property(nonatomic, copy) NSString *bannerResultText;
@property(nonatomic) NSDate *bannerResultUntil;
- (void)pump;
- (void)changed;
- (void)savePersistedJobs;
- (void)restorePersistedJobs;
- (void)showBannerResult:(NSString *)text;
- (void)updateBanner;
@end

@implementation DownloadQueueManager

+ (instancetype)sharedManager {
    static DownloadQueueManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        manager = [DownloadQueueManager new];
    });
    return manager;
}

- (instancetype)init {
    self = [super init];
    self.allJobs = [NSMutableArray new];
    [self restorePersistedJobs];
    return self;
}

#pragma mark - Queue state

- (NSArray<DownloadQueueJob *> *)jobs {
    NSMutableArray *ordered = [NSMutableArray new];
    for (DownloadQueueJob *job in self.allJobs) {
        if (job.state == DownloadQueueJobStateActive) [ordered addObject:job];
    }
    for (DownloadQueueJob *job in self.allJobs) {
        if (job.state == DownloadQueueJobStateQueued) [ordered addObject:job];
    }
    for (DownloadQueueJob *job in self.allJobs) {
        if (job.state != DownloadQueueJobStateActive && job.state != DownloadQueueJobStateQueued) {
            [ordered addObject:job];
        }
    }
    return ordered;
}

- (DownloadQueueJob *)activeJob {
    for (DownloadQueueJob *job in self.allJobs) {
        if (job.state == DownloadQueueJobStateActive) return job;
    }
    return nil;
}

- (NSUInteger)pendingCount {
    NSUInteger count = 0;
    for (DownloadQueueJob *job in self.allJobs) {
        if (job.state == DownloadQueueJobStateActive || job.state == DownloadQueueJobStateQueued) count++;
    }
    return count;
}

- (DownloadQueueJob *)firstJobWithKind:(NSString *)kind states:(NSArray<NSNumber *> *)states {
    for (DownloadQueueJob *job in self.jobs) {
        if ([job.kind isEqual:kind] && [states containsObject:@(job.state)]) return job;
    }
    return nil;
}

- (void)changed {
    [self savePersistedJobs];
    [NSNotificationCenter.defaultCenter postNotificationName:DownloadQueueDidChangeNotification object:self];
    [self updateBanner];
}

#pragma mark - Enqueue / outcomes

- (DownloadQueueJob *)enqueueJobWithTitle:(NSString *)title
                                 subtitle:(NSString *)subtitle
                                     kind:(NSString *)kind
                                    start:(void (^)(DownloadQueueJob *))start
                                   cancel:(void (^)(DownloadQueueJob *, BOOL))cancel
                                    retry:(void (^)(void))retry
                           retryPayload:(NSDictionary *)retryPayload {
    if (!NSThread.isMainThread) {
        __block DownloadQueueJob *job;
        dispatch_sync(dispatch_get_main_queue(), ^{
            job = [self enqueueJobWithTitle:title subtitle:subtitle kind:kind
                                      start:start cancel:cancel retry:retry
                             retryPayload:retryPayload];
        });
        return job;
    }
    // Tapping Install twice for the same thing queues it once.
    NSString *dedupeKey = retryPayload[@"dedupeKey"];
    if (dedupeKey.length) {
        for (DownloadQueueJob *job in self.allJobs) {
            BOOL pending = job.state == DownloadQueueJobStateActive || job.state == DownloadQueueJobStateQueued;
            if (pending && [job.retryPayload[@"dedupeKey"] isEqual:dedupeKey]) {
                return job;
            }
        }
    }
    DownloadQueueJob *job = [DownloadQueueJob new];
    job.identifier = NSUUID.UUID.UUIDString;
    job.title = title.length ? title : localize(@"downloads.title", nil);
    job.subtitle = subtitle;
    job.kind = kind ?: @"download";
    job.state = DownloadQueueJobStateQueued;
    job.createdDate = NSDate.date;
    job.startBlock = start;
    job.cancelBlock = cancel;
    job.retryBlock = retry;
    job.retryPayload = retryPayload;
    [self.allJobs addObject:job];
    NSLog(@"[Downloads] Queued %@ (%@), %lu pending", job.title, job.kind,
          (unsigned long)self.pendingCount);
    [self changed];
    [self pump];
    return job;
}

// Start the next queued job when nothing is running. Restored jobs are
// skipped until the player resumes them.
- (void)pump {
    if (self.pumping || self.activeJob) return;
    DownloadQueueJob *next = nil;
    for (DownloadQueueJob *job in self.allJobs) {
        if (job.state == DownloadQueueJobStateQueued && !job.restoredPaused) {
            next = job;
            break;
        }
    }
    if (!next) return;
    self.pumping = YES;
    next.state = DownloadQueueJobStateActive;
    NSLog(@"[Downloads] Starting %@", next.title);
    [self changed];
    void (^start)(DownloadQueueJob *) = next.startBlock;
    next.startBlock = nil;
    if (start) start(next);
    self.pumping = NO;
    // A start block that finished synchronously already pumped from
    // finishJob:/failJob: only if pumping was clear; cover that here.
    if (!self.activeJob) [self pump];
}

- (void)finishJob:(DownloadQueueJob *)job {
    [self finishJob:job suppressPump:NO];
}

- (void)finishJob:(DownloadQueueJob *)job suppressPump:(BOOL)suppressPump {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!job || job.state != DownloadQueueJobStateActive) return;
        job.state = DownloadQueueJobStateFinished;
        job.errorMessage = nil;
        job.progressProvider = nil;
        job.cancelBlock = nil;
        NSLog(@"[Downloads] Finished %@", job.title);
        [self showBannerResult:[NSString stringWithFormat:localize(@"downloads.finished", nil), job.title]];
        [self changed];
        if (!suppressPump) [self pump];
    });
}

- (void)failJob:(DownloadQueueJob *)job message:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!job || job.state != DownloadQueueJobStateActive) return;
        job.state = DownloadQueueJobStateFailed;
        job.errorMessage = message;
        job.progressProvider = nil;
        job.cancelBlock = nil;
        NSLog(@"[Downloads] Failed %@: %@", job.title, message);
        [self showBannerResult:[NSString stringWithFormat:localize(@"downloads.failed", nil), job.title]];
        [self changed];
        [self pump];
    });
}

#pragma mark - Cancel / retry / reorder

- (void)cancelJob:(DownloadQueueJob *)job {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self cancelJob:job]; });
        return;
    }
    if (!job || job.state == DownloadQueueJobStateFinished ||
        job.state == DownloadQueueJobStateFailed ||
        job.state == DownloadQueueJobStateCancelled) return;
    BOOL wasActive = job.state == DownloadQueueJobStateActive;
    job.state = DownloadQueueJobStateCancelled;
    job.restoredPaused = NO;
    job.progressProvider = nil;
    NSLog(@"[Downloads] Cancelled %@", job.title);
    void (^cancel)(DownloadQueueJob *, BOOL) = job.cancelBlock;
    job.startBlock = nil;
    [self changed];
    // The starter resets its own UI here (Play button, install cell).
    // Its outcome callback, if any arrives later, is ignored because
    // the job is already in a terminal state.
    if (cancel) cancel(job, wasActive);
    job.cancelBlock = nil;
    if (wasActive) [self pump];
}

- (void)cancelAllJobs {
    // Queued first so cancelling the active job cannot start the next one.
    for (DownloadQueueJob *job in self.allJobs.copy) {
        if (job.state == DownloadQueueJobStateQueued) [self cancelJob:job];
    }
    if (self.activeJob) [self cancelJob:self.activeJob];
}

- (void)retryJob:(DownloadQueueJob *)job {
    if (!job.canRetry) return;
    if (job.state == DownloadQueueJobStateActive) return;
    void (^retry)(void) = job.retryBlock;
    [self.allJobs removeObject:job];
    [self changed];
    if (retry) retry();
}

- (void)removeJob:(DownloadQueueJob *)job {
    if (job.state == DownloadQueueJobStateActive) {
        [self cancelJob:job];
        return;
    }
    [self.allJobs removeObject:job];
    [self changed];
}

- (void)clearFinishedJobs {
    NSMutableArray *keep = [NSMutableArray new];
    for (DownloadQueueJob *job in self.allJobs) {
        if (job.state == DownloadQueueJobStateActive || job.state == DownloadQueueJobStateQueued) {
            [keep addObject:job];
        }
    }
    self.allJobs = keep;
    [self changed];
}

- (BOOL)moveQueuedJob:(DownloadQueueJob *)job toQueuedIndex:(NSUInteger)index {
    NSMutableArray<DownloadQueueJob *> *queued = [NSMutableArray new];
    for (DownloadQueueJob *candidate in self.allJobs) {
        if (candidate.state == DownloadQueueJobStateQueued) [queued addObject:candidate];
    }
    if (![queued containsObject:job] || index >= queued.count) return NO;
    [queued removeObject:job];
    [queued insertObject:job atIndex:index];
    // Rewrite the queued slots in place, keeping active/finished jobs
    // where they are in the backing array.
    NSUInteger slot = 0;
    for (NSUInteger i = 0; i < self.allJobs.count; i++) {
        if (self.allJobs[i].state == DownloadQueueJobStateQueued) {
            self.allJobs[i] = queued[slot++];
        }
    }
    [self changed];
    return YES;
}

#pragma mark - Persistence
// Only jobs with a retry payload survive an app restart (mod/resource/
// shader installs). Version and modpack jobs are tied to the Play /
// profile-creation flow, so they live for the session only. Restored
// jobs wait paused; nothing downloads until the player resumes it.

- (NSString *)persistencePath {
    NSString *support = NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [support stringByAppendingPathComponent:@"Amethyst"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"download-queue.plist"];
}

// JSON payloads carry NSNull, which plists cannot store.
+ (id)plistSafeObject:(id)object {
    if ([object isKindOfClass:NSString.class] || [object isKindOfClass:NSNumber.class] ||
        [object isKindOfClass:NSDate.class] || [object isKindOfClass:NSData.class]) {
        return object;
    }
    if ([object isKindOfClass:NSArray.class]) {
        NSMutableArray *safe = [NSMutableArray new];
        for (id item in object) {
            id value = [self plistSafeObject:item];
            if (value) [safe addObject:value];
        }
        return safe;
    }
    if ([object isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *safe = [NSMutableDictionary new];
        for (id key in object) {
            if (![key isKindOfClass:NSString.class]) continue;
            id value = [self plistSafeObject:object[key]];
            if (value) safe[key] = value;
        }
        return safe;
    }
    return nil;
}

- (void)savePersistedJobs {
    NSMutableArray *saved = [NSMutableArray new];
    for (DownloadQueueJob *job in self.allJobs) {
        if (!job.retryPayload || job.state == DownloadQueueJobStateFinished) continue;
        NSDictionary *payload = [DownloadQueueManager plistSafeObject:job.retryPayload];
        if (!payload) continue;
        [saved addObject:@{
            @"title": job.title ?: @"",
            @"subtitle": job.subtitle ?: @"",
            @"kind": job.kind ?: @"mod",
            @"payload": payload,
        }];
    }
    [saved writeToFile:self.persistencePath atomically:YES];
}

- (void)restorePersistedJobs {
    NSArray *saved = [NSArray arrayWithContentsOfFile:self.persistencePath];
    for (NSDictionary *entry in saved) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *payload = entry[@"payload"];
        if (![payload isKindOfClass:NSDictionary.class]) continue;
        DownloadQueueJob *job = [DownloadQueueJob new];
        job.identifier = NSUUID.UUID.UUIDString;
        job.title = entry[@"title"];
        job.subtitle = [entry[@"subtitle"] length] ? entry[@"subtitle"] : nil;
        job.kind = entry[@"kind"] ?: @"mod";
        job.state = DownloadQueueJobStateQueued;
        job.createdDate = NSDate.date;
        job.restoredPaused = YES;
        job.retryPayload = payload;
        NSString *title = job.title;
        job.retryBlock = ^{
            [ModrinthModInstallation enqueueQueuedInstallWithPayload:payload title:title];
        };
        [self.allJobs addObject:job];
    }
    if (self.allJobs.count) {
        NSLog(@"[Downloads] Restored %lu paused job(s) from last session",
              (unsigned long)self.allJobs.count);
    }
}

#pragma mark - Global progress banner
// A small pill over whatever screen is showing, so a download started on
// one screen stays visible (and tappable) on every other screen.

- (UIWindow *)keyWindow {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) return window;
        }
    }
    return UIApplication.sharedApplication.windows.firstObject;
}

- (UIViewController *)topViewController {
    UIViewController *top = self.keyWindow.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    if ([top isKindOfClass:UISplitViewController.class]) {
        top = ((UISplitViewController *)top).viewControllers.lastObject;
    }
    if ([top isKindOfClass:UINavigationController.class]) {
        top = ((UINavigationController *)top).topViewController;
    }
    return top;
}

- (void)showBannerResult:(NSString *)text {
    self.bannerResultText = text;
    self.bannerResultUntil = [NSDate dateWithTimeIntervalSinceNow:4];
}

- (NSString *)bannerText {
    if (self.bannerResultText && [self.bannerResultUntil timeIntervalSinceNow] > 0) {
        return self.bannerResultText;
    }
    DownloadQueueJob *active = self.activeJob;
    NSUInteger queued = 0;
    for (DownloadQueueJob *job in self.allJobs) {
        if (job.state == DownloadQueueJobStateQueued && !job.restoredPaused) queued++;
    }
    if (!active && !queued) return nil;
    NSString *text;
    if (active) {
        NSProgress *progress = active.progressProvider ? active.progressProvider() : nil;
        if (progress && progress.totalUnitCount > 0) {
            text = [NSString stringWithFormat:@"%@ — %d%%", active.title,
                    (int)(progress.fractionCompleted * 100)];
        } else {
            text = [NSString stringWithFormat:localize(@"downloads.downloading", nil), active.title];
        }
    } else {
        text = localize(@"downloads.queued", nil);
    }
    if (queued) {
        text = [text stringByAppendingFormat:@"  ·  %@",
                [NSString stringWithFormat:localize(@"downloads.queued_count", nil), (unsigned long)queued]];
    }
    return text;
}

- (void)updateBanner {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updateBanner]; });
        return;
    }
    NSString *text = [self bannerText];
    if (!text) {
        [self.bannerButton removeFromSuperview];
        [self.bannerTimer invalidate];
        self.bannerTimer = nil;
        return;
    }
    UIWindow *window = self.keyWindow;
    if (!window) return;
    if (!self.bannerButton) {
        self.bannerButton = [UIButton buttonWithType:UIButtonTypeSystem];
        self.bannerButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        self.bannerButton.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        self.bannerButton.backgroundColor = [UIColor.secondarySystemBackgroundColor colorWithAlphaComponent:0.92];
        self.bannerButton.layer.cornerRadius = 18;
        self.bannerButton.layer.shadowColor = UIColor.blackColor.CGColor;
        self.bannerButton.layer.shadowOpacity = 0.25;
        self.bannerButton.layer.shadowRadius = 8;
        self.bannerButton.layer.shadowOffset = CGSizeMake(0, 2);
        self.bannerButton.contentEdgeInsets = UIEdgeInsetsMake(8, 16, 8, 16);
        [self.bannerButton setImage:[UIImage systemImageNamed:@"arrow.down.circle.fill"]
                           forState:UIControlStateNormal];
        [self.bannerButton addTarget:self action:@selector(bannerTapped)
                    forControlEvents:UIControlEventTouchUpInside];
        self.bannerButton.accessibilityHint = localize(@"downloads.title", nil);
    }
    [self.bannerButton setTitle:text forState:UIControlStateNormal];
    if (self.bannerButton.superview != window) {
        [window addSubview:self.bannerButton];
        self.bannerButton.translatesAutoresizingMaskIntoConstraints = NO;
        [NSLayoutConstraint activateConstraints:@[
            [self.bannerButton.centerXAnchor constraintEqualToAnchor:window.centerXAnchor],
            [self.bannerButton.bottomAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.bottomAnchor constant:-76],
            [self.bannerButton.widthAnchor constraintLessThanOrEqualToAnchor:window.widthAnchor multiplier:0.9],
        ]];
    }
    [window bringSubviewToFront:self.bannerButton];
    if (!self.bannerTimer) {
        __weak typeof(self) weakSelf = self;
        self.bannerTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES
            block:^(NSTimer *timer) { [weakSelf updateBanner]; }];
    }
}

- (void)bannerTapped {
    UIViewController *top = [self topViewController];
    if (!top || [top isKindOfClass:DownloadQueueViewController.class]) return;
    DownloadQueueViewController *queue = [DownloadQueueViewController new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:queue];
    [top presentViewController:nav animated:YES completion:nil];
}

@end
