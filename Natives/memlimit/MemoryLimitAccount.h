#import <Foundation/Foundation.h>

/// Thin loader for the Swift side of the memory-limit support.
///
/// The framework is built outside the app target, so the app never links Swift: everything here goes
/// through dlopen and dlsym, and reports "not loaded" instead of crashing when it is missing.
@interface MemoryLimitAccount : NSObject

+ (BOOL)isLoaded;
+ (NSString *)frameworkVersion;
+ (NSString *)frameworkStatus;

@end
