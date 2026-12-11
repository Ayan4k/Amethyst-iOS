#import <SafariServices/SafariServices.h>

#include "jni.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include "external/fishhook/fishhook.h"
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>
#include <dirent.h>

#include <pthread.h>

#include "utils.h"

// Foreground/background gate. appIsForeground lives in environ.h (shared with
// the render bridges) but all writes/waits go through these functions so the
// render thread can block until the app is active again without a busy loop.
static pthread_mutex_t s_foregroundMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t s_foregroundCond = PTHREAD_COND_INITIALIZER;

void pojavSetAppForeground(BOOL foreground) {
    pthread_mutex_lock(&s_foregroundMutex);
    __atomic_store_n(&appIsForeground, foreground, __ATOMIC_RELEASE);
    pthread_cond_broadcast(&s_foregroundCond);
    pthread_mutex_unlock(&s_foregroundMutex);
}

void pojavWaitForAppForeground(void) {
    // runs once per swap, skip the mutex while the app is active
    if (__atomic_load_n(&appIsForeground, __ATOMIC_ACQUIRE)) return;
    pthread_mutex_lock(&s_foregroundMutex);
    while (!__atomic_load_n(&appIsForeground, __ATOMIC_ACQUIRE)) {
        pthread_cond_wait(&s_foregroundCond, &s_foregroundMutex);
    }
    pthread_mutex_unlock(&s_foregroundMutex);
}


CFTypeRef SecTaskCopyValueForEntitlement(void* task, NSString* entitlement, CFErrorRef  _Nullable *error);
void* SecTaskCreateFromSelf(CFAllocatorRef allocator);

BOOL getEntitlementValue(NSString *key) {
    void *secTask = SecTaskCreateFromSelf(NULL);
    if (!secTask) return NO;
    CFTypeRef value = SecTaskCopyValueForEntitlement(secTask, key, nil);
    CFRelease(secTask);
    if (value == nil) {
        return NO;
    }
    // read it before the release, the old order touched freed memory
    BOOL result = ![(__bridge id)value isKindOfClass:NSNumber.class] || [(__bridge id)value boolValue];
    CFRelease(value);
    return result;
}

BOOL isJITEnabled(BOOL checkCSFlags) {
    if (!checkCSFlags && (getEntitlementValue(@"dynamic-codesigning") || isJailbroken)) {
        return YES;
    }

    int flags;
    csops(getpid(), 0, &flags, sizeof(flags));
    if ((flags & CS_DEBUGGED) == 0) {
        return NO;
    }
    if (!DeviceHasJITFlags(JIT_FLAG_FORCE_MIRRORED | JIT_FLAG_HAS_TXM)) {
        // Device below iOS 26 or without TXM is sufficient at this point
        return YES;
    }
    // Device with iOS 26+ and TXM requires a debugger attached for JIT script to bypass TXM restrictions
    return JIT26IsLikelyDebuggerKeepAttached();
}

void openLink(UIViewController* sender, NSURL* link) {
    if (NSClassFromString(@"SFSafariViewController") == nil) {
        NSData *data = [link.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
        CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
        [filter setValue:data forKey:@"inputMessage"];
        UIImage *image = [UIImage imageWithCIImage:filter.outputImage scale:1.0 orientation:UIImageOrientationUp];
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(300, 300), NO, 0.0);
        CGRect frame = CGRectMake(0, 0, 300, 300);
        [image drawInRect:frame];
        UIImageView *imageView = [[UIImageView alloc] initWithFrame:frame];
        imageView.image = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();

        UIAlertController* alert = [UIAlertController alertControllerWithTitle:nil
            message:link.absoluteString
            preferredStyle:UIAlertControllerStyleAlert];

        UIViewController *vc = UIViewController.new;
        vc.view = imageView;
        [alert setValue:vc forKey:@"contentViewController"];

        UIAlertAction* doneAction = [UIAlertAction actionWithTitle:localize(@"Done", nil) style:UIAlertActionStyleCancel handler:nil];
        [alert addAction:doneAction];
        [sender presentViewController:alert animated:YES completion:nil];
    } else {
        SFSafariViewController *vc = [[SFSafariViewController alloc] initWithURL:link];
        [sender presentViewController:vc animated:YES completion:nil];
    }
}

NSMutableDictionary* parseJSONFromFile(NSString *path) {
    NSError *error;

    NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&error];
    if (content == nil) {
        NSLog(@"[ParseJSON] Error: could not read %@: %@", path, error.localizedDescription);
        return @{@"NSErrorObject": error}.mutableCopy;
    }

    NSData* data = [content dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:&error];
    if (error) {
        NSLog(@"[ParseJSON] Error: could not parse JSON: %@", error.localizedDescription);
        return @{@"NSErrorObject": error}.mutableCopy;
    }
    return dict;
}

NSError* saveJSONToFile(NSDictionary *dict, NSString *path) {
    // TODO: handle rename
    NSError *error;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:dict options:NSJSONWritingPrettyPrinted error:&error];
    if (jsonData == nil) {
        return error;
    }
    BOOL success = [jsonData writeToFile:path options:NSDataWritingAtomic error:&error];
    if (!success) {
        return error;
    }
    return nil;
}

NSString* localize(NSString* key, NSString* comment) {
    NSString *value = NSLocalizedString(key, nil);
    if (![NSLocale.preferredLanguages[0] isEqualToString:@"en"] && [value isEqualToString:key]) {
        NSString* path = [NSBundle.mainBundle pathForResource:@"en" ofType:@"lproj"];
        NSBundle* languageBundle = [NSBundle bundleWithPath:path];
        value = [languageBundle localizedStringForKey:key value:nil table:nil];

        if ([value isEqualToString:key]) {
            value = [[NSBundle bundleWithIdentifier:@"com.apple.UIKit"] localizedStringForKey:key value:nil table:nil];
        }
    }

    return value;
}

void customNSLog(const char *file, int lineNumber, const char *functionName, NSString *format, ...)
{
    va_list ap; 
    va_start (ap, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:ap];
    printf("%s", [body UTF8String]);
    if (![format hasSuffix:@"\n"]) {
        printf("\n");
    }
    va_end (ap);
}

CGFloat MathUtils_dist(CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2) {
    const CGFloat x = (x2 - x1);
    const CGFloat y = (y2 - y1);
    return (CGFloat) hypot(x, y);
}

//Ported from https://www.arduino.cc/reference/en/language/functions/math/map/
CGFloat MathUtils_map(CGFloat x, CGFloat in_min, CGFloat in_max, CGFloat out_min, CGFloat out_max) {
    return (x - in_min) * (out_max - out_min) / (in_max - in_min) + out_min;
}

CGFloat dpToPx(CGFloat dp) {
    CGFloat screenScale = [[UIScreen mainScreen] scale];
    return dp * screenScale;
}

CGFloat pxToDp(CGFloat px) {
    CGFloat screenScale = [[UIScreen mainScreen] scale];
    return px / screenScale;
}

void setButtonPointerInteraction(UIButton *button) {
    button.pointerInteractionEnabled = YES;
    button.pointerStyleProvider = ^ UIPointerStyle* (UIButton* button, UIPointerEffect* proposedEffect, UIPointerShape* proposedShape) {
        UITargetedPreview *preview = [[UITargetedPreview alloc] initWithView:button];
        return [NSClassFromString(@"UIPointerStyle") styleWithEffect:[NSClassFromString(@"UIPointerHighlightEffect") effectWithPreview:preview] shape:proposedShape];
    };
}

__attribute__((noinline,optnone,naked))
void* JIT26CreateRegionLegacy(size_t len) {
    asm("brk #0x69 \n"
        "ret");
}
__attribute__((noinline,optnone,naked))
void* JIT26PrepareRegion(void *addr, size_t len) {
    asm("mov x16, #1 \n"
        "brk #0xf00d \n"
        "ret");
}
__attribute__((noinline,optnone,naked))
void BreakSendJITScript(char* script, size_t len) {
   asm("mov x16, #2 \n"
       "brk #0xf00d \n"
       "ret");
}
__attribute__((noinline,optnone,naked))
void JIT26SetDetachAfterFirstBr(BOOL value) {
   asm("mov x16, #3 \n"
       "brk #0xf00d \n"
       "ret");
}
__attribute__((noinline,optnone,naked))
void JIT26PrepareRegionForPatching(void *addr, size_t size) {
   asm("mov x16, #4 \n"
       "brk #0xf00d \n"
       "ret");
}
void JIT26SendJITScript(NSString* script) {
    NSCAssert(script, @"Script must not be nil");
    BreakSendJITScript((char*)script.UTF8String, script.length);
}

BOOL JIT26IsLikelyDebuggerKeepAttached(void) {
    // getppid() always return launchd PID (1) unless debugger is actively attached
    return getppid() != 1;
}

BOOL DeviceCanCreateRXMap(void) {
    // This is only guaranteed to be accurate when JIT is already enabled. Obviously this is only useful for vphone and similar internal environments where JIT is always enabled.
    uint32_t *map = mmap(NULL, getpagesize(), PROT_READ | PROT_WRITE, MAP_ANONYMOUS | MAP_SHARED, -1, 0);
    assert(map != MAP_FAILED);
    *map = 0xFFFFFFFF;
    int ret = mprotect(map, getpagesize(), PROT_READ | PROT_EXEC) | mprotect(map, getpagesize(), PROT_READ | PROT_EXEC);
    munmap(map, getpagesize());
    return ret == 0;
}

BOOL DeviceHasTXMReal(void) {
    DIR *d = opendir("/private/preboot");
    if(!d) {
        // /private/preboot is not accessible in 27.0 and 26.6?, fallback to speculation
        NSUInteger (*MGGetSInt64Answer)(NSString *) = dlsym(RTLD_DEFAULT, "MGGetSInt64Answer");
        NSUInteger chipID = MGGetSInt64Answer(@"ChipID");
        switch(chipID) {
            case 0x8020: // A12
            case 0x8027: // A12X/Z
                return NO;
            case 0x8030: // A13
            case 0x8101: // A14
            case 0x8103: // M1
                if (@available(iOS 27.0, *)) return YES; return NO;
            default:
                if (@available(iOS 19.0, *)) return YES; return NO;
        }
    }
    // deterministically detect TXM for 17.0-26.5?
    struct dirent *dir;
    char txmPath[PATH_MAX];
    while ((dir = readdir(d)) != NULL) {
        if(strlen(dir->d_name) == 96) {
            snprintf(txmPath, sizeof(txmPath), "/private/preboot/%s/usr/standalone/firmware/FUD/Ap,TrustedExecutionMonitor.img4", dir->d_name);
            break;
        }
    }
    closedir(d);
    return access(txmPath, F_OK) == 0;
}
// Thin wrapper of DeviceHasJITFlags to respect overriden flag
__exported BOOL DeviceHasTXM(void) {
    return DeviceHasJITFlags(JIT_FLAG_HAS_TXM);
}

JITFlags DeviceGetJITFlags(BOOL refresh) {
    static JITFlags cachedFlags = 0;
    static dispatch_once_t onceToken;
    if (refresh) onceToken = 0;
    dispatch_once(&onceToken, ^{
        const char *s = getenv("JIT_FLAGS");
        if (s) {
            if (s[0] == '0' && tolower(s[1]) == 'b') {
                cachedFlags = strtoul(s + 2, NULL, 2);
            } else {
                cachedFlags = strtoul(s, NULL, 0);
            }
            NSLog(@"[JIT] Using overridden JIT flags: 0x%X", cachedFlags);
            return;
        }
        
        if (@available(iOS 26.0, *)) {
            cachedFlags |= JIT_FLAG_IS_IOS_26;
            if (!DeviceCanCreateRXMap()) {
                cachedFlags |= JIT_FLAG_FORCE_MIRRORED;
            }
        }
        if (DeviceHasTXMReal()) {
            cachedFlags |= JIT_FLAG_HAS_TXM;
        }
        
        if (refresh) NSLog(@"[JIT] Using computed JIT flags: 0x%X", cachedFlags);
    });
    return cachedFlags;
}
BOOL DeviceHasJITFlags(JITFlags flags) {
    return (DeviceGetJITFlags(NO) & flags) == flags;
}

#pragma mark - GL_MAX_TEXTURE_SIZE wrapper

// Minecraft 1.12.2 sizes its texture atlas from glGetIntegerv(GL_MAX_TEXTURE_SIZE) and treats a
// value it never received as a negative atlas size, which ends in
// StitcherException "Unable to fit". Patching the driver's own getter did not help on device,
// so the value is fixed at the last point we own: the function pointer LWJGL hands the game.
// Every call is logged so a device log proves whether this is the path the game actually uses.

typedef void (*ame_gl_get_integerv_fn)(unsigned int pname, int *params);

#define AME_GL_MAX_TEXTURE_SIZE 0x0D33u
#define AME_GL_FALLBACK_MAX_TEXTURE_SIZE 16384

void ame_gl_get_integerv(unsigned int pname, int *params);

// The active renderer is chosen in the launcher and published in AME_RENDERER before the JVM
// starts, so it is only readable once launch is under way, not from a load-time constructor.
static const char *ame_active_renderer(void) {
    const char *name = getenv("AME_RENDERER");
    return (name != NULL && name[0] != '\0') ? name : NULL;
}

static int ame_renderer_is_mobilegl(void) {
    const char *name = ame_active_renderer();
    return name != NULL && strstr(name, "MobileGL") != NULL;
}

// The real getter must come from the renderer that is actually driving GL. Taking it from a fixed
// library is what crashed on gl4es: MobileGL is not the driver there, its backend is uninitialised,
// and the call segfaulted inside GetIntegerv before it could return.
static ame_gl_get_integerv_fn ame_real_gl_get_integerv(void) {
    static ame_gl_get_integerv_fn fn;
    static int tried;
    if (tried) return fn;
    tried = 1;
    const char *name = ame_active_renderer();
    void *handle = NULL;
    if (name != NULL) {
        // RTLD_NOLOAD attaches to the renderer dylib the launcher already opened.
        handle = dlopen(name, RTLD_NOW | RTLD_NOLOAD);
        if (handle == NULL) handle = dlopen(name, RTLD_NOW | RTLD_LOCAL);
        if (handle != NULL) fn = (ame_gl_get_integerv_fn)dlsym(handle, "glGetIntegerv");
    }
    if (fn == NULL) {
        void *symbol = dlsym(RTLD_DEFAULT, "glGetIntegerv");
        if (symbol != NULL && symbol != (void *)&ame_gl_get_integerv) fn = (ame_gl_get_integerv_fn)symbol;
    }
    if (fn == (ame_gl_get_integerv_fn)&ame_gl_get_integerv) fn = NULL;
    NSLog(@"[AmethystGL] real glGetIntegerv = %p (renderer %s, handle %p)", (void *)fn,
          name != NULL ? name : "(unset)", handle);
    return fn;
}

void ame_gl_get_integerv(unsigned int pname, int *params) {
    ame_gl_get_integerv_fn real = ame_real_gl_get_integerv();
    if (real) {
        real(pname, params);
    } else {
        NSLog(@"[AmethystGL] glGetIntegerv(0x%X) has no driver implementation", pname);
    }
    if (params == NULL) return;
    int value = params[0];
    if (pname == AME_GL_MAX_TEXTURE_SIZE) {
        int reported = value;
        if (value <= 0) {
            params[0] = AME_GL_FALLBACK_MAX_TEXTURE_SIZE;
        }
        NSLog(@"[AmethystGL] glGetIntegerv(GL_MAX_TEXTURE_SIZE) driver=%d answer=%d",
              reported, params[0]);
        return;
    }
    NSLog(@"[AmethystGL] glGetIntegerv(0x%X) -> %d", pname, value);
}

// JNI name-based binding did not resolve for this class on device, so the wrapper address is
// published through the environment instead: this runs when the image loads, before the JVM
// starts, and the launcher reads it from Java with System.getenv.
#define AME_GL_WRAPPER_ENV "AME_GL_GETINTEGERV_WRAPPER"

__attribute__((constructor)) static void ame_publish_gl_wrapper_address(void) {
    char address[32];
    snprintf(address, sizeof address, "%p", (void *)&ame_gl_get_integerv);
    setenv(AME_GL_WRAPPER_ENV, address, 1);
}

#pragma mark - dlsym hook for glGetIntegerv

// This LWJGL has no GL.setFunctionProvider, so the provider cannot be swapped from Java. The game
// gets every GL entry point through dlsym inside liblwjgl, so rebind dlsym in that image and hand
// back the wrapper for glGetIntegerv. Everything else is forwarded untouched.

static void *(*ame_orig_dlsym)(void *, const char *);

static void *ame_dlsym_hook(void *handle, const char *symbol) {
    if (ame_orig_dlsym == NULL) {
        NSLog(@"[AmethystGL] dlsym(%s) has no original to forward to", symbol ? symbol : "(null)");
        return NULL;
    }
    if (symbol != NULL && (strcmp(symbol, "glGetIntegerv") == 0 || strcmp(symbol, "glGetInteger") == 0)) {
        // Only MobileGL needs the wrapper. On gl4es, Zink and ANGLE the driver's own getter is the
        // one the game must reach, so the symbol is forwarded untouched.
        if (ame_renderer_is_mobilegl()) {
            NSLog(@"[AmethystGL] dlsym(%s) answered with the wrapper", symbol);
            return (void *)&ame_gl_get_integerv;
        }
        static int logged;
        if (!logged) {
            logged = 1;
            const char *name = ame_active_renderer();
            NSLog(@"[AmethystGL] renderer %s is not MobileGL, glGetIntegerv left to the driver",
                  name != NULL ? name : "(unset)");
        }
    }
    return ame_orig_dlsym(handle, symbol);
}

static void ame_rebind_gl_image(const struct mach_header *header, intptr_t slide) {
    const char *name = NULL;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        if (_dyld_get_image_header(i) == header) {
            name = _dyld_get_image_name(i);
            break;
        }
    }
    if (name == NULL || strstr(name, "lwjgl") == NULL) {
        return;
    }
    static struct rebinding rebinding = {"dlsym", (void *)ame_dlsym_hook, (void **)&ame_orig_dlsym};
    int rc = rebind_symbols_image((void *)header, slide, &rebinding, 1);
    NSLog(@"[AmethystGL] dlsym hook in %s -> rc=%d original=%p", name, rc, (void *)ame_orig_dlsym);
}

// Runs when this image loads, before the JVM exists, and again for every image loaded later, so
// liblwjgl is rebound the moment it appears rather than when Java code asks for it.
__attribute__((constructor)) static void ame_install_gl_get_integerv_dlsym_hook(void) {
    _dyld_register_func_for_add_image(ame_rebind_gl_image);
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        ame_rebind_gl_image(_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i));
    }
    NSLog(@"[AmethystGL] dlsym hook registered across %u image(s)", count);
}
