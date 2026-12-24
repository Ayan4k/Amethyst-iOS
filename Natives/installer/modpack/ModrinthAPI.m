#import "MinecraftResourceDownloadTask.h"
#import "ModrinthAPI.h"
#import "utils.h"
#import "ModrinthSearchFilters.h"
#import "PLProfiles.h"

// JSON null arrives as NSNull, which answers no numeric selector at all.
static unsigned long long MRUnsigned(id value) {
    if ([value isKindOfClass:NSNumber.class]) return [value unsignedLongLongValue];
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value longLongValue] > 0 ? (unsigned long long)[(NSString *)value longLongValue] : 0;
    return 0;
}
@implementation ModrinthAPI

- (instancetype)init {
    return [super initWithURL:@"https://api.modrinth.com/v2"];
}

- (NSArray<NSString *> *)modCategories {
    NSArray *records = [self categoriesForContentType:@"mod"];
    return records ? [records valueForKey:@"id"] : nil;
}
- (NSArray<NSDictionary *> *)categoriesForContentType:(NSString *)type {
    id response = [self getEndpoint:@"tag/category" params:nil];
    if (!response) return nil;
    if (![response isKindOfClass:NSArray.class]) {
        self.lastError = [NSError errorWithDomain:@"Modrinth" code:4 userInfo:@{NSLocalizedDescriptionKey: localize(@"content.modrinth.invalid_categories", nil)}];
        return nil;
    }
    NSMutableArray *records = [NSMutableArray new];
    for (NSString *name in [ModrinthSearchFilters categoriesFromTags:response contentType:type]) [records addObject:@{@"id": name, @"slug": name}];
    return records;
}

- (NSMutableArray *)searchModWithFilters:(NSDictionary *)searchFilters previousPageResult:(NSMutableArray *)modrinthSearchResult {
    int limit = 50;

    NSDictionary *params = [ModrinthSearchFilters searchParameters:searchFilters offset:modrinthSearchResult.count limit:limit];
    NSDictionary *response = [self getEndpoint:@"search" params:params];
    if (!response) {
        return nil;
    }

    if (![response isKindOfClass:NSDictionary.class] || ![response[@"hits"] isKindOfClass:NSArray.class]) {
        self.lastError = [NSError errorWithDomain:@"Modrinth" code:1 userInfo:@{NSLocalizedDescriptionKey: localize(@"content.modrinth.invalid_search", nil)}];
        return nil;
    }
    NSMutableArray *result = modrinthSearchResult ? [modrinthSearchResult mutableCopy] : [NSMutableArray new];
    for (NSDictionary *hit in response[@"hits"]) {
        if (![hit isKindOfClass:NSDictionary.class] || ![hit[@"project_id"] isKindOfClass:NSString.class]) continue;
        BOOL isModpack = [hit[@"project_type"] isEqualToString:@"modpack"];
        [result addObject:@{
            @"apiSource": @(1), // Constant MODRINTH
            @"isModpack": @(isModpack),
            @"id": hit[@"project_id"],
            @"provider": @"modrinth",
            @"contentType": [ModrinthSearchFilters contentTypeForFilters:searchFilters],
            @"websiteUrl": [NSString stringWithFormat:@"https://modrinth.com/%@/%@", [ModrinthSearchFilters contentTypeForFilters:searchFilters], hit[@"project_id"]],
            @"title": [hit[@"title"] isKindOfClass:NSString.class] ? hit[@"title"] : @"",
            @"description": [hit[@"description"] isKindOfClass:NSString.class] ? hit[@"description"] : @"",
            @"imageUrl": [hit[@"icon_url"] isKindOfClass:NSString.class] ? hit[@"icon_url"] : @"",
            @"author": [hit[@"author"] isKindOfClass:NSString.class] ? hit[@"author"] : @""
        }.mutableCopy];
    }
    self.reachedLastPage = result.count >= MRUnsigned(response[@"total_hits"]);
    return result;
}

- (NSArray<NSDictionary *> *)versionsForProject:(NSString *)projectID filters:(NSDictionary *)filters {
    id response = [self getEndpoint:[NSString stringWithFormat:@"project/%@/version", projectID] params:[ModrinthSearchFilters versionParameters:filters]];
    if (!response) return nil;
    if (![response isKindOfClass:NSArray.class]) {
        self.lastError = [NSError errorWithDomain:@"Modrinth" code:2 userInfo:@{NSLocalizedDescriptionKey: localize(@"content.modrinth.invalid_versions", nil)}];
        return nil;
    }
    // Search facets describe projects; only version tags prove this particular version matches both filters.
    return [ModrinthSearchFilters versions:response matchingFilters:filters];
}

- (NSDictionary<NSString *, NSDictionary *> *)versionsForFileHashes:(NSArray<NSString *> *)hashes {
    if (!hashes.count) return @{};
    id response = [self postEndpoint:@"version_files" params:@{@"hashes": hashes, @"algorithm": @"sha1"}];
    if (!response) return nil;
    if (![response isKindOfClass:NSDictionary.class]) {
        self.lastError = [NSError errorWithDomain:@"Modrinth" code:3 userInfo:@{NSLocalizedDescriptionKey: localize(@"content.modrinth.invalid_files", nil)}];
        return nil;
    }
    return response;
}

- (NSDictionary *)projectForID:(NSString *)projectID {
    id item = [self getEndpoint:[@"project/" stringByAppendingString:projectID] params:nil];
    if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSString.class]) return nil;
    return @{@"id": item[@"id"], @"provider": @"modrinth", @"contentType": @"mod", @"title": item[@"title"] ?: projectID, @"description": item[@"description"] ?: @"", @"imageUrl": [item[@"icon_url"] isKindOfClass:NSString.class] ? item[@"icon_url"] : @"", @"author": @"", @"websiteUrl": [@"https://modrinth.com/mod/" stringByAppendingString:projectID]};
}
- (NSDictionary *)versionForID:(NSString *)versionID projectID:(NSString *)projectID {
    id item = [self getEndpoint:[@"version/" stringByAppendingString:versionID] params:nil];
    return [item isKindOfClass:NSDictionary.class] && [item[@"id"] isKindOfClass:NSString.class] ? item : nil;
}

- (void)loadDetailsOfMod:(NSMutableDictionary *)item {
    NSArray *response = [self getEndpoint:[NSString stringWithFormat:@"project/%@/version", item[@"id"]] params:nil];
    if (!response) {
        return;
    }
    NSArray<NSString *> *names = [response valueForKey:@"name"];
    NSMutableArray<NSString *> *mcNames = [NSMutableArray new];
    NSMutableArray<NSString *> *urls = [NSMutableArray new];
    NSMutableArray<NSString *> *hashes = [NSMutableArray new];
    NSMutableArray<NSString *> *sizes = [NSMutableArray new];
    [response enumerateObjectsUsingBlock:
  ^(NSDictionary *version, NSUInteger i, BOOL *stop) {
        NSDictionary *file = [version[@"files"] firstObject];
        mcNames[i] = [version[@"game_versions"] firstObject];
        sizes[i] = file[@"size"];
        urls[i] = file[@"url"];
        NSDictionary *hashesMap = file[@"hashes"];
        hashes[i] = hashesMap[@"sha1"] ?: [NSNull null];
    }];
    item[@"versionNames"] = names;
    item[@"mcVersionNames"] = mcNames;
    item[@"versionSizes"] = sizes;
    item[@"versionUrls"] = urls;
    item[@"versionHashes"] = hashes;
    item[@"versionDetailsLoaded"] = @(YES);
}

- (void)downloader:(MinecraftResourceDownloadTask *)downloader submitDownloadTasksFromPackage:(NSString *)packagePath toPath:(NSString *)destPath {
    NSError *error;
    UZKArchive *archive = [[UZKArchive alloc] initWithPath:packagePath error:&error];
    if (error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:localize(@"content.modpack.error_open", nil), error.localizedDescription]];
        return;
    }

    NSData *indexData = [archive extractDataFromFile:@"modrinth.index.json" error:&error];
    NSDictionary* indexDict = indexData ?
        [NSJSONSerialization JSONObjectWithData:indexData options:kNilOptions error:&error] : nil;
    if (![indexDict isKindOfClass:NSDictionary.class]) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:localize(@"content.modpack.error_index", nil),
            error.localizedDescription ?: @"modrinth.index.json is missing or not a JSON object"]];
        return;
    }
    // A local .mrpack is untrusted input: validate the shape the rest of
    // this method relies on before downloading or writing anything.
    NSString *packName = indexDict[@"name"];
    NSArray *indexFiles = indexDict[@"files"];
    NSDictionary *dependencies = indexDict[@"dependencies"];
    if (![packName isKindOfClass:NSString.class] || !packName.length ||
        ![indexFiles isKindOfClass:NSArray.class] ||
        ![dependencies isKindOfClass:NSDictionary.class] ||
        ![dependencies[@"minecraft"] isKindOfClass:NSString.class]) {
        [downloader finishDownloadWithErrorString:
            @"This file is not a valid Modrinth modpack: modrinth.index.json is missing its name, files or Minecraft version."];
        return;
    }
    NSDictionary<NSString *, NSString *> *depInfo = [ModpackUtils infoForDependencies:dependencies];
    if (!depInfo[@"id"]) {
        NSMutableArray *loaders = [dependencies.allKeys mutableCopy];
        [loaders removeObject:@"minecraft"];
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:
            @"This modpack needs a loader Amethyst does not install from modpacks yet: %@",
            loaders.count ? [loaders componentsJoinedByString:@", "] : @"unknown"]];
        return;
    }

    PLProfiles *profiles = PLProfiles.current;
    // Profile name decided up front: the loader install queued below
    // needs it, and it must be queued before any file download can
    // finish the progress (a fully cached pack finishes instantly).
    // Never overwrite an existing profile that shares the pack's name;
    // number the new one instead.
    NSString *profileName = packName;
    for (NSUInteger suffix = 2; profiles.profiles[profileName]; suffix++) {
        profileName = [NSString stringWithFormat:@"%@ %lu", packName, (unsigned long)suffix];
    }

    downloader.progress.totalUnitCount = indexFiles.count;
    [ModpackUtils queueLoaderInstallIfNeededForDepInfo:depInfo
                                            downloader:downloader
                                           profileName:profileName];
    for (NSDictionary *indexFile in indexFiles) {
        if (![indexFile isKindOfClass:NSDictionary.class]) continue;
        // Server-only files never belong in a client profile.
        NSString *clientEnv = [indexFile[@"env"] isKindOfClass:NSDictionary.class] ?
            indexFile[@"env"][@"client"] : nil;
        if ([clientEnv isEqualToString:@"unsupported"]) {
            downloader.progress.completedUnitCount++;
            continue;
        }
        NSString *relativePath = indexFile[@"path"];
        NSString *path = [ModpackUtils safePathForRelativePath:relativePath withinDirectory:destPath];
        NSArray *downloads = indexFile[@"downloads"];
        NSString *url = [downloads isKindOfClass:NSArray.class] ? downloads.firstObject : nil;
        if (!path || ![url isKindOfClass:NSString.class] || !url.length) {
            [downloader finishDownloadWithErrorString:[NSString stringWithFormat:
                @"This modpack has an invalid file entry: %@", relativePath ?: @"(no path)"]];
            return;
        }
        NSString *sha = [indexFile[@"hashes"] isKindOfClass:NSDictionary.class] ?
            indexFile[@"hashes"][@"sha1"] : nil;
        NSUInteger size = MRUnsigned(indexFile[@"fileSize"]);
        NSURLSessionDownloadTask *task = [downloader createDownloadTask:url size:size sha:sha altName:nil toPath:path];
        if (task) {
            [downloader.fileList addObject:indexFile[@"path"]];
            [task resume];
        } else if (!downloader.progress.cancelled) {
            downloader.progress.completedUnitCount++;
        } else {
            return; // cancelled
        }
    }

    [ModpackUtils archive:archive extractDirectory:@"overrides" toPath:destPath error:&error];
    if (error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:localize(@"content.modpack.error_overrides", nil), error.localizedDescription]];
        return;
    }

    [ModpackUtils archive:archive extractDirectory:@"client-overrides" toPath:destPath error:&error];
    if (error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:localize(@"content.modpack.error_client_overrides", nil), error.localizedDescription]];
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
    // The online flow drops the pack icon in tmp; a local .mrpack has
    // none, so only attach an icon when that file really exists.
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
