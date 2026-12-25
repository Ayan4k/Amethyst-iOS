#pragma once

#import <UIKit/UIKit.h>
#include <stdbool.h>
#include <stdint.h>
#import "RenderSurfaceGeometry.h"

// Implemented in VulkanSurface.swift via @_cdecl with Swift Bool, so the
// C type is bool, not BOOL. This header is not in the bridging header
// (the Swift definitions have the same names); it is for C callers.
void AMConfigureVulkanSurface(bool enabled);
bool AMUsesVulkanSurfaceGeometry(void);
void AMUpdateVulkanSurfaceGeometry(UIView * _Nullable view);
void AMClearVulkanWindow(uintptr_t window);

bool AMReadVulkanGeometry(RenderSurfaceGeometry * _Nonnull geometry);
