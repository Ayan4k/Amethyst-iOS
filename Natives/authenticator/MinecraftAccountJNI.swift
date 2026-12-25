import Foundation

// Swift port of MinecraftAccountJNI.m. The JNI entry point keeps its
// exact exported symbol name; jni.h types come through the bridging
// header (utils.h includes jni.h), same pattern SurfaceViewController
// already uses for its AmethystTouch JNI functions.
//
// Behaviour is unchanged, including the one-shot guard: this function
// should only be called once, a second call aborts.

private var minecraftAccountJNIcalled = false

@_cdecl("Java_net_kdt_pojavlaunch_value_MinecraftAccount_getAccessTokenFromKeychain")
func Java_net_kdt_pojavlaunch_value_MinecraftAccount_getAccessTokenFromKeychain(
    _ env: UnsafeMutablePointer<UnsafePointer<JNINativeInterface>?>?,
    _ clazz: UnsafeMutableRawPointer?,
    _ xuid: UnsafeMutableRawPointer?
) -> UnsafeMutableRawPointer? {
    // This function should only be called once
    if minecraftAccountJNIcalled {
        abort()
    }
    minecraftAccountJNIcalled = true

    guard let env = env, let table = env.pointee else { return nil }
    var xuidString: String? = nil
    if let xuid = xuid,
       let xuidC = table.pointee.GetStringUTFChars?(env, xuid, nil) {
        xuidString = String(cString: xuidC)
        table.pointee.ReleaseStringUTFChars?(env, xuid, xuidC)
    }
    // Original: [NSClassFromString(@"MicrosoftAuthenticator")
    // tokenDataOfProfile:@(xuidC)][@"accessToken"] -- a missing token
    // made accessToken nil and NewStringUTF received NULL. The class
    // lives in the main executable's Swift module, which this separate
    // AmethystAccountJNI module cannot import, so look it up by name
    // exactly like the original did.
    let tokenData = (NSClassFromString("MicrosoftAuthenticator") as? NSObject.Type)?
        .perform(Selector(("tokenDataOfProfile:")), with: xuidString)?
        .takeUnretainedValue() as? NSDictionary
    let accessToken = tokenData?["accessToken"] as? String
    guard let accessToken = accessToken else {
        return table.pointee.NewStringUTF?(env, nil)
    }
    return accessToken.withCString { cString in
        table.pointee.NewStringUTF?(env, cString)
    }
}
