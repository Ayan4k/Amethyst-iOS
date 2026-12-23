#import "installer/FabricUtils.h"
#import "ModpackUtils.h"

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
        // Same version-id shape the NeoForge installer writes.
        info[@"id"] = [NSString stringWithFormat:@"neoforge-%@", dependency[@"neoforge"]];
    } else if (dependency[@"forge"]) {
        info[@"id"] = [NSString stringWithFormat:@"%@-forge-%@", minecraftVersion, dependency[@"forge"]];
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

@end
