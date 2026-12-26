cmake_minimum_required(VERSION 3.6)
project(AngelAuraAmethyst)

configure_file(${CMAKE_CURRENT_LIST_DIR}/config.h.in ${CMAKE_CURRENT_LIST_DIR}/config.h)

set(CMAKE_C_FLAGS "${CMAKE_C_FLAGS} -target arm64-apple-ios -mcpu=apple-a8 -fcommon -fobjc-arc -ObjC -F'${CMAKE_OSX_SYSROOT}/System/Cryptexes/OS/System/Library/Frameworks'")
set(CMAKE_C_FLAGS_DEBUG "-funwind-tables -g")

if("${CMAKE_HOST_SYSTEM_NAME}" MATCHES "Linux|^GNU$|Android")
  set(GLOBAL_LDFLAGS "-isysroot ${CMAKE_OSX_SYSROOT} -Wl,-syslibroot,${CMAKE_OSX_SYSROOT} -fuse-ld=lld")
  set(CMAKE_EXE_LINKER_FLAGS "${CMAKE_EXE_LINKER_FLAGS} ${GLOBAL_LDFLAGS}")
  set(CMAKE_SHARED_LINKER_FLAGS "${CMAKE_SHARED_LINKER_FLAGS} ${GLOBAL_LDFLAGS}")
endif()

include_directories(
  "."
  "external/fishhook"
  "external/lzma"
  "external/mesa"
  "external/Apple"
  "external/mach"
)

# For cacio support library
set(CMAKE_SHARED_LINKER_FLAGS "${CMAKE_SHARED_LINKER_FLAGS} -rpath @loader_path -rpath @executable_path/java_runtimes/java-8-openjdk/lib -rpath /usr/lib/jvm/java-8-openjdk/lib")

# EXT: stub library, delete after compile awt_xawt
add_library(awt_headless SHARED
  awt_xawt/empty.c
)

target_link_libraries(awt_headless)

# EXT: cacio support library
add_library(awt_xawt SHARED
  awt_xawt/xawt_fake.c
)

target_link_libraries(awt_xawt
  "-L'${CMAKE_CURRENT_LIST_DIR}/build'"
  awt_headless
)

set(CMAKE_FRAMEWORK_PATH "${CMAKE_CURRENT_LIST_DIR}/resources/Frameworks")

set(CMAKE_EXE_LINKER_FLAGS "${CMAKE_EXE_LINKER_FLAGS} -rdynamic -Wl,-export_dynamic -rpath @executable_path/Frameworks -rpath @loader_path/Frameworks")
set(CMAKE_SHARED_LINKER_FLAGS "${CMAKE_SHARED_LINKER_FLAGS} -rpath @executable_path/Frameworks -rpath @loader_path/Frameworks")

# ANGLE wrapper for 1.17+
# NOTE: these stay OUT of the "-x c" list below: tinygl4angle.c
# imports Foundation, so it must compile as Objective-C (the global
# -ObjC -fobjc-arc flags), as it did before the Swift conversion.
add_library(tinygl4angle SHARED
  external/gl4es/string_utils.c
  external/gl4es/tinygl4angle.c
)

target_link_libraries(tinygl4angle
  "${GLOBAL_LDFLAGS}"
  "-F'${CMAKE_CURRENT_LIST_DIR}/resources/Frameworks'"
  "-framework libEGL"
  "-framework libGLESv2"
)

# AFNetworking replaced by AFNetworkingReplacement.swift (URLSession)

# MinecraftAccount JNI (Swift; built by swiftc below once AME_SWIFTC is
# resolved, see AmethystAccountJNI target after the Swift module setup)

# Angel Aura Amethyst
add_executable(AngelAuraAmethyst
  SwiftInterop.c
  dyld_bypass_validation.c
  dyld_patch_platform.c
  sdl3_hook.c
  sdl3_gl_layer.c
  jit/wg_loopback.c
  external/fishhook/fishhook.c


  ctxbridges/gl_bridge.c
  ctxbridges/osm_bridge.c
  ctxbridges/vk_bridge.c
  ctxbridges/vk_preflight.c


  external/mach/mach_excServer.c




  egl_bridge.c
  input_bridge_v3.c
)

# non_darwin_utils.swift joins the Swift sources below on non-Apple hosts.

target_link_libraries(AngelAuraAmethyst
  lzma
  "-F'${CMAKE_CURRENT_LIST_DIR}/build'"
  "-F'${CMAKE_CURRENT_LIST_DIR}/build/sidesign'"
  "-framework MemoryLimitBridge"
  "-F'${CMAKE_CURRENT_LIST_DIR}/resources/Frameworks'"
  "-framework AuthenticationServices"
  "-framework AVFoundation"
  "-framework CoreFoundation"
  "-framework CoreGraphics"
  "-framework CoreImage"
  "-framework CoreMotion"
  "-framework GameController"
  "-framework IOKit"
  "-framework PhotosUI"
  "-framework QuartzCore"
  "-framework Security"
  "-framework UIKit"
  "-framework UniformTypeIdentifiers"
  "-lz"
  "-framework WebKit"
  "-weak_framework SafariServices"
)

# ---------------------------------------------------------------------------
# Swift (whole launcher: UI + core; see FILES.md)
#
# enable_language(Swift) is NOT used: this project builds with the
# Makefile generator, cross-compiling for iOS from the top-level
# Makefile, and CMake's Swift language support requires the Ninja or
# Xcode generator. Instead swiftc compiles every .swift file as one
# module into a static archive plus the generated Objective-C header,
# and the executable force-loads the archive.
#
# -parse-as-library is required: main.swift provides the entry point
# via @_cdecl("main") and AppDelegate has no @main (see main.swift).
# Without it swiftc would treat main.swift as top-level code and
# generate its own main, bypassing the pre-UIApplicationMain sequence.
# -module-name AngelAuraAmethyst pins the generated header name to
# AngelAuraAmethyst-Swift.h regardless of target/archive naming.
# ---------------------------------------------------------------------------
if(NOT AME_SWIFTC)
  execute_process(
    COMMAND xcrun --sdk iphoneos --find swiftc
    OUTPUT_VARIABLE AME_SWIFTC
    OUTPUT_STRIP_TRAILING_WHITESPACE
    ERROR_QUIET)
endif()
if(NOT AME_SWIFTC)
  find_program(AME_SWIFTC swiftc)
endif()
if(NOT AME_SWIFTC)
  message(FATAL_ERROR "swiftc not found: the Swift sources need the Xcode "
    "Swift toolchain (the Makefile passes -DAME_SWIFTC from xcrun).")
endif()

if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)
  set(CMAKE_OSX_DEPLOYMENT_TARGET 14.0)
endif()

set(AME_SWIFT_SOURCES
  AFNetworkingReplacement.swift
  DBNumberedSlider.swift
  HostManagerBridge.swift
  NRFileManager.swift
  UnzipKitReplacement.swift
  AccountListViewController.swift
  AppDelegate.swift
  CustomControlsViewController+UndoManager.swift
  CustomControlsViewController.swift
  DownloadProgressViewController.swift
  DownloadQueueManager.swift
  DownloadQueueViewController.swift
  FileListViewController.swift
  GameSurfaceView.swift
  JavaGUIViewController.swift
  JavaLauncher.swift
  KosmicKrispConfig.swift
  LWJGLVersions.swift
  LauncherMenuViewController.swift
  LauncherNavigationController.swift
  LauncherPrefContCfgViewController.swift
  LauncherPrefGameDirViewController.swift
  LauncherPrefJITViewController.swift
  LauncherPrefManageJREViewController.swift
  LauncherPrefMemoryLimitViewController.swift
  LauncherPrefMouseCursorViewController.swift
  LauncherPreferences.swift
  LauncherPreferencesViewController.swift
  LauncherProfileEditorViewController.swift
  LauncherProfilesViewController.swift
  LauncherSetupViewController.swift
  LauncherSplitViewController.swift
  LauncherWorldsHistory.swift
  MinecraftOptionUtils.swift
  MinecraftResourceDownloadTask.swift
  MinecraftResourceUtils.swift
  MobileGLConfig.swift
  MoltenVKConfig.swift
  PLBackupManager.swift
  PLLogOutputView.swift
  PLPickerView.swift
  PLPrefTableViewController.swift
  PLPreferences.swift
  PLProfiles.swift
  PickTextField.swift
  RendererCrashTracker.swift
  SceneDelegate.swift
  SceneExternalDelegate.swift
  SurfaceViewController+ExternalDisplay.swift
  SurfaceViewController+LogView.swift
  SurfaceViewController+Navigation.swift
  SurfaceViewController.swift
  TrackedTextField.swift
  UIKit+hook.swift
  VirtualMouseCursor.swift
  VulkanSurface.swift
  ZinkConfig.swift
  authenticator/BaseAuthenticator.swift
  authenticator/LocalAuthenticator.swift
  authenticator/MicrosoftAuthenticator.swift
  customcontrols/ControlButton.swift
  customcontrols/ControlDrawer.swift
  customcontrols/ControlJoystick.swift
  customcontrols/ControlLayout.swift
  customcontrols/ControlSubButton.swift
  customcontrols/CustomControlsUtils.swift
  customcontrols/NSPredicateUtilitiesExternal.swift
  input/ControllerInput.swift
  input/GyroInput.swift
  input/KeyboardInput.swift
  installer/FabricInstallViewController.swift
  installer/FabricUtils.swift
  installer/ForgeInstallViewController.swift
  installer/ModpackInstallViewController.swift
  installer/ModrinthModsViewController.swift
  installer/modpack/CurseForgeAPI.swift
  installer/modpack/InstalledModsManager.swift
  installer/modpack/ModpackAPI.swift
  installer/modpack/ModpackUtils.swift
  installer/modpack/ModrinthAPI.swift
  installer/modpack/ModrinthModInstallation.swift
  installer/modpack/ModrinthSearchFilters.swift
  ios_uikit_bridge.swift
  jit/BuiltinJIT.swift
  jit/DirectConnection.swift
  jit/LoopbackVPN.swift
  main.swift
  main_hook.swift
  utils.swift
)
if("${CMAKE_HOST_SYSTEM_NAME}" MATCHES "Linux|^GNU$|Android")
  # __isPlatformVersionAtLeast shim, only on non-Apple hosts as before.
  # NOTE: this needs an iOS-targeting swiftc on the Linux host; without
  # one the Linux build cannot compile the Swift module at all.
  list(APPEND AME_SWIFT_SOURCES non_darwin_utils.swift)
endif()

# Every header the bridging header imports: a change to any of them must
# rebuild the Swift module (and the JNI dylib, same bridging header).
set(AME_BRIDGING_DEPS
  Amethyst-Bridging-Header.h
  SwiftInterop.h
  UIKit+hook.h
  utils.h
  environ.h
  sdl3_hook.h
  ctxbridges/vk_bridge.h
  ctxbridges/vk_preflight.h
  FPSImprovements.h
  GameRefreshRate.h
  renderer_info.h
  glfw_keycodes.h
  TouchContacts.h
  RenderSurfaceGeometry.h
  jni.h
  config.h)

set(AME_SWIFT_ARCHIVE "${CMAKE_CURRENT_BINARY_DIR}/libAngelAuraAmethystSwift.a")
set(AME_SWIFT_HEADER "${CMAKE_CURRENT_BINARY_DIR}/AngelAuraAmethyst-Swift.h")
set(AME_SWIFT_MODULE "${CMAKE_CURRENT_BINARY_DIR}/AngelAuraAmethyst.swiftmodule")

# Include paths the bridging header needs, mirrored from
# include_directories() above, as -Xcc flags for swiftc's clang importer.
set(AME_SWIFT_XCC_FLAGS "")
foreach(dir
    "."
              "external/fishhook"
    "external/lzma"
    "external/mesa"
      "external/Apple"
        "external/mach")
  list(APPEND AME_SWIFT_XCC_FLAGS "-Xcc" "-I${CMAKE_CURRENT_LIST_DIR}/${dir}")
endforeach()

if(CMAKE_BUILD_TYPE STREQUAL "Release")
  set(AME_SWIFT_OPT_FLAGS -O)
else()
  set(AME_SWIFT_OPT_FLAGS -Onone -g)
endif()

add_custom_command(
  OUTPUT "${AME_SWIFT_ARCHIVE}" "${AME_SWIFT_HEADER}" "${AME_SWIFT_MODULE}"
  COMMAND "${AME_SWIFTC}"
    -target "arm64-apple-ios${CMAKE_OSX_DEPLOYMENT_TARGET}"
    -sdk "${CMAKE_OSX_SYSROOT}"
    -module-name AngelAuraAmethyst
    -swift-version 5
    -continue-building-after-errors
    -parse-as-library
    -import-objc-header "${CMAKE_CURRENT_LIST_DIR}/Amethyst-Bridging-Header.h"
    -emit-library -static
    -o "${AME_SWIFT_ARCHIVE}"
    -emit-objc-header -emit-objc-header-path "${AME_SWIFT_HEADER}"
    -emit-module -emit-module-path "${AME_SWIFT_MODULE}"
    ${AME_SWIFT_OPT_FLAGS}
    ${AME_SWIFT_XCC_FLAGS}
    ${AME_SWIFT_SOURCES}
  WORKING_DIRECTORY "${CMAKE_CURRENT_LIST_DIR}"
  DEPENDS ${AME_SWIFT_SOURCES} ${AME_BRIDGING_DEPS}
  COMMENT "Compiling Swift module AngelAuraAmethyst"
  COMMAND_EXPAND_LISTS
  VERBATIM)
add_custom_target(AngelAuraAmethystSwift
  DEPENDS "${AME_SWIFT_ARCHIVE}" "${AME_SWIFT_HEADER}")
add_dependencies(AngelAuraAmethyst AngelAuraAmethystSwift)

# authenticator/MinecraftAccountJNI.swift is NOT in AME_SWIFT_SOURCES:
# it is the separate AmethystAccountJNI dylib Java loads, built here
# with its own swiftc invocation/module so its JNI symbols land in
# that library, not the executable.
add_custom_command(
  OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/libAmethystAccountJNI.dylib"
  COMMAND "${AME_SWIFTC}"
    -target "arm64-apple-ios${CMAKE_OSX_DEPLOYMENT_TARGET}"
    -sdk "${CMAKE_OSX_SYSROOT}"
    -module-name AmethystAccountJNI
    -swift-version 5
    -continue-building-after-errors
    -parse-as-library
    -import-objc-header "${CMAKE_CURRENT_LIST_DIR}/Amethyst-Bridging-Header.h"
    -emit-library
    -o "${CMAKE_CURRENT_BINARY_DIR}/libAmethystAccountJNI.dylib"
    ${AME_SWIFT_OPT_FLAGS}
    ${AME_SWIFT_XCC_FLAGS}
    authenticator/MinecraftAccountJNI.swift
  WORKING_DIRECTORY "${CMAKE_CURRENT_LIST_DIR}"
  DEPENDS authenticator/MinecraftAccountJNI.swift ${AME_BRIDGING_DEPS}
  COMMENT "Compiling Swift AmethystAccountJNI"
  COMMAND_EXPAND_LISTS
  VERBATIM)
add_custom_target(AmethystAccountJNI ALL
  DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/libAmethystAccountJNI.dylib")
#
include_directories("${CMAKE_CURRENT_BINARY_DIR}")
# Pure-C bridges/interop: global CMAKE_C_FLAGS still carry -ObjC
# -fobjc-arc (legacy); these files must compile as C, not Objective-C.
# No .m/.mm remains in the project (AltKit removed, mcmetal is Swift
# built by the Makefile).
set_source_files_properties(
  SwiftInterop.c
  dyld_bypass_validation.c
  dyld_patch_platform.c
  sdl3_hook.c
  sdl3_gl_layer.c
  ctxbridges/gl_bridge.c
  ctxbridges/osm_bridge.c
  ctxbridges/vk_bridge.c
  egl_bridge.c
  input_bridge_v3.c
  awt_xawt/empty.c
  awt_xawt/xawt_fake.c
  PROPERTIES COMPILE_OPTIONS "-x;c;-fno-objc-arc")

# force_load: classes reached only by name (SceneDelegate from
# Info.plist, view controllers from Swift code) must not be dropped
# from the static archive. iOS 14 ships the Swift runtime in the OS,
# so no dylibs are embedded (verify with scripts/check-bundle-deps.py).
#
# The executable links with clang/CMake, not the swiftc driver, so
# nothing adds the Swift library search paths for us. Two different
# places are needed:
#   * ${CMAKE_OSX_SYSROOT}/usr/lib/swift -- the SDK .tbd overlays
#     (libswiftCore, libswiftFoundation, ...) the Swift objects'
#     autolink directives name.
#   * <toolchain>/usr/lib/swift/iphoneos -- the static back-deployment
#     compatibility archives (libswiftCompatibility56.a,
#     libswiftCompatibilityConcurrency.a, ...). These are NOT in the
#     SDK: with a 14.0 deployment target the objects reference
#     __swift_FORCE_LOAD_$_swiftCompatibility56 / ...Concurrency and
#     autolink -lswiftCompatibility56 etc., which ld cannot find
#     without this -L (Test build 140). Derive it from AME_SWIFTC
#     (.../XcodeDefault.xctoolchain/usr/bin/swiftc); if that is a shim
#     (e.g. /usr/bin/swiftc), fall back to the runtimeLibraryPaths
#     swiftc itself reports for the target.
get_filename_component(AME_SWIFT_BIN_DIR "${AME_SWIFTC}" DIRECTORY)
get_filename_component(AME_SWIFT_USR_DIR "${AME_SWIFT_BIN_DIR}" DIRECTORY)
set(AME_SWIFT_TOOLCHAIN_LIB "${AME_SWIFT_USR_DIR}/lib/swift/iphoneos")
if(NOT EXISTS "${AME_SWIFT_TOOLCHAIN_LIB}/libswiftCompatibility56.a")
  execute_process(
    COMMAND "${AME_SWIFTC}" -print-target-info
      -target "arm64-apple-ios${CMAKE_OSX_DEPLOYMENT_TARGET}"
      -sdk "${CMAKE_OSX_SYSROOT}"
    OUTPUT_VARIABLE AME_SWIFT_TARGET_INFO
    OUTPUT_STRIP_TRAILING_WHITESPACE
    ERROR_QUIET)
  # runtimeLibraryPaths is a JSON array; pull every quoted path out of
  # it and keep the first one holding the compatibility archive.
  string(REGEX MATCH "\"runtimeLibraryPaths\"[^]]*]" AME_SWIFT_RUNTIME_PATHS
    "${AME_SWIFT_TARGET_INFO}")
  string(REGEX MATCHALL "\"[^\"]+\"" AME_SWIFT_RUNTIME_PATH_LIST
    "${AME_SWIFT_RUNTIME_PATHS}")
  foreach(AME_SWIFT_RUNTIME_PATH ${AME_SWIFT_RUNTIME_PATH_LIST})
    string(REPLACE "\"" "" AME_SWIFT_RUNTIME_PATH "${AME_SWIFT_RUNTIME_PATH}")
    if(EXISTS "${AME_SWIFT_RUNTIME_PATH}/libswiftCompatibility56.a")
      set(AME_SWIFT_TOOLCHAIN_LIB "${AME_SWIFT_RUNTIME_PATH}")
      break()
    endif()
  endforeach()
endif()
if(NOT EXISTS "${AME_SWIFT_TOOLCHAIN_LIB}/libswiftCompatibility56.a")
  message(FATAL_ERROR "libswiftCompatibility56.a not found under "
    "${AME_SWIFT_TOOLCHAIN_LIB} (AME_SWIFTC=${AME_SWIFTC}): the Swift "
    "objects autolink the back-deployment compatibility libraries, "
    "which live in the toolchain, not the SDK.")
endif()

# Link the compatibility archives explicitly as well as via the
# objects' autolink directives, so the __swift_FORCE_LOAD_$_ symbols
# resolve even if an autolink entry is dropped. Only the ones the
# toolchain actually ships (Packs arrived with Swift 6).
set(AME_SWIFT_COMPAT_LIBS "")
foreach(AME_SWIFT_COMPAT_LIB
    swiftCompatibility56
    swiftCompatibilityConcurrency
    swiftCompatibilityDynamicReplacements
    swiftCompatibilityPacks)
  if(EXISTS "${AME_SWIFT_TOOLCHAIN_LIB}/lib${AME_SWIFT_COMPAT_LIB}.a")
    list(APPEND AME_SWIFT_COMPAT_LIBS "-l${AME_SWIFT_COMPAT_LIB}")
  endif()
endforeach()

target_link_libraries(AngelAuraAmethyst
  "-Wl,-force_load,${AME_SWIFT_ARCHIVE}"
  "-L${CMAKE_OSX_SYSROOT}/usr/lib/swift"
  "-L${AME_SWIFT_TOOLCHAIN_LIB}"
  "-lswiftCore"
  ${AME_SWIFT_COMPAT_LIBS}
  # Frameworks the Swift sources import that were only reachable
  # transitively/autolink before; name them so the link does not
  # depend on autolink framework entries surviving.
  "-framework Foundation"
  "-framework Metal"
  "-framework MetalKit"
  "-framework CoreVideo"
  "-framework CryptoKit"
  "-Wl,-rpath,/usr/lib/swift")

set_target_properties(AngelAuraAmethyst PROPERTIES
  MACOSX_BUNDLE TRUE
  MACOSX_FRAMEWORK_IDENTIFIER org.cmake.ExecutableTarget
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_LIST_DIR}/Info.plist"
)