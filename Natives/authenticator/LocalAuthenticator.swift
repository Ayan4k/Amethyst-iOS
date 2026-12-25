import Foundation

// Swift port of LocalAuthenticator.m. Declared in BaseAuthenticator.h in
// the original; the class name and selectors are unchanged.
@objc(LocalAuthenticator)
class LocalAuthenticator: BaseAuthenticator {

    override func login(withCallback callback: @escaping (Any?, Bool) -> Void) {
        // Original: oldusername = username = input, in one chained
        // assignment. If input is missing the keys are removed, exactly
        // like assigning nil through NSMutableDictionary subscripting.
        authData["oldusername"] = authData["input"]
        authData["username"] = authData["input"]
        authData["profileId"] = "00000000-0000-0000-0000-000000000000"
        callback(nil, super.saveChanges())
    }

    override func refreshToken(withCallback callback: @escaping (Any?, Bool) -> Void) {
        // Nothing to do
        callback(nil, true)
    }
}
