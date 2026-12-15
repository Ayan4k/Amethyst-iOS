#pragma once

#import <UIKit/UIKit.h>
#import "RenderSurfaceGeometry.h"

void AMConfigureVulkanSurface(BOOL enabled);
BOOL AMUsesVulkanSurfaceGeometry(void);
void AMUpdateVulkanSurfaceGeometry(UIView *view);
void AMClearVulkanWindow(uintptr_t window);

BOOL AMReadVulkanGeometry(RenderSurfaceGeometry *geometry);
