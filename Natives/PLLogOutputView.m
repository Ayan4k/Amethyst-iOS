#import "PLLogOutputView.h"
#import "LauncherWorldsHistory.h"
#import "SurfaceViewController.h"
#import "utils.h"

@interface PLLogOutputView()<UITableViewDataSource, UITableViewDelegate>
@property(nonatomic) UITableView* logTableView;
@property(nonatomic) UINavigationBar* navigationBar;
@end

@implementation PLLogOutputView
static BOOL fatalErrorOccurred;
static int fatalExitCode;
static NSMutableArray* logLines;
static PLLogOutputView* current;
static BOOL shareInProgress;

// The on-screen log is only a view of the tail: latestlog.txt on disk is
// the full record. Keeping every line (Metal debug logging can produce
// hundreds of thousands) flooded the main queue with per-line table
// inserts, so after a crash the share tap sat behind that backlog and
// the crash screen appeared frozen.
static const NSUInteger kMaxLogLines = 2000;

- (instancetype)initWithFrame:(CGRect)frame {
    UIViewController *vc = [UIViewController new];
    vc.view = self;
    self.navController = [[UINavigationController alloc] initWithRootViewController:vc];
    self.navigationBar = self.navController.navigationBar;
    
    frame.origin.y = frame.size.height;
    self = [super initWithFrame:frame];
    frame.origin.y = 0;

    logLines = [NSMutableArray new];
    self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.5];
    self.navController.view.hidden = YES;

    vc.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemStop
            target:self action:@selector(actionToggleLogOutput)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemTrash
            target:self action:@selector(actionClearLogOutput)]
    ];
    vc.title = localize(@"game.menu.log_output", nil);

    self.logTableView = [[UITableView alloc] initWithFrame:frame];
    //self.logTableView.allowsSelection = NO;
    self.logTableView.autoresizingMask = UIViewAutoresizingFlexibleHeight | UIViewAutoresizingFlexibleWidth;
    self.logTableView.backgroundColor = UIColor.clearColor;
    self.logTableView.contentInset = UIEdgeInsetsMake(self.navigationBar.frame.size.height, 0, 0, 0);
    self.logTableView.dataSource = self;
    self.logTableView.delegate = self;
    self.logTableView.layoutMargins = UIEdgeInsetsZero;
    self.logTableView.rowHeight = 20;
    self.logTableView.separatorInset = UIEdgeInsetsZero;
    self.logTableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    [self addSubview:self.logTableView];
    [self addSubview:self.navigationBar];

    canAppendToLog = YES;
    [self actionStartStopLogOutput];

    current = self;
    return self;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return logLines.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];

    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
        cell.backgroundColor = UIColor.clearColor;
        //cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.font = [UIFont fontWithName:@"Menlo-Regular" size:16];
        cell.textLabel.textColor = UIColor.whiteColor;
    }
    cell.textLabel.text = logLines[indexPath.row];

    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];

    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    NSString *line = cell.textLabel.text;
    if (line.length == 0 || [line isEqualToString:@"\n"]) {
        return;
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:line preferredStyle:UIAlertControllerStyleActionSheet];
    alert.popoverPresentationController.sourceView = cell;
    alert.popoverPresentationController.sourceRect = cell.bounds;
    UIAlertAction *share = [UIAlertAction actionWithTitle:localize(localize(@"Share", nil), nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        UIActivityViewController *activityVC = [[UIActivityViewController alloc] initWithActivityItems:@[line] applicationActivities:nil];
        activityVC.popoverPresentationController.sourceView = _navigationBar;
        activityVC.popoverPresentationController.sourceRect = _navigationBar.bounds;
        [currentVC() presentViewController:activityVC animated:YES completion:nil];
    }];
    UIAlertAction *cancel = [UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil];
    [alert addAction:share];
    [alert addAction:cancel];
    [currentVC() presentViewController:alert animated:YES completion:nil];
}

- (void)actionClearLogOutput {
    [logLines removeAllObjects];
    [self.logTableView reloadData];
}

// Returns a file URL to share, prepared off the main thread. Small logs
// are shared as-is; large ones are copied to a bounded head+tail file
// (header kept for environment info, tail kept for the crash) so the
// share sheet never has to chew through a multi-megabyte log.
// The previous run's log is the one worth sending: by the time a user
// shares, latestlog.txt is the fresh run that replaced the crash they
// are reporting. Fall back to the current log only when no old log
// exists yet (first run).
+ (NSString *)shareableLogPath {
    const char *home = getenv("AME_HOME");
    if (!home) return nil;
    NSString *oldPath = [NSString stringWithFormat:@"%s/latestlog.old.txt", home];
    if ([NSFileManager.defaultManager fileExistsAtPath:oldPath]) return oldPath;
    return [NSString stringWithFormat:@"%s/latestlog.txt", home];
}

+ (NSURL *)preparedShareURLForLatestlog {
    NSString *path = [self shareableLogPath];
    if (!path) return nil;
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return nil;
    unsigned long long fileSize = [handle seekToEndOfFile];
    const unsigned long long kShareLimit = 1024ULL * 1024;
    if (fileSize <= kShareLimit) {
        [handle closeFile];
        return [NSURL fileURLWithPath:path];
    }
    const unsigned long long kHeadBytes = 16ULL * 1024;
    const unsigned long long kTailBytes = 512ULL * 1024;
    [handle seekToFileOffset:0];
    NSData *head = [handle readDataOfLength:(NSUInteger)kHeadBytes];
    [handle seekToFileOffset:fileSize - kTailBytes];
    NSData *tail = [handle readDataToEndOfFile];
    [handle closeFile];

    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"latestlog-share"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *sharePath = [dir stringByAppendingPathComponent:path.lastPathComponent];
    NSMutableData *data = [NSMutableData dataWithData:head];
    NSString *marker = [NSString stringWithFormat:
        @"\n... (middle of log omitted for sharing: %llu bytes total, head and tail kept) ...\n",
        fileSize];
    [data appendData:[marker dataUsingEncoding:NSUTF8StringEncoding]];
    [data appendData:tail];
    if (![data writeToFile:sharePath atomically:YES]) return nil;
    return [NSURL fileURLWithPath:sharePath];
}

// Newest hs_err_pid*.log in the instance folders, or nil when there is
// none. A native crash (SIGSEGV and friends) leaves the exact faulting
// stack only in this file; the log alone just says the game died. The
// JVM writes it into the game's working directory, which is the
// instance folder, so only that level is scanned -- no recursive walk
// through mods and worlds. (Mohamed, 2026-12-20: Share Log should
// include it whenever it exists.)
+ (NSURL *)newestHsErrURL {
    const char *home = getenv("AME_HOME");
    if (!home) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *instances = [NSString stringWithFormat:@"%s/instances", home];
    NSMutableArray<NSString *> *dirs = [NSMutableArray arrayWithObject:instances];
    for (NSString *name in [fm contentsOfDirectoryAtPath:instances error:nil]) {
        NSString *path = [instances stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:path isDirectory:&isDir] && isDir) {
            [dirs addObject:path];
        }
    }
    NSURL *newest = nil;
    NSDate *newestDate = nil;
    for (NSString *dir in dirs) {
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if (![name hasPrefix:@"hs_err_pid"] || ![name hasSuffix:@".log"]) continue;
            NSString *path = [dir stringByAppendingPathComponent:name];
            NSDate *modified = [fm attributesOfItemAtPath:path error:nil].fileModificationDate;
            if (!newestDate || [modified compare:newestDate] == NSOrderedDescending) {
                newestDate = modified;
                newest = [NSURL fileURLWithPath:path];
            }
        }
    }
    return newest;
}

+ (void)shareLatestlogFromPresenter:(UIViewController *)presenter sourceView:(UIView *)sourceView {
    if (shareInProgress) return;
    shareInProgress = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *shareURL = [self preparedShareURLForLatestlog];
        NSURL *hsErrURL = [self newestHsErrURL];
        dispatch_async(dispatch_get_main_queue(), ^{
            shareInProgress = NO;
            // Old log as before, plus the newest hs_err when one exists;
            // with no hs_err this is exactly the old single-file share.
            NSMutableArray *items = [NSMutableArray array];
            if (shareURL) {
                [items addObject:shareURL.lastPathComponent];
                [items addObject:shareURL];
            }
            if (hsErrURL) {
                [items addObject:hsErrURL.lastPathComponent];
                [items addObject:hsErrURL];
            }
            if (items.count == 0) {
                [items addObject:@"latestlog.old.txt was not available"];
            }
            UIActivityViewController *activityVC = [[UIActivityViewController alloc]
                initWithActivityItems:items applicationActivities:nil];
            UIView *anchor = sourceView ?: presenter.view;
            activityVC.popoverPresentationController.sourceView = anchor;
            activityVC.popoverPresentationController.sourceRect = anchor.bounds;
            UIViewController *target = presenter ?: currentVC();
            if (target.view.window) {
                [target presentViewController:activityVC animated:YES completion:nil];
            }
        });
    });
}

- (void)actionShareLatestlog {
    [PLLogOutputView shareLatestlogFromPresenter:currentVC() sourceView:self.navigationBar];
}

- (NSString *)latestLogTailWithMaxCharacters:(NSUInteger)maxCharacters {
    NSString *path = [PLLogOutputView shareableLogPath];
    if (!path) return @"(latestlog.old.txt was not available)";

    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return @"(latestlog.old.txt was not available)";

    // Read a bounded chunk from the end of the file: crash logs can be
    // large, and the issue URL has a practical length limit even after
    // percent-encoding. The chunk is much larger than what fits in the
    // URL so the crash itself can be found even when a long shutdown
    // dump follows it.
    unsigned long long fileSize = [handle seekToEndOfFile];
    unsigned long long bytesToRead = MIN(fileSize, 524288ULL);
    [handle seekToFileOffset:fileSize - bytesToRead];
    NSData *data = [handle readDataToEndOfFile];
    [handle closeFile];

    NSString *log = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!log) {
        log = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    }
    if (log.length == 0) return @"(log was empty)";

    NSArray<NSString *> *lines = [log componentsSeparatedByString:@"\n"];

    // The tail alone is often just the shutdown dump, with the actual
    // exception far above it. Extract the last crash block instead:
    // exception/error lines, their "Caused by:" chain and the first
    // stack frames, then add a small tail for context.
    NSRegularExpression *crashRegex = [NSRegularExpression
        regularExpressionWithPattern:@"(Exception|Error|Caused by:|Suppressed:|Description:|---- Minecraft Crash Report ----|/FATAL)"
        options:0 error:nil];
    NSMutableArray<NSString *> *excerpt = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSInteger lastCrashIndex = -1;
    for (NSInteger i = (NSInteger)lines.count - 1; i >= 0; i--) {
        NSString *line = lines[i];
        if ([line containsString:@"Amethyst shutdown dump"]) continue;
        if ([crashRegex firstMatchInString:line options:0 range:NSMakeRange(0, line.length)]) {
            lastCrashIndex = i;
            break;
        }
    }
    if (lastCrashIndex >= 0) {
        // Walk back to the start of this crash block so the first
        // exception line is included, not only its last "Caused by:".
        NSInteger start = lastCrashIndex;
        while (start > 0) {
            NSString *prev = lines[start - 1];
            BOOL isFrame = [prev containsString:@"\tat "] || [prev containsString:@"... "];
            BOOL isCrash = [crashRegex firstMatchInString:prev options:0 range:NSMakeRange(0, prev.length)] != nil;
            if (!isFrame && !isCrash) break;
            start--;
        }
        NSUInteger framesKept = 0;
        for (NSInteger i = start; i < (NSInteger)lines.count && excerpt.count < 60; i++) {
            NSString *line = lines[i];
            if ([line containsString:@"Amethyst shutdown dump"]) continue;
            BOOL isFrame = [line containsString:@"\tat "] || [line containsString:@"... "];
            BOOL isCrash = [crashRegex firstMatchInString:line options:0 range:NSMakeRange(0, line.length)] != nil;
            if (!isFrame && !isCrash) {
                if (excerpt.count > 0) break;
                continue;
            }
            if (isFrame && ++framesKept > 15) continue;
            // The same line is often logged to both STDOUT and STDERR.
            NSString *key = [[line stringByReplacingOccurrencesOfString:@"[STDOUT]: " withString:@""]
                stringByReplacingOccurrencesOfString:@"[STDERR]: " withString:@""];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [excerpt addObject:line];
        }
    }

    // Small tail for context, without the shutdown-dump noise.
    NSMutableArray<NSString *> *tailLines = [NSMutableArray array];
    for (NSString *line in lines) {
        if ([line containsString:@"Amethyst shutdown dump"]) continue;
        [tailLines addObject:line];
    }
    NSString *tail = [tailLines componentsJoinedByString:@"\n"];

    NSString *result;
    if (excerpt.count > 0) {
        NSUInteger excerptBudget = maxCharacters * 2 / 3;
        NSString *excerptText = [excerpt componentsJoinedByString:@"\n"];
        if (excerptText.length > excerptBudget) {
            excerptText = [excerptText substringToIndex:excerptBudget];
        }
        NSUInteger tailBudget = maxCharacters > excerptText.length + 32
            ? maxCharacters - excerptText.length - 32 : 0;
        if (tail.length > tailBudget) {
            tail = tailBudget > 0 ? [tail substringFromIndex:tail.length - tailBudget] : @"";
            NSRange firstNewline = [tail rangeOfString:@"\n"];
            if (firstNewline.location != NSNotFound && firstNewline.location + 1 < tail.length) {
                tail = [tail substringFromIndex:firstNewline.location + 1];
            }
        }
        result = [NSString stringWithFormat:@"... (crash excerpt)\n%@\n... (log tail)\n%@",
            excerptText, tail];
    } else if (tail.length > maxCharacters) {
        result = [tail substringFromIndex:tail.length - maxCharacters];
        NSRange firstNewline = [result rangeOfString:@"\n"];
        if (firstNewline.location != NSNotFound && firstNewline.location + 1 < result.length) {
            result = [result substringFromIndex:firstNewline.location + 1];
        }
        result = [@"... (log truncated)\n" stringByAppendingString:result];
    } else {
        result = tail;
    }

    // Keep the Markdown code fence intact and avoid posting obvious secrets
    // if a launcher/auth library happened to log one.
    result = [result stringByReplacingOccurrencesOfString:@"```" withString:@"` ` `"];
    NSRegularExpression *secretRegex = [NSRegularExpression
        regularExpressionWithPattern:@"(?i)(access[_-]?token|refresh[_-]?token|password|authorization|api[_-]?key|secret)(\\s*[:=]\\s*)\\S+"
        options:0 error:nil];
    result = [secretRegex stringByReplacingMatchesInString:result options:0
        range:NSMakeRange(0, result.length) withTemplate:@"$1$2[redacted]"];
    NSRegularExpression *bearerRegex = [NSRegularExpression
        regularExpressionWithPattern:@"(?i)Bearer\\s+\\S+" options:0 error:nil];
    result = [bearerRegex stringByReplacingMatchesInString:result options:0
        range:NSMakeRange(0, result.length) withTemplate:@"Bearer [redacted]"];
    return result;
}

- (void)actionReportCrashOnGitHub {
    // Build the (already length-capped) issue URL off the main thread so
    // the crash screen buttons never wait on file reading or regexes.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *issueURL = [self crashReportIssueURL];
        if (!issueURL) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [UIApplication.sharedApplication openURL:issueURL options:@{} completionHandler:nil];
        });
    });
}

- (NSURL *)crashReportIssueURL {
    NSString *title = [NSString stringWithFormat:@"Crash report (exit code %d)", fatalExitCode];
    NSString *appVersion = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"unknown";
    NSString *appBuild = NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"] ?: @"unknown";
    NSUInteger logCharacters = 3500;
    NSURL *issueURL = nil;

    // Percent-encoding can expand the log several times over. Shrink the
    // included tail until the complete prefilled issue URL stays usable.
    while (YES) {
        NSString *log = [self latestLogTailWithMaxCharacters:logCharacters];
        NSString *body = [NSString stringWithFormat:
            @"## What happened?\n"
             @"<!-- Please describe what you were doing when Amethyst crashed. -->\n\n"
             @"## Device info\n"
             @"- Amethyst version: %@ (%@)\n"
             @"- Device: %@\n"
             @"- OS: %@ %@\n"
             @"- Exit code: %d\n\n"
             @"## Latest log (crash excerpt + tail)\n"
             @"```text\n%@\n```\n\n"
             @"_The log above is excerpted to fit the issue URL. Use the share button on the crash screen if the full log is requested._",
            appVersion, appBuild, UIDevice.currentDevice.model,
            UIDevice.currentDevice.systemName, UIDevice.currentDevice.systemVersion,
            fatalExitCode, log];

        NSURLComponents *components = [NSURLComponents new];
        components.scheme = @"https";
        components.host = @"github.com";
        components.path = @"/Ayan4k/Amethyst-iOS/issues/new";
        components.queryItems = @[
            [NSURLQueryItem queryItemWithName:@"title" value:title],
            [NSURLQueryItem queryItemWithName:@"body" value:body]
        ];
        issueURL = components.URL;
        if (issueURL.absoluteString.length <= 7500 || logCharacters <= 500) break;
        logCharacters /= 2;
    }

    return issueURL;
}

- (void)actionStartStopLogOutput {
    canAppendToLog = !canAppendToLog;
    UINavigationItem* item = self.navigationBar.items[0];
    item.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:
            canAppendToLog ? UIBarButtonSystemItemPause : UIBarButtonSystemItemPlay
        target:self action:@selector(actionStartStopLogOutput)];
}

- (void)actionToggleLogOutput {
    if (fatalErrorOccurred) {
        [UIApplication.sharedApplication performSelector:@selector(suspend)];
        dispatch_group_leave(fatalExitGroup);
        return;
    }

    if (self.navController.view.hidden) {
        // Lines were only stored (capped) while hidden; refresh once now.
        [self.logTableView reloadData];
        if (logLines.count > 0) {
            [self.logTableView
                scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:logLines.count - 1 inSection:0]
                atScrollPosition:UITableViewScrollPositionBottom animated:NO];
        }
    }
    UIViewAnimationOptions opt = self.navController.view.hidden ? UIViewAnimationOptionCurveEaseOut : UIViewAnimationOptionCurveEaseIn;
    [UIView transitionWithView:self duration:0.4 options:UIViewAnimationOptionCurveEaseOut animations:^(void){
        CGRect frame = self.frame;
        frame.origin.y = self.navController.view.hidden ? 0 : frame.size.height;
        self.navController.view.hidden = NO;
        self.frame = frame;
    } completion: ^(BOOL finished) {
        self.navController.view.hidden = self.frame.origin.y != 0;
    }];
}

// Main thread only. Replaces the visible lines with a bounded tail and
// reloads once, instead of one table insert + scroll per line.
+ (void)_showLogLines:(NSArray<NSString *> *)lines {
    [logLines removeAllObjects];
    NSUInteger start = lines.count > kMaxLogLines ? lines.count - kMaxLogLines : 0;
    [logLines addObjectsFromArray:[lines subarrayWithRange:NSMakeRange(start, lines.count - start)]];
    [current.logTableView reloadData];
    if (logLines.count > 0) {
        [current.logTableView
            scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:logLines.count - 1 inSection:0]
            atScrollPosition:UITableViewScrollPositionBottom animated:NO];
    }
}

+ (void)appendToLog:(NSString *)string {
    dispatch_async(dispatch_get_main_queue(), ^(void){
        // After a fatal exit the crash screen owns the UI; queued log
        // chunks must drain instantly instead of rebuilding the table.
        if (fatalErrorOccurred) return;
        NSArray *lines = [string componentsSeparatedByCharactersInSet:
            NSCharacterSet.newlineCharacterSet];
        for (NSString *line in lines) {
            if (line.length > 0) [logLines addObject:line];
        }
        if (logLines.count > kMaxLogLines) {
            [logLines removeObjectsInRange:NSMakeRange(0, logLines.count - kMaxLogLines)];
        }
        // While the log view is hidden, storing the capped tail is
        // enough; reloading/scrolling a hidden table per chunk is what
        // starved the main thread during heavy logging.
        if (current.navController.view.hidden) return;
        [current.logTableView reloadData];
        if (logLines.count > 0) {
            [current.logTableView
                scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:logLines.count - 1 inSection:0]
                atScrollPosition:UITableViewScrollPositionBottom animated:NO];
        }
    });
}

+ (BOOL)handleExitCode:(int)code {
    if (!current) return NO;
    // Mark fatal synchronously, before queueing UI work: append blocks
    // already sitting on the main queue then drain as no-ops instead of
    // rebuilding the table ahead of the crash screen and share tap.
    fatalErrorOccurred = YES;
    fatalExitCode = code;
    canAppendToLog = NO;
    dispatch_async(dispatch_get_main_queue(), ^(void){
        // Cleanup navigation bar first so share/report are tappable
        // immediately, before any log reading happens.
        UINavigationBar *navigationBar = current.navigationBar;
        navigationBar.topItem.title = [NSString stringWithFormat:
            localize(@"game.title.exit_code", nil), code];
        UIBarButtonItem *shareItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemAction
            target:current action:@selector(actionShareLatestlog)];
        UIBarButtonItem *reportItem = [[UIBarButtonItem alloc]
            initWithTitle:@"Report on GitHub" style:UIBarButtonItemStylePlain
            target:current action:@selector(actionReportCrashOnGitHub)];
        navigationBar.items[0].leftBarButtonItems = @[shareItem, reportItem];
        UIBarButtonItem *exitItem = navigationBar.items[0].rightBarButtonItems[0];
        navigationBar.items[0].rightBarButtonItems = nil;
        navigationBar.items[0].rightBarButtonItem = exitItem;

        // Show directly instead of actionToggleLogOutput: that action
        // now treats a tap as "exit" because fatal is already marked.
        if (current.navController.view.hidden) {
            [UIView transitionWithView:current duration:0.4
                options:UIViewAnimationOptionCurveEaseOut animations:^(void){
                CGRect frame = current.frame;
                frame.origin.y = 0;
                current.navController.view.hidden = NO;
                current.frame = frame;
            } completion:nil];
        }
        [self _showLogLines:logLines.copy];
    });
    // Load the final tail from disk off the main thread, reading only
    // the last chunk of the file. The old code read the entire
    // latestlog.txt synchronously on the main queue and split every
    // line, which froze the crash screen on large logs. The short
    // delay lets the logging thread flush the last lines first.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // Keep a bounded copy in the crash history (last 10) so it can
        // be viewed/shared later from the menu or Settings.
        [AMEWorldsHistory archiveCrashLogWithExitCode:code];
        const char *home = getenv("AME_HOME");
        if (!home) return;
        NSString *path = [NSString stringWithFormat:@"%s/latestlog.txt", home];
        NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
        if (!handle) return;
        unsigned long long fileSize = [handle seekToEndOfFile];
        unsigned long long bytesToRead = MIN(fileSize, 256ULL * 1024);
        [handle seekToFileOffset:fileSize - bytesToRead];
        NSData *data = [handle readDataToEndOfFile];
        [handle closeFile];
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
            ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        if (!text) return;
        NSArray<NSString *> *lines = [text componentsSeparatedByCharactersInSet:
            NSCharacterSet.newlineCharacterSet];
        NSUInteger start = lines.count > 200 ? lines.count - 200 : 0;
        NSMutableArray<NSString *> *tail = [NSMutableArray arrayWithObject:@"... (latestlog.txt)"];
        [tail addObjectsFromArray:[lines subarrayWithRange:NSMakeRange(start, lines.count - start)]];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _showLogLines:tail];
        });
    });
    return YES;
}

@end
