import XCTest
@testable import VoiceCore

/// Pure retention-policy tests for the Recent-transcripts history.
final class TranscriptHistoryTests: XCTestCase {
    private func entry(_ text: String, _ secondsAgo: TimeInterval = 0) -> TranscriptEntry {
        TranscriptEntry(text: text, date: Date(timeIntervalSince1970: 1_000_000 - secondsAgo))
    }

    func testInsertsNewestFirst() {
        var list: [TranscriptEntry] = []
        list = TranscriptHistoryPolicy.inserting(entry("first"), into: list)
        list = TranscriptHistoryPolicy.inserting(entry("second"), into: list)
        XCTAssertEqual(list.map(\.text), ["second", "first"])
    }

    func testCapsAtLimit() {
        var list: [TranscriptEntry] = []
        for i in 0..<30 { list = TranscriptHistoryPolicy.inserting(entry("t\(i)"), into: list) }
        XCTAssertEqual(list.count, TranscriptHistoryPolicy.limit)
        XCTAssertEqual(list.first?.text, "t29")   // newest kept
        XCTAssertEqual(list.last?.text, "t10")    // oldest within the cap
    }

    func testSkipsDuplicateOfNewest() {
        var list: [TranscriptEntry] = []
        list = TranscriptHistoryPolicy.inserting(entry("same"), into: list)
        list = TranscriptHistoryPolicy.inserting(entry("same"), into: list)
        XCTAssertEqual(list.count, 1)
    }

    func testAllowsSameTextIfNotConsecutive() {
        var list: [TranscriptEntry] = []
        list = TranscriptHistoryPolicy.inserting(entry("a"), into: list)
        list = TranscriptHistoryPolicy.inserting(entry("b"), into: list)
        list = TranscriptHistoryPolicy.inserting(entry("a"), into: list)
        XCTAssertEqual(list.map(\.text), ["a", "b", "a"])
    }

    func testIgnoresEmptyOrWhitespaceOnly() {
        var list: [TranscriptEntry] = []
        list = TranscriptHistoryPolicy.inserting(entry("   \n "), into: list)
        XCTAssertTrue(list.isEmpty)
    }

    func testPreviewCollapsesAndTruncates() {
        let e = entry("line one\nline two that keeps going well beyond the preview cap length")
        XCTAssertFalse(e.preview.contains("\n"))
        XCTAssertTrue(e.preview.hasSuffix("…"))
        XCTAssertLessThanOrEqual(e.preview.count, 46)
    }

    func testShortPreviewUntouched() {
        XCTAssertEqual(entry("hello there").preview, "hello there")
    }

    func testRoundTripCodable() throws {
        let list = [entry("one", 10), entry("two", 5),
                    TranscriptEntry(text: "three", date: Date(timeIntervalSince1970: 1_000_000), origin: .server,
                                    originServer: "Studio Linux"),
                    TranscriptEntry(text: "four", date: Date(timeIntervalSince1970: 1_000_001), origin: .thisMac)]
        let data = try JSONEncoder().encode(list)
        let back = try JSONDecoder().decode([TranscriptEntry].self, from: data)
        XCTAssertEqual(back, list)
        XCTAssertEqual(back.map(\.origin), [.unknown, .unknown, .server, .thisMac])
        XCTAssertEqual(back.map(\.originServer), [nil, nil, "Studio Linux", nil])
    }

    // MARK: - Speech servers (#53): origin and one row per job

    func testEntriesSavedBeforeTheServerReadAsUnknown() throws {
        // The exact shape older versions wrote: no `origin` key.
        let id = UUID()
        let old = Data(#"[{"id":"\#(id.uuidString)","text":"an old transcript","date":700000000}]"#.utf8)
        let back = try JSONDecoder().decode([TranscriptEntry].self, from: old)
        XCTAssertEqual(back.count, 1)
        XCTAssertEqual(back[0].id, id)
        XCTAssertEqual(back[0].text, "an old transcript")
        XCTAssertEqual(back[0].origin, .unknown)
    }

    func testOriginIsWrittenSoOlderVersionsStillReadTheFile() throws {
        let saved = TranscriptEntry(text: "made on a server", date: Date(timeIntervalSince1970: 1_000_000), origin: .server,
                                    originServer: "Studio Linux")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "text", "date", "origin", "origin_server"], "only added keys")
        XCTAssertEqual(object["origin"] as? String, "server")
        XCTAssertEqual(object["origin_server"] as? String, "Studio Linux")
        let local = TranscriptEntry(text: "here", date: Date(timeIntervalSince1970: 1_000_000), origin: .thisMac,
                                    originServer: "ignored")
        let localObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(local)) as? [String: Any])
        XCTAssertEqual(Set(localObject.keys), ["id", "text", "date", "origin"], "a server name only with origin server")
    }

    func testTranscriptCaptionsAndServerNameCleaning() throws {
        let unnamed = TranscriptEntry(text: "t", date: Date(), origin: .server)
        XCTAssertEqual(unnamed.caption(time: "2 min ago"), "2 min ago · on a speech server")
        let named = TranscriptEntry(text: "t", date: Date(), origin: .server, originServer: "  Studio\nLinux ")
        XCTAssertEqual(named.originServer, "Studio Linux", "a name is cleaned like a typed one")
        XCTAssertEqual(named.caption(time: "now"), "now · on Studio Linux")
        XCTAssertEqual(TranscriptEntry(text: "t", date: Date(), origin: .thisMac).caption(time: "now"), "now · on this Mac")
        XCTAssertEqual(TranscriptEntry(text: "t", date: Date()).caption(time: "now"), "now")
    }

    func testTheSameJobIsNeverListedTwice() {
        let job = UUID()
        var list: [TranscriptEntry] = []
        list = TranscriptHistoryPolicy.inserting(
            TranscriptEntry(id: job, text: "from the server", date: Date(), origin: .server), into: list)
        list = TranscriptHistoryPolicy.inserting(entry("said later"), into: list)
        // A late answer, a retry or a relaunch recovery of the same job.
        list = TranscriptHistoryPolicy.inserting(
            TranscriptEntry(id: job, text: "from this mac", date: Date(), origin: .thisMac), into: list)
        list = TranscriptHistoryPolicy.inserting(
            TranscriptEntry(id: job, text: "from the server", date: Date(), origin: .server), into: list)
        XCTAssertEqual(list.map(\.text), ["said later", "from the server"])
        XCTAssertEqual(list.filter { $0.id == job }.map(\.origin), [.server], "the first result is the one kept")
    }

    func testDifferentJobsWithDifferentTextAreAllListed() {
        var list: [TranscriptEntry] = []
        for text in ["a", "b", "a"] { list = TranscriptHistoryPolicy.inserting(entry(text), into: list) }
        XCTAssertEqual(list.count, 3)
        XCTAssertEqual(Set(list.map(\.id)).count, 3)
    }
}
