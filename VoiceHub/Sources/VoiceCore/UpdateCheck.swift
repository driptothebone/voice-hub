import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Manual "Check for Updates": asks GitHub Releases for the latest PUBLISHED
/// release and compares it with the running version. It runs only when the
/// user clicks the button (PRIVACY.md: no background network calls) and never
/// downloads or installs anything — an available update is a link to its
/// release page.
///
/// Only the public build (`publicBundleID`) is offered downloads. Any other
/// bundle id is a source/local build that is updated from source; the public
/// DMG would be a different app for it (new identity, fresh settings, missing
/// engines), so it must never be prompted to install one.
enum UpdateCheck {
    static let publicBundleID = "com.driptothebone.voicehub"
    static let latestReleaseAPI = URL(string: "https://api.github.com/repos/driptothebone/voice-hub/releases/latest")!
    static let releasesPage = URL(string: "https://github.com/driptothebone/voice-hub/releases")!

    enum Outcome: Equatable {
        case upToDate(current: String)
        case updateAvailable(version: String, page: URL)
        /// GitHub has no published release yet (404, or the repo is private).
        case noPublishedRelease
        case failed
    }

    private struct Release: Decodable {
        let tag_name: String
        let html_url: String?
        let draft: Bool?
        let prerelease: Bool?
    }

    static var isPublicBuild: Bool { Bundle.main.bundleIdentifier == publicBundleID }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Numeric dotted-version comparison; a leading "v" and any suffix after a
    /// "-" or "+" are ignored ("v1.4.10" > "1.4.9", "1.4" == "1.4.0").
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func parts(_ s: String) -> [Int] {
            var core = s.trimmingCharacters(in: .whitespaces)
            if core.first == "v" || core.first == "V" { core.removeFirst() }
            if let cut = core.firstIndex(where: { $0 == "-" || $0 == "+" }) { core = String(core[..<cut]) }
            return core.split(separator: ".").map { Int($0) ?? 0 }
        }
        let a = parts(lhs), b = parts(rhs)
        for i in 0 ..< max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// Pure interpretation of GitHub's `releases/latest` reply.
    static func outcome(current: String, statusCode: Int?, data: Data?) -> Outcome {
        guard let statusCode else { return .failed }
        if statusCode == 404 { return .noPublishedRelease }
        guard statusCode == 200, let data,
              let release = try? JSONDecoder().decode(Release.self, from: data),
              release.draft != true, release.prerelease != true
        else { return .failed }
        let latest = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
        guard compare(latest, current) == .orderedDescending else { return .upToDate(current: current) }
        let page = release.html_url.flatMap(URL.init(string:)) ?? releasesPage
        return .updateAvailable(version: latest, page: page)
    }

    /// One GET to the GitHub API; completion runs on the main queue.
    static func check(current: String = currentVersion, completion: @escaping (Outcome) -> Void) {
        var request = URLRequest(url: latestReleaseAPI, timeoutInterval: 10)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Voice Hub/\(current)", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: request) { data, response, _ in
            let result = outcome(current: current,
                                 statusCode: (response as? HTTPURLResponse)?.statusCode,
                                 data: data)
            DispatchQueue.main.async { completion(result) }
            session.finishTasksAndInvalidate()
        }.resume()
    }
}
