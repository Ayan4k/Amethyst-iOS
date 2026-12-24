#import <Foundation/Foundation.h>
#import "CurseForgeAPI.h"
#import "MinecraftResourceDownloadTask.h"
#import "ModrinthSearchFilters.h"
#import "PLProfiles.h"
#import "utils.h"
#import <Security/Security.h>
#include <stdlib.h>

static NSString *CFString(id value) { return [value isKindOfClass:NSString.class] ? value : @""; }
// Bundled default key (publicly published, per owner) so CurseForge uses
// the official API instead of the slow MCIM mirror out of the box. A
// user-supplied key in Settings overrides it. Never log either key.
static NSString *CFBundledKey(void) { return @"$2a$10$bL4bIL5pUWqfcO7KQtnMReakwtfHbNKh6v1uTpKlzhwoueEJQnPnm"; }
static NSString *CFKey(void) {
    NSString *user = [CurseForgeAPI apiKey];
    return user.length ? user : CFBundledKey();
}
// JSON null arrives as NSNull, and NSNull answers no selector at all: -[NSNull boolValue]
// is a crash, not a NO. Every scalar read from an API response goes through these.
static BOOL CFBool(id value) {
    if ([value isKindOfClass:NSNumber.class]) return [value boolValue];
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value boolValue];
    return NO;
}
static NSUInteger CFUnsigned(id value) {
    if ([value isKindOfClass:NSNumber.class]) return [value unsignedIntegerValue];
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value integerValue] > 0 ? (NSUInteger)[(NSString *)value integerValue] : 0;
    return 0;
}
static NSString *CFIdentifier(id value) { return [value isKindOfClass:NSNumber.class] ? [value stringValue] : CFString(value); }

// MCIM exposes a keyless CurseForge-compatible API and file proxy.
// Keep the original path, query, and fragment while changing only the host.
static NSString *CFMirrorDownloadURL(NSString *value) {
    if (![value isKindOfClass:NSString.class] || value.length == 0) return value ?: @"";
    NSURLComponents *components = [NSURLComponents componentsWithString:value];
    NSString *host = components.host.lowercaseString;
    NSSet *cdnHosts = [NSSet setWithArray:@[@"edge.forgecdn.net", @"mediafilez.forgecdn.net", @"media.forgecdn.net"]];
    if (!CFKey().length && [cdnHosts containsObject:host]) {
        components.host = @"mod.mcimirror.top";
        return components.URL.absoluteString ?: value;
    }
    return value;
}
// CurseForge withholds downloadUrl when the author turned off third-party distribution,
// but the file itself still sits on the Forge CDN at a path built from the file id and the
// file name: files/<id / 1000>/<id % 1000>/<fileName>. The file only lives on one host, so
// the rest are kept as fallbacks rather than assumed dead.
static NSArray<NSString *> *CFCDNURLs(NSNumber *fileID, NSString *fileName) {
    if (![fileID isKindOfClass:NSNumber.class] || !fileName.length) return @[];
    long long identifier = fileID.longLongValue;
    if (identifier <= 0) return @[];
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *encoded = [fileName stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: fileName;
    NSString *path = [NSString stringWithFormat:@"files/%lld/%lld/%@", identifier / 1000, identifier % 1000, encoded];
    NSMutableArray *urls = [NSMutableArray new];
    for (NSString *host in @[@"mediafilez.forgecdn.net", @"media.forgecdn.net", @"edge.forgecdn.net"]) {
        [urls addObject:[NSString stringWithFormat:@"https://%@/%@", host, path]];
    }
    return urls;
}
static NSNumber *CFLoader(NSDictionary *filters) {
    if (![[ModrinthSearchFilters contentTypeForFilters:filters] isEqual:@"mod"]) return nil;
    return @{@"forge": @1, @"liteloader": @3, @"fabric": @4, @"quilt": @5, @"neoforge": @6}[filters[@"loader"] ?: @""];
}

@implementation CurseForgeAPI
+ (NSDictionary *)keyQuery {
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"Amethyst.CurseForge", (__bridge id)kSecAttrAccount: @"api-key"};
}
// The user-supplied key only (Settings UI); empty means the bundled
// default key is used for transport.
+ (NSString *)apiKey {
    NSMutableDictionary *query = [self.keyQuery mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    NSData *data = CFBridgingRelease(result);
    return status == errSecSuccess ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"" : @"";
}
+ (BOOL)setAPIKey:(NSString *)key error:(NSError **)error {
    key = [key stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSDictionary *query = self.keyQuery;
    OSStatus status;
    if (!key.length) {
        status = SecItemDelete((__bridge CFDictionaryRef)query);
        if (status == errSecItemNotFound) status = errSecSuccess;
    } else {
        NSDictionary *values = @{(__bridge id)kSecValueData: [key dataUsingEncoding:NSUTF8StringEncoding]};
        status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)values);
        if (status == errSecItemNotFound) {
            NSMutableDictionary *item = [query mutableCopy];
            [item addEntriesFromDictionary:values];
            item[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
            status = SecItemAdd((__bridge CFDictionaryRef)item, NULL);
        }
    }
    if (status != errSecSuccess) {
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"content.curseforge.key_error", nil)}];
        return NO;
    }
    [NSNotificationCenter.defaultCenter postNotificationName:@"CurseForgeConfigurationDidChange" object:nil];
    return YES;
}
- (instancetype)init {
    // Official CurseForge API by default via the bundled key; the MCIM
    // mirror remains only as a no-key fallback path.
    NSString *baseURL = CFKey().length
        ? @"https://api.curseforge.com/v1"
        : @"https://mod.mcimirror.top/curseforge/v1";
    return [super initWithURL:baseURL];
}

+ (BOOL)isConfigured { return YES; }

- (BOOL)checkConfiguration {
    return YES;
}
- (NSDictionary *)requestHeaders {
    NSString *key = CFKey();
    return key.length ? @{@"x-api-key": key} : @{};
}
- (id)getEndpoint:(NSString *)endpoint params:(NSDictionary *)params {
    if (![self checkConfiguration]) return nil;
    // List and detail requests are allowed to run until they answer: the keyless
    // mirror can take 20-60s and used to be cut off at 30s. Categories stay short
    // so a dead mirror still fails visibly instead of hanging.
    self.requestTimeout = [endpoint hasPrefix:@"mods"] ? 120 : 20;
    return [super getEndpoint:endpoint params:params];
}
- (id)postEndpoint:(NSString *)endpoint params:(NSDictionary *)params {
    return [self checkConfiguration] ? [super postEndpoint:endpoint params:params] : nil;
}
- (NSArray *)listFromResponse:(id)response {
    if (!response) return nil;
    if ([response isKindOfClass:NSDictionary.class] && [response[@"data"] isKindOfClass:NSArray.class]) return response[@"data"];
    self.lastError = [NSError errorWithDomain:@"CurseForge" code:1 userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"content.invalid_response", nil)}];
    return nil;
}
- (NSNumber *)classIDForType:(NSString *)type {
    // Discover section IDs instead of embedding IDs that may change on CurseForge.
    static NSDictionary *classIDs;
    @synchronized (CurseForgeAPI.class) { if (classIDs[type]) return classIDs[type]; }
    // The mirror rejects a boolean query value that is not the literal "true"/"false"
    // (AFNetworking serialises @YES as "1" and the request comes back 400).
    NSArray *classes = [self listFromResponse:[self getEndpoint:@"categories" params:@{@"gameId": @432, @"classesOnly": @"true"}]];
    if (!classes) return nil;
    NSMutableDictionary *ids = [NSMutableDictionary new];
    NSDictionary *types = @{@"mc-mods": @"mod", @"mods": @"mod", @"texture-packs": @"resourcepack", @"resource-packs": @"resourcepack", @"shaders": @"shader", @"modpacks": @"modpack"};
    for (id item in classes) {
        if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSNumber.class]) continue;
        NSString *kind = types[CFString(item[@"slug"])];
        if (kind) ids[kind] = item[@"id"];
    }
    @synchronized (CurseForgeAPI.class) { classIDs = ids.copy; }
    if (!ids[type]) self.lastError = [NSError errorWithDomain:@"CurseForge" code:2 userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"content.section_unavailable", nil)}];
    return ids[type];
}
- (NSArray<NSDictionary *> *)categoriesForContentType:(NSString *)type {
    NSNumber *classID = [self classIDForType:type];
    if (!classID) return nil;
    NSArray *categories = [self listFromResponse:[self getEndpoint:@"categories" params:@{@"gameId": @432, @"classId": classID}]];
    if (!categories) return nil;
    NSMutableArray *records = [NSMutableArray new];
    for (id item in categories) {
        if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSNumber.class] || CFBool(item[@"isClass"])) continue;
        if (![item[@"classId"] isEqual:classID]) continue;
        [records addObject:@{@"id": CFIdentifier(item[@"id"]), @"name": CFString(item[@"name"]), @"slug": CFString(item[@"slug"])}];
    }
    return [records sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES selector:@selector(localizedCaseInsensitiveCompare:)]]];
}
+ (NSDictionary *)searchParameters:(NSDictionary *)filters classID:(NSNumber *)classID offset:(NSUInteger)offset {
    NSNumber *sort = @{@"relevance": @2, @"downloads": @6, @"newest": @11, @"updated": @3}[filters[@"index"]] ?: @2;
    // pageSize 20 instead of 50 and no empty searchFilter: measured against the
    // mirror, that is 20s instead of 56s for the same first page.
    NSMutableDictionary *params = [@{@"gameId": @432, @"classId": classID, @"index": @(offset), @"pageSize": @20, @"sortField": sort, @"sortOrder": @"desc"} mutableCopy];
    NSString *searchFilter = CFString(filters[@"name"]);
    if (searchFilter.length) params[@"searchFilter"] = searchFilter;
    NSString *game = CFString(filters[@"mcVersion"]);
    if (game.length) params[@"gameVersion"] = game;
    NSNumber *loader = CFLoader(filters);
    // CurseForge requires a game version together with the search loader parameter.
    if (loader && game.length) params[@"modLoaderType"] = loader;
    NSArray *categories = [filters[@"categories"] isKindOfClass:NSArray.class] ? filters[@"categories"] : @[];
    NSMutableOrderedSet *ids = [NSMutableOrderedSet new];
    for (id category in categories) if (CFString(category).integerValue > 0 && ids.count < 10) [ids addObject:@([category integerValue])];
    if (ids.count) params[@"categoryIds"] = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:ids.array options:0 error:nil] encoding:NSUTF8StringEncoding];
    return params;
}
- (NSMutableArray *)searchModWithFilters:(NSDictionary *)filters previousPageResult:(NSMutableArray *)previous {
    NSNumber *classID = [self classIDForType:[ModrinthSearchFilters contentTypeForFilters:filters]];
    if (!classID) return nil;
    if (previous.count >= 10000) { self.reachedLastPage = YES; return previous.mutableCopy; }
    id response = [self getEndpoint:@"mods/search" params:[self.class searchParameters:filters classID:classID offset:previous.count]];
    NSArray *hits = [self listFromResponse:response];
    if (!hits) return nil;
    NSMutableArray *result = previous.mutableCopy ?: [NSMutableArray new];
    for (id item in hits) {
        if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSNumber.class] || ![item[@"classId"] isEqual:classID]) continue;
        NSMutableArray *authors = [NSMutableArray new];
        if ([item[@"authors"] isKindOfClass:NSArray.class]) for (id author in item[@"authors"]) if ([author isKindOfClass:NSDictionary.class] && CFString(author[@"name"]).length) [authors addObject:author[@"name"]];
        NSDictionary *logo = [item[@"logo"] isKindOfClass:NSDictionary.class] ? item[@"logo"] : @{};
        NSDictionary *links = [item[@"links"] isKindOfClass:NSDictionary.class] ? item[@"links"] : @{};
        // Mutable like Modrinth hits: the modpack screen stores loaded
        // version details back into the item it was given.
        [result addObject:@{@"id": CFIdentifier(item[@"id"]), @"provider": @"curseforge", @"contentType": [ModrinthSearchFilters contentTypeForFilters:filters], @"title": CFString(item[@"name"]), @"description": CFString(item[@"summary"]), @"author": [authors componentsJoinedByString:@", "], @"imageUrl": CFString(logo[@"thumbnailUrl"]), @"websiteUrl": CFString(links[@"websiteUrl"])}.mutableCopy];
    }
    NSDictionary *pagination = [response[@"pagination"] isKindOfClass:NSDictionary.class] ? response[@"pagination"] : @{};
    self.reachedLastPage = !hits.count || previous.count + hits.count >= MIN(10000, CFUnsigned(pagination[@"totalCount"]));
    return result;
}
+ (NSDictionary *)versionFromFile:(NSDictionary *)file {
    if (![file isKindOfClass:NSDictionary.class] || ![file[@"id"] isKindOfClass:NSNumber.class] || ![file[@"modId"] isKindOfClass:NSNumber.class]) return nil;
    NSString *sha1 = @"";
    if ([file[@"hashes"] isKindOfClass:NSArray.class]) for (id hash in file[@"hashes"]) if ([hash isKindOfClass:NSDictionary.class] && [hash[@"algo"] isEqual:@1]) sha1 = CFString(hash[@"value"]);
    NSArray *games = [file[@"gameVersions"] isKindOfClass:NSArray.class] ? file[@"gameVersions"] : @[];
    NSMutableArray *loaders = [NSMutableArray new], *versions = [NSMutableArray new];
    for (id game in games) {
        if (![game isKindOfClass:NSString.class]) continue;
        if ([@[@"forge", @"fabric", @"quilt", @"neoforge", @"liteloader"] containsObject:[game lowercaseString]]) [loaders addObject:[game lowercaseString]];
        else [versions addObject:game];
    }
    // An empty downloadUrl means the author turned off third-party distribution, not that
    // the file is gone: the CDN path is derivable from the id and the file name, so keep it
    // downloadable and let the installer walk the candidate hosts.
    NSString *downloadURL = CFString(file[@"downloadUrl"]);
    NSMutableArray<NSString *> *urls = [NSMutableArray new];
    if (downloadURL.length) [urls addObject:CFMirrorDownloadURL(downloadURL)];
    for (NSString *candidate in CFCDNURLs(file[@"id"], CFString(file[@"fileName"]))) {
        if (![urls containsObject:candidate]) [urls addObject:candidate];
    }
    NSDictionary *download = @{@"filename": CFString(file[@"fileName"]), @"url": (urls.firstObject ?: @""), @"urls": urls, @"size": [file[@"fileLength"] isKindOfClass:NSNumber.class] ? file[@"fileLength"] : @0, @"hashes": @{@"sha1": sha1}, @"primary": @YES};
    // isEarlyAccessContent is null for ordinary files on the mirror, which is what crashed
    // the versions screen: [NSNull boolValue] is an unrecognized selector.
    BOOL available = CFBool(file[@"isAvailable"]) && !CFBool(file[@"isServerPack"]) && !CFBool(file[@"isEarlyAccessContent"]) && urls.count > 0;
    NSMutableArray *dependencies = [NSMutableArray new];
    for (id dep in [file[@"dependencies"] isKindOfClass:NSArray.class] ? file[@"dependencies"] : @[]) {
        if (![dep isKindOfClass:NSDictionary.class]) continue;
        NSString *type = @{@3: @"required", @5: @"incompatible"}[dep[@"relationType"]];
        if (type && CFIdentifier(dep[@"modId"]).length) [dependencies addObject:@{@"project_id": CFIdentifier(dep[@"modId"]), @"dependency_type": type}];
    }
    return @{@"id": CFIdentifier(file[@"id"]), @"project_id": CFIdentifier(file[@"modId"]), @"provider": @"curseforge", @"name": CFString(file[@"displayName"]), @"version_number": CFString(file[@"displayName"]), @"date_published": CFString(file[@"fileDate"]), @"game_versions": versions, @"loaders": loaders, @"version_type": (@{@1: @"release", @2: @"beta", @3: @"alpha"}[file[@"releaseType"]] ?: @""), @"files": @[download], @"downloadUnavailable": @(!available), @"dependencies": dependencies};
}
- (NSArray<NSDictionary *> *)versionsForProject:(NSString *)projectID filters:(NSDictionary *)filters {
    NSMutableArray *versions = [NSMutableArray new];
    NSMutableDictionary *params = [@{@"pageSize": @50} mutableCopy];
    if (CFString(filters[@"mcVersion"]).length) params[@"gameVersion"] = filters[@"mcVersion"];
    if (CFLoader(filters)) params[@"modLoaderType"] = CFLoader(filters);
    for (NSUInteger offset = 0; offset < 10000; offset += 50) {
        params[@"index"] = @(offset);
        id response = [self getEndpoint:[NSString stringWithFormat:@"mods/%@/files", projectID] params:params];
        NSArray *files = [self listFromResponse:response];
        if (!files) return nil;
        for (id file in files) { NSDictionary *version = [self.class versionFromFile:file]; if (version) [versions addObject:version]; }
        NSDictionary *pagination = [response[@"pagination"] isKindOfClass:NSDictionary.class] ? response[@"pagination"] : @{};
        if (!files.count || offset + files.count >= CFUnsigned(pagination[@"totalCount"])) break;
    }
    return [[ModrinthSearchFilters versions:versions matchingFilters:filters] sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"date_published" ascending:NO]]];
}
- (NSDictionary *)projectForID:(NSString *)projectID {
    id response = [self getEndpoint:[@"mods/" stringByAppendingString:projectID] params:nil];
    id item = [response isKindOfClass:NSDictionary.class] ? response[@"data"] : nil;
    if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSNumber.class]) return nil;
    NSDictionary *logo = [item[@"logo"] isKindOfClass:NSDictionary.class] ? item[@"logo"] : @{};
    NSDictionary *links = [item[@"links"] isKindOfClass:NSDictionary.class] ? item[@"links"] : @{};
    return @{@"id": CFIdentifier(item[@"id"]), @"provider": @"curseforge", @"contentType": @"mod", @"title": CFString(item[@"name"]), @"description": CFString(item[@"summary"]), @"imageUrl": CFString(logo[@"thumbnailUrl"]), @"author": @"", @"websiteUrl": CFString(links[@"websiteUrl"])};
}
- (NSDictionary *)versionForID:(NSString *)versionID projectID:(NSString *)projectID {
    id response = [self getEndpoint:[NSString stringWithFormat:@"mods/%@/files/%@", projectID, versionID] params:nil];
    return [response isKindOfClass:NSDictionary.class] ? [self.class versionFromFile:response[@"data"]] : nil;
}

#pragma mark - Modpacks

// Same detail shape ModrinthAPI fills in, so the modpack screen and the
// download task do not care which provider a pack came from.
- (void)loadDetailsOfMod:(NSMutableDictionary *)item {
    if (![item isKindOfClass:NSMutableDictionary.class]) {
        self.lastError = [NSError errorWithDomain:@"CurseForge" code:3 userInfo:@{NSLocalizedDescriptionKey: @"This modpack could not be opened."}];
        return;
    }
    NSString *projectID = CFIdentifier(item[@"id"]);
    if (!projectID.length) {
        self.lastError = [NSError errorWithDomain:@"CurseForge" code:3 userInfo:@{NSLocalizedDescriptionKey: @"This modpack could not be opened."}];
        return;
    }
    NSArray<NSDictionary *> *versions = [self versionsForProject:projectID filters:@{@"contentType": @"modpack"}];
    if (!versions) return;

    NSMutableArray<NSString *> *names = [NSMutableArray new];
    NSMutableArray<NSString *> *mcNames = [NSMutableArray new];
    NSMutableArray<NSNumber *> *sizes = [NSMutableArray new];
    NSMutableArray<NSString *> *urls = [NSMutableArray new];
    NSMutableArray<NSString *> *hashes = [NSMutableArray new];
    for (NSDictionary *version in versions) {
        NSDictionary *file = [version[@"files"] isKindOfClass:NSArray.class] ?
            [version[@"files"] firstObject] : nil;
        NSString *url = CFString(file[@"url"]);
        // Server packs and files CurseForge will not hand out never reach
        // the version menu; picking one could only fail later.
        if (![file isKindOfClass:NSDictionary.class] || !url.length ||
            CFBool(version[@"downloadUnavailable"])) {
            continue;
        }
        NSString *name = CFString(version[@"name"]);
        if (!name.length) name = CFString(version[@"version_number"]);
        if (!name.length) name = CFString(file[@"filename"]);
        NSArray *games = [version[@"game_versions"] isKindOfClass:NSArray.class] ?
            version[@"game_versions"] : @[];
        NSDictionary *hashMap = [file[@"hashes"] isKindOfClass:NSDictionary.class] ?
            file[@"hashes"] : @{};
        [names addObject:name.length ? name : @"Modpack"];
        [mcNames addObject:CFString(games.firstObject)];
        [sizes addObject:[file[@"size"] isKindOfClass:NSNumber.class] ? file[@"size"] : @0];
        [urls addObject:url];
        // Empty, not NSNull: the download task reads sha.length directly.
        [hashes addObject:CFString(hashMap[@"sha1"])];
    }
    if (!names.count) {
        self.lastError = [NSError errorWithDomain:@"CurseForge" code:4 userInfo:@{NSLocalizedDescriptionKey: @"This modpack has no downloadable versions."}];
        return;
    }
    item[@"versionNames"] = names;
    item[@"mcVersionNames"] = mcNames;
    item[@"versionSizes"] = sizes;
    item[@"versionUrls"] = urls;
    item[@"versionHashes"] = hashes;
    item[@"versionDetailsLoaded"] = @(YES);
}

// Resolve manifest files[] entries (projectID + fileID) to downloadable
// files. Batch first so a 200-mod pack is a couple of requests, not 200;
// a batch the mirror refuses falls back to one request per file, but a
// batch that timed out does not (that would multiply an already long wait).
- (NSDictionary<NSNumber *, NSDictionary *> *)resolvePackFiles:(NSArray<NSDictionary *> *)entries
                                                    downloader:(MinecraftResourceDownloadTask *)downloader {
    NSMutableDictionary<NSNumber *, NSDictionary *> *resolved = [NSMutableDictionary new];
    NSUInteger chunkSize = 100;
    for (NSUInteger start = 0; start < entries.count; start += chunkSize) {
        if (downloader.isCancelled || downloader.progress.cancelled) return nil;
        NSArray<NSDictionary *> *chunk = [entries subarrayWithRange:
            NSMakeRange(start, MIN(chunkSize, entries.count - start))];
        NSMutableArray<NSNumber *> *fileIDs = [NSMutableArray new];
        for (NSDictionary *entry in chunk) [fileIDs addObject:entry[@"fileID"]];

        // Above 120 so the shared request layer does not retry a timeout.
        self.requestTimeout = 121;
        NSArray *files = [self listFromResponse:
            [self postEndpoint:@"mods/files" params:@{@"fileIds": fileIDs}]];
        BOOL timedOut = [self.lastError.domain isEqual:NSURLErrorDomain] &&
            self.lastError.code == NSURLErrorTimedOut;
        if (files) {
            for (id file in files) {
                NSDictionary *version = [self.class versionFromFile:file];
                NSNumber *fileID = [file isKindOfClass:NSDictionary.class] &&
                    [file[@"id"] isKindOfClass:NSNumber.class] ? file[@"id"] : nil;
                if (version && fileID) resolved[fileID] = version;
            }
        } else if (timedOut) {
            return nil;
        }
        for (NSDictionary *entry in chunk) {
            if (resolved[entry[@"fileID"]]) continue;
            if (downloader.isCancelled || downloader.progress.cancelled) return nil;
            NSDictionary *version = [self versionForID:CFIdentifier(entry[@"fileID"])
                                             projectID:CFIdentifier(entry[@"projectID"])];
            if (version) resolved[entry[@"fileID"]] = version;
        }
    }
    return resolved;
}

- (void)downloader:(MinecraftResourceDownloadTask *)downloader submitDownloadTasksFromPackage:(NSString *)packagePath toPath:(NSString *)destPath {
    NSError *error;
    UZKArchive *archive = [[UZKArchive alloc] initWithPath:packagePath error:&error];
    if (error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:localize(@"content.modpack.error_open", nil), error.localizedDescription]];
        return;
    }

    NSData *manifestData = [archive extractDataFromFile:@"manifest.json" error:&error];
    NSDictionary *manifest = manifestData ?
        [NSJSONSerialization JSONObjectWithData:manifestData options:kNilOptions error:&error] : nil;
    if (![manifest isKindOfClass:NSDictionary.class] ||
        ![CFString(manifest[@"manifestType"]) isEqualToString:@"minecraftModpack"]) {
        [downloader finishDownloadWithErrorString:
            @"This file is not a valid CurseForge modpack: manifest.json is missing or is not a Minecraft modpack manifest."];
        return;
    }

    // A local pack is untrusted input: validate everything the install
    // relies on, and resolve every file, before downloading or writing.
    NSString *packName = CFString(manifest[@"name"]);
    if (!packName.length) packName = destPath.lastPathComponent;
    NSDictionary *minecraft = [manifest[@"minecraft"] isKindOfClass:NSDictionary.class] ?
        manifest[@"minecraft"] : nil;
    NSString *minecraftVersion = CFString(minecraft[@"version"]);
    NSArray *manifestFiles = manifest[@"files"];
    if (!minecraftVersion.length || ![manifestFiles isKindOfClass:NSArray.class]) {
        [downloader finishDownloadWithErrorString:
            @"This CurseForge modpack is missing its Minecraft version or file list."];
        return;
    }

    NSMutableDictionary *dependencies = [@{@"minecraft": minecraftVersion} mutableCopy];
    id modLoaders = minecraft[@"modLoaders"];
    if (modLoaders && ![modLoaders isKindOfClass:NSArray.class]) {
        [downloader finishDownloadWithErrorString:
            @"This CurseForge modpack has an invalid mod loader list."];
        return;
    }
    NSString *loaderID = nil;
    for (id loader in (NSArray *)modLoaders ?: @[]) {
        if (![loader isKindOfClass:NSDictionary.class]) continue;
        NSString *candidate = CFString(loader[@"id"]);
        if (!candidate.length) continue;
        if (!loaderID) loaderID = candidate;
        if (CFBool(loader[@"primary"])) { loaderID = candidate; break; }
    }
    if ([(NSArray *)modLoaders count] && !loaderID) {
        [downloader finishDownloadWithErrorString:
            @"This CurseForge modpack does not name a mod loader Amethyst can install."];
        return;
    }
    if (loaderID) {
        // Loader ids look like forge-47.2.0 / fabric-0.15.11; translate to
        // the dependency keys ModpackUtils already understands.
        NSRange separator = [loaderID rangeOfString:@"-"];
        NSString *loaderName = separator.location == NSNotFound ? loaderID.lowercaseString :
            [loaderID substringToIndex:separator.location].lowercaseString;
        NSString *loaderVersion = separator.location == NSNotFound ? @"" :
            [loaderID substringFromIndex:separator.location + 1];
        NSString *dependencyKey = @{@"forge": @"forge", @"neoforge": @"neoforge",
            @"fabric": @"fabric-loader", @"quilt": @"quilt-loader"}[loaderName];
        if (!dependencyKey || !loaderVersion.length) {
            [downloader finishDownloadWithErrorString:[NSString stringWithFormat:
                @"This modpack needs a loader Amethyst does not install from modpacks yet: %@", loaderID]];
            return;
        }
        dependencies[dependencyKey] = loaderVersion;
    }
    NSDictionary<NSString *, NSString *> *depInfo = [ModpackUtils infoForDependencies:dependencies];
    if (!depInfo[@"id"]) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:
            @"This modpack needs a loader Amethyst does not install from modpacks yet: %@",
            loaderID ?: @"unknown"]];
        return;
    }

    NSString *overrides = CFString(manifest[@"overrides"]);
    if (!overrides.length) overrides = @"overrides";
    if ([overrides hasPrefix:@"/"] || [overrides.pathComponents containsObject:@".."]) {
        [downloader finishDownloadWithErrorString:
            @"This CurseForge modpack has an invalid overrides folder."];
        return;
    }

    // Optional files (required: false) install too, like Modrinth packs:
    // the whole pack the author shipped, no questions asked.
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray new];
    NSMutableSet<NSNumber *> *seenFileIDs = [NSMutableSet new];
    for (id entry in manifestFiles) {
        if (![entry isKindOfClass:NSDictionary.class]) {
            [downloader finishDownloadWithErrorString:
                @"This CurseForge modpack has an invalid file entry."];
            return;
        }
        long long projectID = CFUnsigned(entry[@"projectID"]);
        long long fileID = CFUnsigned(entry[@"fileID"]);
        if (projectID <= 0 || fileID <= 0) {
            [downloader finishDownloadWithErrorString:
                @"This CurseForge modpack has an invalid file entry."];
            return;
        }
        if ([seenFileIDs containsObject:@(fileID)]) continue;
        [seenFileIDs addObject:@(fileID)];
        [entries addObject:@{@"projectID": @(projectID), @"fileID": @(fileID)}];
    }

    NSDictionary<NSNumber *, NSDictionary *> *resolved =
        [self resolvePackFiles:entries downloader:downloader];
    if (downloader.isCancelled || downloader.progress.cancelled) return;
    if (!resolved) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:
            @"Could not get this modpack's file list from CurseForge: %@",
            self.lastError.localizedDescription ?: @"unknown error"]];
        return;
    }

    // Download URLs come from the CurseForge API only, never from the zip,
    // so a local file cannot point downloads anywhere else. Files whose
    // downloadUrl CurseForge withholds already carry CDN candidates from
    // versionFromFile:.
    NSMutableArray<NSDictionary *> *plan = [NSMutableArray new];
    NSMutableSet<NSString *> *seenPaths = [NSMutableSet new];
    for (NSDictionary *entry in entries) {
        NSDictionary *version = resolved[entry[@"fileID"]];
        NSDictionary *file = [version[@"files"] isKindOfClass:NSArray.class] ?
            [version[@"files"] firstObject] : nil;
        NSString *fileName = CFString(file[@"filename"]);
        NSString *url = CFString(file[@"url"]);
        if (!version || ![CFString(version[@"project_id"]) isEqualToString:CFIdentifier(entry[@"projectID"])] ||
            ![file isKindOfClass:NSDictionary.class] || !url.length ||
            CFBool(version[@"downloadUnavailable"])) {
            [downloader finishDownloadWithErrorString:[NSString stringWithFormat:
                @"A file in this modpack is not available for download: %@",
                fileName.length ? fileName : CFIdentifier(entry[@"fileID"])]];
            return;
        }
        if (!fileName.length || ![fileName.lastPathComponent isEqualToString:fileName] ||
            [fileName isEqualToString:@"."] || [fileName isEqualToString:@".."] ||
            [fileName containsString:@"\\"]) {
            [downloader finishDownloadWithErrorString:[NSString stringWithFormat:
                @"This modpack has an invalid file name: %@", fileName ?: @"(no name)"]];
            return;
        }
        NSString *relativePath = [@"mods" stringByAppendingPathComponent:fileName];
        NSString *path = [ModpackUtils safePathForRelativePath:relativePath withinDirectory:destPath];
        if (!path) {
            [downloader finishDownloadWithErrorString:[NSString stringWithFormat:
                @"This modpack has an invalid file entry: %@", relativePath]];
            return;
        }
        if ([seenPaths containsObject:path.lowercaseString]) continue;
        [seenPaths addObject:path.lowercaseString];
        NSDictionary *hashMap = [file[@"hashes"] isKindOfClass:NSDictionary.class] ?
            file[@"hashes"] : @{};
        [plan addObject:@{@"url": url,
            @"size": [file[@"size"] isKindOfClass:NSNumber.class] ? file[@"size"] : @0,
            @"sha": CFString(hashMap[@"sha1"]),
            @"path": path,
            @"relativePath": relativePath}];
    }

    downloader.progress.totalUnitCount = plan.count;
    // Profile name decided up front: the loader install queued below
    // needs it, and it must be queued before any file download can
    // finish the progress (a fully cached pack finishes instantly).
    PLProfiles *profiles = PLProfiles.current;
    NSString *profileName = packName;
    for (NSUInteger suffix = 2; profiles.profiles[profileName]; suffix++) {
        profileName = [NSString stringWithFormat:@"%@ %lu", packName, (unsigned long)suffix];
    }
    [ModpackUtils queueLoaderInstallIfNeededForDepInfo:depInfo
                                            downloader:downloader
                                           profileName:profileName];
    for (NSDictionary *item in plan) {
        if (downloader.isCancelled || downloader.progress.cancelled) return;
        NSURLSessionDownloadTask *task = [downloader createDownloadTask:item[@"url"]
            size:[item[@"size"] unsignedLongLongValue]
            sha:[item[@"sha"] length] ? item[@"sha"] : nil
            altName:nil toPath:item[@"path"]];
        if (task) {
            [downloader.fileList addObject:item[@"relativePath"]];
            [task resume];
        } else if (!downloader.progress.cancelled) {
            downloader.progress.completedUnitCount++;
        } else {
            return; // cancelled
        }
    }

    [ModpackUtils archive:archive extractDirectory:overrides toPath:destPath error:&error];
    if (error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:localize(@"content.modpack.error_overrides", nil), error.localizedDescription]];
        return;
    }

    // Delete package cache
    [NSFileManager.defaultManager removeItemAtPath:packagePath error:nil];

    // Download dependency client json (if available)
    if (depInfo[@"json"]) {
        NSString *jsonPath = [NSString stringWithFormat:@"%1$s/versions/%2$@/%2$@.json", getenv("GAME_DIR"), depInfo[@"id"]];
        NSURLSessionDownloadTask *task = [downloader createDownloadTask:depInfo[@"json"] size:0 sha:nil altName:nil toPath:jsonPath];
        [task resume];
    }
    // Forge/NeoForge: the loader installer jar was queued with the
    // pack files above and runs headless after every download finishes.

    // Create profile under the name decided above.
    NSMutableDictionary *profile = @{
        @"gameDir": [NSString stringWithFormat:@"./custom_gamedir/%@", destPath.lastPathComponent],
        @"name": profileName,
        @"lastVersionId": depInfo[@"id"]
    }.mutableCopy;
    // The online flow drops the pack icon in tmp; a local pack has none,
    // so only attach an icon when that file really exists.
    NSData *iconData = [NSData dataWithContentsOfFile:
        [NSTemporaryDirectory() stringByAppendingPathComponent:@"icon.png"]];
    if (iconData.length) {
        profile[@"icon"] = [NSString stringWithFormat:@"data:image/png;base64,%@",
            [iconData base64EncodedStringWithOptions:0]];
    }
    profiles.profiles[profileName] = profile;
    profiles.selectedProfileName = profileName;
    NSLog(@"[ModpackDL] Installed %@ as profile %@ (%@)", packName, profileName, depInfo[@"id"]);
}
@end
