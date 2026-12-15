#import "PLLogOutputView.h"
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

- (void)actionShareLatestlog {
    NSString *latestlogPath = [NSString stringWithFormat:@"file://%s/latestlog.txt", getenv("AME_HOME")];
    UIActivityViewController *activityVC = [[UIActivityViewController alloc] initWithActivityItems:@[@"latestlog.txt",
        [NSURL URLWithString:latestlogPath]] applicationActivities:nil];
    activityVC.popoverPresentationController.sourceView = self.navigationBar;
        activityVC.popoverPresentationController.sourceRect = self.navigationBar.bounds;
    [currentVC() presentViewController:activityVC animated:YES completion:nil];
}

- (NSString *)latestLogTailWithMaxCharacters:(NSUInteger)maxCharacters {
    const char *home = getenv("AME_HOME");
    if (!home) return @"(latestlog.txt was not available)";

    NSString *path = [NSString stringWithFormat:@"%s/latestlog.txt", home];
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return @"(latestlog.txt was not available)";

    // Read only the end of the file: crash logs can be large, and the issue
    // URL has a practical length limit even after percent-encoding.
    unsigned long long fileSize = [handle seekToEndOfFile];
    unsigned long long bytesToRead = MIN(fileSize, 16384ULL);
    [handle seekToFileOffset:fileSize - bytesToRead];
    NSData *data = [handle readDataToEndOfFile];
    [handle closeFile];

    NSString *log = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!log) {
        log = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    }
    if (log.length == 0) return @"(latestlog.txt was empty)";

    if (log.length > maxCharacters) {
        log = [log substringFromIndex:log.length - maxCharacters];
        NSRange firstNewline = [log rangeOfString:@"\n"];
        if (firstNewline.location != NSNotFound && firstNewline.location + 1 < log.length) {
            log = [log substringFromIndex:firstNewline.location + 1];
        }
        log = [@"... (log truncated)\n" stringByAppendingString:log];
    }

    // Keep the Markdown code fence intact and avoid posting obvious secrets
    // if a launcher/auth library happened to log one.
    log = [log stringByReplacingOccurrencesOfString:@"```" withString:@"` ` `"];
    NSRegularExpression *secretRegex = [NSRegularExpression
        regularExpressionWithPattern:@"(?i)(access[_-]?token|refresh[_-]?token|password|authorization|api[_-]?key|secret)(\\s*[:=]\\s*)\\S+"
        options:0 error:nil];
    log = [secretRegex stringByReplacingMatchesInString:log options:0
        range:NSMakeRange(0, log.length) withTemplate:@"$1$2[redacted]"];
    NSRegularExpression *bearerRegex = [NSRegularExpression
        regularExpressionWithPattern:@"(?i)Bearer\\s+\\S+" options:0 error:nil];
    log = [bearerRegex stringByReplacingMatchesInString:log options:0
        range:NSMakeRange(0, log.length) withTemplate:@"Bearer [redacted]"];
    return log;
}

- (void)actionReportCrashOnGitHub {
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
             @"## Latest log (tail)\n"
             @"```text\n%@\n```\n\n"
             @"_The log above is truncated to fit the issue URL. Use the share button on the crash screen if the full latestlog.txt is requested._",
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

    if (issueURL) {
        [UIApplication.sharedApplication openURL:issueURL options:@{} completionHandler:nil];
    }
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

+ (void)_appendToLog:(NSString *)line {
    if (line.length == 0) {
        return;
    }

    NSIndexPath *indexPath = [NSIndexPath indexPathForRow:logLines.count inSection:0];
    [logLines addObject:line];
    UIView.animationsEnabled = NO;
    [current.logTableView beginUpdates];
    [current.logTableView
        insertRowsAtIndexPaths:@[indexPath]
        withRowAnimation:UITableViewRowAnimationNone];
    [current.logTableView endUpdates];
    UIView.animationsEnabled = YES;

    [current.logTableView 
        scrollToRowAtIndexPath:indexPath
        atScrollPosition:UITableViewScrollPositionBottom animated:NO];
}

+ (void)appendToLog:(NSString *)string {
    dispatch_async(dispatch_get_main_queue(), ^(void){
        NSArray *lines = [string componentsSeparatedByCharactersInSet:
            NSCharacterSet.newlineCharacterSet];
        for (NSString *line in lines) {
            [self _appendToLog:line];
        }
    });
}

+ (BOOL)handleExitCode:(int)code {
    if (!current) return NO;
    dispatch_async(dispatch_get_main_queue(), ^(void){
        if (current.navController.view.hidden) {
            [current actionToggleLogOutput];
        }
        // Cleanup navigation bar
        UINavigationBar *navigationBar = current.navigationBar;
        navigationBar.topItem.title = [NSString stringWithFormat:
            localize(@"game.title.exit_code", nil), code];
        fatalExitCode = code;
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

        if (canAppendToLog) {
            canAppendToLog = NO;
            fatalErrorOccurred = YES;
            return;
        }
        [current actionClearLogOutput];
        [self _appendToLog:@"... (latestlog.txt)"];
        NSString *latestlogPath = [NSString stringWithFormat:@"%s/latestlog.txt", getenv("AME_HOME")];
        NSString *linesStr = [NSString stringWithContentsOfFile:latestlogPath
            encoding:NSUTF8StringEncoding error:nil];
        NSArray *lines = [linesStr componentsSeparatedByCharactersInSet:
            NSCharacterSet.newlineCharacterSet];

        // Print last 100 lines from latestlog.txt
        for (int i = (lines.count > 100) ? lines.count - 100 : 0; i < lines.count; i++) {
            [self _appendToLog:lines[i]];
        }

        fatalErrorOccurred = YES;
    });
    return YES;
}

@end
