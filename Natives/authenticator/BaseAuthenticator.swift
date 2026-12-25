import Foundation

// Swift port of BaseAuthenticator.m. Same class name, selectors, keys,
// strings and side effects (initWithData: also becomes the current
// account, loadSavedName: picks Local vs Microsoft by expiresAt).
// localize/showDialog/parseJSONFromFile/saveJSONToFile/getPrefObject
// stay Objective-C/C helpers reached through the bridging header.
//
// The original Callback typedef is (id status, BOOL success); in Swift
// that is (Any?, Bool) -> Void, which is what the converted UI passes.
@objc(BaseAuthenticator)
class BaseAuthenticator: NSObject {

    private static var currentStorage: BaseAuthenticator?

    // @property(class) BaseAuthenticator *current;
    // Implicitly unwrapped to match the unannotated original header:
    // existing callers use both `current.authData` and `current == nil`.
    @objc class var current: BaseAuthenticator! {
        get {
            if currentStorage == nil {
                _ = loadSavedName(getPrefObject("internal.selected_account") as? String)
            }
            return currentStorage
        }
        set {
            currentStorage = newValue
        }
    }

    @objc var authData: NSMutableDictionary!

    @objc(tokenDataOfProfile:)
    class func tokenData(ofProfile profile: String?) -> NSDictionary? {
        return nil // only microsoft accounts have token data, MicrosoftAuthenticator overrides this
    }

    private class func isOfflineAuthError(_ error: NSError?) -> Bool {
        guard let error = error, error.domain == NSURLErrorDomain else {
            return false
        }
        switch error.code {
        case NSURLErrorNotConnectedToInternet, // -1009
             NSURLErrorCannotFindHost,         // -1003, DNS
             NSURLErrorDNSLookupFailed,        // -1006, DNS
             NSURLErrorCannotConnectToHost,    // -1004, no route
             NSURLErrorNetworkConnectionLost,  // -1005
             NSURLErrorDataNotAllowed,         // -1020
             NSURLErrorInternationalRoamingOff,
             NSURLErrorCallIsActive:
            return true
        default:
            return false
        }
    }

    // Safe, user-facing auth error (title/message) for an NSError or a
    // status object passed to an auth callback. Never includes the raw
    // error, which can embed a failing URL containing a token.
    @objc(safeAuthErrorInfoForStatus:)
    class func safeAuthErrorInfo(forStatus status: Any?) -> [AnyHashable: Any]! {
        if let dict = status as? NSDictionary,
           dict["title"] != nil, dict["message"] != nil {
            return dict as? [AnyHashable: Any]
        }
        if let string = status as? String, !string.isEmpty {
            // Already a safe, human-readable message (e.g. known XSTS errors).
            return ["title": localize("login.msa.error.refresh.title", nil) as Any,
                    "message": string]
        }
        let error = status as? NSError
        if isOfflineAuthError(error) {
            return [
                "title": localize("login.msa.error.offline.title", nil) as Any,
                "message": localize("login.msa.error.offline.message", nil) as Any,
            ]
        }
        return [
            "title": localize("login.msa.error.refresh.title", nil) as Any,
            "message": localize("login.msa.error.refresh.message", nil) as Any,
        ]
    }

    // Redacted one-line description for internal logging: domain, code
    // and the failing URL with token/code/password query values removed.
    @objc(redactedAuthErrorDescription:)
    class func redactedAuthErrorDescription(_ error: NSError?) -> String {
        guard let error = error else {
            return "(no error)"
        }
        if var url = error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String,
           !url.isEmpty {
            if let regex = try? NSRegularExpression(
                pattern: "(?i)(refresh_token|access_token|id_token|code|password|client_secret|assertion|token)=[^&\\s]+",
                options: []) {
                url = regex.stringByReplacingMatches(
                    in: url, options: [],
                    range: NSRange(location: 0, length: (url as NSString).length),
                    withTemplate: "$1=<redacted>")
            }
            return String(format: "%@ %ld %@", error.domain, error.code, url)
        }
        return String(format: "%@ %ld", error.domain, error.code)
    }

    @objc(loadSavedName:)
    class func loadSavedName(_ name: String?) -> Any? {
        let ameHome = getenv("AME_HOME").map { String(cString: $0) } ?? "(null)"
        // Original formats a nil name as "(null)" through %@.
        let authData = parseJSONFromFile(
            String(format: "%@/accounts/%@.json", ameHome, name ?? "(null)"))
        if let errorObject = authData?["NSErrorObject"] {
            let error = errorObject as? NSError
            if error?.code != NSFileReadNoSuchFileError {
                showDialog(localize("Error", nil), error?.localizedDescription)
            }
            return nil
        }
        // [authData[@"expiresAt"] longValue]: NSNumber and NSString both
        // answer longValue, a missing key (nil) answers 0.
        let expiresAt: Int64
        switch authData?["expiresAt"] {
        case let number as NSNumber:
            expiresAt = number.int64Value
        case let string as NSString:
            expiresAt = string.longLongValue
        default:
            expiresAt = 0
        }
        if expiresAt == 0 {
            return LocalAuthenticator(data: authData ?? NSMutableDictionary())
        } else {
            return MicrosoftAuthenticator(data: authData ?? NSMutableDictionary())
        }
    }

    // -initWithData: was not in the header, but loadSavedName: and the
    // subclasses rely on it, including its current-account side effect.
    @objc(initWithData:)
    init(data: NSMutableDictionary) {
        super.init()
        BaseAuthenticator.currentStorage = self
        self.authData = data
    }

    @objc(initWithInput:)
    init(input string: String?) {
        super.init()
        let data = NSMutableDictionary()
        data["input"] = string
        BaseAuthenticator.currentStorage = self
        self.authData = data
    }

    // Plain -init existed through NSObject; authData stays nil until set.
    override init() {
        super.init()
    }

    @objc(loginWithCallback:)
    func login(withCallback callback: @escaping (Any?, Bool) -> Void) {
    }

    @objc(refreshTokenWithCallback:)
    func refreshToken(withCallback callback: @escaping (Any?, Bool) -> Void) {
    }

    @objc func saveChanges() -> Bool {
        authData.removeObject(forKey: "input")

        let ameHome = getenv("AME_HOME").map { String(cString: $0) } ?? "(null)"
        let username = authData["username"] as? String ?? "(null)"
        let newPath = String(format: "%@/accounts/%@.json", ameHome, username)
        if let oldUsername = authData["oldusername"] as? String,
           (authData["username"] as? String) != oldUsername {
            let oldPath = String(format: "%@/accounts/%@.json", ameHome, oldUsername)
            try? FileManager.default.moveItem(atPath: oldPath, toPath: newPath)
            // handle error?
        }

        authData.removeObject(forKey: "oldusername")

        let error = saveJSONToFile(authData as? [AnyHashable: Any] ?? [:], newPath)
        if let error = error {
            showDialog("Error while saving file", error.localizedDescription)
        }
        return error == nil
    }
}
