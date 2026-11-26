import Foundation

// speech servers (issue #57): speech from the server is accepted only when it is a whole
// file of a format we asked for. A signature-only body, a header without its
// samples or a file cut off mid-download is not speech: the client turns it
// into `bad_response`, so the caller falls back to this Mac.
//
// These are structure checks, not decoders. They read only container headers
// and lengths, never the audio itself, and never throw.
enum ServerAudioCheck {
    /// A complete RIFF/WAVE file: the RIFF size is exactly the body, every
    /// chunk fits inside it, a usable `fmt ` chunk comes before a non-empty
    /// `data` chunk, and `data` holds whole sample frames.
    static func isCompleteWAV(_ body: Data) -> Bool {
        let bytes = [UInt8](body)
        guard bytes.count >= 12, matches(bytes, 0, "RIFF"), matches(bytes, 8, "WAVE") else { return false }
        let end = Int(u32le(bytes, 4)) + 8
        // Shorter is cut off; longer is something else glued on.
        guard end == bytes.count else { return false }
        var offset = 12
        var blockAlign: Int?
        var hasData = false
        while offset < end {
            guard end - offset >= 8 else { return false }
            let size = Int(u32le(bytes, offset + 4))
            let start = offset + 8
            guard size <= end - start else { return false }
            if matches(bytes, offset, "fmt ") {
                guard blockAlign == nil, !hasData, size >= 16 else { return false }
                guard let align = usableFormat(bytes, start, size) else { return false }
                blockAlign = align
            } else if matches(bytes, offset, "data") {
                guard let align = blockAlign, !hasData, size > 0, size % align == 0 else { return false }
                hasData = true
            }
            // Chunks are padded to an even length; writers may drop the pad
            // byte of the last one, so `offset` can end one past `end`.
            offset = start + size + (size & 1)
        }
        return hasData
    }

    /// The `fmt ` chunk of a PCM or IEEE-float file (plain, or inside
    /// WAVE_FORMAT_EXTENSIBLE) laid out the way a decoder needs it. Returns the
    /// block size, or nil for any other tag or a layout that cannot be decoded.
    private static func usableFormat(_ bytes: [UInt8], _ start: Int, _ size: Int) -> Int? {
        guard size >= 16 else { return nil }
        var tag = u16le(bytes, start)
        let channels = Int(u16le(bytes, start + 2)), rate = u32le(bytes, start + 4)
        let align = Int(u16le(bytes, start + 12)), bits = Int(u16le(bytes, start + 14))
        if tag == 0xFFFE {
            // WAVE_FORMAT_EXTENSIBLE: cbSize, valid bits, channel mask and a
            // 16-byte subformat GUID follow the 16 base bytes (fmt >= 40).
            guard size >= 40 else { return nil }
            let extra = Int(u16le(bytes, start + 16))
            guard extra >= 22, 18 + extra <= size else { return nil }
            let valid = Int(u16le(bytes, start + 18))
            guard valid > 0, valid <= bits else { return nil }
            // GUID = {format tag, 0000-0010-8000-00AA00389B71}.
            let suffix: [UInt8] = [0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71]
            guard bytes[(start + 26)..<(start + 40)].elementsEqual(suffix) else { return nil }
            tag = u16le(bytes, start + 24)
        }
        guard channels > 0, rate > 0, align > 0, bits > 0 else { return nil }
        switch tag {
        case 1: guard [8, 16, 24, 32].contains(bits) else { return nil }
        case 3: guard bits == 32 || bits == 64 else { return nil }
        default: return nil
        }
        guard align == channels * (bits / 8) else { return nil }
        return align
    }

    /// A complete Ogg Opus stream (RFC 7845), the only Ogg the server makes:
    /// every page is whole with a correct checksum, pages run in sequence in
    /// one logical stream from its first page to its last (end-of-stream)
    /// page, and the packets are `OpusHead`, `OpusTags` and at least one
    /// audio packet. Nothing may follow the last page.
    static func isCompleteOggOpus(_ body: Data) -> Bool {
        let bytes = [UInt8](body)
        var offset = 0
        var serial: UInt32?
        var sequence: UInt32 = 0
        var ended = false
        var packets = 0, audioPackets = 0
        var open = false               // the last packet continues on the next page
        var head: [UInt8] = []         // first bytes of the packet being read
        var length = 0                 // its length so far
        while offset < bytes.count {
            guard !ended, bytes.count - offset >= 27, matches(bytes, offset, "OggS"), bytes[offset + 4] == 0 else {
                return false
            }
            let flags = bytes[offset + 5]
            let pageSerial = u32le(bytes, offset + 14), pageSequence = u32le(bytes, offset + 18)
            let checksum = u32le(bytes, offset + 22)
            let lacingStart = offset + 27
            let payloadStart = lacingStart + Int(bytes[offset + 26])
            guard payloadStart <= bytes.count else { return false }
            let lacing = bytes[lacingStart..<payloadStart]
            let pageEnd = payloadStart + lacing.reduce(0) { $0 + Int($1) }
            guard pageEnd <= bytes.count, crc(bytes, offset..<pageEnd) == checksum else { return false }
            let first = serial == nil
            if let serial {
                guard flags & 0x02 == 0, pageSerial == serial, pageSequence == sequence &+ 1 else { return false }
            } else {
                guard flags & 0x02 != 0 else { return false }
                serial = pageSerial
            }
            sequence = pageSequence
            guard (flags & 0x01 != 0) == open else { return false }
            var cursor = payloadStart
            for lace in lacing {
                let count = Int(lace)
                if packets < 2 { head += bytes[cursor..<cursor + count] }
                length += count
                cursor += count
                open = lace == 255
                guard !open else { continue }
                switch packets {
                case 0:
                    guard validOpusHead(head) else { return false }
                case 1:
                    guard validOpusTags(head) else { return false }
                default:
                    if length > 0 { audioPackets += 1 }
                }
                packets += 1
                head = []
                length = 0
            }
            // RFC 7845: the first page carries OpusHead alone.
            if first, packets != 1 || open { return false }
            ended = flags & 0x04 != 0
            offset = pageEnd
        }
        return ended && !open && audioPackets > 0
    }

    /// OpusHead (RFC 7845 section 5.1): version 0.x, then the channel-mapping
    /// table the family requires. Family 0 is mono or stereo in 19 bytes.
    /// Families 1 (Vorbis order, at most 8 channels) and 255 (unordered, up to
    /// 255 channels) add stream and coupled counts and one mapping byte per
    /// channel, each pointing at a decoded stream or 255 (silence). Families
    /// 2 and 3 (RFC 8486 ambisonics; 3 has a different header layout) and the
    /// reserved 4...254 are refused (issue #63): the server never makes them and
    /// playback on this Mac is not known to handle them, so the Mac speaks.
    private static func validOpusHead(_ head: [UInt8]) -> Bool {
        guard head.count >= 19, matches(head, 0, "OpusHead"), head[8] & 0xF0 == 0 else { return false }
        let channels = Int(head[9]), family = head[18]
        guard channels > 0 else { return false }
        switch family {
        case 0: return channels <= 2 && head.count == 19
        case 1: guard channels <= 8 else { return false }
        case 255: break
        default: return false
        }
        guard head.count == 21 + channels else { return false }
        let streams = Int(head[19]), coupled = Int(head[20])
        guard streams > 0, coupled <= streams, streams + coupled <= 255 else { return false }
        return head[21...].allSatisfy { Int($0) < streams + coupled || $0 == 255 }
    }

    /// OpusTags (RFC 7845 section 5.2): the vendor string and every comment
    /// are length-prefixed and must fit inside the packet. Bytes after the
    /// last comment are allowed (padding).
    private static func validOpusTags(_ tags: [UInt8]) -> Bool {
        guard tags.count >= 16, matches(tags, 0, "OpusTags") else { return false }
        var offset = 8
        let vendor = Int(u32le(tags, offset))
        offset += 4
        guard vendor <= tags.count - offset - 4 else { return false }
        offset += vendor
        let comments = Int(u32le(tags, offset))
        offset += 4
        // Each comment takes at least its 4-byte length.
        guard comments <= (tags.count - offset) / 4 else { return false }
        for _ in 0..<comments {
            guard tags.count - offset >= 4 else { return false }
            let size = Int(u32le(tags, offset))
            offset += 4
            guard size <= tags.count - offset else { return false }
            offset += size
        }
        return true
    }

    // MARK: Bytes

    private static func matches(_ bytes: [UInt8], _ offset: Int, _ tag: String) -> Bool {
        let tag = Array(tag.utf8)
        return offset >= 0 && bytes.count - offset >= tag.count && bytes[offset..<offset + tag.count].elementsEqual(tag)
    }

    private static func u16le(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func u32le(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
    }

    /// The Ogg page checksum: CRC-32, polynomial 0x04C11DB7, not reflected,
    /// initial value and final XOR 0, over the page with its checksum field
    /// (bytes 22..<26) read as zero.
    private static func crc(_ bytes: [UInt8], _ page: Range<Int>) -> UInt32 {
        var value: UInt32 = 0
        for index in page {
            let byte = index - page.lowerBound >= 22 && index - page.lowerBound < 26 ? 0 : bytes[index]
            value = (value << 8) ^ crcTable[Int(((value >> 24) ^ UInt32(byte)) & 0xFF)]
        }
        return value
    }

    private static let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index) << 24
        for _ in 0..<8 { value = value & 0x8000_0000 != 0 ? (value << 1) ^ 0x04C1_1DB7 : value << 1 }
        return value
    }
}
