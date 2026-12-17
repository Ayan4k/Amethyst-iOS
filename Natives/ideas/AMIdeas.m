#import "AMIdeas.h"

#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "utils.h"

#pragma mark - Paths

NSString *AMIdeasHome(void) {
    const char *home = getenv("AME_HOME");
    return home ? @(home) : @"";
}

NSString *AMIdeasInstancesRoot(void) {
    return [AMIdeasHome() stringByAppendingPathComponent:@"instances"];
}

NSString *AMIdeasInstanceDir(NSString *name) {
    if (name.length == 0) return nil;
    return [AMIdeasInstancesRoot() stringByAppendingPathComponent:name];
}

NSString *AMIdeasCurrentInstanceDir(void) {
    const char *dir = getenv("GAME_DIR");
    if (dir && *dir) return @(dir);
    NSString *name = getPrefObject(@"general.game_directory");
    if (name.length == 0) return nil;
    return AMIdeasInstanceDir(name);
}

NSArray<NSString *> *AMIdeasInstanceNames(void) {
    NSMutableArray<NSString *> *names = [NSMutableArray new];
    NSString *root = AMIdeasInstancesRoot();
    for (NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil]) {
        if ([entry hasPrefix:@"."]) continue;
        BOOL isDir = NO;
        NSString *path = [root stringByAppendingPathComponent:entry];
        if ([NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] && isDir) {
            [names addObject:entry];
        }
    }
    [names sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    return names;
}

BOOL AMIdeasEnsureDirectory(NSString *path) {
    if (path.length == 0) return NO;
    return [NSFileManager.defaultManager createDirectoryAtPath:path
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
}

NSString *AMIdeasHumanBytes(unsigned long long bytes) {
    NSArray<NSString *> *units = @[@"B", @"KB", @"MB", @"GB", @"TB"];
    double value = (double)bytes;
    NSUInteger unit = 0;
    while (value >= 1024.0 && unit + 1 < units.count) {
        value /= 1024.0;
        unit++;
    }
    if (unit == 0) {
        return [NSString stringWithFormat:@"%llu B", bytes];
    }
    return [NSString stringWithFormat:@"%.1f %@", value, units[unit]];
}

NSString *AMIdeasTimestamp(void) {
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"yyyy-MM-dd HH:mm";
    });
    return [formatter stringFromDate:NSDate.date];
}

#pragma mark - JSON

NSMutableDictionary *AMIdeasReadJSON(NSString *path) {
    if (path.length == 0) return nil;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [object isKindOfClass:NSMutableDictionary.class] ? object : nil;
}

BOOL AMIdeasWriteJSON(NSDictionary *dict, NSString *path) {
    if (!dict || path.length == 0) return NO;
    if (![NSJSONSerialization isValidJSONObject:dict]) return NO;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict
                                                  options:NSJSONWritingPrettyPrinted
                                                    error:nil];
    if (!data) return NO;
    AMIdeasEnsureDirectory(path.stringByDeletingLastPathComponent);
    return [data writeToFile:path atomically:YES];
}

#pragma mark - Instance sidecar

static NSString *const kInstanceMetaFile = @"amethyst_instance.json";

NSMutableDictionary *AMIdeasInstanceMeta(NSString *instanceDir) {
    if (instanceDir.length == 0) return [NSMutableDictionary new];
    NSString *path = [instanceDir stringByAppendingPathComponent:kInstanceMetaFile];
    NSMutableDictionary *meta = AMIdeasReadJSON(path);
    return meta ?: [NSMutableDictionary new];
}

void AMIdeasSetInstanceMeta(NSString *instanceDir, NSString *key, id value) {
    if (instanceDir.length == 0 || key.length == 0) return;
    NSMutableDictionary *meta = AMIdeasInstanceMeta(instanceDir);
    if (value) {
        meta[key] = value;
    } else {
        [meta removeObjectForKey:key];
    }
    AMIdeasWriteJSON(meta, [instanceDir stringByAppendingPathComponent:kInstanceMetaFile]);
}

#pragma mark - Mod files

BOOL AMIdeasModFileEnabled(NSString *fileName) {
    return ![fileName.lowercaseString hasSuffix:@".disabled"];
}

NSString *AMIdeasSetModFileEnabled(NSString *path, BOOL enabled, NSError **error) {
    NSString *name = path.lastPathComponent;
    BOOL isEnabled = AMIdeasModFileEnabled(name);
    if (isEnabled == enabled) return path;
    NSString *dest;
    if (enabled) {
        dest = [path stringByDeletingPathExtension];
    } else {
        dest = [path stringByAppendingPathExtension:@"disabled"];
    }
    if ([NSFileManager.defaultManager moveItemAtPath:path toPath:dest error:error]) {
        return dest;
    }
    return nil;
}

#pragma mark - Toast

@interface AMIdeasToastView : UIView
@property(nonatomic) UILabel *messageLabel;
@property(nonatomic) UIButton *actionButton;
@property(nonatomic, copy) void (^actionBlock)(void);
@property(nonatomic) UIView *card;
- (void)dismissAnimated;
@end

@implementation AMIdeasToastView

- (instancetype)initWithMessage:(NSString *)message actionTitle:(NSString *)actionTitle {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    self.card = [UIView new];
    self.card.translatesAutoresizingMaskIntoConstraints = NO;
    self.card.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:0.18 alpha:0.97]
            : [UIColor colorWithWhite:0.12 alpha:0.94];
    }];
    self.card.layer.cornerRadius = 16;
    self.card.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:self.card];

    self.messageLabel = [UILabel new];
    self.messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.messageLabel.text = message;
    self.messageLabel.textColor = UIColor.whiteColor;
    self.messageLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    self.messageLabel.numberOfLines = 0;
    [self.card addSubview:self.messageLabel];

    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithArray:@[
        [self.card.topAnchor constraintEqualToAnchor:self.topAnchor],
        [self.card.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [self.card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [self.card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [self.messageLabel.topAnchor constraintEqualToAnchor:self.card.topAnchor constant:12],
        [self.messageLabel.leadingAnchor constraintEqualToAnchor:self.card.leadingAnchor constant:16],
        [self.messageLabel.bottomAnchor constraintEqualToAnchor:self.card.bottomAnchor constant:-12],
    ]];

    if (actionTitle.length > 0) {
        self.actionButton = [UIButton buttonWithType:UIButtonTypeSystem];
        self.actionButton.translatesAutoresizingMaskIntoConstraints = NO;
        [self.actionButton setTitle:actionTitle forState:UIControlStateNormal];
        self.actionButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        [self.actionButton addTarget:self action:@selector(handleAction) forControlEvents:UIControlEventTouchUpInside];
        [self.card addSubview:self.actionButton];
        [constraints addObjectsFromArray:@[
            [self.actionButton.leadingAnchor constraintEqualToAnchor:self.messageLabel.trailingAnchor constant:12],
            [self.actionButton.trailingAnchor constraintEqualToAnchor:self.card.trailingAnchor constant:-16],
            [self.actionButton.centerYAnchor constraintEqualToAnchor:self.card.centerYAnchor],
        ]];
    } else {
        [constraints addObject:[self.messageLabel.trailingAnchor constraintEqualToAnchor:self.card.trailingAnchor constant:-16]];
    }

    [NSLayoutConstraint activateConstraints:constraints];
    return self;
}

- (void)handleAction {
    void (^block)(void) = self.actionBlock;
    [self dismissAnimated];
    if (block) block();
}

- (void)dismissAnimated {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [UIView animateWithDuration:0.22 animations:^{
        self.alpha = 0;
        self.transform = CGAffineTransformMakeTranslation(0, 12);
    } completion:^(BOOL finished) {
        [self removeFromSuperview];
    }];
}

@end

UIViewController *AMIdeasTopViewController(void) {
    UIWindow *keyWindow = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) {
                keyWindow = window;
                break;
            }
        }
        if (keyWindow) break;
    }
    if (!keyWindow) {
        keyWindow = UIApplication.sharedApplication.windows.firstObject;
    }
    UIViewController *controller = keyWindow.rootViewController;
    while (controller.presentedViewController) {
        controller = controller.presentedViewController;
    }
    return controller;
}

void AMIdeasShowToast(NSString *message, NSString *actionTitle, void (^action)(void)) {
    if (message.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *presenter = AMIdeasTopViewController();
        UIView *host = presenter.view ?: nil;
        if (!host) return;

        // Replace a toast that is still on screen instead of stacking them.
        for (UIView *subview in host.subviews) {
            if ([subview isKindOfClass:AMIdeasToastView.class]) {
                [subview removeFromSuperview];
            }
        }

        AMIdeasToastView *toast = [[AMIdeasToastView alloc] initWithMessage:message actionTitle:actionTitle];
        toast.actionBlock = action;
        toast.translatesAutoresizingMaskIntoConstraints = NO;
        toast.alpha = 0;
        toast.transform = CGAffineTransformMakeTranslation(0, 12);
        [host addSubview:toast];

        UILayoutGuide *safe = host.safeAreaLayoutGuide;
        [NSLayoutConstraint activateConstraints:@[
            [toast.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
            [toast.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
            [toast.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
        ]];

        [UIView animateWithDuration:0.24 animations:^{
            toast.alpha = 1;
            toast.transform = CGAffineTransformIdentity;
        }];
        [toast performSelector:@selector(dismissAnimated) withObject:nil afterDelay:(actionTitle.length > 0 ? 6.0 : 3.5)];
    });
}
