#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <libgen.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include <mach/mach.h>
#include <mach/task.h>
#include <mach/thread_status.h>
#include <mach/exception_types.h>

#include "renderer_info.h"
#include "FPSImprovements.h"
#include "utils.h"
#include "ctxbridges/vk_preflight.h"

#import "ios_uikit_bridge.h"
#import "JavaLauncher.h"
#import "LauncherPreferences.h"
#import "LWJGLVersions.h"
#import "MinecraftOptionUtils.h"
#import "MobileGLConfig.h"
#import "MoltenVKConfig.h"
#import "VulkanSurface.h"
#import "KosmicKrispConfig.h"
#import "PLLogOutputView.h"
#import "PLProfiles.h"
#import "UnzipKit.h"
#import "ZinkConfig.h"

#define fm NSFileManager.defaultManager

extern char **environ;

BOOL validateVirtualMemorySpace(size_t size) {
    size <<= 20; // convert to MB
    void *map = mmap(0, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    // check if process successfully maps and unmaps a contiguous range
    if(map == MAP_FAILED || munmap(map, size) != 0)
        return NO;
    return YES;
}


void init_loadDefaultEnv() {
    /* Define default env */

    // Silent Caciocavallo NPE error in locating Android-only lib
    setenv("LD_LIBRARY_PATH", "", 1);

    // Ignore mipmap for performance(?) seems does not affect iOS
    //setenv("LIBGL_MIPMAP", "3", 1);

    // Disable overloaded functions hack for Minecraft 1.17+
    setenv("LIBGL_NOINTOVLHACK", "1", 1);

    // Fix white color on banner and sheep, since GL4ES 1.1.5
    setenv("LIBGL_NORMALIZE", "1", 1);

    // Override OpenGL version to 4.1 for Zink
    setenv("MESA_GL_VERSION_OVERRIDE", "4.1", 1);

    // MoltenVK 1.4.3 performance defaults for Apple GPUs.
    // Use setenv(..., 0) so per-profile/user Java environment overrides win.
    setenv("MVK_CONFIG_FAST_MATH_ENABLED", "2", 0);
    setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "1", 0);
    setenv("MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS", "0", 0);
    setenv("MVK_CONFIG_USE_COMMAND_POOLING", "1", 0);
    setenv("MVK_CONFIG_USE_MTLHEAP", "1", 0);
    setenv("MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS", "1", 0);
    setenv("MVK_CONFIG_VK_SEMAPHORE_SUPPORT_STYLE", "1", 0);
    setenv("MVK_CONFIG_RESUME_LOST_DEVICE", "1", 0);
    // errors only, the default info level dumps ~160 lines of extensions on every instance (the verbose graphics pref below raises it)
    setenv("MVK_CONFIG_LOG_LEVEL", "1", 0);

    // Runs JVM in a separate thread
    setenv("HACK_IGNORE_START_ON_FIRST_THREAD", "1", 1);
}

void init_loadCustomEnv() {
    NSString *envvars = getPrefObject(@"java.env_variables");
    if (envvars == nil) return;
    NSLog(@"[JavaLauncher] Reading custom environment variables");
    for (NSString *line in [envvars componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
        if (![line containsString:@"="]) {
            NSLog(@"[JavaLauncher] Warning: skipped empty value custom env variable: %@", line);
            continue;
        }
        NSRange range = [line rangeOfString:@"="];
        NSString *key = [line substringToIndex:range.location];
        NSString *value = [line substringFromIndex:range.location+range.length];
        setenv(key.UTF8String, value.UTF8String, 1);
        NSLog(@"[JavaLauncher] Added custom env variable: %@", line);
    }
}

void init_loadCustomJvmFlags(int* argc, const char** argv) {
    NSString *jvmargs = [PLProfiles resolveKeyForCurrentProfile:@"javaArgs"];
    if (jvmargs == nil) return;
    // Make the separator happy
    jvmargs = [jvmargs stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    jvmargs = [@" " stringByAppendingString:jvmargs];

    NSLog(@"[JavaLauncher] Reading custom JVM flags");
    NSArray *argsToPurge = @[@"Xms", @"Xmx", @"d32", @"d64"];
    for (NSString *arg in [jvmargs componentsSeparatedByString:@" -"]) {
        NSString *jvmarg = [arg stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (jvmarg.length == 0) continue;
        BOOL ignore = NO;
        for (NSString *argToPurge in argsToPurge) {
            if ([jvmarg hasPrefix:argToPurge]) {
                NSLog(@"[JavaLauncher] Ignored JVM flag: -%@", jvmarg);
                ignore = YES;
                break;
            }
        }
        if (ignore) continue;

        ++*argc;
        argv[*argc] = [@"-" stringByAppendingString:jvmarg].UTF8String;

        NSLog(@"[JavaLauncher] Added custom JVM flag: %s", argv[*argc]);
    }
}

static BOOL versionAtLeast26(NSString *versionId, int minimumMinor) {
    if (![versionId isKindOfClass:NSString.class]) return NO;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"(?<![\\d.])(\\d{2})\\.(\\d+)" options:0 error:nil];
    __block BOOL found = NO;
    [re enumerateMatchesInString:versionId options:0 range:NSMakeRange(0, versionId.length)
                      usingBlock:^(NSTextCheckingResult *m, NSMatchingFlags f, BOOL *stop) {
        int major = [versionId substringWithRange:[m rangeAtIndex:1]].intValue;
        int minor = [versionId substringWithRange:[m rangeAtIndex:2]].intValue;
        if (major > 26 || (major == 26 && minor >= minimumMinor)) {
            found = YES;
            *stop = YES;
        }
    }];
    return found;
}

// the graphics api the game will actually boot with, read back from its own options.txt.
// 26.4 stores it under preferredGraphicsBackend (the label is options.graphicsApi, the key is not)
static NSString *AMGameGraphicsApi(NSString *gameDir, NSString *fallback) {
    if (gameDir.length == 0) return fallback;
    NSString *path = [gameDir stringByAppendingPathComponent:@"options.txt"];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (text.length == 0) {
        NSLog(@"[JavaLauncher] no options.txt at %@, graphics api falls back to %@", path, fallback);
        return fallback;
    }
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        if (![line hasPrefix:@"preferredGraphicsBackend:"]) continue;
        NSString *value = [line substringFromIndex:@"preferredGraphicsBackend:".length];
        value = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        value = [value stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\""]];
        NSLog(@"[JavaLauncher] options.txt says preferredGraphicsBackend=%@ (%@)", value, path);
        return value.length ? value : fallback;
    }
    NSLog(@"[JavaLauncher] options.txt has no preferredGraphicsBackend line (%@), graphics api falls back to %@", path, fallback);
    return fallback;
}

// The Main-Class an installer jar declares for itself. The headless installer
// runs this class directly instead of going through the game launcher
// bootstrap (PojavLauncher/UIKit/LWJGL), which an install does not need and
// which crashes the installer JVM on Java 25.
static NSString *AMMainClassForJar(NSString *path, NSString **errorMessage) {
    NSError *error;
    UZKArchive *archive = [[UZKArchive alloc] initWithPath:path error:&error];
    if (error) {
        if (errorMessage) *errorMessage = error.localizedDescription;
        return nil;
    }
    NSData *manifestData = [archive extractDataFromFile:@"META-INF/MANIFEST.MF" error:&error];
    if (error) {
        if (errorMessage) *errorMessage = error.localizedDescription;
        return nil;
    }
    NSString *manifest = [[NSString alloc] initWithData:manifestData encoding:NSUTF8StringEncoding];
    manifest = [manifest stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    manifest = [manifest stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    // Manifest values can wrap onto continuation lines starting with a space.
    NSMutableArray<NSString *> *logicalLines = [NSMutableArray array];
    for (NSString *line in [manifest componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@" "] && logicalLines.count > 0) {
            logicalLines[logicalLines.count - 1] =
                [logicalLines.lastObject stringByAppendingString:[line substringFromIndex:1]];
        } else {
            [logicalLines addObject:line];
        }
    }
    for (NSString *line in logicalLines) {
        if ([line hasPrefix:@"Main-Class:"]) {
            NSString *mainClass = [[line substringFromIndex:@"Main-Class:".length]
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (mainClass.length > 0) return mainClass;
        }
    }
    if (errorMessage) *errorMessage = [NSString stringWithFormat:
        localize(@"java.error.missing_main_class", nil), path.lastPathComponent];
    return nil;
}

int AMRequiredJavaVersionForJar(NSString *path, NSString **errorMessage) {
    NSString *mainClass = AMMainClassForJar(path, errorMessage);
    if (!mainClass) return 0;
    NSError *error;
    UZKArchive *archive = [[UZKArchive alloc] initWithPath:path error:&error];
    if (error) {
        if (errorMessage) *errorMessage = error.localizedDescription;
        return 0;
    }
    NSString *classPath = [NSString stringWithFormat:@"%@.class",
        [mainClass stringByReplacingOccurrencesOfString:@"." withString:@"/"]];
    NSData *classData = [archive extractDataFromFile:classPath error:&error];
    if (error || classData.length < 8) {
        if (errorMessage) *errorMessage = error.localizedDescription ?: @"Invalid installer jar";
        return 0;
    }
    uint32_t magic = OSSwapConstInt32(*(uint32_t *)classData.bytes);
    if (magic != 0xCAFEBABE) {
        if (errorMessage) *errorMessage = [NSString stringWithFormat:@"Invalid magic number: 0x%x", magic];
        return 0;
    }
    uint16_t *version = (uint16_t *)(classData.bytes + sizeof(magic));
    uint16_t majorVersion = OSSwapConstInt16(version[1]);
    NSLog(@"[ForgeInstaller] Main class version: %u", majorVersion);
    return MAX(2, majorVersion - 44);
}

int AMRequiredJavaVersionForMinecraftVersion(NSString *minecraftVersion) {
    if (minecraftVersion.length == 0) return 0;

    // Snapshot ids are yy w ww, e.g. 24w14a was the first 1.20.5 snapshot
    // and the first to require Java 21.
    NSRegularExpression *snapshotRegex = [NSRegularExpression
        regularExpressionWithPattern:@"^(\\d{2})w(\\d{2})" options:0 error:nil];
    NSTextCheckingResult *snapshot = [snapshotRegex firstMatchInString:minecraftVersion
        options:0 range:NSMakeRange(0, minecraftVersion.length)];
    if (snapshot) {
        int year = [minecraftVersion substringWithRange:[snapshot rangeAtIndex:1]].intValue;
        int week = [minecraftVersion substringWithRange:[snapshot rangeAtIndex:2]].intValue;
        if (year >= 26) return 25;
        if (year > 24 || (year == 24 && week >= 14)) return 21;
        if (year > 21 || (year == 21 && week >= 37)) return 17;
        if (year == 21 && week >= 19) return 16;
        return 8;
    }

    NSArray<NSString *> *parts = [minecraftVersion componentsSeparatedByString:@"."];
    if (parts.count < 2) return 0;
    int major = parts[0].intValue;
    int minor = parts[1].intValue;
    int patch = parts.count > 2 ? parts[2].intValue : 0;

    // Minecraft dropped the leading 1. with 26.x, which needs Java 25.
    if (major >= 26) return 25;
    if (major != 1) return 0;
    if (minor <= 16) return 8;
    if (minor == 17) return 16;
    if (minor <= 19) return 17;
    if (minor == 20) return patch >= 5 ? 21 : 17;
    return 21;
}

static int launchJVMInternal(NSString *username, id launchTarget, int width, int height, int minVersion,
                             NSArray<NSString *> *jarArguments, BOOL headlessJar) {
    NSLog(@"[JavaLauncher] Beginning JVM launch");

    init_loadDefaultEnv();
    init_loadCustomEnv();

    DeviceGetJITFlags(YES); // refresh JIT flags right after loading env
    BOOL requiresTXMWorkaround = DeviceHasJITFlags(JIT_FLAG_FORCE_MIRRORED | JIT_FLAG_HAS_TXM);
    BOOL jit26AlwaysAttached = getPrefBool(@"debug.debug_always_attached_jit");
    if (requiresTXMWorkaround) {
        static void *result;
        if(!result) result = JIT26CreateRegionLegacy(getpagesize());
        if ((uint32_t)(uintptr_t)result != 0x690000E0) {
            munmap(result, getpagesize());
            // we can't continue since legacy script only allows calling breakpoint once
            NSString *inBundleScriptPath = [NSBundle.mainBundle pathForResource:@"UniversalJIT26" ofType:@"js"];
            NSString *lcAppInfoPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"];
            NSMutableDictionary *lcAppInfo = [NSMutableDictionary dictionaryWithContentsOfFile:lcAppInfoPath];
            if(lcAppInfo) {
                // if this is inside LiveContainer, we assign script ourselves and prompt user to restart Amethyst
                lcAppInfo[@"jitLaunchScriptJs"] = [[NSData dataWithContentsOfFile:inBundleScriptPath] base64EncodedStringWithOptions:0];
                if([lcAppInfo writeToFile:lcAppInfoPath atomically:YES]) {
                    showDialog(localize(@"Error", nil), @"Amethyst was launched with a legacy script. We have updated the script to Universal, please restart LiveContainer to continue.");
                    [PLLogOutputView handleExitCode:1];
                    return 1;
                }
            }
            [NSFileManager.defaultManager copyItemAtPath:inBundleScriptPath toPath:[NSString stringWithFormat:@"%s/UniversalJIT26.js", getenv("AME_HOME")] error:nil];
            showDialog(localize(@"Error", nil), @"Support for legacy script has been removed. Please switch to Universal JIT script. To import it, long-press on Amethyst when enabling JIT in StikDebug and tap \"Assign Script\", then go to Amethyst's Documents directory and pick it. (on sideloaded StikDebug, the builtin script is named Amethyst-MeloNX.js)");
            [PLLogOutputView handleExitCode:1];
            return 1;
        }
        JIT26SendJITScript([NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"UniversalJIT26Extension" ofType:@"js"] encoding:NSUTF8StringEncoding error:nil]);
        JIT26SetDetachAfterFirstBr(!jit26AlwaysAttached);
        // make sure we don't get stuck in EXC_BAD_ACCESS
        task_set_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS, 0, EXCEPTION_DEFAULT, MACHINE_THREAD_STATE);
    }
    if (!requiresTXMWorkaround || jit26AlwaysAttached) {
        if (jit26AlwaysAttached) {
            // Only allow StikDebug to catch our breakpoints to prevent any stutters
            task_set_exception_ports(mach_task_self(), EXC_MASK_ALL & ~EXC_MASK_BREAKPOINT, 0,
                EXCEPTION_DEFAULT, THREAD_STATE_NONE);
        }
        // Activate Library Validation bypass for external runtime and dylibs (JNA, etc)
        init_bypassDyldLibValidation();
    } else {
        NSLog(@"[DyldLVBypass] Hook disabled! Loading unsigned dylib will cause code signature error.");
    }

    BOOL launchJar = NO;
    NSString *gameDir;
    NSString *defaultJRETag;
    AMLWJGLVersion *lwjgl = nil;
    NSString *installerMainClass = nil;
    BOOL vulkanUnavailable = NO;
    BOOL gameHasVulkanBackend = NO;
    BOOL lwjglVersionMismatch = NO;
    NSCAssert(launchTarget, @"Unexpected nil launchTarget");
    // launchTarget is the version json (a dictionary) for a normal launch, and the jar path (an
    // NSString) when the mod installer runs an installer jar. every read of it has to go through
    // the dictionary case: reading a jar path directly sent objectForKeyedSubscript: to an
    // NSPathStore2 and killed the Forge/NeoForge installers before the JVM even started.
    NSDictionary *targetInfo = [launchTarget isKindOfClass:NSDictionary.class] ? launchTarget : nil;
    if (targetInfo) {
        // Get preferred Java version from current profile
        int preferredJavaVersion = [PLProfiles resolveKeyForCurrentProfile:@"javaVersion"].intValue;
        if (preferredJavaVersion > 0) {
            if (minVersion > preferredJavaVersion) {
                NSLog(@"[JavaLauncher] Profile's preferred Java version (%d) does not meet the minimum version (%d), dropping request", preferredJavaVersion, minVersion);
            } else {
                NSDebugLog(@"[PLProfiles] Applying javaVersion");
                minVersion = preferredJavaVersion;
            }
        }
        if (minVersion <= 8) {
            defaultJRETag = @"1_16_5_older";
        } else {
            defaultJRETag = @"1_17_newer";
        }


        // inheritsFrom is the vanilla version behind a loader profile; the LWJGL
        // pick needs it to tell a modern game (1.21+) from an old one
        AMLWJGLSelection *lwjglPick = [AMLWJGLVersions selectForRequiredVersion:targetInfo[@"lwjglVersion"]
                                                                       versionId:targetInfo[@"inheritsFrom"] ?: targetInfo[@"id"]];
        lwjgl = lwjglPick.version;
        if (lwjglPick.warning) {
            lwjglVersionMismatch = YES;
            NSLog(@"[LWJGL] %@", lwjglPick.warning);
        }

        // Setup AME_RENDERER
        NSString *renderer = [PLProfiles resolveKeyForCurrentProfile:@"renderer"];
        gameHasVulkanBackend = versionAtLeast26(targetInfo[@"id"], 2) || versionAtLeast26(targetInfo[@"inheritsFrom"], 2);
        if (ame_renderer_from_name(renderer.UTF8String) == AME_RENDERER_AUTO) {
            // zink is the default: it serves GL itself and reaches Vulkan through the loader underneath,
            // so one renderer covers both a game on OpenGL and a game on Vulkan
            renderer = @RENDERER_NAME_VK_ZINK;
        }
        // Metallum (experimental Metal backend, 26.x only): needs the agent
        // jar and native libs packaged in the bundle. Until they are, or on
        // an older game, fall back to Zink loudly instead of failing obscure.
        unsetenv("AME_METALLUM");
        unsetenv("AMETHYST_METAL");
        if (ame_renderer_from_name(renderer.UTF8String) == AME_RENDERER_METALLUM) {
            NSString *bundle = NSBundle.mainBundle.bundlePath;
            NSString *agent = [bundle stringByAppendingPathComponent:@"libs/metallum_agent.jar"];
            NSString *nativeLib = [bundle stringByAppendingPathComponent:@"Frameworks/libmetallum.dylib"];
            NSString *spvcLib = [bundle stringByAppendingPathComponent:@"Frameworks/libspvc.dylib"];
            NSString *glslangLib = [bundle stringByAppendingPathComponent:@"Frameworks/libglslang.dylib"];
            NSFileManager *files = NSFileManager.defaultManager;
            // libglslang is deliberately NOT part of the packaged gate: only
            // the Fabric 26.4.1 Iris bridge mod needs it (GLSL -> SPIR-V for
            // shaderpacks), so a packaging regression there must not kill
            // Vanilla Metal, which never touches glslang.
            BOOL packaged = [files fileExistsAtPath:agent] && [files fileExistsAtPath:nativeLib]
                && [files fileExistsAtPath:spvcLib];
            // 26.1 has GpuBackend but predates Vulkan. Its agent transforms
            // Minecraft directly, so keep the Vulkan surface gate separate.
            BOOL supportsMetal = gameHasVulkanBackend || versionAtLeast26(targetInfo[@"id"], 1)
                || versionAtLeast26(targetInfo[@"inheritsFrom"], 1);
            NSLog(@"[Metallum] selected gameHasBackendInterface=%@ agent=%@ libmetallum=%@ libspvc=%@ libglslang=%@",
                  supportsMetal ? @"YES" : @"NO",
                  [files fileExistsAtPath:agent] ? @"present" : @"missing",
                  [files fileExistsAtPath:nativeLib] ? @"present" : @"missing",
                  [files fileExistsAtPath:spvcLib] ? @"present" : @"missing",
                  [files fileExistsAtPath:glslangLib] ? @"present" : @"missing");
            if (!supportsMetal) {
                NSLog(@"[Metallum] fallback to Zink: metallum needs Minecraft 26.1+ (26.x graphics backend)");
                showDialog(localize(@"Error", nil),
                    @"Metal (metallum) needs Minecraft 26.1 or newer. Launching with Zink instead.");
                renderer = @RENDERER_NAME_VK_ZINK;
            } else if (!packaged) {
                NSLog(@"[Metallum] fallback to Zink: metallum agent/native libraries are not packaged in this build");
                showDialog(localize(@"Error", nil),
                    @"Metal (metallum) is not packaged in this build yet. Launching with Zink instead.");
                renderer = @RENDERER_NAME_VK_ZINK;
            } else {
                setenv("AME_METALLUM", "1", 1);
                setenv("AMETHYST_METAL", "1", 1);
                setenv("METALLUM_NATIVE_PATH",
                       [bundle stringByAppendingPathComponent:@"Frameworks"].UTF8String, 1);
                // Load the Frameworks copies here, before the JVM starts,
                // and say so in the log. The agent otherwise extracts its
                // jar copies into tmp/$POJAV_HOME and System.load()s them
                // from there, which iOS refuses (code signature invalid)
                // when the dyld bypass cannot run -- that surfaced as
                // "SPIRV-Cross setup failed" on 26.4 and a tmp
                // libmetallum.dylib signature error on 26.2. If these
                // dlopens fail, the log now names the Frameworks copy and
                // the real dyld error instead of the tmp fallback.
                // libglslang rides along for the Fabric 26.4.1 Iris bridge
                // mod: its GlslangBridge tries System.loadLibrary("glslang")
                // (Frameworks is not on java.library.path, so that fails
                // harmlessly) and then falls back to SymbolLookup
                // .loaderLookup(), which only finds the glslang C API if
                // the dylib is already loaded into this process RTLD_GLOBAL.
                for (NSString *lib in @[@"libspvc.dylib", @"libglslang.dylib", @"libmetallum.dylib", @"libmetallum_iris.dylib"]) {
                    NSString *path = [[bundle stringByAppendingPathComponent:@"Frameworks"]
                        stringByAppendingPathComponent:lib];
                    dlerror();
                    void *handle = dlopen(path.UTF8String, RTLD_NOW | RTLD_GLOBAL);
                    if (handle) {
                        NSLog(@"[Metallum] dlopen Frameworks/%@ ok", lib);
                    } else {
                        NSLog(@"[Metallum] dlopen Frameworks/%@ FAILED: %s", lib, dlerror());
                        if ([lib isEqualToString:@"libglslang.dylib"]) {
                            // Non-fatal by design (Vanilla Metal and Iris
                            // with shaders off never touch glslang), but
                            // make a packaging/signing miss impossible to
                            // miss at the top of the log: on Fabric
                            // 26.4.1 + Iris, shaderpacks will fail to
                            // compile without these symbols loaded.
                            NSLog(@"[Metallum] WARNING: libglslang.dylib missing/failed to load; Iris shaderpacks on Fabric 26.4.1 will fail to compile");
                        }
                    }
                }
                NSLog(@"[Metallum] active for 26.x (JIT required); PreferredGraphicsApi injection via agent/mod");
            }
        }
        NSLog(@"[JavaLauncher] RENDERER is set to %@\n", renderer);
        setenv("AME_RENDERER", renderer.UTF8String, 1);

        // A/B toggle (default off = current MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=1)
        if (getPrefBool(@"video.mvk_sync_submits_off")) {
            setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "0", 1);
        } else {
            setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "1", 1);
        }
        NSLog(@"[FPS] MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=%s",
              getenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS"));

        // Vsync / frame pacing for the swap path
        {
            int swapInterval = ame_swap_interval(getPrefBool(@"video.vsync"));
            NSString *pacing = getPrefObject(@"video.frame_pacing") ?: @"stable";
            char buf[8]; snprintf(buf, sizeof(buf), "%d", swapInterval);
            setenv("AME_SWAP_INTERVAL", buf, 1);
            setenv("AME_FRAME_PACING", pacing.UTF8String, 1);
            NSLog(@"[FPS] vsync swapInterval=%d frame_pacing=%@", swapInterval, pacing);
        }

        // Apply Zink-specific environment variables if Zink renderer is selected
        if ([renderer hasPrefix:@"libOSMesa"]) {
            [ZinkConfig applyZinkEnvironmentFromPreferences];
            NSString *configSummary = [ZinkConfig activeConfigSummary];
            NSLog(@"[ZinkConfig] ========== Zink Renderer Active (Mesa 25) ==========");
            NSLog(@"[ZinkConfig] %@", configSummary);
            setenv("ZINK_ACTIVE_CONFIG", configSummary.UTF8String, 1);
        }

       
        if (isMobileGLRenderer(renderer.UTF8String)) {
            [MobileGLConfig applyEnvironmentFromPreferences];
            NSLog(@"[MobileGLConfig] %@", [MobileGLConfig activeConfigSummary]);
        } else {
            unsetenv("MOBILEGL_BACKEND_TYPE");
            unsetenv("MOBILEGL_LOG_FILE_PATH");
        }

        ame_renderer_t vulkanKind = ame_renderer_from_name(renderer.UTF8String);
        if (ame_renderer_is_vulkan_native(vulkanKind)) {
            // env first, the driver reads its config once when it is loaded
            const char *vulkanFile = ame_vulkan_library_file(vulkanKind);
            NSString *vulkanPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:
                                    [@"Frameworks/" stringByAppendingString:[NSString stringWithUTF8String:vulkanFile]]];
            if (vulkanKind == AME_RENDERER_KOSMICKRISP) {
                [KosmicKrispConfig applyEnvironmentFromPreferences];
            } else {
                [MoltenVKConfig applyEnvironmentFromPreferences];
            }

            ame_vk_preflight_t pf = ame_vk_preflight(vulkanPath.UTF8String);
            if (pf.ok) {
                NSLog(@"[Vulkan] %s Vulkan %u.%u.%u, %@", vulkanFile, pf.apiVersion >> 22, (pf.apiVersion >> 12) & 0x3ff, pf.apiVersion & 0xfff,
                      vulkanKind == AME_RENDERER_KOSMICKRISP ? [KosmicKrispConfig activeConfigSummary]
                                                             : [MoltenVKConfig activeConfigSummary]);
            } else {
                NSLog(@"[Vulkan] %s preflight failed: %s", vulkanFile, pf.error);
                vulkanUnavailable = YES;
                renderer = @"auto";
                setenv("AME_RENDERER", "auto", 1);
            }
        }

        // MobileGlues wants a writable dir for its log/cache, the default one is android's /sdcard
        if (!strcmp(renderer.UTF8String, "libmobileglues.dylib") && getenv("AME_HOME")) {
            NSString *mgDir = [NSString stringWithFormat:@"%s/mobileglues", getenv("AME_HOME")];
            [NSFileManager.defaultManager createDirectoryAtPath:mgDir withIntermediateDirectories:YES attributes:nil error:nil];
            setenv("MG_DIR_PATH", mgDir.UTF8String, 1);
        }

        // Pre-1.6 versions load window icons from assets/icons and abort
        // the whole launch when the files are missing (they are not part
        // of the normal download). Seed tiny placeholders if absent; the
        // icon is never visible on iOS.
        {
            static NSString *iconPNG = @"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
            NSData *iconData = [[NSData alloc] initWithBase64EncodedString:iconPNG options:0];
            NSArray<NSString *> *iconDirs = @[
                [NSString stringWithFormat:@"%s/instances/%@/%@/assets/icons",
                    getenv("AME_HOME"), getPrefObject(@"general.game_directory"),
                    [PLProfiles resolveKeyForCurrentProfile:@"gameDir"]],
                [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/minecraft/assets/icons"],
            ];
            for (NSString *dir in iconDirs) {
                [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                for (NSString *name in @[@"icon_16x16.png", @"icon_32x32.png"]) {
                    NSString *path = [dir stringByAppendingPathComponent:name];
                    if (![fm fileExistsAtPath:path]) {
                        [iconData writeToFile:path atomically:YES];
                        NSLog(@"[JavaLauncher] seeded missing window icon %@", path);
                    }
                }
            }
        }

        // Setup gameDir
        gameDir = [NSString stringWithFormat:@"%s/instances/%@/%@",
            getenv("AME_HOME"), getPrefObject(@"general.game_directory"),
            [PLProfiles resolveKeyForCurrentProfile:@"gameDir"]]
            .stringByStandardizingPath;
    } else {
        defaultJRETag = @"execute_jar";
        gameDir = @(getenv("GAME_DIR"));
        launchJar = YES;
        if (headlessJar) {
            // Run the installer's own main class on a classpath containing
            // only the installer jar. Routing it through PojavLauncher pulls
            // in launcher.jar (UIKit native registration) and LWJGL 3.3.3,
            // neither of which a console install needs, and the UIKit
            // RegisterNatives call segfaults the installer on Java 25.
            NSString *mainClassError = nil;
            installerMainClass = AMMainClassForJar(launchTarget, &mainClassError);
            if (!installerMainClass) {
                showDialog(localize(@"Error", nil), mainClassError ?: @"Invalid installer jar");
                return 1;
            }
            NSLog(@"[ForgeInstaller] running installer main class %@ directly, skipping launcher/LWJGL bootstrap",
                  installerMainClass);
            unsetenv("AME_RENDERER");
            unsetenv("AME_LWJGL_NATIVE_SUBFOLDER");
        } else {
            // same default a game without lwjglVersion gets
            lwjgl = [AMLWJGLVersions selectForRequiredVersion:nil versionId:nil].version;
        }
    }
    if (!lwjgl && !headlessJar) {
        UIKit_returnToSplitView();
        showDialog(localize(@"Error", nil), @"No LWJGL versions are listed in lwjgl_versions.txt, the app bundle is incomplete.");
        return 1;
    }
    if (lwjgl) NSLog(@"[JavaLauncher] Using LWJGL from %@", lwjgl.folder);
    NSLog(@"[JavaLauncher] Looking for Java %d or later", minVersion);
    NSString *javaHome = getSelectedJavaHome(defaultJRETag, minVersion);

    if (javaHome == nil) {
        if (!headlessJar) UIKit_returnToSplitView();
        BOOL isExecuteJar = [defaultJRETag isEqualToString:@"execute_jar"];
        id selected = PLProfiles.current.selectedProfile;
        NSString *selectedVersion = [selected isKindOfClass:NSDictionary.class] ? selected[@"lastVersionId"] : nil;
        showDialog(localize(@"Error", nil), [NSString stringWithFormat:localize(@"java.error.missing_runtime", nil),
            isExecuteJar ? [launchTarget lastPathComponent] : (selectedVersion ?: @"-"), minVersion]);
        return 1;
    } else if (!headlessJar && [javaHome hasPrefix:@(getenv("AME_HOME"))]) {
        // Copy libawt_xawt.dylib (the headless installer never opens AWT)
        NSString *dest = [NSString stringWithFormat:@"%@/lib/libawt_xawt.dylib", javaHome];
        NSString *source = [NSString stringWithFormat:@"%@/Frameworks/libawt_xawt.dylib", NSBundle.mainBundle.bundlePath];
        NSError *error;
        [fm removeItemAtPath:dest error:nil];
        [fm copyItemAtPath:source toPath:dest error:&error];
        if (error) {
            NSLog(@"[JavaLauncher] Copy libawt_xawt.dylib failed: %@", error.localizedDescription);
        }
    }

    setenv("JAVA_HOME", javaHome.UTF8String, 1);
    NSLog(@"[JavaLauncher] JAVA_HOME has been set to %@", javaHome);

    int allocmem;
    if (getPrefBool(@"java.auto_ram")) {
        CGFloat autoRatio = getEntitlementValue(@"com.apple.private.memorystatus") ? 0.4 : 0.25;
        allocmem = roundf((NSProcessInfo.processInfo.physicalMemory >> 20) * autoRatio);
    } else {
        allocmem = getPrefInt(@"java.allocated_memory");
    }
    NSLog(@"[JavaLauncher] Max RAM allocation is set to %d MB", allocmem);
    if (!validateVirtualMemorySpace(allocmem)) {
        if (!headlessJar) UIKit_returnToSplitView();
        if (getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit")) {
            showDialog(localize(@"Error", nil), @"Insufficient contiguous virtual memory space. Lower memory allocation and try again.");
        } else {
            showDialog(localize(@"Error", nil), @"Insufficient contiguous virtual memory space. Increased Memory Limit entitlement is missing, please add it via GetMoreRam app.");
        }
        return 1;
    }

    NSString *graphicsBackend = nil;
    if (gameHasVulkanBackend) {
        BOOL vulkanRuns = !vulkanUnavailable && ame_renderer_is_vulkan_native(ame_renderer_from_name(getenv("AME_RENDERER")));
        if (vulkanRuns) {
            // Vulkan-only renderers have no GL to fall back to
            graphicsBackend = @"vulkan";
        } else if (vulkanUnavailable) {
            // the Vulkan driver failed its preflight, a saved "vulkan" could never start
            graphicsBackend = @"opengl";
        }
        // any other renderer (MobileGL, Zink, ...): leave options.txt alone so the in-game
        // Graphics API choice is kept between launches (#42)
        NSLog(@"[JavaLauncher] preferredGraphicsBackend=%@", graphicsBackend ?: @"(untouched)");
    }
    // the SDL shims read this: a Vulkan run must not create a GL window or a GL context
    if (graphicsBackend != nil) {
        setenv("AME_GRAPHICS_BACKEND", graphicsBackend.UTF8String, 1);
    } else {
        unsetenv("AME_GRAPHICS_BACKEND");
    }
    if (headlessJar) {
        // The installer has no window: setupOptions asserts windowWidth/windowHeight
        // and writes game options, neither of which a console install needs.
        NSLog(@"[ForgeInstaller] skipping game options setup for headless install");
    } else {
        [MinecraftOptionUtils setupOptionsAtGameDir:gameDir graphicsBackend:graphicsBackend];
    }

    /*
     * What the game itself asks for decides how a GL context is served. MinecraftOptionUtils only
     * fills a missing graphicsApi, so a saved "opengl" survives a Vulkan-only renderer preference.
     */
    NSString *gameApi = headlessJar ? nil : AMGameGraphicsApi(gameDir, graphicsBackend ?: @"default");
    if (gameApi) setenv("AME_GAME_GRAPHICS_API", gameApi.UTF8String, 1);
    else unsetenv("AME_GAME_GRAPHICS_API");
    BOOL gameWantsOpenGL = [gameApi caseInsensitiveCompare:@"opengl"] == NSOrderedSame;
    BOOL rendererIsVulkanDriver = ame_renderer_is_vulkan_native(ame_renderer_from_name(getenv("AME_RENDERER")));
    if (gameWantsOpenGL && rendererIsVulkanDriver) {
        // a Vulkan driver has no GL of its own, zink is the only way to give the game a real context
        setenv("AME_GL_FROM_ZINK", "1", 1);
        // the same environment the renderer-is-Zink path applies, before any OSMesa call happens
        [ZinkConfig applyZinkEnvironmentFromPreferences];
        NSString *zinkSummary = [ZinkConfig activeConfigSummary];
        NSLog(@"[ZinkConfig] ========== Zink GL bridge for OpenGL mode ==========");
        NSLog(@"[ZinkConfig] %@", zinkSummary);
        setenv("ZINK_ACTIVE_CONFIG", zinkSummary.UTF8String, 1);
        NSLog(@"[JavaLauncher] game wants OpenGL on a Vulkan driver, serving GL from Zink");
    } else {
        unsetenv("AME_GL_FROM_ZINK");
    }
    
    int margc = -1;
    const char *margv[1000];

    margv[++margc] = [NSString stringWithFormat:@"%@/bin/java", javaHome].UTF8String;
    if (!headlessJar) margv[++margc] = "-XstartOnFirstThread";
    if (!launchJar) {
        margv[++margc] = "-Djava.system.class.loader=net.kdt.pojavlaunch.PojavClassLoader";
    }
    margv[++margc] = "-Xms128M";
    margv[++margc] = [NSString stringWithFormat:@"-Xmx%dM", allocmem].UTF8String;
    
    NSString *frameworksPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks"];
    NSString *lwjglNativeSubfolder = lwjgl.nativeSubfolder;
    NSString *javaLibraryPath = frameworksPath;
    if (lwjglNativeSubfolder) {
        javaLibraryPath = [NSString stringWithFormat:@"%@:%@",
                            [frameworksPath stringByAppendingPathComponent:lwjglNativeSubfolder],
                            frameworksPath];
        // sdl3_hook finds libSDL3 through this
        setenv("AME_LWJGL_NATIVE_SUBFOLDER", lwjglNativeSubfolder.UTF8String, 1);
    }
    margv[++margc] = [NSString stringWithFormat:@"-Djava.library.path=%@", javaLibraryPath].UTF8String;

    // JNA unpacks libjnidispatch into a cache directory outside the app bundle and iOS will not dlopen
    // it from there ("code signature invalid"), which is what happens whenever the dyld library
    // validation bypass cannot run (TXM devices). The dispatch library in Frameworks is already part of
    // the bundle, so hand that one to JNA instead. Older games keep the old path: they ask for a JNA we
    // still substitute with the 5.13.0 jar and never hit this.
    NSString *jnaVersion = [targetInfo[@"jnaVersion"] isKindOfClass:NSString.class] ? targetInfo[@"jnaVersion"] : nil;
    if (jnaVersion.length > 0) {
        NSArray<NSString *> *jnaParts = [jnaVersion componentsSeparatedByString:@"."];
        int jnaMajor = jnaParts.count > 0 ? jnaParts[0].intValue : 0;
        int jnaMinor = jnaParts.count > 1 ? jnaParts[1].intValue : 0;
        if (jnaMajor > 5 || (jnaMajor == 5 && jnaMinor > 13)) {
            margv[++margc] = "-Djna.nounpack=true";
            margv[++margc] = [NSString stringWithFormat:@"-Djna.boot.library.path=%@", frameworksPath].UTF8String;
            NSLog(@"[JavaLauncher] JNA %@ keeps its own jar, loading the bundled dispatch library from Frameworks", jnaVersion);
        }
    }

    // Distant Horizons shades three native libraries and unpacks them into tmp at runtime, which iOS
    // refuses to dlopen for the same reason as JNA above. The app ships iOS builds of all three in
    // Frameworks, so point every loader at the bundled copy and nothing gets extracted.
    for (NSString *candidate in headlessJar ? @[] : [fm contentsOfDirectoryAtPath:frameworksPath error:nil]) {
        if ([candidate hasPrefix:@"libzstd-jni_dh-"] && [candidate hasSuffix:@".dylib"]) {
            margv[++margc] = [NSString stringWithFormat:@"-DZstdNativePath=%@/%@", frameworksPath, candidate].UTF8String;
            NSLog(@"[JavaLauncher] zstd-jni loads %@ from Frameworks", candidate);
            break;
        }
    }
    // dh_sqlite is a repackaged sqlite-jdbc loader and honours the same lib.path/lib.name properties
    if (!headlessJar && [fm fileExistsAtPath:[frameworksPath stringByAppendingPathComponent:@"libsqlitejdbc.dylib"]]) {
        margv[++margc] = [NSString stringWithFormat:@"-Ddh_sqlite.lib.path=%@", frameworksPath].UTF8String;
        margv[++margc] = "-Ddh_sqlite.lib.name=libsqlitejdbc.dylib";
        NSLog(@"[JavaLauncher] dh_sqlite loads libsqlitejdbc.dylib from Frameworks");
    }
    // lz4-java only asks System.loadLibrary("lz4-java"), and Frameworks is already on java.library.path

    // Simple Voice Chat's opus4j/rnnoise4j/speex4j/lame4j extract mac-aarch64
    // natives into tmp and System.load them from there; the mac Opus copy
    // crashes inside the encoder on mic audio and the others can be rejected
    // for their signature. The app ships iOS arm64 builds of all four in
    // Frameworks and the patchjna agent rewrites each LibraryLoader's
    // System.load to open the bundled copy (VoiceNativeRemap). Point it at
    // Frameworks explicitly; it falls back to java.library.path, which
    // already contains Frameworks, and to the mod's own library if a bundled
    // copy is missing. Audio only, so this applies to every renderer.
    if (!headlessJar && [fm fileExistsAtPath:[frameworksPath stringByAppendingPathComponent:@"libopus4j.dylib"]]) {
        margv[++margc] = [NSString stringWithFormat:@"-Damethyst.voicechat.libs=%@", frameworksPath].UTF8String;
        NSLog(@"[JavaLauncher] voicechat natives load from Frameworks");
    }

    if (!headlessJar) {
    // video.resolution (percent) for the SDL path, java shrinks the pixel size it reports to minecraft
    margv[++margc] = [NSString stringWithFormat:@"-Damethyst.resolutionScale=%.3f", getPrefFloat(@"video.resolution") / 100.0].UTF8String;

    margv[++margc] = "-Damethyst.noUpcalls=true";
    }

    if (lwjglNativeSubfolder) {
        NSString *sdlDylibPath = [[frameworksPath stringByAppendingPathComponent:lwjglNativeSubfolder] stringByAppendingPathComponent:@"libSDL3_controlify.dylib"];
        if ([fm fileExistsAtPath:sdlDylibPath]) {
            margv[++margc] = [NSString stringWithFormat:@"-Ddev.isxander.sdl.library=%@", sdlDylibPath].UTF8String;
        }
    }
    if (!headlessJar) margv[++margc] = [NSString stringWithFormat:@"-Dpojav.lwjglVersion=%@", lwjgl.folder].UTF8String;
    margv[++margc] = [NSString stringWithFormat:@"-Duser.dir=%@", gameDir].UTF8String;
    margv[++margc] = [NSString stringWithFormat:@"-Duser.home=%s", getenv("AME_HOME")].UTF8String;
    margv[++margc] = [NSString stringWithFormat:@"-Duser.timezone=%@", NSTimeZone.localTimeZone.name].UTF8String;
    if (!headlessJar) {
        margv[++margc] = [NSString stringWithFormat:@"-DUIScreen.maximumFramesPerSecond=%d", (int)UIScreen.mainScreen.maximumFramesPerSecond].UTF8String;
        margv[++margc] = "-Dorg.lwjgl.glfw.checkThread0=false";
        margv[++margc] = "-Dorg.lwjgl.system.allocator=system";
    }
    //margv[++margc] = "-Dorg.lwjgl.util.NoChecks=true";
    margv[++margc] = "-Dlog4j2.formatMsgNoLookups=true";

    // minecraft runs with no log4j config here so everything under ERROR vanishes, give it a plain console one
    {
        NSString *logCfg = [NSString stringWithFormat:@"%s/log4j2-ame.xml", getenv("AME_HOME")];
        NSString *xml = @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            "<Configuration status=\"WARN\">\n"
            "<Appenders><Console name=\"Console\" target=\"SYSTEM_OUT\" direct=\"true\">\n"
            "<PatternLayout pattern=\"[%d{HH:mm:ss}] [%t/%level] (%logger{1}) %msg{nolookups}%n\"/>\n"
            "</Console></Appenders>\n"
            "<Loggers><Root level=\"info\"><AppenderRef ref=\"Console\"/></Root></Loggers>\n"
            "</Configuration>\n";
        if ([xml writeToFile:logCfg atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            margv[++margc] = [NSString stringWithFormat:@"-Dlog4j.configurationFile=%@", logCfg].UTF8String;
            margv[++margc] = [NSString stringWithFormat:@"-Damethyst.log4jConfig=%@", logCfg].UTF8String;
        }
    }

    // Preset OpenGL libname
    const char *glLibName = headlessJar ? NULL : getenv("AME_RENDERER");
    if (glLibName) {
        if (!strcmp(glLibName, "auto") || ame_renderer_is_vulkan_native(ame_renderer_from_name(glLibName))
                || ame_renderer_from_name(glLibName) == AME_RENDERER_METALLUM) {
            // workaround only applies to 1.20.2+, MoltenVK games that ask for GL land here too
            glLibName = RENDERER_NAME_MTL_ANGLE;
        }
        margv[++margc] = [NSString stringWithFormat:@"-Dorg.lwjgl.opengl.libname=%s", glLibName].UTF8String;
    }

    // DEFAULT can select Vulkan at runtime. The bridge also checks the SDL
    // window flags and the actual loader before binding a host surface.
    BOOL allowHostSurface = !headlessJar && gameHasVulkanBackend && !vulkanUnavailable &&
        ame_renderer_from_name(getenv("AME_RENDERER")) != AME_RENDERER_KOSMICKRISP;
    if (!headlessJar) AMConfigureVulkanSurface(allowHostSurface);
    if (allowHostSurface) margv[++margc] = "-Damethyst.vulkanGeometry=true";
    // read by GLFWVulkan.glfwVulkanSupported, absent means yes
    if (vulkanUnavailable) margv[++margc] = "-Dame.vulkan.available=false";

    // LWJGL's bare dylib lookup does not search Frameworks, so give it the bundled path of the selected driver
    ame_renderer_t lwjglVulkanKind = ame_renderer_from_name(getenv("AME_RENDERER"));
    NSString *bundledVulkan = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:
                               [@"Frameworks/" stringByAppendingString:[NSString stringWithUTF8String:ame_vulkan_library_file(lwjglVulkanKind)]]];
    if (!headlessJar && [fm fileExistsAtPath:bundledVulkan]) {
        margv[++margc] = [NSString stringWithFormat:@"-Dame.vulkan.libpath=%@", bundledVulkan].UTF8String;
    }

    NSString *librariesPath = [NSString stringWithFormat:@"%@/libs", NSBundle.mainBundle.bundlePath];
    if (lwjglVersionMismatch) {
        // Sodium refuses to start when the game asks for a newer LWJGL than the bundled one (#48)
        margv[++margc] = "-Dsodium.checks.issue2561=false";
    }
    if (headlessJar) {
        // Game agents are not needed to install Forge/NeoForge, and the DNS
        // injector is incompatible with newer Java (it crashes the installer
        // on Java 25). Keep the installer JVM clean.
        NSLog(@"[ForgeInstaller] skipping game javaagents for headless install");
    } else {
        margv[++margc] = [NSString stringWithFormat:@"-javaagent:%@/patchjna_agent.jar=", librariesPath].UTF8String;
        if (!getenv("AME_METALLUM")) {
            for (NSString *staleName in @[@"MetalUniversal-1.0.4.jar",
                                          @"MetalUniversal-1.0.2+mc26.4.1.jar"]) {
                NSString *staleMod = [[gameDir stringByAppendingPathComponent:@"mods"]
                    stringByAppendingPathComponent:staleName];
                if ([fm fileExistsAtPath:staleMod]) {
                    [fm removeItemAtPath:staleMod error:nil];
                    NSLog(@"[Metallum] removed bundled Fabric mod (renderer is not Metal): %@", staleMod);
                }
            }
        }
        if (getenv("AME_METALLUM")) {
            // Decision table (Metal selected):
            //   Fabric + 26.4.1+ (26.4.x patch >= 1): no javaagent at all;
            //     the bundled MetalUniversal 1.0.2+mc26.4.1 Fabric mod is
            //     the Metal backend and carries the Iris bridge. The agent
            //     has no 26.4 Iris class set and does not stand aside
            //     usefully there, so adding it only breaks Iris.
            //   Fabric + 26.2: unchanged -- agent added (it detects Fabric
            //     Loader and steps aside) + MetalUniversal 1.0.4 mod.
            //   Vanilla / other loaders / other 26.x: agent path as
            //     before, and both bundled mods are removed from mods/ so
            //     a profile switch cannot inherit the wrong one. Iris on
            //     those versions stays blocked by the UI warning.
            NSString *agent = [NSString stringWithFormat:@"%@/metallum_agent.jar", librariesPath];
            // mcVersion stays truncated to 26.<minor>: the agent picks its
            // class set from metallum.mc.version and expects e.g. 26.4,
            // not 26.4.1. fullVersion keeps the patch level for gating
            // the bridge mod, whose fabric.mod.json requires ~26.4.1-
            // (bare 26.4 would stop Fabric at a dependency error).
            NSString *mcVersion = nil;
            NSString *fullVersion = nil;
            for (NSString *candidate in @[targetInfo[@"inheritsFrom"] ?: @"", targetInfo[@"id"] ?: @""]) {
                if (![candidate isKindOfClass:NSString.class]) continue;
                NSRange r = [candidate rangeOfString:@"26\\.[0-9]+(\\.[0-9]+)?"
                    options:NSRegularExpressionSearch];
                // Keep the longest match: inheritsFrom may carry the
                // truncated 26.4 while the Fabric id carries 26.4.1, and
                // the patch level is what gates the bridge mod.
                if (r.location != NSNotFound && r.length > fullVersion.length) {
                    fullVersion = [candidate substringWithRange:r];
                    NSArray<NSString *> *parts = [fullVersion componentsSeparatedByString:@"."];
                    mcVersion = [NSString stringWithFormat:@"%@.%@", parts[0], parts[1]];
                }
            }
            BOOL isFabric = NO;
            for (NSString *candidate in @[targetInfo[@"id"] ?: @"",
                                          targetInfo[@"inheritsFrom"] ?: @"",
                                          targetInfo[@"mainClass"] ?: @""]) {
                if ([candidate isKindOfClass:NSString.class] &&
                    [candidate rangeOfString:@"fabric"
                        options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    isFabric = YES;
                    break;
                }
            }
            NSArray<NSString *> *fullParts = [fullVersion componentsSeparatedByString:@"."];
            BOOL is2641Plus = fullParts.count == 3 &&
                [fullParts[0] isEqualToString:@"26"] &&
                [fullParts[1] isEqualToString:@"4"] &&
                fullParts[2].intValue >= 1;
            BOOL fabricMod2641 = isFabric && is2641Plus;
            BOOL fabricMod262 = isFabric && [mcVersion isEqualToString:@"26.2"];
            NSLog(@"[Metallum] path=%@ mc=%@ fabric=%@",
                  fabricMod2641 ? @"fabric-mod-26.4.1"
                      : (fabricMod262 ? @"fabric-mod-26.2" : @"agent"),
                  fullVersion ?: @"unknown",
                  isFabric ? @"YES" : @"NO");
            // without add-opens the agent/mod cannot define its classes
            // and the game silently stays on OpenGL
            margv[++margc] = "--add-opens=java.base/java.lang=ALL-UNNAMED";
            // Point LWJGL's SPIRV-Cross loader at the Frameworks copy.
            // The agent/mod configureBundledSpvcLibrary would otherwise
            // extract libspvc into $POJAV_HOME and set this property
            // to that path, and iOS refuses to dlopen it from there
            // (SPIRV-Cross setup failed). The embedded copy is also
            // stripped from the agent jar at build time, so this
            // property is what decides. Needed on the mod path too,
            // which is why it lives outside the agent block below.
            NSString *spvcPath = [[NSBundle.mainBundle.bundlePath
                stringByAppendingPathComponent:@"Frameworks"]
                stringByAppendingPathComponent:@"libspvc.dylib"];
            margv[++margc] = [NSString stringWithFormat:@"-Dorg.lwjgl.spvc.libname=%@", spvcPath].UTF8String;
            NSLog(@"[Metallum] org.lwjgl.spvc.libname=%@", spvcPath);
            if (!fabricMod2641 && [fm fileExistsAtPath:agent]) {
                // The agent picks its class set from metallum.mc.version.
                // Without it, it cannot see renderpearl on the game
                // classloader, falls back to the 26.2 set, its Metal
                // classes fail to define (NoClassDefFoundError
                // GpuSurfaceBackend etc.) and the game boots on Vulkan.
                // The Iris bridge flag is agent-path only; the version
                // property is also set on the mod path below (full
                // version there) so logs and any future bridge check
                // see the same signal on every Metal path.
                if (mcVersion) {
                    margv[++margc] = [NSString stringWithFormat:@"-Dmetallum.mc.version=%@", mcVersion].UTF8String;
                    NSLog(@"[Metallum] metallum.mc.version=%@", mcVersion);
                } else {
                    NSLog(@"[Metallum] WARNING: could not derive 26.x version from id=%@ inheritsFrom=%@",
                          targetInfo[@"id"], targetInfo[@"inheritsFrom"]);
                }
                // The agent defaults its Iris bridge on (the marker file
                // ships inside its jar), which swaps the 26.2 class set
                // for the Iris variant even when Iris is not installed.
                // Only enable the bridge when an Iris jar is actually in
                // the profile mods folder. The bridge only ships a 26.2
                // class set (classes262iris in the agent jar, marker
                // metallum_iris.mode says "26.2"), so on 26.3/26.4 there
                // is no Iris variant to swap in and Iris itself rejects
                // the Metal backend at renderer init. Keep the flag off
                // there so the log does not claim a bridge that cannot
                // run; the launcher blocks that combination up front
                // (except Fabric 26.4.1+, which never reaches this block).
                BOOL irisInstalled = NO;
                NSString *modsScanDir = [gameDir stringByAppendingPathComponent:@"mods"];
                for (NSString *file in [fm contentsOfDirectoryAtPath:modsScanDir error:nil]) {
                    NSString *lower = file.lowercaseString;
                    if ([lower hasPrefix:@"iris"] && [lower hasSuffix:@".jar"]) {
                        irisInstalled = YES;
                        break;
                    }
                }
                BOOL irisBridge = irisInstalled && [mcVersion isEqualToString:@"26.2"];
                margv[++margc] = irisBridge
                    ? "-Dmetallum.iris.bridge=1"
                    : "-Dmetallum.iris.bridge=0";
                NSLog(@"[Metallum] iris bridge=%@ (Iris mod %@, mc %@)",
                      irisBridge ? @"on" : @"off",
                      irisInstalled ? @"installed" : @"not installed",
                      mcVersion ?: @"unknown");
                margv[++margc] = [NSString stringWithFormat:@"-javaagent:%@", agent].UTF8String;
                NSLog(@"[Metallum] javaagent added: %@", agent);
            } else if (fabricMod2641) {
                NSLog(@"[Metallum] javaagent omitted: Fabric %@ uses the bundled MetalUniversal mod",
                      fullVersion);
                // Zero-cost consistency with the agent path: the bridge
                // mod does not read this today, but logs and any future
                // bridge/diagnostic check should not have to guess the
                // version on the one path that omits the agent. Full
                // version here (26.4.1), unlike the agent's truncated
                // class-set key (26.4).
                margv[++margc] = [NSString stringWithFormat:@"-Dmetallum.mc.version=%@", fullVersion].UTF8String;
                NSLog(@"[Metallum] metallum.mc.version=%@", fullVersion);
            }
            // Install exactly the bundled mod matching this path, remove
            // the other (and both on the plain agent path). 1.0.4 only
            // supports 26.2 and 1.0.2+mc26.4.1 only 26.4.1+; each jar's
            // fabric.mod.json would stop Fabric at a dependency error on
            // the wrong version, so a stale copy must never survive.
            NSString *modsDir = [gameDir stringByAppendingPathComponent:@"mods"];
            NSString *wantedMod = fabricMod2641 ? @"MetalUniversal-1.0.2+mc26.4.1.jar"
                : (fabricMod262 ? @"MetalUniversal-1.0.4.jar" : nil);
            for (NSString *modName in @[@"MetalUniversal-1.0.4.jar",
                                        @"MetalUniversal-1.0.2+mc26.4.1.jar"]) {
                NSString *installedMod = [modsDir stringByAppendingPathComponent:modName];
                if ([modName isEqualToString:wantedMod]) {
                    NSString *preloadMod = [NSBundle.mainBundle.bundlePath
                        stringByAppendingPathComponent:
                            [@"mods_preload" stringByAppendingPathComponent:modName]];
                    if ([fm fileExistsAtPath:preloadMod]) {
                        [fm createDirectoryAtPath:modsDir withIntermediateDirectories:YES attributes:nil error:nil];
                        [fm removeItemAtPath:installedMod error:nil];
                        if ([fm copyItemAtPath:preloadMod toPath:installedMod error:nil]) {
                            NSLog(@"[Metallum] Fabric mod installed (%@): %@", fullVersion, installedMod);
                        } else {
                            NSLog(@"[Metallum] Fabric mod copy failed: %@", installedMod);
                        }
                    } else {
                        NSLog(@"[Metallum] WARNING: bundled Fabric mod missing from app: %@", preloadMod);
                    }
                } else if ([fm fileExistsAtPath:installedMod]) {
                    [fm removeItemAtPath:installedMod error:nil];
                    NSLog(@"[Metallum] removed stale bundled Fabric mod (this is %@): %@",
                          fullVersion ?: @"unknown", installedMod);
                }
            }
        }
        if(getPrefBool(@"general.cosmetica")) {
            margv[++margc] = [NSString stringWithFormat:@"-javaagent:%@/arc_dns_injector.jar=23.95.137.176", librariesPath].UTF8String;
        }
    }

    // Workaround random stack guard allocation crashes
    margv[++margc] = "-XX:+UnlockExperimentalVMOptions";
    margv[++margc] = "-XX:+DisablePrimordialThreadGuardPages";

    // On iOS 26, use mirror mapped JIT by default
    if (@available(iOS 26.0, *)) {
        margv[++margc] = "-XX:+MirrorMappedCodeCache";
    }

    // Disable Forge 1.16.x early progress window
    margv[++margc] = "-Dfml.earlyprogresswindow=false";

    // Load java
    NSString *libjlipath8 = [NSString stringWithFormat:@"%@/lib/jli/libjli.dylib", javaHome]; // java 8
    NSString *libjlipath11 = [NSString stringWithFormat:@"%@/lib/libjli.dylib", javaHome]; // java 11+
    BOOL isJava8 = [fm fileExistsAtPath:libjlipath8];
    setenv("INTERNAL_JLI_PATH", (isJava8 ? libjlipath8 : libjlipath11).UTF8String, 1);
    void* libjli = dlopen(getenv("INTERNAL_JLI_PATH"), RTLD_GLOBAL);

    if (!libjli) {
        const char *error = dlerror();
        NSLog(@"[Init] JLI lib = NULL: %s", error);
        if (!headlessJar) UIKit_returnToSplitView();
        showDialog(localize(@"Error", nil), @(error));
        return 1;
    }

    if (headlessJar) {
        // Forge/NeoForge client installation is a console action with
        // --installClient. True headless mode keeps Swing from ever opening
        // the black Java GUI / "Building Processor" window.
        margv[++margc] = "-Djava.awt.headless=true";
    } else {
    // Setup Caciocavallo
    margv[++margc] = "-Djava.awt.headless=false";
    margv[++margc] = "-Dcacio.font.fontmanager=sun.awt.X11FontManager";
    margv[++margc] = "-Dcacio.font.fontscaler=sun.font.FreetypeFontScaler";
    margv[++margc] = [NSString stringWithFormat:@"-Dcacio.managed.screensize=%dx%d", width, height].UTF8String;
    margv[++margc] = "-Dswing.defaultlaf=javax.swing.plaf.metal.MetalLookAndFeel";
    if (isJava8) {
        // Setup Caciocavallo
        margv[++margc] = "-Dawt.toolkit=net.java.openjdk.cacio.ctc.CTCToolkit";
        margv[++margc] = "-Djava.awt.graphicsenv=net.java.openjdk.cacio.ctc.CTCGraphicsEnvironment";
    } else {
        // Required by Cosmetica to inject DNS
        margv[++margc] = "--add-opens=java.base/java.net=ALL-UNNAMED";

        // Setup Caciocavallo
        margv[++margc] = "-Dawt.toolkit=com.github.caciocavallosilano.cacio.ctc.CTCToolkit";
        margv[++margc] = "-Djava.awt.graphicsenv=com.github.caciocavallosilano.cacio.ctc.CTCGraphicsEnvironment";

        // Required by Caciocavallo17 to access internal API
        margv[++margc] = "--add-exports=java.desktop/java.awt=ALL-UNNAMED";
        margv[++margc] = "--add-exports=java.desktop/java.awt.peer=ALL-UNNAMED";
        margv[++margc] = "--add-exports=java.desktop/sun.awt.image=ALL-UNNAMED";
        margv[++margc] = "--add-exports=java.desktop/sun.java2d=ALL-UNNAMED";
        margv[++margc] = "--add-exports=java.desktop/java.awt.dnd.peer=ALL-UNNAMED";
        margv[++margc] = "--add-exports=java.desktop/sun.awt=ALL-UNNAMED";
        margv[++margc] = "--add-exports=java.desktop/sun.awt.event=ALL-UNNAMED";
        margv[++margc] = "--add-exports=java.desktop/sun.awt.datatransfer=ALL-UNNAMED";
        margv[++margc] = "--add-exports=java.desktop/sun.font=ALL-UNNAMED";
        margv[++margc] = "--add-exports=java.base/sun.security.action=ALL-UNNAMED";
        margv[++margc] = "--add-opens=java.base/java.util=ALL-UNNAMED";
        margv[++margc] = "--add-opens=java.desktop/java.awt=ALL-UNNAMED";
        margv[++margc] = "--add-opens=java.desktop/sun.font=ALL-UNNAMED";
        margv[++margc] = "--add-opens=java.desktop/sun.java2d=ALL-UNNAMED";
        margv[++margc] = "--add-opens=java.base/java.lang.reflect=ALL-UNNAMED";

        // TODO: workaround, will be removed once the startup part works without PLaunchApp
        margv[++margc] = "--add-exports=cpw.mods.bootstraplauncher/cpw.mods.bootstraplauncher=ALL-UNNAMED";
    }
    }

    if (!headlessJar) {
    // Add Caciocavallo bootclasspath
    NSString *cacio_classpath = [NSString stringWithFormat:@"-Xbootclasspath/%s", isJava8 ? "p" : "a"];
    NSString *cacio_libs_path = [NSString stringWithFormat:@"%@/libs_caciocavallo%s", NSBundle.mainBundle.bundlePath, isJava8 ? "" : "17"];
    NSArray *files = [fm contentsOfDirectoryAtPath:cacio_libs_path error:nil];
    for(NSString *file in files) {
        if ([file hasSuffix:@".jar"]) {
            cacio_classpath = [NSString stringWithFormat:@"%@:%@/%@", cacio_classpath, cacio_libs_path, file];
        }
    }
    margv[++margc] = cacio_classpath.UTF8String;
    }

    // FIXME: the JVM arg is deprecated; and it is currently broken for Java 25
    if (!getenv("JVM_KEEP_UseCompressedClassPointers") || !getEntitlementValue(@"com.apple.developer.kernel.extended-virtual-addressing")) {
        // In jailed environment, where extended virtual addressing entitlement isn't
        // present (for free dev account), allocating compressed space fails.
        // FIXME: does extended VA allow allocating compressed class space?
        margv[++margc] = "-XX:-UseCompressedClassPointers";
    }

    if (targetInfo) {
        for (NSString *arg in targetInfo[@"arguments"][@"jvm_processed"]) {
            margv[++margc] = arg.UTF8String;
        }
    }

    if (headlessJar) {
        NSLog(@"[ForgeInstaller] skipping custom JVM flags for headless install");
    } else {
        init_loadCustomJvmFlags(&margc, (const char **)margv);
    }
    // Fabric 0.20.1 filters disabled IDs before discovering nested mods.
    // Preserve the effective user list and leave the instance files untouched.
    if ([launchTarget isKindOfClass:NSDictionary.class] &&
        ([launchTarget[@"id"] isEqual:@"26.4"] || [launchTarget[@"inheritsFrom"] isEqual:@"26.4"])) {
        if ([getPrefObject(@"control.touch_input_mode") isEqual:@"original"]) {
            NSString *prefix = @"-Dfabric.debug.disableModIds=";
            NSString *ids = @"";
            for (int i = margc; i > 0; --i) {
                if (strncmp(margv[i], prefix.UTF8String, prefix.length) == 0) {
                    ids = @(margv[i] + prefix.length);
                    break;
                }
            }
            if (![[ids componentsSeparatedByString:@","] containsObject:@"touchcontroller"]) {
                NSString *option = [NSString stringWithFormat:@"%@%@%@touchcontroller",
                                    prefix, ids, ids.length ? @"," : @""];
                margv[++margc] = option.UTF8String;
            }
            margv[++margc] = "-Damethyst.sdl.directTouch=false";
        } else {
            // TouchController otherwise tries its platform-specific iOS backend first.
            setenv("TOUCHCONTROLLER_PREFER_SDL_PLATFORM", "1", 0);
            margv[++margc] = "-Damethyst.sdl.directTouch=true";
        }
    }
    NSLog(@"[Init] Found JLI lib");

    if (headlessJar) {
        // Installer jar only on the classpath, its own main class, and just
        // the install arguments (--installClient <gameDir>). No libs/*
        // (launcher.jar/LWJGL) and no PojavLauncher in between.
        margv[++margc] = "-cp";
        margv[++margc] = [launchTarget UTF8String];
        margv[++margc] = installerMainClass.UTF8String;
        for (NSString *argument in jarArguments) {
            margv[++margc] = argument.UTF8String;
        }
    } else {
        NSString *classpath;
        if (lwjglNativeSubfolder) {
            classpath = [NSString stringWithFormat:@"%@/%@/*:%@/*",
                         librariesPath, lwjglNativeSubfolder, librariesPath];
        } else {
            classpath = [NSString stringWithFormat:@"%@/*", librariesPath];
        }
        if (launchJar) {
            classpath = [classpath stringByAppendingFormat:@":%@", launchTarget];
        }
        margv[++margc] = "-cp";
        margv[++margc] = classpath.UTF8String;
        margv[++margc] = "net.kdt.pojavlaunch.PojavLauncher";

        if (launchJar) {
            margv[++margc] = "-jar";
        } else {
            margv[++margc] = username.UTF8String;
        }

        if (targetInfo) {
            margv[++margc] = [targetInfo[@"id"] UTF8String];
        } else {
            margv[++margc] = [launchTarget UTF8String];
            for (NSString *argument in jarArguments) {
                margv[++margc] = argument.UTF8String;
            }
        }
    }
    //margv[++margc] = "ghidra.GhidraRun";

    pJLI_Launch = (JLI_Launch_func *)dlsym(libjli, "JLI_Launch");

    if (NULL == pJLI_Launch) {
        NSLog(@"[Init] JLI_Launch = NULL");
        return -2;
    }

    NSLog(@"[Init] Calling JLI_Launch");

    // Cr4shed known issue: exit after crash dump,
    // reset signal handler so that JVM can catch them
    signal(SIGSEGV, SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    signal(SIGBUS, SIG_DFL);
    signal(SIGILL, SIG_DFL);
    signal(SIGFPE, SIG_DFL);

    // Free split VC
    tmpRootVC = nil;

    return pJLI_Launch(++margc, margv,
                   0, NULL, // sizeof(const_jargs) / sizeof(char *), const_jargs,
                   0, NULL, // sizeof(const_appclasspath) / sizeof(char *), const_appclasspath,
                   // These values are ignored in Java 17, so keep it anyways
                   "1.8.0-internal",
                   "1.8",

                   "java", "openjdk",
                   /* (const_jargs != NULL) ? JNI_TRUE : */ JNI_FALSE,
                   JNI_TRUE, JNI_FALSE, JNI_TRUE);
}

int launchJVM(NSString *username, id launchTarget, int width, int height, int minVersion) {
    return launchJVMInternal(username, launchTarget, width, height, minVersion, nil, NO);
}

int launchHeadlessInstallerJVM(NSString *jarPath, NSArray<NSString *> *arguments, int minVersion) {
    NSLog(@"[ForgeInstaller] headless install starting: %@ %@", jarPath, arguments);
    // AME_SKIP_JNI_GLFW is set by JavaGUIViewController for the GUI path;
    // the headless path never presents it, so set it here instead.
    setenv("AME_SKIP_JNI_GLFW", "1", 1);
    return launchJVMInternal(nil, jarPath, 0, 0, minVersion, arguments, YES);
}
