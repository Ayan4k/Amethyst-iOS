#import "MemoryLimitAccount.h"
#import <dlfcn.h>

static void *AMAccountHandle(void) {
    static void *handle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSBundle.mainBundle.bundlePath
            stringByAppendingPathComponent:@"Frameworks/AmethystAccount.framework/AmethystAccount"];
        handle = dlopen(path.UTF8String, RTLD_NOW);
        if (handle == NULL) {
            NSLog(@"[MemoryLimit] account framework not loaded: %s", dlerror());
        }
    });
    return handle;
}

static NSString *AMAccountString(const char *symbol) {
    void *handle = AMAccountHandle();
    if (handle == NULL) return nil;
    const char *(*lookup)(void) = (const char *(*)(void))dlsym(handle, symbol);
    if (lookup == NULL) return nil;
    const char *value = lookup();
    return value == NULL ? nil : @(value);
}

@implementation MemoryLimitAccount

+ (BOOL)isLoaded { return AMAccountHandle() != NULL; }
+ (NSString *)frameworkVersion { return AMAccountString("AmethystAccountVersion"); }
+ (NSString *)frameworkStatus { return AMAccountString("AmethystAccountStatus"); }

@end
