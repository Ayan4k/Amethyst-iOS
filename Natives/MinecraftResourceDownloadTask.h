#import <UIKit/UIKit.h>

@class ModpackAPI;

@interface MinecraftResourceDownloadTask : NSObject
@property NSProgress *progress, *textProgress;
@property NSMutableArray *fileList, *progressList;
@property NSMutableDictionary* metadata;
@property(nonatomic, copy) void(^handleError)(void);
@property(nonatomic, copy) void(^handleCancel)(void);
@property(nonatomic, readonly, getter=isCancelled) BOOL cancelled;
// The message finishDownloadWithErrorString: last reported, so the
// download queue can show/log it instead of a nil failure reason.
@property(nonatomic, copy, readonly) NSString *lastErrorMessage;
// Set by ModpackUtils when a modpack needs Forge/NeoForge installed:
// @{path, vendor, minecraftVersion, loaderVersion, versionId,
// profileName} for the downloaded installer jar. The navigation
// controller runs it headless after the downloads finish (it needs JIT
// and a JVM, so it cannot run inside the download task). Cleared on
// cancel/error so a failed pack never triggers a loader install.
@property(nonatomic, copy) NSDictionary *pendingLoaderInstall;

- (NSURLSessionDownloadTask *)createDownloadTask:(NSString *)url size:(NSUInteger)size sha:(NSString *)sha altName:(NSString *)altName toPath:(NSString *)path;
- (NSURLSessionDownloadTask *)createDownloadTask:(NSString *)url size:(NSUInteger)size sha:(NSString *)sha altName:(NSString *)altName toPath:(NSString *)path success:(void (^)(void))success;
- (void)finishDownloadWithErrorString:(NSString *)error;
// Stop all downloads, remove files this download newly created (so a
// wrong-version pick leaves no half-installed version behind), and invoke
// handleCancel. Files that already existed before the download are kept.
- (void)cancelDownload;

- (void)downloadVersion:(NSDictionary *)version;
- (void)downloadModpackFromAPI:(ModpackAPI *)api detail:(NSDictionary *)modDetail atIndex:(NSUInteger)selectedVersion;
// Install a local modpack file the user picked: a Modrinth .mrpack or a
// CurseForge .zip, told apart by the manifest inside, not the extension.
// The package itself is already on device; its files still download
// through this task, so progress, SHA checks and cancel behave like the
// online flow.
- (void)installLocalModpackAtPath:(NSString *)packagePath;

@end
