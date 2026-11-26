import Foundation
import XCTest
import VoiceHubControl

/// Real-app-state scenarios (round-2 review fixes). Each runs in its own
/// `VoiceHubScenarios` process with a temporary Application Support folder,
/// model folder and settings domain, drives the real control handlers and
/// dictation pipeline, and prints what it observed.
final class ScenarioTests: XCTestCase {
    private struct ScenarioError: Error {}

    func testMicrophoneSafetyUsesRealRecordingOwner() throws {
        let result = try run("microphone-safety")
        let rows = try XCTUnwrap(result["rows"]?.arrayValue)
        XCTAssertEqual(rows.count, 26)
        XCTAssertEqual(result["late_safe"], true)
        XCTAssertEqual(result["recovered_state"], "failed")
        XCTAssertEqual(result["recovered_dispatches"], 0)
        XCTAssertEqual(result["recovered_kept"], true)
        XCTAssertEqual(result["retry"]?["queued"], true)
        XCTAssertEqual(result["retry"]?["safe_insertion"], true)
        XCTAssertEqual(result["retry"]?["failure_cleared"], true)
        XCTAssertEqual(result["retry"]?["dispatches"], 1)
        for row in rows {
            let label = row.encodedString()
            let valid = row["valid"] == true
            if row["fault"] == "timer" { XCTAssertEqual(row["timer_stopped"], true, label) }
            let beforeStop = ["stop-race", "final-write", "empty"].contains(row["fault"]?.stringValue ?? "")
            XCTAssertEqual(row["recording"], .bool(valid || beforeStop), label)
            XCTAssertEqual(row["dispatches"], .int(valid ? 1 : 0), label)
            if ["stopped", "lost", "write", "stall", "stop-race", "final-write", "empty", "switched", "timer"].contains(row["fault"]?.stringValue ?? "") {
                XCTAssertEqual(row["state"], "failed", label)
                XCTAssertEqual(row["insertion"], "none", label)
                XCTAssertEqual(row["kept"], true, label)
                XCTAssertEqual(row["manifest"], true, label)
            }
            if row["fault"] == "missing" { XCTAssertEqual(row["starts"], 0, label) }
            if !valid { XCTAssertFalse(row["notice"]?.stringValue?.isEmpty ?? true, label) }
        }
    }

    func testRelaunchDropsOnlyCaptureFailuresWithoutAudio() throws {
        let result = try run("capture-failure-recovery")
        XCTAssertEqual(result["empty_wav_has_no_frames"], true)
        XCTAssertEqual(result["partial_wav_has_frames"], true)
        for key in ["first_launch", "second_launch"] {
            let run = try XCTUnwrap(result[key])
            XCTAssertEqual(run["empty_job_removed"], true, key)
            XCTAssertEqual(run["empty_files_removed"], true, key)
            XCTAssertEqual(run["partial_job_failed"], true, key)
            XCTAssertEqual(run["partial_audio_kept"], true, key)
            XCTAssertEqual(run["only_partial_persisted"], true, key)
        }
        XCTAssertEqual(result["dispatches_before_retry"], 0)
        XCTAssertEqual(result["partial_retries"], true)
        XCTAssertEqual(result["dispatches_after_retry"], 1)
        XCTAssertEqual(result["empty_only_queue_cleared"], true)
        XCTAssertEqual(result["empty_only_manifest_removed"], true)
    }

    private func run(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> JSONValue {
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("VoiceHubScenarios")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            XCTFail("VoiceHubScenarios is not built next to the test bundle; run swift build", file: file, line: line)
            throw ScenarioError()
        }
        let process = Process()
        process.executableURL = binary
        process.arguments = [name]
        let catalog = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("kokoro-voices.json")
        var environment = ProcessInfo.processInfo.environment
        environment["VOICEHUB_SCENARIO_VOICE_CATALOG"] = catalog.path
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + 90) { if process.isRunning { process.terminate() } }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "scenario \(name) exited badly", file: file, line: line)
        let last = String(decoding: data, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
        let value = try JSONValue.decode(Data(last.utf8))
        XCTAssertNil(value["error"], "scenario \(name): \(value.encodedString())", file: file, line: line)
        return value
    }

    func testFreshAndSavedLanguagesAndRetiredVoiceRequests() throws {
        let r = try run("speech-setup")
        XCTAssertEqual(r["fresh_language"], "auto")
        XCTAssertEqual(r["saved_languages"], ["en", "fr", "es", "auto"])
        XCTAssertEqual(r["missing_language"], "auto")
        for route in ["native", "openai"] {
            XCTAssertEqual(r[route]?["status"], 400)
            XCTAssertEqual(r[route]?["error"], "unknown voice")
        }
        XCTAssertEqual(r["retired_model"]?["status"], 400)
        XCTAssertEqual(r["retired_model"]?["code"], "model_not_found")
    }

    func testAppOpenPreservesBothOffAndReturnsFromSettings() throws {
        let r = try run("dashboard-navigation")
        XCTAssertEqual(r["settings_before_open"], true)
        XCTAssertEqual(r["open"]?["ok"], true)
        XCTAssertEqual(r["open"]?["result"]?["opened"], true)
        XCTAssertEqual(r["settings_after_open"], false)
        XCTAssertEqual(r["window_requests"], 2)
        XCTAssertEqual(r["dock"], false)
        XCTAssertEqual(r["menu_bar"], false)
        XCTAssertEqual(r["saved_dock"], false)
        XCTAssertEqual(r["saved_menu_bar"], false)
    }

    func testClipboardFallbackKeepsHeldTranscriptAndAudioUntilDiscard() throws {
        let r = try run("copied-transcript-held")
        for key in ["first_hold", "second_hold"] {
            let held = r[key]
            XCTAssertEqual(held?["present"], true, key)
            XCTAssertEqual(held?["state"], "ready", key)
            XCTAssertEqual(held?["transcript"], "held clipboard fallback sample", key)
            XCTAssertEqual(held?["manifest_transcript"], "held clipboard fallback sample", key)
            XCTAssertEqual(held?["audio_kept"], true, key)
            XCTAssertEqual(held?["needs_insert"], true, key)
            XCTAssertEqual(held?["error"], r["expected_notice"], key)
        }
        XCTAssertEqual(r["after_discard"]?["present"], false)
        XCTAssertEqual(r["after_discard"]?["audio_kept"], false)
        XCTAssertEqual(r["manifest_has_job"], false)
    }

    func testDiscardClearsOnlyTheLastManualInsertNotice() throws {
        let r = try run("discard-manual-insert-notice")
        XCTAssertEqual(r["after_queued"], r["expected_notice"])
        XCTAssertEqual(r["after_first"], r["expected_notice"])
        XCTAssertEqual(r["second_kept"], true)
        XCTAssertEqual(r["after_last"], "")
        XCTAssertEqual(r["idle"], true)
        XCTAssertEqual(r["removed"], true)
        XCTAssertEqual(r["after_last_with_pending"], "")
        XCTAssertEqual(r["pending_kept"], true)
        XCTAssertEqual(r["failure_notice_kept"], true)
        XCTAssertEqual(r["failed_job_kept"], true)
        XCTAssertEqual(r["copied_notice_kept"], true)
        XCTAssertEqual(r["after_warning"], r["expected_warning"])
        XCTAssertEqual(r["after_late_callback"], r["expected_warning"])
    }

    func testUnsupportedSTTLanguagesFailBeforeEngineOrQueueAdmission() throws {
        let result = try run("stt-languages")
        let rows = try XCTUnwrap(result["rows"]?.arrayValue)
        XCTAssertEqual(rows.count, 28)
        for row in rows {
            let language = try XCTUnwrap(row["language"]?.stringValue)
            XCTAssertEqual(row["status"], 400, row.encodedString())
            if ["xx", "en-US", "English", "EN", " en", "--help"].contains(language) {
                XCTAssertEqual(row["error"], .string("unsupported language code \(language)"))
            } else {
                // Valid (including empty/default) gets past language validation;
                // the deliberately missing model stops before any speech work.
                XCTAssertTrue(row["error"]?.stringValue?.hasPrefix("unknown model") == true, row.encodedString())
            }
        }
        XCTAssertEqual(result["jobs"], 0)
    }

    // MARK: 1. Whisper off never discards dictation

    func testTurningWhisperOffIsRefusedWhileDictationIsRecordingOrQueued() throws {
        let r = try run("whisper-off-busy")
        XCTAssertEqual(r["whisper_on_at_start"], true)
        for (command, after) in [("models_enable", "after_models_enable"), ("settings_set", "after_settings_set")] {
            XCTAssertEqual(r[command]?["ok"], false, command)
            XCTAssertEqual(r[command]?["code"], "busy", command)
            let kept = r[after]
            XCTAssertEqual(kept?["files_kept"], 3, "\(command): recording + two queued jobs' audio")
            XCTAssertEqual(kept?["manifest_jobs"], 2, command)
            XCTAssertEqual(kept?["jobs"], 2, command)
            XCTAssertEqual(kept?["recording"], true, command)
            XCTAssertEqual(kept?["whisper_on"], true, command)
            XCTAssertEqual(kept?["saved_whisper"], true, command)
        }
        XCTAssertEqual(r["when_idle"]?["ok"], true, "nothing to lose: Whisper turns off")
        XCTAssertEqual(r["whisper_on_after_idle_off"], false)
    }

    /// Only the saved switch discards dictation: a model file removed behind
    /// Voice Hub's back, noticed when Kokoro is switched off, discards nothing.
    /// The recording, which no Stop control could reach any more, is kept as a
    /// history-only job (never pasted anywhere).
    func testAModelThatDisappearsNeverDiscardsDictation() throws {
        let r = try run("model-gone-engine-toggle")
        XCTAssertEqual(r["whisper_on_at_start"], true)
        XCTAssertEqual(r["kokoro_off"]?["ok"], true)
        let after = r["after"]
        XCTAssertEqual(after?["files_kept"], 2, "the recording and the queued job's audio")
        XCTAssertEqual(after?["manifest_jobs"], 2)
        XCTAssertEqual(after?["jobs"], 2)
        XCTAssertEqual(after?["recording"], false, "not left recording with every Stop control disabled")
        XCTAssertEqual(after?["saved_whisper"], true)
        XCTAssertEqual(after?["whisper_on"], false, "no model left: shortcuts off")
        let message: JSONValue = "The Whisper model is gone, so the recording was stopped and kept. Download a model, then retry it."
        for key in ["recording_job", "refresh_job"] {
            let kept = r[key]
            XCTAssertEqual(kept?["present"], true, key)
            XCTAssertEqual(kept?["insertion"], "none", "\(key): never pasted anywhere")
            XCTAssertEqual(kept?["state"], "failed", "\(key): not sent to a transcription that can't run")
            XCTAssertEqual(kept?["error"], message, key)
            XCTAssertEqual(kept?["retryable"], true, key)
            XCTAssertEqual(kept?["audio_kept"], true, key)
            XCTAssertEqual(kept?["in_manifest"], true, key)
            XCTAssertEqual(kept?["notice"], message, "\(key): the notice stays")
        }
        // A finished download or repair rescanning the catalog: the same.
        XCTAssertEqual(r["ready_again"], true)
        XCTAssertEqual(r["after_refresh_recording"], false)
    }

    func testPasteAndHeldInsertKeepRecoveryWhenHistorySaveFails() throws {
        let rows = try XCTUnwrap(try run("paste-history-failure")["rows"]?.arrayValue)
        XCTAssertEqual(rows.count, 2)
        for row in rows {
            XCTAssertEqual(row["present"], true)
            XCTAssertEqual(row["state"], "failed")
            XCTAssertEqual(row["retryable"], true)
            XCTAssertEqual(row["audio_kept"], true)
            XCTAssertEqual(row["manifest_transcript"], row["transcript"])
            XCTAssertEqual(row["recent_visible"], true)
            XCTAssertEqual(row["saved_on_retry"], true)
            XCTAssertEqual(row["removed_after_retry"], true)
            XCTAssertEqual(row["deliveries_after_retry"], row["deliveries"])
        }
    }

    // MARK: 2. A history-only transcript is never dropped

    func testHistoryOnlyJobKeepsAudioAndTranscriptWhenHistoryCannotBeSaved() throws {
        let r = try run("history-save-failure")
        let text: JSONValue = "a history-only transcript that must not be lost"
        let kept = r["after_failed_save"]
        XCTAssertEqual(kept?["present"], true)
        XCTAssertEqual(kept?["state"], "failed")
        XCTAssertEqual(kept?["transcript"], text)
        XCTAssertEqual(kept?["retryable"], true)
        XCTAssertEqual(kept?["audio_kept"], true)
        XCTAssertEqual(kept?["manifest_transcript"], text, "the transcript survives a restart")
        XCTAssertNotNil(kept?["error"]?.stringValue)
        let listed = r["jobs_list"]?["result"]?["jobs"]?.arrayValue ?? []
        XCTAssertEqual(listed.first?["state"], "failed")
        XCTAssertEqual(listed.first?["retryable"], true)
        XCTAssertEqual(listed.first?["insertion"], "none", "never offered for insertion")
        // A retry once history can be saved finishes the job into Recent.
        XCTAssertEqual(r["retry"]?["ok"], true)
        XCTAssertEqual(r["retry"]?["result"]?["saved_to_history"], true)
        XCTAssertEqual(r["retry"]?["result"]?["job"]?["error"], .null, "saved now: no stale failure")
        XCTAssertEqual(r["after_retry"]?["present"], false)
        XCTAssertEqual(r["after_retry"]?["audio_kept"], false)
        XCTAssertEqual(r["history_first"], text)
        XCTAssertEqual(r["history_file_saved"], true)
    }

    func testRecoveredHistoryOnlyJobIsKeptWhenHistoryCannotBeSaved() throws {
        let r = try run("history-recovery-failure")
        let kept = r["after_recovery"]
        XCTAssertEqual(kept?["present"], true)
        XCTAssertEqual(kept?["state"], "failed")
        XCTAssertEqual(kept?["transcript"], "a recovered transcript that must not be lost")
        XCTAssertEqual(kept?["retryable"], true)
        XCTAssertEqual(kept?["audio_kept"], true)
        XCTAssertEqual(kept?["manifest_transcript"], "a recovered transcript that must not be lost")
        XCTAssertEqual(r["history_count"], 0)
    }

    /// Issue #80 (PR #85 review pass 1, finding 5): the in-memory row made when
    /// Recent cannot be saved names the server, so the later successful save
    /// (which cannot replace a same-id row) still shows the server's name.
    func testRecoveredServerTranscriptKeepsItsServerNameThroughAFailedThenSuccessfulHistorySave() throws {
        let r = try run("server-recovery-history-failure")
        XCTAssertEqual(r["held"], true)
        XCTAssertEqual(r["fallback_origin"], "server")
        XCTAssertEqual(r["fallback_server"], "Studio Linux", "the fallback row names the server")
        XCTAssertEqual(r["job_finished"], true)
        XCTAssertEqual(r["saved_rows"], 1)
        XCTAssertEqual(r["saved_servers"], ["Studio Linux"], "the saved row keeps the name after the retry")
        XCTAssertEqual(r["memory_server"], "Studio Linux")
    }

    // MARK: 3. app quit never loses a recording

    func testQuitIsRefusedWhileRecordingAndQueuedJobsSurvive() throws {
        let r = try run("quit-while-recording")
        XCTAssertEqual(r["while_recording"]?["ok"], false)
        XCTAssertEqual(r["while_recording"]?["code"], "busy")
        XCTAssertEqual(r["while_recording"]?["hint"],
                       "Stop it first with voice-hub dictation stop (or discard it with voice-hub dictation cancel --yes), then quit.")
        XCTAssertEqual(r["quits_while_recording"], 0)
        XCTAssertEqual(r["with_queued_job"]?["ok"], true, "a queued job is durable: quitting is fine")
        XCTAssertEqual(r["quits_with_queued_job"], 1)
        XCTAssertEqual(r["manifest_holds_queued_job"], true)
        XCTAssertEqual(r["job_audio_kept"], true)
        XCTAssertEqual(r["recording_started_during_quit"]?["ok"], true)
        XCTAssertEqual(r["quits_after_race"], 1, "a recording that starts before the quit lands stops it")
        XCTAssertEqual(r["recovered_after_relaunch"], true, "the queued job comes back after a relaunch")
        XCTAssertEqual(r["recovered_audio"], r["original_audio"])
    }

    // MARK: 4. The Whisper switch is a saved preference

    func testWhisperOffWithoutAModelIsSavedAndSurvivesALaterInstall() throws {
        let r = try run("whisper-off-without-model")
        XCTAssertEqual(r["set_off"]?["ok"], true)
        XCTAssertEqual(r["set_off"]?["result"]?["changed"], true)
        XCTAssertEqual(r["saved_whisper"], false)
        XCTAssertEqual(r["get"]?["result"]?["setting"]?["value"], false)
        XCTAssertEqual(r["get_after_relaunch"]?["result"]?["setting"]?["value"], false)
        XCTAssertEqual(r["whisper_on_after_install"], false)
        XCTAssertEqual(r["saved_whisper_after_install"], false)
    }

    func testWhisperLeftOnIsReadyOnceAModelIsInstalled() throws {
        let r = try run("whisper-on-after-install")
        XCTAssertEqual(r["whisper_on_before_install"], false, "no model yet")
        XCTAssertEqual(r["whisper_on_after_install"], true)
        XCTAssertEqual(r["saved_whisper"], true)
    }

    // MARK: 5. speak reports the engine's wire name

    func testSpeakResultUsesTheLowercaseEngineName() throws {
        let r = try run("speak-engine-name")
        XCTAssertEqual(r["speak"]?["ok"], true)
        XCTAssertEqual(r["speak"]?["result"]?["engine"], "kokoro")
        XCTAssertEqual(r["speak"]?["result"]?["voice"], "River")
    }

    // MARK: No bundled models: Kokoro missing on first launch

    func testMissingKokoroIsAClearNotInstalledAnswerUntilItIsDownloaded() throws {
        let r = try run("kokoro-missing")
        XCTAssertEqual(r["kokoro_available"], false, "an empty models folder has no Kokoro (none ships in the app)")
        XCTAssertEqual(r["notice"], true, "the popover's orange notice shows")
        XCTAssertEqual(r["native"]?["status"], 503)
        XCTAssertEqual(r["native"]?["error"], "kokoro not installed")
        XCTAssertEqual(r["native"]?["hint"]?.stringValue?.contains("voice-hub models download kokoro"), true)
        XCTAssertEqual(r["openai"]?["status"], 503)
        XCTAssertEqual(r["openai"]?["error"], "kokoro not installed")
        XCTAssertEqual(r["speak"]?["ok"], false)
        XCTAssertEqual(r["speak"]?["code"], "unavailable")
        XCTAssertEqual(r["speak"]?["message"], "Kokoro is not downloaded.")
        XCTAssertEqual(r["speak"]?["hint"], "Download it with: voice-hub models download kokoro")
        XCTAssertEqual(r["kokoro_model"]?["installed"], false)
        XCTAssertEqual(r["kokoro_model"]?["bundled"], false)
        XCTAssertEqual(r["kokoro_model"]?["downloadable"], true)
        XCTAssertEqual(r["available_after_download"], true)
        XCTAssertEqual(r["speak_after_download"]?["ok"], true)
    }

    // MARK: 7. status follows the selected model

    func testStatusReadinessFollowsTheSelectedWhisperModel() throws {
        let r = try run("status-selected-model")
        XCTAssertEqual(r["selected_at_start"], "large-v3")
        let missing = r["status_large_v3_selected"]?["result"]?["engines"]?["whisper"]
        XCTAssertEqual(missing?["model"], "large-v3")
        XCTAssertEqual(missing?["ready"], false, "only turbo is installed")
        XCTAssertEqual(missing?["model_installed"], false)
        // models enable whisper and doctor follow the same rule as status.
        XCTAssertEqual(r["enable_large_v3_selected"]?["result"]?["enabled"], true)
        XCTAssertEqual(r["enable_large_v3_selected"]?["result"]?["ready"], false)
        XCTAssertEqual(r["doctor_large_v3_selected"]?["whisper_enabled"], true)
        XCTAssertEqual(r["doctor_large_v3_selected"]?["whisper_ready"], false)
        XCTAssertEqual(r["select_turbo"]?["ok"], true)
        let turbo = r["status_turbo_selected"]?["result"]?["engines"]?["whisper"]
        XCTAssertEqual(turbo?["model"], "large-v3-turbo")
        XCTAssertEqual(turbo?["ready"], true)
        XCTAssertEqual(turbo?["model_installed"], true)
        XCTAssertEqual(r["enable_turbo_selected"]?["result"]?["ready"], true)
        XCTAssertEqual(r["doctor_turbo_selected"]?["whisper_ready"], true)
    }

    // MARK: 8. storage and update check

    func testStorageMatchesSettingsAndUpdateCheckNeedsNoNetworkOnALocalBuild() throws {
        let r = try run("storage-and-update")
        XCTAssertEqual(r["storage"]?["ok"], true)
        let bytes = r["storage"]?["result"]?["bytes"]?.intValue ?? -1
        XCTAssertEqual(bytes, r["settings_figure"]?.intValue)
        XCTAssertGreaterThanOrEqual(bytes, 4096)
        XCTAssertLessThan(bytes, 1_000_000, "models are excluded")
        XCTAssertEqual(r["update_check"]?["ok"], true)
        XCTAssertEqual(r["update_check"]?["result"]?["outcome"], "local_build")
        XCTAssertEqual(r["update_check"]?["result"]?["checked"], false)
    }

    // MARK: 9. speech servers: save audio first, record where each transcript was made

    func testServerRecordingsAreSavedFirstKeptOnFailureAndListedOnceWithTheirOrigin() throws {
        let r = try run("gx-recordings")
        // Audio and job list are on disk before the worker (which uploads) gets the job.
        XCTAssertEqual(r["at_dispatch"], [["manifest": true, "uploadable": true]])
        // The server made it; a second answer for the same recording is dropped.
        XCTAssertEqual(r["gx"]?["history_origins"], ["server"])
        XCTAssertEqual(r["gx"]?["history_texts"], ["made on the gx"])
        XCTAssertEqual(r["gx"]?["audio_kept"], false, "done: the recording is cleaned up")
        XCTAssertEqual(r["gx"]?["in_manifest"], false)
        // Disconnect mid-job and the backup fails too: the audio stays, retryable.
        XCTAssertEqual(r["both_failed"]?["state"], "failed")
        XCTAssertEqual(r["both_failed"]?["audio_kept"], true)
        XCTAssertEqual(r["both_failed"]?["retryable"], true)
        XCTAssertEqual(r["both_failed"]?["in_manifest"], true)
        // Relaunch: it comes back and is queued again.
        XCTAssertEqual(r["relaunch"]?["present"], true)
        XCTAssertEqual(r["relaunch"]?["state"], "queued")
        XCTAssertEqual(r["relaunch"]?["dispatches"], 1)
        XCTAssertEqual(r["relaunch"]?["audio_kept"], true)
        // Fails both ways again, then Retry: one Recent entry, made on this Mac.
        XCTAssertEqual(r["retry"]?["retryable"], true)
        XCTAssertEqual(r["retry"]?["queued"], true)
        XCTAssertEqual(r["retry"]?["dispatches"], 2)
        XCTAssertEqual(r["retry"]?["history_origins"], ["this_mac"])
        XCTAssertEqual(r["retry"]?["audio_kept"], false)
        XCTAssertEqual(r["retry"]?["in_manifest"], false)
        // A crash after Recent was saved: still one entry, origin kept; old records are unknown.
        XCTAssertEqual(r["crash"]?["held_origin"], "server")
        XCTAssertEqual(r["crash"]?["needs_insert"], true)
        XCTAssertEqual(r["crash"]?["held_history_origins"], ["server"])
        XCTAssertEqual(r["crash"]?["held_rows_in_recent"], 1)
        XCTAssertEqual(r["crash"]?["manifest_origin"], "server")
        XCTAssertEqual(r["crash"]?["old_entry_origin"], "unknown")
        XCTAssertEqual(r["crash"]?["old_job_history_origins"], ["unknown"])
    }
}
