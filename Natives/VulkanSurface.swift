//
//  VulkanSurface.swift
//  Amethyst
//
//  Swift conversion of VulkanSurface.h/.m. Same C function symbols
//  (via @_cdecl), JNI entry-point symbols, constants, strings and
//  behaviour; no redesign.
//
//  The bridging header must expose LauncherPreferences.h,
//  RenderSurfaceGeometry.h (the C struct and the static inline
//  AMCalculateRenderGeometry), sdl3_hook.h and utils.h (windowWidth/
//  windowHeight via environ.h, jni.h types). It must NOT import
//  VulkanSurface.h: the five C functions it declares are defined
//  below with @_cdecl, and a bridging declaration of the same name
//  would collide. Remaining Objective-C callers keep importing
//  VulkanSurface.h themselves.
//
//  Differences forced by the language, behaviour kept:
//  - atomic_bool sAllowed/sEnabled become lock-guarded Bools (Swift
//    has no C11 atomics without a package). Reads/writes were
//    acquire/release; the lock is stronger, and no call site nests
//    the enabled check inside the snapshot lock.
//  - VkMetalSurfaceCreateInfoEXT is built as a raw 32-byte buffer
//    with the exact C layout (sType at 0, pNext at 8, flags at 16,
//    pLayer at 24) instead of importing the Mesa Vulkan headers.
//  - VkResult values are the literals from vulkan_core.h:
//    VK_SUCCESS 0, VK_ERROR_INITIALIZATION_FAILED -3,
//    VK_ERROR_EXTENSION_NOT_PRESENT -7,
//    VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT 1000217000.
//

import Darwin
import Foundation
import os
import QuartzCore
import UIKit

private struct SurfaceSnapshot {
    var window: UInt = 0
    var geometry = RenderSurfaceGeometry(logicalWidth: 0, logicalHeight: 0,
                                         screenScale: 0, screenNativeScale: 0,
                                         resolutionScale: 0, layerScale: 0,
                                         pixelWidth: 0, pixelHeight: 0,
                                         surfaceGeneration: 0)
}

private var sAllowed = false
private var sEnabled = false
private var sSnapshotLock = os_unfair_lock()
private var sSnapshot = SurfaceSnapshot()
// The remaining state is owned by the UIKit main thread.
private var sWindow: UInt = 0
private var sGeneration: UInt64 = 0

@objc(AMVulkanDrawableView)
private class AMVulkanDrawableView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
}

private var sDrawableView: AMVulkanDrawableView?
private weak var sSDLWindow: UIWindow?
private var sHasGeometry = false
private var sHighDensity = false
// The Metal performance HUD only sticks when developerHUDProperties is
// (re)set after the layer has a device. MoltenVK assigns the device when
// it creates the swapchain, which is after this file first sizes the
// layer, so remember whether the HUD was applied with a device present
// and retry until it was. Setting the properties before the device
// arrives leaves them non-nil but no HUD on screen (iPad mini log,
// 26.3 Fabric Vulkan: HUD enabled, layer CALayer on the Zink host view,
// nothing shown).
private var sHUDAppliedWithDevice = false
private var sHUDRetryScheduled = false
private var sHUDRetryCount: Int32 = 0
private var sHUDApplyScheduled = false
private var sHUDAppliedDrawableSize = CGSize.zero

private func withSnapshotLock<T>(_ work: () -> T) -> T {
    os_unfair_lock_lock(&sSnapshotLock)
    defer { os_unfair_lock_unlock(&sSnapshotLock) }
    return work()
}

func AMConfigureVulkanSurface(_ enabled: Bool) {
    withSnapshotLock { sAllowed = enabled }
}

func AMUsesVulkanSurfaceGeometry() -> Bool {
    return withSnapshotLock { sEnabled }
}

func AMReadVulkanGeometry(_ geometry: UnsafeMutablePointer<RenderSurfaceGeometry>) -> Bool {
    if !AMUsesVulkanSurfaceGeometry() { return false }
    withSnapshotLock { geometry.pointee = sSnapshot.geometry }
    return geometry.pointee.pixelWidth != 0
}

func AMUpdateVulkanSurfaceGeometry(_ host: UIView?) {
    guard AMUsesVulkanSurfaceGeometry(), sWindow != 0,
          let host = host, let window = host.window else { return }

    let screen = window.screen
    #if os(visionOS)
    let nativeScale = screen.scale
    #else
    let nativeScale = screen.nativeScale
    #endif
    var state = RenderSurfaceGeometry(logicalWidth: 0, logicalHeight: 0,
                                      screenScale: 0, screenNativeScale: 0,
                                      resolutionScale: 0, layerScale: 0,
                                      pixelWidth: 0, pixelHeight: 0,
                                      surfaceGeneration: 0)
    let resolution = Double(getPrefFloat("video.resolution"))
    if !AMCalculateRenderGeometry(host.bounds.size.width, host.bounds.size.height, screen.scale,
                                  nativeScale, resolution / 100.0,
                                  sHighDensity, sGeneration, &state) { return }

    // A temporary zero-size host layout must not zero the Metal layer. Keep the
    // same view and last valid drawable until UIKit provides a usable layout.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if sDrawableView == nil {
        sDrawableView = AMVulkanDrawableView(frame: host.bounds)
        sDrawableView?.isUserInteractionEnabled = false
        sDrawableView?.isOpaque = true
        sDrawableView?.layer.magnificationFilter = host.layer.magnificationFilter
        sDrawableView?.layer.minificationFilter = host.layer.minificationFilter
        sHUDAppliedWithDevice = false
        sHUDAppliedDrawableSize = .zero
        sHUDRetryCount = 0
        sGeneration += 1
        state.surfaceGeneration = sGeneration
    }
    let view = sDrawableView!
    if view.superview !== host { host.insertSubview(view, at: 0) }
    if view.frame != host.bounds { view.frame = host.bounds }
    let layer = view.layer as! CAMetalLayer
    let drawable = CGSize(width: CGFloat(state.pixelWidth), height: CGFloat(state.pixelHeight))
    if view.contentScaleFactor != CGFloat(state.layerScale) {
        view.contentScaleFactor = CGFloat(state.layerScale)
    }
    if layer.contentsScale != CGFloat(state.layerScale) {
        layer.contentsScale = CGFloat(state.layerScale)
    }
    if layer.drawableSize != drawable { layer.drawableSize = drawable }
    // Decide the HUD work here, but do it after the transaction
    // commits (below). Test build 104 set developerHUDProperties to
    // nil and back to the dictionary inside this CATransaction; the
    // log proved the code ran with a device present, yet no HUD
    // appeared on the friend's iPad mini. CoreAnimation can coalesce
    // nil -> same dictionary within one transaction into no change at
    // all, so the HUD is never (re)created. Apply it in separate
    // runloop turns instead, and re-apply if the drawable size
    // changes or the properties were cleared underneath us.
    var hudEnabled = false
    var hudNeedsApply = false
    if #available(iOS 16.0, tvOS 16.0, *) {
        hudEnabled = getPrefBool("video.performance_hud")
        if !hudEnabled {
            // Explicit disabled mode plus MTL_HUD_ENABLED=0 keeps
            // the HUD off this layer even if it was enabled app-wide
            // earlier in this process.
            if layer.developerHUDProperties?["mode"] as? String != "disabled" {
                layer.developerHUDProperties = ["mode": "disabled",
                                                "MTL_HUD_ENABLED": "0"]
            }
            sHUDAppliedWithDevice = false
            sHUDAppliedDrawableSize = .zero
            sHUDRetryCount = 0
        } else if layer.device != nil {
            hudNeedsApply = !sHUDAppliedWithDevice ||
                sHUDAppliedDrawableSize != drawable ||
                layer.developerHUDProperties?["mode"] as? String != "main"
        } else {
            if layer.developerHUDProperties?["mode"] as? String != "main" {
                layer.developerHUDProperties = ["mode": "main",
                                                "MTL_HUD_ENABLED": "1"]
            }
            // No layout pass is guaranteed after the swapchain assigns
            // the device, so keep retrying for a few seconds.
            if !sHUDRetryScheduled && sHUDRetryCount < 20 {
                sHUDRetryScheduled = true
                sHUDRetryCount += 1
                let retryHost = host
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    sHUDRetryScheduled = false
                    AMUpdateVulkanSurfaceGeometry(retryHost)
                }
            }
        }
    }
    CATransaction.commit()

    if #available(iOS 16.0, tvOS 16.0, *) {
        if hudEnabled && hudNeedsApply && !sHUDApplyScheduled {
            sHUDApplyScheduled = true
            let hudLayer = layer
            let hudDrawable = drawable
            DispatchQueue.main.async {
                // Clear first, in its own transaction, then set the
                // properties on the next turn so the system sees a
                // real change and creates the HUD on the presenting
                // layer.
                hudLayer.developerHUDProperties = nil
                DispatchQueue.main.async {
                    sHUDApplyScheduled = false
                    if !getPrefBool("video.performance_hud") {
                        // Toggled off between the clear above and this
                        // turn: leaving the properties nil would let
                        // an app-wide enablement show the HUD again,
                        // so say disabled explicitly.
                        hudLayer.developerHUDProperties = ["mode": "disabled",
                                                           "MTL_HUD_ENABLED": "0"]
                        return
                    }
                    // "main": this drawable layer is the one
                    // MoltenVK presents on, so its present interval
                    // must drive the HUD metrics even if another
                    // Metal layer was created first.
                    hudLayer.developerHUDProperties = ["mode": "main",
                                                       "MTL_HUD_ENABLED": "1"]
                    sHUDAppliedWithDevice = hudLayer.device != nil
                    sHUDAppliedDrawableSize = hudDrawable
                    sHUDRetryCount = 0
                    NSLog("[Vulkan] performance HUD applied device=%@ drawable=%.0fx%.0f properties=%@",
                          hudLayer.device?.name ?? "(nil)",
                          hudDrawable.width, hudDrawable.height,
                          hudLayer.developerHUDProperties.map { $0 as NSDictionary }
                            ?? "(null)" as NSString)
                }
            }
        }
    }

    windowWidth = Int32(bitPattern: state.pixelWidth)
    windowHeight = Int32(bitPattern: state.pixelHeight)
    withSnapshotLock {
        sSnapshot = SurfaceSnapshot(window: sWindow, geometry: state)
    }

    sHasGeometry = true
}

private func AMOnMain(_ work: () -> Void) {
    if Thread.isMainThread { work() }
    else { DispatchQueue.main.sync(execute: work) }
}

@_cdecl("Java_org_lwjgl_sdl_SDL3Bridge_nativeBindVulkanWindow")
func Java_org_lwjgl_sdl_SDL3Bridge_nativeBindVulkanWindow(
    _ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
    _ cls: UnsafeMutableRawPointer?,
    _ window: Int64, _ uiWindow: Int64, _ highDensity: UInt8,
    _ resolver: Int64) -> UInt8 {
    if !withSnapshotLock({ sAllowed }) || window == 0 || uiWindow == 0 { return 0 /* JNI_FALSE */ }
    var symbol = Dl_info()
    guard resolver != 0,
          let resolverPtr = UnsafeMutableRawPointer(bitPattern: UInt(UInt64(bitPattern: resolver))),
          dladdr(resolverPtr, &symbol) != 0,
          let fname = symbol.dli_fname else { return 0 }
    let name = strrchr(fname, Int32(UInt8(ascii: "/")))
    // Annotate: strrchr returns UnsafeMutablePointer<CChar>! while
    // dli_fname is UnsafePointer<CChar>, so the coalesced type is
    // not inferable without help.
    let baseName: UnsafePointer<CChar> = name.map { UnsafePointer($0 + 1) } ?? fname
    if strcmp(baseName, "libMoltenVK.dylib") != 0 {
        NSLog("[Vulkan WSI] old path: SDL resolver owner is %s", baseName)
        return 0
    }

    var bound = false
    AMOnMain {
        guard let host = SurfaceViewController.surface(), host.window != nil,
              sWindow == 0 || sWindow == UInt(UInt64(bitPattern: window)) else { return }
        host.superview?.layoutIfNeeded()
        let size = host.bounds.size
        if size.width < 1 || size.height < 1 { return }
        if sWindow == 0 {
            AmethystSDL3DetachEmbeddedView()
            sWindow = UInt(UInt64(bitPattern: window))
            sGeneration += 1
        }
        sHighDensity = highDensity != 0
        sSDLWindow = Unmanaged<UIWindow>
            .fromOpaque(UnsafeMutableRawPointer(bitPattern: UInt(UInt64(bitPattern: uiWindow)))!)
            .takeUnretainedValue()
        if sSDLWindow !== host.window {
            sSDLWindow?.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue - 1)
            sSDLWindow?.isUserInteractionEnabled = false
        }
        withSnapshotLock { sEnabled = true }
        AMUpdateVulkanSurfaceGeometry(host)
        bound = sHasGeometry
        if !bound { AMClearVulkanWindow(UInt(UInt64(bitPattern: window))) }
    }
    return bound ? 1 /* JNI_TRUE */ : 0
}

@_cdecl("Java_org_lwjgl_sdl_SDL3Bridge_nativeShowVulkanWindow")
func Java_org_lwjgl_sdl_SDL3Bridge_nativeShowVulkanWindow(
    _ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
    _ cls: UnsafeMutableRawPointer?,
    _ fn: Int64, _ window: Int64) -> UInt8 {
    guard fn != 0 else { return 0 }
    var result = false
    AMOnMain {
        let host = SurfaceViewController.surface()?.window
        let show = unsafeBitCast(
            UnsafeMutableRawPointer(bitPattern: UInt(UInt64(bitPattern: fn))),
            to: (@convention(c) (UnsafeMutableRawPointer?) -> Bool).self)
        result = show(UnsafeMutableRawPointer(bitPattern: UInt(UInt64(bitPattern: window))))
        if host != nil && sSDLWindow?.isKeyWindow == true { host?.makeKey() }
    }
    return result ? 1 : 0
}

func AMClearVulkanWindow(_ window: UInt) {
    AMOnMain {
        if sWindow != window { return }
        sWindow = 0
        withSnapshotLock { sEnabled = false }
        sSDLWindow = nil
        sDrawableView?.removeFromSuperview()
        sDrawableView = nil
        sHUDAppliedWithDevice = false
        sHUDAppliedDrawableSize = .zero
        sHUDRetryCount = 0
        sHasGeometry = false
        withSnapshotLock { sSnapshot = SurfaceSnapshot() }
    }
}

@_cdecl("Java_org_lwjgl_sdl_SDL3Bridge_nativeVulkanSize")
func Java_org_lwjgl_sdl_SDL3Bridge_nativeVulkanSize(
    _ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
    _ cls: UnsafeMutableRawPointer?,
    _ window: Int64, _ pixels: UInt8) -> Int64 {
    let snapshot = withSnapshotLock { sSnapshot }
    if snapshot.window != UInt(UInt64(bitPattern: window)) || snapshot.geometry.pixelWidth == 0 {
        return 0
    }
    let g = snapshot.geometry
    let w: UInt32 = pixels != 0 ? g.pixelWidth : UInt32(g.logicalWidth)
    let h: UInt32 = pixels != 0 ? g.pixelHeight : UInt32(g.logicalHeight)
    return Int64(bitPattern: (UInt64(w) << 32) | UInt64(h))
}

@_cdecl("Java_org_lwjgl_sdl_SDLVulkan_nativeCreateHostSurface")
func Java_org_lwjgl_sdl_SDLVulkan_nativeCreateHostSurface(
    _ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
    _ cls: UnsafeMutableRawPointer?,
    _ getProcAddr: Int64, _ instance: Int64, _ allocator: Int64,
    _ surface: Int64) -> Int32 {
    var result: Int32 = -3 // VK_ERROR_INITIALIZATION_FAILED
    AMOnMain {
        let view = SurfaceViewController.surface()
        AMUpdateVulkanSurfaceGeometry(view)
        guard let view = view, view.window != nil,
              sDrawableView?.superview === view, sHasGeometry else { return }
        guard getProcAddr != 0 else { return }
        let resolve = unsafeBitCast(
            UnsafeMutableRawPointer(bitPattern: UInt(UInt64(bitPattern: getProcAddr))),
            to: (@convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?)
                 -> UnsafeMutableRawPointer?).self)
        let vkInstance = UnsafeMutableRawPointer(bitPattern: UInt(UInt64(bitPattern: instance)))
        guard let createPtr = "vkCreateMetalSurfaceEXT".withCString({ resolve(vkInstance, $0) }) else {
            result = -7 // VK_ERROR_EXTENSION_NOT_PRESENT
            return
        }
        let create = unsafeBitCast(
            createPtr,
            to: (@convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?,
                                 UnsafeRawPointer?, UnsafeMutableRawPointer?) -> Int32).self)
        // VkMetalSurfaceCreateInfoEXT { VkStructureType sType; const void *pNext;
        // VkMetalSurfaceCreateFlagsEXT flags; const CAMetalLayer *pLayer; }
        // with only sType and pLayer set, as the designated initializer did.
        let info = UnsafeMutableRawPointer.allocate(byteCount: 32, alignment: 8)
        defer { info.deallocate() }
        info.initializeMemory(as: UInt8.self, repeating: 0, count: 32)
        info.storeBytes(of: Int32(1000217000), // VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT
                        toByteOffset: 0, as: Int32.self)
        info.storeBytes(of: Unmanaged.passUnretained(sDrawableView!.layer).toOpaque(),
                        toByteOffset: 24, as: UnsafeMutableRawPointer.self)
        result = create(vkInstance, info,
                        UnsafeRawPointer(bitPattern: UInt(UInt64(bitPattern: allocator))),
                        UnsafeMutableRawPointer(bitPattern: UInt(UInt64(bitPattern: surface))))
        if result == 0 { // VK_SUCCESS
            sGeneration += 1
            AMUpdateVulkanSurfaceGeometry(view)
        }
    }
    return result
}

@_cdecl("Java_org_lwjgl_sdl_SDL3Bridge_nativeClearVulkanWindow")
func Java_org_lwjgl_sdl_SDL3Bridge_nativeClearVulkanWindow(
    _ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
    _ cls: UnsafeMutableRawPointer?,
    _ window: Int64) {
    AMClearVulkanWindow(UInt(UInt64(bitPattern: window)))
}

// MARK: - C entry points (VulkanSurface.h symbols)
//
// Plain Swift implementations above keep the names Swift callers
// use; these @_cdecl wrappers carry the C symbols. Calling an
// @_cdecl function from Swift in the same module is the linkage
// failure the 122-129 builds hit.

@_cdecl("AMConfigureVulkanSurface")
func amConfigureVulkanSurface(_ enabled: Bool) {
    AMConfigureVulkanSurface(enabled)
}

@_cdecl("AMUsesVulkanSurfaceGeometry")
func amUsesVulkanSurfaceGeometry() -> Bool {
    return AMUsesVulkanSurfaceGeometry()
}

@_cdecl("AMReadVulkanGeometry")
func amReadVulkanGeometry(_ geometry: UnsafeMutablePointer<RenderSurfaceGeometry>) -> Bool {
    return AMReadVulkanGeometry(geometry)
}

@_cdecl("AMUpdateVulkanSurfaceGeometry")
func amUpdateVulkanSurfaceGeometry(_ host: Unmanaged<UIView>?) {
    // Borrowed (+0) as in VulkanSurface.h; identical pointer ABI.
    AMUpdateVulkanSurfaceGeometry(host?.takeUnretainedValue())
}

@_cdecl("AMClearVulkanWindow")
func amClearVulkanWindow(_ window: UInt) {
    AMClearVulkanWindow(window)
}
