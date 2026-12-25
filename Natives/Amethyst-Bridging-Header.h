// Amethyst-Bridging-Header.h
// Exposes the remaining Objective-C core to the Swift module.
// Do NOT import headers of converted classes here (AppDelegate.h,
// SurfaceViewController.h, PLProfiles.h, JavaLauncher.h, UIKit+hook.h,
// jit/*.h, installer/modpack/*.h, input/*.h, ...): those classes now
// live in Swift with the same @objc names, and importing their old
// interfaces would duplicate them. utils.h/environ.h declarations stay:
// utils.swift, main.swift and main_hook.swift provide those exact C
// symbols via @_cdecl, and Swift callers use the imported declarations.
#ifndef Amethyst_Bridging_Header_h
#define Amethyst_Bridging_Header_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

// LauncherPreferences / PLBackupManager / LauncherWorldsHistory are
// Swift now (same @objc names); the LauncherPreferences C API
// declarations live in SwiftInterop.h for remaining ObjC callers.

// Input / surface headers that stayed Objective-C/C
#import "sdl3_hook.h"
#import "ctxbridges/vk_bridge.h"
#import "FPSImprovements.h"
#import "GameRefreshRate.h"
#import "renderer_info.h"
#import "ctxbridges/vk_preflight.h"
#import "glfw_keycodes.h"
#import "TouchContacts.h"
#import "RenderSurfaceGeometry.h"

// AFNetworking/UnzipKit/DBNumberedSlider/NRFileManager/HostManagerBridge
// are our Swift replacements now (same class names), no imports needed.

// External

// utils.h pulls in jni.h and redefines NSLog as a macro. Swift must not
// see that macro, so undefine it right after the import.
#import "environ.h"
#import "utils.h"
#undef NSLog

#import "SwiftInterop.h"

#endif
