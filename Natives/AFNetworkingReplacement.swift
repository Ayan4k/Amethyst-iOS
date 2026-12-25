import Foundation
import UIKit

// AFNetworkingReplacement.swift
//
// In-house Swift replacement for the AFNetworking Objective-C library,
// covering exactly the subset Amethyst's Swift call sites use:
//
//   AFHTTPSessionManager   GET/POST with parameters/headers/progress/
//                          success/failure (JSON response by default)
//   AFURLSessionManager    dataTask / downloadTask with progress,
//                          downloadProgress(for:), session invalidation
//   AFHTTPRequestSerializer / AFJSONRequestSerializer
//                          timeoutInterval, setValue(_:forHTTPHeaderField:),
//                          form/query encoding, JSON bodies
//   AFHTTPResponseSerializer / AFJSONResponseSerializer /
//   AFImageResponseSerializer
//                          status-code + content-type validation,
//                          acceptableContentTypes
//   AFImageDownloader      sessionManager, in-memory image cache,
//                          duplicate-request coalescing
//   UIImageView / UIButton setImageWith / setImageFor /
//                          cancelImageDownloadTask / sharedImageDownloader
//   AFNetworkingOperationFailingURLResponseDataErrorKey
//
// Behaviour preserved from AFNetworking where call sites depend on it:
//   * JSON responses parse with mutable containers, so results bridge to
//     NSDictionary / NSArray exactly as before.
//   * Non-2xx (or unacceptable content type) responses fail with an
//     NSError in AFURLResponseSerializationErrorDomain whose userInfo
//     carries the failing response and the raw body under
//     AFNetworkingOperationFailingURLResponse(Data)ErrorKey.
//   * Transport errors (timeout, offline, cancelled, ...) pass through
//     untouched as the original NSURLError.
//   * GET parameters go in the query string; POST parameters are
//     form-encoded with the default serializer and JSON-encoded with
//     AFJSONRequestSerializer. Query/form encoding matches AFNetworking
//     (sorted keys, key[sub]=value, key[]=value, NSNumber booleans as
//     1/0, AF's percent-escape set).
//   * Completions and progress callbacks run on the main queue, like
//     AFNetworking's default completionQueue.
//   * Download tasks do not validate the HTTP status code (same as
//     AFNetworking); callers verify the file themselves (SHA/installer).
//
// Not replicated (unused by any call site): security policy / certificate
// pinning, reachability, network activity indicator, multipart uploads,
// PUT/DELETE/PATCH convenience methods, background-session resume data.
// AFNetworking's custom User-Agent / Accept-Language request headers are
// also not reproduced; URLSession's defaults are sent unless a call site
// sets its own header (Modrinth/CurseForge/User-Agent call sites do).
//
// One API cannot be replicated exactly: UIImageView's
// +sharedImageDownloader was an Objective-C category method that a
// subclass could override. Swift extension methods cannot be overridden,
// so ModrinthIconView's `override class func sharedImageDownloader()`
// must be deleted. That is safe because the default image serializer
// below already accepts image/webp and image/avif (the only reason that
// override existed). setImageWith still dispatches through
// type(of: self).sharedImageDownloader() so the intent stays visible.

// MARK: - Error keys (same string values as AFNetworking)

let AFNetworkingOperationFailingURLResponseErrorKey =
    "com.alamofire.networking.operation.response.error.response"
let AFNetworkingOperationFailingURLResponseDataErrorKey =
    "com.alamofire.networking.operation.response.error.data"
let AFURLResponseSerializationErrorDomain =
    "com.alamofire.error.serialization.response"

// MARK: - Request serialization

@objc(AFHTTPRequestSerializer)
class AFHTTPRequestSerializer: NSObject {

    /// Applied to every request this serializer builds. AFNetworking's
    /// default is 60 seconds, matching URLRequest's own default.
    @objc var timeoutInterval: TimeInterval = 60

    private var httpRequestHeaders: [String: String] = [:]
    private let headersLock = NSLock()

    @objc(setValue:forHTTPHeaderField:)
    func setValue(_ value: String?, forHTTPHeaderField field: String) {
        headersLock.lock()
        defer { headersLock.unlock() }
        httpRequestHeaders[field] = value
    }

    @objc(valueForHTTPHeaderField:)
    func value(forHTTPHeaderField field: String) -> String? {
        headersLock.lock()
        defer { headersLock.unlock() }
        return httpRequestHeaders[field]
    }

    /// Methods whose parameters AFNetworking encodes in the URI.
    var methodsEncodingParametersInURI: Set<String> { ["GET", "HEAD", "DELETE"] }

    func request(withMethod method: String, urlString: String,
                 parameters: Any?, headers: [String: String]?) throws -> URLRequest {
        guard let url = URL(string: urlString) else {
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "Invalid URL: \(urlString)"])
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if timeoutInterval > 0 {
            request.timeoutInterval = timeoutInterval
        }
        headersLock.lock()
        let serializerHeaders = httpRequestHeaders
        headersLock.unlock()
        for (field, value) in serializerHeaders {
            request.setValue(value, forHTTPHeaderField: field)
        }
        try encodeParameters(parameters, into: &request, method: method)
        // Explicit per-request headers win over serializer headers,
        // matching AFHTTPSessionManager's ordering.
        if let headers {
            for (field, value) in headers {
                request.setValue(value, forHTTPHeaderField: field)
            }
        }
        return request
    }

    /// Default serializer: query string for GET/HEAD/DELETE, otherwise a
    /// form-encoded body.
    func encodeParameters(_ parameters: Any?, into request: inout URLRequest,
                          method: String) throws {
        guard let parameters, !(parameters is NSNull) else { return }
        let query = afQueryString(from: parameters)
        if methodsEncodingParametersInURI.contains(method) {
            guard !query.isEmpty, let url = request.url else { return }
            let separator = url.query == nil ? "?" : "&"
            if let combined = URL(string: url.absoluteString + separator + query) {
                request.url = combined
            }
        } else {
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded; charset=utf-8",
                                 forHTTPHeaderField: "Content-Type")
            }
            request.httpBody = Data(query.utf8)
        }
    }
}

@objc(AFJSONRequestSerializer)
class AFJSONRequestSerializer: AFHTTPRequestSerializer {

    override init() {
        super.init()
        setValue("application/json", forHTTPHeaderField: "Accept")
    }

    override func encodeParameters(_ parameters: Any?,
                                   into request: inout URLRequest,
                                   method: String) throws {
        if methodsEncodingParametersInURI.contains(method) {
            try super.encodeParameters(parameters, into: &request, method: method)
            return
        }
        guard let parameters, !(parameters is NSNull) else { return }
        if request.value(forHTTPHeaderField: "Content-Type") == nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.httpBody = try JSONSerialization.data(
            withJSONObject: afNormalizedJSONValue(parameters), options: [])
    }
}

// MARK: - Query / form encoding (AFNetworking-compatible)

/// AFNetworking escapes the general delimiters `:#[]@` and the sub
/// delimiters `!$&'()*+,;=` on top of the URL-query allowed set.
private func afPercentEscaped(_ string: String) -> String {
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: ":#[]@!$&'()*+,;=")
    return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
}

/// Unwraps optionals boxed in `Any` (call sites build parameter
/// dictionaries like `["code": authcode as Any]`); nil becomes NSNull,
/// which is what bridging to NSDictionary produced for AFNetworking.
private func afUnwrapped(_ value: Any) -> Any {
    let mirror = Mirror(reflecting: value)
    if mirror.displayStyle == .optional {
        if let child = mirror.children.first {
            return afUnwrapped(child.value)
        }
        return NSNull()
    }
    return value
}

private func afQueryPairs(key: String, value: Any) -> [(String, String?)] {
    let value = afUnwrapped(value)
    if value is NSNull {
        return [(afPercentEscaped(key), nil)]
    }
    if let dictionary = value as? NSDictionary {
        // Sorted by key description, like AFNetworking, so the output is
        // deterministic.
        let keys = dictionary.allKeys.sorted {
            String(describing: $0) < String(describing: $1)
        }
        return keys.flatMap { subKey in
            afQueryPairs(key: "\(key)[\(subKey)]",
                         value: dictionary[subKey] as Any)
        }
    }
    if let array = value as? NSArray {
        return array.flatMap { afQueryPairs(key: "\(key)[]", value: $0) }
    }
    if let set = value as? NSSet {
        let sorted = set.allObjects.sorted {
            String(describing: $0) < String(describing: $1)
        }
        return sorted.flatMap { afQueryPairs(key: key, value: $0) }
    }
    // NSNumber (including bridged Bool, which describes as 1/0), String
    // and everything else serialize through their description, as in
    // AFNetworking.
    return [(afPercentEscaped(key),
             afPercentEscaped(String(describing: value)))]
}

private func afQueryString(from parameters: Any) -> String {
    let parameters = afUnwrapped(parameters)
    guard let dictionary = parameters as? NSDictionary else {
        return afQueryPairs(key: "", value: parameters)
            .map { pair in pair.1.map { "\(pair.0)=\($0)" } ?? pair.0 }
            .joined(separator: "&")
    }
    let keys = dictionary.allKeys.sorted {
        String(describing: $0) < String(describing: $1)
    }
    return keys.flatMap { key in
        afQueryPairs(key: String(describing: key),
                     value: dictionary[key] as Any)
    }.map { pair in pair.1.map { "\(pair.0)=\($0)" } ?? pair.0 }
        .joined(separator: "&")
}

/// Deep-normalizes Swift values for JSONSerialization: unwraps optionals
/// (nil -> NSNull), stringifies dictionary keys, keeps Bool as Bool.
private func afNormalizedJSONValue(_ value: Any) -> Any {
    let value = afUnwrapped(value)
    if value is NSNull || value is String || value is NSNumber {
        return value
    }
    if type(of: value) == Bool.self {
        return value
    }
    if let dictionary = value as? NSDictionary {
        var result: [String: Any] = [:]
        for key in dictionary.allKeys {
            result[String(describing: key)] =
                afNormalizedJSONValue(dictionary[key] as Any)
        }
        return result
    }
    if let array = value as? NSArray {
        return array.map { afNormalizedJSONValue($0) }
    }
    if let set = value as? NSSet {
        return set.allObjects.map { afNormalizedJSONValue($0) }
    }
    return String(describing: value)
}

// MARK: - Response serialization

@objc(AFHTTPResponseSerializer)
class AFHTTPResponseSerializer: NSObject {

    var acceptableStatusCodes: IndexSet? = IndexSet(200..<300)
    var acceptableContentTypes: Set<String>?

    /// Throws the same shape of error AFNetworking produced: domain
    /// AFURLResponseSerializationErrorDomain, code
    /// NSURLErrorBadServerResponse, failing response + raw data in
    /// userInfo. An empty body never fails the content-type check.
    func validate(response: URLResponse?, data: Data?) throws {
        guard let httpResponse = response as? HTTPURLResponse else { return }
        if let acceptableStatusCodes,
           !acceptableStatusCodes.contains(httpResponse.statusCode) {
            let description = String(
                format: "Request failed: %@ (%ld)",
                HTTPURLResponse.localizedString(
                    forStatusCode: httpResponse.statusCode),
                httpResponse.statusCode)
            throw afSerializationError(code: NSURLErrorBadServerResponse,
                                       description: description,
                                       response: httpResponse, data: data)
        }
        if let acceptableContentTypes, let data, !data.isEmpty {
            let contentType = httpResponse.mimeType ?? ""
            if !acceptableContentTypes.contains(contentType) {
                let description =
                    "Request failed: unacceptable content-type: \(contentType)"
                throw afSerializationError(code: NSURLErrorCannotDecodeContentData,
                                           description: description,
                                           response: httpResponse, data: data)
            }
        }
    }

    func responseObject(for response: URLResponse?, data: Data?) throws -> Any? {
        try validate(response: response, data: data)
        return data
    }
}

private func afSerializationError(code: Int, description: String,
                                  response: HTTPURLResponse?, data: Data?,
                                  underlying: Error? = nil) -> NSError {
    var userInfo: [String: Any] = [NSLocalizedDescriptionKey: description]
    if let response {
        userInfo[AFNetworkingOperationFailingURLResponseErrorKey] = response
        if let url = response.url {
            userInfo[NSURLErrorFailingURLErrorKey] = url
        }
    }
    if let data {
        userInfo[AFNetworkingOperationFailingURLResponseDataErrorKey] = data
    }
    if let underlying {
        userInfo[NSUnderlyingErrorKey] = underlying
    }
    return NSError(domain: AFURLResponseSerializationErrorDomain,
                   code: code, userInfo: userInfo)
}

@objc(AFJSONResponseSerializer)
class AFJSONResponseSerializer: AFHTTPResponseSerializer {

    override init() {
        super.init()
        acceptableContentTypes = ["application/json", "text/json",
                                  "text/javascript"]
    }

    override func responseObject(for response: URLResponse?,
                                 data: Data?) throws -> Any? {
        try validate(response: response, data: data)
        guard let data, !data.isEmpty else { return nil }
        do {
            // Mutable containers, like AFNetworking's default
            // readingOptions, so results bridge to NSMutableDictionary /
            // NSMutableArray.
            return try JSONSerialization.jsonObject(
                with: data, options: [.mutableContainers])
        } catch {
            throw afSerializationError(
                code: NSURLErrorCannotDecodeContentData,
                description: "Request failed: could not decode JSON response",
                response: response as? HTTPURLResponse, data: data,
                underlying: error)
        }
    }
}

@objc(AFImageResponseSerializer)
class AFImageResponseSerializer: AFHTTPResponseSerializer {

    override init() {
        super.init()
        // AFNetworking's original list, plus the modern formats its list
        // predates (webp/avif were added by a call site through a custom
        // downloader; heic/heif are what iOS itself produces).
        acceptableContentTypes = [
            "image/tiff", "image/jpeg", "image/gif", "image/png",
            "image/ico", "image/x-icon", "image/bmp", "image/x-bmp",
            "image/x-xbitmap", "image/x-win-bitmap",
            "image/webp", "image/avif", "image/heic", "image/heif",
        ]
    }

    override func responseObject(for response: URLResponse?,
                                 data: Data?) throws -> Any? {
        try validate(response: response, data: data)
        guard let data, !data.isEmpty,
              let image = UIImage(data: data, scale: UIScreen.main.scale)
        else {
            throw afSerializationError(
                code: NSURLErrorCannotDecodeContentData,
                description: "Request failed: could not decode image response",
                response: response as? HTTPURLResponse, data: data)
        }
        return image
    }
}

// MARK: - Session manager

/// URLSession retains its delegate; this proxy holds the manager weakly
/// so a manager with no active tasks can deallocate (and invalidate its
/// session) instead of leaking the way AFNetworking's managers did.
/// While tasks are active the manager retains itself (see
/// `retainedWhileActive`), so dropping the caller's reference right after
/// starting a request — as several call sites do — is safe.
private class AFSessionDelegateProxy: NSObject, URLSessionDataDelegate,
    URLSessionDownloadDelegate {
    weak var manager: AFURLSessionManager?

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        manager?.handleData(data, for: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        manager?.handleUploadProgress(totalBytesSent: totalBytesSent,
                                      totalBytesExpectedToSend:
                                        totalBytesExpectedToSend,
                                      for: task)
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        manager?.handleDownloadProgress(totalBytesWritten: totalBytesWritten,
                                        totalBytesExpectedToWrite:
                                            totalBytesExpectedToWrite,
                                        for: downloadTask)
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        manager?.handleDownloadFinished(at: location, for: downloadTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        manager?.handleCompletion(of: task, error: error)
    }
}

@objc(AFURLSessionManager)
class AFURLSessionManager: NSObject {

    @objc var responseSerializer: AFHTTPResponseSerializer =
        AFHTTPResponseSerializer()

    /// Queue completions/progress are delivered on. nil means the main
    /// queue, matching AFNetworking's default.
    var completionQueue: DispatchQueue?

    private let sessionConfiguration: URLSessionConfiguration
    private var delegateProxy = AFSessionDelegateProxy()
    private var session: URLSession!

    private class TaskState {
        var data = Data()
        var uploadProgress = Progress(totalUnitCount: 0)
        var downloadProgress = Progress(totalUnitCount: 0)
        var uploadProgressBlock: ((Progress) -> Void)?
        var downloadProgressBlock: ((Progress) -> Void)?
        var dataCompletion: ((URLResponse?, Any?, Error?) -> Void)?
        var downloadDestination: ((URL, URLResponse) -> URL)?
        var downloadCompletion: ((URLResponse?, URL?, Error?) -> Void)?
        var downloadedFileURL: URL?
        var fileMoveError: Error?
        var isDownload = false
    }

    private var taskStates: [Int: TaskState] = [:]
    private let statesLock = NSLock()
    /// Self-retain while any task is active; see AFSessionDelegateProxy.
    private var retainedWhileActive: AFURLSessionManager?

    override init() {
        sessionConfiguration = .default
        super.init()
        makeSession()
    }

    @objc(initWithSessionConfiguration:)
    init(sessionConfiguration configuration: URLSessionConfiguration) {
        sessionConfiguration = configuration
        super.init()
        makeSession()
    }

    deinit {
        session?.finishTasksAndInvalidate()
    }

    private func makeSession() {
        delegateProxy = AFSessionDelegateProxy()
        delegateProxy.manager = self
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: sessionConfiguration,
                             delegate: delegateProxy, delegateQueue: queue)
    }

    private func deliver(_ block: @escaping () -> Void) {
        (completionQueue ?? .main).async(execute: block)
    }

    private func state(for task: URLSessionTask) -> TaskState? {
        statesLock.lock()
        defer { statesLock.unlock() }
        return taskStates[task.taskIdentifier]
    }

    private func register(_ state: TaskState, for task: URLSessionTask) {
        statesLock.lock()
        taskStates[task.taskIdentifier] = state
        retainedWhileActive = self
        statesLock.unlock()
    }

    private func unregister(_ task: URLSessionTask) -> TaskState? {
        statesLock.lock()
        let state = taskStates.removeValue(forKey: task.taskIdentifier)
        if taskStates.isEmpty {
            retainedWhileActive = nil
        }
        statesLock.unlock()
        return state
    }

    // MARK: Tasks

    @discardableResult
    func dataTask(with request: URLRequest,
                  uploadProgress: ((Progress) -> Void)?,
                  downloadProgress: ((Progress) -> Void)?,
                  completionHandler: ((URLResponse?, Any?, Error?) -> Void)?)
        -> URLSessionDataTask {
        let task = session.dataTask(with: request)
        let state = TaskState()
        state.uploadProgressBlock = uploadProgress
        state.downloadProgressBlock = downloadProgress
        state.dataCompletion = completionHandler
        register(state, for: task)
        return task
    }

    @discardableResult
    func downloadTask(with request: URLRequest,
                      progress: ((Progress) -> Void)?,
                      destination: @escaping (URL, URLResponse) -> URL,
                      completionHandler: ((URLResponse?, URL?, Error?) -> Void)?)
        -> URLSessionDownloadTask {
        let task = session.downloadTask(with: request)
        let state = TaskState()
        state.isDownload = true
        state.downloadProgressBlock = progress
        state.downloadDestination = destination
        state.downloadCompletion = completionHandler
        register(state, for: task)
        return task
    }

    /// The Progress object tracking a download task; the same object the
    /// progress block receives, created on first ask like AFNetworking.
    @objc(downloadProgressForTask:)
    func downloadProgress(for task: URLSessionDownloadTask) -> Progress {
        if let state = state(for: task) {
            return state.downloadProgress
        }
        let state = TaskState()
        state.isDownload = true
        register(state, for: task)
        return state.downloadProgress
    }

    @objc(invalidateSessionCancelingTasks:resetSession:)
    func invalidateSessionCancelingTasks(_ cancelPendingTasks: Bool,
                                         resetSession: Bool) {
        if cancelPendingTasks {
            session.invalidateAndCancel()
        } else {
            session.finishTasksAndInvalidate()
        }
        if resetSession {
            makeSession()
        }
    }

    /// Spelling used by ForgeInstallViewController. (AFNetworking's
    /// selector imports to Swift as invalidateSessionCancelingTasks(_:
    /// resetSession:); both spellings are provided so every existing
    /// call site compiles unchanged.)
    func invalidateSession(cancelingTasks cancelPendingTasks: Bool,
                           resetSession: Bool) {
        invalidateSessionCancelingTasks(cancelPendingTasks,
                                        resetSession: resetSession)
    }

    // MARK: Delegate callbacks (forwarded by AFSessionDelegateProxy)

    fileprivate func handleData(_ data: Data, for task: URLSessionDataTask) {
        guard let state = state(for: task) else { return }
        state.data.append(data)
        let expected = task.response?.expectedContentLength ?? -1
        if expected > 0 {
            state.downloadProgress.totalUnitCount = expected
        }
        state.downloadProgress.completedUnitCount = Int64(state.data.count)
        if let block = state.downloadProgressBlock {
            let progress = state.downloadProgress
            deliver { block(progress) }
        }
    }

    fileprivate func handleUploadProgress(totalBytesSent: Int64,
                                          totalBytesExpectedToSend: Int64,
                                          for task: URLSessionTask) {
        guard let state = state(for: task),
              let block = state.uploadProgressBlock else { return }
        if totalBytesExpectedToSend > 0 {
            state.uploadProgress.totalUnitCount = totalBytesExpectedToSend
        }
        state.uploadProgress.completedUnitCount = totalBytesSent
        let progress = state.uploadProgress
        deliver { block(progress) }
    }

    fileprivate func handleDownloadProgress(totalBytesWritten: Int64,
                                            totalBytesExpectedToWrite: Int64,
                                            for task: URLSessionDownloadTask) {
        guard let state = state(for: task) else { return }
        if totalBytesExpectedToWrite > 0 {
            state.downloadProgress.totalUnitCount = totalBytesExpectedToWrite
        }
        state.downloadProgress.completedUnitCount = totalBytesWritten
        if let block = state.downloadProgressBlock {
            let progress = state.downloadProgress
            deliver { block(progress) }
        }
    }

    fileprivate func handleDownloadFinished(at location: URL,
                                            for task: URLSessionDownloadTask) {
        guard let state = state(for: task),
              let destination = state.downloadDestination,
              let response = task.response else { return }
        // The destination block runs on the delegate queue, as in
        // AFNetworking, and the file must be moved synchronously before
        // this callback returns or URLSession deletes the temporary file.
        let destinationURL = destination(location, response)
        do {
            try? FileManager.default.removeItem(at: destinationURL)
            try FileManager.default.moveItem(at: location, to: destinationURL)
            state.downloadedFileURL = destinationURL
        } catch {
            state.fileMoveError = error
        }
    }

    fileprivate func handleCompletion(of task: URLSessionTask, error: Error?) {
        guard let state = unregister(task) else { return }
        let response = task.response
        if state.isDownload {
            // No status-code validation for downloads, as in AFNetworking.
            let completion = state.downloadCompletion
            let fileURL = state.downloadedFileURL
            let finalError = error ?? state.fileMoveError
            if let completion {
                deliver { completion(response, fileURL, finalError) }
            }
            return
        }
        let completion = state.dataCompletion
        guard let completion else { return }
        if let error {
            // Transport error: pass the original NSURLError through
            // untouched (call sites check domain/code, e.g. timeout and
            // NSURLErrorDataNotAllowed).
            deliver { completion(response, nil, error) }
            return
        }
        do {
            let object = try responseSerializer.responseObject(
                for: response, data: state.data)
            deliver { completion(response, object, nil) }
        } catch {
            deliver { completion(response, nil, error) }
        }
    }
}

// MARK: - HTTP session manager

@objc(AFHTTPSessionManager)
class AFHTTPSessionManager: AFURLSessionManager {

    @objc var requestSerializer: AFHTTPRequestSerializer =
        AFHTTPRequestSerializer()

    override init() {
        super.init()
        responseSerializer = AFJSONResponseSerializer()
    }

    override init(sessionConfiguration configuration: URLSessionConfiguration) {
        super.init(sessionConfiguration: configuration)
        responseSerializer = AFJSONResponseSerializer()
    }

    @discardableResult
    func get(_ urlString: String, parameters: Any?,
             headers: [String: String]?,
             progress: ((Progress) -> Void)?,
             success: ((URLSessionDataTask?, Any?) -> Void)?,
             failure: ((URLSessionDataTask?, Error) -> Void)?)
        -> URLSessionDataTask {
        dataTask(withHTTPMethod: "GET", urlString: urlString,
                 parameters: parameters, headers: headers,
                 progress: progress, success: success, failure: failure)
    }

    @discardableResult
    func post(_ urlString: String, parameters: Any?,
              headers: [String: String]?,
              progress: ((Progress) -> Void)?,
              success: ((URLSessionDataTask?, Any?) -> Void)?,
              failure: ((URLSessionDataTask?, Error) -> Void)?)
        -> URLSessionDataTask {
        dataTask(withHTTPMethod: "POST", urlString: urlString,
                 parameters: parameters, headers: headers,
                 progress: progress, success: success, failure: failure)
    }

    private func dataTask(withHTTPMethod method: String, urlString: String,
                          parameters: Any?, headers: [String: String]?,
                          progress: ((Progress) -> Void)?,
                          success: ((URLSessionDataTask?, Any?) -> Void)?,
                          failure: ((URLSessionDataTask?, Error) -> Void)?)
        -> URLSessionDataTask {
        let request: URLRequest
        do {
            request = try requestSerializer.request(
                withMethod: method, urlString: urlString,
                parameters: parameters, headers: headers)
        } catch {
            // Unbuildable request (e.g. empty URL string): fail through
            // the failure block like a transport error, and hand back an
            // unresumed placeholder task.
            let task = URLSession.shared.dataTask(
                with: URLRequest(url: URL(string: "about:blank")!))
            if let failure {
                DispatchQueue.main.async { failure(task, error) }
            }
            return task
        }
        var task: URLSessionDataTask!
        task = dataTask(with: request, uploadProgress: nil,
                        downloadProgress: progress) { _, object, error in
            if let error {
                failure?(task, error)
            } else {
                success?(task, object)
            }
        }
        task.resume()
        return task
    }
}

// MARK: - Image downloading

@objc(AFImageDownloader)
class AFImageDownloader: NSObject {

    @objc var sessionManager: AFHTTPSessionManager

    /// Shared downloader used by the UIImageView/UIButton helpers below.
    static let shared = AFImageDownloader()

    private let imageCache = NSCache<NSString, UIImage>()
    private struct Callback {
        let id: UUID
        let success: (URLRequest, HTTPURLResponse?, UIImage) -> Void
        let failure: (URLRequest, HTTPURLResponse?, Error) -> Void
    }
    private var inFlight: [String: (task: URLSessionDataTask,
                                    callbacks: [Callback])] = [:]
    private let lock = NSLock()

    override init() {
        sessionManager = AFHTTPSessionManager(
            sessionConfiguration: .default)
        sessionManager.responseSerializer = AFImageResponseSerializer()
        super.init()
        // Same order of magnitude as AFAutoPurgingImageCache's default
        // 100 MB memory cap.
        imageCache.totalCostLimit = 100 * 1024 * 1024
    }

    func cachedImage(for request: URLRequest) -> UIImage? {
        guard request.cachePolicy != .reloadIgnoringLocalCacheData,
              let key = request.url?.absoluteString else { return nil }
        return imageCache.object(forKey: key as NSString)
    }

    /// Starts (or joins) a download. Returns a receipt identifier that
    /// cancelDownload(receiptID:for:) can withdraw; the underlying task
    /// is cancelled only when its last waiter withdraws, like
    /// AFNetworking's receipts.
    @discardableResult
    func downloadImage(for request: URLRequest,
                       success: @escaping (URLRequest, HTTPURLResponse?,
                                           UIImage) -> Void,
                       failure: @escaping (URLRequest, HTTPURLResponse?,
                                           Error) -> Void) -> UUID {
        let receiptID = UUID()
        if let cached = cachedImage(for: request) {
            DispatchQueue.main.async { success(request, nil, cached) }
            return receiptID
        }
        guard let key = request.url?.absoluteString else {
            DispatchQueue.main.async {
                failure(request, nil,
                        NSError(domain: NSURLErrorDomain,
                                code: NSURLErrorBadURL, userInfo: nil))
            }
            return receiptID
        }
        lock.lock()
        if var existing = inFlight[key] {
            existing.callbacks.append(Callback(id: receiptID, success: success,
                                               failure: failure))
            inFlight[key] = existing
            lock.unlock()
            return receiptID
        }
        lock.unlock()

        var task: URLSessionDataTask!
        task = sessionManager.dataTask(
            with: request, uploadProgress: nil, downloadProgress: nil
        ) { [weak self] response, object, error in
            guard let self else { return }
            self.lock.lock()
            let callbacks = self.inFlight.removeValue(forKey: key)?.callbacks ?? []
            self.lock.unlock()
            let httpResponse = response as? HTTPURLResponse
            if let error {
                for callback in callbacks {
                    callback.failure(request, httpResponse, error)
                }
                return
            }
            let image = (object as? UIImage)
                ?? (object as? Data).flatMap { UIImage(data: $0) }
            guard let image else {
                let decodeError = afSerializationError(
                    code: NSURLErrorCannotDecodeContentData,
                    description: "Request failed: could not decode image response",
                    response: httpResponse, data: object as? Data)
                for callback in callbacks {
                    callback.failure(request, httpResponse, decodeError)
                }
                return
            }
            let cost = Int(image.size.width * image.scale
                           * image.size.height * image.scale * 4)
            self.imageCache.setObject(image, forKey: key as NSString,
                                      cost: cost)
            for callback in callbacks {
                callback.success(request, httpResponse, image)
            }
        }
        lock.lock()
        // Another caller may have registered the same URL while the task
        // was being created; join it instead of running both.
        if var existing = inFlight[key] {
            existing.callbacks.append(Callback(id: receiptID, success: success,
                                               failure: failure))
            inFlight[key] = existing
            lock.unlock()
            task.cancel()
            return receiptID
        }
        inFlight[key] = (task: task,
                         callbacks: [Callback(id: receiptID, success: success,
                                              failure: failure)])
        lock.unlock()
        task.resume()
        return receiptID
    }

    func cancelDownload(receiptID: UUID, for request: URLRequest) {
        guard let key = request.url?.absoluteString else { return }
        lock.lock()
        guard var existing = inFlight[key] else {
            lock.unlock()
            return
        }
        existing.callbacks.removeAll { $0.id == receiptID }
        if existing.callbacks.isEmpty {
            inFlight.removeValue(forKey: key)
            let task = existing.task
            lock.unlock()
            task.cancel()
        } else {
            inFlight[key] = existing
            lock.unlock()
        }
    }
}

// MARK: - UIImageView / UIButton helpers (formerly AFNetworking categories)

private class AFImageReceiptBox: NSObject {
    let downloader: AFImageDownloader
    let request: URLRequest
    let receiptID: UUID
    init(downloader: AFImageDownloader, request: URLRequest, receiptID: UUID) {
        self.downloader = downloader
        self.request = request
        self.receiptID = receiptID
    }
    func cancel() {
        downloader.cancelDownload(receiptID: receiptID, for: request)
    }
}

private class AFButtonReceiptsBox: NSObject {
    var receipts: [UInt: AFImageReceiptBox] = [:]
}

private var afImageViewReceiptKey: UInt8 = 0
private var afButtonReceiptsKey: UInt8 = 0

extension UIImageView {

    @objc class func sharedImageDownloader() -> AFImageDownloader {
        AFImageDownloader.shared
    }

    private var afReceipt: AFImageReceiptBox? {
        get {
            objc_getAssociatedObject(self, &afImageViewReceiptKey)
                as? AFImageReceiptBox
        }
        set {
            objc_setAssociatedObject(self, &afImageViewReceiptKey, newValue,
                                     .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    @objc(setImageWithURL:placeholderImage:)
    func setImageWith(_ url: URL?, placeholderImage: UIImage?) {
        guard let url else {
            cancelImageDownloadTask()
            image = placeholderImage
            return
        }
        setImageWith(URLRequest(url: url), placeholderImage: placeholderImage,
                     success: nil, failure: nil)
    }

    /// With a success block the image is NOT set automatically — the
    /// block receives it and sets it (possibly resized), exactly as the
    /// AFNetworking category behaved. Without one, the downloaded image
    /// is set on the view. The placeholder is shown while downloading
    /// and left in place on failure.
    func setImageWith(_ urlRequest: URLRequest, placeholderImage: UIImage?,
                      success: ((URLRequest, HTTPURLResponse?, UIImage) -> Void)?,
                      failure: ((URLRequest, HTTPURLResponse?, Error) -> Void)?) {
        cancelImageDownloadTask()
        let downloader = type(of: self).sharedImageDownloader()
        if let cached = downloader.cachedImage(for: urlRequest) {
            if let success {
                success(urlRequest, nil, cached)
            } else {
                image = cached
            }
            return
        }
        image = placeholderImage
        var box: AFImageReceiptBox!
        let receiptID = downloader.downloadImage(
            for: urlRequest,
            success: { [weak self] request, response, downloadedImage in
                guard let self, self.afReceipt === box else { return }
                self.afReceipt = nil
                if let success {
                    success(request, response, downloadedImage)
                } else {
                    self.image = downloadedImage
                }
            },
            failure: { [weak self] request, response, error in
                guard let self, self.afReceipt === box else { return }
                self.afReceipt = nil
                failure?(request, response, error)
            })
        box = AFImageReceiptBox(downloader: downloader, request: urlRequest,
                                receiptID: receiptID)
        afReceipt = box
    }

    @objc(cancelImageDownloadTask)
    func cancelImageDownloadTask() {
        afReceipt?.cancel()
        afReceipt = nil
    }
}

extension UIButton {

    @objc class func sharedImageDownloader() -> AFImageDownloader {
        AFImageDownloader.shared
    }

    private var afReceiptsBox: AFButtonReceiptsBox {
        if let box = objc_getAssociatedObject(self, &afButtonReceiptsKey)
            as? AFButtonReceiptsBox {
            return box
        }
        let box = AFButtonReceiptsBox()
        objc_setAssociatedObject(self, &afButtonReceiptsKey, box,
                                 .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return box
    }

    @objc(setImageForState:withURL:placeholderImage:)
    func setImageFor(_ state: UIControl.State, with url: URL?,
                     placeholderImage: UIImage?) {
        let stateKey = state.rawValue
        afReceiptsBox.receipts[stateKey]?.cancel()
        afReceiptsBox.receipts[stateKey] = nil

        guard let url else {
            setImage(placeholderImage, for: state)
            return
        }
        let request = URLRequest(url: url)
        let downloader = type(of: self).sharedImageDownloader()
        if let cached = downloader.cachedImage(for: request) {
            setImage(cached, for: state)
            return
        }
        setImage(placeholderImage, for: state)
        var box: AFImageReceiptBox!
        let receiptID = downloader.downloadImage(
            for: request,
            success: { [weak self] _, _, downloadedImage in
                guard let self,
                      self.afReceiptsBox.receipts[stateKey] === box
                else { return }
                self.afReceiptsBox.receipts[stateKey] = nil
                self.setImage(downloadedImage, for: state)
            },
            failure: { [weak self] _, _, _ in
                guard let self,
                      self.afReceiptsBox.receipts[stateKey] === box
                else { return }
                self.afReceiptsBox.receipts[stateKey] = nil
            })
        box = AFImageReceiptBox(downloader: downloader, request: request,
                                receiptID: receiptID)
        afReceiptsBox.receipts[stateKey] = box
    }

    @objc(cancelImageDownloadTaskForState:)
    func cancelImageDownloadTask(for state: UIControl.State) {
        afReceiptsBox.receipts[state.rawValue]?.cancel()
        afReceiptsBox.receipts[state.rawValue] = nil
    }
}
