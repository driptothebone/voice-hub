#if !canImport(AVFoundation)
import Foundation

/// Linux counterpart of `DigitalSilenceTail.swift` (AVFoundation): the same
/// rule, applied to RIFF/WAVE PCM (16-bit integer or 32-bit float), which is
/// what `normalizeToWhisperWav` produces. Remove only a suffix of exact
/// digital zero beyond one second; any nonzero sample, in any channel,
/// protects the entire prefix. Anything it cannot parse is left alone (false),
/// so a failure here never changes what Whisper hears.
enum DigitalSilenceTail {
    struct Layout: Equatable {
        var formatTag: UInt16
        var channels: Int
        var sampleRate: UInt32
        var bitsPerSample: Int
        var dataOffset: Int
        var dataBytes: Int

        var bytesPerFrame: Int { channels * bitsPerSample / 8 }
    }

    static func writeTrimmedCopy(input: URL, output: URL) throws -> Bool {
        let data = try Data(contentsOf: input)
        guard let layout = parse(data), layout.bytesPerFrame > 0 else { return false }
        let frames = layout.dataBytes / layout.bytesPerFrame
        guard frames > 0, layout.sampleRate > 0,
              let lastNonzero = lastNonzeroFrame(data, layout: layout, frames: frames) else { return false }
        let padding = Int(Double(layout.sampleRate).rounded(.up))
        guard frames - lastNonzero - 1 > padding else { return false }
        let retainedBytes = (lastNonzero + 1 + padding) * layout.bytesPerFrame
        var out = Data(data.prefix(layout.dataOffset))
        // RIFF size and data chunk size describe the shortened file.
        write32(&out, at: 4, UInt32(layout.dataOffset - 8 + retainedBytes))
        write32(&out, at: layout.dataOffset - 4, UInt32(retainedBytes))
        out.append(data.subdata(in: layout.dataOffset ..< layout.dataOffset + retainedBytes))
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: output) } }
        try out.write(to: output)
        completed = true
        return true
    }

    static func parse(_ data: Data) -> Layout? {
        guard data.count >= 12, data.prefix(4) == Data("RIFF".utf8),
              data.subdata(in: 8..<12) == Data("WAVE".utf8) else { return nil }
        var offset = 12
        var format: (tag: UInt16, channels: Int, rate: UInt32, bits: Int)?
        while offset + 8 <= data.count {
            let id = data.subdata(in: offset ..< offset + 4)
            let size = Int(read32(data, at: offset + 4))
            let body = offset + 8
            if id == Data("fmt ".utf8), size >= 16, body + 16 <= data.count {
                var tag = read16(data, at: body)
                let channels = Int(read16(data, at: body + 2))
                let rate = read32(data, at: body + 4)
                let bits = Int(read16(data, at: body + 14))
                if tag == 0xFFFE, size >= 40, body + 26 <= data.count {
                    tag = read16(data, at: body + 24)  // WAVE_FORMAT_EXTENSIBLE sub-format
                }
                format = (tag, channels, rate, bits)
            } else if id == Data("data".utf8) {
                guard let format, channelsAndBitsSupported(format.tag, format.channels, format.bits) else { return nil }
                let available = min(size, data.count - body)
                return Layout(formatTag: format.tag, channels: format.channels, sampleRate: format.rate,
                              bitsPerSample: format.bits, dataOffset: body, dataBytes: available)
            }
            offset = body + size + (size & 1)
        }
        return nil
    }

    private static func channelsAndBitsSupported(_ tag: UInt16, _ channels: Int, _ bits: Int) -> Bool {
        guard channels > 0 else { return false }
        return (tag == 1 && bits == 16) || (tag == 3 && bits == 32)
    }

    private static func lastNonzeroFrame(_ data: Data, layout: Layout, frames: Int) -> Int? {
        data.withUnsafeBytes { raw -> Int? in
            let base = raw.baseAddress!.advanced(by: layout.dataOffset)
            for frame in stride(from: frames - 1, through: 0, by: -1) {
                let start = base.advanced(by: frame * layout.bytesPerFrame)
                for byte in 0..<layout.bytesPerFrame where start.load(fromByteOffset: byte, as: UInt8.self) != 0 {
                    // -0.0 is a float zero: all bits but the sign bit clear.
                    if layout.formatTag == 3 {
                        let sample = (byte / 4) * 4
                        var bits: UInt32 = 0
                        for index in 0..<4 { bits |= UInt32(start.load(fromByteOffset: sample + index, as: UInt8.self)) << (8 * index) }
                        if bits & 0x7FFF_FFFF == 0 { continue }
                    }
                    return frame
                }
            }
            return nil
        }
    }

    private static func read16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[data.startIndex + offset]) | UInt16(data[data.startIndex + offset + 1]) << 8
    }

    private static func read32(_ data: Data, at offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[data.startIndex + offset + $1]) << (8 * $1) }
    }

    private static func write32(_ data: inout Data, at offset: Int, _ value: UInt32) {
        for index in 0..<4 { data[data.startIndex + offset + index] = UInt8((value >> (8 * index)) & 0xFF) }
    }
}
#endif
