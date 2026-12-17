#import "AMWorldsViewController.h"

#import "AMIdeas.h"
#import "AMWorlds.h"
#import "utils.h"

@interface AMWorldsViewController ()
@property(nonatomic) NSArray<NSDictionary<NSString *, id> *> *worlds;
@property(nonatomic) NSArray<NSDictionary<NSString *, id> *> *backups;
@end

@implementation AMWorldsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = localize(@"ideas.worlds.title", nil);
    return self;
}

- (NSString *)imageName {
    return @"globe";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(reload)];
    [self reload];
}

- (void)reload {
    NSString *dir = AMIdeasCurrentInstanceDir();
    self.worlds = [AMWorlds worldsForInstance:dir];
    self.backups = [AMWorlds backupsForInstance:dir];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    if (section == 1) return self.worlds.count ?: 1;
    return self.backups.count ?: 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 1) return localize(@"ideas.worlds.section.worlds", nil);
    if (section == 2) return localize(@"ideas.worlds.section.backups", nil);
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.detailTextLabel.numberOfLines = 0;

    if (indexPath.section == 0) {
        cell.textLabel.text = localize(@"ideas.worlds.auto_backup", nil);
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *toggle = [UISwitch new];
        toggle.on = [AMWorlds autoBackupEnabled];
        [toggle addTarget:self action:@selector(toggleAutoBackup:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        return cell;
    }

    if (indexPath.section == 1) {
        if (self.worlds.count == 0) {
            cell.textLabel.text = localize(@"ideas.worlds.empty", nil);
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        NSDictionary *world = self.worlds[indexPath.row];
        cell.textLabel.text = world[@"name"];
        cell.detailTextLabel.text = [NSString stringWithFormat:localize(@"ideas.worlds.detail", nil),
            AMIdeasHumanBytes([world[@"size"] unsignedLongLongValue]),
            [NSDateFormatter localizedStringFromDate:world[@"modified"]
                                           dateStyle:NSDateFormatterMediumStyle
                                           timeStyle:NSDateFormatterShortStyle]];
        cell.accessoryType = UITableViewCellAccessoryDetailButton;
        return cell;
    }

    if (self.backups.count == 0) {
        cell.textLabel.text = localize(@"ideas.worlds.no_backups", nil);
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSDictionary *backup = self.backups[indexPath.row];
    cell.textLabel.text = backup[@"name"];
    cell.detailTextLabel.text = AMIdeasHumanBytes([backup[@"size"] unsignedLongLongValue]);
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1 && self.worlds.count) {
        [self showWorldActions:self.worlds[indexPath.row]];
    } else if (indexPath.section == 2 && self.backups.count) {
        [self showBackupActions:self.backups[indexPath.row]];
    }
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != 1 || self.worlds.count == 0) return nil;
    NSDictionary *world = self.worlds[indexPath.row];
    UIContextualAction *backup = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                        title:localize(@"ideas.worlds.backup_now", nil)
                                                                      handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
        NSError *error = nil;
        NSString *path = [AMWorlds backupWorldAtPath:world[@"path"] error:&error];
        done(path != nil);
        if (!path) {
            AMIdeasShowToast(error.localizedDescription ?: localize(@"Error", nil), nil, nil);
            return;
        }
        [AMWorlds pruneBackupsForInstance:AMIdeasCurrentInstanceDir() keep:5];
        [self reload];
        AMIdeasShowToast(localize(@"ideas.worlds.backed_up", nil), nil, nil);
    }];
    backup.backgroundColor = UIColor.systemBlueColor;
    return [UISwipeActionsConfiguration configurationWithActions:@[backup]];
}

#pragma mark - Actions

- (void)toggleAutoBackup:(UISwitch *)sender {
    [AMWorlds setAutoBackupEnabled:sender.isOn];
}

- (void)showWorldActions:(NSDictionary *)world {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:world[@"name"]
                                                                  message:nil
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"ideas.worlds.backup_now", nil)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSError *error = nil;
        if (![AMWorlds backupWorldAtPath:world[@"path"] error:&error]) {
            AMIdeasShowToast(error.localizedDescription ?: localize(@"Error", nil), nil, nil);
            return;
        }
        [AMWorlds pruneBackupsForInstance:AMIdeasCurrentInstanceDir() keep:5];
        [self reload];
        AMIdeasShowToast(localize(@"ideas.worlds.backed_up", nil), nil, nil);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"ideas.worlds.reveal", nil)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        UIActivityViewController *share = [[UIActivityViewController alloc]
            initWithActivityItems:@[[NSURL fileURLWithPath:world[@"path"] isDirectory:YES]]
            applicationActivities:nil];
        share.popoverPresentationController.sourceView = self.view;
        share.popoverPresentationController.sourceRect = self.view.bounds;
        [self presentViewController:share animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = self.view.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showBackupActions:(NSDictionary *)backup {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:backup[@"name"]
                                                                  message:localize(@"ideas.worlds.restore.detail", nil)
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"ideas.worlds.restore", nil)
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        NSError *error = nil;
        BOOL ok = [AMWorlds restoreBackupAtPath:backup[@"path"] error:&error];
        if (!ok) {
            AMIdeasShowToast(error.localizedDescription ?: localize(@"Error", nil), nil, nil);
            return;
        }
        [self reload];
        AMIdeasShowToast(localize(@"ideas.worlds.restored", nil), nil, nil);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Delete", nil)
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        NSString *path = backup[@"path"];
        if (![AMWorlds deleteBackupAtPath:path error:nil]) return;
        [self reload];
        AMIdeasShowToast(localize(@"ideas.worlds.backup_deleted", nil), nil, nil);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = self.view.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

@end
