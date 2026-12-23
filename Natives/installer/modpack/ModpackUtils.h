#import <Foundation/Foundation.h>
#import "UnzipKit.h"

@interface ModpackUtils : NSObject

+ (void)archive:(UZKArchive *)archive extractDirectory:(NSString *)dir toPath:(NSString *)path error:(NSError **)error;
+ (NSDictionary *)infoForDependencies:(NSDictionary *)dependency;
// Joins a pack-supplied relative path onto a destination directory, or
// returns nil when it would escape it (absolute paths, ".." components).
// A .mrpack is untrusted input, so every files[] path and every override
// entry goes through here before anything is written.
+ (NSString *)safePathForRelativePath:(NSString *)relativePath withinDirectory:(NSString *)directory;

@end
