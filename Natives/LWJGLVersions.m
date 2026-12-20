#import "LWJGLVersions.h"
#import "utils.h"

static void parseVersion(NSString *string, int *major, int *minor, int *patch) {
    int parts[3] = {0, 0, 0};
    NSArray<NSString *> *split = [string componentsSeparatedByString:@"."];
    for (NSUInteger i = 0; i < split.count && i < 3; i++) {
        NSScanner *scanner = [NSScanner scannerWithString:split[i]];
        int value = 0;
        if ([scanner scanInt:&value]) parts[i] = value;
    }
    *major = parts[0];
    *minor = parts[1];
    *patch = parts[2];
}

static NSComparisonResult compareVersions(NSString *a, NSString *b) {
    int a3[3], b3[3];
    parseVersion(a, &a3[0], &a3[1], &a3[2]);
    parseVersion(b, &b3[0], &b3[1], &b3[2]);
    for (int i = 0; i < 3; i++) {
        if (a3[i] != b3[i]) return a3[i] < b3[i] ? NSOrderedAscending : NSOrderedDescending;
    }
    return NSOrderedSame;
}

// Minecraft 1.13+ (and the 26.x line) is an LWJGL 3 game. The bundled 3.3.3
// carries the gl32compat shim for LWJGL 2-era games, which replaces GL32
// wholesale with a final class and deletes modern LWJGL 3 signatures such as
// GL32.glBindBufferRange(int,int,int,long,long) and glFenceSync returning
// long. LWJGL 3 games must never land on it: 1.21.11 declares LWJGL 3.3.3
// itself, and on 1.20.1 OptiFine dies with IncompatibleClassChangeError
// (GL33 cannot inherit from final GL32) when its shaders load. The shimmed
// build is only for LWJGL 2 games (pre-1.13).
// The opposite jump is just as fatal: sending every LWJGL 3 game to clean
// 3.4.1 crashed 1.18.2 (wants 3.2.2) on the removed
// STBIIOCallbacks.mallocStack and broke 1.20.1 (wants 3.3.1) image resizing
// (STBImageResize.nstbir_resize_uint8 changed signature in 3.4). So the
// bundle also carries 3.3.3-clean: the same 3.3.3 jars and natives with no
// lwjglx layer and no shim overlay. Routing is by the version the game
// asks for: 3.2.x/3.3.x get 3.3.3-clean (its API still has both removed
// methods), 3.4.x+ get 3.4.1 on the lwjgl34 natives (26.4.1 declares
// 3.4.3-mojang, but Mojang's 3.4.3 Java side calls native methods the
// bundled natives lack, e.g. MemoryUtil.ngetPageSize, so it stays on the
// 3.4.1 jars until the natives are updated), LWJGL 2 gets the shimmed build.
// versionId is the inherited vanilla id when there is one; loader ids such as
// fabric-loader-0.19.3-1.21.11 still parse because the last version token wins.
static BOOL minecraftVersionUsesLWJGL3(NSString *versionId) {
    if (![versionId isKindOfClass:NSString.class]) return NO;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"(?<![\\d.])(\\d+)\\.(\\d+)(?:\\.(\\d+))?" options:0 error:nil];
    __block int foundMajor = 0, foundMinor = 0;
    __block BOOL found = NO;
    [re enumerateMatchesInString:versionId options:0 range:NSMakeRange(0, versionId.length)
                      usingBlock:^(NSTextCheckingResult *m, NSMatchingFlags f, BOOL *stop) {
        foundMajor = [versionId substringWithRange:[m rangeAtIndex:1]].intValue;
        foundMinor = [versionId substringWithRange:[m rangeAtIndex:2]].intValue;
        found = YES;
    }];
    if (!found) return NO;
    return foundMajor >= 26 || (foundMajor == 1 && foundMinor >= 13);
}

@implementation AMLWJGLVersion
- (NSString *)folder {
    return [@"lwjgl-" stringByAppendingString:self.version];
}
@end

@implementation AMLWJGLSelection
@end

@implementation AMLWJGLVersions

+ (NSArray<AMLWJGLVersion *> *)bundledVersions {
    static NSArray<AMLWJGLVersion *> *versions;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"lwjgl_versions.txt"];
        NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        NSMutableArray *list = [NSMutableArray new];
        for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *trimmed = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (trimmed.length == 0 || [trimmed hasPrefix:@"#"]) continue;
            NSArray<NSString *> *fields = [trimmed componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            fields = [fields filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
            if (fields.count < 2) {
                NSLog(@"[LWJGL] skipped malformed line in lwjgl_versions.txt: %@", trimmed);
                continue;
            }
            AMLWJGLVersion *entry = [AMLWJGLVersion new];
            entry.version = fields[0];
            entry.nativeSubfolder = fields[1];
            for (NSUInteger i = 2; i < fields.count; i++) {
                if ([fields[i] isEqualToString:@"sdl"]) entry.hasSDL = YES;
                else if ([fields[i] isEqualToString:@"lwjgl2"]) entry.hasLWJGL2 = YES;
            }
            [list addObject:entry];
        }
        [list sortUsingComparator:^NSComparisonResult(AMLWJGLVersion *a, AMLWJGLVersion *b) {
            return compareVersions(a.version, b.version);
        }];
        if (list.count == 0) NSLog(@"[LWJGL] no versions listed in %@", path);
        versions = list;
    });
    return versions;
}

+ (AMLWJGLSelection *)selectForRequiredVersion:(NSString *)requiredVersion versionId:(NSString *)versionId {
    NSArray<AMLWJGLVersion *> *table = self.bundledVersions;
    if (table.count == 0) return nil;

    AMLWJGLSelection *result = [AMLWJGLSelection new];
    BOOL hasRequired = [requiredVersion isKindOfClass:NSString.class] && requiredVersion.length > 0;

    int reqMajor = 0, reqMinor = 0, reqPatch = 0;
    if (!hasRequired) {
        // no lwjglVersion in the json: 26.x needs the SDL build, everything else runs on the LWJGL 2 compatible one
        int idMajor = 0, idMinor = 0, idPatch = 0;
        if ([versionId isKindOfClass:NSString.class]) parseVersion(versionId, &idMajor, &idMinor, &idPatch);
        BOOL wantsSDL = idMajor >= 26;
        BOOL lwjgl3 = minecraftVersionUsesLWJGL3(versionId);
        if (wantsSDL || !lwjgl3) {
            for (AMLWJGLVersion *entry in table.reverseObjectEnumerator) {
                if (wantsSDL ? entry.hasSDL : entry.hasLWJGL2) {
                    result.version = entry;
                    break;
                }
            }
        } else {
            // LWJGL 3 game with no declared version: the oldest clean build
            // is the safest landing spot, never the gl32compat shim and not
            // the SDL build whose API dropped the old signatures.
            for (AMLWJGLVersion *entry in table) {
                if (!entry.hasLWJGL2 && !entry.hasSDL) {
                    result.version = entry;
                    break;
                }
            }
        }
        if (!result.version) result.version = wantsSDL ? table.lastObject : table.firstObject;
        NSLog(@"[LWJGL] no lwjglVersion for %@, using %@", versionId, result.version.version);
        return result;
    }

    parseVersion(requiredVersion, &reqMajor, &reqMinor, &reqPatch);
    if (reqMajor < 3) {
        // LWJGL 2 games run through the lwjglx layer
        for (AMLWJGLVersion *entry in table.reverseObjectEnumerator) {
            if (entry.hasLWJGL2) {
                result.version = entry;
                break;
            }
        }
        if (result.version) {
            NSLog(@"[LWJGL] game wants LWJGL %@, using the lwjglx layer in %@", requiredVersion, result.version.version);
        } else {
            result.version = table.firstObject;
            result.warning = [NSString stringWithFormat:@"This version wants LWJGL %@, but this build has no LWJGL 2 compatibility layer. It will start with LWJGL %@ and may not work.", requiredVersion, result.version.version];
        }
        return result;
    }

    // Oldest bundled version that is not older than the request. The game
    // asked for LWJGL 3, so always skip the gl32compat-shimmed build, even
    // if the version id does not parse (see minecraftVersionUsesLWJGL3).
    for (AMLWJGLVersion *entry in table) {
        if (entry.hasLWJGL2) continue;
        if (compareVersions(entry.version, requiredVersion) != NSOrderedAscending) {
            result.version = entry;
            break;
        }
    }
    if (result.version) {
        NSLog(@"[LWJGL] LWJGL 3 game %@ wants LWJGL %@, using clean %@ (shimmed build skipped)", versionId, requiredVersion, result.version.version);
    }
    if (result.version) {
        int bMajor, bMinor, bPatch;
        parseVersion(result.version.version, &bMajor, &bMinor, &bPatch);
        if (bMajor != reqMajor || bMinor != reqMinor) {
            NSLog(@"[LWJGL] game wants LWJGL %@, no %d.%d build is bundled, using %@", requiredVersion, reqMajor, reqMinor, result.version.version);
        }
        return result;
    }

    result.version = table.lastObject;
    result.warning = [NSString stringWithFormat:@"This version wants LWJGL %@, which is newer than the newest bundled one (%@). It will start with %@ and may not work.", requiredVersion, result.version.version, result.version.version];
    NSLog(@"[LWJGL] %@", result.warning);
    return result;
}

@end
