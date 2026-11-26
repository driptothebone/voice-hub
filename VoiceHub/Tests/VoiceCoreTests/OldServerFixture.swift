import Foundation

/// An **older** Voice Hub server (issue #80, design §2 "Older servers"): the
/// #85 server on main at 67201568, before server identity. Kept as test data
/// for the client PRs (2: data model, 3: path rules and router), which must
/// treat such a server as an older server in legacy mode: no `id` in
/// `/health`, so `/server/info` is never asked; and when it is asked anyway
/// (an `id` from elsewhere), its `404` means "older", never bound.
///
/// Recorded from a throwaway copy of that server on loopback (its own data
/// folder, `VOICEHUB_SERVER_NAME=speech-box`, no models), byte for byte.
enum OldServerFixture {
    /// `GET /health` → 200. No `id`, no `platform`.
    static let healthStatus = 200
    static let healthBody = #"{"version":"1.6.58","enabled":{"whisper":true,"kokoro":true,"piper":false},"build":"1.6.58","name":"speech-box","kokoro":false,"piper":false,"status":"ok","app":"Voice Hub","whisper":false}"#

    /// `GET /server/info` with an accepted key (or from loopback where no key
    /// is required) → 404: the route does not exist there. Without a key from
    /// another device the same server answers `401 missing_key` first, as for
    /// every route that needs a key.
    static let serverInfoStatus = 404
    static let serverInfoBody = #"{"error":"not found"}"#

    /// The top-level `/health` keys every server reports (old and new).
    static var healthKeys: Set<String> {
        let object = (try? JSONSerialization.jsonObject(with: Data(healthBody.utf8))) as? [String: Any] ?? [:]
        return Set(object.keys)
    }
}
