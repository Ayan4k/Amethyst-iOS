import Foundation

/// Stage A: the module exists so the build, the embedding and the load from the app can be proven
/// before any account code is added. The C entry points below are what the Objective-C side looks up.
public enum AmethystAccount {
    public static let version = "0.1"
    public static let status = "ready"
}

@_cdecl("AmethystAccountVersion")
public func AmethystAccountVersion() -> UnsafePointer<CChar> {
    let copy = strdup(AmethystAccount.version)!
    return UnsafePointer(copy)
}

@_cdecl("AmethystAccountStatus")
public func AmethystAccountStatus() -> UnsafePointer<CChar> {
    let copy = strdup(AmethystAccount.status)!
    return UnsafePointer(copy)
}
