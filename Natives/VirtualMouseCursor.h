#import <UIKit/UIKit.h>

// Shared rendering for the virtual mouse cursor, used by the game surface,
// the Java GUI surface and the Settings preview so all three always show
// exactly the cursor the user picked.
//
// Preferences (control section):
//   mouse_cursor       arrow | dot | cross | custom
//   mouse_cursor_color white | black | red | orange | yellow | green |
//                      blue | purple | pink
//   mouse_scale        existing size slider, percent (25-300)
// A custom image lives at $AME_HOME/virtual_mouse_cursor.png.
@interface VirtualMouseCursor : NSObject

+ (NSString *)currentShape;
+ (NSString *)currentColorName;
+ (UIColor *)currentColor;
+ (NSArray<NSString *> *)colorNames;
+ (UIColor *)colorNamed:(NSString *)name;

// Rendered at the current shape/color, sized for currentCursorSize.
+ (UIImage *)currentCursorImage;
// Base size for the current shape multiplied by control.mouse_scale.
+ (CGSize)currentCursorSize;
// Sets image and hotspot alignment: arrow tip at the frame origin,
// dot/cross/custom centered on it.
+ (void)applyCurrentCursorToImageView:(UIImageView *)imageView;

+ (NSString *)customImagePath;
+ (BOOL)hasCustomImage;
// Saves the image as the custom cursor and selects the custom shape.
+ (BOOL)saveCustomImage:(UIImage *)image error:(NSError **)error;
// Deletes the custom image and falls back to the arrow shape.
+ (void)removeCustomImage;

@end
