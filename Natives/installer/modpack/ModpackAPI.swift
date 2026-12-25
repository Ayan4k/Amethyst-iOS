import Foundation

// Swift port of ModpackAPI.m. Same class name, selectors, properties,
// strings and request behaviour (synchronous request with one retry,
// 30s default timeout, User-Agent for Modrinth/MCIM hosts).
// AFNetworking stays Objective-C via the bridging header.
// Subclasses (ModrinthAPI/CurseForgeAPI) override the abstract methods;
// calling one on the base class raised doesNotRecognizeSelector in the
// original and still does here.
@objc(ModpackAPI)
class ModpackAPI: NSObject {

    @objc var baseURL: String!
    // Per-request limit. A list request that is allowed to run long sets
    // this high instead of the 30s default that used to cut CurseForge
    // off mid-answer.
    @objc var requestTimeout: TimeInterval = 30
    @objc var lastError: NSError?
    @objc var reachedLastPage: Bool = false

    @objc(initWithURL:)
    init(url: String?) {
        super.init()
        self.baseURL = url
        self.requestTimeout = 30
    }

    // [ModrinthAPI new] / [CurseForgeAPI new] in the original went
    // through their own -init, which calls initWithURL:.
    override init() {
        super.init()
        self.requestTimeout = 30
    }

    // MARK: - Interface methods (abstract in the original)

    @objc(loadDetailsOfMod:)
    func loadDetails(ofMod item: NSMutableDictionary) {
        doesNotRecognizeSelector(Selector(("loadDetailsOfMod:")))
    }

    @objc(searchModWithFilters:previousPageResult:)
    func searchMod(withFilters searchFilters: [AnyHashable: Any],
                   previousPageResult prevResult: NSMutableArray?) -> NSMutableArray? {
        doesNotRecognizeSelector(Selector(("searchModWithFilters:previousPageResult:")))
        return nil
    }

    @objc(downloader:submitDownloadTasksFromPackage:toPath:)
    func downloader(_ downloader: MinecraftResourceDownloadTask,
                    submitDownloadTasksFromPackage packagePath: String,
                    toPath destPath: String) {
        doesNotRecognizeSelector(
            Selector(("downloader:submitDownloadTasksFromPackage:toPath:")))
    }

    @objc(categoriesForContentType:)
    func categories(forContentType type: String) -> [NSDictionary]? {
        doesNotRecognizeSelector(Selector(("categoriesForContentType:")))
        return nil
    }

    @objc(versionsForProject:filters:)
    func versions(forProject projectID: String,
                  filters: [AnyHashable: Any]) -> [NSDictionary]? {
        doesNotRecognizeSelector(Selector(("versionsForProject:filters:")))
        return nil
    }

    @objc(projectForID:)
    func project(forID projectID: String) -> NSDictionary? {
        doesNotRecognizeSelector(Selector(("projectForID:")))
        return nil
    }

    @objc(versionForID:projectID:)
    func version(forID versionID: String, projectID: String) -> NSDictionary? {
        doesNotRecognizeSelector(Selector(("versionForID:projectID:")))
        return nil
    }

    // MARK: - Requests

    @objc(getEndpoint:params:)
    func getEndpoint(_ endpoint: String,
                     params: [AnyHashable: Any]?) -> Any? {
        return requestEndpoint(endpoint, params: params, post: false)
    }

    @objc func requestHeaders() -> [String: String] { return [:] }

    @objc(postEndpoint:params:)
    func postEndpoint(_ endpoint: String,
                      params: [AnyHashable: Any]?) -> Any? {
        return requestEndpoint(endpoint, params: params, post: true)
    }

    @objc(requestEndpoint:params:post:)
    func requestEndpoint(_ endpoint: String,
                         params: [AnyHashable: Any]?, post: Bool) -> Any? {
        let result = performRequest(endpoint, params: params, post: post)
        if result != nil { return result }
        // One retry for a dropped connection or a bad gateway. A real
        // timeout on a request we deliberately let run long is not
        // retried: that doubles the wait.
        let timedOut = lastError?.domain == NSURLErrorDomain
            && lastError?.code == NSURLErrorTimedOut
        if timedOut && requestTimeout > 120 { return nil }
        NSLog("[ModpackAPI] %@ failed (%@), retrying once", endpoint,
              lastError?.localizedDescription ?? "")
        return performRequest(endpoint, params: params, post: post)
    }

    @objc(performRequest:params:post:)
    func performRequest(_ endpoint: String,
                        params: [AnyHashable: Any]?, post: Bool) -> Any? {
        lastError = nil
        var result: Any?
        let group = DispatchGroup()
        group.enter()
        let url = (baseURL as NSString).appendingPathComponent(endpoint)
        let manager = AFHTTPSessionManager()
        if post { manager.requestSerializer = AFJSONRequestSerializer() }
        manager.requestSerializer.timeoutInterval = requestTimeout
        if baseURL.contains("api.modrinth.com")
            || baseURL.contains("mod.mcimirror.top") {
            manager.requestSerializer.setValue(
                "AngelAuraAmethyst/1.0 (https://github.com/AngelAuraMC/Amethyst-iOS)",
                forHTTPHeaderField: "User-Agent")
        }
        let success: (URLSessionDataTask?, Any?) -> Void = { _, obj in
            result = obj
            group.leave()
        }
        let failure: (URLSessionDataTask?, Error) -> Void = { [self] _, error in
            lastError = error as NSError
            group.leave()
        }
        if post {
            manager.post(url, parameters: params, headers: requestHeaders(),
                         progress: nil, success: success, failure: failure)
        } else {
            manager.get(url, parameters: params, headers: requestHeaders(),
                        progress: nil, success: success, failure: failure)
        }
        group.wait()
        manager.invalidateSessionCancelingTasks(false, resetSession: false)
        return result
    }

    @objc(installModpackFromDetail:atIndex:)
    func installModpack(fromDetail modDetail: [AnyHashable: Any],
                        at selectedVersion: UInt) {
        // Pass details to LauncherNavigationController
        let userInfo: [AnyHashable: Any] = [
            "detail": modDetail,
            "index": NSNumber(value: selectedVersion),
        ]
        NotificationCenter.default.post(
            name: Notification.Name("InstallModpack"),
            object: self, userInfo: userInfo)
    }
}
