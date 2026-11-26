import XCTest
@testable import VoiceCore

/// Real and hand-built audio for the speech servers tests (issue #57).
enum ServerAudioFixtures {
    /// FFmpeg 6.1: 20 ms of a 440 Hz sine, 8 kHz mono `pcm_s16le`, with the
    /// `LIST` chunk FFmpeg writes before `data`.
    static let pcmWAV = base64("""
        UklGRoYBAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAATElTVBoAAABJTkZPSVNGVA4AAABMYXZmNjAuMTYuMTAwAGRh\
        dGFAAQAAAABrBTIKxQ22D80PBQ6UCuQFgQAP+zP2f/Jk8CHwv/EM9ab5//52BGYJOw1+D+0Peg5QC9AGggEG/AP3D/Ok8Anw\
        UfFX9L34/v19A5IIpAw3D/0P4A4ADLUHgQIB/dz3rfPz8AHw8/Cs89v3AP2AArQH/wvfDv0PNw+kDJMIfQP//b34V/RS8Qnw\
        o/AP8wL3BfyBAc8GTwt5Du0Pfw87DWcJdwT//qb5DfW/8SHwY/B+8jL2DvuAAOMFlAoEDs0Ptw/FDTMKbAUBAJX6zvU78krw\
        M/D78Wz1HPp///EEzQmBDZwP3w9BDvQKWgYBAYr7mvbF8oLwE/CG8bD0MPl+/voD/QjxDFwP9w+vDqkLQwcCAoP8bvdc88nw\
        A/Ag8QD0S/h//f8CJAhTDA0P/w8ND1QMJQgAA4D9TPgB9CHxA/A=
        """)

    /// FFmpeg 6.1: 10 ms, 8 kHz mono `pcm_f32le` (WAVE_FORMAT_EXTENSIBLE `fmt `
    /// of 40 bytes, then `fact`, `LIST` and `data`).
    static let floatWAV = base64("""
        UklGRqoBAABXQVZFZm10ICgAAAD+/wEAQB8AAAB9AAAEACAAFgAgAAQAAAADAAAAAAAQAIAAAKoAOJtxZmFjdAQAAABQAAAA\
        TElTVBoAAABJTkZPSVNGVA4AAABMYXZmNjAuMTYuMTAwAGRhdGFAAQAAAAAAAABgLT0AIKM9AFDcPQBg+z0A0Pw9AFDgPQBA\
        qT0AgDw9AACBOwAgHr0A0Jy9ABDYvQDA+b0A8P29ABDkvQBAr70AQEu9AIAAvADADj0AYJY9ALDTPQDg9z0A0P49AKDnPQAA\
        tT0AAFo9AABBPACA/rwA0I+9ABDPvQDA9b0AcP+9APDqvQCQur0AYGi9AICAvABA3zwAIIk9AEDKPQBw8z0A0P89AADuPQAA\
        wD0AoHY9AECgPADAv7wAQIK9ADDFvQDQ8L0A8P+9ANDwvQBAxb0AUIK9AADAvAAAoDwAgHY9APC/PQDw7T0A0P89AHDzPQBA\
        yj0AMIk9AEDfPABAgLwAYGi9AJC6vQDg6r0AcP+9AND1vQAQz70A4I+9AMD+vACAQDwA4Fk9APC0PQCQ5z0A0P49APD3PQCw\
        0z0=
        """)

    /// FFmpeg 6.1 + libopus, the server server's own `encodeOgg` path: 40 ms,
    /// 48 kHz mono, 16 kb/s. Three pages: OpusHead, OpusTags, three audio
    /// packets on the end-of-stream page.
    static let opusOgg = base64("""
        T2dnUwACAAAAAAAAAAC9w5IwAAAAAIcx/MABE09wdXNIZWFkAQE4AYC7AAAAAABPZ2dTAAAAAAAAAAAAAL3DkjABAAAA77e4\
        ywE+T3B1c1RhZ3MNAAAATGF2ZjYwLjE2LjEwMAEAAAAdAAAAZW5jb2Rlcj1MYXZjNjAuMzEuMTAyIGxpYm9wdXNPZ2dTAAS4\
        CAAAAAAAAL3DkjACAAAAkiWSngNFOyB4ggG3bEck6gJGb/q2A4yBNNboXgHrG7Fe78l4GPIKsyFBzNGmn+GKm4ada4HqBJ7r\
        QIorR1AoCdBGUwB0TbafesP0APl4oz/3rJiFA1wmClefivKNPWyFTMAT6kG2Yed3+3cUzFh1rzUSx/cLIQV4W+FGeLL14n2P\
        tXj6aSnTy3gGTaaBMUjSeoNChuBWStTB4SolwUMewXtCGlvp187j
        """)

    private static func base64(_ text: String) -> Data {
        Data(base64Encoded: text.filter { !$0.isWhitespace })!
    }

    // MARK: WAV builder

    static func le16(_ value: UInt16) -> Data { Data([UInt8(value & 0xFF), UInt8(value >> 8)]) }
    static func le32(_ value: UInt32) -> Data { Data((0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) }) }

    static func fmt(tag: UInt16 = 1, channels: UInt16 = 1, rate: UInt32 = 8000, bits: UInt16 = 16) -> Data {
        let align = channels * bits / 8
        return le16(tag) + le16(channels) + le32(rate) + le32(rate * UInt32(align)) + le16(align) + le16(bits)
    }

    /// A RIFF/WAVE file of these chunks; `riffSize` overrides the real size.
    static func riff(_ chunks: [(String, Data)], riffSize: UInt32? = nil, dataSize: UInt32? = nil) -> Data {
        var body = Data("WAVE".utf8)
        for (id, content) in chunks {
            let size = id == "data" ? (dataSize ?? UInt32(content.count)) : UInt32(content.count)
            body += Data(id.utf8) + le32(size) + content
            if content.count % 2 == 1 { body.append(0) }
        }
        return Data("RIFF".utf8) + le32(riffSize ?? UInt32(body.count)) + body
    }

    static func wav(frames: Int = 16) -> Data {
        riff([("fmt ", fmt()), ("data", Data((0..<frames * 2).map { UInt8($0 & 0xFF) }))])
    }

    // MARK: Ogg builder

    static let opusHead = Data("OpusHead".utf8) + Data([1, 1]) + le16(312) + le32(48000) + le16(0) + Data([0])
    static let opusTags = Data("OpusTags".utf8) + le32(4) + Data("test".utf8) + le32(0)
    /// A one-byte Opus packet (TOC only: 20 ms CELT, mono, one frame).
    static let opusAudio = Data([0xF8])

    /// One Ogg page. `lacing` defaults to closing every packet.
    static func page(flags: UInt8, serial: UInt32 = 0x5EED, sequence: UInt32, granule: UInt64 = 0,
                     packets: [Data] = [], lacing: [UInt8]? = nil) -> Data {
        let table = lacing ?? packets.flatMap { Array(repeating: UInt8(255), count: $0.count / 255) + [UInt8($0.count % 255)] }
        var page = Data("OggS".utf8) + Data([0, flags])
        page += (0..<8).map { UInt8((granule >> (8 * UInt64($0))) & 0xFF) }
        page += le32(serial) + le32(sequence) + le32(0) + Data([UInt8(table.count)]) + Data(table)
        page += packets.reduce(Data(), +)
        let crc = oggCRC(page)
        page.replaceSubrange(22..<26, with: le32(crc))
        return page
    }

    /// A WAVE_FORMAT_EXTENSIBLE `fmt ` chunk: 16 base bytes, then cbSize,
    /// valid bits, channel mask and the subformat GUID (40 bytes in all).
    static func extensibleFmt(subtag: UInt16 = 1, bits: UInt16 = 16, extra: UInt16 = 22, valid: UInt16? = nil,
                              guidSuffix: [UInt8] = [0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71]) -> Data {
        fmt(tag: 0xFFFE, bits: bits) + le16(extra) + le16(valid ?? bits) + le32(4) + le16(subtag) + Data(guidSuffix)
    }

    /// `body` with `bytes` written at `offset` of Ogg packet `packet`'s first
    /// page, and that page's checksum recomputed (as the reviewer's probes do),
    /// so only the packet's own fields are wrong.
    static func patchingOpusPacket(_ body: Data, page pageIndex: Int, at relative: Int, with bytes: [UInt8]) -> Data {
        var data = [UInt8](body)
        var offset = 0
        for _ in 0..<pageIndex {
            let table = Int(data[offset + 26])
            offset += 27 + table + data[offset + 27..<offset + 27 + table].reduce(0) { $0 + Int($1) }
        }
        let table = Int(data[offset + 26])
        let start = offset + 27 + table
        let end = start + data[offset + 27..<start].reduce(0) { $0 + Int($1) }
        data.replaceSubrange(start + relative..<start + relative + bytes.count, with: bytes)
        data.replaceSubrange(offset + 22..<offset + 26, with: [0, 0, 0, 0])
        data.replaceSubrange(offset + 22..<offset + 26, with: le32(oggCRC(Data(data[offset..<end]))))
        return Data(data)
    }

    /// The real libopus file with its first page (OpusHead alone) rebuilt
    /// around `head`: same serial, new lacing and checksum, and the OpusTags
    /// and audio pages kept byte for byte (as the reviewer's probes do).
    static func replacingOpusHead(_ head: Data, in body: Data = opusOgg) -> Data {
        let firstPage = 27 + Int(body[26]) + body[27..<27 + Int(body[26])].reduce(0) { $0 + Int($1) }
        let serial = (0..<4).reduce(UInt32(0)) { $0 | UInt32(body[14 + $1]) << (8 * $1) }
        return page(flags: 0x02, serial: serial, sequence: 0, packets: [head]) + body.dropFirst(firstPage)
    }

    /// Opus identification header with a channel-mapping table.
    static func mappedHead(channels: UInt8, family: UInt8 = 1, streams: UInt8, coupled: UInt8, map: [UInt8]) -> Data {
        Data("OpusHead".utf8) + Data([1, channels]) + le16(312) + le32(48000) + le16(0) + Data([family, streams, coupled]) + Data(map)
    }

    /// OpusHead, OpusTags, then `audio` on the end-of-stream page.
    static func opusStream(head: Data = opusHead, tags: Data = opusTags, audio: [Data] = [opusAudio],
                           endOfStream: Bool = true) -> Data {
        page(flags: 0x02, sequence: 0, packets: [head]) + page(flags: 0, sequence: 1, packets: [tags])
            + page(flags: endOfStream ? 0x04 : 0, sequence: 2, granule: 960, packets: audio)
    }

    /// Bit-by-bit CRC-32 (polynomial 0x04C11DB7, not reflected), written
    /// independently of the table in `ServerAudioCheck`.
    static func oggCRC(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0
        for byte in data {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 }
        }
        return crc
    }
}

/// The structure checks behind "is this whole audio?" (issue #57).
final class ServerAudioCheckTests: XCTestCase {
    typealias F = ServerAudioFixtures

    // MARK: Controls

    func testRealAndBuiltFilesAreComplete() {
        XCTAssertTrue(ServerAudioCheck.isCompleteWAV(F.pcmWAV))
        XCTAssertTrue(ServerAudioCheck.isCompleteWAV(F.floatWAV))
        XCTAssertTrue(ServerAudioCheck.isCompleteWAV(F.wav()))
        XCTAssertTrue(ServerAudioCheck.isCompleteOggOpus(F.opusOgg))
        XCTAssertTrue(ServerAudioCheck.isCompleteOggOpus(F.opusStream()))
        // Neither check accepts the other format.
        XCTAssertFalse(ServerAudioCheck.isCompleteWAV(F.opusOgg))
        XCTAssertFalse(ServerAudioCheck.isCompleteOggOpus(F.pcmWAV))
    }

    func testOddSizedWAVChunksArePaddedAndTheLastPadMayBeMissing() {
        let mono8 = F.fmt(channels: 1, bits: 8)
        XCTAssertTrue(ServerAudioCheck.isCompleteWAV(F.riff([("fmt ", mono8), ("note", Data("odd".utf8)),
                                                         ("data", Data([1, 2, 3]))])))
        var unpadded = F.riff([("fmt ", mono8), ("data", Data([1, 2, 3]))])
        unpadded.removeLast()
        unpadded.replaceSubrange(4..<8, with: F.le32(UInt32(unpadded.count - 8)))
        XCTAssertTrue(ServerAudioCheck.isCompleteWAV(unpadded))
    }

    func testAPacketSpanningTwoPagesIsWhole() {
        let audio = Data(repeating: 0xF8, count: 300)
        let stream = F.page(flags: 0x02, sequence: 0, packets: [F.opusHead])
            + F.page(flags: 0, sequence: 1, packets: [F.opusTags])
            + F.page(flags: 0, sequence: 2, packets: [audio.prefix(255)], lacing: [255])
            + F.page(flags: 0x05, sequence: 3, granule: 960, packets: [audio.dropFirst(255)], lacing: [45])
        XCTAssertTrue(ServerAudioCheck.isCompleteOggOpus(stream))
        // The same pages without the continuation flag, or with one on a fresh packet.
        let unflagged = F.page(flags: 0x02, sequence: 0, packets: [F.opusHead])
            + F.page(flags: 0, sequence: 1, packets: [F.opusTags])
            + F.page(flags: 0, sequence: 2, packets: [audio.prefix(255)], lacing: [255])
            + F.page(flags: 0x04, sequence: 3, granule: 960, packets: [audio.dropFirst(255)], lacing: [45])
        XCTAssertFalse(ServerAudioCheck.isCompleteOggOpus(unflagged))
        let wrongFlag = F.page(flags: 0x02, sequence: 0, packets: [F.opusHead])
            + F.page(flags: 0x01, sequence: 1, packets: [F.opusTags])
            + F.page(flags: 0x04, sequence: 2, packets: [F.opusAudio])
        XCTAssertFalse(ServerAudioCheck.isCompleteOggOpus(wrongFlag))
    }

    // MARK: Signature only

    func testSignatureOnlyFilesAreNotAudio() {
        let wavSignature = Data("RIFF".utf8) + F.le32(0) + Data("WAVE".utf8)
        for body in [Data(), Data("RIFF".utf8), wavSignature, Data("RIFF".utf8) + F.le32(4) + Data("WAVE".utf8)] {
            XCTAssertFalse(ServerAudioCheck.isCompleteWAV(body), "\(Array(body))")
        }
        for body in [Data(), Data("OggS".utf8), F.opusOgg.prefix(27), F.opusOgg.prefix(28)] {
            XCTAssertFalse(ServerAudioCheck.isCompleteOggOpus(body), "\(Array(body))")
        }
    }

    // MARK: Cut off

    func testEveryCutOffWAVIsRejected() {
        for file in [F.pcmWAV, F.floatWAV] {
            for length in 0..<file.count {
                XCTAssertFalse(ServerAudioCheck.isCompleteWAV(file.prefix(length)), "cut at \(length) of \(file.count)")
            }
        }
    }

    func testAWAVHeaderWithoutItsSamplesIsRejected() {
        // The 44-byte header of a file declaring 4,800 sample bytes, all missing.
        let declared = F.riff([("fmt ", F.fmt())], riffSize: 36 + 4800) + Data("data".utf8) + F.le32(4800)
        XCTAssertEqual(declared.count, 44)
        XCTAssertFalse(ServerAudioCheck.isCompleteWAV(declared))
        // Even when the RIFF size is rewritten to match the cut, `data` still overruns.
        let cut = F.riff([("fmt ", F.fmt()), ("data", Data(count: 100))], dataSize: 4800)
        XCTAssertFalse(ServerAudioCheck.isCompleteWAV(cut))
        // A header that honestly says "no samples" is not speech either.
        XCTAssertFalse(ServerAudioCheck.isCompleteWAV(F.riff([("fmt ", F.fmt()), ("data", Data())])))
    }

    func testEveryCutOffOggIsRejected() {
        for file in [F.opusOgg, F.opusStream()] {
            for length in 0..<file.count {
                XCTAssertFalse(ServerAudioCheck.isCompleteOggOpus(file.prefix(length)), "cut at \(length) of \(file.count)")
            }
        }
        // Cut on a page boundary: every page is whole, but the stream never ends.
        XCTAssertFalse(ServerAudioCheck.isCompleteOggOpus(F.opusStream(endOfStream: false)))
    }

    // MARK: Broken structure

    func testBrokenWAVStructureIsRejected() {
        let samples = Data(count: 32)
        var notWAVE = F.wav()
        notWAVE.replaceSubrange(8..<12, with: Data("AVI ".utf8))
        let cases: [(String, Data)] = [
            ("trailing byte", F.wav() + Data([0])),
            ("RIFF size one short", F.riff([("fmt ", F.fmt()), ("data", samples)], riffSize: 36 + 32 - 1)),
            ("data before fmt", F.riff([("data", samples), ("fmt ", F.fmt())])),
            ("no fmt", F.riff([("data", samples)])),
            ("no data", F.riff([("fmt ", F.fmt())])),
            ("short fmt", F.riff([("fmt ", F.fmt().prefix(14)), ("data", samples)])),
            ("zero channels", F.riff([("fmt ", F.fmt(channels: 0)), ("data", samples)])),
            ("zero sample rate", F.riff([("fmt ", F.fmt(rate: 0)), ("data", samples)])),
            ("format tag 0", F.riff([("fmt ", F.fmt(tag: 0)), ("data", samples)])),
            ("half a frame", F.riff([("fmt ", F.fmt()), ("data", Data(count: 33))])),
            ("two data chunks", F.riff([("fmt ", F.fmt()), ("data", samples), ("data", samples)])),
            ("RIFF but not WAVE", notWAVE),
        ]
        for (label, body) in cases {
            XCTAssertFalse(ServerAudioCheck.isCompleteWAV(body), label)
        }
    }

    /// Reviewer pass 1, finding 1: format-specific `fmt ` layouts.
    func testMalformedWAVFormatHeadersAreRejected() {
        let samples = Data(count: 32)
        var retagged = F.pcmWAV
        retagged.replaceSubrange(20..<22, with: [0xFE, 0xFF])
        XCTAssertEqual(retagged.count, F.pcmWAV.count)
        func wav(_ fmt: Data) -> Data { F.riff([("fmt ", fmt), ("data", samples)]) }
        // Controls built by hand: extensible PCM and float, plain float.
        XCTAssertTrue(ServerAudioCheck.isCompleteWAV(wav(F.extensibleFmt())))
        XCTAssertTrue(ServerAudioCheck.isCompleteWAV(wav(F.extensibleFmt(subtag: 3, bits: 32))))
        XCTAssertTrue(ServerAudioCheck.isCompleteWAV(wav(F.fmt(tag: 3, bits: 32))))
        let cases: [(String, Data)] = [
            ("real PCM retagged 0xFFFE, 16-byte fmt", retagged),
            ("extensible, fmt of 18 bytes", wav(F.fmt(tag: 0xFFFE) + F.le16(0))),
            ("extensible, fmt of 39 bytes", wav(F.extensibleFmt().dropLast())),
            ("extensible, cbSize 21", wav(F.extensibleFmt(extra: 21))),
            ("extensible, cbSize past the chunk", wav(F.extensibleFmt(extra: 40))),
            ("extensible, valid bits above container", wav(F.extensibleFmt(valid: 17))),
            ("extensible, valid bits 0", wav(F.extensibleFmt(valid: 0))),
            ("extensible, wrong GUID suffix", wav(F.extensibleFmt(guidSuffix: [UInt8](repeating: 0x11, count: 14)))),
            ("extensible, unsupported subformat", wav(F.extensibleFmt(subtag: 0x55))),
            ("unsupported tag (ADPCM)", wav(F.fmt(tag: 2))),
            ("float with 16 bits", wav(F.fmt(tag: 3, bits: 16))),
            ("PCM with 12 bits", wav(F.fmt(bits: 12))),
            ("block size not channels x bytes", wav(F.fmt().prefix(12) + F.le16(3) + F.le16(16))),
        ]
        for (label, body) in cases {
            XCTAssertFalse(ServerAudioCheck.isCompleteWAV(body), label)
        }
    }

    /// Reviewer pass 1, finding 2: OpusHead channel mapping and OpusTags lengths.
    func testMalformedOpusHeadersAreRejected() {
        XCTAssertEqual(F.opusOgg[46], 0)   // the genuine file is family 0
        let familyOne = F.patchingOpusPacket(F.opusOgg, page: 0, at: 18, with: [1])
        // Controls: 5.1 (family 1: 4 streams, 2 coupled, mapping into 0..<6) and a silent channel (255).
        XCTAssertTrue(ServerAudioCheck.isCompleteOggOpus(F.opusStream(
            head: F.mappedHead(channels: 6, streams: 4, coupled: 2, map: [0, 4, 1, 2, 3, 5]))))
        XCTAssertTrue(ServerAudioCheck.isCompleteOggOpus(F.opusStream(
            head: F.mappedHead(channels: 2, family: 255, streams: 1, coupled: 1, map: [0, 255]))))
        XCTAssertTrue(ServerAudioCheck.isCompleteOggOpus(F.opusStream(
            tags: Data("OpusTags".utf8) + F.le32(1) + Data("v".utf8) + F.le32(1) + F.le32(3) + Data("a=b".utf8) + Data(count: 5))))
        let vendorOverrun = F.patchingOpusPacket(F.opusOgg, page: 1, at: 8, with: [0xFF, 0xFF, 0xFF, 0x7F])
        let cases: [(String, Data)] = [
            ("real libopus head changed to family 1", familyOne),
            ("real libopus tags with vendor length 0x7fffffff", vendorOverrun),
            ("family 0 with 3 channels", F.opusStream(head: F.opusHead.prefix(9) + Data([3]) + F.opusHead.dropFirst(10))),
            ("family 0 with trailing bytes", F.opusStream(head: F.opusHead + Data([0]))),
            ("family 1 without mapping table", F.opusStream(head: F.opusHead.prefix(18) + Data([1]))),
            ("family 1 mapping one byte short", F.opusStream(head: F.mappedHead(channels: 2, streams: 1, coupled: 1, map: [0]))),
            ("family 1 mapping one byte long", F.opusStream(head: F.mappedHead(channels: 2, streams: 1, coupled: 1, map: [0, 1, 2]))),
            ("zero streams", F.opusStream(head: F.mappedHead(channels: 1, streams: 0, coupled: 0, map: [255]))),
            ("coupled above streams", F.opusStream(head: F.mappedHead(channels: 2, streams: 1, coupled: 2, map: [0, 1]))),
            ("mapping entry beyond streams + coupled", F.opusStream(head: F.mappedHead(channels: 2, streams: 1, coupled: 1, map: [0, 2]))),
            ("streams + coupled above 255", F.opusStream(head: F.mappedHead(channels: 1, streams: 200, coupled: 100, map: [0]))),
            ("tags: vendor length past the packet", F.opusStream(tags: Data("OpusTags".utf8) + F.le32(0x7FFF_FFFF) + F.le32(0))),
            ("tags: vendor fills the packet, no comment count", F.opusStream(tags: Data("OpusTags".utf8) + F.le32(4) + Data("test".utf8))),
            ("tags: no room for the comment count", F.opusStream(tags: Data("OpusTags".utf8) + F.le32(8) + Data("testtest".utf8) + Data([0, 0]))),
            ("tags: comment count past the packet", F.opusStream(tags: Data("OpusTags".utf8) + F.le32(0) + F.le32(0xFFFF_FFFF))),
            ("tags: comment length past the packet", F.opusStream(tags: Data("OpusTags".utf8) + F.le32(0) + F.le32(1) + F.le32(9) + Data("a=b".utf8))),
            ("tags: second comment missing", F.opusStream(tags: Data("OpusTags".utf8) + F.le32(0) + F.le32(2) + F.le32(3) + Data("a=b".utf8))),
        ]
        for (label, body) in cases {
            XCTAssertFalse(ServerAudioCheck.isCompleteOggOpus(body), label)
        }
    }

    /// Issue #63 (PR #61 review pass 2): each mapping family has its own
    /// limits. Family 1 is at most eight channels, and families 2...254 are
    /// refused (2 and 3 are RFC 8486 ambisonics, the rest reserved); legal
    /// family 0, 1 and 255 heads still pass.
    func testOpusMappingFamiliesAreCheckedOneByOne() {
        func head(channels: UInt8, family: UInt8) -> Data {
            F.mappedHead(channels: channels, family: family, streams: channels, coupled: 0, map: Array(0..<channels))
        }
        // Controls, on the real libopus file and on built streams.
        let good: [(String, Data)] = [
            ("real libopus file (family 0, mono)", F.opusOgg),
            ("real file, family 0 head rebuilt", F.replacingOpusHead(F.opusHead)),
            ("real file, family 1 mono", F.replacingOpusHead(head(channels: 1, family: 1))),
            ("real file, family 255 mono", F.replacingOpusHead(head(channels: 1, family: 255))),
            ("family 1, eight channels (7.1)", F.opusStream(
                head: F.mappedHead(channels: 8, streams: 5, coupled: 3, map: [0, 6, 1, 2, 3, 4, 5, 7]))),
            ("family 1, eight uncoupled streams", F.opusStream(head: head(channels: 8, family: 1))),
            ("family 255, nine channels", F.opusStream(head: head(channels: 9, family: 255))),
            ("family 255, 255 channels", F.opusStream(
                head: F.mappedHead(channels: 255, family: 255, streams: 1, coupled: 0, map: [0] + Array(repeating: 255, count: 254)))),
        ]
        for (label, body) in good {
            XCTAssertTrue(ServerAudioCheck.isCompleteOggOpus(body), label)
        }
        var bad: [(String, Data)] = [
            ("real file, family 1 with nine channels", F.replacingOpusHead(head(channels: 9, family: 1))),
            ("real file, family 254 mono", F.replacingOpusHead(head(channels: 1, family: 254))),
            ("family 1, nine channels", F.opusStream(head: head(channels: 9, family: 1))),
            ("family 1, 255 channels", F.opusStream(
                head: F.mappedHead(channels: 255, family: 1, streams: 1, coupled: 0, map: [0] + Array(repeating: 255, count: 254)))),
        ]
        for family in UInt8(2)...254 {
            bad.append(("family \(family) mono", F.opusStream(head: head(channels: 1, family: family))))
            bad.append(("family \(family) stereo", F.opusStream(
                head: F.mappedHead(channels: 2, family: family, streams: 1, coupled: 1, map: [0, 1]))))
        }
        for (label, body) in bad {
            XCTAssertFalse(ServerAudioCheck.isCompleteOggOpus(body), label)
        }
    }

    func testBrokenOggStructureIsRejected() {
        var flipped = F.opusOgg
        flipped[flipped.count - 1] ^= 0x01
        let vorbis = Data([1]) + Data("vorbis".utf8) + Data(count: 23)
        let cases: [(String, Data)] = [
            ("payload byte changed (checksum)", flipped),
            ("trailing byte", F.opusOgg + Data([0])),
            ("a page after end of stream", F.opusStream() + F.page(flags: 0, sequence: 3, packets: [F.opusAudio])),
            ("OpusHead and OpusTags only", F.opusStream(audio: [])),
            ("only an empty audio packet", F.opusStream(audio: [Data()])),
            ("not Opus", F.opusStream(head: vorbis)),
            ("OpusHead too short", F.opusStream(head: F.opusHead.prefix(18))),
            ("OpusHead with no channels", F.opusStream(head: F.opusHead.prefix(9) + Data([0]) + F.opusHead.dropFirst(10))),
            ("OpusHead version 1.x", F.opusStream(head: F.opusHead.prefix(8) + Data([0x10]) + F.opusHead.dropFirst(9))),
            ("tags missing", F.page(flags: 0x02, sequence: 0, packets: [F.opusHead])
                + F.page(flags: 0x04, sequence: 1, packets: [F.opusAudio, F.opusAudio])),
            ("head and tags on one page", F.page(flags: 0x02, sequence: 0, packets: [F.opusHead, F.opusTags])
                + F.page(flags: 0x04, sequence: 1, packets: [F.opusAudio])),
            ("no beginning-of-stream flag", F.page(flags: 0, sequence: 0, packets: [F.opusHead])
                + F.page(flags: 0, sequence: 1, packets: [F.opusTags]) + F.page(flags: 0x04, sequence: 2, packets: [F.opusAudio])),
            ("a missing page", F.page(flags: 0x02, sequence: 0, packets: [F.opusHead])
                + F.page(flags: 0, sequence: 1, packets: [F.opusTags]) + F.page(flags: 0x04, sequence: 3, packets: [F.opusAudio])),
            ("a second stream", F.page(flags: 0x02, sequence: 0, packets: [F.opusHead])
                + F.page(flags: 0, sequence: 1, packets: [F.opusTags])
                + F.page(flags: 0x04, serial: 0xBEEF, sequence: 2, packets: [F.opusAudio])),
            ("a chained stream", F.opusStream(endOfStream: false)
                + F.page(flags: 0x02, sequence: 3, packets: [F.opusHead])),
        ]
        for (label, body) in cases {
            XCTAssertFalse(ServerAudioCheck.isCompleteOggOpus(body), label)
        }
    }
}
