#import "AMAboutViewController.h"

#import "AMIdeas.h"
#import "LauncherPreferences.h"
#import "config.h"
#import "utils.h"

static NSString *const kRepoAPI = @"https://api.github.com/repos/Ayan4k/Amethyst-iOS";

@interface AMAboutViewController ()
@property(nonatomic, copy) NSString *channel;
@property(nonatomic, copy) NSString *latestVersion;
@property(nonatomic, copy) NSString *latestNotes;
@property(nonatomic, copy) NSString *latestURL;
@property(nonatomic) BOOL checking;
@property(nonatomic, copy) NSString *checkMessage;
@end

@implementation AMAboutViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = localize(@"ideas.about.title", nil);
    return self;
}

- (NSString *)imageName {
    return @"info.circle";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.channel = getPrefObject(@"ideas.channel") ?: @"development";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 60;
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 6;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 3;
    if (section == 1) return 2;
    if (section == 2) return self.latestNotes.length ? 2 : 1;
    if (section == 4) return 6;
    if (section == 5) return 2;
    return 3;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return localize(@"ideas.about.section.build", nil);
        case 1: return localize(@"ideas.about.section.updates", nil);
        case 2: return localize(@"ideas.about.section.changelog", nil);
        case 3: return localize(@"ideas.about.section.links", nil);
        case 4: return localize(@"ideas.about.section.renderers", nil);
        default: return localize(@"ideas.about.section.help", nil);
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 1) return self.checkMessage;
    return nil;
}

- (UITableViewCell *)textCell:(NSString *)title detail:(NSString *)detail {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.numberOfLines = 0;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?";
        if (indexPath.row == 0) {
            return [self textCell:version detail:[NSString stringWithFormat:@"%s · %s", CONFIG_TYPE, CONFIG_BRANCH]];
        }
        if (indexPath.row == 1) {
            return [self textCell:[NSString stringWithFormat:@"%s", CONFIG_COMMIT] detail:localize(@"ideas.about.commit.detail", nil)];
        }
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = localize(@"ideas.about.copy", nil);
        cell.textLabel.textColor = self.view.tintColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    if (indexPath.section == 1) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.detailTextLabel.numberOfLines = 0;
        if (indexPath.row == 0) {
            cell.textLabel.text = localize(@"ideas.about.channel", nil);
            cell.detailTextLabel.text = [self.channel isEqualToString:@"stable"]
                ? localize(@"ideas.about.channel.stable", nil) : localize(@"ideas.about.channel.dev", nil);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            cell.textLabel.text = self.checking ? localize(@"ideas.about.checking", nil) : localize(@"ideas.about.check", nil);
            cell.textLabel.textColor = self.view.tintColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }

    if (indexPath.section == 2) {
        if (indexPath.row == 0) {
            return [self textCell:self.latestVersion.length ? self.latestVersion : localize(@"ideas.about.no_check", nil)
                          detail:self.latestURL ?: @""];
        }
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = localize(@"ideas.about.open_notes", nil);
        cell.textLabel.textColor = self.view.tintColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.detailTextLabel.numberOfLines = 0;
    if (indexPath.section == 4) {
        // Ideas/100 #51: what each renderer actually gives you, instead of six
        // names with no explanation.
        NSArray<NSArray<NSString *> *> *renderers = [self rendererCards];
        NSArray<NSString *> *card = renderers[indexPath.row];
        cell.textLabel.text = card[0];
        cell.detailTextLabel.text = card[1];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (indexPath.section == 5) {
        cell.textLabel.text = indexPath.row == 0
            ? localize(@"ideas.about.install_type", nil)
            : localize(@"ideas.about.translate", nil);
        cell.detailTextLabel.text = indexPath.row == 0
            ? [self installTypeDescription]
            : localize(@"ideas.about.translate.detail", nil);
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    if (indexPath.section == 3) {
        if (indexPath.row == 0) cell.textLabel.text = localize(@"ideas.about.link.issues", nil);
        else if (indexPath.row == 1) cell.textLabel.text = localize(@"ideas.about.link.discussions", nil);
        else cell.textLabel.text = localize(@"ideas.about.link.releases", nil);
        cell.textLabel.textColor = self.view.tintColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    cell.textLabel.text = localize(@"ideas.about.section.links", nil);
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0 && indexPath.row == 2) {
        NSString *text = [NSString stringWithFormat:@"%@ %s (%s/%s)",
            NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?",
            CONFIG_TYPE, CONFIG_BRANCH, CONFIG_COMMIT];
        UIPasteboard.generalPasteboard.string = text;
        AMIdeasShowToast(localize(@"ideas.about.copied", nil), nil, nil);
        return;
    }
    if (indexPath.section == 1) {
        if (indexPath.row == 0) [self chooseChannel];
        else [self checkForUpdate];
        return;
    }
    if (indexPath.section == 2 && indexPath.row == 1) {
        if (self.latestURL.length) openLink(self, [NSURL URLWithString:self.latestURL]);
        return;
    }
    if (indexPath.section == 3) {
        NSArray<NSString *> *urls = @[
            @"https://github.com/Ayan4k/Amethyst-iOS/issues",
            @"https://github.com/Ayan4k/Amethyst-iOS/discussions",
            @"https://github.com/Ayan4k/Amethyst-iOS/releases",
        ];
        openLink(self, [NSURL URLWithString:urls[indexPath.row]]);
        return;
    }
    if (indexPath.section == 4) {
        NSArray<NSString *> *card = [self rendererCards][indexPath.row];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:card[0]
                                                                      message:card[1]
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil) style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (indexPath.section == 5) {
        if (indexPath.row == 0) {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"ideas.about.install_type", nil)
                message:[self installTypeDescription]
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil) style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        } else {
            openLink(self, [NSURL URLWithString:@"https://crowdin.com/project/amethyst-ios"]);
        }
    }
}

#pragma mark - Renderer cards

- (NSArray<NSArray<NSString *> *> *)rendererCards {
    return @[
        @[@"Zink (libOSMesa)", localize(@"ideas.renderer.zink", nil)],
        @[@"MoltenVK", localize(@"ideas.renderer.moltenvk", nil)],
        @[@"gl4es", localize(@"ideas.renderer.gl4es", nil)],
        @[@"MobileGL / MobileGlues", localize(@"ideas.renderer.mobilegl", nil)],
        @[@"ANGLE (tinygl4angle)", localize(@"ideas.renderer.angle", nil)],
        @[@"KosmicKrisp", localize(@"ideas.renderer.kosmickrisp", nil)],
    ];
}

- (NSString *)installTypeDescription {
    if (getenv("LC_HOME_PATH")) {
        return localize(@"ideas.install.livecontainer", nil);
    }
    if (getEntitlementValue(@"get-task-allow")) {
        return localize(@"ideas.install.sideload", nil);
    }
    return localize(@"ideas.install.trollstore", nil);
}

#pragma mark - Actions

- (void)chooseChannel {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:localize(@"ideas.about.channel", nil)
                                                                  message:localize(@"ideas.about.channel.detail", nil)
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *channel in @[@"development", @"stable"]) {
        NSString *title = [channel isEqualToString:@"stable"]
            ? localize(@"ideas.about.channel.stable", nil) : localize(@"ideas.about.channel.dev", nil);
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            self.channel = channel;
            setPrefObject(@"ideas.channel", channel);
            [self.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = self.view.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)checkForUpdate {
    if (self.checking) return;
    self.checking = YES;
    self.checkMessage = localize(@"ideas.about.checking", nil);
    [self.tableView reloadData];

    // The development channel follows the newest release of any kind; stable
    // only ever looks at /releases/latest, which is what a stable user wants.
    BOOL stable = [self.channel isEqualToString:@"stable"];
    NSString *url = stable ? [kRepoAPI stringByAppendingString:@"/releases/latest"]
                           : [kRepoAPI stringByAppendingString:@"/releases?per_page=1"];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.checking = NO;
            if (error || !data.length) {
                self.checkMessage = error.localizedDescription ?: localize(@"ideas.about.check.failed", nil);
                [self.tableView reloadData];
                return;
            }
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSDictionary *release = nil;
            if ([json isKindOfClass:NSDictionary.class]) {
                release = json;
            } else if ([json isKindOfClass:NSArray.class] && [json count]) {
                release = [json firstObject];
            }
            if (![release isKindOfClass:NSDictionary.class]) {
                self.checkMessage = localize(@"ideas.about.check.failed", nil);
                [self.tableView reloadData];
                return;
            }
            NSString *tag = release[@"tag_name"] ?: release[@"name"] ?: @"?";
            self.latestVersion = tag;
            self.latestNotes = release[@"body"] ?: @"";
            self.latestURL = release[@"html_url"] ?: @"";
            NSString *current = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"";
            BOOL newer = ![tag containsString:current] && current.length > 0;
            self.checkMessage = newer
                ? [NSString stringWithFormat:localize(@"ideas.about.check.newer", nil), tag, current]
                : [NSString stringWithFormat:localize(@"ideas.about.check.current", nil), current];
            [self.tableView reloadData];
        });
    }];
    [task resume];
}

@end
