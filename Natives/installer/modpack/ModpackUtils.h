#import <Foundation/Foundation.h>
#import "UnzipKit.h"

@class MinecraftResourceDownloadTask;

@interface ModpackUtils : NSObject

+ (void)archive:(UZKArchive *)archive extractDirectory:(NSString *)dir toPath:(NSString *)path error:(NSError **)error;
+ (NSDictionary *)infoForDependencies:(NSDictionary *)dependency;
// Joins a pack-supplied relative path onto a destination directory, or
// returns nil when it would escape it (absolute paths, ".." components).
// A .mrpack is untrusted input, so every files[] path and every override
// entry goes through here before anything is written.
+ (NSString *)safePathForRelativePath:(NSString *)relativePath withinDirectory:(NSString *)directory;
// Forge/NeoForge packs: when the loader version the pack needs is not
// installed yet, download its official installer jar through the same
// download task (progress/cancel like the pack files) and record it as
// the task's pendingLoaderInstall. The navigation controller runs it
// headless once every pack download has finished -- the installer is a
// JVM program, so it cannot run inside the download itself. No-op for
// Fabric/Quilt/Vanilla and when the loader is already installed.
+ (void)queueLoaderInstallIfNeededForDepInfo:(NSDictionary *)depInfo
                                  downloader:(MinecraftResourceDownloadTask *)downloader
                                 profileName:(NSString *)profileName;

@end
