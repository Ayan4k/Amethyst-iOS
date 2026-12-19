#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#import "LauncherWorldsHistory.h"
#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "UZKArchive.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

static NSString *AMEHomePath(void) {
    const char *home = getenv("AME_HOME");
    return home ? @(home) : NSHomeDirectory();
}

static NSString *AMEFormattedBytes(unsigned long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes
                                           countStyle:NSByteCountFormatterCountStyleFile];
}

// Topmost presented view controller, so alerts land on whatever the
// player is actually looking at (split view detail, a sheet, ...).
static UIViewController *AMETopViewController(UIViewController *presenter) {
    UIViewController *top = presenter;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

static void AMEShowAlert(UIViewController *presenter, NSString *title, NSString *message) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *top = AMETopViewController(presenter);
        if (!top) return;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
            message:message preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil)
            style:UIAlertActionStyleDefault handler:nil]];
        [top presentViewController:alert animated:YES completion:nil];
    });
}

// Small modal progress sheet (determinate bar or spinner) used by
// world import/export and the storage calculation, so large worlds
// never look like a frozen app.
@interface AMEProgressViewController : UIViewController
@property(nonatomic) UILabel *titleLabel;
@property(nonatomic) UILabel *detailLabel;
@property(nonatomic) UIProgressView *progressView;
@property(nonatomic) UIActivityIndicatorView *spinner;
@property(nonatomic) NSString *titleText;
- (void)updateWithFraction:(double)fraction detail:(NSString *)detail;
@end

@implementation AMEProgressViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.modalInPresentation = YES;

    self.titleLabel = [UILabel new];
    self.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.titleLabel.numberOfLines = 0;
    self.titleLabel.text = self.titleText;

    self.detailLabel = [UILabel new];
    self.detailLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    self.detailLabel.textColor = UIColor.secondaryLabelColor;
    self.detailLabel.textAlignment = NSTextAlignmentCenter;
    self.detailLabel.numberOfLines = 0;

    self.progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    [self.spinner startAnimating];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.spinner, self.titleLabel, self.progressView, self.detailLabel]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:32],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-32],
        [self.progressView.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
    ]];
    self.preferredContentSize = CGSizeMake(360, 220);
}

- (void)updateWithFraction:(double)fraction detail:(NSString *)detail {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (detail) self.detailLabel.text = detail;
        if (fraction < 0) {
            self.progressView.hidden = YES;
            self.spinner.hidden = NO;
        } else {
            self.progressView.hidden = NO;
            self.spinner.hidden = YES;
            [self.progressView setProgress:(float)MIN(1.0, MAX(0.0, fraction)) animated:YES];
        }
    });
}

@end

static AMEProgressViewController *AMEPresentProgress(UIViewController *presenter, NSString *title) {
    AMEProgressViewController *vc = [AMEProgressViewController new];
    vc.titleText = title;
    vc.modalPresentationStyle = UIModalPresentationFormSheet;
    [AMETopViewController(presenter) presentViewController:vc animated:YES completion:nil];
    return vc;
}

static void AMEDismissProgress(AMEProgressViewController *vc, void (^completion)(void)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (vc.presentingViewController) {
            [vc dismissViewControllerAnimated:YES completion:completion];
        } else if (completion) {
            completion();
        }
    });
}

#pragma mark - File helpers

// Total size of a file or directory tree. Symlinks are not followed,
// so a stray link can never send this around in circles.
static unsigned long long AMEDirectorySize(NSString *path) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&isDir]) return 0;
    if (!isDir) {
        return [fm attributesOfItemAtPath:path error:nil].fileSize;
    }
    unsigned long long total = 0;
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:path];
    for (NSString *relative in enumerator) {
        NSString *full = [path stringByAppendingPathComponent:relative];
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
        if ([attrs.fileType isEqualToString:NSFileTypeSymbolicLink]) {
            [enumerator skipDescendants];
            continue;
        }
        if ([attrs.fileType isEqualToString:NSFileTypeRegular]) {
            total += attrs.fileSize;
        }
    }
    return total;
}

static NSString *AMESanitizedWorldName(NSString *name) {
    NSString *clean = [name stringByReplacingOccurrencesOfString:@"/" withString:@"-"];
    clean = [clean stringByTrimmingCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@" ."]];
    return clean.length ? clean : @"Imported World";
}

static NSString *AMEUniqueWorldName(NSString *base, NSString *savesDir) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:[savesDir stringByAppendingPathComponent:base]]) return base;
    for (NSInteger i = 2; i < 1000; i++) {
        NSString *candidate = [NSString stringWithFormat:@"%@ %ld", base, (long)i];
        if (![fm fileExistsAtPath:[savesDir stringByAppendingPathComponent:candidate]]) {
            return candidate;
        }
    }
    return [NSString stringWithFormat:@"%@ %@", base, NSUUID.UUID.UUIDString];
}

#pragma mark - AMEWorldsHistory

@implementation AMEWorldsHistory

+ (NSString *)savesDirectoryForProfileName:(NSString *)profileName {
    NSDictionary *profile = profileName ? PLProfiles.current.profiles[profileName] : nil;
    NSString *gameDir = [profile isKindOfClass:NSDictionary.class] ? profile[@"gameDir"] : nil;
    if (![gameDir isKindOfClass:NSString.class] || gameDir.length == 0) gameDir = @".";
    NSString *path = [NSString stringWithFormat:@"%@/instances/%@/%@/saves",
        AMEHomePath(), getPrefObject(@"general.game_directory") ?: @"default", gameDir];
    return path.stringByStandardizingPath;
}

+ (NSArray<NSDictionary *> *)worldsForProfileName:(NSString *)profileName {
    NSString *savesDir = [self savesDirectoryForProfileName:profileName];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary *> *worlds = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:savesDir error:nil]) {
        if ([name hasPrefix:@"."]) continue;
        NSString *path = [savesDir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:path isDirectory:&isDir] || !isDir) continue;
        NSString *levelDat = [path stringByAppendingPathComponent:@"level.dat"];
        NSDictionary *attrs = [fm attributesOfItemAtPath:levelDat error:nil];
        if (!attrs) continue; // not a world folder
        [worlds addObject:@{
            @"name": name,
            @"path": path,
            @"modified": attrs.fileModificationDate ?: NSDate.distantPast,
        }];
    }
    [worlds sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"modified"] compare:a[@"modified"]];
    }];
    return worlds;
}

+ (NSString *)mostRecentWorldNameForProfileName:(NSString *)profileName {
    return [self worldsForProfileName:profileName].firstObject[@"name"];
}

+ (void)recordLaunchOfProfile:(NSString *)profileName {
    if (profileName.length == 0) return;
    @try {
        setPrefObject(@"internal.last_launch_profile", profileName);
        NSString *world = [self mostRecentWorldNameForProfileName:profileName];
        setPrefObject(@"internal.last_launch_world", world ?: @"");
        setPrefObject(@"internal.last_launch_date",
            [NSString stringWithFormat:@"%f", NSDate.date.timeIntervalSince1970]);
    } @catch (NSException *exception) {
        NSLog(@"[QuickLaunch] Could not record launch: %@", exception);
    }
}

+ (NSString *)lastLaunchedProfileName {
    NSString *name = getPrefObject(@"internal.last_launch_profile");
    return [name isKindOfClass:NSString.class] && name.length ? name : nil;
}

+ (NSString *)lastLaunchedWorldName {
    NSString *name = getPrefObject(@"internal.last_launch_world");
    return [name isKindOfClass:NSString.class] && name.length ? name : nil;
}

#pragma mark Crash history

+ (NSString *)crashHistoryDirectory {
    NSString *dir = [AMEHomePath() stringByAppendingPathComponent:@"crash-history"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

+ (NSString *)redactedLine:(NSString *)line {
    NSString *result = line;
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

// Short human cause from the log tail: the last exception/error line.
+ (NSString *)crashCauseFromLogData:(NSData *)data exitCode:(int)code {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    NSString *cause = nil;
    for (NSString *rawLine in [text componentsSeparatedByCharactersInSet:
            NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceCharacterSet];
        if (line.length == 0) continue;
        if ([line containsString:@"Caused by:"] ||
            [line containsString:@"Exception"] ||
            [line containsString:@"FATAL"] ||
            [line containsString:@"SIGSEGV"] ||
            [line containsString:@"SIGABRT"]) {
            cause = line;
        }
    }
    if (!cause) {
        cause = [NSString stringWithFormat:@"Exit code %d", code];
    }
    cause = [self redactedLine:cause];
    if (cause.length > 160) cause = [[cause substringToIndex:157] stringByAppendingString:@"..."];
    return cause;
}

+ (void)archiveCrashLogWithExitCode:(int)code {
    // One archive per crash: handleExitCode can be reached again while
    // the crash screen is up, and duplicates would push real history out.
    static NSDate *lastArchiveDate;
    if (lastArchiveDate && -lastArchiveDate.timeIntervalSinceNow < 10) return;
    lastArchiveDate = NSDate.date;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            NSString *logPath = [AMEHomePath() stringByAppendingPathComponent:@"latestlog.txt"];
            NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:logPath];
            if (!handle) return;
            unsigned long long fileSize = [handle seekToEndOfFile];
            // Same bounded head+tail as the crash share sheet (e028058):
            // header for environment info, tail for the crash itself.
            const unsigned long long kHeadBytes = 16ULL * 1024;
            const unsigned long long kTailBytes = 512ULL * 1024;
            NSMutableData *data = [NSMutableData data];
            if (fileSize <= kHeadBytes + kTailBytes) {
                [handle seekToFileOffset:0];
                [data appendData:[handle readDataToEndOfFile]];
            } else {
                [handle seekToFileOffset:0];
                [data appendData:[handle readDataOfLength:(NSUInteger)kHeadBytes]];
                NSString *marker = [NSString stringWithFormat:
                    @"\n... (middle of log omitted: %llu bytes total, head and tail kept) ...\n",
                    fileSize];
                [data appendData:[marker dataUsingEncoding:NSUTF8StringEncoding]];
                [handle seekToFileOffset:fileSize - kTailBytes];
                [data appendData:[handle readDataToEndOfFile]];
            }
            [handle closeFile];
            if (data.length == 0) return;

            NSString *dir = [self crashHistoryDirectory];
            NSDateFormatter *formatter = [NSDateFormatter new];
            formatter.dateFormat = @"yyyyMMdd-HHmmss";
            NSString *base = [NSString stringWithFormat:@"crash-%@",
                [formatter stringFromDate:NSDate.date]];
            NSString *logFile = [dir stringByAppendingPathComponent:
                [base stringByAppendingPathExtension:@"log"]];
            for (NSInteger i = 2;
                 [NSFileManager.defaultManager fileExistsAtPath:logFile] && i < 100; i++) {
                logFile = [dir stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"%@-%ld.log", base, (long)i]];
            }
            if (![data writeToFile:logFile atomically:YES]) return;

            NSString *profileName = PLProfiles.current.selectedProfileName ?: @"";
            NSDictionary *profile = PLProfiles.current.profiles[profileName];
            NSString *version = [profile isKindOfClass:NSDictionary.class]
                ? (profile[@"lastVersionId"] ?: @"") : @"";
            NSData *tail = data.length > 65536
                ? [data subdataWithRange:NSMakeRange(data.length - 65536, 65536)] : data;
            NSDictionary *metadata = @{
                @"date": @([NSDate.date timeIntervalSince1970]),
                @"exitCode": @(code),
                @"profile": profileName,
                @"version": version,
                @"cause": [self crashCauseFromLogData:tail exitCode:code],
            };
            NSData *json = [NSJSONSerialization dataWithJSONObject:metadata options:0 error:nil];
            [json writeToFile:[logFile.stringByDeletingPathExtension
                stringByAppendingPathExtension:@"json"] atomically:YES];

            // Keep only the last 10 crashes.
            NSFileManager *fm = NSFileManager.defaultManager;
            NSMutableArray<NSString *> *logs = [NSMutableArray array];
            for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
                if ([name hasPrefix:@"crash-"] && [name hasSuffix:@".log"]) {
                    [logs addObject:name];
                }
            }
            [logs sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
                NSDate *dateA = [fm attributesOfItemAtPath:
                    [dir stringByAppendingPathComponent:a] error:nil].fileModificationDate;
                NSDate *dateB = [fm attributesOfItemAtPath:
                    [dir stringByAppendingPathComponent:b] error:nil].fileModificationDate;
                return [dateB compare:dateA];
            }];
            for (NSUInteger i = 10; i < logs.count; i++) {
                NSString *old = [dir stringByAppendingPathComponent:logs[i]];
                [fm removeItemAtPath:old error:nil];
                [fm removeItemAtPath:[old.stringByDeletingPathExtension
                    stringByAppendingPathExtension:@"json"] error:nil];
            }
        } @catch (NSException *exception) {
            NSLog(@"[CrashHistory] Could not archive crash log: %@", exception);
        }
    });
}

+ (NSArray<NSDictionary *> *)crashHistoryEntries {
    NSString *dir = [self crashHistoryDirectory];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if (![name hasPrefix:@"crash-"] || ![name hasSuffix:@".log"]) continue;
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[@"path"] = path;
        NSDate *modified = [fm attributesOfItemAtPath:path error:nil].fileModificationDate;
        entry[@"date"] = modified ?: NSDate.distantPast;
        NSString *metaPath = [path.stringByDeletingPathExtension
            stringByAppendingPathExtension:@"json"];
        NSData *json = [NSData dataWithContentsOfFile:metaPath];
        NSDictionary *metadata = json
            ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
        if ([metadata isKindOfClass:NSDictionary.class]) {
            [entry addEntriesFromDictionary:metadata];
            if ([metadata[@"date"] isKindOfClass:NSNumber.class]) {
                entry[@"date"] = [NSDate dateWithTimeIntervalSince1970:
                    [metadata[@"date"] doubleValue]];
            }
        }
        if (![entry[@"cause"] isKindOfClass:NSString.class]) {
            entry[@"cause"] = @"";
        }
        [entries addObject:entry];
    }
    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"date"] compare:a[@"date"]];
    }];
    return entries;
}

#pragma mark Storage

+ (BOOL)freeBytes:(unsigned long long *)freeBytes totalBytes:(unsigned long long *)totalBytes {
    NSDictionary *attrs = [NSFileManager.defaultManager
        attributesOfFileSystemForPath:AMEHomePath() error:nil];
    if (!attrs) return NO;
    if (freeBytes) *freeBytes = [attrs[NSFileSystemFreeSize] unsignedLongLongValue];
    if (totalBytes) *totalBytes = [attrs[NSFileSystemSize] unsignedLongLongValue];
    return YES;
}

+ (void)checkStorageAndWarnFromViewController:(UIViewController *)presenter {
    static BOOL checkedThisLaunch;
    if (checkedThisLaunch) return;
    checkedThisLaunch = YES;
    if (!getPrefBool(@"general.storage_warning")) return;

    unsigned long long freeBytes = 0, totalBytes = 0;
    if (![self freeBytes:&freeBytes totalBytes:&totalBytes] || totalBytes == 0) return;
    BOOL lowAbsolute = freeBytes < 2ULL * 1024 * 1024 * 1024;
    BOOL lowFraction = freeBytes * 20 < totalBytes; // under 5%
    if (!lowAbsolute && !lowFraction) return;

    // Not nagging: a dismissal snoozes the warning for a week.
    NSString *dismissed = getPrefObject(@"general.storage_warning_dismissed");
    if ([dismissed isKindOfClass:NSString.class] && dismissed.length) {
        NSTimeInterval dismissedAt = dismissed.doubleValue;
        if (NSDate.date.timeIntervalSince1970 - dismissedAt < 7 * 24 * 3600) return;
    }

    NSString *message = [NSString stringWithFormat:localize(@"storage.warning.message", nil),
        AMEFormattedBytes(freeBytes), AMEFormattedBytes(totalBytes)];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
        UIViewController *top = AMETopViewController(presenter);
        // Something else (What's New, JIT alert) is on screen; retry once
        // instead of stacking alerts on top of each other.
        if (!top || top.presentedViewController) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                UIViewController *retryTop = AMETopViewController(presenter);
                if (!retryTop || retryTop.presentedViewController) return;
                [self presentStorageWarningFrom:retryTop message:message];
            });
            return;
        }
        [self presentStorageWarningFrom:top message:message];
    });
}

+ (void)presentStorageWarningFrom:(UIViewController *)presenter message:(NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"storage.warning.title", nil)
        message:message preferredStyle:UIAlertControllerStyleAlert];
    void (^snooze)(void) = ^{
        setPrefObject(@"general.storage_warning_dismissed",
            [NSString stringWithFormat:@"%f", NSDate.date.timeIntervalSince1970]);
    };
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil)
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { snooze(); }]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"storage.warning.view", nil)
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            snooze();
            [self presentStorageUsageFromViewController:presenter];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"storage.warning.turn_off", nil)
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            setPrefBool(@"general.storage_warning", NO);
        }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

+ (void)presentStorageUsageFromViewController:(UIViewController *)presenter {
    AMEProgressViewController *progress = AMEPresentProgress(presenter,
        localize(@"preference.title.storage_usage", nil));
    [progress updateWithFraction:-1 detail:localize(@"storage.calculating", nil)];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        unsigned long long freeBytes = 0, totalBytes = 0;
        [self freeBytes:&freeBytes totalBytes:&totalBytes];

        NSString *home = AMEHomePath();
        NSFileManager *fm = NSFileManager.defaultManager;
        NSMutableArray<NSDictionary *> *breakdown = [NSMutableArray array];
        unsigned long long amethystTotal = 0;
        for (NSString *name in [fm contentsOfDirectoryAtPath:home error:nil]) {
            unsigned long long size = AMEDirectorySize(
                [home stringByAppendingPathComponent:name]);
            if (size == 0) continue;
            amethystTotal += size;
            [breakdown addObject:@{@"name": name, @"size": @(size)}];
        }
        [breakdown sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [b[@"size"] compare:a[@"size"]];
        }];

        NSMutableString *message = [NSMutableString stringWithFormat:
            localize(@"storage.usage.summary", nil),
            AMEFormattedBytes(freeBytes), AMEFormattedBytes(totalBytes),
            AMEFormattedBytes(amethystTotal)];
        NSUInteger shown = MIN(breakdown.count, (NSUInteger)8);
        for (NSUInteger i = 0; i < shown; i++) {
            [message appendFormat:@"\n%@: %@", breakdown[i][@"name"],
                AMEFormattedBytes([breakdown[i][@"size"] unsignedLongLongValue])];
        }
        if (breakdown.count > shown) {
            unsigned long long rest = 0;
            for (NSUInteger i = shown; i < breakdown.count; i++) {
                rest += [breakdown[i][@"size"] unsignedLongLongValue];
            }
            [message appendFormat:@"\n%@: %@", localize(@"storage.usage.other", nil),
                AMEFormattedBytes(rest)];
        }
        AMEDismissProgress(progress, ^{
            AMEShowAlert(presenter, localize(@"preference.title.storage_usage", nil), message);
        });
    });
}

+ (void)presentWorldsFromViewController:(UIViewController *)presenter {
    Class vcClass = NSClassFromString(@"AMEWorldsViewController");
    UIViewController *vc = [vcClass new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [AMETopViewController(presenter) presentViewController:nav animated:YES completion:nil];
}

+ (void)presentCrashHistoryFromViewController:(UIViewController *)presenter {
    Class vcClass = NSClassFromString(@"AMECrashHistoryViewController");
    UIViewController *vc = [vcClass new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [AMETopViewController(presenter) presentViewController:nav animated:YES completion:nil];
}

@end

#pragma mark - Worlds screen

@interface AMEWorldsViewController : UITableViewController <UIDocumentPickerDelegate>
@property(nonatomic) NSString *profileName;
@property(nonatomic) NSArray<NSDictionary *> *worlds;
@property(nonatomic) NSMutableDictionary<NSString *, NSNumber *> *worldSizes;
@property(nonatomic) UZKArchive *importArchive;
@end

@implementation AMEWorldsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = localize(@"worlds.title", nil);
    self.profileName = PLProfiles.current.selectedProfileName;
    self.worldSizes = [NSMutableDictionary dictionary];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
        target:self action:@selector(actionDone)];
    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithTitle:localize(@"worlds.import", nil)
            style:UIBarButtonItemStylePlain target:self action:@selector(actionImport)],
        [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"person.crop.rectangle"]
            style:UIBarButtonItemStylePlain target:self action:@selector(actionPickProfile:)],
    ];
    [self reloadWorlds];
}

- (void)actionDone {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)reloadWorlds {
    self.worlds = [AMEWorldsHistory worldsForProfileName:self.profileName];
    [self.tableView reloadData];
    // Sizes can take a while on big worlds; fill them in off-thread.
    NSArray<NSDictionary *> *worlds = self.worlds;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableDictionary<NSString *, NSNumber *> *sizes = [NSMutableDictionary dictionary];
        for (NSDictionary *world in worlds) {
            sizes[world[@"path"]] = @(AMEDirectorySize(world[@"path"]));
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.worldSizes addEntriesFromDictionary:sizes];
            [self.tableView reloadData];
        });
    });
}

- (void)actionPickProfile:(UIBarButtonItem *)sender {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:localize(@"worlds.profile", nil) message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *name in PLProfiles.current.orderedProfileNames) {
        NSString *title = [name isEqualToString:self.profileName]
            ? [NSString stringWithFormat:@"✓ %@", name] : name;
        [sheet addAction:[UIAlertAction actionWithTitle:title
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                self.profileName = name;
                [self reloadWorlds];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark Table

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSString *lastWorld = [AMEWorldsHistory lastLaunchedWorldName];
    NSString *lastProfile = [AMEWorldsHistory lastLaunchedProfileName];
    if (lastWorld && lastProfile) {
        return [NSString stringWithFormat:localize(@"worlds.header.last_played", nil),
            self.profileName ?: @"", lastWorld, lastProfile];
    }
    return [NSString stringWithFormat:localize(@"worlds.header.profile", nil),
        self.profileName ?: @""];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)self.worlds.count, 1);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"world"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
            reuseIdentifier:@"world"];
    }
    if (self.worlds.count == 0) {
        cell.textLabel.text = localize(@"worlds.empty", nil);
        cell.detailTextLabel.text = localize(@"worlds.empty.detail", nil);
        cell.imageView.image = [UIImage systemImageNamed:@"globe"];
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSDictionary *world = self.worlds[indexPath.row];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.imageView.image = [UIImage systemImageNamed:@"globe"];
    cell.textLabel.text = world[@"name"];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    NSString *detail = [formatter stringFromDate:world[@"modified"]];
    NSNumber *size = self.worldSizes[world[@"path"]];
    if (size) {
        detail = [NSString stringWithFormat:@"%@ · %@", detail,
            AMEFormattedBytes(size.unsignedLongLongValue)];
    }
    cell.detailTextLabel.text = detail;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.worlds.count == 0) return;
    NSDictionary *world = self.worlds[indexPath.row];
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:world[@"name"] message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"worlds.export", nil)
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self exportWorld:world fromView:cell];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = cell;
    sheet.popoverPresentationController.sourceRect = cell.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark Export

- (void)exportWorld:(NSDictionary *)world fromView:(UIView *)sourceView {
    NSString *worldPath = world[@"path"];
    NSString *worldName = world[@"name"];
    AMEProgressViewController *progress = AMEPresentProgress(self,
        [NSString stringWithFormat:localize(@"worlds.exporting", nil), worldName]);
    [progress updateWithFraction:0 detail:nil];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *exportDir = [NSTemporaryDirectory()
            stringByAppendingPathComponent:@"AmethystWorldExports"];
        [fm createDirectoryAtPath:exportDir withIntermediateDirectories:YES
            attributes:nil error:nil];
        NSString *zipPath = [exportDir stringByAppendingPathComponent:
            [worldName stringByAppendingPathExtension:@"zip"]];
        [fm removeItemAtPath:zipPath error:nil];

        // Collect files first so progress is by bytes, not file count.
        NSMutableArray<NSString *> *relativeFiles = [NSMutableArray array];
        unsigned long long totalBytes = 0;
        NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:worldPath];
        for (NSString *relative in enumerator) {
            NSString *full = [worldPath stringByAppendingPathComponent:relative];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            if ([attrs.fileType isEqualToString:NSFileTypeSymbolicLink]) {
                [enumerator skipDescendants];
                continue;
            }
            if (![attrs.fileType isEqualToString:NSFileTypeRegular]) continue;
            // session.lock only marks "world is open"; exporting it can
            // make another launcher think the world is still in use.
            if ([relative.lastPathComponent isEqualToString:@"session.lock"] ||
                [relative.lastPathComponent isEqualToString:@".DS_Store"]) continue;
            [relativeFiles addObject:relative];
            totalBytes += attrs.fileSize;
        }

        NSError *error = nil;
        UZKArchive *archive = [[UZKArchive alloc] initWithPath:zipPath error:&error];
        unsigned long long writtenBytes = 0;
        BOOL ok = archive != nil;
        for (NSString *relative in relativeFiles) {
            if (!ok) break;
            NSString *full = [worldPath stringByAppendingPathComponent:relative];
            NSString *entry = [worldName stringByAppendingPathComponent:relative];
            __block unsigned long long fileBytes = 0;
            ok = [archive writeIntoBuffer:entry error:&error
                block:^BOOL(BOOL (^writeData)(const void *bytes, unsigned int length),
                            NSError **actionError) {
                NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:full];
                if (!handle) {
                    if (actionError) {
                        *actionError = [NSError errorWithDomain:NSCocoaErrorDomain
                            code:NSFileReadNoSuchFileError
                            userInfo:@{NSLocalizedDescriptionKey: full}];
                    }
                    return NO;
                }
                while (YES) {
                    @autoreleasepool {
                        NSData *chunk = [handle readDataOfLength:256 * 1024];
                        if (chunk.length == 0) break;
                        if (!writeData(chunk.bytes, (unsigned int)chunk.length)) {
                            [handle closeFile];
                            return NO;
                        }
                        fileBytes += chunk.length;
                    }
                }
                [handle closeFile];
                return YES;
            }];
            writtenBytes += fileBytes;
            double fraction = totalBytes ? (double)writtenBytes / (double)totalBytes : 1.0;
            [progress updateWithFraction:fraction
                detail:[NSString stringWithFormat:@"%@ / %@",
                    AMEFormattedBytes(writtenBytes), AMEFormattedBytes(totalBytes)]];
        }

        if (!ok) {
            [fm removeItemAtPath:zipPath error:nil];
            AMEDismissProgress(progress, ^{
                AMEShowAlert(self, localize(@"worlds.export.failed", nil),
                    error.localizedDescription ?: localize(@"worlds.unknown_error", nil));
            });
            return;
        }
        AMEDismissProgress(progress, ^{
            UIActivityViewController *share = [[UIActivityViewController alloc]
                initWithActivityItems:@[[NSURL fileURLWithPath:zipPath]]
                applicationActivities:nil];
            share.popoverPresentationController.sourceView = sourceView;
            share.popoverPresentationController.sourceRect = sourceView.bounds;
            // The zip is a temp copy; remove it once sharing ends.
            share.completionWithItemsHandler = ^(UIActivityType activityType,
                    BOOL completed, NSArray *returnedItems, NSError *activityError) {
                [NSFileManager.defaultManager removeItemAtPath:zipPath error:nil];
            };
            [self presentViewController:share animated:YES completion:nil];
        });
    });
}

#pragma mark Import

- (void)actionImport {
    NSArray<UTType *> *types = @[
        [UTType typeWithIdentifier:@"public.zip-archive"],
        [UTType typeWithIdentifier:@"public.folder"],
    ];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
        didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSDictionary *plan = [self importPlanForURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    // Let the picker finish dismissing before presenting anything.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
        if (plan[@"error"]) {
            AMEShowAlert(self, localize(@"worlds.import.invalid", nil), plan[@"error"]);
            return;
        }
        [self confirmImportPlan:plan sourceURL:url];
    });
}

// Validates the picked item and works out the world name and where
// level.dat sits inside it. Returns {error: ...} when it is not a world.
- (NSDictionary *)importPlanForURL:(NSURL *)url {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *path = url.path;
    BOOL isDir = NO;
    [fm fileExistsAtPath:path isDirectory:&isDir];
    if (isDir) {
        if ([fm fileExistsAtPath:[path stringByAppendingPathComponent:@"level.dat"]]) {
            return @{@"kind": @"folder", @"innerPath": path,
                     @"name": AMESanitizedWorldName(path.lastPathComponent)};
        }
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        for (NSString *name in [fm contentsOfDirectoryAtPath:path error:nil]) {
            NSString *child = [path stringByAppendingPathComponent:name];
            BOOL childIsDir = NO;
            if ([fm fileExistsAtPath:child isDirectory:&childIsDir] && childIsDir &&
                [fm fileExistsAtPath:[child stringByAppendingPathComponent:@"level.dat"]]) {
                [candidates addObject:child];
            }
        }
        if (candidates.count == 1) {
            return @{@"kind": @"folder", @"innerPath": candidates.firstObject,
                     @"name": AMESanitizedWorldName(candidates.firstObject.lastPathComponent)};
        }
        return @{@"error": localize(@"worlds.import.no_level_dat", nil)};
    }

    NSError *error = nil;
    UZKArchive *archive = [[UZKArchive alloc] initWithPath:path error:&error];
    if (!archive) {
        return @{@"error": error.localizedDescription
            ?: localize(@"worlds.import.not_zip", nil)};
    }
    NSArray<NSString *> *entries = [archive listFilenames:&error];
    if (!entries) {
        return @{@"error": error.localizedDescription
            ?: localize(@"worlds.import.not_zip", nil)};
    }
    NSMutableSet<NSString *> *worldRoots = [NSMutableSet set];
    for (NSString *entry in entries) {
        // Zip-slip guard: nothing may escape the staging folder.
        if ([entry hasPrefix:@"/"] ||
            [[entry componentsSeparatedByString:@"/"] containsObject:@".."]) {
            return @{@"error": localize(@"worlds.import.unsafe_zip", nil)};
        }
        if ([entry isEqualToString:@"level.dat"]) {
            [worldRoots addObject:@""];
        } else if ([entry hasSuffix:@"/level.dat"]) {
            NSString *root = [entry substringToIndex:entry.length - @"/level.dat".length];
            if (![root containsString:@"/"]) [worldRoots addObject:root];
        }
    }
    if (worldRoots.count == 0) {
        return @{@"error": localize(@"worlds.import.no_level_dat", nil)};
    }
    if (worldRoots.count > 1) {
        return @{@"error": localize(@"worlds.import.multiple_worlds", nil)};
    }
    NSString *root = worldRoots.anyObject;
    NSString *name = root.length ? root
        : path.lastPathComponent.stringByDeletingPathExtension;
    return @{@"kind": @"zip", @"innerRoot": root,
             @"name": AMESanitizedWorldName(name)};
}

- (void)confirmImportPlan:(NSDictionary *)plan sourceURL:(NSURL *)url {
    NSString *name = plan[@"name"];
    NSString *savesDir = [AMEWorldsHistory savesDirectoryForProfileName:self.profileName];
    BOOL collision = [NSFileManager.defaultManager
        fileExistsAtPath:[savesDir stringByAppendingPathComponent:name]];
    NSString *message = collision
        ? [NSString stringWithFormat:localize(@"worlds.import.collision", nil),
            name, self.profileName ?: @""]
        : [NSString stringWithFormat:localize(@"worlds.import.confirm", nil),
            name, self.profileName ?: @""];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"worlds.import", nil) message:message
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
        style:UIAlertActionStyleCancel handler:nil]];
    if (collision) {
        NSString *unique = AMEUniqueWorldName(name, savesDir);
        [alert addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:
                localize(@"worlds.import.keep_both", nil), unique]
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                [self performImportPlan:plan sourceURL:url destinationName:unique replace:NO];
            }]];
        [alert addAction:[UIAlertAction
            actionWithTitle:localize(@"worlds.import.replace", nil)
            style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
                [self performImportPlan:plan sourceURL:url destinationName:name replace:YES];
            }]];
    } else {
        [alert addAction:[UIAlertAction actionWithTitle:localize(@"worlds.import", nil)
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                [self performImportPlan:plan sourceURL:url destinationName:name replace:NO];
            }]];
    }
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
        change:(NSDictionary *)change context:(void *)context {
    // Import extraction progress (UZKArchive is NSProgressReporting).
    if (object == self.importArchive && [keyPath isEqualToString:@"progress.fractionCompleted"]) {
        double fraction = self.importArchive.progress.fractionCompleted;
        AMEProgressViewController *progress = (__bridge AMEProgressViewController *)context;
        [progress updateWithFraction:fraction detail:nil];
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (void)performImportPlan:(NSDictionary *)plan sourceURL:(NSURL *)url
        destinationName:(NSString *)destinationName replace:(BOOL)replace {
    NSString *savesDir = [AMEWorldsHistory savesDirectoryForProfileName:self.profileName];
    AMEProgressViewController *progress = AMEPresentProgress(self,
        [NSString stringWithFormat:localize(@"worlds.importing", nil), destinationName]);
    [progress updateWithFraction:-1 detail:nil];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSError *error = nil;
        [fm createDirectoryAtPath:savesDir withIntermediateDirectories:YES
            attributes:nil error:&error];
        // Stage inside saves/ (same volume, so the final move is a
        // rename) and only move into place once fully extracted/copied.
        NSString *staging = [savesDir stringByAppendingPathComponent:
            [NSString stringWithFormat:@".ame-import-%@", NSUUID.UUID.UUIDString]];
        NSString *stagedWorld = nil;
        BOOL ok = error == nil;

        if (ok && [plan[@"kind"] isEqualToString:@"zip"]) {
            NSString *root = plan[@"innerRoot"];
            NSString *extractDir = root.length ? staging
                : [staging stringByAppendingPathComponent:destinationName];
            [fm createDirectoryAtPath:extractDir withIntermediateDirectories:YES
                attributes:nil error:&error];
            UZKArchive *archive = [[UZKArchive alloc] initWithPath:url.path error:&error];
            self.importArchive = archive;
            [archive addObserver:self forKeyPath:@"progress.fractionCompleted"
                options:NSKeyValueObservingOptionNew context:(__bridge void *)progress];
            ok = archive && [archive extractFilesTo:extractDir overwrite:NO error:&error];
            [archive removeObserver:self forKeyPath:@"progress.fractionCompleted"];
            self.importArchive = nil;
            stagedWorld = root.length
                ? [staging stringByAppendingPathComponent:root]
                : [staging stringByAppendingPathComponent:destinationName];
        } else if (ok) {
            stagedWorld = [staging stringByAppendingPathComponent:destinationName];
            ok = [self copyWorldFrom:plan[@"innerPath"] to:stagedWorld
                progress:progress error:&error];
        }

        if (ok && ![fm fileExistsAtPath:
                [stagedWorld stringByAppendingPathComponent:@"level.dat"]]) {
            ok = NO;
            error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadCorruptFileError
                userInfo:@{NSLocalizedDescriptionKey:
                    localize(@"worlds.import.no_level_dat", nil)}];
        }

        NSString *destination = [savesDir stringByAppendingPathComponent:destinationName];
        NSString *backup = nil;
        if (ok && replace && [fm fileExistsAtPath:destination]) {
            // Keep the old world until the new one is in place.
            backup = [savesDir stringByAppendingPathComponent:
                [NSString stringWithFormat:@".ame-replaced-%@", NSUUID.UUID.UUIDString]];
            ok = [fm moveItemAtPath:destination toPath:backup error:&error];
        }
        if (ok) {
            ok = [fm moveItemAtPath:stagedWorld toPath:destination error:&error];
            if (!ok && backup) {
                [fm moveItemAtPath:backup toPath:destination error:nil];
                backup = nil;
            }
        }
        if (backup) [fm removeItemAtPath:backup error:nil];
        [fm removeItemAtPath:staging error:nil];

        AMEDismissProgress(progress, ^{
            if (ok) {
                [self reloadWorlds];
                AMEShowAlert(self, localize(@"worlds.import.done", nil),
                    [NSString stringWithFormat:localize(@"worlds.import.done.detail", nil),
                        destinationName, self.profileName ?: @""]);
            } else {
                AMEShowAlert(self, localize(@"worlds.import.failed", nil),
                    error.localizedDescription ?: localize(@"worlds.unknown_error", nil));
            }
        });
    });
}

// Chunked copy so progress moves even inside one huge region file.
- (BOOL)copyWorldFrom:(NSString *)source to:(NSString *)destination
        progress:(AMEProgressViewController *)progress error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    unsigned long long totalBytes = AMEDirectorySize(source);
    unsigned long long copiedBytes = 0;
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:source];
    for (NSString *relative in enumerator) {
        NSString *from = [source stringByAppendingPathComponent:relative];
        NSString *to = [destination stringByAppendingPathComponent:relative];
        NSDictionary *attrs = [fm attributesOfItemAtPath:from error:nil];
        if ([attrs.fileType isEqualToString:NSFileTypeSymbolicLink]) {
            [enumerator skipDescendants];
            continue;
        }
        if ([attrs.fileType isEqualToString:NSFileTypeDirectory]) {
            if (![fm createDirectoryAtPath:to withIntermediateDirectories:YES
                    attributes:nil error:error]) return NO;
            continue;
        }
        if (![attrs.fileType isEqualToString:NSFileTypeRegular]) continue;
        [fm createDirectoryAtPath:to.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:nil error:nil];
        NSFileHandle *reader = [NSFileHandle fileHandleForReadingAtPath:from];
        [fm createFileAtPath:to contents:nil attributes:nil];
        NSFileHandle *writer = [NSFileHandle fileHandleForWritingAtPath:to];
        if (!reader || !writer) {
            if (error) {
                *error = [NSError errorWithDomain:NSCocoaErrorDomain
                    code:NSFileWriteUnknownError
                    userInfo:@{NSLocalizedDescriptionKey: relative}];
            }
            [reader closeFile];
            [writer closeFile];
            return NO;
        }
        while (YES) {
            @autoreleasepool {
                NSData *chunk = [reader readDataOfLength:256 * 1024];
                if (chunk.length == 0) break;
                [writer writeData:chunk];
                copiedBytes += chunk.length;
            }
        }
        [reader closeFile];
        [writer closeFile];
        double fraction = totalBytes ? (double)copiedBytes / (double)totalBytes : 1.0;
        [progress updateWithFraction:fraction
            detail:[NSString stringWithFormat:@"%@ / %@",
                AMEFormattedBytes(copiedBytes), AMEFormattedBytes(totalBytes)]];
    }
    return YES;
}

@end

#pragma mark - Crash history screen

@interface AMECrashLogViewController : UIViewController
@property(nonatomic) NSDictionary *entry;
@end

@implementation AMECrashLogViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    self.title = [formatter stringFromDate:self.entry[@"date"]];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAction
        target:self action:@selector(actionShare:)];

    UITextView *textView = [UITextView new];
    textView.editable = NO;
    textView.font = [UIFont fontWithName:@"Menlo-Regular" size:12]
        ?: [UIFont systemFontOfSize:12];
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:textView];
    [NSLayoutConstraint activateConstraints:@[
        [textView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
        [textView.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor],
        [textView.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor],
    ]];

    NSString *path = self.entry[@"path"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // Stored logs are already bounded (head+tail), so a plain read
        // stays small.
        NSData *data = [NSData dataWithContentsOfFile:path];
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
            ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding]
            ?: localize(@"crash_history.unreadable", nil);
        dispatch_async(dispatch_get_main_queue(), ^{ textView.text = text; });
    });
}

- (void)actionShare:(UIBarButtonItem *)sender {
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:self.entry[@"path"]]]
        applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:share animated:YES completion:nil];
}

@end

@interface AMECrashHistoryViewController : UITableViewController
@property(nonatomic) NSArray<NSDictionary *> *entries;
@end

@implementation AMECrashHistoryViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = localize(@"crash_history.title", nil);
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
        target:self action:@selector(actionDone)];
    self.entries = [AMEWorldsHistory crashHistoryEntries];
}

- (void)actionDone {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)self.entries.count, 1);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"crash"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
            reuseIdentifier:@"crash"];
        cell.detailTextLabel.numberOfLines = 2;
    }
    if (self.entries.count == 0) {
        cell.textLabel.text = localize(@"crash_history.empty", nil);
        cell.detailTextLabel.text = localize(@"crash_history.empty.detail", nil);
        cell.imageView.image = [UIImage systemImageNamed:@"checkmark.circle"];
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSDictionary *entry = self.entries[indexPath.row];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.imageView.image = [UIImage systemImageNamed:@"exclamationmark.triangle"];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    cell.textLabel.text = [formatter stringFromDate:entry[@"date"]];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if ([entry[@"profile"] isKindOfClass:NSString.class] &&
        [entry[@"profile"] length]) {
        [parts addObject:entry[@"profile"]];
    }
    if ([entry[@"version"] isKindOfClass:NSString.class] &&
        [entry[@"version"] length]) {
        [parts addObject:entry[@"version"]];
    }
    if ([entry[@"cause"] isKindOfClass:NSString.class] &&
        [entry[@"cause"] length]) {
        [parts addObject:entry[@"cause"]];
    }
    cell.detailTextLabel.text = [parts componentsJoinedByString:@" · "];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.entries.count == 0) return;
    AMECrashLogViewController *vc = [AMECrashLogViewController new];
    vc.entry = self.entries[indexPath.row];
    [self.navigationController pushViewController:vc animated:YES];
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView
        editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    return self.entries.count ? UITableViewCellEditingStyleDelete
                              : UITableViewCellEditingStyleNone;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
        forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete || self.entries.count == 0) return;
    NSDictionary *entry = self.entries[indexPath.row];
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"crash_history.delete", nil)
        message:localize(@"crash_history.delete.detail", nil)
        preferredStyle:UIAlertControllerStyleActionSheet];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"crash_history.delete", nil)
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            NSFileManager *fm = NSFileManager.defaultManager;
            [fm removeItemAtPath:entry[@"path"] error:nil];
            [fm removeItemAtPath:[((NSString *)entry[@"path"]).stringByDeletingPathExtension
                stringByAppendingPathExtension:@"json"] error:nil];
            self.entries = [AMEWorldsHistory crashHistoryEntries];
            [self.tableView reloadData];
        }]];
    alert.popoverPresentationController.sourceView = cell;
    alert.popoverPresentationController.sourceRect = cell.bounds;
    [self presentViewController:alert animated:YES completion:nil];
}

@end
