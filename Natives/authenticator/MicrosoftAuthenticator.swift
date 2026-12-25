import Foundation
import Security

// Swift port of MicrosoftAuthenticator.m. Same class name, selectors,
// URLs, keys and flow: MSA token -> XBL -> XSTS (Xbox profile, then
// Minecraft) -> Minecraft token -> profile. Tokens live in the Keychain
// under the same service/account and the same NSKeyedArchiver payload
// ({"accessToken", "refreshToken"}), so existing installs keep working.
// AFNetworking and the C helpers (localize/showDialog) stay as-is via
// the bridging header. Never log a token: failures go through
// redactedAuthErrorDescription / safeAuthErrorInfo exactly as before.

private func msDebugLog(_ format: String, _ args: CVarArg...) {
    // NSDebugLog macro from utils.h: logs only when debugLogEnabled is set.
    if debugLogEnabled {
        withVaList(args) { NSLogv(format, $0) }
    }
}

@objc(MicrosoftAuthenticator)
class MicrosoftAuthenticator: BaseAuthenticator {

    // MARK: - Token acquisition

    @objc(acquireAccessToken:refresh:callback:)
    func acquireAccessToken(_ authcode: String?, refresh: Bool,
                            callback: @escaping (Any?, Bool) -> Void) {
        callback(localize("login.msa.progress.acquireAccessToken", nil), true)

        let data: [AnyHashable: Any] = [
            "client_id": "00000000402b5328",
            (refresh ? "refresh_token" : "code"): authcode as Any,
            "grant_type": refresh ? "refresh_token" : "authorization_code",
            "redirect_url": "https://login.live.com/oauth20_desktop.srf",
            "scope": "service::user.auth.xboxlive.com::MBI_SSL",
        ]

        let manager = AFHTTPSessionManager()
        manager.get("https://login.live.com/oauth20_token.srf",
                    parameters: data, headers: nil, progress: nil,
                    success: { [self] _, response in
            let response = response as? NSDictionary
            authData["msaRefreshToken"] = response?["refresh_token"]
            acquireXBLToken(response?["access_token"] as? String, callback: callback)
        }, failure: { [self] _, error in
            let error = error as NSError
            if error.code == NSURLErrorDataNotAllowed {
                // The account token is expired and offline
                authData["accessToken"] = "offline"
                callback(nil, true)
            } else {
                NSLog("[MSA] acquireAccessToken failed: %@",
                      BaseAuthenticator.redactedAuthErrorDescription(error))
                callback(BaseAuthenticator.safeAuthErrorInfo(forStatus: error), false)
            }
        })
    }

    @objc(acquireXBLToken:callback:)
    func acquireXBLToken(_ accessToken: String?,
                         callback: @escaping (Any?, Bool) -> Void) {
        callback(localize("login.msa.progress.acquireXBLToken", nil), true)

        let data: [AnyHashable: Any] = [
            "Properties": [
                "AuthMethod": "RPS",
                "SiteName": "user.auth.xboxlive.com",
                "RpsTicket": accessToken as Any,
            ],
            "RelyingParty": "http://auth.xboxlive.com",
            "TokenType": "JWT",
        ]

        let manager = AFHTTPSessionManager()
        manager.requestSerializer = AFJSONRequestSerializer()
        manager.post("https://user.auth.xboxlive.com/user/authenticate",
                     parameters: data, headers: nil, progress: nil,
                     success: { [self] _, response in
            let response = response as? NSDictionary
            let innerCallback: (Any?, Bool) -> Void = { [self] status, success in
                if !success {
                    callback(status, false)
                    return
                } else if status != nil {
                    return
                }
                // Obtain XSTS for authenticating to Minecraft
                acquireXSTS(for: "rp://api.minecraftservices.com/",
                            token: response?["Token"] as? String,
                            xstsCallback: { [self] xsts, uhs in
                    guard let xsts = xsts else {
                        callback(nil, false)
                        return
                    }
                    authData["xuid"] = uhs
                    acquireMinecraftToken(uhs, xstsToken: xsts, callback: callback)
                }, callback: callback)
            }

            // Obtain XSTS for getting the Xbox gamertag
            acquireXSTS(for: "http://xboxlive.com",
                        token: response?["Token"] as? String,
                        xstsCallback: { [self] xsts, uhs in
                guard let xsts = xsts else {
                    callback(nil, false)
                    return
                }
                acquireXboxProfile(uhs, xstsToken: xsts, callback: innerCallback)
            }, callback: callback)
        }, failure: { _, error in
            let error = error as NSError
            NSLog("[MSA] auth step failed: %@",
                  BaseAuthenticator.redactedAuthErrorDescription(error))
            callback(BaseAuthenticator.safeAuthErrorInfo(forStatus: error), false)
        })
    }

    @objc(acquireXSTSFor:token:xstsCallback:callback:)
    func acquireXSTS(for replyingParty: String?, token xblToken: String?,
                     xstsCallback: @escaping (String?, String?) -> Void,
                     callback: @escaping (Any?, Bool) -> Void) {
        callback(localize("login.msa.progress.acquireXSTS", nil), true)

        let data: [AnyHashable: Any] = [
            "Properties": [
                "SandboxId": "RETAIL",
                "UserTokens": [xblToken as Any],
            ],
            "RelyingParty": replyingParty as Any,
            "TokenType": "JWT",
        ]

        let manager = AFHTTPSessionManager()
        manager.requestSerializer = AFJSONRequestSerializer()
        manager.post("https://xsts.auth.xboxlive.com/xsts/authorize",
                     parameters: data, headers: nil, progress: nil,
                     success: { _, response in
            let response = response as? NSDictionary
            let displayClaims = response?["DisplayClaims"] as? NSDictionary
            let xui = displayClaims?["xui"] as? NSArray
            let first = xui?.firstObject as? NSDictionary
            xstsCallback(response?["Token"] as? String, first?["uhs"] as? String)
        }, failure: { _, error in
            let error = error as NSError
            guard let errorData = error.userInfo[AFNetworkingOperationFailingURLResponseDataErrorKey] as? Data else {
                NSLog("[MSA] auth step failed: %@",
                      BaseAuthenticator.redactedAuthErrorDescription(error))
                callback(BaseAuthenticator.safeAuthErrorInfo(forStatus: error), false)
                return
            }
            let errorDict = (try? JSONSerialization.jsonObject(with: errorData, options: []))
                as? NSDictionary
            let xerr = (errorDict?["XErr"] as? NSNumber)?.int64Value
                ?? (errorDict?["XErr"] as? NSString)?.longLongValue ?? 0
            let errorString: String
            switch Int(xerr - 2148916230) {
            case 3:
                errorString = "login.msa.error.xsts.noxboxacc"
            case 5:
                errorString = "login.msa.error.xsts.noxbox"
            case 6, 7:
                errorString = "login.msa.error.xsts.krverify"
            case 8:
                errorString = "login.msa.error.xsts.underage"
            default:
                NSLog("[MSA] Unknown XErr code: %@",
                      String(describing: errorDict?["XErr"]))
                callback(BaseAuthenticator.safeAuthErrorInfo(forStatus: error), false)
                return
            }
            callback(localize(errorString, nil), false)
        })
    }

    @objc(acquireXboxProfile:xstsToken:callback:)
    func acquireXboxProfile(_ xblUhs: String?, xstsToken xblXsts: String?,
                            callback: @escaping (Any?, Bool) -> Void) {
        callback(localize("login.msa.progress.acquireXboxProfile", nil), true)

        let headers: [String: String] = [
            "x-xbl-contract-version": "2",
            "Authorization": String(format: "XBL3.0 x=%@;%@", xblUhs ?? "(null)", xblXsts ?? "(null)"),
        ]

        let manager = AFHTTPSessionManager()
        manager.get("https://profile.xboxlive.com/users/me/profile/settings?settings=PublicGamerpic,Gamertag",
                    parameters: nil, headers: headers, progress: nil,
                    success: { [self] _, response in
            let response = response as? NSDictionary
            let profileUsers = response?["profileUsers"] as? NSArray
            let settings = (profileUsers?.firstObject as? NSDictionary)?["settings"] as? NSArray
            let pic = (settings?.firstObject as? NSDictionary)?["value"]
            let gamertag = (settings != nil && settings!.count > 1)
                ? (settings![1] as? NSDictionary)?["value"] : nil
            authData["profilePicURL"] = String(
                format: "%@&h=120&w=120",
                (pic as? String) ?? String(describing: pic))
            authData["xboxGamertag"] = gamertag
            callback(nil, true)
        }, failure: { _, error in
            let error = error as NSError
            NSLog("[MSA] auth step failed: %@",
                  BaseAuthenticator.redactedAuthErrorDescription(error))
            callback(BaseAuthenticator.safeAuthErrorInfo(forStatus: error), false)
        })
    }

    @objc(acquireMinecraftToken:xstsToken:callback:)
    func acquireMinecraftToken(_ xblUhs: String?, xstsToken xblXsts: String?,
                               callback: @escaping (Any?, Bool) -> Void) {
        callback(localize("login.msa.progress.acquireMCToken", nil), true)

        let data: [AnyHashable: Any] = [
            "identityToken": String(format: "XBL3.0 x=%@;%@",
                                    xblUhs ?? "(null)", xblXsts ?? "(null)"),
        ]

        let manager = AFHTTPSessionManager()
        manager.requestSerializer = AFJSONRequestSerializer()
        manager.post("https://api.minecraftservices.com/authentication/login_with_xbox",
                     parameters: data, headers: nil, progress: nil,
                     success: { [self] _, response in
            let response = response as? NSDictionary
            authData["accessToken"] = response?["access_token"]
            checkMCProfile(response?["access_token"] as? String, callback: callback)
        }, failure: { _, error in
            let error = error as NSError
            NSLog("[MSA] auth step failed: %@",
                  BaseAuthenticator.redactedAuthErrorDescription(error))
            callback(BaseAuthenticator.safeAuthErrorInfo(forStatus: error), false)
        })
    }

    @objc(checkMCProfile:callback:)
    func checkMCProfile(_ mcAccessToken: String?,
                        callback: @escaping (Any?, Bool) -> Void) {
        authData["expiresAt"] = NSNumber(
            value: Int64(Date().timeIntervalSince1970) + 86400)

        callback(localize("login.msa.progress.checkMCProfile", nil), true)

        let headers: [String: String] = [
            "Authorization": String(format: "Bearer %@", mcAccessToken ?? "(null)"),
        ]
        let manager = AFHTTPSessionManager()
        manager.requestSerializer = AFJSONRequestSerializer()
        manager.get("https://api.minecraftservices.com/minecraft/profile",
                    parameters: nil, headers: headers, progress: nil,
                    success: { [self] _, response in
            let response = response as? NSDictionary
            let uuid = response?["id"] as? String ?? ""
            let nsUUID = uuid as NSString
            func part(_ location: Int, _ length: Int) -> String {
                // Original substringWithRange: would throw on a short id;
                // keep the same ranges for a well-formed UUID.
                guard nsUUID.length >= location + length else { return "" }
                return nsUUID.substring(with: NSRange(location: location, length: length))
            }
            authData["profileId"] = String(
                format: "%@-%@-%@-%@-%@",
                part(0, 8), part(8, 4), part(12, 4), part(16, 4), part(20, 12))
            authData["profilePicURL"] = String(
                format: "https://mc-heads.net/head/%@/120.png", uuid)
            authData["oldusername"] = authData["username"]
            authData["username"] = response?["name"]
            callback(nil, saveChanges())
        }, failure: { [self] _, error in
            let error = error as NSError
            let errorData = error.userInfo[AFNetworkingOperationFailingURLResponseDataErrorKey] as? Data
            let errorDict = errorData.flatMap {
                (try? JSONSerialization.jsonObject(with: $0, options: [])) as? NSDictionary
            }
            if (errorDict?["error"] as? String) == "NOT_FOUND" {
                // If there is no profile, use the Xbox gamertag as
                // username with Demo mode
                authData["profileId"] = "00000000-0000-0000-0000-000000000000"
                authData["username"] = String(
                    format: "Demo.%@",
                    (authData["xboxGamertag"] as? String) ?? "(null)")

                if saveChanges() {
                    callback("DEMO", true)
                    callback(nil, true)
                } else {
                    callback(nil, false)
                }
                return
            }

            NSLog("[MSA] auth step failed: %@",
                  BaseAuthenticator.redactedAuthErrorDescription(error))
            callback(BaseAuthenticator.safeAuthErrorInfo(forStatus: error), false)
        })
    }

    override func login(withCallback callback: @escaping (Any?, Bool) -> Void) {
        acquireAccessToken(authData["input"] as? String, refresh: false, callback: callback)
    }

    override func refreshToken(withCallback callback: @escaping (Any?, Bool) -> Void) {
        // Move tokens to keychain if we haven't
        guard let tokenData = tokenData else {
            showDialog(localize("Error", nil),
                       "Failed to load account tokens from keychain")
            callback(nil, true)
            return
        }

        let expiresAt = (authData["expiresAt"] as? NSNumber)?.int64Value
            ?? (authData["expiresAt"] as? NSString)?.longLongValue ?? 0
        if Date().timeIntervalSince1970 > Double(expiresAt) {
            acquireAccessToken(tokenData["refreshToken"] as? String,
                               refresh: true, callback: callback)
        } else {
            callback(nil, true)
        }
    }

    override func saveChanges() -> Bool {
        let savedToKeychain = setAccessToken(authData["accessToken"] as? String,
                                             refreshToken: authData["msaRefreshToken"] as? String)
        if !savedToKeychain {
            showDialog(localize("Error", nil),
                       "Failed to save account tokens to keychain")
            return false
        }
        authData.removeObjects(forKeys: ["accessToken", "msaRefreshToken"])
        return super.saveChanges()
    }

    // MARK: - Keychain

    @objc(keychainQueryForKey:extraInfo:)
    class func keychainQuery(forKey profile: String?,
                             extraInfo extra: NSDictionary?) -> NSDictionary {
        let dict = NSMutableDictionary()
        dict[kSecClass as String] = kSecClassGenericPassword
        dict[kSecAttrService as String] = "AccountToken"
        dict[kSecAttrAccount as String] = profile
        if let extra = extra {
            dict.addEntries(from: extra as! [AnyHashable: Any])
        }
        return dict
    }

    override class func tokenData(ofProfile profile: String?) -> NSDictionary? {
        // A nil profile crashed the original dictionary literal; never
        // query the Keychain without an account, which could match a
        // different account's tokens.
        guard profile != nil else { return nil }
        let dict = MicrosoftAuthenticator.keychainQuery(forKey: profile, extraInfo: [
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ] as NSDictionary)
        var resultData: CFTypeRef?
        let status = SecItemCopyMatching(dict as CFDictionary, &resultData)
        if status == errSecSuccess {
            guard let data = resultData as? Data else { return nil }
            do {
                return try NSKeyedUnarchiver.unarchivedObject(
                    ofClasses: [NSDictionary.self, NSString.self], from: data)
                    as? NSDictionary
            } catch {
                msDebugLog("[MicrosoftAuthenticator] Failed to unarchive token data: %@",
                           BaseAuthenticator.redactedAuthErrorDescription(error as NSError))
                return nil
            }
        } else {
            return nil
        }
    }

    @objc(clearTokenDataOfProfile:)
    class func clearTokenData(ofProfile profile: String?) {
        guard profile != nil else { return }
        let dict = MicrosoftAuthenticator.keychainQuery(forKey: profile, extraInfo: nil)
        SecItemDelete(dict as CFDictionary)
    }

    @objc(setAccessToken:refreshToken:)
    func setAccessToken(_ accessToken: String?, refreshToken: String?) -> Bool {
        guard let accessToken = accessToken, let refreshToken = refreshToken,
              authData["xuid"] is String else {
            msDebugLog("[MicrosoftAuthenticator] BUG: nil accessToken:%d, refreshToken:%d",
                       accessToken == nil ? 1 : 0, refreshToken == nil ? 1 : 0)
            return false
        }
        let data = try? NSKeyedArchiver.archivedData(
            withRootObject: [
                "accessToken": accessToken,
                "refreshToken": refreshToken,
            ] as NSDictionary,
            requiringSecureCoding: true)
        let dict = MicrosoftAuthenticator.keychainQuery(
            forKey: authData["xuid"] as? String,
            extraInfo: [
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                kSecValueData as String: data as Any,
            ] as NSDictionary)
        SecItemDelete(dict as CFDictionary)
        let status = SecItemAdd(dict as CFDictionary, nil)
        return status == errSecSuccess
    }

    @objc var tokenData: NSDictionary? {
        return MicrosoftAuthenticator.tokenData(ofProfile: authData["xuid"] as? String)
    }
}
