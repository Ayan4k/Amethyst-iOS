#import "LauncherPrefJITViewController.h"
#import "LauncherPreferences.h"
#import "jit/BuiltinJIT.h"
#import "jit/DirectConnection.h"
#import "jit/LoopbackVPN.h"
#import "ios_uikit_bridge.h"
#import "utils.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface LauncherPrefJITViewController ()
@property(nonatomic, strong) NSTimer *loopbackStatusTimer;
// The document picker serves both pairing imports; this says which one
// the picked file belongs to.
@property(nonatomic) BOOL importingClassicPairingFile;
@end

@implementation LauncherPrefJITViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = localize(@"preference.title.jit_setup", nil);
    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(updateStatus:) name:BuiltinJITStatusDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(updateStatus:) name:LoopbackVPNStatusDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(updateStatus:) name:DirectConnectionStatusDidChangeNotification object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Listening before the user turns WireGuard on lets the first handshake
    // land here and flips the status row to connected on its own.
    [LoopbackVPN.shared start];
    [DirectConnection.shared refreshStatus];
    [self.tableView reloadData];
    [self.loopbackStatusTimer invalidate];
    __weak LauncherPrefJITViewController *weakSelf = self;
    self.loopbackStatusTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
        [LoopbackVPN.shared refreshStatus];
        [DirectConnection.shared refreshStatus];
        [weakSelf.tableView reloadData];
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.loopbackStatusTimer invalidate];
    self.loopbackStatusTimer = nil;
}

- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }

- (void)updateStatus:(NSNotification *)notification { [self.tableView reloadData]; }

// Sections: 0 Connection, 1 No VPN, 2 WireGuard, 3 Built-in StikJIT.
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 1;
        case 1: return BuiltinJIT.shared.hasClassicPairingFile ? 3 : 2;
        case 2: return 4;
        default: return 8;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return localize(@"Connection", nil);
        case 1: return localize(@"No VPN", nil);
        case 2: return localize(@"WireGuard", nil);
        default: return localize(@"jit.method.builtin", nil);
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case 0:
            return localize(@"Wi-Fi or Personal Hotspot alone will not work without a classic pairing file. Import one below to play without a VPN, or turn on WireGuard Loopback or LocalDevVPN.", nil);
        case 1:
            return localize(@"The Classic pairing file is stored only on this device. Keep it private and do not share it.", nil);
        case 2:
            return nil;
        default: {
            NSString *reason = BuiltinJIT.unavailableReason;
            if (reason) return reason;
            if (BuiltinJIT.isRunningInLiveContainer) return localize(@"jit.livecontainer.note", nil);
            return localize(@"jit.setup.instructions", nil);
        }
    }
}

// Same logic as the Connection indicator in the main menu: a connected
// VPN is named "VPN"; No VPN is ready only when a classic pairing file
// is imported and Wi-Fi or Personal Hotspot can reach this device.
// Wi-Fi or Personal Hotspot alone, with no classic file and no VPN,
// is not ready.
- (BOOL)vpnConnected {
    LoopbackVPNStatus vpn = LoopbackVPN.shared.status;
    return vpn == LoopbackVPNStatusWireGuardConnected ||
        vpn == LoopbackVPNStatusLocalDevVPNConnected;
}

- (NSString *)loopbackStatusText {
    if (![self vpnConnected] && BuiltinJIT.shared.hasClassicPairingFile &&
        DirectConnection.shared.status == DirectConnectionStatusReachable) {
        return localize(@"No VPN is ready. Wi-Fi or Personal Hotspot is on and a classic pairing file is imported.", nil);
    }
    switch (LoopbackVPN.shared.status) {
        case LoopbackVPNStatusWireGuardConnected:
            return localize(@"jit.loopback.status.wireguard_connected", nil);
        case LoopbackVPNStatusWireGuardWaiting:
            return localize(@"jit.loopback.status.wireguard_waiting", nil);
        case LoopbackVPNStatusLocalDevVPNConnected:
            return localize(@"jit.loopback.status.localdev_connected", nil);
        case LoopbackVPNStatusPortConflict:
            return localize(@"jit.loopback.status.conflict", nil);
        case LoopbackVPNStatusError:
            return [NSString stringWithFormat:localize(@"jit.loopback.status.error", nil),
                LoopbackVPN.shared.lastErrorDescription ?: @""];
        default:
            if (LoopbackVPN.shared.status == LoopbackVPNStatusUnknown ||
                (BuiltinJIT.shared.hasClassicPairingFile &&
                 DirectConnection.shared.status == DirectConnectionStatusUnknown)) {
                return localize(@"Checking the connection…", nil);
            }
            if (!BuiltinJIT.shared.hasClassicPairingFile) {
                return localize(@"Not ready. Import a classic pairing file below to play without a VPN, or turn on WireGuard Loopback or LocalDevVPN.", nil);
            }
            return localize(@"Not ready. Connect to Wi-Fi or turn on Personal Hotspot, or turn on WireGuard Loopback or LocalDevVPN.", nil);
    }
}

- (UITableViewCell *)connectionCell {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.numberOfLines = cell.detailTextLabel.numberOfLines = 0;
    cell.textLabel.text = localize([self vpnConnected] ? @"VPN" : @"Connection", nil);
    cell.detailTextLabel.text = [self loopbackStatusText];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.userInteractionEnabled = NO;
    return cell;
}

- (UITableViewCell *)noVPNCellForRow:(NSInteger)row {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.numberOfLines = cell.detailTextLabel.numberOfLines = 0;
    BuiltinJIT *jit = BuiltinJIT.shared;
    BOOL available = BuiltinJIT.unavailableReason == nil;
    switch (row) {
        case 0:
            cell.textLabel.text = localize(@"Optional on Wi-Fi or Personal Hotspot", nil);
            cell.detailTextLabel.text = localize(@"On Wi-Fi or Personal Hotspot, Amethyst can connect without a VPN. To use this, import a classic pairing file from a computer one time. Wi-Fi or Personal Hotspot alone will not work without it. Without it, use WireGuard below.", nil);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.userInteractionEnabled = NO;
            break;
        case 1:
            cell.textLabel.text = localize(@"Import classic pairing file", nil);
            cell.detailTextLabel.text = jit.classicPairingFileName ?: localize(@"No classic pairing file imported yet.", nil);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.userInteractionEnabled = available && !jit.busy;
            break;
        default:
            cell.textLabel.text = localize(@"Remove classic pairing file", nil);
            cell.textLabel.textColor = UIColor.systemRedColor;
            cell.userInteractionEnabled = available && !jit.busy;
            break;
    }
    // The explanation row stays legible while an operation is running.
    cell.textLabel.enabled = cell.userInteractionEnabled || row == 0;
    return cell;
}

- (UITableViewCell *)wireGuardCellForRow:(NSInteger)row {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.numberOfLines = cell.detailTextLabel.numberOfLines = 0;
    NSArray *titles = @[@"jit.loopback.step1.title", @"jit.loopback.step2.title",
        @"jit.loopback.step3.title", @"jit.loopback.localdev.title"];
    NSArray *details = @[localize(@"jit.loopback.step1.detail", nil),
        localize(@"jit.loopback.step2.detail", nil), localize(@"jit.loopback.step3.detail", nil),
        localize(@"jit.loopback.localdev.detail", nil)];
    cell.textLabel.text = localize(titles[row], nil);
    cell.detailTextLabel.text = details[row];
    if (row == 3) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.userInteractionEnabled = NO;
    } else {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    if (indexPath.section == 0) return [self connectionCell];
    if (indexPath.section == 1) return [self noVPNCellForRow:indexPath.row];
    if (indexPath.section == 2) return [self wireGuardCellForRow:indexPath.row];
    cell.textLabel.numberOfLines = cell.detailTextLabel.numberOfLines = 0;
    BuiltinJIT *jit = BuiltinJIT.shared;
    BOOL available = BuiltinJIT.unavailableReason == nil;
    NSArray *titles = @[@"jit.status.title", jit.pairing ? @"jit.pairing.local.cancel" : @"jit.pairing.local", @"jit.pairing.import", @"jit.prepare", @"jit.txm.title", @"jit.force_script", @"jit.reset_ddi", @"jit.pairing.remove"];
    cell.textLabel.text = localize(titles[indexPath.row], nil);
    cell.userInteractionEnabled = available && !jit.busy;
    switch (indexPath.row) {
        case 0:
            cell.detailTextLabel.text = jit.status;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.userInteractionEnabled = NO;
            break;
        case 1:
            cell.detailTextLabel.text = jit.pairing ? localize(@"jit.pairing.local.cancel_detail", nil) :
                (BuiltinJIT.onDevicePairingUnavailableReason ?: localize(@"jit.pairing.local.detail", nil));
            cell.userInteractionEnabled = jit.pairing || (!jit.busy && BuiltinJIT.onDevicePairingUnavailableReason == nil);
            break;
        case 2:
            cell.detailTextLabel.text = jit.pairingFileName ?: localize(@"jit.pairing.missing", nil);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            break;
        case 3:
            cell.userInteractionEnabled &= (jit.hasPairingFile || jit.hasClassicPairingFile);
            break;
        case 4:
            cell.detailTextLabel.text = localize(jit.txmPresent ? (jit.txmPresent.boolValue ? @"jit.txm.present" : @"jit.txm.absent") : @"jit.txm.unknown", nil);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.userInteractionEnabled = NO;
            break;
        case 5: {
            UISwitch *toggle = [UISwitch new];
            toggle.on = getPrefBool(@"jit.force_script");
            toggle.enabled = cell.userInteractionEnabled;
            [toggle addTarget:self action:@selector(changeForceScript:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.detailTextLabel.text = localize(@"jit.force_script.detail", nil);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            break;
        }
        case 7:
            cell.textLabel.textColor = UIColor.systemRedColor;
            cell.userInteractionEnabled &= jit.hasPairingFile;
            break;
    }
    // Status rows remain legible while an operation is running.
    cell.textLabel.enabled = cell.userInteractionEnabled || (indexPath.row == 0 || indexPath.row == 4);
    return cell;
}

- (void)changeForceScript:(UISwitch *)sender { setPrefBool(@"jit.force_script", sender.on); }

- (void)openWireGuardAppStore {
    NSURL *url = [NSURL URLWithString:@"https://apps.apple.com/us/app/wireguard/id1441195209"];
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
}

- (void)shareLoopbackConfigurationFromCell:(UITableViewCell *)cell {
    NSError *error;
    NSURL *file = [LoopbackVPN.shared writeWireGuardConfigurationFile:&error];
    if (!file) {
        showDialog(localize(@"Error", nil), error.localizedDescription);
        return;
    }
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[file] applicationActivities:nil];
    share.popoverPresentationController.sourceView = cell;
    share.popoverPresentationController.sourceRect = cell.bounds;
    [self presentViewController:share animated:YES completion:nil];
}

- (void)showLoopbackImportInstructionsFromCell:(UITableViewCell *)cell {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"jit.loopback.share.title", nil)
        message:localize(@"jit.loopback.share.message", nil)
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"jit.loopback.appstore.action", nil)
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self openWireGuardAppStore];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"jit.loopback.share.action", nil)
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self shareLoopbackConfigurationFromCell:cell];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 2) {
        UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
        switch (indexPath.row) {
            case 0: [self openWireGuardAppStore]; break;
            case 1: [self showLoopbackImportInstructionsFromCell:cell]; break;
            case 2: {
                UIAlertController *alert = [UIAlertController
                    alertControllerWithTitle:localize(@"jit.loopback.step3.title", nil)
                    message:localize(@"jit.loopback.step3.message", nil)
                    preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
                    style:UIAlertActionStyleCancel handler:nil]];
                [alert addAction:[UIAlertAction actionWithTitle:localize(@"jit.loopback.appstore.action", nil)
                    style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                        [self openWireGuardAppStore];
                    }]];
                [self presentViewController:alert animated:YES completion:nil];
                break;
            }
        }
        return;
    }
    __weak LauncherPrefJITViewController *weakSelf = self;
    void (^completion)(NSError *) = ^(NSError *error) {
        [weakSelf.tableView reloadData];
        if (error && !([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSUserCancelledError)) {
            showDialog(localize(@"Error", nil), error.localizedDescription);
        }
    };
    if (indexPath.section == 1) {
        switch (indexPath.row) {
            case 1: {
                self.importingClassicPairingFile = YES;
                UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
                picker.delegate = self;
                picker.allowsMultipleSelection = NO;
                [self presentViewController:picker animated:YES completion:nil];
                break;
            }
            case 2: {
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"Remove classic pairing file", nil) message:localize(@"Remove the Classic pairing file from this device? You can import it again later.", nil) preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
                [alert addAction:[UIAlertAction actionWithTitle:localize(@"Remove classic pairing file", nil) style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
                    NSError *error;
                    [BuiltinJIT.shared removeClassicPairingFile:&error];
                    completion(error);
                }]];
                [self presentViewController:alert animated:YES completion:nil];
                break;
            }
        }
        return;
    }
    switch (indexPath.row) {
        case 1: {
            if (BuiltinJIT.shared.pairing) { [BuiltinJIT.shared cancelOnDevicePairing]; break; }
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"jit.pairing.local", nil)
                message:localize(@"jit.pairing.local.instructions", nil) preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:localize(@"jit.pairing.local.start", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                [BuiltinJIT.shared startOnDevicePairingWithCompletion:completion];
            }]];
            [self presentViewController:alert animated:YES completion:nil];
            break;
        }
        case 2: {
            self.importingClassicPairingFile = NO;
            UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
            picker.delegate = self;
            picker.allowsMultipleSelection = NO;
            [self presentViewController:picker animated:YES completion:nil];
            break;
        }
        case 3: [BuiltinJIT.shared prepareWithCompletion:completion]; break;
        case 6: [BuiltinJIT.shared resetDDIWithCompletion:completion]; break;
        case 7: {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"jit.pairing.remove", nil) message:localize(@"jit.pairing.remove_confirm", nil) preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:localize(@"jit.pairing.remove", nil) style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
                NSError *error;
                [BuiltinJIT.shared removePairingFile:&error];
                completion(error);
            }]];
            [self presentViewController:alert animated:YES completion:nil];
            break;
        }
    }
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    BOOL classic = self.importingClassicPairingFile;
    self.importingClassicPairingFile = NO;
    if (!urls.count) return;
    NSError *error;
    BOOL imported = classic
        ? [BuiltinJIT.shared importClassicPairingFile:urls.firstObject error:&error]
        : [BuiltinJIT.shared importPairingFile:urls.firstObject error:&error];
    if (!imported) {
        showDialog(localize(@"Error", nil), error.localizedDescription);
    }
    [self.tableView reloadData];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.importingClassicPairingFile = NO;
}

@end
