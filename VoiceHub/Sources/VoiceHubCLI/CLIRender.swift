import Foundation
import VoiceHubControl

/// Human-readable output for each command's result (the same JSON that
/// `--json` prints). Tolerant: a missing field prints as "unknown" rather
/// than failing, so an app slightly newer or older than the command works.
enum CLIRender {
    // MARK: Helpers

    /// A setting or field value as a person would type it.
    static func value(_ value: JSONValue?) -> String {
        switch value {
        case nil, .null?: return "none"
        case .bool(let flag)?: return flag ? "on" : "off"
        case .number(let number)?:
            if let whole = value?.intValue { return String(whole) }
            return String(number)
        case .string(let text)?: return text
        case .array(let items)?: return items.map { CLIRender.value($0) }.joined(separator: ", ")
        case .object(let object)?:
            if let display = object["display"]?.stringValue { return display }
            return JSONValue.object(object).encodedString()
        }
    }

    static func count(_ number: Int, _ singular: String, _ plural: String) -> String {
        "\(number) \(number == 1 ? singular : plural)"
    }

    static func engineTitle(_ engine: String?) -> String {
        switch engine {
        case "whisper": return "Whisper"
        case "kokoro": return "Kokoro"
        case "piper": return "Piper"
        default: return engine ?? "The engine"
        }
    }

    static func preview(_ text: String, limit: Int = 60) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
    }

    // MARK: Use

    static func status(_ r: JSONValue) -> String {
        let app = r["app"]
        var head = "Voice Hub \(app?["version"]?.stringValue ?? "version unavailable") (build \(app?["build"]?.stringValue ?? "unavailable"))"
        if let pid = app?["pid"]?.intValue { head += ", process \(pid)" }
        var lines = [head]
        for (name, title) in [("whisper", "Whisper"), ("kokoro", "Kokoro"), ("piper", "Piper")] {
            let engine = r["engines"]?[name]
            var text: String
            if engine?["ready"]?.boolValue == true { text = "ready" }
            else if engine?["enabled"]?.boolValue == false { text = "off" }
            else if engine?["ready"]?.boolValue == false { text = "unavailable" }
            else { text = "unavailable (not reported)" }
            if let model = engine?["model"]?.stringValue {
                text += engine?["model_installed"]?.boolValue == false
                    ? " (model \(model) not downloaded)" : " (model \(model))"
            }
            if let voice = engine?["voice"]?.stringValue { text += " (voice \(voice))" }
            lines.append("\(title): \(text)")
        }
        // No dictation shortcut on Linux: its `dictation` has no `shortcut` key.
        if let dictation = r["dictation"], dictation != .null, dictation.objectValue?["shortcut"] != nil {
            var text = "Dictation: \(dictation["state"]?.stringValue ?? "unknown")"
            var counts: [String] = []
            for (key, label) in [("queued", "queued"), ("held", "held"), ("failed", "failed")] {
                if let number = dictation[key]?.intValue, number > 0 { counts.append("\(number) \(label)") }
            }
            if !counts.isEmpty { text += " (\(counts.joined(separator: ", ")))" }
            if let shortcut = dictation["shortcut"]?.stringValue {
                text += ", shortcut \(shortcut)"
                if dictation["shortcut_registered"]?.boolValue == false { text += " (not registered)" }
            } else if dictation["shortcut"] != nil {
                text += ", no shortcut"
            }
            lines.append(text)
        }
        if let playback = r["playback"]?.stringValue { lines.append("Playback: \(playback)") }
        if let network = r["network"], network != .null { lines.append(apiLine(network)) }
        return lines.joined(separator: "\n")
    }

    static func voices(_ r: JSONValue) -> String {
        let list = r["voices"]?.arrayValue ?? []
        if list.isEmpty {
            return r["engine"]?.stringValue == "piper"
                ? "No Piper voices available. Check: voice-hub models list"
                : "No voices available. Check: voice-hub models list"
        }
        let defaultName = r["default"]?.stringValue
        return list.compactMap { voice -> String? in
            guard let name = voice["name"]?.stringValue else { return nil }
            let id = voice["id"]?.stringValue ?? ""
            if name == id { return name }
            return "\(name) (\(id))\(name == defaultName ? " [default]" : "")"
        }.joined(separator: "\n")
    }

    static func languages(_ r: JSONValue) -> String {
        var lines = ["Dictation languages:"]
        for entry in r["dictation"]?.arrayValue ?? [] {
            lines.append("  \(entry["code"]?.stringValue ?? "?")  \(entry["name"]?.stringValue ?? "")")
        }
        lines.append("Speech voices by language:")
        for entry in r["speech"]?.arrayValue ?? [] {
            let voices = entry["voices"]?.intValue.map { " (\(count($0, "voice", "voices")))" } ?? ""
            lines.append("  \(entry["locale"]?.stringValue ?? "?")  \(entry["name"]?.stringValue ?? "")\(voices)")
        }
        return lines.joined(separator: "\n")
    }

    static func storage(_ r: JSONValue) -> String {
        let size = r["size"]?.stringValue ?? r["bytes"]?.intValue.map { "\($0) bytes" } ?? "an unknown amount"
        return "Voice Hub's own files use \(size) (transcript history and app support, excluding models)."
    }

    static func updateCheck(_ r: JSONValue) -> String {
        let current = r["current"]?.stringValue
        switch r["outcome"]?.stringValue {
        case "up_to_date":
            return current.map { "Voice Hub \($0) is up to date." } ?? "Voice Hub is up to date."
        case "update_available":
            var text = "Version \(r["latest"]?.stringValue ?? "?") is available"
            if let current { text += " (you have \(current))" }
            text += "."
            if let page = r["page"]?.stringValue { text += "\nDownload page: \(page)" }
            return text
        default:
            return r["message"]?.stringValue ?? "Update check: \(r["outcome"]?.stringValue ?? "unknown")."
        }
    }

    static func speak(_ r: JSONValue) -> String {
        if r["played"]?.boolValue == true { return "" }
        var text = "Speaking with \(engineTitle(r["engine"]?.stringValue))"
        if let voice = r["voice"]?.stringValue { text += ", voice \(voice)" }
        return text + "."
    }

    static func playbackPause(_ r: JSONValue) -> String {
        switch r["state"]?.stringValue {
        case "paused": return "Read-aloud paused. Run the same command to resume."
        case "playing": return "Read-aloud resumed."
        default: return "Nothing is being read aloud."
        }
    }

    // MARK: Dictation, history, jobs

    static func dictationState(_ r: JSONValue) -> String {
        switch r["state"]?.stringValue {
        case "recording": return "Recording. Stop with: voice-hub dictation stop"
        case "queued":
            let job = r["job_id"]?.stringValue.map { " (job \($0))" } ?? ""
            return "Recording stopped. Transcribing\(job)."
        default: return "Dictation: \(r["state"]?.stringValue ?? "unknown")."
        }
    }

    /// `dictation stop --wait`: the transcript on stdout, the delivery on stderr.
    static func dictationResult(_ r: JSONValue) -> (stdout: String, stderr: String) {
        let text = r["text"]?.stringValue ?? ""
        switch r["delivery"]?.stringValue {
        case "no_speech": return ("", "No speech was detected.")
        case "inserted": return (text, "Inserted into the app in front.")
        case "pasted": return (text, "Pasted into the app in front.")
        case "copied": return (text, "Copied to the clipboard.")
        case "held": return (text, "Held: insert it with voice-hub jobs insert \(r["job_id"]?.stringValue ?? "<id>").")
        default: return (text, "")
        }
    }

    static func cancelled(_ r: JSONValue) -> String {
        let number = r["cancelled"]?.intValue ?? 0
        switch number {
        case 0: return "There was nothing to cancel."
        case 1: return "Cancelled 1 recording or queued dictation."
        default: return "Cancelled \(number) recordings and queued dictations."
        }
    }

    /// `dictation insert-last` and `jobs insert`.
    static func insertOutcome(_ r: JSONValue) -> String {
        let target = r["target"]?.stringValue ?? "the app in front"
        let reason = r["reason"]?.stringValue
        switch r["outcome"]?.stringValue {
        case "inserted": return "Inserted into \(target)."
        case "pasted": return "Pasted into \(target)."
        case "copied": return "Copied to the clipboard\(reason.map { ": \($0)" } ?? ".")"
        case "held":
            return "Not inserted: \(reason ?? "the target could not be confirmed"). The transcript is kept; try again when the right text field has focus."
        default: return "Delivery: \(r["outcome"]?.stringValue ?? "unknown")."
        }
    }

    static func history(_ r: JSONValue, full: Bool, timeZone: TimeZone) -> String {
        let entries = r["entries"]?.arrayValue ?? []
        if entries.isEmpty { return "No transcripts yet." }
        return entries.map { entry in
            let index = entry["index"]?.intValue.map(String.init) ?? "?"
            let date = CLITime.local(entry["date"], timeZone, fallback: "unknown date")
            let text = entry["text"]?.stringValue ?? ""
            if full {
                let chars = entry["chars"]?.intValue ?? text.count
                return "\(index)  \(date)  (\(count(chars, "character", "characters")))\n\(text)"
            }
            return "\(index)  \(date)  \(preview(text))"
        }.joined(separator: full ? "\n\n" : "\n")
    }

    static func copied(_ r: JSONValue) -> String {
        "Copied the transcript (\(count(r["chars"]?.intValue ?? 0, "character", "characters"))) to the clipboard."
    }

    static func historyCleared(_ r: JSONValue) -> String {
        let number = r["cleared"]?.intValue ?? 0
        return number == 0 ? "There were no transcripts to delete." : "Deleted \(count(number, "transcript", "transcripts"))."
    }

    static func jobs(_ r: JSONValue, timeZone: TimeZone) -> String {
        let jobs = r["jobs"]?.arrayValue ?? []
        if jobs.isEmpty { return "No dictation jobs." }
        return jobs.map { job in
            var line = "\(job["id"]?.stringValue ?? "?")  \(job["state"]?.stringValue ?? "unknown")  \(CLITime.local(job["created_at"], timeZone, fallback: "unknown date"))"
            if let target = job["target"]?.stringValue { line += "  for \(target)" }
            if job["needs_insert"]?.boolValue == true { line += "  needs Insert" }
            if job["retryable"]?.boolValue == true { line += "  can retry" }
            if let error = job["error"]?.stringValue { line += "  error: \(error)" }
            return line
        }.joined(separator: "\n")
    }

    static func jobRetried(_ r: JSONValue) -> String {
        let job = r["job"]
        if r["saved_to_history"]?.boolValue == true {
            return "Saved the transcript of job \(job?["id"]?.stringValue ?? "") to history."
        }
        return "Retrying job \(job?["id"]?.stringValue ?? "") (\(job?["state"]?.stringValue ?? "queued"))."
    }

    // MARK: Models

    static func models(_ r: JSONValue) -> String {
        let models = r["models"]?.arrayValue ?? []
        if models.isEmpty { return "No models reported." }
        let width = (models.compactMap { $0["id"]?.stringValue?.count }.max() ?? 0) + 2
        var lines = models.map { model -> String in
            let id = model["id"]?.stringValue ?? "?"
            var words: [String] = []
            if model["installed"]?.boolValue == true {
                words.append(model["bundled"]?.boolValue == true ? "bundled" : "installed")
                switch model["verified"] {
                case .bool(true)?: words.append("verified")
                case .bool(false)?: words.append("not verified (run voice-hub models verify \(id))")
                default: if model["bundled"]?.boolValue != true { words.append("not checked yet") }
                }
            } else {
                words.append(model["downloadable"]?.boolValue == true ? "not downloaded" : "not installed")
            }
            if let bytes = model["size_on_disk"]?.intValue ?? model["bytes"]?.intValue { words.append(ByteFormat.string(bytes)) }
            if model["selected"]?.boolValue == true { words.append("selected") }
            if model["default"]?.boolValue == true { words.append("default") }
            if model["optional"]?.boolValue == true { words.append("optional") }
            if let voices = model["voices"]?.arrayValue, !voices.isEmpty { words.append("voices: \(value(.array(voices)))") }
            let title = model["title"]?.stringValue ?? id
            return id.padding(toLength: width, withPad: " ", startingAt: 0) + "\(title): " + words.joined(separator: ", ")
        }
        let install = r["install"]
        if install?["running"]?.boolValue == true {
            let doing = install?["phase"]?.stringValue == "verify" ? "Check in progress" : "Download in progress"
            var line = "\(doing): \(install?["model"]?.stringValue ?? "a model")"
            if let done = install?["bytes"]?.intValue, let total = install?["total"]?.intValue, total > 0 {
                line += " \(min(100, done * 100 / total))% (\(ByteFormat.string(done)) of \(ByteFormat.string(total)))"
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    static func modelInstalled(_ r: JSONValue, repair: Bool) -> String {
        let model = r["model"]?.stringValue ?? "The model"
        if r["outcome"]?.stringValue == "verified_existing" {
            return repair ? "\(model) is intact; nothing needed repairing." : "\(model) is already downloaded and verified."
        }
        return repair ? "Repaired \(model); it is downloaded and verified." : "Downloaded and verified \(model)."
    }

    /// One file: its SHA-256. Several files (Kokoro's model and voices): the
    /// app sends `sha256: null` and one digest per file in `assets`.
    static func modelVerified(_ r: JSONValue) -> String {
        let model = r["model"]?.stringValue ?? "The model"
        if let sha = r["sha256"]?.stringValue { return "\(model) is intact (SHA-256 \(sha))." }
        let files = (r["assets"]?.arrayValue ?? []).compactMap { asset -> String? in
            guard let id = asset["id"]?.stringValue, let sha = asset["sha256"]?.stringValue else { return nil }
            return "  \(id): SHA-256 \(sha)"
        }
        if files.isEmpty { return "\(model) is intact." }
        return (["\(model) is intact (\(count(files.count, "file", "files")) checked):"] + files).joined(separator: "\n")
    }

    static func modelCancelled(_ r: JSONValue) -> String {
        "Cancelled the \(r["operation"]?.stringValue ?? "model task") of \(r["model"]?.stringValue ?? "the model")."
    }

    static func modelRemoved(_ r: JSONValue) -> String {
        var text = "Removed \(r["model"]?.stringValue ?? "the model")"
        if let freed = r["freed_bytes"]?.intValue { text += " and freed \(ByteFormat.string(freed))" }
        text += "."
        if let selection = r["selection"]?.stringValue { text += " Speech to text uses \(selection)." }
        return text
    }

    static func engineEnabled(_ r: JSONValue) -> String {
        "\(engineTitle(r["engine"]?.stringValue)) is \(r["enabled"]?.boolValue == true ? "on" : "off")."
    }

    // MARK: Settings and audio

    static func range(_ setting: JSONValue, compact: Bool) -> String? {
        if let allowed = setting["allowed"]?.arrayValue, !allowed.isEmpty {
            if compact, allowed.count > 8 { return "\(allowed.count) choices" }
            return allowed.map { value($0) }.joined(separator: ", ")
        }
        if setting["min"]?.doubleValue != nil || setting["max"]?.doubleValue != nil {
            return "\(value(setting["min"])) to \(value(setting["max"]))"
        }
        return nil
    }

    static func settings(_ r: JSONValue) -> String {
        var lines: [String] = []
        var section: String?
        for setting in r["settings"]?.arrayValue ?? [] {
            let name = setting["section"]?.stringValue ?? "Other"
            if name != section {
                if section != nil { lines.append("") }
                lines.append(name)
                section = name
            }
            var line = "  \(setting["key"]?.stringValue ?? "?") = \(value(setting["value"]))"
            if let range = range(setting, compact: true) { line += "  (\(range))" }
            if setting["applies"]?.stringValue == "relaunch" { line += "  [after relaunch]" }
            lines.append(line)
        }
        return lines.isEmpty ? "No settings reported." : lines.joined(separator: "\n")
    }

    static func setting(_ setting: JSONValue) -> String {
        var lines = ["\(setting["key"]?.stringValue ?? "?") = \(value(setting["value"]))"]
        let title = setting["title"]?.stringValue ?? ""
        if let description = setting["description"]?.stringValue, !description.isEmpty {
            lines.append(title.isEmpty ? description : "\(title): \(description)")
        } else if !title.isEmpty {
            lines.append(title)
        }
        if let range = range(setting, compact: false) { lines.append("Allowed: \(range)") }
        if let fallback = setting["default"], fallback != .null { lines.append("Default: \(value(fallback))") }
        if setting["applies"]?.stringValue == "relaunch" { lines.append("Takes effect after Voice Hub restarts.") }
        if let warning = setting["warning"]?.stringValue, !warning.isEmpty { lines.append(warning) }
        return lines.joined(separator: "\n")
    }

    static func settingChanged(_ r: JSONValue) -> String {
        let setting = r["setting"]
        let key = setting?["key"]?.stringValue ?? "The setting"
        var text = r["changed"]?.boolValue == false
            ? "\(key) was already \(value(setting?["value"]))."
            : "\(key) is now \(value(setting?["value"]))."
        if setting?["applies"]?.stringValue == "relaunch" { text += " It takes effect after Voice Hub restarts." }
        // A shortcut cleared while a keyboard kept the special key's mapping (#19).
        if let warning = setting?["warning"]?.stringValue, !warning.isEmpty { text += "\n" + warning }
        return text
    }

    /// Each device with its uid (what `settings set audio.microphone` takes
    /// when two devices share a name), and what Voice Hub uses when that is
    /// not a connected device: the automatic choice, or a saved device that
    /// is unplugged.
    static func audioDevices(_ r: JSONValue) -> String {
        func section(_ title: String, _ devices: [JSONValue], chosen: String?, automatic: String,
                     automaticText: String) -> [String] {
            var lines = ["\(title):"]
            if devices.isEmpty { lines.append("  none found") }
            for device in devices {
                var marks: [String] = []
                if device["selected"]?.boolValue == true { marks.append("used by Voice Hub") }
                if device["default"]?.boolValue == true { marks.append("system default") }
                var line = "  \(device["name"]?.stringValue ?? "?")"
                if let uid = device["uid"]?.stringValue { line += "  [uid \(uid)]" }
                if !marks.isEmpty { line += "  (\(marks.joined(separator: ", ")))" }
                lines.append(line)
            }
            if chosen == automatic {
                lines.append("  Voice Hub uses: \(automaticText)")
            } else if let chosen, !devices.contains(where: { $0["selected"]?.boolValue == true }) {
                lines.append("  Voice Hub uses: saved device \(chosen), which is not connected")
            }
            return lines
        }
        return (section("Microphones", r["inputs"]?.arrayValue ?? [], chosen: r["microphone"]?.stringValue,
                        automatic: "automatic", automaticText: "automatic (the system default microphone)")
                + section("Speakers", r["outputs"]?.arrayValue ?? [], chosen: r["speaker"]?.stringValue,
                          automatic: "system", automaticText: "the system default speaker")).joined(separator: "\n")
    }

    // MARK: Network and keys

    static func apiLine(_ network: JSONValue) -> String {
        let api = network["api"]
        guard api?["enabled"]?.boolValue == true else { return "Local API: off" }
        var text = "Local API: on, \(api?["state"]?.stringValue ?? "unknown")"
        if let address = api?["address"]?.stringValue { text += " at \(address)" }
        if let error = api?["error"]?.stringValue { text += " (\(error))" }
        return text
    }

    /// "open" only when the JSON says `open: true`. While the listener is
    /// still (re)starting after a change, a switch that will open reads
    /// "opening: listener starting" instead.
    static func networkStatus(_ r: JSONValue, timeZone: TimeZone = .current) -> String {
        var lines: [String] = []
        // Issue #80: who this server is (older servers report no `server`).
        if let server = r["server"]?.objectValue {
            var text = "This server: \(server["name"]?.stringValue ?? "unnamed")"
            if let id = server["id"]?.stringValue { text += " (id \(id.prefix(8))…)" } else { text += " (no server ID)" }
            if let port = r["port"]?.intValue { text += ", port \(port)" }
            lines.append(text)
        }
        lines.append(apiLine(r))
        let api = r["api"]
        let listener = api?["state"]?.stringValue ?? "unknown"
        let opening = api?["enabled"]?.boolValue == true && listener != "ready" && listener != "failed"
        if r["loopback"]?["open"]?.boolValue == false {
            if opening {
                lines.append("\(CLIPlatform.thisMachineTitle): opening: listener \(listener)")
            } else {
                lines.append(api?["enabled"]?.boolValue == true && listener == "failed"
                             ? "\(CLIPlatform.thisMachineTitle): closed: the listener failed" : "\(CLIPlatform.thisMachineTitle): closed")
            }
        } else {
            lines.append(r["require_key_local"]?.boolValue == true ? "\(CLIPlatform.thisMachineTitle): open, a key is required" : "\(CLIPlatform.thisMachineTitle): open, no key needed")
        }
        for (key, title) in [("lan", "Local network"), ("tailscale", "Tailscale")] {
            let entry = r[key]
            let text: String
            switch entry?["reason"]?.stringValue {
            case "open":
                if entry?["open"]?.boolValue == true {
                    let addresses = entry?["addresses"]?.arrayValue?.compactMap(\.stringValue) ?? []
                    text = addresses.isEmpty ? "open" : "open (\(addresses.joined(separator: ", ")))"
                } else {
                    text = "opening: listener \(listener)"
                }
            case "switch_off": text = "off"
            case "api_off": text = "closed: the local API is off"
            case "no_keys": text = "closed: no device is paired yet (voice-hub --yes pair <name>)"
            case "failed": text = "closed: the listener failed"
            default: text = entry?["open"]?.boolValue == true ? "open" : (entry?["switch"]?.boolValue == true ? "closed" : "off")
            }
            var line = "\(title): \(text)"
            if let name = entry?["dns_name"]?.stringValue { line += ", MagicDNS \(name)" }
            lines.append(line)
        }
        if let port = r["port"]?.intValue { lines.append("Port: \(port)") }
        // #96: Bonjour. Nothing is said while it is simply off (the Local network line says why).
        switch r["discovery"]?.stringValue {
        case "on"?: lines.append("Found on the network: yes (Bonjour, _voicehub._tcp)")
        case "unavailable"?:
            lines.append("Found on the network: no, avahi-publish-service is missing or failed (sudo apt install avahi-utils)")
        default: break
        }
        if let reach = reachLine(r) { lines.append("Reach: \(reach)") }
        if let pairing = r["pairing"]?.objectValue {
            lines.append("Pairing: a code for \(pairing["client"]?.stringValue ?? "?") is waiting until \(CLITime.local(pairing["expires_at"], timeZone, fallback: "?"))")
        }
        if let keys = r["keys"], keys != .null {
            lines.append("API keys: \(keys["active"]?.intValue ?? 0) active, \(keys["total"]?.intValue ?? 0) in total")
        }
        if let devices = r["devices"]?.arrayValue {
            if devices.isEmpty {
                lines.append("Paired devices: none yet. Pair one with: voice-hub --yes pair <name>")
            } else {
                lines.append("Paired devices (keys):")
                for device in devices { lines.append("  " + deviceLine(device, timeZone: timeZone)) }
                lines.append("Revoke one: voice-hub keys revoke <name> --yes")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// One sentence on who can reach this server and what stops them (#96).
    /// Nil for an older server that reports no `devices`.
    static func reachLine(_ r: JSONValue) -> String? {
        guard r["devices"] != nil, let port = r["port"]?.intValue else { return nil }
        // What each switched-on network is doing now: only a network whose
        // listener is open (`open: true`) can be reached; a switch alone says
        // nothing about that.
        enum State { case open, starting, failed, noKeys, apiOff }
        var networks: [(name: String, state: State)] = []
        for (key, name) in [("lan", "local network"), ("tailscale", "tailnet")] {
            guard let entry = r[key], entry["switch"]?.boolValue == true else { continue }
            switch entry["reason"]?.stringValue {
            case "api_off": networks.append((name, .apiOff))
            case "no_keys": networks.append((name, .noKeys))
            case "failed": networks.append((name, .failed))
            default: networks.append((name, entry["open"]?.boolValue == true ? .open : .starting))
            }
        }
        guard !networks.isEmpty else {
            return "Only \(CLIPlatform.thisMachine) can reach Voice Hub. To let other devices in: voice-hub --yes network lan on (or tailscale on)."
        }
        if networks.contains(where: { $0.state == .apiOff }) { return "Closed: the local API is off (voice-hub --yes network api on)." }
        let open = networks.filter { $0.state == .open }.map(\.name)
        guard !open.isEmpty else {
            if networks.allSatisfy({ $0.state == .noKeys }) { return "Closed until a device is paired: voice-hub --yes pair <name>." }
            if networks.contains(where: { $0.state == .failed }) {
                return "Closed: the listener failed, so no other device can reach port \(port) yet (see the lines above)."
            }
            return "Opening: the listener is still starting, so no other device can reach port \(port) yet."
        }
        let devices = "Any device on your \(open.joined(separator: " or "))"
        var line: String
        if r["pairing"]?.objectValue != nil, (r["devices"]?.arrayValue ?? []).isEmpty {
            line = "\(devices) can reach port \(port) while the pairing code waits. Only the code's device can pair."
        } else {
            line = "\(devices) can reach port \(port). Only paired devices can use speech."
        }
        // A switched-on network that is not open says why, so it isn't read as reachable.
        for (name, state) in networks where state != .open {
            switch state {
            case .failed: line += " The \(name) is closed: its listener failed."
            case .noKeys: line += " The \(name) is closed until a device is paired."
            default: line += " The \(name) isn't open yet: its listener is still starting."
            }
        }
        return line
    }

    /// One `devices` row: name, what it may do, when and over what it was last used.
    static func deviceLine(_ device: JSONValue, timeZone: TimeZone) -> String {
        let scopes = device["scopes"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let allowed = scopes.map { $0 == "stt" ? "speech-to-text" : $0 == "tts" ? "read-aloud" : $0 }
        var line = "\(device["name"]?.stringValue ?? "?")  \(allowed.isEmpty ? "nothing" : allowed.joined(separator: ", "))"
        if device["last_used_at"]?.stringValue == nil {
            line += "  never used"
        } else {
            line += "  last used \(CLITime.local(device["last_used_at"], timeZone))"
            switch device["last_client"]?.stringValue {
            case "lan": line += " over Local network"
            case "tailscale": line += " over Tailscale"
            case "loopback": line += " on \(CLIPlatform.thisMachine)"
            default: break
            }
        }
        return line
    }

    static func accessLog(_ r: JSONValue, timeZone: TimeZone) -> String {
        let entries = r["entries"]?.arrayValue ?? []
        if entries.isEmpty { return "No API requests logged yet." }
        return entries.map { entry in
            // How it was let in or why it was refused, plus the key's name
            // when one was sent: "key phone", "revoked_key (key phone)",
            // "local (key phone)" (a same-Mac request that also sent a key).
            let auth = entry["auth"]?.stringValue
            let who: String
            switch (auth, entry["key"]?.stringValue) {
            case ("key"?, let key?), (nil, let key?): who = "key \(key)"
            case (let auth?, let key?): who = "\(auth) (key \(key))"
            case (let auth?, nil): who = auth
            case (nil, nil): who = "-"
            }
            let network = entry["network"]?.stringValue.map { " (\($0))" } ?? ""
            let duration = entry["duration_ms"]?.intValue.map { "  \($0) ms" } ?? ""
            return "\(CLITime.local(entry["time"], timeZone, seconds: true, fallback: "?"))  \(entry["method"]?.stringValue ?? "?") \(entry["route"]?.stringValue ?? "?")  \(value(entry["status"]))  \(entry["client_ip"]?.stringValue ?? "?")\(network)  \(who)\(duration)"
        }.joined(separator: "\n")
    }

    static func keyLine(_ key: JSONValue, timeZone: TimeZone) -> String {
        var line = "\(key["name"]?.stringValue ?? "?")  id \(key["id"]?.stringValue ?? "?")  scopes \(value(key["scopes"]))  \(key["status"]?.stringValue ?? "unknown")"
        line += "  created \(CLITime.local(key["created_at"], timeZone, fallback: "unknown"))"
        line += "  expires \(CLITime.local(key["expires_at"], timeZone))"
        line += "  last used \(CLITime.local(key["last_used_at"], timeZone))"
        if let client = key["last_client"]?.stringValue { line += " (\(client))" }
        if key["legacy"]?.boolValue == true { line += "  [imported shared token]" }
        if key["ephemeral"]?.boolValue == true { line += "  [temporary, from VOICEHUB_SERVER_TOKEN]" }
        return line
    }

    static func keys(_ r: JSONValue, timeZone: TimeZone) -> String {
        let keys = r["keys"]?.arrayValue ?? []
        if keys.isEmpty { return "No API keys. Create one with: voice-hub --yes keys create <name> --scope stt" }
        return keys.map { keyLine($0, timeZone: timeZone) }.joined(separator: "\n")
    }

    /// The secret alone on stdout; the explanation on stderr.
    static func keyCreated(_ r: JSONValue, timeZone: TimeZone) -> (stdout: String, stderr: String) {
        let key = r["key"]
        let expires = key?["expires_at"]?.stringValue == nil
            ? "never expires" : "expires \(CLITime.local(key?["expires_at"], timeZone))"
        let note = "Created key \"\(key?["name"]?.stringValue ?? "?")\" (id \(key?["id"]?.stringValue ?? "?")) with scopes \(value(key?["scopes"])); it \(expires).\nCopy the secret now. Voice Hub keeps only a fingerprint and can't show it again."
        return (r["secret"]?.stringValue ?? "", note)
    }

    /// `keys create --to-file` (#101): the notes only; the secret is in the file.
    static func keyCreatedToFile(_ r: JSONValue, file: String, timeZone: TimeZone) -> String {
        let key = r["key"]
        let expires = key?["expires_at"]?.stringValue == nil
            ? "never expires" : "expires \(CLITime.local(key?["expires_at"], timeZone))"
        return "Created key \"\(key?["name"]?.stringValue ?? "?")\" (id \(key?["id"]?.stringValue ?? "?")) with scopes \(value(key?["scopes"])); it \(expires).\nThe secret is in \(file) (readable by you only). Voice Hub keeps only a fingerprint and can't show it again."
    }

    /// `pair` (#96): the code alone on stdout (`CODE=$(voice-hub --yes pair laptop)`);
    /// the link, where the device finds this server and the warning on stderr.
    /// With `--to-file` (#101) stdout is empty and no code or link is printed.
    static func pairingOpened(_ r: JSONValue, timeZone: TimeZone = .current, savedTo file: String? = nil) -> (stdout: String, stderr: String) {
        let pairing = r["pairing"]
        let client = pairing?["client"]?.stringValue ?? "?"
        let code = file == nil ? pairing?["code"]?.stringValue ?? "" : ""
        let until = CLITime.local(pairing?["expires_at"], timeZone, fallback: "5 minutes from now")
        var lines: [String]
        if let file {
            lines = ["Pairing code for \(client): in \(file) (line 1: the code, line 2: the link; readable by you only). It works once, until \(until)."]
        } else {
            lines = ["Pairing code for \(client): the line printed above. It works once, until \(until)."]
            if let link = pairing?["link"]?.stringValue { lines.append("Link: \(link)") }
        }
        lines.append("On \(client): open the link, or Voice Hub → Settings → Models → Add…, type this server's address and the code.")
        var reach: [String] = []
        for entry in pairing?["addresses"]?.arrayValue ?? [] {
            let network = entry["network"]?.stringValue == "tailscale" ? "Tailscale" : "Local network"
            reach.append("\(network) \(entry["address"]?.stringValue ?? "?")")
        }
        var server = "This server: \(pairing?["server"]?["name"]?.stringValue ?? "unnamed")"
        if !reach.isEmpty { server += " · " + reach.joined(separator: " · ") }
        if let port = pairing?["port"]?.intValue { server += " · port \(port)" }
        lines.append(server)
        if pairing?["replaces"]?.boolValue == true {
            lines.append("\(client) is already paired: its current key stops working when this code is used.")
        }
        lines.append("Treat the code and the link like a password until they are used.")
        return (code, lines.joined(separator: "\n"))
    }

    static func keyRevoked(_ r: JSONValue) -> String {
        "Revoked key \(r["key"]?["name"]?.stringValue ?? "") (id \(r["key"]?["id"]?.stringValue ?? "?")). Devices using it can no longer connect."
    }

    /// `pair --cancel`.
    static func pairingClosed(_ r: JSONValue) -> String {
        guard r["closed"]?.boolValue == true else { return "No pairing code was waiting." }
        if let client = r["client"]?.stringValue { return "The pairing code for \(client) no longer works." }
        return "The pairing code no longer works."
    }

    /// `speak --selection`.
    static func speakSelection(_ r: JSONValue) -> String {
        r["source"]?.stringValue == "speak_box"
            ? "Reading the text in the Speak box aloud." : "Reading the selected text aloud."
    }

    /// `cli status|install|remove` (#101).
    static func commandLineTool(_ r: JSONValue, action: String) -> String {
        let link = r["link"]?.stringValue ?? CommandLineToolLink.displayPath
        var lines: [String]
        switch r["state"]?.stringValue {
        case "linked":
            lines = [action == "install" ? "Linked \(link) to this Voice Hub." : "\(link) runs this Voice Hub's command."]
        case "other_copy":
            let target = r["target"]?.stringValue ?? "?"
            lines = [r["target_present"]?.boolValue == false
                ? "\(link) points to a copy of Voice Hub that is gone (\(target)). Voice Hub replaces it at its next launch, or run voice-hub cli install from the app."
                : "\(link) runs another copy of Voice Hub (\(target)). Run voice-hub cli install from the copy you want."]
        case "missing":
            lines = [action == "remove" ? "Removed \(link). Voice Hub leaves it removed until you install it again (Settings → Agents, or voice-hub cli install from the app)."
                     : r["removed_by_user"]?.boolValue == true ? "\(link) is not there: you removed it, so Voice Hub does not put it back by itself."
                     : "\(link) is not there yet: Voice Hub links it when it starts."]
        default:
            lines = ["\(link) belongs to another program. Voice Hub leaves it alone; move it away to use Voice Hub's command there."]
        }
        if r["on_path"]?.boolValue == false {
            lines.append("~/.local/bin is not on your PATH: add it (for example in ~/.zprofile: export PATH=\"$HOME/.local/bin:$PATH\") or run the command by its full path.")
        }
        return lines.joined(separator: "\n")
    }

    static func keyRenamed(_ r: JSONValue) -> String {
        "Renamed key \(r["key"]?["id"]?.stringValue ?? "") to \(r["key"]?["name"]?.stringValue ?? "")."
    }

    // MARK: App

    static func appInfo(_ r: JSONValue) -> String {
        var text = "Voice Hub \(r["version"]?.stringValue ?? "?") (build \(r["build"]?.stringValue ?? "?"))"
        if let bundle = r["bundle_id"]?.stringValue { text += ", bundle \(bundle)" }
        if let pid = r["pid"]?.intValue { text += ", process \(pid)" }
        if let protocolVersion = r["control_protocol"]?.intValue { text += ", control protocol \(protocolVersion)" }
        return text + "."
    }

    static func appLaunched(_ r: JSONValue) -> String {
        let version = r["version"]?.stringValue.map { " (\($0))" } ?? ""
        return r["launched"]?.boolValue == true ? "Voice Hub started\(version)." : "Voice Hub is already running\(version)."
    }

    // MARK: Doctor

    static func permissionWord(_ status: String?) -> String {
        switch status {
        case "not_determined": return "not decided yet"
        case "not_granted": return "not granted"
        case "not_used": return "not used"
        case nil: return "unknown"
        default: return status!
        }
    }

    static func doctor(_ r: JSONValue) -> String {
        let app = r["app"]
        var lines = ["Voice Hub \(app?["version"]?.stringValue ?? "?") (build \(app?["build"]?.stringValue ?? "?")) is running."]
        let permissions: [(String, String)] = [("microphone", "Microphone"), ("accessibility", "Accessibility"),
                                               ("automation", "Automation (System Events)"), ("local_network", "Local Network"),
                                               ("firewall", "Firewall"), ("gatekeeper", "Gatekeeper"), ("keychain", "Keychain")]
        // The Linux server has no app approvals and reports `permissions: {}`.
        if r["permissions"]?.objectValue?.isEmpty != true { lines += ["", "Permissions:"] }
        for (key, title) in permissions {
            guard let entry = r["permissions"]?[key], entry != .null else { continue }
            var text = permissionWord(entry["status"]?.stringValue)
            if key == "firewall", let stealth = entry["stealth"]?.boolValue { text += ", stealth mode \(stealth ? "on" : "off")" }
            if let note = entry["note"]?.stringValue { text += " (\(note))" }
            lines.append("  \(title): \(text)")
        }
        if let models = r["models"]?["models"]?.arrayValue, !models.isEmpty {
            lines += ["", "Models:"] + CLIRender.models(r["models"]!).split(separator: "\n").map { "  " + $0 }
        }
        if let network = r["network"], network != .null {
            lines += ["", "Network:", "  " + apiLine(network)]
        }
        if let probe = r["probe"], probe != .null {
            if let skipped = probe["skipped"]?.stringValue {
                lines.append("  \(CLIPlatform.sameMachineTitle) HTTP check: skipped (\(skipped == "api_off" ? "the local API is off" : skipped))")
            } else {
                let parts = [("health", "/health"), ("voices", "/voices"), ("tts", "/tts"), ("stt", "/stt")].compactMap { key, route -> String? in
                    guard let step = probe[key], step != .null else { return nil }
                    if let status = step["status"]?.intValue { return "\(route) \(status)" }
                    return "\(route) \(step["skipped"]?.stringValue.map { "skipped (\($0))" } ?? "no answer")"
                }
                lines.append("  \(CLIPlatform.sameMachineTitle) HTTP check at \(probe["address"]?.stringValue ?? "127.0.0.1"): \(parts.joined(separator: ", "))")
            }
        }
        // No dictation shortcut on Linux: its `dictation` has no `shortcut` key.
        if let dictation = r["dictation"], dictation != .null, dictation.objectValue?["shortcut"] != nil {
            let shortcut = dictation["shortcut"]?.stringValue ?? "none"
            let registered = dictation["registered"]?.boolValue == false ? " (not registered)" : ""
            lines += ["", "Dictation shortcut: \(shortcut)\(registered)"]
        }
        let issues = r["issues"]?.arrayValue ?? []
        lines.append("")
        if issues.isEmpty {
            lines.append("No problems found.")
        } else {
            lines.append("Problems:")
            for issue in issues {
                let severity = issue["severity"]?.stringValue ?? "info"
                lines.append("  - [\(severity)] \(issue["message"]?.stringValue ?? "")")
                if let action = issue["action"]?.stringValue { lines.append("    Step: \(action)") }
            }
        }
        return lines.joined(separator: "\n")
    }
}
