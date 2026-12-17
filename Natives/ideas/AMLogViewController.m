#import "AMLogViewController.h"

#import "AMIdeas.h"
#import "utils.h"

@interface AMLogViewController () <UITableViewDataSource, UISearchBarDelegate>
@property(nonatomic) UITableView *tableView;
@property(nonatomic) UISegmentedControl *filterControl;
@property(nonatomic) UISearchBar *searchBar;
@property(nonatomic) NSArray<NSString *> *allLines;
@property(nonatomic) NSArray<NSString *> *visibleLines;
@end

@implementation AMLogViewController

- (instancetype)init {
    self = [super init];
    self.title = localize(@"ideas.log.title", nil);
    return self;
}

- (NSString *)imageName {
    return @"doc.plaintext";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    // Ideas/100 #39: filter to the lines that matter, search inside them, and
    // share just the selection instead of the whole log.
    self.filterControl = [[UISegmentedControl alloc] initWithItems:@[
        localize(@"ideas.log.filter.all", nil),
        localize(@"ideas.log.filter.errors", nil),
        localize(@"ideas.log.filter.warnings", nil),
    ]];
    self.filterControl.selectedSegmentIndex = 0;
    [self.filterControl addTarget:self action:@selector(applyFilter) forControlEvents:UIControlEventValueChanged];

    self.searchBar = [UISearchBar new];
    self.searchBar.delegate = self;
    self.searchBar.placeholder = localize(@"ideas.log.search", nil);

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.dataSource = self;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 44;

    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[self.filterControl, self.searchBar]];
    header.axis = UILayoutConstraintAxisVertical;
    header.spacing = 8;
    header.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:header];
    [self.view addSubview:self.tableView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [header.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [header.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [self.tableView.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:8],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAction target:self action:@selector(share)];

    [self loadLog];
}

- (void)loadLog {
    NSString *path = [AMIdeasHome() stringByAppendingPathComponent:@"latestlog.txt"];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!text.length) {
        self.allLines = @[];
        self.visibleLines = @[];
        [self.tableView reloadData];
        return;
    }
    NSMutableArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"].mutableCopy;
    // Only the tail matters, and a whole log does not belong in a table view.
    if (lines.count > 4000) {
        lines = [[lines subarrayWithRange:NSMakeRange(lines.count - 4000, 4000)] mutableCopy];
    }
    self.allLines = lines;
    [self applyFilter];
}

- (void)applyFilter {
    NSString *needle = self.searchBar.text.lowercaseString;
    NSMutableArray<NSString *> *filtered = [NSMutableArray new];
    for (NSString *line in self.allLines) {
        BOOL keep = YES;
        if (self.filterControl.selectedSegmentIndex == 1) {
            keep = [line containsString:@"ERROR"] || [line containsString:@"Exception"]
                || [line containsString:@"fatal"];
        } else if (self.filterControl.selectedSegmentIndex == 2) {
            keep = [line containsString:@"WARN"];
        }
        if (keep && needle.length) {
            keep = [line.lowercaseString containsString:needle];
        }
        if (keep) [filtered addObject:line];
    }
    self.visibleLines = filtered;
    [self.tableView reloadData];
    if (self.visibleLines.count) {
        [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:self.visibleLines.count - 1 inSection:0]
                              atScrollPosition:UITableViewScrollPositionBottom animated:NO];
    }
}

#pragma mark - Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.visibleLines.count ?: 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.numberOfLines = 0;
    cell.textLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    if (self.visibleLines.count == 0) {
        cell.textLabel.text = localize(@"ideas.log.empty", nil);
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        return cell;
    }
    NSString *line = self.visibleLines[indexPath.row];
    cell.textLabel.text = line;
    if ([line containsString:@"ERROR"] || [line containsString:@"Exception"]) {
        cell.textLabel.textColor = UIColor.systemRedColor;
    } else if ([line containsString:@"WARN"]) {
        cell.textLabel.textColor = UIColor.systemOrangeColor;
    }
    return cell;
}

#pragma mark - Actions

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self applyFilter];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)share {
    NSString *body = [self.visibleLines componentsJoinedByString:@"\n"];
    if (body.length == 0) return;
    NSString *path = [[AMIdeasHome() stringByAppendingPathComponent:@"amethyst-log-filtered"]
        stringByAppendingPathExtension:@"txt"];
    [body writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    UIActivityViewController *activity = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
    activity.popoverPresentationController.sourceView = self.view;
    activity.popoverPresentationController.sourceRect = self.view.bounds;
    [self presentViewController:activity animated:YES completion:nil];
}

@end
