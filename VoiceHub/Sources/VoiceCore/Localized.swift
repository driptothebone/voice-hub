import Foundation

/// Localize an imperative (non-SwiftUI) string — notices, errors, statuses —
/// against the app's `Localizable.strings`. SwiftUI `Text("literal")` localizes
/// itself; this is for strings we assign to `@Published` properties and then
/// render verbatim. `args` fill positional format specifiers (%@, %lld).
///
/// Resolves against `Bundle.main` (the app bundle, since VoiceCore is linked
/// into the executable). In a plain `swift build` with no bundled `.lproj` the
/// key returns unchanged — i.e. English — which is the correct dev fallback.
func L(_ key: String, _ args: CVarArg...) -> String {
    let format = NSLocalizedString(key, comment: "")
    return args.isEmpty ? format : String(format: format, arguments: args)
}
