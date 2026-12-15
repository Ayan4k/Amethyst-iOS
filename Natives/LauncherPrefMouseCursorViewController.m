#import "LauncherPrefMouseCursorViewController.h"
#import "LauncherPreferences.h"
#import "VirtualMouseCursor.h"
#import "utils.h"

@interface LauncherPrefMouseCursorViewController () <UIImagePickerControllerDelegate, UINavigationControllerDelegate>
@property(nonatomic) UIImageView *previewImageView;
@property(nonatomic) UILabel *sizeLabel;
@end

@implementation LauncherPrefMouseCursorViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) self.title = localize(@"preference.title.mouse_cursor", nil);
    return self;
}

- (NSArray<NSString *> *)shapes { return @[@"arrow", @"dot", @"cross", @"custom"]; }

- (void)refreshPreview {
    self.previewImageView.image = [VirtualMouseCursor currentCursorImage];
    CGSize size = [VirtualMouseCursor currentCursorSize];
    [self.previewImageView removeConstraints:self.previewImageView.constraints];
    [NSLayoutConstraint activateConstraints:@[
        [self.previewImageView.widthAnchor constraintEqualToConstant:size.width],
        [self.previewImageView.heightAnchor constraintEqualToConstant:size.height],
    ]];
    self.sizeLabel.text = [NSString stringWithFormat:@"%d%%", (int)getPrefFloat(@"control.mouse_scale")];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 5; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 1; // preview
        case 1: return [self shapes].count;
        case 2: return [VirtualMouseCursor colorNames].count;
        case 3: return 1; // size slider
        default: return 2; // choose / remove custom image
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return localize(@"mouse_cursor.preview", nil);
        case 1: return localize(@"mouse_cursor.shape", nil);
        case 2: return localize(@"mouse_cursor.color", nil);
        case 3: return localize(@"preference.title.mouse_scale", nil);
        default: return localize(@"mouse_cursor.custom_image", nil);
    }
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 0 ? 120 : UITableViewAutomaticDimension;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    if (indexPath.section == 0) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.backgroundColor = UIColor.secondarySystemBackgroundColor;
        self.previewImageView = [UIImageView new];
        self.previewImageView.contentMode = UIViewContentModeScaleAspectFit;
        self.previewImageView.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.contentView addSubview:self.previewImageView];
        [NSLayoutConstraint activateConstraints:@[
            [self.previewImageView.centerXAnchor constraintEqualToAnchor:cell.contentView.centerXAnchor],
            [self.previewImageView.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        ]];
        [self refreshPreview];
        return cell;
    }
    if (indexPath.section == 1) {
        NSString *shape = [self shapes][indexPath.row];
        cell.textLabel.text = localize([@"mouse_cursor.shape." stringByAppendingString:shape], nil);
        cell.accessoryType = [[VirtualMouseCursor currentShape] isEqual:shape] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        if ([shape isEqual:@"custom"] && ![VirtualMouseCursor hasCustomImage]) {
            cell.detailTextLabel.text = localize(@"mouse_cursor.no_image", nil);
        }
        return cell;
    }
    if (indexPath.section == 2) {
        NSString *name = [VirtualMouseCursor colorNames][indexPath.row];
        cell.textLabel.text = localize([@"mouse_cursor.color." stringByAppendingString:name], nil);
        cell.accessoryType = [[VirtualMouseCursor currentColorName] isEqual:name] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
        cell.imageView.image = [[UIImage systemImageNamed:@"circle.fill" withConfiguration:config] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        cell.imageView.tintColor = [VirtualMouseCursor colorNamed:name];
        return cell;
    }
    if (indexPath.section == 3) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISlider *slider = [UISlider new];
        slider.minimumValue = 25;
        slider.maximumValue = 300;
        slider.value = getPrefFloat(@"control.mouse_scale");
        slider.translatesAutoresizingMaskIntoConstraints = NO;
        [slider addTarget:self action:@selector(sizeChanged:) forControlEvents:UIControlEventValueChanged];
        self.sizeLabel = [UILabel new];
        self.sizeLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        self.sizeLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.contentView addSubview:slider];
        [cell.contentView addSubview:self.sizeLabel];
        UILayoutGuide *margins = cell.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [slider.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
            [slider.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
            [self.sizeLabel.leadingAnchor constraintEqualToAnchor:slider.trailingAnchor constant:12],
            [self.sizeLabel.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
            [self.sizeLabel.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
            [self.sizeLabel.widthAnchor constraintEqualToConstant:52],
        ]];
        self.sizeLabel.text = [NSString stringWithFormat:@"%d%%", (int)slider.value];
        return cell;
    }
    if (indexPath.row == 0) {
        cell.textLabel.text = localize(@"mouse_cursor.choose_image", nil);
        cell.textLabel.textColor = self.view.tintColor;
        cell.imageView.image = [UIImage systemImageNamed:@"photo"];
    } else {
        cell.textLabel.text = localize(@"mouse_cursor.remove_image", nil);
        BOOL hasImage = [VirtualMouseCursor hasCustomImage];
        cell.textLabel.textColor = hasImage ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
        cell.imageView.image = [UIImage systemImageNamed:@"trash"];
        cell.imageView.tintColor = cell.textLabel.textColor;
        cell.userInteractionEnabled = hasImage;
    }
    return cell;
}

- (void)sizeChanged:(UISlider *)slider {
    setPrefFloat(@"control.mouse_scale", (int)slider.value);
    [self refreshPreview];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        NSString *shape = [self shapes][indexPath.row];
        if ([shape isEqual:@"custom"] && ![VirtualMouseCursor hasCustomImage]) {
            [self chooseCustomImage];
            return;
        }
        setPrefObject(@"control.mouse_cursor", shape);
        NSLog(@"[Amethyst] Virtual mouse cursor shape: %@", shape);
        [tableView reloadData];
    } else if (indexPath.section == 2) {
        NSString *name = [VirtualMouseCursor colorNames][indexPath.row];
        setPrefObject(@"control.mouse_cursor_color", name);
        NSLog(@"[Amethyst] Virtual mouse cursor color: %@", name);
        [tableView reloadData];
    } else if (indexPath.section == 4 && indexPath.row == 0) {
        [self chooseCustomImage];
    } else if (indexPath.section == 4 && indexPath.row == 1) {
        [VirtualMouseCursor removeCustomImage];
        [tableView reloadData];
    }
}

- (void)chooseCustomImage {
    UIImagePickerController *picker = [UIImagePickerController new];
    picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    picker.allowsEditing = YES;
    picker.delegate = self;
    picker.popoverPresentationController.sourceView = self.view;
    picker.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    UIImage *image = info[UIImagePickerControllerEditedImage] ?: info[UIImagePickerControllerOriginalImage];
    [picker dismissViewControllerAnimated:YES completion:^{
        if (!image) return;
        NSError *error;
        if (![VirtualMouseCursor saveCustomImage:image error:&error]) {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"Error", nil) message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil) style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            return;
        }
        [self.tableView reloadData];
    }];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

@end
