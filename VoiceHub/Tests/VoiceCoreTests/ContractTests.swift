#if canImport(Network)
import Network
#else
import PosixNetwork
#endif
import XCTest
@testable import VoiceCore

/// Wire-contract tests for the `:8788` network server.
///
/// Clients poll `GET /jobs/{id}` and branch on the literal string
/// `state == "done"` / `"failed"`, submit with `engine=kokoro|piper`,
/// and read `kind=stt|tts`. Those strings ARE the contract: renaming a Swift
/// enum case here is invisible at compile time but silently breaks every remote
/// caller — a job would otherwise sit "in progress" forever from its point of view.
/// These tests fail loudly on any such drift.
///
/// This file is pure logic (no socket, no audio, no models), matching the test
/// target's philosophy. Live end-to-end contract coverage — real round-trips
/// against a running server, including timeouts, concurrency, and the
/// unlimited-length guarantee — is `scripts/contract-test.py`.
final class ContractTests: XCTestCase {
    func testSilenceMeasurementParsesFFmpegAndFailsOpen() {
        XCTAssertEqual(Services.parsedMeanVolumeDBFS("[Parsed_volumedetect] mean_volume: -91.2 dB"), -91.2)
        XCTAssertEqual(Services.parsedMeanVolumeDBFS("mean_volume: -inf dB"), -.infinity)
        XCTAssertNil(Services.parsedMeanVolumeDBFS("measurement unavailable"))
        XCTAssertTrue(Services.shouldSkipSilentInput(meanVolumeDBFS: -91.2))
        XCTAssertFalse(Services.shouldSkipSilentInput(meanVolumeDBFS: -58.3))
        XCTAssertFalse(Services.shouldSkipSilentInput(meanVolumeDBFS: nil))
    }

    #if !os(Linux)  // macOS app only: the widget bridge is not built on Linux
    func testSourceTestBundleDoesNotEnableWidgetPersistence() {
        XCTAssertFalse(VoiceWidgetBridge.isPackaged)
    }
    #endif

    func testNetworkLaunchOverridesAreStrictAndClamped() {
        XCTAssertEqual(NetworkLaunchOverrides.enabled(environment: ["VOICEHUB_SERVER_ENABLED": "yes"]), true)
        XCTAssertEqual(NetworkLaunchOverrides.enabled(environment: ["VOICEHUB_SERVER_ENABLED": "off"]), false)
        XCTAssertNil(NetworkLaunchOverrides.enabled(environment: ["VOICEHUB_SERVER_ENABLED": "maybe"]))
        XCTAssertEqual(NetworkLaunchOverrides.bindScope(environment: ["VOICEHUB_SERVER_BIND": "loopback"]), .loopback)
        XCTAssertNil(NetworkLaunchOverrides.bindScope(environment: ["VOICEHUB_SERVER_BIND": "public"]))
        XCTAssertEqual(NetworkLaunchOverrides.port(environment: ["VOICEHUB_SERVER_PORT": "9000"], stored: 8788, default: 8788), 9000)
        XCTAssertEqual(NetworkLaunchOverrides.port(environment: ["VOICEHUB_SERVER_PORT": "1"], stored: nil, default: 8788), 1024)
        XCTAssertEqual(NetworkLaunchOverrides.port(environment: [:], stored: 9001, default: 8788), 9001)
        XCTAssertEqual(NetworkLaunchOverrides.token(environment: ["VOICEHUB_SERVER_TOKEN": " gate "], stored: "saved"), "gate")
    }

    func testFreshSourceModelStateKeepsPiperOptional() throws {
        XCTAssertTrue(ModelEnabledState.defaults.whisper)
        XCTAssertTrue(ModelEnabledState.defaults.kokoro)
        XCTAssertFalse(ModelEnabledState.defaults.piper)
        let legacy = try JSONDecoder().decode(
            ModelEnabledState.self,
            from: Data(#"{"whisper":true,"kokoro":true}"#.utf8)
        )
        XCTAssertFalse(legacy.piper)
    }


    // MARK: - Listener exposure scope

    func testFreshInstallDefaultsToLoopback() {
        XCTAssertEqual(ServerBindScope.resolve(savedLAN: nil, savedTailscale: nil, legacy: nil), .loopback)
        XCTAssertEqual(ServerBindScope.loopback.bindHost, "127.0.0.1")
    }

    func testExplicitLegacyNetworkMigrationAndIndividualSwitchPersistence() {
        XCTAssertEqual(ServerBindScope.resolve(savedLAN: nil, savedTailscale: nil, legacy: "network"), .network)
        XCTAssertEqual(ServerBindScope.resolve(savedLAN: nil, savedTailscale: nil, legacy: "loopback"), .loopback)
        XCTAssertEqual(ServerBindScope.resolve(savedLAN: true, savedTailscale: false, legacy: "network"), .lanOnly)
        XCTAssertNil(ServerBindScope.network.bindHost)
        let (defaults, suite) = ThrowawayDefaults.make("VoiceHub.ContractTests")
        defer { ThrowawayDefaults.remove(suite) }
        defaults.set("network", forKey: ServerBindScope.legacyKey)
        XCTAssertEqual(ServerBindScope.load(defaults: defaults), .network)
        ServerBindScope.save(.tailscaleOnly, defaults: defaults)
        XCTAssertEqual(ServerBindScope.load(defaults: defaults), .tailscaleOnly)
    }

    #if !os(Linux)  // macOS app only: Settings' listener status text
    func testFailedListenerPresentationNeverClaimsTheAttemptedAddress() {
        let text = VoiceAppState.serverStatusText(
            for: .failed("Address already in use"),
            address: "127.0.0.1:8788"
        )
        XCTAssertTrue(text.contains("Port unavailable"))
        XCTAssertTrue(text.contains("Address already in use"))
        XCTAssertFalse(text.contains("127.0.0.1:8788"))
    }
    #endif

    func testModelInstallerParsesOnlyExactProgressLines() {
        let progress = ModelInstallProgress.parse(
            "progress whisper-large-v3 1024 4096"
        )
        XCTAssertEqual(progress?.assetID, "whisper-large-v3")
        XCTAssertEqual(progress?.fraction, 0.25)
        XCTAssertNil(ModelInstallProgress.parse("progress whisper-large-v3 nope 4096"))
        XCTAssertNil(ModelInstallProgress.parse("download whisper-large-v3 1 2"))
        XCTAssertNil(ModelInstallProgress.parse("progress whisper-large-v3 5 4"))
    }

    // MARK: - Job state machine (the polled wire values)

    func testJobStateRawValuesAreTheDocumentedWireStrings() {
        // Documented in docs/API.md and relied on by clients.
        XCTAssertEqual(JobState.queued.rawValue, "queued")
        XCTAssertEqual(JobState.running.rawValue, "running")
        XCTAssertEqual(JobState.done.rawValue, "done")
        XCTAssertEqual(JobState.failed.rawValue, "failed")
        // Round-trip: a client can reconstruct the state from the wire string.
        XCTAssertEqual(JobState(rawValue: "done"), .done)
        XCTAssertEqual(JobState(rawValue: "queued"), .queued)
        // A value the contract does NOT define must not accidentally exist.
        XCTAssertNil(JobState(rawValue: "finished"))
        XCTAssertNil(JobState(rawValue: "complete"))
    }

    func testJobEngineRawValuesMatchTheAcceptedEngineParam() {
        // `/tts?engine=…` and `/stt` route on these exact tokens.
        XCTAssertEqual(JobEngine.whisper.rawValue, "whisper")
        XCTAssertEqual(JobEngine.kokoro.rawValue, "kokoro")
        XCTAssertEqual(JobEngine.piper.rawValue, "piper")
        XCTAssertNil(JobEngine(rawValue: "chatter" + "box"),
                     "retired/private engines must not leak into the public API")
    }

    func testJobKindRawValuesMatchTheContract() {
        XCTAssertEqual(JobKind.stt.rawValue, "stt")
        XCTAssertEqual(JobKind.tts.rawValue, "tts")
    }

    // MARK: - Strict voice resolution for the /tts contract

    /// Omitting the voice is the ONLY case that takes the default — the whole
    /// required contract. An empty or nil request must resolve, never 400.
    func testOmittedVoiceTakesTheDefaultAndNeverFails() {
        for requested in [nil, "", "   "] as [String?] {
            switch KokoroVoiceCatalog.resolve(requested) {
            case .resolved(let v):
                XCTAssertFalse(v.name.isEmpty)
            case .unknown, .unavailable:
                XCTFail("omitted voice (\(String(describing: requested))) must take the default, not fail")
            }
        }
    }

    /// An unknown voice must fail loudly — a silent fallback to River
    /// is the exact regression this guards. `.unknown` maps to HTTP 400.
    func testUnknownVoiceResolvesToUnknownNotADefault() {
        switch KokoroVoiceCatalog.resolve("definitely-not-a-real-voice-xyz") {
        case .unknown(let requested):
            XCTAssertEqual(requested, "definitely-not-a-real-voice-xyz")
        default:
            XCTFail("an unknown voice must resolve to .unknown (→ 400), never a substitute")
        }
    }

    /// Friendly name and raw id both resolve to the SAME voice, case-insensitively
    /// — clients use either interchangeably.
    func testFriendlyNameAndRawIdResolveIdentically() throws {
        let voice = try XCTUnwrap(KokoroVoiceCatalog.available.first)
        for form in [voice.name, voice.name.uppercased(), voice.id, voice.id.uppercased()] {
            guard case .resolved(let r) = KokoroVoiceCatalog.resolve(form) else {
                return XCTFail("\(form) failed to resolve")
            }
            XCTAssertEqual(r.id, voice.id, "\(form) resolved to the wrong voice")
        }
    }

    /// A catalogued-but-not-served voice (e.g. Japanese/Chinese without the
    /// phonemizer) must resolve to `.unavailable` WITH a reason — that reason is
    /// what the 400 body returns so a client learns why, not just that it failed.
    func testUnavailableVoiceReportsAReason() throws {
        let unavailable = KokoroVoiceCatalog.all.first { voice in
            !KokoroVoiceCatalog.available.contains(where: { $0.id == voice.id })
                && KokoroVoiceCatalog.isInstalled(voice.id)
        }
        guard let unavailable else {
            throw XCTSkip("this build serves every installed voice — nothing to assert")
        }
        switch KokoroVoiceCatalog.resolve(unavailable.id) {
        case .unavailable(let voice, let reason):
            XCTAssertEqual(voice.id, unavailable.id)
            XCTAssertFalse(reason.isEmpty, "unavailable voice must carry a human reason")
        default:
            XCTFail("\(unavailable.id) is installed but not served → must be .unavailable")
        }
    }

    /// The error payload for an unknown voice tells the client what it COULD ask
    /// for. That list must be non-empty and every entry must itself resolve — an
    /// error that suggests a voice which also fails would be a dead end.
    func testAvailableNamesAreNonEmptyAndAllResolvable() {
        let names = KokoroVoiceCatalog.availableNames
        XCTAssertFalse(names.isEmpty, "an unknown-voice 400 must offer real alternatives")
        for name in names {
            guard case .resolved = KokoroVoiceCatalog.resolve(name) else {
                return XCTFail("suggested voice \(name) does not itself resolve")
            }
        }
    }

    /// The default advertised by `GET /voices` must itself be servable — a
    /// default that 400s would break every caller that omits `voice`.
    func testDefaultVoiceIsServable() {
        switch KokoroVoiceCatalog.resolve(KokoroVoiceCatalog.defaultName) {
        case .resolved: break
        default: XCTFail("the advertised default voice is not servable")
        }
    }

    func testSourceBundleResolvesCopiedHelperScripts() throws {
        let resources = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicehub-resources-\(UUID().uuidString)")
        let scripts = resources.appendingPathComponent("VoiceHubScripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: resources) }
        let helper = scripts.appendingPathComponent("voicehub-speak.sh")
        XCTAssertTrue(FileManager.default.createFile(atPath: helper.path, contents: Data()))

        XCTAssertEqual(
            Paths.resourceScript("voicehub-speak.sh", resourcesURL: resources),
            helper.path
        )
    }

    func testSubprocessEnvironmentPreservesPublicOverrides() {
        let base = [
            "HOME": "/tmp/example-home",
            "PATH": "/tmp/example-bin:/usr/bin",
            "VOICEHUB_MODELS_ROOT": "/tmp/example-models",
            "VOICEHUB_MPV": "/tmp/example-mpv",
        ]

        let environment = Services.subprocessEnvironment(
            baseEnvironment: base,
            bundleRoot: nil
        )

        XCTAssertEqual(environment["VOICEHUB_MODELS_ROOT"], "/tmp/example-models")
        XCTAssertEqual(environment["VOICEHUB_MPV"], "/tmp/example-mpv")
        XCTAssertEqual(environment["PATH"], "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
        XCTAssertEqual(environment["PYTHONDONTWRITEBYTECODE"], "1")
    }

    /// STT tail drop (1.4.2): whisper was launched without VOICEHUB_HOME, so the
    /// bundled wrapper took its source-install VAD path and cut speech after a
    /// pause. The decoder must receive the bundle environment.
    func testWhisperCommandReceivesBundleEnvironment() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicehub-whisper-env-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("whisper-env-fixture")
        try Data("#!/bin/sh\nprintf '%s\\n' \"home=${VOICEHUB_HOME:-unset}\"\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let environment = Services.subprocessEnvironment(
            baseEnvironment: ["HOME": "/tmp/example-home", "PATH": "/usr/bin:/bin"],
            bundleRoot: "/tmp/Example.app/Contents/Resources/VoiceHub_HOME"
        )
        XCTAssertEqual(
            Services.runWhisperCommand(executableURL: executable, arguments: [], environment: environment),
            .transcript("home=/tmp/Example.app/Contents/Resources/VoiceHub_HOME")
        )
    }

    func testWhisperCommandUsesGuardrailWrapperForBundledAndExternalDecoders() {
        let arguments = Services.whisperArguments(audioFile: "/speech.wav", modelPath: "/large-v3.bin", language: "auto")
        let bundled = Services.whisperDecoderInvocation(wrapper: "/bundle/bin/whisper", cli: "/bundle/bin/whisper", arguments: arguments)
        XCTAssertEqual(bundled.wrapper.path, "/bundle/bin/whisper")
        XCTAssertEqual(bundled.arguments, arguments)

        let external = Services.whisperDecoderInvocation(wrapper: "/share/build/whisper_wrapper.sh", cli: "/external bin/whisper-cli", arguments: arguments)
        XCTAssertEqual(external.wrapper.path, "/share/build/whisper_wrapper.sh")
        XCTAssertEqual(external.arguments, ["--voicehub-decoder", "/external bin/whisper-cli"] + arguments)
    }

    func testSilenceDetectOutputParses() {
        let output = """
        [silencedetect @ 0x1] silence_start: 44.758812
        [silencedetect @ 0x1] silence_end: 45.120812 | silence_duration: 0.362
        [silencedetect @ 0x1] silence_start: 47.138
        [silencedetect @ 0x1] silence_end: 48.53425 | silence_duration: 1.396
        """
        let silences = Services.parsedSilences(output)
        XCTAssertEqual(silences.count, 2)
        XCTAssertEqual(silences[1].start, 47.138, accuracy: 0.001)
        XCTAssertEqual(silences[1].end, 48.53425, accuracy: 0.001)
    }

    /// Chunks end inside the longest pause of each 15–30 s window, never mid-phrase
    /// when a pause exists; a pause-free window falls back to a hard 30 s cut.
    func testPauseAlignedCutPointsPreferLongestPauseInWindow() {
        let silences: [(start: Double, end: Double)] = [
            (10, 11),       // before the 15 s minimum — ignored
            (20, 20.4),     // short pause
            (26, 27.6),     // longest in window → cut at 26.8
            (40, 41),       // next window [41.8, 56.8] has nothing → hard cut at 56.8
        ]
        let cuts = Services.pauseAlignedCutPoints(duration: 70, silences: silences)
        XCTAssertEqual(cuts.count, 2)
        XCTAssertEqual(cuts[0], 26.8, accuracy: 0.001)
        XCTAssertEqual(cuts[1], 56.8, accuracy: 0.001)
        XCTAssertTrue(Services.pauseAlignedCutPoints(duration: 30, silences: silences).isEmpty)
    }

    func testWhisperCommandTreatsEmptySuccessfulOutputAsNoSpeech() throws {
        let executable = try makeWhisperFixture(output: "", exitStatus: 0)

        XCTAssertEqual(
            Services.runWhisperCommand(executableURL: executable, arguments: []),
            .noSpeech
        )
    }

    func testWhisperCommandRejectsOutputFromFailedDecoder() throws {
        let executable = try makeWhisperFixture(output: "partial output", exitStatus: 42)

        XCTAssertEqual(
            Services.runWhisperCommand(executableURL: executable, arguments: []),
            .failed(exitStatus: 42)
        )
    }

    func testWhisperCommandReturnsTrimmedTranscriptOnSuccess() throws {
        let executable = try makeWhisperFixture(output: "  decoded speech  ", exitStatus: 0)

        XCTAssertEqual(
            Services.runWhisperCommand(executableURL: executable, arguments: []),
            .transcript("decoded speech")
        )
    }

    // Synthetic text, not the incident recording: five exact copies of a
    // two-sentence period longer than the wrapper's 12-word maximum, then a
    // distinct ending. Keep both the words before it and its ending.
    private let loopIntro = "First, check the inventory."
    private let loopPeriod = "The silver compass was beside the map. Please leave both on the wooden table."
    private let loopTail = "The meeting starts after lunch."
    private let secondPass = ["initial", "chunk_000.wav", "chunk_001.wav", "chunk_002.wav"]

    private func whisperLoopText(copies: Int) -> String {
        ([loopIntro] + Array(repeating: loopPeriod, count: copies) + [loopTail]).joined(separator: " ")
    }

    func testWhisperChunkRetryCorrectsExactLoopAndKeepsDistinctEnding() throws {
        let chunks = [loopIntro, loopPeriod, loopTail]
        let (result, passes) = try decodeWhisperLoopFixture(first: whisperLoopText(copies: 5), chunks: chunks)
        XCTAssertEqual(result, .transcript(whisperLoopText(copies: 1)))
        XCTAssertEqual(passes, secondPass)
    }

    func testWhisperChunkRetryHandlesMixedPeriodAndKeepsThreeSpokenRepeatsAndTail() throws {
        // Real synthetic replay: GX ended A B B / A B B B B, while the Mac
        // wrapper returned A B B / A B B / A B. Only independent, shorter
        // decodes restore all three full A B passages and the final sentence.
        let a = "Here is the note about the orange marker."
        let b = "The orange marker belongs on the second shelf, beside the blue envelope. Leave a little room for the new labels."
        let passage = [a, b].joined(separator: " ")
        let chunks = ["\(loopIntro) \(passage)", passage, passage, loopTail]
        for primary in [[loopIntro, a, b, b, a, b, b, b, b],
                        [loopIntro, a, b, b, a, b, b, a, b]] {
            let first = primary.joined(separator: " ")
            let (result, passes) = try decodeWhisperLoopFixture(first: first, chunks: chunks)
            XCTAssertEqual(result, .transcript(chunks.joined(separator: " ")))
            XCTAssertEqual(passes, secondPass + ["chunk_003.wav"])
        }
        let first = [loopIntro, a, b, b, a, b, b, b, b].joined(separator: " ")
        for ambiguous in [[chunks[0], "\(passage) \(passage)", loopTail],
                          [chunks[0], passage, "\(passage) \(passage) \(loopTail)"],
                          [chunks[0], passage.replacingOccurrences(of: "orange", with: "blue"), passage, loopTail]] {
            let (rejected, _) = try decodeWhisperLoopFixture(first: first, chunks: ambiguous)
            XCTAssertEqual(rejected, .transcript(first))
        }
    }

    func testWhisperChunkRetryDoesNotRunForGenuineRepeatOrOrdinarySpeech() throws {
        let shortPeriod = Array(repeating: "Check the label again.", count: 20).joined(separator: " ")
        for text in [whisperLoopText(copies: 3), whisperLoopText(copies: 1), shortPeriod] {
            let (result, passes) = try decodeWhisperLoopFixture(first: text, chunks: [loopIntro, loopPeriod, loopTail])
            XCTAssertEqual(result, .transcript(text))
            XCTAssertEqual(passes, ["initial"])
        }
    }

    func testWhisperChunkRetryFailsOpenIfChunksAgreeOrLoseOrChangeKnownSpeech() throws {
        let first = whisperLoopText(copies: 5)
        let allRepeats = Array(repeating: loopPeriod, count: 5).joined(separator: " ")
        for chunks in [[loopIntro, allRepeats, loopTail],
                       [loopIntro, loopPeriod, "The meeting starts before lunch."],
                       ["Check the supplies.", loopPeriod, loopTail],
                       [loopIntro, loopPeriod, ""], [loopIntro, loopPeriod, nil]] {
            let (result, passes) = try decodeWhisperLoopFixture(first: first, chunks: chunks)
            XCTAssertEqual(result, .transcript(first))
            XCTAssertEqual(passes, secondPass)
        }
    }

    func testWhisperChunkRetryCannotReplaceLoopEndingWithAShorterPrefix() throws {
        let first = ([loopIntro] + Array(repeating: loopPeriod, count: 5)).joined(separator: " ")
        // The primary never got past the loop. Without a distinct ending, a
        // shorter decode could simply have missed speech in the later audio.
        let (result, passes) = try decodeWhisperLoopFixture(first: first, chunks: [loopIntro, loopPeriod])
        XCTAssertEqual(result, .transcript(first))
        XCTAssertEqual(passes, Array(secondPass.prefix(3)))
    }

    func testWhisperChunkRetryKeepsOriginalIfRetryStillLoops() throws {
        let first = whisperLoopText(copies: 6)
        let repeated = Array(repeating: loopPeriod, count: 5).joined(separator: " ")
        let (result, passes) = try decodeWhisperLoopFixture(first: first, chunks: [loopIntro, repeated, loopTail])
        XCTAssertEqual(result, .transcript(first))
        XCTAssertEqual(passes, secondPass)
    }

    func testWhisperChunkRetryHonorsCancellationBeforeReplacingOutput() throws {
        let token = TranscriptionCanceller()
        let (result, passes) = try decodeWhisperLoopFixture(
            first: whisperLoopText(copies: 5), chunks: [loopIntro, loopPeriod, loopTail], cancelBeforeReturning: token
        )
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(passes, secondPass)
    }

    func testWhisperRetryBudgetCountsQueueWait() {
        let submittedAt = 100.0
        let wavBytes = 44 + 69 * 32_000
        let budget = WhisperRetryBudget.server(submittedAt: submittedAt, audioBytes: wavBytes, slot: WhisperRetrySlot())
        XCTAssertEqual(budget.deadline - submittedAt, 49.5)
        XCTAssertTrue(budget.permitsRetry(firstPassSeconds: 18, at: submittedAt + 18))
        XCTAssertFalse(budget.permitsRetry(firstPassSeconds: 18, at: submittedAt + 36))
    }

    func testWhisperRetrySlotLatchesArrivalEvenBetweenHelpers() {
        let slot = WhisperRetrySlot()
        slot.admit()
        slot.admit()
        XCTAssertNil(slot.tryRetry(cutoff: .infinity) { _ in XCTFail("two requests admitted") })
        slot.finish()
        let result = slot.tryRetry(cutoff: .infinity) { retry in
            XCTAssertFalse(retry.isPreempted)
            slot.admit()
            slot.finish()
            XCTAssertTrue(retry.isPreempted)
            do {
                try retry.launch(Process()) { XCTFail("preempted retry launched") }
                XCTFail("preempted retry was not rejected")
            } catch is WhisperRetry.Stopped {
                // Expected: a new request stays latched after it finishes.
            } catch {
                XCTFail("unexpected launch error: \(error)")
            }
            return "speculative transcript"
        }
        XCTAssertNil(result)
        XCTAssertEqual(slot.tryRetry(cutoff: .infinity) { _ in "uncontended retry" }, "uncontended retry")
        slot.finish()
    }

    func testWhisperJobAdmissionInterruptsSpeculativeHelperBeforeNextJobRuns() throws {
        let jobs = JobManager(caps: [.whisper: 1])
        let launched = expectation(description: "speculative helper launched")
        let firstDone = expectation(description: "first pass published")
        let secondDone = expectation(description: "next primary finished")
        let first = try XCTUnwrap(jobs.submit(kind: .stt, engine: .whisper, work: {
            let swiftRetry = jobs.whisperRetrySlot.tryRetry(cutoff: .infinity) { retry in
                let helper = Process()
                helper.executableURL = URL(fileURLWithPath: "/bin/sleep")
                helper.arguments = ["12"]
                do { try Services.runBounded(helper, timeout: 10, retry: retry) }
                catch { XCTFail("could not start the retry helper: \(error)"); return }
                launched.fulfill()
                helper.waitUntilExit()
                retry.clear()
                XCTAssertEqual(helper.terminationStatus, 124)
            }
            XCTAssertNil(swiftRetry, "new Whisper admission must invalidate the whole retry")
            return JobOutcome(text: "first pass")
        }, onComplete: { job in
            XCTAssertEqual(job.text, "first pass")
            firstDone.fulfill()
        }))
        wait(for: [launched], timeout: 4)
        _ = try XCTUnwrap(jobs.submit(kind: .stt, engine: .whisper, work: {
            XCTAssertEqual(jobs.snapshot(id: first.id)?.text, "first pass")
            return JobOutcome(text: "next primary")
        }, onComplete: { job in
            XCTAssertEqual(job.text, "next primary")
            secondDone.fulfill()
        }))
        wait(for: [firstDone, secondDone], timeout: 4)
    }

    func testWhisperCommandWithoutChunkRetryLeavesOutputAlone() throws {
        let first = whisperLoopText(copies: 5)
        let (result, passes) = try decodeWhisperLoopFixture(first: first, chunks: nil)
        XCTAssertEqual(result, .transcript(first))
        XCTAssertEqual(passes, ["initial"])
    }

    private func decodeWhisperLoopFixture(first: String, chunks: [String?]?,
                                          cancelBeforeReturning token: TranscriptionCanceller? = nil
    ) throws -> (TranscriptionResult, [String]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicehub-whisper-loop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("whisper-cli")
        let script = """
        #!/bin/sh
        case "$*" in
          '-m fixture-model -f fixture-audio --no-timestamps -l auto') name=initial ;;
          '-m fixture-model -f chunk_00'[0123]'.wav --no-timestamps -l auto') name="$4" ;;
          *) printf 'unexpected\\n' >> "$0.calls"; exit 99 ;;
        esac
        printf '%s\\n' "$name" >> "$0.calls"
        exec /bin/cat "$0.$name"
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data(first.utf8).write(to: root.appendingPathComponent("whisper-cli.initial"))
        let names = chunks?.indices.map { String(format: "chunk_%03d.wav", $0) } ?? []
        for (name, text) in zip(names, chunks ?? []) {
            if let text { try Data(text.utf8).write(to: root.appendingPathComponent("whisper-cli.\(name)")) }
        }
        func arguments(_ audio: String) -> [String] {
            Services.whisperArguments(audioFile: audio, modelPath: "fixture-model", language: "auto")
        }
        let retry: ((WhisperRetry) -> [TranscriptionResult])? = chunks.map { _ in
            { _ in
                let results = names.map { Services.runWhisperCommand(executableURL: executable, arguments: arguments($0)) }
                token?.cancel()
                return results
            }
        }
        let result = Services.runWhisperCommand(executableURL: executable, arguments: arguments("fixture-audio"),
                                                canceller: token, retryChunks: retry)
        let calls = try String(contentsOf: root.appendingPathComponent("whisper-cli.calls"), encoding: .utf8)
        return (result, calls.split(whereSeparator: \.isNewline).map(String.init))
    }

    func testCancelledNormalizationCannotRecreateDiscardedOutput() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicehub-normalize-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("normalize-fixture")
        let output = root.appendingPathComponent("normalized.wav")
        let script = "#!/bin/sh\ntrap '' TERM\nsleep 0.2\nprintf audio > \"$1\"\n"
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: executable.path
        )
        let canceller = TranscriptionCanceller()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            canceller.cancel()
        }

        let succeeded = Services.runNormalizationCommand(
            executableURL: executable,
            arguments: [output.path],
            outputPath: output.path,
            canceller: canceller
        )

        XCTAssertFalse(succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testChunkAggregationPropagatesFailureInsteadOfAcceptingPartialText() {
        XCTAssertEqual(
            Services.aggregateChunkTranscriptions([
                .transcript("first chunk"),
                .failed(exitStatus: 42),
                .transcript("third chunk"),
            ]),
            .failed(exitStatus: 42)
        )
    }

    func testChunkAggregationPreservesIntentionalAllSilentOutcome() {
        XCTAssertEqual(
            Services.aggregateChunkTranscriptions([.noSpeech, .noSpeech]),
            .noSpeech
        )
    }

    func testLongFormFallbackIsReservedForChunkFailure() {
        XCTAssertTrue(Services.shouldFallbackFromChunkedResult(.failed(exitStatus: 1)))
        XCTAssertFalse(Services.shouldFallbackFromChunkedResult(.noSpeech))
        XCTAssertFalse(Services.shouldFallbackFromChunkedResult(.transcript("speech")))
        XCTAssertFalse(Services.shouldFallbackFromChunkedResult(.cancelled))
    }

    func testNoSpeechCallerPoliciesRemainSuccessfulAndQuiet() {
        let server = Services.sttJobOutcome(for: .noSpeech)
        XCTAssertEqual(server.text, "")
        XCTAssertNil(server.error)
        XCTAssertEqual(
            Services.desktopTranscriptionDisposition(for: .noSpeech),
            .finishSilently
        )
    }

    func testFailedTranscriptionCallerPoliciesRemainFailed() {
        let server = Services.sttJobOutcome(for: .failed(exitStatus: 42))
        XCTAssertNil(server.text)
        XCTAssertEqual(server.error, "transcription failed (status 42)")
        XCTAssertEqual(
            Services.desktopTranscriptionDisposition(for: .failed(exitStatus: 42)),
            .failed(exitStatus: 42)
        )
    }

    private func makeWhisperFixture(output: String, exitStatus: Int) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicehub-whisper-command-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("whisper-fixture")
        let escapedOutput = output.replacingOccurrences(of: "'", with: "'\\''")
        let script = "#!/bin/sh\nprintf '%s\\n' '\(escapedOutput)'\nexit \(exitStatus)\n"
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: executable.path
        )
        return executable
    }

    func testPiperVoiceMustExistBeforeSynthesis() throws {
        let voices = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicehub-piper-voices-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: voices, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: voices) }
        try Data("onnx".utf8).write(to: voices.appendingPathComponent("known.onnx"))
        try Data("{}".utf8).write(to: voices.appendingPathComponent("known.onnx.json"))

        XCTAssertEqual(Services.resolvePiperVoice("known", voicesDirectory: voices.path), "known")
        XCTAssertNil(Services.resolvePiperVoice("missing", voicesDirectory: voices.path))
        XCTAssertNil(Services.resolvePiperVoice("../known", voicesDirectory: voices.path))
    }

    func testContentLengthValidationRejectsMalformedNegativeAndOversizedValues() {
        XCTAssertEqual(VoiceModelsServer.validatedContentLength([], maximum: 10).length, 0)
        XCTAssertEqual(VoiceModelsServer.validatedContentLength(["7"], maximum: 10).length, 7)
        for malformed in ["not-a-number", "-1", "-0", "+1", "1 0", "１"] {
            XCTAssertEqual(
                VoiceModelsServer.validatedContentLength([malformed], maximum: 10).status,
                400,
                "unexpectedly accepted \(malformed)"
            )
        }
        XCTAssertEqual(VoiceModelsServer.validatedContentLength(["11"], maximum: 10).status, 413)
        XCTAssertEqual(VoiceModelsServer.validatedContentLength(["7", "7"], maximum: 10).status, 400)
        XCTAssertEqual(VoiceModelsServer.validatedContentLength(["7", "8"], maximum: 10).status, 400)
        XCTAssertEqual(VoiceModelsServer.validatedRequestFraming(
            contentLengths: [], transferEncodings: ["chunked"], maximum: 10).status, 400)
        XCTAssertEqual(VoiceModelsServer.validatedRequestFraming(
            contentLengths: ["1"], transferEncodings: ["identity"], maximum: 10).status, 400)
        XCTAssertEqual(VoiceModelsServer.validatedRequestFraming(
            contentLengths: ["1"], transferEncodings: [],
            malformedHeaders: true, maximum: 10).status, 400)
    }

    /// The decision needs only the path and headers, so a refused upload is
    /// answered before any body exists (the listener calls it pre-body).
    func testAuthorizationRejectsFromHeadersAlone() throws {
        let salt = Data(repeating: 7, count: 16)
        let key = APIKey(id: "0a1b2c3d", name: "remote", scopes: [.stt], createdAt: Date(),
                         expiresAt: nil, revokedAt: nil, salt: salt,
                         hash: APIKeySecret.digest(of: "required-token", salt: salt), legacy: true)
        func decide(_ path: String, _ headers: [String: String]) -> APIAuthDecision {
            APIAuthorizer.decide(path: path, presentedToken: APIAuthorizer.presentedToken(headers: headers),
                                 peer: .lan, requireLocalKey: false, keys: [key], now: Date())
        }
        let denied = decide("/stt", [:])
        XCTAssertEqual(APIAuthorizer.response(for: denied, path: "/stt")?.status, 401)
        XCTAssertEqual(decide("/stt", ["authorization": "Bearer required-token"]), .allow(key.caller))
        XCTAssertNil(APIAuthorizer.response(for: decide("/health", [:]), path: "/health"))
    }

    func testBrowserOriginIsRefusedOnEveryRoute() {
        // A web page POSTing no-cors to 127.0.0.1 (or via DNS rebinding) always
        // carries Origin; native clients never do.
        XCTAssertEqual(VoiceModelsServer.browserOriginPreflight(
            headers: ["origin": "https://evil.example"])?.status, 403)
        XCTAssertEqual(VoiceModelsServer.browserOriginPreflight(
            headers: ["origin": "null"])?.status, 403)
        XCTAssertNil(VoiceModelsServer.browserOriginPreflight(
            headers: ["authorization": "Bearer t", "content-type": "application/json"]))
    }

    func testEndpointBodyAndConnectionAdmissionLimits() {
        XCTAssertEqual(VoiceModelsServer.maximumBodyBytes(for: "/tts"), 1 * 1024 * 1024)
        XCTAssertEqual(
            VoiceModelsServer.maximumBodyBytes(for: "/stt"),
            VoiceModelsServer.maximumRequestBodyBytes)
        XCTAssertEqual(VoiceModelsServer.maximumBodyBytes(for: "/health"), 0)
        XCTAssertNil(VoiceModelsServer.connectionAdmissionStatus(activeConnections: 15))
        XCTAssertEqual(VoiceModelsServer.connectionAdmissionStatus(activeConnections: 16), 503)
        XCTAssertNil(VoiceModelsServer.bodyAdmissionStatus(
            reservedBytes: 0, requestedBytes: VoiceModelsServer.maximumRequestBodyBytes))
        XCTAssertEqual(VoiceModelsServer.bodyAdmissionStatus(
            reservedBytes: 1, requestedBytes: VoiceModelsServer.maximumRequestBodyBytes), 503)
        XCTAssertGreaterThan(VoiceModelsServer.requestHeaderTimeoutSeconds, 0)
        XCTAssertGreaterThan(VoiceModelsServer.requestBodyProgressTimeoutSeconds, 0)
    }

    /// A connection that never became ready is closed at the deadline instead
    /// of being sent a 408 whose completion never fires (1.6.30 leak: requests
    /// to this Mac's own Tailscale address held all 16 slots for good).
    func testOnlyReadyConnectionsAreSentAResponse() {
        XCTAssertTrue(VoiceModelsServer.canDeliver(.ready))
        let reset = NWError.posix(.ECONNRESET)
        for state: NWConnection.State in [.setup, .preparing, .waiting(reset), .failed(reset), .cancelled] {
            XCTAssertFalse(VoiceModelsServer.canDeliver(state), "\(state)")
        }
    }

    func testWhisperModelResolutionRequiresAnInstalledSafeModel() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicehub-whisper-resolution-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = root.appendingPathComponent("ggml-large-v3.bin")
        try Data().write(to: model)
        let file = try FileHandle(forWritingTo: model)
        try file.truncate(atOffset: UInt64(ModelCatalog.largeV3Bytes))
        try file.close()

        XCTAssertEqual(ModelCatalog.resolveWhisperModel("large-v3", directory: root.path)?.rawValue,
                       "large-v3")
        XCTAssertNil(ModelCatalog.resolveWhisperModel("base.en", directory: root.path))
        XCTAssertNil(ModelCatalog.resolveWhisperModel("../../outside", directory: root.path))
    }

    func testWhisperRejectsCorruptAndNonRegularAssets() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicehub-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = root.appendingPathComponent("ggml-large-v3.bin")
        try Data().write(to: model)
        XCTAssertNil(ModelCatalog.resolveWhisperModel("large-v3", directory: root.path))
        try Data("truncated".utf8).write(to: model)
        XCTAssertNil(ModelCatalog.resolveWhisperModel("large-v3", directory: root.path))
        try FileManager.default.removeItem(at: model)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        XCTAssertNil(ModelCatalog.resolveWhisperModel("large-v3", directory: root.path))
    }

    func testFreshHealthRequiresModelAndExecutableNotOnlyEnabledFlag() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicehub-health-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let enabled = ModelEnabledState(whisper: true, kokoro: true, piper: true)
        func health(_ executable: String = "/usr/bin/true", _ state: ModelEnabledState? = nil) -> [String: Bool] {
            ModelCatalog.callableEngines(enabled: state ?? enabled,
                whisperDirectory: root.path, whisperExecutable: executable, kokoro: false, piper: false)
        }
        XCTAssertEqual(health(), ["whisper": false, "kokoro": false, "piper": false])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = root.appendingPathComponent("ggml-large-v3.bin")
        try Data().write(to: model)
        XCTAssertEqual(health()["whisper"], false)
        let file = try FileHandle(forWritingTo: model)
        try file.truncate(atOffset: UInt64(ModelCatalog.largeV3Bytes))
        try file.close()
        XCTAssertEqual(health()["whisper"], true) // size preflight, not a hash certification
        XCTAssertEqual(health("/nonexistent/whisper")["whisper"], false)
        XCTAssertEqual(health("/usr/bin/true", ModelEnabledState(whisper: false, kokoro: false, piper: false))["whisper"], false)
    }

    #if !os(Linux)  // macOS app only: the widget bridge is not built on Linux
    func testWidgetBridgeUsesAppSupportOverride() {
        let isolated = "/tmp/voicehub-isolated-\(UUID().uuidString)"
        XCTAssertEqual(VoiceWidgetBridge.directory(environment: [
            "VOICEHUB_APP_SUPPORT_DIR": isolated, "HOME": "/not-the-real-home"
        ]).path, isolated)
        XCTAssertNotEqual(VoiceWidgetBridge.directory(environment: [:]).path, isolated)
    }
    #endif

    // MARK: - API key authentication

    /// No keys and no key presented = the same-Mac behavior callers rely on
    /// (Hermes posts to 127.0.0.1 without a key). A regression here would
    /// silently break every established local integration.
    func testKeylessLoopbackStaysOpenByDefault() {
        for path in ["/stt", "/tts", "/voices", "/jobs", "/v1/models"] {
            XCTAssertEqual(APIAuthorizer.decide(path: path, presentedToken: nil, peer: .loopback,
                                                requireLocalKey: false, keys: [], now: Date()),
                           .allow(.local), path)
        }
    }

    /// Both documented headers carry a key; the Bearer scheme is
    /// case-insensitive and surrounding spaces are ignored.
    func testKeyHeadersAreParsedLikeTheOldToken() {
        XCTAssertEqual(APIAuthorizer.presentedToken(headers: ["authorization": "Bearer abc"]), "abc")
        XCTAssertEqual(APIAuthorizer.presentedToken(headers: ["authorization": "bearer  abc "]), "abc")
        XCTAssertEqual(APIAuthorizer.presentedToken(headers: ["x-voice-hub-token": " abc "]), "abc")
        XCTAssertNil(APIAuthorizer.presentedToken(headers: ["authorization": "Basic abc"]))
        XCTAssertNil(APIAuthorizer.presentedToken(headers: ["authorization": "Bearer   "]))
        XCTAssertNil(APIAuthorizer.presentedToken(headers: [:]))
    }
}
