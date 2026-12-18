#import <objc/runtime.h>
#import "DownloadQueueViewController.h"
#import "DownloadQueueManager.h"
#import "DownloadProgressViewController.h"
#import "utils.h"

@interface DownloadQueueViewController ()
@property(nonatomic) NSTimer *refreshTimer;
@end

@implementation DownloadQueueViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = localize(@"downloads.title", nil);
    return self;
}

- (NSString *)imageName {
    return @"arrow.down.circle";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(queueChanged)
        name:DownloadQueueDidChangeNotification object:nil];
    self.navigationItem.rightBarButtonItem = self.editButtonItem;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Presented from the banner: offer Close. In the sidebar it is a
    // normal destination and needs none.
    BOOL modal = self.navigationController.presentingViewController &&
        self.navigationController.viewControllers.firstObject == self;
    self.navigationItem.leftBarButtonItem = modal
        ? [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose
              target:self action:@selector(actionClose)]
        : nil;
    [self queueChanged];
    __weak typeof(self) weakSelf = self;
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES
        block:^(NSTimer *timer) {
            // Live percent/sizes without rebuilding the list under the
            // player's finger while reordering.
            if (!weakSelf.tableView.editing) [weakSelf.tableView reloadData];
        }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

- (void)actionClose {
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}

- (NSArray<DownloadQueueJob *> *)pendingJobs {
    NSMutableArray *jobs = [NSMutableArray new];
    for (DownloadQueueJob *job in DownloadQueueManager.sharedManager.jobs) {
        if (job.state == DownloadQueueJobStateActive || job.state == DownloadQueueJobStateQueued) {
            [jobs addObject:job];
        }
    }
    return jobs;
}

- (NSArray<DownloadQueueJob *> *)doneJobs {
    NSMutableArray *jobs = [NSMutableArray new];
    for (DownloadQueueJob *job in DownloadQueueManager.sharedManager.jobs) {
        if (job.state != DownloadQueueJobStateActive && job.state != DownloadQueueJobStateQueued) {
            [jobs addObject:job];
        }
    }
    return jobs;
}

- (void)queueChanged {
    NSMutableArray *items = [NSMutableArray new];
    if (self.pendingJobs.count) {
        [items addObject:[[UIBarButtonItem alloc] initWithTitle:localize(@"downloads.cancel_all", nil)
            style:UIBarButtonItemStylePlain target:self action:@selector(cancelAll)]];
    }
    if (self.doneJobs.count) {
        [items addObject:[[UIBarButtonItem alloc] initWithTitle:localize(@"downloads.clear_finished", nil)
            style:UIBarButtonItemStylePlain target:self action:@selector(clearFinished)]];
    }
    self.toolbarItems = items;
    self.navigationController.toolbarHidden = !items.count;
    [self.tableView reloadData];
}

- (void)cancelAll {
    [DownloadQueueManager.sharedManager cancelAllJobs];
}

- (void)clearFinished {
    [DownloadQueueManager.sharedManager clearFinishedJobs];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? MAX(1, (NSInteger)self.pendingJobs.count)
                        : MAX(1, (NSInteger)self.doneJobs.count);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return localize(section == 0 ? @"downloads.section.pending" : @"downloads.section.done", nil);
}

- (DownloadQueueJob *)jobAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *jobs = indexPath.section == 0 ? self.pendingJobs : self.doneJobs;
    return indexPath.row < (NSInteger)jobs.count ? jobs[indexPath.row] : nil;
}

- (NSString *)statusTextForJob:(DownloadQueueJob *)job {
    NSMutableArray *parts = [NSMutableArray new];
    if (job.subtitle.length) [parts addObject:job.subtitle];
    switch (job.state) {
        case DownloadQueueJobStateActive: {
            NSProgress *progress = job.progressProvider ? job.progressProvider() : nil;
            if (progress && progress.totalUnitCount > 0) {
                NSString *received = [NSByteCountFormatter stringFromByteCount:progress.completedUnitCount
                    countStyle:NSByteCountFormatterCountStyleFile];
                NSString *total = [NSByteCountFormatter stringFromByteCount:progress.totalUnitCount
                    countStyle:NSByteCountFormatterCountStyleFile];
                [parts addObject:[NSString stringWithFormat:@"%d%% · %@ / %@",
                    (int)(progress.fractionCompleted * 100), received, total]];
                // Speed/ETA when the starter reports them (version
                // downloads fill throughput/estimatedTimeRemaining).
                if (progress.localizedAdditionalDescription.length) {
                    [parts addObject:progress.localizedAdditionalDescription];
                }
            } else {
                [parts addObject:localize(@"downloads.state.downloading", nil)];
            }
            break;
        }
        case DownloadQueueJobStateQueued:
            [parts addObject:localize(job.restoredPaused
                ? @"downloads.state.paused" : @"downloads.state.queued", nil)];
            break;
        case DownloadQueueJobStateFinished:
            [parts addObject:localize(@"downloads.state.finished", nil)];
            break;
        case DownloadQueueJobStateFailed:
            [parts addObject:job.errorMessage.length ? job.errorMessage
                : localize(@"downloads.state.failed", nil)];
            break;
        case DownloadQueueJobStateCancelled:
            [parts addObject:localize(@"downloads.state.cancelled", nil)];
            break;
    }
    return [parts componentsJoinedByString:@" · "];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"job"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"job"];
        UIProgressView *progress = [[UIProgressView alloc] initWithFrame:CGRectMake(0, 0, 60, 4)];
        objc_setAssociatedObject(cell, @"progressView", progress, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    DownloadQueueJob *job = [self jobAtIndexPath:indexPath];
    UIProgressView *progressView = objc_getAssociatedObject(cell, @"progressView");
    cell.accessoryView = progressView;
    if (!job) {
        cell.textLabel.text = localize(indexPath.section == 0
            ? @"downloads.empty.pending" : @"downloads.empty.done", nil);
        cell.detailTextLabel.text = nil;
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        progressView.hidden = YES;
        return cell;
    }
    cell.textLabel.text = job.title;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.text = [self statusTextForJob:job];
    cell.detailTextLabel.numberOfLines = 2;
    NSProgress *progress = job.state == DownloadQueueJobStateActive && job.progressProvider
        ? job.progressProvider() : nil;
    progressView.hidden = !progress || progress.totalUnitCount <= 0;
    progressView.progress = progress.fractionCompleted;
    // Version/modpack jobs open the per-file progress sheet.
    cell.selectionStyle = job.detailTask ? UITableViewCellSelectionStyleDefault
                                         : UITableViewCellSelectionStyleNone;
    cell.accessoryType = job.detailTask ? UITableViewCellAccessoryDisclosureIndicator
                                        : UITableViewCellAccessoryNone;
    if (job.detailTask) cell.accessoryView = nil;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    DownloadQueueJob *job = [self jobAtIndexPath:indexPath];
    if (!job.detailTask) return;
    DownloadProgressViewController *detail =
        [[DownloadProgressViewController alloc] initWithTask:job.detailTask];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:detail];
    [self presentViewController:nav animated:YES completion:nil];
}

#pragma mark - Swipe actions / reorder

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    DownloadQueueJob *job = [self jobAtIndexPath:indexPath];
    if (!job) return nil;
    NSMutableArray *actions = [NSMutableArray new];
    DownloadQueueManager *manager = DownloadQueueManager.sharedManager;
    if (job.state == DownloadQueueJobStateActive || job.state == DownloadQueueJobStateQueued) {
        [actions addObject:[UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
            title:localize(@"Cancel", nil)
            handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
                [manager cancelJob:job];
                done(YES);
            }]];
    } else {
        if (job.canRetry) {
            [actions addObject:[UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                title:localize(@"downloads.retry", nil)
                handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
                    [manager retryJob:job];
                    done(YES);
                }]];
        }
        [actions addObject:[UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
            title:localize(@"downloads.remove", nil)
            handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
                [manager removeJob:job];
                done(YES);
            }]];
    }
    if (job.restoredPaused) {
        [actions insertObject:[UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
            title:localize(@"downloads.resume", nil)
            handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
                [manager retryJob:job];
                done(YES);
            }] atIndex:0];
    }
    return [UISwipeActionsConfiguration configurationWithActions:actions];
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    DownloadQueueJob *job = [self jobAtIndexPath:indexPath];
    return job && job.state == DownloadQueueJobStateQueued;
}

- (NSIndexPath *)tableView:(UITableView *)tableView
    targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)source
    toProposedIndexPath:(NSIndexPath *)proposed {
    // Queued jobs only move within the pending section, below the
    // active job (row 0 when one is running).
    if (proposed.section != 0) {
        return [NSIndexPath indexPathForRow:(NSInteger)self.pendingJobs.count - 1 inSection:0];
    }
    NSInteger firstQueuedRow = DownloadQueueManager.sharedManager.activeJob ? 1 : 0;
    if (proposed.row < firstQueuedRow) {
        return [NSIndexPath indexPathForRow:firstQueuedRow inSection:0];
    }
    return proposed;
}

- (void)tableView:(UITableView *)tableView
    moveRowAtIndexPath:(NSIndexPath *)source toIndexPath:(NSIndexPath *)destination {
    DownloadQueueJob *job = [self jobAtIndexPath:source];
    NSInteger firstQueuedRow = DownloadQueueManager.sharedManager.activeJob ? 1 : 0;
    [DownloadQueueManager.sharedManager moveQueuedJob:job
        toQueuedIndex:(NSUInteger)MAX(0, destination.row - firstQueuedRow)];
}

@end
