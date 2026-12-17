#import "AMDiagnosticsViewController.h"

#import "AMDiagnostics.h"
#import "AMIdeas.h"
#import "AMLogViewController.h"
#import "LauncherPreferences.h"
#import "utils.h"

@interface AMDiagnosticsViewController ()
@property(nonatomic) NSArray<AMSessionRecord *> *sessions;
@property(nonatomic) NSArray<NSDictionary<NSString *, NSString *> *> *findings;
@property(nonatomic) NSArray<NSDictionary<NSString *, NSString *> *> *verdicts;
@property(nonatomic) NSArray<NSDictionary<NSString *, NSString *> *> *changes;
@property(nonatomic) NSArray<NSDictionary<NSString *, id> *> *checks;
@property(nonatomic) NSArray<NSDictionary<NSString *, id> *> *jitAttempts;
@end

@implementation AMDiagnosticsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = localize(@"ideas.diag.title", nil);
    return self;
}

- (NSString *)imageName {
    return @"stethoscope";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
    [self reload];
}

- (void)reload {
    NSString *dir = AMIdeasCurrentInstanceDir();
    self.sessions = [AMDiagnostics recentSessionsForInstance:dir limit:8];
    self.findings = [AMDiagnostics findingsForLogAtPath:nil mods:nil];
    self.verdicts = [AMDiagnostics slowVerdictForInstance:dir];
    self.changes = [AMDiagnostics changesSinceLastGoodLaunch:dir];
    self.checks = [AMDiagnostics installationChecks];
    self.jitAttempts = [AMDiagnostics jitAttempts];
    [self.tableView reloadData];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 6;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 4;
        case 1: return self.findings.count;
        case 2: return self.changes.count ?: 1;
        case 3: return self.verdicts.count;
        case 4: return self.checks.count;
        default: return MIN(self.jitAttempts.count, 5) ?: 1;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return localize(@"ideas.diag.section.actions", nil);
        case 1: return localize(@"ideas.diag.section.log", nil);
        case 2: return localize(@"ideas.diag.section.changes", nil);
        case 3: return localize(@"ideas.diag.section.verdict", nil);
        case 4: return localize(@"ideas.diag.section.checks", nil);
        default: return localize(@"ideas.diag.section.jit", nil);
    }
}

- (UITableViewCell *)textCell:(NSString *)title detail:(NSString *)detail color:(UIColor *)color {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.textLabel.numberOfLines = 0;
    cell.textLabel.textColor = color ?: UIColor.labelColor;
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.numberOfLines = 0;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        if (indexPath.row == 0) {
            cell.textLabel.text = localize(@"ideas.diag.action.report", nil);
        } else if (indexPath.row == 1) {
            cell.textLabel.text = localize(@"ideas.diag.action.issue", nil);
        } else if (indexPath.row == 2) {
            cell.textLabel.text = localize(@"ideas.diag.action.log", nil);
        } else {
            cell.textLabel.text = localize(@"ideas.diag.action.recheck", nil);
        }
        return cell;
    }
    if (indexPath.section == 1) {
        NSDictionary *finding = self.findings[indexPath.row];
        return [self textCell:finding[@"title"] detail:finding[@"detail"] color:nil];
    }
    if (indexPath.section == 2) {
        if (self.changes.count == 0) {
            return [self textCell:localize(@"ideas.diag.change.none", nil) detail:@"" color:UIColor.secondaryLabelColor];
        }
        NSDictionary *change = self.changes[indexPath.row];
        return [self textCell:change[@"title"] detail:change[@"detail"] color:nil];
    }
    if (indexPath.section == 3) {
        NSDictionary *verdict = self.verdicts[indexPath.row];
        return [self textCell:verdict[@"title"] detail:verdict[@"detail"] color:nil];
    }
    if (indexPath.section == 4) {
        NSDictionary *check = self.checks[indexPath.row];
        BOOL ok = [check[@"ok"] boolValue];
        UITableViewCell *cell = [self textCell:check[@"title"] detail:check[@"detail"] color:nil];
        cell.imageView.image = [UIImage systemImageNamed:ok ? @"checkmark.circle.fill" : @"xmark.circle.fill"];
        cell.imageView.tintColor = ok ? UIColor.systemGreenColor : UIColor.systemRedColor;
        return cell;
    }
    if (self.jitAttempts.count == 0) {
        return [self textCell:localize(@"ideas.diag.jit.none", nil) detail:@"" color:UIColor.secondaryLabelColor];
    }
    NSDictionary *attempt = self.jitAttempts[indexPath.row];
    NSString *title = [NSString stringWithFormat:@"%@ · %@s", attempt[@"date"], attempt[@"seconds"]];
    BOOL ok = [attempt[@"ok"] boolValue];
    return [self textCell:title
                   detail:ok ? localize(@"ideas.diag.jit.ok", nil) : (attempt[@"note"] ?: localize(@"ideas.diag.jit.fail", nil))
                    color:ok ? UIColor.systemGreenColor : UIColor.systemRedColor];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 0) return;
    if (indexPath.row == 0) [self shareReport];
    else if (indexPath.row == 1) [self openGitHubIssue];
    else if (indexPath.row == 2) [self.navigationController pushViewController:[AMLogViewController new] animated:YES];
    else [self reload];
}

#pragma mark - Actions

- (void)shareReport {
    NSError *error = nil;
    NSURL *url = [AMDiagnostics writeReportForInstance:AMIdeasCurrentInstanceDir() error:&error];
    if (!url) {
        AMIdeasShowToast(error.localizedDescription ?: localize(@"Error", nil), nil, nil);
        return;
    }
    UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
    activity.popoverPresentationController.sourceView = self.view;
    activity.popoverPresentationController.sourceRect = self.view.bounds;
    [self presentViewController:activity animated:YES completion:nil];
}

- (void)openGitHubIssue {
    NSString *report = [AMDiagnostics reportTextForInstance:AMIdeasCurrentInstanceDir()];
    if (report.length > 1500) report = [report substringToIndex:1500];
    NSURLComponents *components = [NSURLComponents componentsWithString:@"https://github.com/Ayan4k/Amethyst-iOS/issues/new"];
    components.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"title" value:localize(@"ideas.diag.issue.title", nil)],
        [NSURLQueryItem queryItemWithName:@"body" value:report],
    ];
    openLink(self, components.URL);
}

@end
