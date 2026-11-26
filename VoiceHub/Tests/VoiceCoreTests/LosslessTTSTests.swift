import XCTest
@testable import VoiceCore

final class LosslessTTSTests: XCTestCase {
    func testChunkingPreservesEverySourceCharacterInOrder() {
        let paragraph = "Alpha beta gamma.\nDelta epsilon zeta! 0123456789\n"
        let source = String(repeating: paragraph, count: 400)

        let chunks = Services.splitTTSChunks(text: source, maxCharacters: 300)

        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.joined(), source)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty && $0.count <= 300 })
    }

    func testChunkingOnlySplitsPathologicalTokenAtHardLimit() {
        let source = String(repeating: "x", count: 1_001)

        let chunks = Services.splitTTSChunks(text: source, maxCharacters: 250)

        XCTAssertEqual(chunks.map(\.count), [250, 250, 250, 250, 1])
        XCTAssertEqual(chunks.joined(), source)
    }

    func testSingleChunkIsReturnedUnchanged() {
        let source = "Short text with punctuation."
        XCTAssertEqual(Services.splitTTSChunks(text: source), [source])
    }

    func testMultipleWavChunksBecomeOneWavAndOneOggArtifact() throws {
        guard FileManager.default.isExecutableFile(atPath: Paths.ffmpeg) else {
            throw XCTSkip("ffmpeg is not available in this test environment")
        }
        let first = makePCM16Wav(samples: Array(repeating: 100, count: 2_400))
        let second = makePCM16Wav(samples: Array(repeating: -100, count: 2_400))

        let combined = try XCTUnwrap(Services.concatenateWavChunks([first, second]))
        XCTAssertEqual(String(data: combined.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertGreaterThan(combined.count, first.count)

        let ogg = try XCTUnwrap(Services.encodeOgg(wav: combined))
        XCTAssertEqual(String(data: ogg.prefix(4), encoding: .ascii), "OggS")
        XCTAssertFalse(ogg.isEmpty)
    }

    private func makePCM16Wav(samples: [Int16], sampleRate: UInt32 = 24_000) -> Data {
        let dataBytes = UInt32(samples.count * MemoryLayout<Int16>.size)
        var output = Data()
        output.append(Data("RIFF".utf8))
        appendLE(UInt32(36) + dataBytes, to: &output)
        output.append(Data("WAVEfmt ".utf8))
        appendLE(UInt32(16), to: &output)
        appendLE(UInt16(1), to: &output)
        appendLE(UInt16(1), to: &output)
        appendLE(sampleRate, to: &output)
        appendLE(sampleRate * 2, to: &output)
        appendLE(UInt16(2), to: &output)
        appendLE(UInt16(16), to: &output)
        output.append(Data("data".utf8))
        appendLE(dataBytes, to: &output)
        for sample in samples { appendLE(UInt16(bitPattern: sample), to: &output) }
        return output
    }

    private func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}
