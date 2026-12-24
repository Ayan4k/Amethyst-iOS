#import "AFNetworking.h"
#import "LauncherNavigationController.h"
#import "ModpackInstallViewController.h"
#import "UIKit+AFNetworking.h"
#import "UIKit+hook.h"
#import "WFWorkflowProgressView.h"
#import "modpack/CurseForgeAPI.h"
#import "modpack/ModpackAPI.h"
#import "modpack/ModrinthAPI.h"
#import "config.h"
#import "ios_uikit_bridge.h"
#import "utils.h"
#include <dlfcn.h>

@interface ModpackInstallViewController()<UIContextMenuInteractionDelegate>
@property(nonatomic) UISearchController *searchController;
@property(nonatomic) UISegmentedControl *providerToggle;
@property(nonatomic) UIMenu *currentMenu;
@property(nonatomic) NSMutableArray *list;
@property(nonatomic) NSMutableDictionary *filters;
@property(nonatomic) ModpackAPI *api;
@property(nonatomic) NSUInteger searchGeneration;
@property(nonatomic) BOOL isLoading;
@end

@implementation ModpackInstallViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.navigationItem.searchController = self.searchController;

    self.api = [ModrinthAPI new];
    self.providerToggle = [[UISegmentedControl alloc] initWithItems:@[@"Modrinth", @"CurseForge"]];
    self.providerToggle.selectedSegmentIndex = 0;
    self.providerToggle.accessibilityLabel = @"Modpack provider";
    self.providerToggle.accessibilityIdentifier = @"modpack-provider";
    [self.providerToggle addTarget:self action:@selector(providerChanged:)
        forControlEvents:UIControlEventValueChanged];
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 52)];
    self.providerToggle.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:self.providerToggle];
    [NSLayoutConstraint activateConstraints:@[
        [self.providerToggle.topAnchor constraintEqualToAnchor:header.topAnchor constant:10],
        [self.providerToggle.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [self.providerToggle.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-16],
        [self.providerToggle.heightAnchor constraintEqualToConstant:32],
    ]];
    self.tableView.tableHeaderView = header;

    self.filters = @{
        @"isModpack": @(YES),
        @"contentType": @"modpack",
        @"name": @" "
        // mcVersion
    }.mutableCopy;
    [self updateSearchResults];
}

- (void)providerChanged:(UISegmentedControl *)sender {
    self.api = sender.selectedSegmentIndex == 1 ? [CurseForgeAPI new] : [ModrinthAPI new];
    self.list = [NSMutableArray new];
    [self.tableView reloadData];
    // Same search text, different provider: force a fresh first page.
    [self loadSearchResultsWithPrevList:NO force:YES];
}

- (ModpackAPI *)apiForItem:(NSDictionary *)item {
    // Details and installs follow the pack's own provider, not whichever
    // segment happens to be selected when the menu is tapped.
    return [item[@"provider"] isEqualToString:@"curseforge"] ?
        [CurseForgeAPI new] : [ModrinthAPI new];
}

- (void)loadSearchResultsWithPrevList:(BOOL)prevList force:(BOOL)force {
    NSString *name = self.searchController.searchBar.text ?: @"";
    if (!prevList && !force && [self.filters[@"name"] isEqualToString:name]) {
        return;
    }

    NSUInteger generation = ++self.searchGeneration;
    ModpackAPI *api = self.api;
    NSMutableDictionary *filters = self.filters.mutableCopy;
    filters[@"name"] = name;
    NSMutableArray *previous = prevList ? self.list : nil;
    [self switchToLoadingState];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSMutableArray *result = [api searchModWithFilters:filters previousPageResult:previous];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.searchGeneration) return;
            self.filters[@"name"] = name;
            [self switchToReadyState];
            if (result) {
                self.list = result;
            } else if (!prevList) {
                self.list = [NSMutableArray new];
            }
            [self.tableView reloadData];
            if (!result) {
                // Stay on the screen so the other provider is one tap away.
                showDialog(localize(@"Error", nil),
                    api.lastError.localizedDescription ?: @"Modpack search failed.");
            }
        });
    });
}

- (void)updateSearchResults {
    [self loadSearchResultsWithPrevList:NO force:NO];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(updateSearchResults) object:nil];
    [self performSelector:@selector(updateSearchResults) withObject:nil afterDelay:0.5];
}

- (void)actionClose {
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}

- (void)switchToLoadingState {
    UIActivityIndicatorView *indicator = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:indicator];
    [indicator startAnimating];
    self.navigationController.modalInPresentation = YES;
    self.tableView.allowsSelection = NO;
    self.providerToggle.enabled = NO;
    self.isLoading = YES;
}

- (void)switchToReadyState {
    UIActivityIndicatorView *indicator = (id)self.navigationItem.rightBarButtonItem.customView;
    [indicator stopAnimating];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(actionClose)];
    self.navigationController.modalInPresentation = NO;
    self.tableView.allowsSelection = YES;
    self.providerToggle.enabled = YES;
    self.isLoading = NO;
}

#pragma mark UIContextMenu

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction configurationForMenuAtLocation:(CGPoint)location
{
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu * _Nullable(NSArray<UIMenuElement *> * _Nonnull suggestedActions) {
        return self.currentMenu;
    }];
}

- (_UIContextMenuStyle *)_contextMenuInteraction:(UIContextMenuInteraction *)interaction styleForMenuWithConfiguration:(UIContextMenuConfiguration *)configuration
{
    _UIContextMenuStyle *style = [_UIContextMenuStyle defaultStyle];
    style.preferredLayout = 3; // _UIContextMenuLayoutCompactMenu
    return style;
}

#pragma mark UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.list.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
        cell.imageView.contentMode = UIViewContentModeScaleToFill;
        cell.imageView.clipsToBounds = YES;
    }

    NSDictionary *item = self.list[indexPath.row];
    cell.textLabel.text = item[@"title"];
    cell.detailTextLabel.text = item[@"description"];
    UIImage *fallbackImage = [UIImage imageNamed:@"DefaultProfile"];
    [cell.imageView setImageWithURL:[NSURL URLWithString:item[@"imageUrl"]] placeholderImage:fallbackImage];

    if (!self.isLoading && !self.api.reachedLastPage && self.list.count && indexPath.row == (NSInteger)self.list.count-1) {
        [self loadSearchResultsWithPrevList:YES force:YES];
    }

    return cell;
}

- (void)showDetails:(NSDictionary *)details atIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];
    ModpackAPI *api = [self apiForItem:details];

    NSMutableArray<UIAction *> *menuItems = [[NSMutableArray alloc] init];
    [details[@"versionNames"] enumerateObjectsUsingBlock:
    ^(NSString *name, NSUInteger i, BOOL *stop) {
        NSString *nameWithVersion = name;
        NSString *mcVersion = i < [details[@"mcVersionNames"] count] ?
            details[@"mcVersionNames"][i] : nil;
        if (mcVersion.length && ![name hasSuffix:mcVersion]) {
            nameWithVersion = [NSString stringWithFormat:@"%@ - %@", name, mcVersion];
        }
        [menuItems addObject:[UIAction
            actionWithTitle:nameWithVersion
            image:nil identifier:nil
            handler:^(UIAction *action) {
            [self actionClose];
            NSString *tmpIconPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"icon.png"];
            NSData *iconData = cell.imageView.image ?
                UIImagePNGRepresentation([cell.imageView.image _imageWithSize:CGSizeMake(40, 40)]) : nil;
            if (iconData) {
                [iconData writeToFile:tmpIconPath atomically:YES];
            } else {
                [NSFileManager.defaultManager removeItemAtPath:tmpIconPath error:nil];
            }
            [api installModpackFromDetail:details atIndex:i];
        }]];
    }];

    self.currentMenu = [UIMenu menuWithTitle:@"" children:menuItems];
    UIContextMenuInteraction *interaction = [[UIContextMenuInteraction alloc] initWithDelegate:self];
    cell.detailTextLabel.interactions = @[interaction];
    [interaction _presentMenuAtLocation:CGPointZero];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSMutableDictionary *item = self.list[indexPath.row];
    if (![item isKindOfClass:NSMutableDictionary.class]) {
        item = item.mutableCopy;
        self.list[indexPath.row] = item;
    }
    if ([item[@"versionDetailsLoaded"] boolValue]) {
        [self showDetails:item atIndexPath:indexPath];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    [self switchToLoadingState];
    ModpackAPI *api = [self apiForItem:item];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [api loadDetailsOfMod:item];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self switchToReadyState];
            NSUInteger row = [self.list indexOfObjectIdenticalTo:item];
            if (row == NSNotFound) return;
            if ([item[@"versionDetailsLoaded"] boolValue]) {
                [self showDetails:item atIndexPath:[NSIndexPath indexPathForRow:row inSection:0]];
            } else {
                showDialog(localize(@"Error", nil),
                    api.lastError.localizedDescription ?: @"Could not load this modpack's versions.");
            }
        });
    });
}

@end
