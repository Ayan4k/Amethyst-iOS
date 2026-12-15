#import "VirtualMouseCursor.h"
#import "LauncherPreferences.h"

@implementation VirtualMouseCursor

+ (NSString *)currentShape {
    NSString *shape = getPrefObject(@"control.mouse_cursor");
    if ([shape isEqual:@"dot"] || [shape isEqual:@"cross"] || [shape isEqual:@"custom"]) return shape;
    return @"arrow";
}

+ (NSArray<NSString *> *)colorNames {
    return @[@"white", @"black", @"red", @"orange", @"yellow", @"green", @"blue", @"purple", @"pink"];
}

+ (UIColor *)colorNamed:(NSString *)name {
    NSDictionary *colors = @{
        @"white": UIColor.whiteColor,
        @"black": UIColor.blackColor,
        @"red": UIColor.systemRedColor,
        @"orange": UIColor.systemOrangeColor,
        @"yellow": UIColor.systemYellowColor,
        @"green": UIColor.systemGreenColor,
        @"blue": UIColor.systemBlueColor,
        @"purple": UIColor.systemPurpleColor,
        @"pink": UIColor.systemPinkColor,
    };
    return colors[name] ?: UIColor.whiteColor;
}

+ (NSString *)currentColorName {
    NSString *name = getPrefObject(@"control.mouse_cursor_color");
    return [[self colorNames] containsObject:name] ? name : @"white";
}

+ (UIColor *)currentColor {
    return [self colorNamed:[self currentColorName]];
}

+ (CGSize)baseSizeForShape:(NSString *)shape {
    if ([shape isEqual:@"dot"]) return CGSizeMake(18, 18);
    if ([shape isEqual:@"cross"]) return CGSizeMake(24, 24);
    if ([shape isEqual:@"custom"]) return CGSizeMake(27, 27);
    return CGSizeMake(18, 27);
}

+ (CGSize)currentCursorSize {
    CGFloat scale = getPrefFloat(@"control.mouse_scale") / 100.0;
    if (scale <= 0) scale = 1;
    CGSize base = [self baseSizeForShape:[self currentShape]];
    return CGSizeMake(base.width * scale, base.height * scale);
}

+ (void)applyCurrentCursorToImageView:(UIImageView *)imageView {
    imageView.contentMode = UIViewContentModeScaleAspectFit;
    imageView.image = [self currentCursorImage];
    if ([[self currentShape] isEqual:@"arrow"]) {
        imageView.layer.transform = CATransform3DIdentity;
    } else {
        CGSize size = [self currentCursorSize];
        imageView.layer.transform = CATransform3DMakeTranslation(-size.width / 2, -size.height / 2, 0);
    }
}

+ (NSString *)customImagePath {
    const char *home = getenv("AME_HOME");
    NSString *base = home ? @(home) : NSTemporaryDirectory();
    return [base stringByAppendingPathComponent:@"virtual_mouse_cursor.png"];
}

+ (BOOL)hasCustomImage {
    return [NSFileManager.defaultManager fileExistsAtPath:[self customImagePath]];
}

+ (BOOL)saveCustomImage:(UIImage *)image error:(NSError **)error {
    NSData *data = UIImagePNGRepresentation(image);
    if (!data.length) {
        if (error) *error = [NSError errorWithDomain:@"VirtualMouseCursor" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Could not encode the selected image as PNG."}];
        return NO;
    }
    if (![data writeToFile:[self customImagePath] options:NSDataWritingAtomic error:error]) return NO;
    setPrefObject(@"control.mouse_cursor", @"custom");
    NSLog(@"[Amethyst] Virtual mouse custom cursor saved: %@", [self customImagePath]);
    return YES;
}

+ (void)removeCustomImage {
    [NSFileManager.defaultManager removeItemAtPath:[self customImagePath] error:nil];
    if ([[self currentShape] isEqual:@"custom"]) setPrefObject(@"control.mouse_cursor", @"arrow");
    NSLog(@"[Amethyst] Virtual mouse custom cursor removed");
}

+ (UIImage *)currentCursorImage {
    NSString *shape = [self currentShape];
    if ([shape isEqual:@"custom"]) {
        UIImage *custom = [UIImage imageWithContentsOfFile:[self customImagePath]];
        if (custom) return custom;
        shape = @"arrow"; // selected custom image is gone; never show nothing
    }

    UIColor *color = [self currentColor];
    // Outline in the opposite tone so the cursor stays visible on any scene.
    UIColor *outline = [[self currentColorName] isEqual:@"black"] ? UIColor.whiteColor : UIColor.blackColor;
    CGSize size = [self baseSizeForShape:shape];
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    format.scale = 3;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef ctx = context.CGContext;
        if ([shape isEqual:@"dot"]) {
            CGRect rect = CGRectInset(CGRectMake(0, 0, size.width, size.height), 2, 2);
            [color setFill];
            [outline setStroke];
            CGContextSetLineWidth(ctx, 2);
            CGContextFillEllipseInRect(ctx, rect);
            CGContextStrokeEllipseInRect(ctx, rect);
        } else if ([shape isEqual:@"cross"]) {
            CGFloat midX = size.width / 2, midY = size.height / 2, gap = 3;
            CGContextSetLineCap(ctx, kCGLineCapRound);
            for (int pass = 0; pass < 2; pass++) {
                [(pass == 0 ? outline : color) setStroke];
                CGContextSetLineWidth(ctx, pass == 0 ? 5 : 2.5);
                CGContextBeginPath(ctx);
                CGContextMoveToPoint(ctx, midX, 1);
                CGContextAddLineToPoint(ctx, midX, midY - gap);
                CGContextMoveToPoint(ctx, midX, midY + gap);
                CGContextAddLineToPoint(ctx, midX, size.height - 1);
                CGContextMoveToPoint(ctx, 1, midY);
                CGContextAddLineToPoint(ctx, midX - gap, midY);
                CGContextMoveToPoint(ctx, midX + gap, midY);
                CGContextAddLineToPoint(ctx, size.width - 1, midY);
                CGContextStrokePath(ctx);
            }
        } else {
            // Classic arrow, tip at the top-left origin (the hotspot).
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:CGPointMake(1, 1)];
            [path addLineToPoint:CGPointMake(1, size.height - 2)];
            [path addLineToPoint:CGPointMake(size.width * 0.38, size.height * 0.72)];
            [path addLineToPoint:CGPointMake(size.width * 0.58, size.height - 1)];
            [path addLineToPoint:CGPointMake(size.width * 0.78, size.height * 0.92)];
            [path addLineToPoint:CGPointMake(size.width * 0.58, size.height * 0.62)];
            [path addLineToPoint:CGPointMake(size.width - 1, size.height * 0.62)];
            [path closePath];
            path.lineJoinStyle = kCGLineJoinRound;
            [color setFill];
            [path fill];
            [outline setStroke];
            path.lineWidth = 1.5;
            [path stroke];
        }
    }];
}

@end
