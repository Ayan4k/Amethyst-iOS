#import "LauncherNavigationController.h"
#import "LauncherPreferences.h"
#import "LauncherPrefGameDirViewController.h"
#import "NSFileManager+NRFileManager.h"
#import "PLProfiles.h"
#import "ideas/AMIdeas.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

@interface LauncherPrefGameDirViewController ()<UITextFieldDelegate>
@property(nonatomic) NSMutableArray *array;
@end

@implementation LauncherPrefGameDirViewController

- (void)viewDidLoad
{
    [super viewDidLoad];
    [self setTitle:localize(@"preference.title.game_directory", nil)];

    self.array = [[NSMutableArray alloc] init];
    [self.array addObject:@"default"];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.tableView.sectionFooterHeight = 50;

    NSString *path = [NSString stringWithFormat:@"%s/instances", getenv("AME_HOME")];

    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *files = [fm contentsOfDirectoryAtPath:path error:nil];
    BOOL isDir;
    for (NSString *file in files) {
        [fm fileExistsAtPath:path isDirectory:(&isDir)];
        if (isDir && ![file isEqualToString:@"default"]) {
            [self.array addObject:file];
        }
    }
    [self sortInstances];
}

// Ideas/100 #30: pinned instances first, then by name, with "default" always
// on top. The pin lives in the instance sidecar so it travels with a copy.
- (void)sortInstances {
    NSMutableArray<NSString *> *rest = [self.array mutableCopy];
    [rest removeObject:@"default"];
    [rest sortUsingComparator:^NSComparisonResult(NSString *left, NSString *right) {
        BOOL pinLeft = [AMIdeasInstanceMeta(AMIdeasInstanceDir(left))[@"pinned"] boolValue];
        BOOL pinRight = [AMIdeasInstanceMeta(AMIdeasInstanceDir(right))[@"pinned"] boolValue];
        if (pinLeft != pinRight) return pinLeft ? NSOrderedAscending : NSOrderedDescending;
        return [left localizedCaseInsensitiveCompare:right];
    }];
    [self.array setArray:@[@"default"]];
    [self.array addObjectsFromArray:rest];
}

- (void)changeSelectionTo:(NSString *)name {    if (getenv("DEMO_LOCK")) return;

    setPrefObject(@"general.game_directory", name);
    NSString *multidirPath = [NSString stringWithFormat:@"%s/instances/%@", getenv("AME_HOME"), name];
    NSString *lasmPath = @(getenv("GAME_DIR"));
    [NSFileManager.defaultManager removeItemAtPath:lasmPath error:nil];
    [NSFileManager.defaultManager createSymbolicLinkAtPath:lasmPath withDestinationPath:multidirPath error:nil];
    [NSFileManager.defaultManager changeCurrentDirectoryPath:lasmPath];
    toggleIsolatedPref(NO);
    [self.navigationController performSelector:@selector(reloadProfileList)];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return self.array.count;
}

- (UITableViewCell *)tableView:(nonnull UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITextField *view;
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
        view = [[UITextField alloc] initWithFrame:CGRectMake(20, 10, (cell.bounds.size.width-40)/2, cell.bounds.size.height-20)];
        [view addTarget:view action:@selector(resignFirstResponder) forControlEvents:UIControlEventEditingDidEndOnExit];
        view.autocorrectionType = UITextAutocorrectionTypeNo;
        view.autocapitalizationType = UITextAutocapitalizationTypeNone;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        view.delegate = self;
        view.returnKeyType = UIReturnKeyDone;
        view.userInteractionEnabled = indexPath.row != 0;
        [cell.contentView addSubview:view];
        cell.detailTextLabel.text = @"...";
    }
    view = cell.contentView.subviews.firstObject;
    view.placeholder = self.array[indexPath.row];
    view.text = self.array[indexPath.row];
    cell.textLabel.hidden = YES;
    cell.textLabel.text = view.text;

    // Calculate the instance size
    NSString *note = [AMIdeasInstanceMeta(AMIdeasInstanceDir(self.array[indexPath.row]))[@"note"] isKindOfClass:NSString.class]
        ? AMIdeasInstanceMeta(AMIdeasInstanceDir(self.array[indexPath.row]))[@"note"] : @"";
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        unsigned long long folderSize = 0;
        NSString *directory = [NSString stringWithFormat:@"%s/instances/%@", getenv("AME_HOME"), self.array[indexPath.row]];
        [NSFileManager.defaultManager nr_getAllocatedSize:&folderSize ofDirectoryAtURL:[NSURL fileURLWithPath:directory] error:nil];
        NSString *sizeText = [NSByteCountFormatter stringFromByteCount:folderSize countStyle:NSByteCountFormatterCountStyleMemory];
        dispatch_async(dispatch_get_main_queue(), ^{
            cell.detailTextLabel.text = note.length
                ? [NSString stringWithFormat:@"%@ · %@", sizeText, note]
                : sizeText;
        });
    });

    if ([getPrefObject(@"general.game_directory") isEqualToString:self.array[indexPath.row]]) {
        cell.accessoryType = UITableViewCellAccessoryCheckmark;
    } else {
        cell.accessoryType = UITableViewCellAccessoryNone;
    }
    
    return cell;
}

- (UIView *)tableView:(UITableView *)tableView 
viewForFooterInSection:(NSInteger)section
{
    UITextField *view = [[UITextField alloc] init];
    [view addTarget:view action:@selector(resignFirstResponder) forControlEvents:UIControlEventEditingDidEndOnExit];
    view.autocorrectionType = UITextAutocorrectionTypeNo;
    view.autocapitalizationType = UITextAutocapitalizationTypeNone;
    view.delegate = self;
    view.placeholder = localize(@"preference.multidir.add_directory", nil);
    view.returnKeyType = UIReturnKeyDone;
    return view;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [self changeSelectionTo:self.array[indexPath.row]];
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    for (int i = 0; i < self.array.count; i++) {
        UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:i inSection:0]];
        if (i == indexPath.row) {
            cell.accessoryType = UITableViewCellAccessoryCheckmark;
        } else {
            cell.accessoryType = UITableViewCellAccessoryNone;
        }
    }
}

- (id)createOpenScheme:(NSString *)scheme at:(NSString *)directory {
    return ^(UIAction *action) {
        [UIApplication.sharedApplication
            openURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@://%@", scheme, directory]]
            options:@{} completionHandler:nil];
    };
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point 
{
    NSArray *menuItems;
    NSMutableArray *openItems = [[NSMutableArray alloc] init];

    NSString *directory = [NSString stringWithFormat:@"%s/instances/%@", getenv("AME_HOME"), self.array[indexPath.row]];
    NSDictionary *apps = @{
        @"shareddocuments": @"Files",
        @"filza": @"Filza",
        @"santander": @"Santander",
    };
    for (NSString *key in apps.allKeys) {
        NSString *url = [NSString stringWithFormat:@"%@://", key];
        if ([UIApplication.sharedApplication canOpenURL:[NSURL URLWithString:url]]) {
            [openItems addObject:[UIAction
                actionWithTitle:apps[key]
                image:nil
                identifier:nil
                handler:[self createOpenScheme:key at:directory]]];
        }
    }
    UIMenu *open = [UIMenu
        menuWithTitle:@""
        image:nil
        identifier:nil
        options:UIMenuOptionsDisplayInline
        children:openItems];

    if (indexPath.row == 0) {
        // You can't delete or rename the default instance, though there will be a reset action (TODO)
        menuItems = @[open];
    } else {
        UIAction *pin = [UIAction
            actionWithTitle:localize(@"ideas.instance.pin", nil)
            image:[UIImage systemImageNamed:@"pin"]
            identifier:nil
            handler:^(UIAction *action) {
                NSString *dir = AMIdeasInstanceDir(self.array[indexPath.row]);
                BOOL pinned = [AMIdeasInstanceMeta(dir)[@"pinned"] boolValue];
                AMIdeasSetInstanceMeta(dir, @"pinned", pinned ? nil : @YES);
                [self sortInstances];
                [self.tableView reloadData];
            }
        ];

        UIAction *rename = [UIAction
            actionWithTitle:localize(@"Rename", nil)
            image:[UIImage systemImageNamed:@"pencil"]
            identifier:nil
            handler:^(UIAction *action) {
                UITableViewCell *view = [self.tableView cellForRowAtIndexPath:indexPath];
                [view.contentView.subviews.firstObject becomeFirstResponder];
            }
        ];

        UIAction *delete = [UIAction
            actionWithTitle:localize(@"Delete", nil)
            image:[UIImage systemImageNamed:@"trash"]
            identifier:nil
            handler:^(UIAction *action) {
                [self actionDeleteAtIndexPath:indexPath];
            }
        ];
        delete.attributes = UIMenuElementAttributesDestructive;

        UIMenu *copyMenu = [UIMenu
            menuWithTitle:@""
            image:nil
            identifier:nil
            options:UIMenuOptionsDisplayInline
            children:@[
                [UIAction actionWithTitle:localize(@"ideas.instance.copy", nil)
                    image:[UIImage systemImageNamed:@"doc.on.doc"]
                    identifier:nil
                    handler:^(UIAction *action) {
                    [self copyInstanceAtIndex:indexPath.row];
                }],
                [UIAction actionWithTitle:localize(@"ideas.instance.note", nil)
                    image:[UIImage systemImageNamed:@"note.text"]
                    identifier:nil
                    handler:^(UIAction *action) {
                    [self editNoteForInstanceAtIndex:indexPath.row];
                }],
            ]];
        menuItems = @[open, copyMenu, rename, pin, delete];
    }

    return [UIContextMenuConfiguration
        configurationWithIdentifier:nil
        previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggestedActions) {
            return [UIMenu menuWithTitle:self.array[indexPath.row] children:menuItems];
        }
    ];
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (editingStyle == UITableViewCellEditingStyleDelete) {
        [self actionDeleteAtIndexPath:indexPath];
    }
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (indexPath.row == 0) {
        // TODO: Reset action?
        return UITableViewCellEditingStyleNone;
    } else {
        return UITableViewCellEditingStyleDelete;
    }
}

- (void)actionDeleteAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *view = [self.tableView cellForRowAtIndexPath:indexPath];
    NSString *name = self.array[indexPath.row];
    NSString *directory = AMIdeasInstanceDir(name);
    NSString *title = localize(@"preference.title.confirm", nil);
    NSString *message = [NSString stringWithFormat:localize(@"preference.title.confirm.delete_game_directory", nil), name];
    UIAlertController *confirmAlert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleActionSheet];
    confirmAlert.popoverPresentationController.sourceView = view;
    confirmAlert.popoverPresentationController.sourceRect = view.bounds;

    // Ideas/100 #28: the whole instance, or everything except the worlds, or
    // everything except the mods. Deleting 40 GB of mods to keep a world is
    // the case this exists for.
    void (^performDelete)(BOOL keepWorlds, BOOL keepMods) = ^(BOOL keepWorlds, BOOL keepMods) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSMutableArray<NSString *> *rescued = [NSMutableArray new];
        NSString *rescueRoot = [AMIdeasHome() stringByAppendingPathComponent:@"kept_from_instances"];
        if (keepWorlds || keepMods) {
            NSString *stamp = [NSString stringWithFormat:@"%@-%@", name,
                [[NSDateFormatter new] stringFromDate:NSDate.date]];
            NSString *dest = [rescueRoot stringByAppendingPathComponent:stamp];
            AMIdeasEnsureDirectory(dest);
            for (NSString *sub in @[keepWorlds ? @"saves" : @"", keepMods ? @"mods" : @""]) {
                if (sub.length == 0) continue;
                NSString *from = [directory stringByAppendingPathComponent:sub];
                if (![fm fileExistsAtPath:from]) continue;
                NSString *to = [dest stringByAppendingPathComponent:sub];
                if ([fm moveItemAtPath:from toPath:to error:nil]) [rescued addObject:sub];
            }
        }
        NSError *error = nil;
        NSString *trashRoot = [AMIdeasInstancesRoot() stringByAppendingPathComponent:@".trash"];
        AMIdeasEnsureDirectory(trashRoot);
        NSString *trashed = nil;
        BOOL moved = NO;
        if (!keepWorlds && !keepMods) {
            // Ideas/100 #38: a full delete goes to a trash folder first, so the
            // toast can put it back instead of a warning that only says "are you sure".
            NSDateFormatter *formatter = [NSDateFormatter new];
            formatter.dateFormat = @"yyyyMMdd-HHmmss";
            trashed = [trashRoot stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@-%@", name, [formatter stringFromDate:NSDate.date]]];
            moved = [fm moveItemAtPath:directory toPath:trashed error:&error];
        } else {
            moved = [fm removeItemAtPath:directory error:&error];
        }
        if (!moved) {
            showDialog(localize(@"Error", nil), error.localizedDescription);
            return;
        }
        if ([getPrefObject(@"general.game_directory") isEqualToString:name]) {
            [self changeSelectionTo:self.array[0]];
        }
        [self.array removeObjectAtIndex:indexPath.row];
        [self.tableView reloadData];
        NSString *toast = rescued.count
            ? [NSString stringWithFormat:localize(@"ideas.instance.deleted_kept", nil), [rescued componentsJoinedByString:@", "]]
            : [NSString stringWithFormat:localize(@"ideas.instance.deleted", nil), name];
        NSString *undoPath = trashed;
        void (^undoBlock)(void) = nil;
        if (undoPath.length) {
            undoBlock = ^{
                [NSFileManager.defaultManager moveItemAtPath:undoPath toPath:directory error:nil];
                [self.array addObject:name];
                [self sortInstances];
                [self.tableView reloadData];
            };
        }
        AMIdeasShowToast(toast, undoPath.length ? localize(@"Undo", nil) : nil, undoBlock);
    };

    [confirmAlert addAction:[UIAlertAction actionWithTitle:localize(@"ideas.instance.delete.all", nil)
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) { performDelete(NO, NO); }]];
    [confirmAlert addAction:[UIAlertAction actionWithTitle:localize(@"ideas.instance.delete.keep_worlds", nil)
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) { performDelete(YES, NO); }]];
    [confirmAlert addAction:[UIAlertAction actionWithTitle:localize(@"ideas.instance.delete.keep_mods", nil)
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) { performDelete(NO, YES); }]];
    [confirmAlert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:confirmAlert animated:YES completion:nil];
}

- (void) dismissModalViewController {
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - Instance tools

// Ideas/100 #21: a copy of the instance without the shared libraries and
// assets, which are hundreds of megabytes and are re-downloaded on demand.
- (void)copyInstanceAtIndex:(NSInteger)row {
    if (row <= 0 || row >= (NSInteger)self.array.count) return;
    NSString *source = [NSString stringWithFormat:@"%s/instances/%@", getenv("AME_HOME"), self.array[row]];
    NSString *name = [NSString stringWithFormat:@"%@ copy", self.array[row]];
    NSString *dest = [NSString stringWithFormat:@"%s/instances/%@", getenv("AME_HOME"), name];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *error = nil;
    if (![fm copyItemAtPath:source toPath:dest error:&error]) {
        showDialog(localize(@"Error", nil), error.localizedDescription);
        return;
    }
    for (NSString *skip in @[@"libraries", @"assets"]) {
        [fm removeItemAtPath:[dest stringByAppendingPathComponent:skip] error:nil];
    }
    [self.array addObject:name];
    [self.tableView reloadData];
    AMIdeasShowToast([NSString stringWithFormat:localize(@"ideas.instance.copied", nil), name], nil, nil);
}

- (void)editNoteForInstanceAtIndex:(NSInteger)row {
    if (row >= (NSInteger)self.array.count) return;
    NSString *dir = AMIdeasInstanceDir(self.array[row]);
    NSString *current = AMIdeasInstanceMeta(dir)[@"note"];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"ideas.instance.note", nil)
                                                                  message:localize(@"ideas.instance.note.detail", nil)
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = [current isKindOfClass:NSString.class] ? current : @"";
        field.placeholder = localize(@"ideas.instance.note.placeholder", nil);
    }];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Save", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *text = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        AMIdeasSetInstanceMeta(dir, @"note", text.length ? text : nil);
        [self.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark UITextField

- (void)textFieldDidEndEditing:(UITextField *)sender {
    BOOL isFooterView = sender.superview == self.tableView;
    if (!sender.hasText || [sender.text isEqualToString:sender.placeholder]) {
        if (isFooterView) {
            return;
        }
        sender.text = sender.placeholder;
        return;
    }

    NSError *error;

    NSString *dest = [NSString stringWithFormat:@"%s/instances/%@", getenv("AME_HOME"), sender.text];
    if (isFooterView) {
        [NSFileManager.defaultManager createDirectoryAtPath:dest withIntermediateDirectories:NO attributes:nil error:&error];
    } else {
        NSString *source = [NSString stringWithFormat:@"%s/instances/%@", getenv("AME_HOME"), sender.placeholder];
        [NSFileManager.defaultManager moveItemAtPath:source toPath:dest error:&error];
    }

    if (error == nil) {
        [self changeSelectionTo:sender.text];
        if (isFooterView) {
            NSIndexPath *indexPath = [NSIndexPath indexPathForRow:self.array.count inSection:0];
            [self.array addObject:sender.text];
            [self.tableView beginUpdates];
            [self.tableView insertRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
            [self.tableView endUpdates];
            [self tableView:self.tableView didSelectRowAtIndexPath:indexPath];
            // Clear text
            sender.text = @"";
        } else {
            int index = [self.array indexOfObject:sender.placeholder];
            self.array[index] = sender.placeholder = sender.text;
            NSIndexPath *indexPath = [NSIndexPath indexPathForRow:index inSection:0];
            [self tableView:self.tableView didSelectRowAtIndexPath:indexPath];
        }
    } else {
        // Restore to the previous name if we encounter an error
        if (!isFooterView) {
            sender.text = sender.placeholder;
        }
        showDialog(localize(@"Error", nil), error.localizedDescription);
    }
}

- (BOOL)textField:(UITextField *)textField shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)string {
    [textField invalidateIntrinsicContentSize];
    CGRect frame = textField.frame;
    frame.size.width = MAX(50, textField.intrinsicContentSize.width + 10);
    textField.frame = frame;
    return YES;
}

@end
