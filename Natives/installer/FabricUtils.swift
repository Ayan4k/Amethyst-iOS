import Foundation

// Swift port of FabricUtils.m. Same class name, selector and endpoint
// strings; FabricInstallViewController reads them through the bridging
// header replacement (this file) exactly as before.
@objc(FabricUtils)
class FabricUtils: NSObject {

    @objc class func endpoints() -> NSDictionary {
        return [
            "Fabric": [
                "game": "https://meta.fabricmc.net/v2/versions/game",
                "loader": "https://meta.fabricmc.net/v2/versions/loader",
                "icon": "https://avatars.githubusercontent.com/u/21025855?s=64",
                "json": "https://meta.fabricmc.net/v2/versions/loader/%@/%@/profile/json",
            ],
            "Quilt": [
                "game": "https://meta.quiltmc.org/v3/versions/game",
                "loader": "https://meta.quiltmc.org/v3/versions/loader",
                "icon": "https://raw.githubusercontent.com/QuiltMC/art/master/brand/64png/quilt_logo_transparent.png",
                "json": "https://meta.quiltmc.org/v3/versions/loader/%@/%@/profile/json",
            ],
        ] as NSDictionary
    }
}
