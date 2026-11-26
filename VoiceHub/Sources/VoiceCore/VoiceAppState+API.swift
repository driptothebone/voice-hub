import Foundation

// The HTTP API's request handling (`/health`, `/voices`, `/stt`, `/tts`,
// jobs and the OpenAI-compatible routes). Shared by the HTTP listener and
// the control channel's `api` pass-through; Foundation only, so the headless
// Linux server runs the same code.
extension VoiceAppState {
    /// Route a request from the network server. Runs off-main (on the listener's
    /// accept queue); only calls thread-safe Services functions + file reads.
    /// `respond` may be called now (validation errors, async submit, GET reads)
    /// or later from the job worker (synchronous submit). It is called exactly
    /// once per request.
    ///
    /// Authorization is already decided: the listener checks the API key from
    /// the headers before reading the body and sets `req.caller` (the control
    /// channel's passthrough uses `.control`). `/health` is open to admitted
    /// peers; it reveals version, enabled settings and prerequisite readiness.
    func handleServerRequest(_ req: VoiceModelsServer.Request,
                                     respond: @escaping (VoiceModelsServer.Response) -> Void) {
        switch (req.method, req.path) {
        case ("GET", "/health"):
            let enabled = ModelEnabledState.load()
            let callable = ModelCatalog.callableEngines(enabled: enabled)
            let info = AppBundleInfo.infoDictionary
            var health: [String: Any] = [
                "status": "ok",
                "app": "Voice Hub",
                // Report the running build so a deployment can be verified remotely
                // (e.g. which version is actually live on a remote host) — there is no
                // other way to confirm what's installed without touching the box.
                "version": info?["CFBundleShortVersionString"] as? String ?? "?",
                "build": info?["CFBundleVersion"] as? String ?? "?",
                "whisper": callable["whisper"] ?? false,
                "kokoro": callable["kokoro"] ?? false,
                "piper": callable["piper"] ?? false,
                "enabled": ["whisper": enabled.whisper, "kokoro": enabled.kokoro,
                            "piper": enabled.piper],
            ]
            // Issue #80: a client adding this server as a speech server names
            // it after this, until the user picks another name.
            if let name = ServerIdentity.current { health["name"] = name }
            // Issue #80: `id` names a candidate server only (anyone on the
            // network can read it); a client binds to it only after its key
            // is accepted and `/server/info` with that key says the same id.
            // `platform` picks the pairing steps a client shows.
            if let id = ServerIdentity.currentID { health["id"] = id }
            health["platform"] = ServerIdentity.platform
            // #96: a code is waiting, so a new device may send it to POST /pair.
            health["pairing"] = pairing.isOpen
            respond(.json(health))

        case ("POST", "/pair"):
            handlePair(req, respond: respond)

        case ("GET", "/server/info"):
            handleServerInfo(req, respond: respond)

        case ("GET", "/jobs"):
            respond(.json(jobManager.summary()))

        case ("GET", "/voices"):
            respond(.json(voicesPayload()))

        case ("GET", "/v1/audio/voices"):
            let available = ModelCatalog.callableEngines(enabled: ModelEnabledState.load())
            respond(.json(["voices": OpenAIAudio.voices(
                kokoro: available["kokoro"] == true ? KokoroVoiceCatalog.available : [],
                piper: available["piper"] == true ? Services.availablePiperVoices() : [])]))

        case ("GET", "/v1/audio/models"):
            let available = ModelCatalog.callableEngines(enabled: ModelEnabledState.load())
            var ids: [String] = []
            if available["kokoro"] == true { ids += ["tts-1", "tts-1-hd", "gpt-4o-mini-tts", "kokoro"] }
            if available["piper"] == true { ids.append("piper") }
            respond(.json(["models": ids.map { ["id": $0] }]))

        case ("GET", "/v1/models"):
            let available = ModelCatalog.callableEngines(enabled: ModelEnabledState.load())
            var ids: [String] = []
            if available["whisper"] == true {
                ids += ["whisper-1"] + ModelCatalog.availableWhisperModels().map(\.rawValue)
            }
            if available["kokoro"] == true { ids += ["tts-1", "tts-1-hd", "gpt-4o-mini-tts", "kokoro"] }
            if available["piper"] == true { ids.append("piper") }
            respond(.json(["object": "list", "data": ids.map { ["id": $0, "object": "model", "owned_by": "voice-hub"] }]))

        case ("POST", "/v1/audio/transcriptions"):
            submitOpenAITranscription(req, respond: respond)

        case ("POST", "/v1/audio/speech"):
            submitOpenAISpeech(req, respond: respond)

        case ("POST", "/stt"):
            submitSTT(req, respond: respond)

        case ("POST", "/tts"):
            submitTTS(req, respond: respond)

        default:
            if req.method == "GET", req.path.hasPrefix("/jobs/") {
                handleJobQuery(req, respond: respond)
            } else {
                respond(.json(["error": "not found"], status: 404))
            }
        }
    }

    /// `POST /pair` (#96): the key is made on main, like every key change.
    private func handlePair(_ req: VoiceModelsServer.Request,
                            respond: @escaping (VoiceModelsServer.Response) -> Void) {
        let serverID = ServerIdentity.currentID
        DispatchQueue.main.async { [weak self] in
            guard let self else { respond(.json(["error": "server unavailable"], status: 503)); return }
            respond(PairingExchange.response(body: req.body, window: self.pairing, serverID: serverID) { pending in
                try self.completePairing(pending)
            })
        }
    }

    /// Whether the caller wants to submit-and-poll (`?async=1` / `{"async":true}`)
    /// instead of holding the connection open until the job finishes.
    private func wantsAsync(_ req: VoiceModelsServer.Request, body: [String: Any]?) -> Bool {
        let q = (req.query["async"] ?? "").lowercased()
        if q == "1" || q == "true" || q == "yes" { return true }
        if let v = body?["async"] {
            if let b = v as? Bool { return b }
            if let s = v as? String { return ["1", "true", "yes"].contains(s.lowercased()) }
        }
        return false
    }

    /// `GET /voices` — the installed Kokoro catalog, so a client never has to
    /// inspect the packaged voice archive to learn what it can ask for.
    /// `voices` are the ones `/tts` will actually synthesize; `unavailable`
    /// lists catalogued voices this build won't speak, each with a reason.
    private func voicesPayload() -> [String: Any] {
        func describe(_ v: KokoroVoice) -> [String: Any] {
            var out: [String: Any] = [
                "name": v.name, "id": v.id, "locale": v.locale,
                "group": v.group, "gender": v.gender,
                "installed": KokoroVoiceCatalog.isInstalled(v.id),
            ]
            if let reason = v.unavailableReason { out["reason"] = reason }
            return out
        }
        let available = KokoroVoiceCatalog.available
        let unavailable = KokoroVoiceCatalog.all.filter { voice in
            !available.contains(where: { $0.id == voice.id })
        }
        return [
            "engine": "kokoro",
            "default": KokoroVoiceCatalog.defaultName,
            "count": available.count,
            "voices": available.map(describe),
            "unavailable": unavailable.map(describe),
        ]
    }

    /// 202 body for an async submission — the caller polls `GET /jobs/{id}`.
    private func acceptedResponse(_ job: VoiceJobSnapshot) -> VoiceModelsServer.Response {
        .json(["id": job.id, "state": job.state.rawValue,
               "kind": job.kind.rawValue, "engine": job.engine.rawValue], status: 202)
    }

    // MARK: - OpenAI audio adapter

    private func openAIResponse(_ response: VoiceModelsServer.Response) -> VoiceModelsServer.Response {
        guard response.status >= 400 else { return response }
        let payload = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]
        let message = payload?["error"] as? String ?? "request failed"
        return OpenAIAudio.error(message, status: response.status)
    }

    private func submitOpenAITranscription(_ req: VoiceModelsServer.Request,
                                           respond: @escaping (VoiceModelsServer.Response) -> Void) {
        guard let fields = OpenAIAudio.multipart(req.body, contentType: req.headers["content-type"] ?? ""),
              let file = fields["file"], !file.isEmpty,
              fields["model"] != nil,
              let requestedModel = OpenAIAudio.string(fields, "model"), !requestedModel.isEmpty,
              fields["language"] == nil || OpenAIAudio.string(fields, "language") != nil,
              fields["response_format"] == nil || OpenAIAudio.string(fields, "response_format") != nil else {
            respond(OpenAIAudio.error("multipart/form-data requires file and model", status: 400)); return
        }
        let format = OpenAIAudio.string(fields, "response_format") ?? "json"
        guard ["json", "text", "verbose_json"].contains(format) else {
            respond(OpenAIAudio.error("unsupported response_format: \(format)", status: 400)); return
        }
        // A Voice Hub model name resolves strictly (400 when not installed);
        // whisper-1 and other OpenAI names use the model chosen in Settings.
        let model = OpenAIAudio.whisperModel(
            requested: requestedModel,
            installed: { ModelCatalog.resolveWhisperModel($0) != nil },
            configured: Self.wisprConfigString("modelSize") ?? "large-v3")
        var query = ["model": model]
        if let language = OpenAIAudio.string(fields, "language"), !language.isEmpty { query["language"] = language }
        let forwarded = VoiceModelsServer.Request(method: "POST", path: "/stt", query: query,
                                                   headers: req.headers, body: file, caller: req.caller)
        submitSTT(forwarded) { response in
            guard response.status == 200 else {
                respond(OpenAIAudio.unknownModelError(response) ?? self.openAIResponse(response)); return
            }
            let payload = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]
            let text = payload?["text"] as? String ?? ""
            if format == "text" {
                respond(.init(contentType: "text/plain; charset=utf-8", body: Data(text.utf8)))
            } else { respond(.json(["text": text])) }
        }
    }

    private func submitOpenAISpeech(_ req: VoiceModelsServer.Request,
                                    respond: @escaping (VoiceModelsServer.Response) -> Void) {
        guard req.headers["content-type"]?.lowercased().hasPrefix("application/json") == true,
              let body = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
              let input = body["input"] as? String, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let model = body["model"] as? String, !model.isEmpty else {
            respond(OpenAIAudio.error("JSON requires model and input", status: 400)); return
        }
        guard ["tts-1", "tts-1-hd", "gpt-4o-mini-tts", "kokoro", "piper"].contains(model.lowercased()) else {
            respond(OpenAIAudio.error("unknown speech model: \(model)", status: 400, code: "model_not_found")); return
        }
        let voice = body["voice"] as? String ?? ""
        let piperID = voice.hasPrefix("piper:") ? String(voice.dropFirst("piper:".count)) : nil
        let engine = model.lowercased() == "piper" || piperID != nil ? "piper" : "kokoro"
        let format = body["response_format"] as? String ?? "mp3"
        guard ["wav", "ogg", "opus", "aac", "flac", "pcm", "mp3"].contains(format) else {
            respond(OpenAIAudio.error("unsupported response_format: \(format)", status: 400)); return
        }
        if format == "mp3" && !Services.hasMP3Encoder() {
            respond(OpenAIAudio.error("mp3 encoder unavailable in ffmpeg", status: 400)); return
        }
        if let speed = body["speed"] as? Double, !(0.25...4.0).contains(speed) {
            respond(OpenAIAudio.error("speed must be between 0.25 and 4.0", status: 400)); return
        }
        let kokoroDefault: String
        if case .resolved = KokoroVoiceCatalog.resolve(ttsVoice) {
            kokoroDefault = ttsVoice
        } else {
            kokoroDefault = KokoroVoiceCatalog.defaultName
        }
        let forwardedBody = (try? JSONSerialization.data(withJSONObject: [
            "text": input, "voice": engine == "kokoro" ? OpenAIAudio.voice(voice, defaultVoice: kokoroDefault) : (piperID ?? voice),
            "engine": engine, "format": format
        ])) ?? Data()
        let forwarded = VoiceModelsServer.Request(method: "POST", path: "/tts", query: [:],
                                                   headers: req.headers, body: forwardedBody, caller: req.caller)
        submitTTS(forwarded) { response in respond(self.openAIResponse(response)) }
    }

    // MARK: - STT submission

    private func submitSTT(_ req: VoiceModelsServer.Request,
                           respond: @escaping (VoiceModelsServer.Response) -> Void) {
        // Empty means omitted (as on the OpenAI adapter); never send an empty
        // or unsupported value to Whisper. Keep invalid input verbatim in 400.
        let requestedLanguage = req.query["language"].flatMap { $0.isEmpty ? nil : $0 }
        if let requestedLanguage, !WhisperLanguages.supports(requestedLanguage) {
            respond(.json(["error": "unsupported language code \(requestedLanguage)"], status: 400)); return
        }
        let language = DictationLanguages.resolve(requested: requestedLanguage,
                                                  saved: Self.wisprConfigString("language").flatMap { $0.isEmpty ? nil : $0 })
        guard WhisperLanguages.supports(language) else {
            respond(.json(["error": "unsupported language code \(language)"], status: 400)); return
        }
        guard ModelEnabledState.load().whisper else {
            respond(.json(["error": "whisper disabled"], status: 503)); return
        }
        guard !req.body.isEmpty else { respond(.json(["error": "empty body"], status: 400)); return }

        let modelRaw = req.query["model"] ?? Self.wisprConfigString("modelSize") ?? "large-v3"
        guard let model = ServerRouting.apiWhisperModel(modelRaw, routesToServer: SpeechServerRouter.shared.routesToServer) else {
            var body: [String: Any] = ["error": "unknown model", "model": modelRaw,
                                       "available": ModelCatalog.availableWhisperModels().map(\.rawValue)]
            // A model Voice Hub knows and can download, just not downloaded yet.
            if ModelAssets.whisperAsset(forModel: modelRaw) != nil { body["reason"] = "not_installed" }
            respond(.json(body, status: 400))
            return
        }
        let audio = req.body
        let submittedAt = ProcessInfo.processInfo.systemUptime
        let retrySlot = jobManager.whisperRetrySlot

        let work: () -> JobOutcome = {
            let inPath = NSTemporaryDirectory().appending("voicehub-stt-in-\(UUID().uuidString)")
            let wavPath = NSTemporaryDirectory().appending("voicehub-stt-\(UUID().uuidString).wav")
            defer {
                try? FileManager.default.removeItem(atPath: inPath)
                try? FileManager.default.removeItem(atPath: wavPath)
            }
            do { try audio.write(to: URL(fileURLWithPath: inPath)) }
            catch { return JobOutcome(error: "write failed") }
            guard Services.normalizeToWhisperWav(input: inPath, output: wavPath) else {
                return JobOutcome(error: "audio decode failed")
            }
            // The speech servers first when selected; this Mac at once on any server failure.
            let audioBytes = (try? FileManager.default.attributesOfItem(atPath: wavPath)[.size] as? NSNumber)?.intValue ?? 0
            let budget = WhisperRetryBudget.server(submittedAt: submittedAt, audioBytes: audioBytes, slot: retrySlot)
            let result = ServerRouting.transcribe(audioFile: wavPath, model: model, language: language,
                                                  source: .api, retryBudget: budget)
            return Services.sttJobOutcome(for: result)
        }

        // For async, respond immediately and the job runs on its own. For sync,
        // respond once the job finishes (the result also stays poll-able).
        let isAsync = wantsAsync(req, body: nil)
        guard let job = jobManager.submit(
            kind: .stt, engine: .whisper, owner: req.caller.keyID, estimatedBytes: req.body.count,
            work: work, onComplete: isAsync ? nil : { job in
            guard job.state == .done else {
                respond(.json(["error": job.error ?? "transcription failed"], status: 500)); return
            }
            respond(.json(["text": job.text ?? "", "id": job.id]))
        }) else {
            respond(.json(["error": "job queue full"], status: 503)); return
        }
        if isAsync { respond(acceptedResponse(job)) }
    }

    // MARK: - TTS submission

    private func submitTTS(_ req: VoiceModelsServer.Request,
                           respond: @escaping (VoiceModelsServer.Response) -> Void) {
        let enabled = ModelEnabledState.load()
        var text = ""
        var engine = req.query["engine"] ?? ""
        var voice = req.query["voice"] ?? ""
        var format = req.query["format"] ?? ""
        let json = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]
        if let json {
            text = json["text"] as? String ?? ""
            if engine.isEmpty { engine = json["engine"] as? String ?? "" }
            if voice.isEmpty { voice = json["voice"] as? String ?? "" }
            if format.isEmpty { format = json["format"] as? String ?? "" }
        } else {
            text = String(data: req.body, encoding: .utf8) ?? ""
        }
        // No explicit format → honor an Accept: audio/ogg header, else default wav.
        if format.isEmpty {
            let accept = req.headers["accept"] ?? ""
            if accept.contains("ogg") || accept.contains("opus") { format = "ogg" }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { respond(.json(["error": "empty text"], status: 400)); return }
        guard Services.acceptsTTSText(text) else {
            respond(.json(["error": "speech text exceeds 32,000 characters or 128,000 UTF-8 bytes"], status: 413))
            return
        }
        let wantOgg = format.lowercased() == "ogg" || format.lowercased() == "opus"

        // Resolve the engine + validate the toggle BEFORE queueing, so a disabled
        // engine returns 503 immediately rather than failing inside the worker.
        let jobEngine: JobEngine
        let synth: () -> Data?
        // Speech servers selected: Kokoro need not be downloaded here (the server speaks;
        // a fallback without it fails like any synthesis failure). Piper keeps
        // its local checks.
        let routesToServer = SpeechServerRouter.shared.routesToServer
        var serverVoice: String?
        var localReady = true
        if engine == "piper" {
            // With the speech servers selected the voice and runtime are only the backup:
            // Piper's one voice id is valid without them, and a failed server then
            // reports the missing backup. Engine-off and unknown voices still refuse.
            let piperVoices = ServerEntryGates.piperVoicesForValidation(
                installed: Services.availablePiperVoices(), routesToServer: routesToServer,
                defaultVoice: Paths.piperDefaultVoice)
            if voice.isEmpty, piperVoices.isEmpty {
                respond(.json(["error": "piper not installed", "reason": "not_installed",
                               "hint": "Download Piper in Settings → Models, or run: voice-hub models download piper"], status: 503)); return
            }
            let localVoice = Services.resolvePiperVoice(voice.isEmpty ? nil : voice)
            let remoteOnlyVoice = voice.isEmpty ? Paths.piperDefaultVoice : voice
            guard let resolvedVoice = localVoice ?? (piperVoices.contains(remoteOnlyVoice) ? remoteOnlyVoice : nil) else {
                respond(.json(["error": "unknown voice",
                               "voice": voice.isEmpty ? Paths.piperDefaultVoice : voice,
                               "available": Services.availablePiperVoices()], status: 400))
                return
            }
            guard enabled.piper else {
                respond(.json(["error": "piper disabled", "reason": "engine_disabled"], status: 503)); return
            }
            let piperRuntime = Services.piperPython() != nil
            guard piperRuntime || routesToServer else {
                respond(.json(["error": "piper runtime not installed", "reason": "runtime_not_installed",
                               "hint": "Use a runtime-bearing Voice Hub build or configure VOICEHUB_PIPER_PYTHON."], status: 503)); return
            }
            jobEngine = .piper
            serverVoice = resolvedVoice
            localReady = ServerEntryGates.piperBackupInstalled(voiceInstalled: localVoice != nil, runtimeInstalled: piperRuntime)
            synth = { Services.synthesizePiperWav(text: text, voice: resolvedVoice) }
        } else if engine.isEmpty || engine == "kokoro" {
            localReady = ModelCatalog.kokoroAvailable()
            if let refusal = KokoroServerReadiness.refusal(installed: localReady || routesToServer,
                                                            enabled: enabled.kokoro) {
                respond(.json(refusal, status: 503)); return
            }
            // STRICT voice resolution. An explicitly requested voice either
            // resolves to itself or fails loudly — it must NEVER become a
            // different voice, which is what the old script-side
            // `VOICES.get(name, VOICES["River"])` fallback did: a profile
            // configured for an unmapped voice sounded fine and spoke as
            // someone else. Only an OMITTED voice takes the default.
            switch KokoroVoiceCatalog.resolve(voice) {
            case .resolved(let resolved):
                // Pass the raw archive id downstream so the script does no
                // second lookup of its own.
                voice = resolved.id
            case .unavailable(let known, _) where routesToServer && !localReady:
                // Not in a voice archive here because Kokoro isn't downloaded
                // here; the server resolves the same catalog id strictly.
                voice = known.id
            case .unknown(let requested) where requested.isEmpty && routesToServer && !localReady:
                // Omitted voice and no archive here to pick a default from:
                // the server takes its own default.
                voice = ""
            case .unavailable(let known, let reason):
                respond(.json(["error": "voice unavailable",
                               "voice": known.name, "id": known.id,
                               "reason": reason,
                               "available": KokoroVoiceCatalog.availableNames], status: 400))
                return
            case .unknown(let requested):
                respond(.json(["error": "unknown voice",
                               "voice": requested,
                               "available": KokoroVoiceCatalog.availableNames], status: 400))
                return
            }
            let resolvedVoice = voice
            jobEngine = .kokoro
            serverVoice = resolvedVoice.isEmpty ? nil : resolvedVoice
            synth = { Services.synthesizeKokoroWav(text: text, voice: resolvedVoice) }
        } else {
            respond(.json(["error": "unknown engine", "engine": engine,
                           "available": ["kokoro", "piper"]], status: 400))
            return
        }

        let textChars = text.count
        let serverSpeechVoice = serverVoice
        let localSpeechReady = localReady
        let work: () -> JobOutcome = { [weak self] in
            // The speech servers first when selected (always WAV; other formats are
            // encoded below as for local speech). Any server failure falls through
            // to this Mac at once and is counted.
            var wav: Data?
            if case .done(let remote) = ServerRouting.synthesizeWav(
                text: text, engine: jobEngine, voice: serverSpeechVoice, source: .api, localAvailable: localSpeechReady) {
                wav = remote
            }
            // Safety net: retry ONCE on a synthesis failure. The root-cause
            // kokoro boundary crash is fixed at the source, but a genuinely
            // transient failure (momentary resource pressure, a flaky subprocess
            // launch) can still occur — and since every engine is a per-call
            // subprocess, a second attempt is independent and usually clears it.
            // A persistent failure still surfaces as 500 (never silently masked),
            // and EVERY retry is logged with engine + char count so a recurring
            // problem is visible in /tmp/voicehub.log and we can dig back in.
            // No speech server did it and the backup is not installed here: say so
            // instead of a generic synthesis failure.
            if wav == nil, routesToServer, !localSpeechReady {
                self?.logDiagnostic("tts: no speech server available and no local \(jobEngine.rawValue) backup installed")
                return JobOutcome(error: "no speech server available and no local \(jobEngine.rawValue) backup installed")
            }
            if wav == nil { wav = synth() }
            if wav == nil {
                self?.logDiagnostic("tts: synthesis failed engine=\(jobEngine.rawValue) chars=\(textChars) — retrying once")
                wav = synth()
                if wav == nil {
                    self?.logDiagnostic("tts: synthesis FAILED AGAIN after retry engine=\(jobEngine.rawValue) chars=\(textChars)")
                }
            }
            guard let wav else { return JobOutcome(error: "synthesis failed") }
            if ["aac", "flac", "pcm", "mp3"].contains(format) {
                guard let encoded = Services.encodeAudio(wav: wav, format: format) else {
                    return JobOutcome(error: "\(format) encode failed")
                }
                let type = ["aac": "audio/aac", "flac": "audio/flac", "pcm": "application/octet-stream", "mp3": "audio/mpeg"][format] ?? "application/octet-stream"
                return JobOutcome(data: encoded, contentType: type)
            }
            if wantOgg {
                var ogg = Services.encodeOgg(wav: wav)
                if ogg == nil {
                    self?.logDiagnostic("tts: ogg encode failed chars=\(textChars) — retrying once")
                    ogg = Services.encodeOgg(wav: wav)
                    if ogg == nil {
                        self?.logDiagnostic("tts: ogg encode FAILED AGAIN after retry chars=\(textChars)")
                    }
                }
                guard let ogg else { return JobOutcome(error: "ogg encode failed") }
                return JobOutcome(data: ogg, contentType: "audio/ogg")
            }
            return JobOutcome(data: wav, contentType: "audio/wav")
        }

        let isAsync = wantsAsync(req, body: json)
        guard let job = jobManager.submit(
            kind: .tts, engine: jobEngine, owner: req.caller.keyID, estimatedBytes: req.body.count,
            work: work, onComplete: isAsync ? nil : { job in
            guard job.state == .done, let data = job.resultData, let ct = job.resultContentType else {
                respond(.json(["error": job.error ?? "synthesis failed"], status: 500)); return
            }
            respond(VoiceModelsServer.Response(status: 200, contentType: ct, body: data))
        }) else {
            respond(.json(["error": "job queue full"], status: 503)); return
        }
        if isAsync { respond(acceptedResponse(job)) }
    }

    // MARK: - Job polling (async callers)

    /// `GET /jobs/{id}` → JSON status; `GET /jobs/{id}/result` → the payload
    /// (audio bytes for TTS, `{"text":…}` for STT) once `done`.
    private func handleJobQuery(_ req: VoiceModelsServer.Request,
                                respond: @escaping (VoiceModelsServer.Response) -> Void) {
        respond(Self.jobQueryResponse(path: req.path, caller: req.caller, jobs: jobManager))
    }

    /// The job polling answer. The caller's scope must cover the job's kind and
    /// a key may see only its own jobs; otherwise the job is "unknown", so a
    /// key cannot confirm that someone else's job exists.
    static func jobQueryResponse(path: String, caller: APICaller,
                                 jobs: JobManager) -> VoiceModelsServer.Response {
        let unknown = VoiceModelsServer.Response.json(["error": "unknown job", "state": "unknown"], status: 404)
        let trimmed = path.dropFirst("/jobs/".count)
        let wantResult = trimmed.hasSuffix("/result")
        let id = wantResult ? String(trimmed.dropLast("/result".count)) : String(trimmed)
        guard !id.isEmpty, let record = jobs.snapshotWithQueuePosition(id: id),
              APIAuthorizer.canAccessJob(caller: caller, kind: record.snapshot.kind,
                                         owner: record.snapshot.owner) else {
            return unknown
        }
        let job = record.snapshot

        if wantResult {
            switch job.state {
            case .queued, .running:
                return .json(["state": job.state.rawValue], status: 425) // Too Early
            case .failed:
                return .json(["error": job.error ?? "failed", "state": "failed"], status: 500)
            case .done:
                if job.kind == .stt {
                    return .json(["text": job.text ?? ""])
                } else if let data = job.resultData, let ct = job.resultContentType {
                    return VoiceModelsServer.Response(status: 200, contentType: ct, body: data)
                } else {
                    return .json(["error": "no result", "state": "failed"], status: 500)
                }
            }
        }

        var status: [String: Any] = [
            "id": job.id,
            "kind": job.kind.rawValue,
            "engine": job.engine.rawValue,
            "state": job.state.rawValue,
        ]
        if job.state == .queued, let pos = record.queuePosition {
            status["queue_position"] = pos
        }
        switch job.state {
        case .failed:
            status["error"] = job.error ?? "failed"
        case .done:
            status["elapsed_ms"] = job.elapsedMs
            if job.kind == .stt {
                status["text"] = job.text ?? ""
            } else {
                status["format"] = (job.resultContentType == "audio/ogg") ? "ogg" : "wav"
                status["bytes"] = job.resultData?.count ?? 0
                status["result_url"] = "/jobs/\(job.id)/result"
            }
        case .queued, .running:
            break
        }
        return .json(status)
    }

    private static func wisprConfigString(_ key: String) -> String? {
        guard let data = FileManager.default.contents(atPath: Paths.wisprConfig),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json[key] as? String
    }
}

/// Why the HTTP API cannot speak with Kokoro, or nil when it can. Kokoro is a
/// download (nothing ships in the app), so "not installed" comes before "off":
/// it is the step the caller has to take first. Both answers are 503.
enum KokoroServerReadiness {
    static let notInstalledHint = "Download Kokoro in Voice Hub → Settings → Models, or run: voice-hub models download kokoro"

    static func refusal(installed: Bool, enabled: Bool) -> [String: Any]? {
        if !installed {
            return ["error": "kokoro not installed", "reason": "not_installed", "hint": notInstalledHint]
        }
        return enabled ? nil : ["error": "kokoro disabled"]
    }
}

#if os(Linux)
// The speech servers (the macOS client that sends speech to a remote Voice Hub
// server first, with this Mac as the backup) is macOS-only: it needs the
// Keychain and is not built into the headless Linux server, which always does
// the work itself. These file-private stand-ins answer exactly what the macOS
// types answer while "This Mac" is selected (nothing routed, nothing
// counted), so the request code above is the same on both platforms.
private enum SpeechServerRouter {
    struct NotSelected { let routesToServer = false }
    static let shared = NotSelected()
}

private enum ServerRequestSource { case api }

private enum ServerAttempt<Value> {
    case done(Value)
    case useThisMac
}

private enum ServerRouting {
    static func apiWhisperModel(_ raw: String, routesToServer: Bool) -> STTModel? {
        ModelCatalog.resolveWhisperModel(raw)
    }

    static func transcribe(audioFile: String, model: STTModel, language: String,
                           source: ServerRequestSource, retryBudget: WhisperRetryBudget) -> TranscriptionResult {
        Services.transcribe(audioFile: audioFile, model: model, language: language, retryBudget: retryBudget)
    }

    static func synthesizeWav(text: String, engine: JobEngine, voice: String?, source: ServerRequestSource,
                              localAvailable: Bool) -> ServerAttempt<Data> {
        .useThisMac
    }
}

private enum ServerEntryGates {
    static func piperVoicesForValidation(installed: [String], routesToServer: Bool, defaultVoice: String) -> [String] {
        installed
    }

    static func piperBackupInstalled(voiceInstalled: Bool, runtimeInstalled: Bool) -> Bool {
        voiceInstalled && runtimeInstalled
    }
}
#endif
