#import "GameSurfaceView.h"
#import "VulkanSurface.h"
#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "renderer_info.h"
#import "utils.h"

@interface GameSurfaceView()
@end

@implementation GameSurfaceView

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    self.layer.drawsAsynchronously = YES;
    self.layer.opaque = YES;

    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    AMUpdateVulkanSurfaceGeometry(self);
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    AMUpdateVulkanSurfaceGeometry(self);
}

+ (Class)layerClass {
    if (ame_renderer_from_name([PLProfiles resolveKeyForCurrentProfile:@"renderer"].UTF8String) == AME_RENDERER_ZINK) {
        return CALayer.class;
    } else {
        return CAMetalLayer.class;
    }
}

@end
