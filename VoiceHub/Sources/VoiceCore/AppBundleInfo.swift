import Foundation

/// The Info.plist values Voice Hub reports (version and build in `/health`,
/// `status` and `app.info`). On macOS this is the app bundle's own
/// Info.plist. The headless Linux server has no bundle and sets it once at
/// launch, before serving, from the source tree's `Info-Voice.plist`.
enum AppBundleInfo {
    static var infoDictionary: [String: Any]? = Bundle.main.infoDictionary
}
