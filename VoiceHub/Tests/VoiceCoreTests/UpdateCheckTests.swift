import XCTest
@testable import VoiceCore

final class UpdateCheckTests: XCTestCase {
    private func release(_ tag: String, draft: Bool = false, prerelease: Bool = false,
                         url: String = "https://github.com/driptothebone/voice-hub/releases/tag/v9") -> Data {
        Data("""
        {"tag_name":"\(tag)","html_url":"\(url)","draft":\(draft),"prerelease":\(prerelease)}
        """.utf8)
    }

    func testVersionComparisonIsNumericNotLexical() {
        XCTAssertEqual(UpdateCheck.compare("1.4.10", "1.4.9"), .orderedDescending)
        XCTAssertEqual(UpdateCheck.compare("v1.4.2", "1.4.2"), .orderedSame)
        XCTAssertEqual(UpdateCheck.compare("1.4", "1.4.0"), .orderedSame)
        XCTAssertEqual(UpdateCheck.compare("1.4.2-beta", "1.4.2"), .orderedSame)
        XCTAssertEqual(UpdateCheck.compare("1.3.6", "1.4.2"), .orderedAscending)
        XCTAssertEqual(UpdateCheck.compare("2.0", "1.99.99"), .orderedDescending)
    }

    func testNewerPublishedReleaseIsOfferedWithItsPage() {
        let outcome = UpdateCheck.outcome(current: "1.4.2", statusCode: 200,
                                          data: release("v1.4.3", url: "https://example.test/r/1.4.3"))
        XCTAssertEqual(outcome, .updateAvailable(version: "1.4.3", page: URL(string: "https://example.test/r/1.4.3")!))
    }

    func testSameOrOlderReleaseMeansUpToDate() {
        XCTAssertEqual(UpdateCheck.outcome(current: "1.4.2", statusCode: 200, data: release("v1.4.2")),
                       .upToDate(current: "1.4.2"))
        XCTAssertEqual(UpdateCheck.outcome(current: "1.4.2", statusCode: 200, data: release("v1.4.1")),
                       .upToDate(current: "1.4.2"))
    }

    func testDraftsAndPrereleasesAreNeverOffered() {
        XCTAssertEqual(UpdateCheck.outcome(current: "1.4.2", statusCode: 200, data: release("v9.0", draft: true)), .failed)
        XCTAssertEqual(UpdateCheck.outcome(current: "1.4.2", statusCode: 200, data: release("v9.0", prerelease: true)), .failed)
    }

    func testMissingReleaseAndErrorsAreDistinguished() {
        // 404: no published release yet (or the repository is still private).
        XCTAssertEqual(UpdateCheck.outcome(current: "1.4.2", statusCode: 404, data: nil), .noPublishedRelease)
        XCTAssertEqual(UpdateCheck.outcome(current: "1.4.2", statusCode: nil, data: nil), .failed)
        XCTAssertEqual(UpdateCheck.outcome(current: "1.4.2", statusCode: 403, data: Data("{}".utf8)), .failed)
        XCTAssertEqual(UpdateCheck.outcome(current: "1.4.2", statusCode: 200, data: Data("not json".utf8)), .failed)
    }

    func testMissingPageFallsBackToReleasesList() {
        let data = Data(#"{"tag_name":"v2.0"}"#.utf8)
        XCTAssertEqual(UpdateCheck.outcome(current: "1.4.2", statusCode: 200, data: data),
                       .updateAvailable(version: "2.0", page: UpdateCheck.releasesPage))
    }

    func testOnlyThePublicBuildIsOfferedDownloads() {
        // Tests run outside the public app bundle, so no download may be offered.
        XCTAssertEqual(UpdateCheck.publicBundleID, "com.driptothebone.voicehub")
        XCTAssertFalse(UpdateCheck.isPublicBuild)
    }
}
