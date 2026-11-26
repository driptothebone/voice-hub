import Foundation
import VoiceHubControl

/// Where the command writes. Results go to stdout; progress, notes and
/// human-mode errors go to stderr. Tests record both.
public protocol CLIConsole: AnyObject {
    func writeOut(_ text: String)
    func writeErr(_ text: String)
    var stdinIsTerminal: Bool { get }
    var stderrIsTerminal: Bool { get }
    /// One line typed by the user, without the newline; nil at end of input.
    func readLine() -> String?
}

public final class StandardConsole: CLIConsole {
    public init() {}
    public func writeOut(_ text: String) { FileHandle.standardOutput.write(Data(text.utf8)) }
    public func writeErr(_ text: String) { FileHandle.standardError.write(Data(text.utf8)) }
    public var stdinIsTerminal: Bool { isatty(STDIN_FILENO) != 0 }
    public var stderrIsTerminal: Bool { isatty(STDERR_FILENO) != 0 }
    public func readLine() -> String? { Swift.readLine() }
}

/// What a finished command prints: `result` is the JSON object for --json,
/// `stdout`/`stderr` the human text.
struct CLIOutcome {
    var result: JSONValue
    var stdout: String
    var stderr: String = ""
    var exit: CLIExitCode = .ok
}

enum CLIJSON {
    /// `{"ok":true, ...result fields}`.
    static func success(_ result: JSONValue) -> String {
        var object = result.objectValue ?? ["result": result]
        object["ok"] = true
        return JSONValue.object(object).encodedString()
    }

    /// `{"ok":false,"error":{"code","message","hint"}}`.
    static func failure(_ error: ControlError) -> String {
        JSONValue.object(["ok": false, "error": error.json]).encodedString()
    }
}

/// Progress for long operations. With --json every update is a JSON line
/// `{"event":"progress",...}` on stdout; otherwise a single updating line on
/// a terminal's stderr, or one line about every 10% when stderr is a file.
final class ProgressPrinter {
    private let console: CLIConsole
    private let json: Bool
    private var lineOpen = false
    private var lastBucket = -1
    private var lastLine: String?
    private var lastJSONStep: Int?
    private var lastPhase: String?
    private var lastState: String?

    init(console: CLIConsole, json: Bool) {
        self.console = console
        self.json = json
    }

    /// A byte-count update: `data` carries `bytes` and `total`. The app may
    /// send thousands; JSON lines go out when the whole percent changes (or
    /// every 10 MB without a total), the terminal line when its text changes.
    /// A new `phase` (a repair checks the file, then downloads it from 0) or a
    /// count that goes back starts the throttling over, so it keeps printing.
    func bytes(_ label: String, _ data: JSONValue) {
        let done = data["bytes"]?.intValue ?? 0
        let total = data["total"]?.intValue ?? 0
        let percent = total > 0 ? min(100, Int(Double(done) * 100 / Double(total))) : nil
        let phase = data["phase"]?.stringValue
        if phase != lastPhase {
            lastPhase = phase
            lastJSONStep = nil
            lastBucket = -1
        }
        if json {
            let step = percent ?? done / 10_000_000
            guard step != lastJSONStep else { return }
            lastJSONStep = step
            emit(data)
            return
        }
        let line: String
        let bucket: Int
        if let percent {
            line = "\(label): \(percent)% (\(ByteFormat.string(done)) of \(ByteFormat.string(total)))"
            bucket = percent / 10
        } else {
            line = "\(label): \(ByteFormat.string(done))"
            bucket = done / 100_000_000
        }
        if bucket < lastBucket { lastBucket = -1 }
        if console.stderrIsTerminal {
            guard line != lastLine else { return }
            lastLine = line
            console.writeErr("\r\(line)\u{1B}[K")
            lineOpen = true
        } else if bucket > lastBucket {
            console.writeErr(line + "\n")
            lastBucket = bucket
        }
    }

    /// A state change such as "queued" → "running"; repeated states are
    /// printed once.
    func state(_ text: String, _ data: JSONValue) {
        let key = data.encodedString()
        guard key != lastState else { return }
        lastState = key
        if json { emit(data); return }
        endLine()
        console.writeErr(text + "\n")
    }

    /// A human-only note on stderr ("Transcribing…"); nothing with --json.
    func note(_ text: String) {
        guard !json else { return }
        endLine()
        console.writeErr(text + "\n")
    }

    /// Ends an open terminal line before the result or an error is printed.
    func endLine() {
        if lineOpen { console.writeErr("\n"); lineOpen = false }
    }

    private func emit(_ data: JSONValue) {
        var object = data.objectValue ?? ["data": data]
        object["event"] = "progress"
        console.writeOut(JSONValue.object(object).encodedString() + "\n")
    }
}

/// Decimal sizes the way the app shows them ("3.1 GB").
enum ByteFormat {
    static func string(_ bytes: Int) -> String {
        if bytes < 1000 { return bytes == 1 ? "1 byte" : "\(bytes) bytes" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(bytes) / 1000
        var unit = 0
        while value >= 999.95, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        let number = value < 9.95 ? String(format: "%.1f", value) : String(format: "%.0f", value)
        return "\(number) \(units[unit])"
    }
}

/// ISO-8601 UTC on the wire; local "2026-10-03 20:00" in human output.
public enum CLITime {
    public static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    static func parse(_ text: String?) -> Date? {
        guard let text else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    /// Local wall-clock time, or `fallback` when the value is null.
    static func local(_ value: JSONValue?, _ timeZone: TimeZone, seconds: Bool = false, fallback: String = "never") -> String {
        guard let text = value?.stringValue else { return fallback }
        guard let date = parse(text) else { return text }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = seconds ? "yyyy-MM-dd HH:mm:ss" : "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
