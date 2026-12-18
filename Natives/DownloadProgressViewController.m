#import <dlfcn.h>
#import <objc/runtime.h>
#import "DownloadProgressViewController.h"
#import "WFWorkflowProgressView.h"

@interface DownloadSpeedTracker ()
@property(nonatomic) NSTimeInterval lastSampleTime;
@property(nonatomic) int64_t lastSampleCompleted;
@property(nonatomic) double smoothedSpeed; // bytes per second, 0 = unknown
@property(nonatomic) NSString *cachedDetail;
@property(nonatomic) NSTimeInterval cachedAt;
@end

@implementation DownloadSpeedTracker

- (void)reset {
    self.lastSampleTime = 0;
    self.lastSampleCompleted = 0;
    self.smoothedSpeed = 0;
    self.cachedDetail = nil;
    self.cachedAt = 0;
}

+ (NSString *)etaString:(NSTimeInterval)seconds {
    long long total = llround(seconds);
    if (total < 60) return [NSString stringWithFormat:@"~%llds", MAX(total, 1LL)];
    if (total < 3600) return [NSString stringWithFormat:@"~%lldm %02llds", total / 60, total % 60];
    return [NSString stringWithFormat:@"~%lldh %02lldm", total / 3600, (total % 3600) / 60];
}

- (NSString *)detailForCompleted:(int64_t)completed total:(int64_t)total {
    NSTimeInterval now = NSDate.timeIntervalSinceReferenceDate;
    if (completed < self.lastSampleCompleted) {
        // A new file/batch restarted the count (retry, next dependency).
        [self reset];
    }
    if (self.lastSampleTime > 0) {
        NSTimeInterval dt = now - self.lastSampleTime;
        if (dt >= 0.25) {
            double instant = (double)(completed - self.lastSampleCompleted) / dt;
            // Smooth hard: raw chunk rates swing wildly and make the
            // ETA unreadable. A stalled download decays towards 0.
            self.smoothedSpeed = self.smoothedSpeed > 0
                ? self.smoothedSpeed * 0.7 + instant * 0.3
                : instant;
            self.lastSampleTime = now;
            self.lastSampleCompleted = completed;
        }
    } else {
        self.lastSampleTime = now;
        self.lastSampleCompleted = completed;
    }
    // Rebuild the text at most ~4x/sec; between rebuilds the caller
    // keeps showing the same string, so the layout stays put.
    if (self.cachedDetail && now - self.cachedAt < 0.25) {
        return self.cachedDetail;
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray new];
    if (total > 0) {
        int percent = (int)MIN(100.0, MAX(0.0, 100.0 * (double)completed / (double)total));
        [parts addObject:[NSString stringWithFormat:@"%d%%", percent]];
        [parts addObject:[NSString stringWithFormat:@"%@ of %@",
            [NSByteCountFormatter stringFromByteCount:completed countStyle:NSByteCountFormatterCountStyleFile],
            [NSByteCountFormatter stringFromByteCount:total countStyle:NSByteCountFormatterCountStyleFile]]];
    } else if (completed > 0) {
        [parts addObject:[NSByteCountFormatter stringFromByteCount:completed countStyle:NSByteCountFormatterCountStyleFile]];
    }
    if (self.smoothedSpeed >= 1024) {
        [parts addObject:[NSString stringWithFormat:@"%@/s",
            [NSByteCountFormatter stringFromByteCount:(int64_t)self.smoothedSpeed countStyle:NSByteCountFormatterCountStyleFile]]];
        if (total > completed) {
            [parts addObject:[DownloadSpeedTracker etaString:(total - completed) / self.smoothedSpeed]];
        }
    }
    self.cachedDetail = [parts componentsJoinedByString:@" · "];
    self.cachedAt = now;
    return self.cachedDetail;
}

@end

static void *CellProgressObserverContext = &CellProgressObserverContext;
static void *TotalProgressObserverContext = &TotalProgressObserverContext;

@interface DownloadProgressViewController ()
@property NSInteger fileListCount;
@property(nonatomic) UILabel *summaryPercentLabel;
@property(nonatomic) UILabel *summaryDetailLabel;
@property(nonatomic) UIProgressView *summaryProgressView;
@property(nonatomic) DownloadSpeedTracker *speedTracker;
@end

@implementation DownloadProgressViewController

- (instancetype)initWithTask:(MinecraftResourceDownloadTask *)task {
    self = [super init];
    self.task = task;
    return self;
}

- (void)loadView {
    [super loadView];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(actionClose)];
    // Cancel actually stops the download (for a wrong-version pick);
    // Close only dismisses this sheet while downloading continues.
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:self action:@selector(actionCancel)];
    self.navigationItem.leftBarButtonItem.tintColor = UIColor.systemRedColor;
    self.tableView.allowsSelection = NO;

    // Load WFWorkflowProgressView
    dlopen("/System/Library/PrivateFrameworks/WorkflowUIServices.framework/WorkflowUIServices", RTLD_GLOBAL);

    // Fixed-height summary header: overall percent, bytes, speed and
    // ETA in one place. The height never changes while downloading,
    // so the file list below does not jump; labels use monospaced
    // digits so changing numbers do not shift the text either.
    self.speedTracker = [DownloadSpeedTracker new];
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 92)];
    self.summaryPercentLabel = [UILabel new];
    self.summaryPercentLabel.font = [UIFont monospacedDigitSystemFontOfSize:28 weight:UIFontWeightSemibold];
    self.summaryPercentLabel.text = @"0%";
    self.summaryDetailLabel = [UILabel new];
    self.summaryDetailLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    self.summaryDetailLabel.textColor = UIColor.secondaryLabelColor;
    self.summaryDetailLabel.numberOfLines = 1;
    self.summaryDetailLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.summaryProgressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    for (UIView *view in @[self.summaryPercentLabel, self.summaryDetailLabel, self.summaryProgressView]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [header addSubview:view];
    }
    UILayoutGuide *margins = header.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.summaryPercentLabel.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [self.summaryPercentLabel.topAnchor constraintEqualToAnchor:header.topAnchor constant:12],
        [self.summaryPercentLabel.trailingAnchor constraintLessThanOrEqualToAnchor:margins.trailingAnchor],
        [self.summaryDetailLabel.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [self.summaryDetailLabel.topAnchor constraintEqualToAnchor:self.summaryPercentLabel.bottomAnchor constant:2],
        [self.summaryDetailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:margins.trailingAnchor],
        [self.summaryProgressView.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [self.summaryProgressView.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [self.summaryProgressView.topAnchor constraintEqualToAnchor:self.summaryDetailLabel.bottomAnchor constant:8],
        [self.summaryProgressView.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-12],
    ]];
    self.tableView.tableHeaderView = header;
}

- (void)updateSummary {
    NSProgress *progress = self.task.textProgress;
    int64_t total = progress.totalUnitCount;
    int64_t completed = progress.completedUnitCount;
    double fraction = self.task.progress.fractionCompleted;
    if (total > 0) {
        fraction = MIN(1.0, MAX(0.0, (double)completed / (double)total));
    }
    self.summaryPercentLabel.text = [NSString stringWithFormat:@"%d%%", (int)lround(fraction * 100)];
    // Animated so the bar glides between updates instead of stepping.
    [self.summaryProgressView setProgress:(float)fraction animated:YES];
    NSString *detail = [self.speedTracker detailForCompleted:completed total:total];
    // Drop the leading percent segment: the big label already shows it.
    NSRange separator = [detail rangeOfString:@" · "];
    NSString *firstSegment = separator.location == NSNotFound ? detail : [detail substringToIndex:separator.location];
    if ([firstSegment hasSuffix:@"%"]) {
        detail = separator.location == NSNotFound ? @"" : [detail substringFromIndex:separator.location + separator.length];
    }
    self.summaryDetailLabel.text = detail;
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    
[self.task.textProgress addObserver:self
        forKeyPath:@"fractionCompleted"
        options:NSKeyValueObservingOptionInitial
        context:TotalProgressObserverContext];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    
[self.task.textProgress removeObserver:self forKeyPath:@"fractionCompleted"];
}

- (void)actionClose {
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}

- (void)actionCancel {
    self.navigationItem.leftBarButtonItem.enabled = NO;
    [self.task cancelDownload];
    [self actionClose];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    NSProgress *progress = object;
    if (context == CellProgressObserverContext) {
        UITableViewCell *cell = objc_getAssociatedObject(progress, @"cell");
        if (!cell) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            cell.detailTextLabel.text = [self cellDetailForProgress:progress];
            WFWorkflowProgressView *progressView = (id)cell.accessoryView;
            progressView.fractionCompleted = progress.fractionCompleted;
            if (progress.finished) {
                [progressView transitionCompletedLayerToVisible:YES animated:NO haptic:NO];
            }
        });
    } else if (context == TotalProgressObserverContext) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateSummary];
            self.title = progress.localizedDescription;
            if (progress.finished) {
                self.navigationItem.leftBarButtonItem.enabled = NO;
            }
            if (self.fileListCount != self.task.fileList.count) {
                [self.tableView reloadData];
            }
            self.fileListCount = self.task.fileList.count;
        });
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

- (NSString *)cellDetailForProgress:(NSProgress *)progress {
    NSString *detail = progress.localizedAdditionalDescription;
    if (progress.totalUnitCount <= 0) return detail;
    int percent = (int)MIN(100.0, MAX(0.0, progress.fractionCompleted * 100));
    return detail.length
        ? [NSString stringWithFormat:@"%d%% · %@", percent, detail]
        : [NSString stringWithFormat:@"%d%%", percent];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return self.task.fileList.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];

    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
        WFWorkflowProgressView *progressView = [[NSClassFromString(@"WFWorkflowProgressView") alloc] initWithFrame:CGRectMake(0, 0, 30, 30)];
        progressView.resolvedTintColor = self.view.tintColor;
        progressView.stopSize = 0;
        cell.accessoryView = progressView;
    }

    // Unset the last cell displaying the progress
    NSProgress *lastProgress = objc_getAssociatedObject(cell, @"progress");
    if (lastProgress) {
        objc_setAssociatedObject(lastProgress, @"cell", nil, OBJC_ASSOCIATION_ASSIGN);
        @try {
            [lastProgress removeObserver:self forKeyPath:@"fractionCompleted"];
        } @catch(id anException) {}
    }

    NSProgress *progress = self.task.progressList[indexPath.row];
    objc_setAssociatedObject(cell, @"progress", progress, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(progress, @"cell", cell, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [progress addObserver:self
        forKeyPath:@"fractionCompleted"
        options:NSKeyValueObservingOptionInitial
        context:CellProgressObserverContext];

    WFWorkflowProgressView *progressView = (id)cell.accessoryView;
    if (lastProgress.finished) {
        [progressView reset];
    }
    progressView.fractionCompleted = progress.fractionCompleted;
    [progressView transitionCompletedLayerToVisible:progress.finished animated:NO haptic:NO];
    [progressView transitionRunningLayerToVisible:!progress.finished animated:NO];

    cell.textLabel.text = self.task.fileList[indexPath.row];
    cell.detailTextLabel.text = [self cellDetailForProgress:progress];
    return cell;
}

@end
