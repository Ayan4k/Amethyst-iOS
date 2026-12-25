#import <UIKit/UIKit.h>
#include <stdbool.h>

// Private UIKit declarations only. This header IS imported by the
// bridging header (Swift callers use _setActiveUserInterfaceIdiom:,
// buildVersion, _imageWithSize:, UIBarButtonItem view,
// _uiktest_labelsWithState:, _UISolariumEnabled and the presentation
// notification below), so it must not redeclare the categories Swift
// implements in UIKit+hook.swift (UIDevice completeOSVersion,
// UIImageView isSizeFixed, UIImage hook_imageWithSize:, UIBarButtonItem
// buttonGlassView, UIWindow mainWindow/externalWindow): a bridging
// category declaration of the same name collides with the Swift
// extension and makes every use ambiguous.

#define realUIIdiom UIDevice.currentDevice.userInterfaceIdiom
// Private UIKit notification. This header is in the bridging header,
// so Swift imports this as a Notification.Name constant of the same
// name (UIKit+hook.swift uses it directly).
extern NSNotificationName const UIPresentationControllerPresentationTransitionWillBeginNotification;

// private functions
extern bool _UISolariumEnabled(void) __attribute__((weak_import));

@interface UIBarButtonItem(private)
- (UIView *)view;
@end

@interface UIContextMenuInteraction(private)
- (void)_presentMenuAtLocation:(CGPoint)location;
@end
@interface _UIContextMenuStyle : NSObject <NSCopying>
@property(nonatomic) NSInteger preferredLayout;
+ (instancetype)defaultStyle;
@end

@interface UIDevice(private)
- (NSString *)buildVersion;
- (void)_setActiveUserInterfaceIdiom:(NSInteger)idiom;
@end

@interface UIImage(private)
- (UIImage *)_imageWithSize:(CGSize)size;
@end

@interface UIScreen(private)
- (void)_setUserInterfaceIdiom:(NSInteger)idiom;
@end

@interface UISegmentedControl(private)
- (NSArray *)_uiktest_labelsWithState:(NSUInteger)state;
@end

@interface UITextField(private)
@property(assign, nonatomic) NSInteger nonEditingLinebreakMode;
@end

@protocol _UIPointerInteractionDriver<NSObject>
@property (assign, nonatomic) UIView *view;
@end

@interface UIPointerInteraction(private)
- (NSArray <id<_UIPointerInteractionDriver>> *)drivers;
- (id<_UIPointerInteractionDriver>)driver;
@end

@interface UIPopoverPresentationController(private)
- (BOOL)_isDismissing;
@end
