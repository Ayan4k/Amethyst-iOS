// Amethyst-Bridging-Header.h
// Exposes the remaining Objective-C core to the Swift module.
// Do NOT import headers of converted classes here (AppDelegate.h,
// SurfaceViewController.h, PLProfiles.h, JavaLauncher.h, jit/*.h,
// installer/modpack/*.h, input/*.h, authenticator/BaseAuthenticator.h,
// ios_uikit_bridge.h, VulkanSurface.h, ...): those classes/functions now
// live in Swift with the same @objc/@_cdecl names, and importing their
// old interfaces would duplicate them. utils.h/environ.h declarations
// stay: utils.swift, main.swift and main_hook.swift provide those exact
// C symbols via @_cdecl under different Swift names, and Swift callers
// use the imported declarations. UIKit+hook.h stays too, slimmed to the
// private UIKit declarations only (see that header).
#ifndef Amethyst_Bridging_Header_h
#define Amethyst_Bridging_Header_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

// LauncherPreferences / PLBackupManager / LauncherWorldsHistory are
// Swift now (same @objc/@_cdecl names); no declarations for them here
// or in SwiftInterop.h (see the note at the end of SwiftInterop.h).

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

#import "UIKit+hook.h"
#import <lzma.h>
#import "SwiftInterop.h"

#endif
