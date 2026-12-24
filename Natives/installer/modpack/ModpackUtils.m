#import "installer/FabricUtils.h"
#import "MinecraftResourceDownloadTask.h"
#import "ModpackUtils.h"
#include <stdlib.h>

// A pack is untrusted input and its loader version ends up in a download
// URL and in file paths, so only plain version characters may pass.
static BOOL ModpackVersionStringIsSafe(id value) {
    if (![value isKindOfClass:NSString.class] || ![value length]) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._+-"];
    return [value rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound &&
        ![value containsString:@".."];
}

@implementation ModpackUtils

+ (NSString *)safePathForRelativePath:(NSString *)relativePath withinDirectory:(NSString *)directory {
    if (![relativePath isKindOfClass:NSString.class] || !relativePath.length ||
        [relativePath hasPrefix:@"/"] || [relativePath hasPrefix:@"~"]) {
        return nil;
    }
    for (NSString *component in relativePath.pathComponents) {
        if ([component isEqualToString:@".."]) return nil;
    }
    NSString *base = directory.stringByStandardizingPath;
    NSString *joined = [base stringByAppendingPathComponent:relativePath].stringByStandardizingPath;
    if (![joined isEqualToString:base] &&
        ![joined hasPrefix:[base stringByAppendingString:@"/"]]) {
        return nil;
    }
    return joined;
}

+ (void)archive:(UZKArchive *)archive extractDirectory:(NSString *)dir toPath:(NSString *)path error:(NSError *__autoreleasing*)error {
    NSString *prefix = [dir stringByAppendingString:@"/"];
    [archive performOnFilesInArchive:^(UZKFileInfo *fileInfo, BOOL *stop) {
        if (![fileInfo.filename hasPrefix:prefix]) {
            return;
        }
        NSString *fileName = [fileInfo.filename substringFromIndex:prefix.length];
        if (!fileName.length) return;
        NSString *destItemPath = [self safePathForRelativePath:fileName withinDirectory:path];
        if (!destItemPath) {
            if (error) *error = [NSError errorWithDomain:@"Modpack" code:10 userInfo:@{
                NSLocalizedDescriptionKey: [NSString stringWithFormat:
                    @"Modpack entry escapes the profile folder: %@", fileInfo.filename]}];
            *stop = YES;
            return;
        }
        NSString *destDirPath = fileInfo.isDirectory ? destItemPath : destItemPath.stringByDeletingLastPathComponent;
        BOOL createdDir = [NSFileManager.defaultManager createDirectoryAtPath:destDirPath
            withIntermediateDirectories:YES
            attributes:nil error:error];
        if (!createdDir) {
            *stop = YES;
            return;
        } else if (fileInfo.isDirectory) {
            return;
        }

        NSData *data = [archive extractData:fileInfo error:error];
        BOOL written = [data writeToFile:destItemPath options:NSDataWritingAtomic error:error];
        *stop = !data || !written;
        if (!*stop) {
            NSLog(@"[ModpackDL] Extracted %@", fileInfo.filename);
        }
    } error:error];
}

+ (NSDictionary *)infoForDependencies:(NSDictionary *)dependency {
    NSMutableDictionary *info = [NSMutableDictionary new];
    NSString *minecraftVersion = dependency[@"minecraft"];
    if (![minecraftVersion isKindOfClass:NSString.class] || !minecraftVersion.length) {
        return info;
    }
    if (dependency[@"neoforge"]) {
        if (!ModpackVersionStringIsSafe(dependency[@"neoforge"]) ||
            !ModpackVersionStringIsSafe(minecraftVersion)) return info;
        // Same version-id shape the NeoForge installer writes.
        info[@"id"] = [NSString stringWithFormat:@"neoforge-%@", dependency[@"neoforge"]];
        info[@"vendor"] = @"NeoForge";
        info[@"loaderVersion"] = dependency[@"neoforge"];
        info[@"minecraftVersion"] = minecraftVersion;
        // Same installer endpoint the NeoForge screen downloads from.
        info[@"installer"] = [NSString stringWithFormat:
            @"https://maven.neoforged.net/releases/net/neoforged/neoforge/%1$@/neoforge-%1$@-installer.jar",
            dependency[@"neoforge"]];
    } else if (dependency[@"forge"]) {
        if (!ModpackVersionStringIsSafe(dependency[@"forge"]) ||
            !ModpackVersionStringIsSafe(minecraftVersion)) return info;
        info[@"id"] = [NSString stringWithFormat:@"%@-forge-%@", minecraftVersion, dependency[@"forge"]];
        info[@"vendor"] = @"Forge";
        info[@"loaderVersion"] = dependency[@"forge"];
        info[@"minecraftVersion"] = minecraftVersion;
        // Same installer endpoint the Forge screen downloads from; the
        // maven version is "<minecraft>-<forge>".
        info[@"installer"] = [NSString stringWithFormat:
            @"https://maven.minecraftforge.net/net/minecraftforge/forge/%1$@-%2$@/forge-%1$@-%2$@-installer.jar",
            minecraftVersion, dependency[@"forge"]];
    } else if (dependency[@"fabric-loader"]) {
        info[@"id"] = [NSString stringWithFormat:@"fabric-loader-%@-%@", dependency[@"fabric-loader"], minecraftVersion];
        info[@"json"] = [NSString stringWithFormat:FabricUtils.endpoints[@"Fabric"][@"json"], minecraftVersion, dependency[@"fabric-loader"]];
    } else if (dependency[@"quilt-loader"]) {
        info[@"id"] = [NSString stringWithFormat:@"quilt-loader-%@-%@", dependency[@"quilt-loader"], minecraftVersion];
        info[@"json"] = [NSString stringWithFormat:FabricUtils.endpoints[@"Quilt"][@"json"], minecraftVersion, dependency[@"quilt-loader"]];
    } else if (dependency.count == 1) {
        // Vanilla pack: no loader dependency at all.
        info[@"id"] = minecraftVersion;
    }
    // Any other loader stays without an id; the caller reports it as
    // unsupported instead of creating a profile that cannot launch.
    return info;
}

+ (void)queueLoaderInstallIfNeededForDepInfo:(NSDictionary *)depInfo
                                  downloader:(MinecraftResourceDownloadTask *)downloader
                                 profileName:(NSString *)profileName {
    NSString *vendor = depInfo[@"vendor"];
    if (!vendor || !depInfo[@"installer"]) return;
    NSString *versionId = depInfo[@"id"];
    NSString *jsonPath = [NSString stringWithFormat:@"%1$s/versions/%2$@/%2$@.json",
        getenv("GAME_DIR"), versionId];
    if ([NSFileManager.defaultManager fileExistsAtPath:jsonPath]) {
        NSLog(@"[ModpackDL] %@ %@ already installed, skipping loader install",
            vendor, depInfo[@"loaderVersion"]);
        return;
    }
    // Unique name: a stale jar from an earlier attempt must never count
    // as this pack's installer (there is no SHA to check it against).
    NSString *jarPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"amethyst-%@-installer-%@.jar",
            vendor.lowercaseString, NSUUID.UUID.UUIDString]];
    NSLog(@"[ModpackDL] %@ %@ not installed, downloading installer %@",
        vendor, depInfo[@"loaderVersion"], depInfo[@"installer"]);
    // Hold one progress unit until the jar lands: with size 0 the task
    // only joins progress when its response arrives, so a pack whose
    // files are all cached could otherwise report finished (and the
    // navigation controller would look for a jar that is not there yet).
    downloader.progress.totalUnitCount++;
    NSURLSessionDownloadTask *task = [downloader createDownloadTask:depInfo[@"installer"]
        size:0 sha:nil altName:nil toPath:jarPath success:^{
            downloader.progress.completedUnitCount++;
        }];
    if (!task && (downloader.isCancelled || downloader.progress.cancelled)) {
        return; // cancelled; nothing pending
    }
    // Record before resuming: progress can finish as soon as the last
    // pack file lands, and the navigation controller reads this then.
    downloader.pendingLoaderInstall = @{
        @"path": jarPath,
        @"vendor": vendor,
        @"minecraftVersion": depInfo[@"minecraftVersion"],
        @"loaderVersion": depInfo[@"loaderVersion"],
        @"versionId": versionId,
        @"profileName": profileName ?: @"",
    };
    [task resume];
}

@end
