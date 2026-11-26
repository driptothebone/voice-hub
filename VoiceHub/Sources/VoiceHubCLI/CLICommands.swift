import Foundation
import VoiceHubControl

extension CLISession {
    /// Commands that also work against another device's HTTP API.
    static func worksRemotely(_ command: CLICommand) -> Bool {
        switch command {
        case .help, .version, .status, .voices, .transcribe, .transcribeJob, .speak: return true
        default: return false
        }
    }

    func execute(_ command: CLICommand, name: String) throws -> CLIOutcome {
        if options.isRemote {
            guard Self.worksRemotely(command) else {
                throw ControlError(.badRequest, "voice-hub \(name) works only on \(CLIPlatform.thisMachine).",
                                   hint: "Remove --host and run it on the Mac where Voice Hub runs. With --host you can use status, voices, transcribe and speak.")
            }
            if options.launch {
                throw ControlError(.badRequest, "--launch works only on \(CLIPlatform.thisMachine).", hint: "Remove --launch or --host.")
            }
        }
        switch command {
        case .help(let path):
            let text = CLISpecs.help(path)
            return CLIOutcome(result: ["command": .string(path.joined(separator: " ")), "help": .string(text)], stdout: text)

        case .version:
            let version = enclosing?.version
            return CLIOutcome(result: ["version": .optional(version), "development_build": .bool(version == nil)],
                              stdout: "voice-hub \(version ?? "development build")")

        case .status:
            let result = try localFirst(control: { try call("status").result }, http: { try $0.health() })
            return CLIOutcome(result: result, stdout: CLIRender.status(result))

        case .voices(let engine):
            let result = try withAPI { try $0.voices(engine: engine ?? "kokoro") }
            return CLIOutcome(result: result, stdout: CLIRender.voices(result))

        case .languages:
            let result = try call("languages").result
            return CLIOutcome(result: result, stdout: CLIRender.languages(result))

        case .transcribe(let file, let language, let model):
            let audio = try readAudio(file)
            let result = try withAPI { try $0.transcribe(audio: audio, language: language, model: model, progress: progress) }
            return CLIOutcome(result: result, stdout: result["text"]?.stringValue ?? "")

        case .transcribeJob(let id):
            progress.note("Waiting for transcription job \(id)…")
            let result = try withAPI { try $0.waitForTranscription(id, progress: progress) }
            return CLIOutcome(result: result, stdout: result["text"]?.stringValue ?? "")

        case .speak(let text, let voice, let out, let play):
            return try speak(text: text, voice: voice, out: out, play: play)

        case .speakSelection:
            let result = try call("tts.speak_selection").result
            return CLIOutcome(result: result, stdout: CLIRender.speakSelection(result))

        case .playbackPause:
            let result = try call("tts.pause").result
            return CLIOutcome(result: result, stdout: CLIRender.playbackPause(result))

        case .playbackStop:
            let result = try call("tts.stop").result
            return CLIOutcome(result: result, stdout: "Read-aloud stopped.")

        case .dictationStart:
            let result = try call("dictation.start").result
            return CLIOutcome(result: result, stdout: CLIRender.dictationState(result))

        case .dictationStop(let insert, let wait):
            let args: JSONValue = ["insert": .bool(insert), "wait": .bool(wait)]
            guard wait else {
                let result = try call("dictation.stop", args).result
                return CLIOutcome(result: result, stdout: CLIRender.dictationState(result))
            }
            let result = try call("dictation.stop", args, timeout: 3600) { event in
                let state = event.data["state"]?.stringValue ?? event.event
                progress.state(state == "transcribing" ? "Transcribing…" : "Dictation \(state)…", event.data)
            }.result
            let text = CLIRender.dictationResult(result)
            return CLIOutcome(result: result, stdout: text.stdout, stderr: text.stderr)

        case .dictationToggle:
            let result = try call("dictation.toggle").result
            return CLIOutcome(result: result, stdout: CLIRender.dictationState(result))

        case .dictationCancel:
            try confirm("This discards the recording in progress and every queued dictation.")
            let result = try call("dictation.cancel", ["confirm": true]).result
            return CLIOutcome(result: result, stdout: CLIRender.cancelled(result))

        case .dictationInsertLast:
            let result = try call("dictation.insert_last").result
            return CLIOutcome(result: result, stdout: CLIRender.insertOutcome(result))

        case .historyList(let limit, let full):
            let result = try call("history.list", limit.map { ["limit": .int($0)] } ?? [:]).result
            return CLIOutcome(result: result, stdout: CLIRender.history(result, full: full, timeZone: timeZone))

        case .historyShow(let reference):
            let args: JSONValue
            switch reference {
            case .index(let index): args = ["index": .int(index)]
            case .id(let id): args = ["id": .string(id)]
            }
            let result = try call("history.show", args).result
            return CLIOutcome(result: result, stdout: result["entry"]?["text"]?.stringValue ?? "")

        case .historyCopy(let index):
            let result = try call("history.copy", ["index": .int(index)]).result
            return CLIOutcome(result: result, stdout: CLIRender.copied(result))

        case .historyCopyLast:
            let result = try call("history.copy_last").result
            return CLIOutcome(result: result, stdout: CLIRender.copied(result))

        case .historyClear:
            try confirm("This permanently deletes every saved transcript.")
            let result = try call("history.clear", ["confirm": true]).result
            return CLIOutcome(result: result, stdout: CLIRender.historyCleared(result))

        case .jobsList:
            let result = try call("jobs.list").result
            return CLIOutcome(result: result, stdout: CLIRender.jobs(result, timeZone: timeZone))

        case .jobsRetry(let id):
            let result = try call("jobs.retry", ["id": .string(id)]).result
            return CLIOutcome(result: result, stdout: CLIRender.jobRetried(result))

        case .jobsDiscard(let id):
            try confirm("This discards dictation job \(id) and its recording.")
            let result = try call("jobs.discard", ["id": .string(id), "confirm": true]).result
            return CLIOutcome(result: result, stdout: "Discarded job \(id).")

        case .jobsInsert(let id):
            let result = try call("jobs.insert", ["id": .string(id)]).result
            return CLIOutcome(result: result, stdout: CLIRender.insertOutcome(result))

        case .modelsList:
            let result = try call("models.list").result
            return CLIOutcome(result: result, stdout: CLIRender.models(result))

        case .modelsInstall(let id, let repair):
            let label = repair ? "Repairing \(id)" : "Downloading \(id)"
            let result = try call("models.install", ["model": .string(id), "mode": repair ? "repair" : "download"],
                                  timeout: nil) { event in
                // The app checks an existing file first (phase "verify"), then downloads.
                if event.event == "progress" {
                    progress.bytes(event.data["phase"]?.stringValue == "verify" ? "Checking \(id)" : label, event.data)
                } else {
                    progress.state("\(id): \(event.event)", event.data)
                }
            }.result
            return CLIOutcome(result: result, stdout: CLIRender.modelInstalled(result, repair: repair))

        case .modelsVerify(let id):
            let result = try call("models.verify", ["model": .string(id)], timeout: nil) { event in
                progress.bytes("Checking \(id)", event.data)
            }.result
            return CLIOutcome(result: result, stdout: CLIRender.modelVerified(result))

        case .modelsRemove(let id):
            try confirm("This deletes the \(id) model files from \(CLIPlatform.thisMachine).")
            let result = try call("models.remove", ["model": .string(id), "confirm": true]).result
            return CLIOutcome(result: result, stdout: CLIRender.modelRemoved(result))

        case .modelsCancel:
            let result = try call("models.cancel").result
            return CLIOutcome(result: result, stdout: CLIRender.modelCancelled(result))

        case .modelsEnable(let engine, let enabled):
            let result = try call("models.enable", ["engine": .string(engine), "enabled": .bool(enabled)]).result
            return CLIOutcome(result: result, stdout: CLIRender.engineEnabled(result))

        case .settingsList:
            let result = try call("settings.list").result
            return CLIOutcome(result: result, stdout: CLIRender.settings(result))

        case .settingsGet(let key):
            let result = try call("settings.get", ["key": .string(key)]).result
            return CLIOutcome(result: result, stdout: CLIRender.setting(result["setting"] ?? .null))

        case .settingsSet(let key, let value):
            let result = try call("settings.set", try settingArguments(key, value)).result
            return CLIOutcome(result: result, stdout: CLIRender.settingChanged(result))

        case .audioDevices:
            let result = try call("audio.devices").result
            return CLIOutcome(result: result, stdout: CLIRender.audioDevices(result))

        case .networkStatus:
            let result = try call("network.status").result
            return CLIOutcome(result: result, stdout: CLIRender.networkStatus(result, timeZone: timeZone))

        case .networkSet(let key, let value):
            let change = try call("settings.set", try settingArguments(key, value)).result
            let status = Self.merge(try settledNetworkStatus(), ["changed": change["changed"] ?? .null])
            return CLIOutcome(result: status,
                              stdout: CLIRender.settingChanged(change) + "\n" + CLIRender.networkStatus(status, timeZone: timeZone))

        case .networkAccessLog(let limit):
            let result = try call("network.access_log", limit.map { ["limit": .int($0)] } ?? [:]).result
            return CLIOutcome(result: result, stdout: CLIRender.accessLog(result, timeZone: timeZone))

        case .keysList:
            let result = try call("keys.list").result
            return CLIOutcome(result: result, stdout: CLIRender.keys(result, timeZone: timeZone))

        case .keysCreate(let name, let scopes, let expires, let toFile):
            // #101: hands out a secret. Refused before anything is read, made or sent.
            try requireConsent(ControlConsent.commands["keys.create"] ?? "")
            let expiresAt = try expires.wireValue(now: system.now(), timeZone: timeZone)
            let args: JSONValue = ["name": .string(name), "scopes": .array(scopes.map(JSONValue.string)),
                                   "expires_at": expiresAt, "confirm": true]
            guard let toFile else {
                let result = try call("keys.create", args).result
                let text = CLIRender.keyCreated(result, timeZone: timeZone)
                return CLIOutcome(result: result, stdout: text.stdout, stderr: text.stderr)
            }
            let created = try handOut(to: toFile, lost: "The key \(name) was created, but its secret is lost. Revoke it with: voice-hub --yes keys revoke \(name)") {
                let result = try call("keys.create", args).result
                guard let secret = result["secret"]?.stringValue, !secret.isEmpty else {
                    throw ControlError(.failed, "Voice Hub did not hand out a secret.")
                }
                return (result, Data((secret + "\n").utf8))
            }
            let result = Self.withoutSecrets(created, ["secret"], file: toFile)
            return CLIOutcome(result: result, stdout: CLIRender.keyCreatedToFile(result, file: toFile, timeZone: timeZone))

        case .keysRevoke(let key):
            try confirm("This revokes key \(key). Devices using it lose access immediately.")
            let result = try call("keys.revoke", ["key": .string(key), "confirm": true]).result
            return CLIOutcome(result: result, stdout: CLIRender.keyRevoked(result))

        case .keysRename(let key, let name):
            let result = try call("keys.rename", ["key": .string(key), "name": .string(name)]).result
            return CLIOutcome(result: result, stdout: CLIRender.keyRenamed(result))

        case .pair(let client, let toFile):
            // #96: a one-time code, valid 5 minutes; the device trades it for
            // its own key, so no key is shown here. #101: handing out the code
            // needs --yes; it also lets a name that is already paired be
            // paired again (its old key goes when the code is used), as
            // `--yes pair` always did.
            try requireConsent(ControlConsent.commands["pairing.open"] ?? "")
            let args: JSONValue = ["client": .string(client), "confirm": true]
            guard let toFile else {
                let result = try call("pairing.open", args).result
                let text = CLIRender.pairingOpened(result, timeZone: timeZone)
                return CLIOutcome(result: result, stdout: text.stdout, stderr: text.stderr)
            }
            let opened = try handOut(to: toFile, lost: "A code for \(client) is waiting, but it was not saved. End it with: voice-hub pair --cancel") {
                let result = try call("pairing.open", args).result
                guard let code = result["pairing"]?["code"]?.stringValue, !code.isEmpty else {
                    throw ControlError(.failed, "Voice Hub did not hand out a pairing code.")
                }
                let lines = [code] + (result["pairing"]?["link"]?.stringValue.map { [$0] } ?? [])
                return (result, Data((lines.joined(separator: "\n") + "\n").utf8))
            }
            var result = opened.objectValue ?? [:]
            result["pairing"] = Self.withoutSecrets(opened["pairing"] ?? [:], ["code", "link"], file: nil)
            result["secret_file"] = .string(toFile)
            let text = CLIRender.pairingOpened(.object(result), timeZone: timeZone, savedTo: toFile)
            return CLIOutcome(result: .object(result), stdout: text.stdout, stderr: text.stderr)

        case .pairCancel:
            let result = try call("pairing.close").result
            return CLIOutcome(result: result, stdout: CLIRender.pairingClosed(result))

        case .cliStatus, .cliInstall, .cliRemove:
            return try commandLineTool(command)

        case .servers(let servers):
            return try self.servers(servers)

        case .appLaunch:
            let result = try launchApp()
            return CLIOutcome(result: result, stdout: CLIRender.appLaunched(result))

        case .appOpen:
            _ = try launchApp()
            let result = try call("app.open").result
            return CLIOutcome(result: result, stdout: "Voice Hub window opened.")

        case .appQuit:
            return try quitApp()

        case .appRelaunch:
            let quit = try quitApp()
            let info = try launchApp()
            let wasRunning = quit.result["was_running"]?.boolValue ?? false
            return CLIOutcome(result: Self.merge(info, ["was_running": .bool(wasRunning)]),
                              stdout: wasRunning ? "Voice Hub relaunched." : "Voice Hub was not running; it is started now.")

        case .appInfo:
            let result = try call("app.info").result
            return CLIOutcome(result: result, stdout: CLIRender.appInfo(result))

        case .storage:
            // A large history folder can take a while to measure.
            let result = try call("storage", timeout: 120).result
            return CLIOutcome(result: result, stdout: CLIRender.storage(result))

        case .updateCheck(let open):
            let result = try call("update.check").result
            guard open else { return CLIOutcome(result: result, stdout: CLIRender.updateCheck(result)) }
            // Settings' Open Download Page: only a release page the check
            // returned, only over https, opened by the system browser.
            guard result["outcome"]?.stringValue == "update_available", let page = result["page"]?.stringValue,
                  page.lowercased().hasPrefix("https://") else {
                return CLIOutcome(result: Self.merge(result, ["opened": false]), stdout: CLIRender.updateCheck(result))
            }
            let status: Int32
            do {
                status = try system.run("/usr/bin/open", [page])
            } catch {
                throw ControlError(.failed, "Could not run /usr/bin/open: \(error.localizedDescription)")
            }
            guard status == 0 else {
                throw ControlError(.failed, "macOS could not open the download page (open exited with status \(status)).",
                                   hint: "Open it yourself: \(page)")
            }
            return CLIOutcome(result: Self.merge(result, ["opened": true]),
                              stdout: CLIRender.updateCheck(result) + "\nOpened the download page in your browser.")

        case .doctor(let deep):
            return try doctor(deep: deep)
        }
    }

    // MARK: Network

    static let networkSettleTimeout: TimeInterval = 3
    static let networkSettleInterval: TimeInterval = 0.25

    /// `network.status` after a change: a port or scope change restarts the
    /// listener, so while the API is on and its state is still starting or
    /// stopped, ask again (up to 3 seconds) before printing.
    func settledNetworkStatus() throws -> JSONValue {
        let deadline = system.now().addingTimeInterval(Self.networkSettleTimeout)
        while true {
            let status = try call("network.status").result
            let api = status["api"]
            let state = api?["state"]?.stringValue
            guard api?["enabled"]?.boolValue == true, state == "starting" || state == "stopped",
                  system.now() < deadline else { return status }
            system.sleep(Self.networkSettleInterval)
        }
    }

    // MARK: Speak

    func speak(text: String, voice: String?, out: String?, play: Bool) throws -> CLIOutcome {
        if let out {
            let wav = try withAPI { try $0.synthesize(text: text, voice: voice) }
            do {
                try system.writeFile(wav, to: out)
            } catch {
                throw ControlError(.failed, "Could not write \(out): \(error.localizedDescription)")
            }
            return CLIOutcome(result: ["out": .string(out), "bytes": .int(wav.count)],
                              stdout: "Saved \(ByteFormat.string(wav.count)) of WAV audio to \(out).")
        }
        if play || options.isRemote {
            let result = try withAPI { try playHere(try $0.synthesize(text: text, voice: voice)) }
            return CLIOutcome(result: result, stdout: "")
        }
        var args: [String: JSONValue] = ["text": .string(text)]
        if let voice { args["voice"] = .string(voice) }
        let result = try localFirst(control: { try call("tts.speak", .object(args), timeout: 60).result },
                                    http: { try playHere(try $0.synthesize(text: text, voice: voice)) })
        return CLIOutcome(result: result, stdout: CLIRender.speak(result))
    }

    /// Plays WAV audio from this command with /usr/bin/afplay.
    func playHere(_ wav: Data) throws -> JSONValue {
        let path = system.temporaryFilePath(extension: "wav")
        defer { system.removeFile(path) }
        do {
            try system.writeFile(wav, to: path)
        } catch {
            throw ControlError(.failed, "Could not write a temporary audio file: \(error.localizedDescription)")
        }
        let status = try system.run("/usr/bin/afplay", [path])
        guard status == 0 else { throw ControlError(.failed, "Audio playback failed (afplay exited with status \(status)).") }
        return ["played": true, "bytes": .int(wav.count)]
    }

    // MARK: Files

    func readAudio(_ file: String) throws -> Data {
        if let size = system.fileSize(file), size > VoiceHubAPI.maximumAudioBytes {
            throw ControlError(.invalidArgument, "The audio file is larger than the 512 MiB limit.")
        }
        let data: Data
        do {
            data = try system.readFile(file)
        } catch {
            throw ControlError(.invalidArgument, "Cannot read the audio file \(file). Check that it exists and is readable.")
        }
        guard !data.isEmpty else { throw ControlError(.invalidArgument, "The audio file is empty.") }
        guard data.count <= VoiceHubAPI.maximumAudioBytes else {
            throw ControlError(.invalidArgument, "The audio file is larger than the 512 MiB limit.")
        }
        return data
    }
}
