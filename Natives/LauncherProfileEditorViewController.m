#import <PhotosUI/PhotosUI.h>
#import "LauncherNavigationController.h"
#import "LauncherPreferences.h"
#import "LauncherProfileEditorViewController.h"
#import "MinecraftResourceUtils.h"
#import "PickTextField.h"
#import "PLProfiles.h"
#import "UIKit+hook.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

@interface ProfileIconPickerCell : UICollectionViewCell
@property(nonatomic) UIImageView *iconView;
@property(nonatomic) UILabel *titleLabel;
@property(nonatomic) UIImageView *checkView;
@end

@implementation ProfileIconPickerCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        self.layer.cornerRadius = 12;
        self.clipsToBounds = YES;
        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.clipsToBounds = YES;
        _iconView.layer.cornerRadius = 8;
        [self.contentView addSubview:_iconView];
        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        _titleLabel.textAlignment = NSTextAlignmentCenter;
        _titleLabel.numberOfLines = 2;
        [self.contentView addSubview:_titleLabel];
        _checkView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.circle.fill"]];
        _checkView.tintColor = [UIColor systemBlueColor];
        _checkView.hidden = YES;
        [self.contentView addSubview:_checkView];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.contentView.bounds.size.width;
    CGFloat height = self.contentView.bounds.size.height;
    if (width > 180) {
        self.iconView.frame = CGRectMake(14, (height - 40) / 2.0, 40, 40);
        self.titleLabel.frame = CGRectMake(66, 6, width - 112, height - 12);
        self.titleLabel.textAlignment = NSTextAlignmentLeft;
    } else {
        CGFloat iconSize = MIN(width - 24, height - 48);
        self.iconView.frame = CGRectMake((width - iconSize) / 2.0, 10, iconSize, iconSize);
        self.titleLabel.frame = CGRectMake(4, CGRectGetMaxY(self.iconView.frame) + 4, width - 8, 34);
        self.titleLabel.textAlignment = NSTextAlignmentCenter;
    }
    self.checkView.frame = CGRectMake(width - 34, (height - 24) / 2.0, 24, 24);
    if (width <= 180) {
        self.checkView.frame = CGRectMake(width - 30, 6, 24, 24);
    }
}
@end

@interface ProfileIconPickerHeader : UICollectionReusableView
@property(nonatomic) UILabel *titleLabel;
@end

@implementation ProfileIconPickerHeader
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _titleLabel = [[UILabel alloc] initWithFrame:self.bounds];
        _titleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        _titleLabel.textColor = [UIColor secondaryLabelColor];
        [self addSubview:_titleLabel];
    }
    return self;
}
@end

@interface ProfileIconPickerViewController : UICollectionViewController <PHPickerViewControllerDelegate>
@property(nonatomic, copy) NSString *currentIcon;
@property(nonatomic, copy) void (^selectionHandler)(NSString * _Nullable icon);
@end

@implementation ProfileIconPickerViewController

- (instancetype)init {
    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.minimumInteritemSpacing = 12;
    layout.minimumLineSpacing = 12;
    layout.sectionInset = UIEdgeInsetsMake(8, 16, 20, 16);
    self = [super initWithCollectionViewLayout:layout];
    if (self) {
        self.title = localize(@"Profile icon", nil);
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.collectionView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    [self.collectionView registerClass:ProfileIconPickerCell.class forCellWithReuseIdentifier:@"ProfileIconCell"];
    [self.collectionView registerClass:ProfileIconPickerHeader.class
            forSupplementaryViewOfKind:UICollectionElementKindSectionHeader
                   withReuseIdentifier:@"ProfileIconHeader"];
}

- (NSInteger)numberOfSectionsInCollectionView:(UICollectionView *)collectionView {
    return 2;
}

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return section == 0 ? 2 : PLProfiles.builtinProfileIcons.count;
}

- (UICollectionReusableView *)collectionView:(UICollectionView *)collectionView
           viewForSupplementaryElementOfKind:(NSString *)kind
                                 atIndexPath:(NSIndexPath *)indexPath {
    ProfileIconPickerHeader *header = [collectionView dequeueReusableSupplementaryViewOfKind:kind
                                                                          withReuseIdentifier:@"ProfileIconHeader"
                                                                                 forIndexPath:indexPath];
    header.titleLabel.text = indexPath.section == 0 ? localize(@"Custom", nil) : localize(@"Built-in icons", nil);
    return header;
}

- (CGSize)collectionView:(UICollectionView *)collectionView
                  layout:(UICollectionViewLayout *)collectionViewLayout
  sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat available = collectionView.bounds.size.width - 32;
    if (indexPath.section == 0) {
        return CGSizeMake(available, 64);
    }
    CGFloat columns = collectionView.bounds.size.width >= 700 ? 6 : 4;
    CGFloat width = floor((available - (columns - 1) * 12) / columns);
    return CGSizeMake(width, width + 48);
}

- (CGSize)collectionView:(UICollectionView *)collectionView
                  layout:(UICollectionViewLayout *)collectionViewLayout
referenceSizeForHeaderInSection:(NSInteger)section {
    return CGSizeMake(collectionView.bounds.size.width, 34);
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    ProfileIconPickerCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"ProfileIconCell" forIndexPath:indexPath];
    cell.checkView.hidden = YES;
    if (indexPath.section == 0) {
        if (indexPath.item == 0) {
            cell.titleLabel.text = localize(@"Choose from Photos", nil);
            cell.iconView.image = [UIImage systemImageNamed:@"photo.on.rectangle"];
            cell.iconView.tintColor = self.view.tintColor;
            cell.checkView.hidden = ![self.currentIcon hasPrefix:@"data:image/"];
        } else {
            cell.titleLabel.text = localize(@"Use Default Icon", nil);
            [PLProfiles loadIconForProfile:@{} intoImageView:cell.iconView size:CGSizeMake(40, 40)];
            cell.checkView.hidden = self.currentIcon.length > 0;
        }
    } else {
        NSDictionary *icon = PLProfiles.builtinProfileIcons[indexPath.item];
        cell.titleLabel.text = localize(icon[@"name"], nil);
        cell.iconView.image = [PLProfiles builtinProfileIconImageForIdentifier:icon[@"id"] size:CGSizeMake(72, 72)];
        NSString *value = [@"builtin:" stringByAppendingString:icon[@"id"]];
        cell.checkView.hidden = ![self.currentIcon isEqualToString:value];
    }
    return cell;
}

- (void)finishWithIcon:(NSString *)icon {
    if (self.selectionHandler) self.selectionHandler(icon);
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [collectionView deselectItemAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        NSDictionary *icon = PLProfiles.builtinProfileIcons[indexPath.item];
        [self finishWithIcon:[@"builtin:" stringByAppendingString:icon[@"id"]]];
        return;
    }
    if (indexPath.item == 1) {
        [self finishWithIcon:nil];
        return;
    }
    PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
    configuration.filter = [PHPickerFilter imagesFilter];
    configuration.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (![provider canLoadObjectOfClass:UIImage.class]) return;
    __weak ProfileIconPickerViewController *weakSelf = self;
    [provider loadObjectOfClass:UIImage.class completionHandler:^(__kindof id<NSItemProviderReading> object, NSError *error) {
        if (![object isKindOfClass:UIImage.class]) return;
        UIImage *source = object;
        CGSize target = CGSizeMake(128, 128);
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target];
        UIImage *cropped = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            CGFloat scale = MAX(target.width / source.size.width, target.height / source.size.height);
            CGSize drawSize = CGSizeMake(source.size.width * scale, source.size.height * scale);
            [source drawInRect:CGRectMake((target.width - drawSize.width) / 2.0,
                                          (target.height - drawSize.height) / 2.0,
                                          drawSize.width, drawSize.height)];
        }];
        NSData *png = UIImagePNGRepresentation(cropped);
        if (!png) return;
        NSString *value = [@"data:image/png;base64," stringByAppendingString:[png base64EncodedStringWithOptions:0]];
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf finishWithIcon:value];
        });
    }];
}

@end

@interface LauncherProfileEditorViewController()<UIPickerViewDataSource, UIPickerViewDelegate>
@property(nonatomic) NSString* oldName;

@property(nonatomic) NSArray<NSDictionary *> *versionList;
@property(nonatomic) PickTextField* versionTextField;
@property(nonatomic) UISegmentedControl* versionTypeControl;
@property(nonatomic) UIPickerView* versionPickerView;
@property(nonatomic) UIToolbar* versionPickerToolbar;
@property(nonatomic) int versionSelectedAt;
- (void)confirmCleanCacheFromCell:(UITableViewCell *)cell;
@end

@implementation LauncherProfileEditorViewController

- (void)viewDidLoad {
    // Setup navigation bar & appearance
    self.title = localize(@"Edit profile", nil);
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(actionDone)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(actionClose)];
    self.navigationController.modalInPresentation = YES;
    self.prefSectionsVisible = YES;

    // Setup preference getter and setter
    __weak LauncherProfileEditorViewController *weakSelf = self;
    self.getPreference = ^id(NSString *section, NSString *key){
        NSString *value = weakSelf.profile[key];
        if ([key isEqualToString:@"playtimeEnabled"] && value.length == 0) {
            // Playtime is on unless the profile explicitly turned it off.
            return @"true";
        }
        if ([key isEqualToString:@"favorite"] && value.length == 0) {
            // Not a favorite unless the profile explicitly says so.
            return @"false";
        }
        if (value.length > 0 || ![weakSelf isPickFieldAtSection:section key:key]) {
            return value;
        } else {
            return @"(default)";
        }
    };
    self.setPreference = ^(NSString *section, NSString *key, NSString *value){
        if ([value isEqualToString:@"(default)"] && [weakSelf isPickFieldAtSection:section key:key]) {
            [weakSelf.profile removeObjectForKey:key];
        } else if (value) {
            weakSelf.profile[key] = value;
        }
    };

    // Obtain all the lists
    self.oldName = self.getPreference(nil, @"name");
    if ([self.oldName length] == 0) {
        self.setPreference(nil, @"name", @"New Profile");
    }
    NSArray *rendererKeys = getRendererKeys(YES);
    NSArray *rendererList = getRendererNames(YES);
    NSArray *touchControlList = [self listFilesAtPath:[NSString stringWithFormat:@"%s/controlmap", getenv("AME_HOME")]];
    NSArray *gamepadControlList = [self listFilesAtPath:[NSString stringWithFormat:@"%s/controlmap/gamepads", getenv("AME_HOME")]];
    NSMutableArray *javaList = [getPrefObject(@"java.java_homes") allKeys].mutableCopy;
    [javaList sortUsingSelector:@selector(compare:)];
    javaList[0] = @"(default)";

    // Setup version picker
    [self setupVersionPicker];
    id typeVersionPicker = ^void(UITableViewCell *cell, NSString *section, NSString *key, NSDictionary *item){
        self.typeTextField(cell, section, key, item);
        PickTextField *textField = (id)cell.accessoryView;
        weakSelf.versionTextField = textField;
        textField.inputAccessoryView = weakSelf.versionPickerToolbar;
        textField.inputView = weakSelf.versionPickerView;
        // Auto pick version type
        if (self.versionList) return;
        if ([MinecraftResourceUtils findVersion:textField.text inList:localVersionList]) {
            self.versionTypeControl.selectedSegmentIndex = 0;
        } else {
            NSDictionary *selected = (id)[MinecraftResourceUtils findVersion:textField.text inList:remoteVersionList];
            if (selected) {
                NSArray *types = @[@"installed", @"release", @"snapshot", @"old_beta", @"old_alpha"];
                NSString *type = selected[@"type"];
                self.versionTypeControl.selectedSegmentIndex = [types indexOfObject:type];
            } else {
                // Version not found
                self.versionTypeControl.selectedSegmentIndex = 0;
            }
        }
        self.versionSelectedAt = -1;
        [self changeVersionType:nil];
    };

    CreateView typeProfileIcon = ^void(UITableViewCell *cell, NSString *section, NSString *key, NSDictionary *item){
        cell.selectionStyle = UITableViewCellSelectionStyleGray;
        UIView *accessory = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 150, 44)];
        UILabel *valueLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 92, 44)];
        valueLabel.textAlignment = NSTextAlignmentRight;
        valueLabel.textColor = [UIColor secondaryLabelColor];
        valueLabel.font = [UIFont systemFontOfSize:15];
        NSString *icon = weakSelf.profile[@"icon"];
        if ([icon hasPrefix:@"builtin:"]) {
            NSString *identifier = [icon substringFromIndex:8];
            valueLabel.text = identifier;
            for (NSDictionary *builtin in PLProfiles.builtinProfileIcons) {
                if ([builtin[@"id"] isEqualToString:identifier]) {
                    valueLabel.text = localize(builtin[@"name"], nil);
                    break;
                }
            }
        } else if ([icon hasPrefix:@"data:image/"]) {
            valueLabel.text = localize(@"Custom", nil);
        } else if (icon.length > 0) {
            valueLabel.text = localize(@"Custom", nil);
        } else {
            valueLabel.text = localize(@"Default", nil);
        }
        [accessory addSubview:valueLabel];
        UIImageView *iconView = [[UIImageView alloc] initWithFrame:CGRectMake(100, 2, 40, 40)];
        [PLProfiles loadIconForProfile:weakSelf.profile intoImageView:iconView size:CGSizeMake(40, 40)];
        [accessory addSubview:iconView];
        cell.accessoryView = accessory;
    };

    // Profile folder size with a mods/worlds/cache breakdown, computed off
    // the main thread so opening the editor never stalls on a big folder.
    CreateView typeProfileStorage = ^void(UITableViewCell *cell, NSString *section, NSString *key, NSDictionary *item){
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UILabel *valueLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 230, 44)];
        valueLabel.textAlignment = NSTextAlignmentRight;
        valueLabel.textColor = [UIColor secondaryLabelColor];
        valueLabel.font = [UIFont systemFontOfSize:12];
        valueLabel.numberOfLines = 2;
        valueLabel.text = localize(@"Calculating…", nil);
        cell.accessoryView = valueLabel;
        NSDictionary *profile = weakSelf.profile.copy;
        __weak UILabel *weakLabel = valueLabel;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_UTILITY, 0), ^{
            NSDictionary<NSString *, NSNumber *> *sizes =
                [PLProfiles.current storageBreakdownForProfile:profile];
            NSString *text = [NSString stringWithFormat:@"%@\n%@ %@ · %@ %@ · %@ %@",
                [PLProfiles formattedSize:sizes[@"total"].unsignedLongLongValue],
                localize(@"Mods", nil),
                [PLProfiles formattedSize:sizes[@"mods"].unsignedLongLongValue],
                localize(@"Worlds", nil),
                [PLProfiles formattedSize:sizes[@"saves"].unsignedLongLongValue],
                localize(@"Cache", nil),
                [PLProfiles formattedSize:sizes[@"cache"].unsignedLongLongValue]];
            dispatch_async(dispatch_get_main_queue(), ^{
                weakLabel.text = text;
            });
        });
    };

    CreateView typeCleanCache = ^void(UITableViewCell *cell, NSString *section, NSString *key, NSDictionary *item){
        cell.selectionStyle = UITableViewCellSelectionStyleGray;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    };

    self.prefContents = @[
        @[
            // General settings
            @{@"key": @"name",
              @"icon": @"tag",
              @"title": @"preference.profile.title.name",
              @"type": self.typeTextField,
              @"placeholder": self.oldName
            },
            @{@"key": @"lastVersionId",
              @"icon": @"archivebox",
              @"title": @"preference.profile.title.version",
              @"type": typeVersionPicker,
              @"placeholder": self.getPreference(nil, @"lastVersionId"),
              @"customClass": PickTextField.class
            },
            @{@"key": @"icon",
              @"icon": @"photo",
              @"title": @"Profile icon",
              @"type": typeProfileIcon
            },
            @{@"key": @"gameDir",
              @"icon": @"folder",
              @"title": @"preference.title.game_directory",
              @"type": self.typeTextField,
              @"placeholder": [NSString stringWithFormat:@". -> /Documents/instances/%@", getPrefObject(@"general.game_directory")]
            },
            // Video and renderer settings
            @{@"key": @"renderer",
              @"icon": @"cpu",
              @"type": self.typePickField,
              @"pickKeys": rendererKeys,
              @"pickList": rendererList
            },
            // Control settings
            @{@"key": @"defaultTouchCtrl",
              @"icon": @"hand.tap",
              @"title": @"preference.profile.title.default_touch_control",
              @"type": self.typePickField,
              @"pickKeys": touchControlList,
              @"pickList": touchControlList
            },
            @{@"key": @"defaultGamepadCtrl",
              @"icon": @"gamecontroller",
              @"title": @"preference.profile.title.default_gamepad_control",
              @"type": self.typePickField,
              @"pickKeys": gamepadControlList,
              @"pickList": gamepadControlList
            },
            // Java tweaks
            @{@"key": @"javaVersion",
              @"icon": @"cube",
              @"title": @"preference.manage_runtime.header.default",
              @"type": self.typePickField,
              @"pickKeys": javaList,
              @"pickList": javaList
            },
            @{@"key": @"javaArgs",
              @"icon": @"slider.vertical.3",
              @"title": @"preference.title.java_args",
              @"type": self.typeTextField,
              @"placeholder": @"(default)"
            },
            @{@"key": @"playtimeEnabled",
              @"icon": @"clock",
              @"title": @"Playtime",
              @"type": self.typeSwitch,
              @"customSwitchValue": @[@"false", @"true"]
            },
            @{@"key": @"favorite",
              @"icon": @"star",
              @"title": @"Favorite",
              @"type": self.typeSwitch,
              @"customSwitchValue": @[@"false", @"true"]
            },
            @{@"key": @"profileSize",
              @"icon": @"internaldrive",
              @"title": @"Profile size",
              @"type": typeProfileStorage
            },
            @{@"key": @"cleanCache",
              @"icon": @"sparkles",
              @"title": @"Clean cache",
              @"type": typeCleanCache
            }
        ]
    ];

    [super viewDidLoad];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = self.prefContents[indexPath.section][indexPath.row];
    if ([item[@"key"] isEqualToString:@"icon"]) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        ProfileIconPickerViewController *picker = [[ProfileIconPickerViewController alloc] init];
        picker.currentIcon = self.profile[@"icon"];
        __weak LauncherProfileEditorViewController *weakSelf = self;
        picker.selectionHandler = ^(NSString *icon) {
            if (icon.length > 0) {
                weakSelf.profile[@"icon"] = icon;
            } else {
                [weakSelf.profile removeObjectForKey:@"icon"];
            }
            [weakSelf.tableView reloadData];
        };
        [self.navigationController pushViewController:picker animated:YES];
        return;
    }
    if ([item[@"key"] isEqualToString:@"cleanCache"]) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        [self confirmCleanCacheFromCell:[tableView cellForRowAtIndexPath:indexPath]];
        return;
    }
    if ([item[@"key"] isEqualToString:@"profileSize"]) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        return;
    }
    [super tableView:tableView didSelectRowAtIndexPath:indexPath];
}

// Only the whitelist of cache/temp folders inside the profile folder is
// removed (see PLProfiles) -- worlds, mods and settings are never touched.
- (void)confirmCleanCacheFromCell:(UITableViewCell *)cell {
    NSDictionary *profile = self.profile.copy;
    NSString *name = self.profile[@"name"] ?: @"";
    __weak LauncherProfileEditorViewController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_UTILITY, 0), ^{
        unsigned long long cacheSize = [PLProfiles cacheSizeForProfile:profile];
        dispatch_async(dispatch_get_main_queue(), ^{
            LauncherProfileEditorViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            if (cacheSize == 0) {
                UIAlertController *alert = [UIAlertController
                    alertControllerWithTitle:localize(@"Clean cache", nil)
                    message:localize(@"There is no cache to clean for this profile.", nil)
                    preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil)
                    style:UIAlertActionStyleDefault handler:nil]];
                [strongSelf presentViewController:alert animated:YES completion:nil];
                return;
            }
            NSString *message = [NSString stringWithFormat:
                localize(@"Free %@ by deleting cache and temporary files for %@? Worlds, mods and settings are not touched.", nil),
                [PLProfiles formattedSize:cacheSize], name];
            UIAlertController *confirmAlert = [UIAlertController
                alertControllerWithTitle:localize(@"Clean cache", nil) message:message
                preferredStyle:UIAlertControllerStyleActionSheet];
            confirmAlert.popoverPresentationController.sourceView = cell ?: strongSelf.view;
            confirmAlert.popoverPresentationController.sourceRect =
                cell ? cell.bounds : strongSelf.view.bounds;
            [confirmAlert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
                style:UIAlertActionStyleCancel handler:nil]];
            [confirmAlert addAction:[UIAlertAction
                actionWithTitle:localize(@"Clean cache", nil)
                style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
                    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_UTILITY, 0), ^{
                        unsigned long long freed = [PLProfiles cleanCacheForProfile:profile];
                        dispatch_async(dispatch_get_main_queue(), ^{
                            // Refresh the size row with the new numbers.
                            [strongSelf.tableView reloadData];
                            UIAlertController *done = [UIAlertController
                                alertControllerWithTitle:localize(@"Clean cache", nil)
                                message:[NSString stringWithFormat:
                                    localize(@"Freed %@.", nil), [PLProfiles formattedSize:freed]]
                                preferredStyle:UIAlertControllerStyleAlert];
                            [done addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil)
                                style:UIAlertActionStyleDefault handler:nil]];
                            [strongSelf presentViewController:done animated:YES completion:nil];
                        });
                    });
                }]];
            [strongSelf presentViewController:confirmAlert animated:YES completion:nil];
        });
    });
}

- (void)actionClose {
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}

- (void)actionDone {
    // We might be saving without ending editing, so make sure textFieldDidEndEditing is always called
    UITextField *currentTextField = [self performSelector:@selector(_firstResponder)];
    if ([currentTextField isKindOfClass:UITextField.class] && [currentTextField isDescendantOfView:self.tableView]) {
        [self textFieldDidEndEditing:currentTextField];
    }

    if ([self.profile[@"name"] length] == 0 && self.oldName.length > 0) {
        // Return to its old name
        self.profile[@"name"] = self.oldName;
    }

    if ([self.oldName isEqualToString:self.profile[@"name"]]) {
        // Not a rename, directly create/replace
        PLProfiles.current.profiles[self.oldName] = self.profile;
    } else if (!PLProfiles.current.profiles[self.profile[@"name"]]) {
        // A rename, remove then re-add to update its key name
        if (self.oldName.length > 0) {
            [PLProfiles.current.profiles removeObjectForKey:self.oldName];
        }
        PLProfiles.current.profiles[self.profile[@"name"]] = self.profile;
        // Update selected name
        if ([PLProfiles.current.selectedProfileName isEqualToString:self.oldName]) {
            PLProfiles.current.selectedProfileName = self.profile[@"name"];
        }
    } else {
        // Cancel rename since a profile with the same name already exists
        showDialog(localize(@"Error", nil), localize(@"profile.error.name_exists", nil));
        // Skip dismissing this view controller
        return;
    }

    [PLProfiles.current save];
    [self actionClose];

    // Call LauncherProfilesViewController's viewWillAppear
    UINavigationController *navVC = (id) ((UISplitViewController *)self.presentingViewController).viewControllers[1];
    [navVC.viewControllers[0] viewWillAppear:NO];
}

- (BOOL)isPickFieldAtSection:(NSString *)section key:(NSString *)key {
    NSDictionary *pref = [self.prefContents[0] filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"(key == %@)", key]].firstObject;
    return pref[@"type"] == self.typePickField;
}

- (NSArray *)listFilesAtPath:(NSString *)path {
    NSMutableArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:nil].mutableCopy;
    for (int i = 0; i < files.count;) {
        if ([files[i] hasSuffix:@".json"]) {
            i++;
        } else {
            [files removeObjectAtIndex:i];
        }
    }
    [files insertObject:@"(default)" atIndex:0];
    return files;
}

#pragma mark Version picker

- (void)setupVersionPicker {
    self.versionPickerView = [[UIPickerView alloc] init];
    self.versionPickerView.delegate = self;
    self.versionPickerView.dataSource = self;
    self.versionPickerToolbar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 390, 44.0)];
    self.versionTypeControl = [[UISegmentedControl alloc] initWithItems:@[
        localize(@"Installed", nil),
        localize(@"Releases", nil),
        localize(@"Snapshot", nil),
        localize(@"Old-beta", nil),
        localize(@"Old-alpha", nil)
    ]];
    self.versionTypeControl.frame = CGRectMake(0, 0, 390, 44.0);
    self.versionTypeControl.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.versionTypeControl addTarget:self action:@selector(changeVersionType:) forControlEvents:UIControlEventValueChanged];
    // here we go some random private apis I found
    [[self.versionTypeControl _uiktest_labelsWithState:0] makeObjectsPerformSelector:@selector(setNumberOfLines:) withObject:nil];
    [self.versionPickerToolbar addSubview:self.versionTypeControl];
}

- (void)pickerView:(UIPickerView *)pickerView didSelectRow:(NSInteger)row inComponent:(NSInteger)component {
    if (self.versionList.count == 0) {
        self.versionTextField.text = @"";
        return;
    }
    self.versionSelectedAt = row;
    self.versionTextField.text = [self pickerView:pickerView titleForRow:row forComponent:component];
}

- (NSInteger)numberOfComponentsInPickerView:(UIPickerView *)thePickerView {
    return 1;
}

- (NSInteger)pickerView:(UIPickerView *)pickerView numberOfRowsInComponent:(NSInteger)component {
    return self.versionList.count;
}

- (NSString *)pickerView:(UIPickerView *)pickerView titleForRow:(NSInteger)row forComponent:(NSInteger)component {
    if (self.versionList.count <= row) return nil;
    NSObject *object = self.versionList[row];
    if ([object isKindOfClass:[NSString class]]) {
        return (NSString*) object;
    } else {
        return [object valueForKey:@"id"];
    }
}

- (void)versionClosePicker {
    [self.versionTextField endEditing:YES];
    [self pickerView:self.versionPickerView didSelectRow:[self.versionPickerView selectedRowInComponent:0] inComponent:0];
}

- (void)changeVersionType:(UISegmentedControl *)sender {
    NSArray *newVersionList = self.versionList;
    if (sender || !self.versionList) {
        if (self.versionTypeControl.selectedSegmentIndex == 0) {
            // installed
            newVersionList = localVersionList;
        } else {
            NSString *type = @[@"installed", @"release", @"snapshot", @"old_beta", @"old_alpha"][self.versionTypeControl.selectedSegmentIndex];
            newVersionList = [remoteVersionList filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"(type == %@)", type]];
        }
    }

    if (self.versionSelectedAt == -1) {
        NSDictionary *selected = (id)[MinecraftResourceUtils findVersion:self.versionTextField.text inList:newVersionList];
        self.versionSelectedAt = [newVersionList indexOfObject:selected];
    } else {
        // Find the most matching version for this type
        NSObject *lastSelected = nil; 
        if (self.versionList.count > self.versionSelectedAt) {
            lastSelected = self.versionList[self.versionSelectedAt];
        }
        if (lastSelected != nil) {
            NSObject *nearest = [MinecraftResourceUtils findNearestVersion:lastSelected expectedType:self.versionTypeControl.selectedSegmentIndex];
            if (nearest != nil) {
                self.versionSelectedAt = [newVersionList indexOfObject:(id)nearest];
            }
        }
        lastSelected = nil;
        // Get back the currently selected in case none matching version found
        self.versionSelectedAt = MIN(abs(self.versionSelectedAt), newVersionList.count - 1);
    }

    self.versionList = newVersionList;
    [self.versionPickerView reloadAllComponents];
    if (self.versionSelectedAt != -1) {
        [self.versionPickerView selectRow:self.versionSelectedAt inComponent:0 animated:NO];
        [self pickerView:self.versionPickerView didSelectRow:self.versionSelectedAt inComponent:0];
    }
}

@end
