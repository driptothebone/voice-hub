import Foundation

/// One Kokoro voice as described by the canonical catalog (`kokoro-voices.json`).
///
/// `id` is the raw archive member (`am_liam`), `name` the stable friendly alias
/// clients and the UI use (`Liam`). `lang` is the espeak-ng code handed to
/// `Kokoro.create()` — it is NOT the same string as `locale`, which is for
/// display only.
struct KokoroVoice: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let locale: String
    let lang: String
    let group: String
    let gender: String
    /// Whether this build will synthesize with the voice. False for languages
    /// whose phonemizer isn't bundled (see `unavailableReason`).
    let served: Bool
    let unavailableReason: String?
}

/// THE canonical Kokoro voice catalog — one source of truth for every TTS entry
/// point (the UI picker, the network server's `/voices` + `/tts`, and both
/// synthesis scripts, which read the same JSON file).
///
/// Before this existed, three hand-written maps drifted: two Python dicts in
/// `kokoro-synth.sh` / `voicehub-speak.sh` and a Swift array here. They exposed
/// 10 of the 54 installed voices, and an unmapped name silently fell back to
/// River — so a caller asking for "Liam" got someone else's voice with no error.
/// Nothing may reintroduce a second mapping table.
enum KokoroVoiceCatalog {

    /// What a requested voice string resolved to. `unavailable` and `unknown`
    /// are distinct on purpose: one is a real voice this build won't speak, the
    /// other is a typo/bad name — callers deserve different messages, and
    /// NEITHER may silently become a different voice.
    enum Resolution {
        case resolved(KokoroVoice)
        case unavailable(KokoroVoice, reason: String)
        case unknown(String)
    }

    private struct CatalogFile: Codable {
        let version: Int
        let engine: String
        let archive: String
        let defaultVoice: String
        let voices: [KokoroVoice]

        enum CodingKeys: String, CodingKey {
            case version, engine, archive, voices
            case defaultVoice = "default"
        }
    }

    // MARK: - Loading

    private static let file: CatalogFile = {
        let path = Paths.kokoroVoiceCatalog
        if let data = FileManager.default.contents(atPath: path),
           let parsed = try? JSONDecoder().decode(CatalogFile.self, from: data),
           !parsed.voices.isEmpty {
            return parsed
        }
        // The catalog ships next to the synthesis scripts, so this should never
        // happen — but an app with no voices at all is a worse failure than a
        // degraded one. Derive a minimal English catalog straight from the
        // archive so the picker and /tts keep working, and say so loudly.
        Diagnostics.log("voices: catalog missing/unreadable at \(path) — deriving from archive", to: Services.logPath)
        return CatalogFile(version: 0, engine: "kokoro",
                           archive: (Paths.kokoroVoicesArchive as NSString).lastPathComponent,
                           defaultVoice: "River", voices: derivedVoices())
    }()

    /// Fallback catalog: name every installed voice from its raw id and serve
    /// only English (the languages espeak-ng handles without extra phonemizers).
    private static func derivedVoices() -> [KokoroVoice] {
        (installedIDs ?? []).sorted().map { id in
            let prefix = id.split(separator: "_").first.map(String.init) ?? ""
            let stem = id.drop(while: { $0 != "_" }).dropFirst()
            let english = prefix.hasPrefix("a") || prefix.hasPrefix("b")
            let tag = prefix.first.map { String($0).uppercased() } ?? "?"
            return KokoroVoice(
                id: id,
                name: english ? stem.capitalized : "\(stem.capitalized) \(tag)",
                locale: prefix.hasPrefix("b") ? "en-GB" : english ? "en-US" : "unknown",
                lang: prefix.hasPrefix("b") ? "en-gb" : "en-us",
                group: prefix.hasPrefix("b") ? "British English" : english ? "American English" : "Other",
                gender: prefix.count > 1 && prefix.hasSuffix("f") ? "female" : "male",
                served: english,
                unavailableReason: english ? nil : "No catalog entry; language support unverified.")
        }
    }

    // MARK: - Installed state (read from the real archive)

    /// Raw voice ids actually present in `voices-v1.0.bin`, or nil if the archive
    /// can't be read. nil means "unknown" and is treated as installed — a
    /// catalog entry must never be hidden just because the probe failed.
    static let installedIDs: Set<String>? = {
        guard let names = ZipDirectory.entryNames(at: Paths.kokoroVoicesArchive) else {
            Diagnostics.log("voices: cannot read archive \(Paths.kokoroVoicesArchive)", to: Services.logPath)
            return nil
        }
        return Set(names.filter { $0.hasSuffix(".npy") }.map { String($0.dropLast(4)) })
    }()

    static func isInstalled(_ id: String) -> Bool {
        guard let installed = installedIDs else { return true }
        return installed.contains(id)
    }

    // MARK: - Queries

    /// Every catalog entry, including ones this build won't speak.
    static var all: [KokoroVoice] { file.voices }

    /// Voices that are both catalogued as served AND present in the archive —
    /// i.e. the ones the picker offers and `/tts` will actually synthesize.
    static var available: [KokoroVoice] { file.voices.filter { $0.served && isInstalled($0.id) } }

    /// Available voices grouped for display, in catalog order (American English,
    /// British English, then other locales).
    static var availableGroups: [(name: String, voices: [KokoroVoice])] {
        var order: [String] = []
        var buckets: [String: [KokoroVoice]] = [:]
        for voice in available {
            if buckets[voice.group] == nil { order.append(voice.group) }
            buckets[voice.group, default: []].append(voice)
        }
        return order.map { (name: $0, voices: buckets[$0] ?? []) }
    }

    /// The catalog's default friendly name, used only when a caller omits the
    /// voice entirely. Falls back to the first available voice if the catalog's
    /// declared default isn't servable.
    static var defaultName: String {
        if case .resolved(let voice) = lookup(file.defaultVoice) { return voice.name }
        return available.first?.name ?? file.defaultVoice
    }

    static var defaultVoice: KokoroVoice? {
        if case .resolved(let voice) = lookup(file.defaultVoice) { return voice }
        return available.first
    }

    // MARK: - Resolution

    /// Strict resolution. An empty/nil request takes the configured default; an
    /// explicit request resolves by friendly name or raw id (case-insensitively)
    /// and NEVER falls back to another voice.
    static func resolve(_ requested: String?) -> Resolution {
        let wanted = (requested ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else {
            guard let fallback = defaultVoice else { return .unknown("") }
            return .resolved(fallback)
        }
        return lookup(wanted)
    }

    private static func lookup(_ wanted: String) -> Resolution {
        let key = wanted.lowercased()
        let match = file.voices.first { $0.name.lowercased() == key }
            ?? file.voices.first { $0.id.lowercased() == key }
        guard let voice = match else { return .unknown(wanted) }
        guard voice.served else {
            return .unavailable(voice, reason: voice.unavailableReason
                ?? "\(voice.locale) is not served by this build.")
        }
        guard isInstalled(voice.id) else {
            return .unavailable(voice, reason: "Not present in the installed voice archive.")
        }
        return .resolved(voice)
    }

    /// Friendly names a caller can pick from — used in error payloads so an
    /// unknown voice tells the client what it could have asked for.
    static var availableNames: [String] { available.map(\.name) }
}

// MARK: - Minimal zip directory reader

/// Lists member names in a zip archive without unzipping it. `voices-v1.0.bin`
/// is a numpy `.npz`, which is a plain zip of `<voice>.npy` members — reading its
/// central directory is how we know what is REALLY installed rather than
/// trusting the catalog file. Only the central directory is read (a few KB),
/// never the 28 MB of payload.
enum ZipDirectory {
    private static let endOfCentralDirectorySignature: UInt32 = 0x0605_4b50
    private static let centralFileHeaderSignature: UInt32 = 0x0201_4b50

    static func entryNames(at path: String) -> [String]? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 22 else { return nil }

        // The end-of-central-directory record sits in the last 22 bytes plus an
        // optional comment of up to 64 KB — scan that tail backwards for it.
        let tailLength = Int(min(size, 22 + 65_535))
        try? handle.seek(toOffset: size - UInt64(tailLength))
        guard let tail = try? handle.read(upToCount: tailLength), tail.count == tailLength
        else { return nil }
        let bytes = [UInt8](tail)

        var eocd = -1
        var i = bytes.count - 22
        while i >= 0 {
            if read32(bytes, i) == endOfCentralDirectorySignature { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { return nil }

        let entryCount = Int(read16(bytes, eocd + 10))
        let directorySize = Int(read32(bytes, eocd + 12))
        let directoryOffset = UInt64(read32(bytes, eocd + 16))
        guard entryCount > 0, directorySize > 0, directoryOffset < size else { return nil }

        try? handle.seek(toOffset: directoryOffset)
        guard let dirData = try? handle.read(upToCount: directorySize),
              dirData.count == directorySize else { return nil }
        let dir = [UInt8](dirData)

        var names: [String] = []
        var cursor = 0
        for _ in 0..<entryCount {
            guard cursor + 46 <= dir.count,
                  read32(dir, cursor) == centralFileHeaderSignature else { break }
            let nameLength = Int(read16(dir, cursor + 28))
            let extraLength = Int(read16(dir, cursor + 30))
            let commentLength = Int(read16(dir, cursor + 32))
            let nameStart = cursor + 46
            guard nameStart + nameLength <= dir.count else { break }
            if let name = String(bytes: dir[nameStart..<(nameStart + nameLength)], encoding: .utf8) {
                names.append(name)
            }
            cursor = nameStart + nameLength + extraLength + commentLength
        }
        return names.isEmpty ? nil : names
    }

    private static func read16(_ b: [UInt8], _ i: Int) -> UInt16 {
        guard i + 1 < b.count else { return 0 }
        return UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
    }

    private static func read32(_ b: [UInt8], _ i: Int) -> UInt32 {
        guard i + 3 < b.count else { return 0 }
        return UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }
}
