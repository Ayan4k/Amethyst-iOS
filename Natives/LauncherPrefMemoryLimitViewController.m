#import "LauncherPrefMemoryLimitViewController.h"
#import "LauncherPreferences.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

// The Swift bridge lives in MemoryLimitBridge.framework (SideSign).
// Declared here instead of importing a generated Swift header so the
// launcher build does not depend on Swift module generation order.
@interface AMEMemoryLimitBridge : NSObject
+ (instancetype)shared;
- (void)signInWithAppleID:(NSString *)appleID
                 password:(NSString *)password
  verificationCodeHandler:(void (^)(void (^reply)(NSString * _Nullable code)))handler
               completion:(void (^)(NSArray<NSDictionary<NSString *, NSString *> *> * _Nullable teams,
                                    NSString * _Nullable error))completion;
- (void)fetchAppIDsWithTeamIdentifier:(NSString *)teamIdentifier
                           completion:(void (^)(NSArray<NSDictionary<NSString *, NSString *> *> * _Nullable appIDs,
                                                NSString * _Nullable error))completion;
- (void)enableMemoryLimitWithAppIDIdentifier:(NSString *)appIDIdentifier
                                  completion:(void (^)(NSDictionary * _Nullable result,
                                                       NSString * _Nullable error))completion;
- (void)signOut;
@end

// Available since iOS 13; declared here to avoid a private header import.
extern size_t os_proc_available_memory(void);

@interface LauncherPrefMemoryLimitViewController ()
@property(nonatomic) BOOL busy;
@property(nonatomic) BOOL signedIn;
@property(nonatomic) NSArray<NSDictionary<NSString *, NSString *> *> *teams;
@property(nonatomic) NSDictionary<NSString *, NSString *> *selectedTeam;
@property(nonatomic) NSArray<NSDictionary<NSString *, NSString *> *> *appIDs;
@property(nonatomic) NSDictionary<NSString *, NSString *> *selectedAppID;
@property(nonatomic) NSString *statusText;
@end

@implementation LauncherPrefMemoryLimitViewController

- (id)init {
    self = [super init];
    self.title = localize(@"preference.title.memory_limit", nil);
    return self;
}

- (NSString *)imageName {
    return @"memorychip";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = localize(@"preference.title.memory_limit", nil);
    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    NSLog(@"[Amethyst] Memory Limit section opened (entitlement=%@, available=%@)",
          getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit") ? @"YES" : @"NO",
          [self formattedBytes:(long long)os_proc_available_memory()]);
}

#pragma mark - Helpers

- (NSString *)formattedBytes:(long long)bytes {
    return [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleMemory];
}

- (void)setBusy:(BOOL)busy status:(NSString *)status {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.busy = busy;
        if (status) self.statusText = status;
        [self.tableView reloadData];
    });
}

- (void)showError:(NSString *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.busy = NO;
        self.statusText = error;
        [self.tableView reloadData];
        showDialog(localize(@"Error", nil), error);
    });
}

#pragma mark - Actions

- (void)actionSignIn {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"memory.signin.title", nil)
                         message:localize(@"memory.signin.message", nil)
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = localize(@"memory.signin.apple_id", nil);
        field.keyboardType = UIKeyboardTypeEmailAddress;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.textContentType = UITextContentTypeUsername;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = localize(@"memory.signin.password", nil);
        field.secureTextEntry = YES;
        field.textContentType = UITextContentTypePassword;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
                                              style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"memory.signin.action", nil)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSString *appleID = [alert.textFields[0].text stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *password = alert.textFields[1].text;
        if (!appleID.length || !password.length) {
            [weakSelf showError:localize(@"memory.signin.empty", nil)];
            return;
        }
        [weakSelf performSignInWithAppleID:appleID password:password];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)performSignInWithAppleID:(NSString *)appleID password:(NSString *)password {
    [self setBusy:YES status:localize(@"memory.status.signing_in", nil)];
    __weak typeof(self) weakSelf = self;
    [AMEMemoryLimitBridge.shared
        signInWithAppleID:appleID
                 password:password
  verificationCodeHandler:^(void (^reply)(NSString * _Nullable code)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf promptVerificationCodeWithReply:reply];
            });
        }
               completion:^(NSArray<NSDictionary<NSString *, NSString *> *> *teams, NSString *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error) {
                    [weakSelf showError:error];
                    return;
                }
                weakSelf.busy = NO;
                weakSelf.signedIn = YES;
                weakSelf.teams = teams;
                weakSelf.selectedTeam = teams.firstObject;
                weakSelf.appIDs = nil;
                weakSelf.selectedAppID = nil;
                weakSelf.statusText = localize(@"memory.status.signed_in", nil);
                [weakSelf.tableView reloadData];
                [weakSelf actionFetchAppIDs];
            });
        }];
}

- (void)promptVerificationCodeWithReply:(void (^)(NSString * _Nullable code))reply {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"memory.2fa.title", nil)
                         message:localize(@"memory.2fa.message", nil)
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = localize(@"memory.2fa.placeholder", nil);
        field.keyboardType = UIKeyboardTypeNumberPad;
        field.textContentType = UITextContentTypeOneTimeCode;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) { reply(nil); }]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"memory.2fa.action", nil)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSString *code = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        reply(code.length ? code : nil);
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)actionSignOut {
    [AMEMemoryLimitBridge.shared signOut];
    self.signedIn = NO;
    self.teams = nil;
    self.selectedTeam = nil;
    self.appIDs = nil;
    self.selectedAppID = nil;
    self.statusText = nil;
    [self.tableView reloadData];
}

- (void)actionFetchAppIDs {
    if (!self.selectedTeam) return;
    [self setBusy:YES status:localize(@"memory.status.fetching_app_ids", nil)];
    __weak typeof(self) weakSelf = self;
    [AMEMemoryLimitBridge.shared
        fetchAppIDsWithTeamIdentifier:self.selectedTeam[@"identifier"]
                           completion:^(NSArray<NSDictionary<NSString *, NSString *> *> *appIDs, NSString *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error) {
                    [weakSelf showError:error];
                    return;
                }
                weakSelf.busy = NO;
                weakSelf.appIDs = appIDs;
                NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
                weakSelf.selectedAppID = nil;
                for (NSDictionary *appID in appIDs) {
                    if ([appID[@"bundleIdentifier"] isEqualToString:bundleID]) {
                        weakSelf.selectedAppID = appID;
                        break;
                    }
                }
                weakSelf.statusText = weakSelf.selectedAppID
                    ? localize(@"memory.status.app_id_matched", nil)
                    : localize(@"memory.status.app_id_pick", nil);
                [weakSelf.tableView reloadData];
            });
        }];
}

- (void)actionEnable {
    if (!self.selectedAppID) return;
    NSString *message = [NSString stringWithFormat:localize(@"memory.enable.confirm", nil),
                         self.selectedAppID[@"bundleIdentifier"]];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"memory.enable.title", nil)
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
                                              style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"memory.enable.action", nil)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf performEnable];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)performEnable {
    [self setBusy:YES status:localize(@"memory.status.enabling", nil)];
    __weak typeof(self) weakSelf = self;
    [AMEMemoryLimitBridge.shared
        enableMemoryLimitWithAppIDIdentifier:self.selectedAppID[@"identifier"]
                                  completion:^(NSDictionary *result, NSString *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error) {
                    [weakSelf showError:error];
                    return;
                }
                weakSelf.busy = NO;
                NSString *message = [NSString stringWithFormat:@"%@\n\n%@",
                    result[@"message"] ?: @"",
                    localize(@"memory.enable.reinstall", nil)];
                weakSelf.statusText = message;
                [weakSelf.tableView reloadData];
                showDialog(localize(@"memory.enable.done", nil), message);
                // Refresh the list so the App ID row reflects the new state.
                [weakSelf actionFetchAppIDs];
            });
        }];
}

#pragma mark - Table

// Sections: 0 status, 1 account, 2 team (signed in), 3 app IDs, 4 enable
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.signedIn ? 5 : 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 4;
        case 1: return 1;
        case 2: return MAX((NSInteger)self.teams.count, 1);
        case 3: return MAX((NSInteger)self.appIDs.count, 1);
        case 4: return 1;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return localize(@"memory.section.status", nil);
        case 1: return localize(@"memory.section.account", nil);
        case 2: return localize(@"memory.section.team", nil);
        case 3: return localize(@"memory.section.app_id", nil);
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return localize(@"memory.section.status.footer", nil);
    // Sits directly above the App ID list, where the choice is made.
    if (section == 2) return localize(@"memory.section.app_id.footer", nil);
    if (section == 4) return self.statusText;
    if (section == 1 && !self.signedIn) return self.statusText;
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;

    BOOL hasIML = getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit");
    BOOL hasEVA = getEntitlementValue(@"com.apple.developer.kernel.extended-virtual-addressing");

    switch (indexPath.section) {
        case 0:
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            switch (indexPath.row) {
                case 0:
                    cell.textLabel.text = localize(@"memory.status.available", nil);
                    cell.detailTextLabel.text = [self formattedBytes:(long long)os_proc_available_memory()];
                    break;
                case 1:
                    cell.textLabel.text = localize(@"memory.status.physical", nil);
                    cell.detailTextLabel.text = [self formattedBytes:(long long)NSProcessInfo.processInfo.physicalMemory];
                    break;
                case 2:
                    cell.textLabel.text = localize(@"memory.status.entitlement", nil);
                    cell.detailTextLabel.text = localize(hasIML ? @"memory.status.enabled" : @"memory.status.not_enabled", nil);
                    break;
                default:
                    cell.textLabel.text = localize(@"memory.status.eva", nil);
                    cell.detailTextLabel.text = localize(hasEVA ? @"memory.status.enabled" : @"memory.status.not_enabled", nil);
                    break;
            }
            break;
        case 1:
            cell.textLabel.text = localize(self.signedIn ? @"memory.signout" : @"memory.signin.action", nil);
            cell.detailTextLabel.text = self.busy ? localize(@"memory.status.working", nil) : nil;
            cell.userInteractionEnabled = !self.busy;
            cell.textLabel.textColor = self.busy ? UIColor.secondaryLabelColor : self.view.tintColor;
            break;
        case 2: {
            if (!self.teams.count) {
                cell.textLabel.text = localize(@"memory.team.none", nil);
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                break;
            }
            NSDictionary *team = self.teams[indexPath.row];
            cell.textLabel.text = team[@"name"];
            cell.detailTextLabel.text = team[@"identifier"];
            cell.accessoryType = [team[@"identifier"] isEqualToString:self.selectedTeam[@"identifier"]]
                ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
            cell.userInteractionEnabled = !self.busy;
            break;
        }
        case 3: {
            if (!self.appIDs.count) {
                cell.textLabel.text = localize(@"memory.app_id.none", nil);
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                break;
            }
            NSDictionary *appID = self.appIDs[indexPath.row];
            BOOL isThisApp = [appID[@"bundleIdentifier"] isEqualToString:NSBundle.mainBundle.bundleIdentifier];
            cell.textLabel.text = isThisApp
                ? [NSString stringWithFormat:@"%@ (%@)", appID[@"name"], localize(@"memory.app_id.this_app", nil)]
                : appID[@"name"];
            NSString *detail = appID[@"bundleIdentifier"];
            if ([appID[@"increasedMemoryLimit"] isEqualToString:@"1"]) {
                detail = [detail stringByAppendingFormat:@"\n%@", localize(@"memory.app_id.already_enabled", nil)];
            }
            cell.detailTextLabel.text = detail;
            cell.accessoryType = [appID[@"identifier"] isEqualToString:self.selectedAppID[@"identifier"]]
                ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
            cell.userInteractionEnabled = !self.busy;
            break;
        }
        case 4:
            cell.textLabel.text = localize(@"memory.enable.action", nil);
            cell.textLabel.textAlignment = NSTextAlignmentCenter;
            BOOL enabled = !self.busy && self.selectedAppID != nil;
            cell.userInteractionEnabled = enabled;
            cell.textLabel.textColor = enabled ? self.view.tintColor : UIColor.secondaryLabelColor;
            break;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.busy) return;
    switch (indexPath.section) {
        case 1:
            if (self.signedIn) [self actionSignOut];
            else [self actionSignIn];
            break;
        case 2:
            if (indexPath.row < (NSInteger)self.teams.count) {
                self.selectedTeam = self.teams[indexPath.row];
                self.appIDs = nil;
                self.selectedAppID = nil;
                [self.tableView reloadData];
                [self actionFetchAppIDs];
            }
            break;
        case 3:
            if (indexPath.row < (NSInteger)self.appIDs.count) {
                self.selectedAppID = self.appIDs[indexPath.row];
                [self.tableView reloadData];
            }
            break;
        case 4:
            [self actionEnable];
            break;
        default:
            break;
    }
}

@end
