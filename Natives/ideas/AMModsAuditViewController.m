#import "AMModsAuditViewController.h"

#import "AMDiagnostics.h"
#import "AMIdeas.h"
#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "utils.h"

@interface AMModsAuditViewController ()
@property(nonatomic) NSArray<NSString *> *modSetNames;
@property(nonatomic) NSString *instanceDir;
@end

@implementation AMModsAuditViewController

@synthesize instanceDir = _instanceDir;

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = localize(@"ideas.mods.title", nil);
    return self;
}

- (NSString *)imageName {
    return @"checklist";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                             target:self
                             action:@selector(reloadAudit)];
    [self reloadAudit];
}

- (NSString *)instanceDir {
    return _instanceDir ?: (_instanceDir = AMIdeasCurrentInstanceDir());
}

- (void)reloadAudit {
    NSString *renderer = [PLProfiles resolveKeyForCurrentProfile:@"renderer"];
    self.result = [AMModsAudit auditInstance:self.instanceDir mcVersion:nil renderer:renderer];
    self.modSetNames = [AMModsAudit modSetNamesForInstance:self.instanceDir];
    [self.tableView reloadData];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 5;
    if (section == 1) return self.result.issues.count;
    return self.result.mods.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 1) {
        return self.result.issues.count ? localize(@"ideas.mods.section.issues", nil) : localize(@"ideas.mods.section.clean", nil);
    }
    if (section == 2) return localize(@"ideas.mods.section.mods", nil);
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 1 && self.result.issues.count == 0) {
        return localize(@"ideas.mods.clean.detail", nil);
    }
    return nil;
}

- (UITableViewCell *)summaryCell {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = self.instanceDir.lastPathComponent ?: @"-";
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    cell.detailTextLabel.numberOfLines = 0;
    NSUInteger enabled = 0;
    for (AMModInfo *mod in self.result.mods) if (mod.enabled) enabled++;
    cell.detailTextLabel.text = [NSString stringWithFormat:localize(@"ideas.mods.summary", nil),
        self.result.mcVersion.length ? self.result.mcVersion : @"?",
        self.result.loaderVersion.length ? self.result.loaderVersion : @"?",
        (unsigned long)enabled, (unsigned long)self.result.mods.count,
        self.result.renderer.length ? self.result.renderer : @"?"];
    return cell;
}

- (UITableViewCell *)switchCellWithTitle:(NSString *)title on:(BOOL)on {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UISwitch *toggle = [UISwitch new];
    toggle.on = on;
    [toggle addTarget:self action:@selector(handleSwitch:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    return cell;
}

- (UITableViewCell *)buttonCellWithTitle:(NSString *)title destructive:(BOOL)destructive {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.textLabel.textColor = destructive ? UIColor.systemRedColor : self.view.tintColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        switch (indexPath.row) {
            case 0:
                return [self summaryCell];
            case 1:
                return [self switchCellWithTitle:localize(@"ideas.mods.safe_mode", nil)
                                              on:[AMModsAudit safeModeActiveForInstance:self.instanceDir]];
            case 2:
                return [self buttonCellWithTitle:localize(@"ideas.mods.save_set", nil) destructive:NO];
            case 3:
                return [self buttonCellWithTitle:self.modSetNames.count
                    ? [NSString stringWithFormat:localize(@"ideas.mods.apply_set", nil), self.modSetNames.count]
                    : localize(@"ideas.mods.apply_set.empty", nil) destructive:NO];
            default:
                return [self buttonCellWithTitle:localize(@"ideas.mods.preset_1122", nil) destructive:NO];
        }
    }

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.detailTextLabel.numberOfLines = 0;
    cell.textLabel.numberOfLines = 0;

    if (indexPath.section == 1) {
        AMModIssue *issue = self.result.issues[indexPath.row];
        cell.textLabel.text = issue.title;
        cell.detailTextLabel.text = issue.detail;
        cell.accessoryType = issue.fixTitle.length ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
        UIColor *color = UIColor.secondaryLabelColor;
        if (issue.severity == AMModIssueSeverityBlocking) color = UIColor.systemRedColor;
        else if (issue.severity == AMModIssueSeverityWarning) color = UIColor.systemOrangeColor;
        cell.textLabel.textColor = color;
        return cell;
    }

    AMModInfo *mod = self.result.mods[indexPath.row];
    cell.textLabel.text = mod.displayName;
    cell.textLabel.textColor = mod.enabled ? UIColor.labelColor : UIColor.secondaryLabelColor;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ %@ · %@ · %@",
        mod.loaderName, mod.version.length ? mod.version : @"?", mod.fileName,
        AMIdeasHumanBytes(mod.size)];
    cell.accessoryType = UITableViewCellAccessoryDetailButton;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        if (indexPath.row == 2) [self saveModSet];
        else if (indexPath.row == 3) [self chooseModSet];
        else if (indexPath.row == 4) [self apply1122Preset];
        return;
    }
    if (indexPath.section == 1) {
        AMModIssue *issue = self.result.issues[indexPath.row];
        if (issue.fixTitle.length) [self fixIssue:issue];
        else if (issue.modrinthQuery.length) [self openModrinthForQuery:issue.modrinthQuery];
        return;
    }
    [self showModDetail:self.result.mods[indexPath.row]];
}

- (void)tableView:(UITableView *)tableView accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 2) [self showModDetail:self.result.mods[indexPath.row]];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != 2) return nil;
    AMModInfo *mod = self.result.mods[indexPath.row];
    NSString *title = mod.enabled ? localize(@"ideas.mods.disable", nil) : localize(@"ideas.mods.enable", nil);
    UIContextualAction *action = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                         title:title
                                                                       handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        NSError *error = nil;
        BOOL ok = [AMModsAudit setMod:mod enabled:!mod.enabled error:&error];
        completionHandler(ok);
        if (!ok) {
            AMIdeasShowToast(error.localizedDescription ?: localize(@"Error", nil), nil, nil);
        }
        [self reloadAudit];
    }];
    action.backgroundColor = mod.enabled ? UIColor.systemOrangeColor : UIColor.systemGreenColor;
    return [UISwipeActionsConfiguration configurationWithActions:@[action]];
}

#pragma mark - Actions

- (void)handleSwitch:(UISwitch *)sender {
    BOOL on = sender.isOn;
    NSError *error = nil;
    BOOL ok = on ? [AMModsAudit enterSafeModeForInstance:self.instanceDir error:&error]
                 : [AMModsAudit leaveSafeModeForInstance:self.instanceDir error:&error];
    if (!ok) {
        sender.on = !on;
        AMIdeasShowToast(error.localizedDescription ?: localize(@"ideas.mods.safe_mode.failed", nil), nil, nil);
    } else {
        AMIdeasShowToast(on ? localize(@"ideas.mods.safe_mode.on", nil) : localize(@"ideas.mods.safe_mode.off", nil), nil, nil);
    }
    [self reloadAudit];
}

- (void)saveModSet {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"ideas.mods.save_set", nil)
                                                                  message:localize(@"ideas.mods.save_set.detail", nil)
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = localize(@"ideas.mods.save_set.placeholder", nil);
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Save", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *name = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (name.length == 0) return;
        [AMModsAudit saveModSet:name forInstance:self.instanceDir error:nil];
        [self reloadAudit];
        AMIdeasShowToast([NSString stringWithFormat:localize(@"ideas.mods.save_set.done", nil), name], nil, nil);
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)chooseModSet {
    if (self.modSetNames.count == 0) {
        AMIdeasShowToast(localize(@"ideas.mods.apply_set.empty", nil), nil, nil);
        return;
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:localize(@"ideas.mods.apply_set", nil)
                                                                  message:nil
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *name in self.modSetNames) {
        [sheet addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            NSArray<NSString *> *enabled = [AMModsAudit enabledFilesInModSet:name forInstance:self.instanceDir];
            UIAlertController *confirm = [UIAlertController alertControllerWithTitle:name
                message:[NSString stringWithFormat:localize(@"ideas.mods.apply_set.preview", nil),
                         (unsigned long)enabled.count, [enabled componentsJoinedByString:@"\n"]]
                preferredStyle:UIAlertControllerStyleAlert];
            [confirm addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
            [confirm addAction:[UIAlertAction actionWithTitle:localize(@"ideas.mods.apply_set.confirm", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                [AMModsAudit applyModSet:name forInstance:self.instanceDir error:nil];
                [self reloadAudit];
            }]];
            [self presentViewController:confirm animated:YES completion:nil];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = self.view.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)fixIssue:(AMModIssue *)issue {
    // Keep the first jar of the group and disable the rest: that is the right
    // call for a duplicate id, a conflict and a mod that cannot run here.
    NSMutableArray<NSString *> *targets = [NSMutableArray new];
    for (NSUInteger i = 1; i < issue.paths.count; i++) {
        [targets addObject:issue.paths[i]];
    }
    if (targets.count == 0) return;
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:issue.title
        message:[NSString stringWithFormat:localize(@"ideas.mods.disable_confirm", nil),
                 [[targets valueForKey:@"lastPathComponent"] componentsJoinedByString:@"\n"]]
        preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:issue.fixTitle ?: localize(@"ideas.mods.disable", nil)
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        NSMutableArray<NSString *> *moved = [NSMutableArray new];
        for (NSString *path in targets) {
            NSString *newPath = AMIdeasSetModFileEnabled(path, NO, nil);
            if (newPath) [moved addObject:newPath];
        }
        [self reloadAudit];
        if (moved.count) {
            AMIdeasShowToast([NSString stringWithFormat:localize(@"ideas.mods.disabled_toast", nil), (unsigned long)moved.count],
                             localize(@"Undo", nil), ^{
                for (NSString *path in moved) AMIdeasSetModFileEnabled(path, YES, nil);
                [self reloadAudit];
            });
        }
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)showModDetail:(AMModInfo *)mod {
    NSMutableString *message = [NSMutableString string];
    [message appendFormat:@"%@: %@\n", localize(@"ideas.mods.detail.id", nil), mod.modId.length ? mod.modId : @"?"];
    [message appendFormat:@"%@: %@\n", localize(@"ideas.mods.detail.version", nil), mod.version.length ? mod.version : @"?"];
    [message appendFormat:@"%@: %@\n", localize(@"ideas.mods.detail.loader", nil), mod.loaderName];
    [message appendFormat:@"%@: %@\n", localize(@"ideas.mods.detail.size", nil), AMIdeasHumanBytes(mod.size)];
    [message appendFormat:@"%@: %@\n", localize(@"ideas.mods.detail.file", nil), mod.fileName];
    if (mod.depends.count) {
        [message appendFormat:@"\n%@:\n", localize(@"ideas.mods.detail.depends", nil)];
        for (NSString *key in mod.depends.allKeys) {
            [message appendFormat:@"• %@ %@\n", key, mod.depends[key]];
        }
    }
    if (mod.problem.length) {
        [message appendFormat:@"\n%@", mod.problem];
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:mod.displayName
                                                                  message:message
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:mod.enabled ? localize(@"ideas.mods.disable", nil) : localize(@"ideas.mods.enable", nil)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [AMModsAudit setMod:mod enabled:!mod.enabled error:nil];
        [self reloadAudit];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)openModrinthForQuery:(NSString *)query {
    NSURLComponents *components = [NSURLComponents componentsWithString:@"https://modrinth.com/mods"];
    components.queryItems = @[[NSURLQueryItem queryItemWithName:@"q" value:query]];
    openLink(self, components.URL);
}

- (void)apply1122Preset {
    // 1.12.2 needs a Forge instance on gl4es, MixinBooter 12.0 and Essential's
    // DH coremod. Set what the launcher owns and say what is still missing.
    NSMutableDictionary *profile = PLProfiles.current.selectedProfile;
    NSMutableString *report = [NSMutableString string];
    if ([profile isKindOfClass:NSMutableDictionary.class]) {
        NSArray *keys = getRendererKeys(NO);
        NSArray *names = getRendererNames(NO);
        for (NSUInteger i = 0; i < keys.count && i < names.count; i++) {
            if ([((NSString *)names[i]).lowercaseString containsString:@"gl4es"]) {
                profile[@"renderer"] = keys[i];
                [report appendFormat:@"%@: %@\n", localize(@"ideas.mods.preset.renderer", nil), names[i]];
                break;
            }
        }
        [PLProfiles.current save];
    }
    BOOL hasMixinBooter = NO, hasEssential = NO;
    for (AMModInfo *mod in self.result.mods) {
        if (!mod.enabled) continue;
        if ([mod.modId isEqualToString:@"mixinbooter"] || [mod.fileName.lowercaseString containsString:@"mixinbooter"]) hasMixinBooter = YES;
        if ([mod.modId containsString:@"essential"] || [mod.fileName.lowercaseString containsString:@"essential"]) hasEssential = YES;
    }
    if (!hasMixinBooter) [report appendFormat:@"• %@\n", localize(@"ideas.mods.preset.need_mixinbooter", nil)];
    if (!hasEssential) [report appendFormat:@"• %@\n", localize(@"ideas.mods.preset.need_essential", nil)];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"ideas.mods.preset_1122", nil)
                                                                  message:report
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"ideas.mods.preset.open_modrinth", nil)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        openLink(self, [NSURL URLWithString:@"https://modrinth.com/mod/mixinbooter"]);
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
