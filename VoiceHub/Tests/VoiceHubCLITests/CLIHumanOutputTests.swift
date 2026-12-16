import Foundation
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// Human output (the default): plain sentences on stdout, notes on stderr.
/// Times show in the local time zone (Europe/Paris in these tests).
final class CLIHumanOutputTests: XCTestCase {
    private func output(_ arguments: [String], _ replies: [String: JSONValue]) -> CLIRun {
        let cli = CLIHarness()
        cli.control.replies = replies
        return cli.run(arguments)
    }

    func testStatus() {
        XCTAssertEqual(output(["status"], ["status": Fixtures.status]).out, """
        Voice Hub 1.6.43 (build 1.6.43), process 53519
        Whisper: ready (model large-v3)
        Kokoro: ready (voice Emma)
        Piper: off
        Dictation: idle (1 held), shortcut F16
        Playback: idle
        Local API: on, ready at 127.0.0.1:8788

        """)
        var missing = Fixtures.status.objectValue!
        missing["engines"] = ["whisper": ["enabled": true, "ready": false, "model": "large-v3", "model_installed": false]]
        XCTAssertTrue(output(["status"], ["status": .object(missing)]).out
            .contains("\nWhisper: unavailable (model large-v3 not downloaded)\n"))
    }

    func testUseCommands() {
        XCTAssertEqual(output(["languages"], ["languages": ["dictation": [["code": "en", "name": "English"], ["code": "fr", "name": "French"]],
                                                            "speech": [["locale": "en-US", "name": "American English", "voices": 20],
                                                                       ["locale": "fr-FR", "name": "French", "voices": 1]]]]).out, """
        Dictation languages:
          en  English
          fr  French
        Speech voices by language:
          en-US  American English (20 voices)
          fr-FR  French (1 voice)

        """)
        XCTAssertEqual(output(["speak", "Hi"], ["tts.speak": ["speaking": true, "engine": "kokoro", "voice": "Emma"]]).out,
                       "Speaking with Kokoro, voice Emma.\n")
        XCTAssertEqual(output(["playback", "pause"], ["tts.pause": ["state": "playing"]]).out, "Read-aloud resumed.\n")
        XCTAssertEqual(output(["playback", "pause"], ["tts.pause": ["state": "idle"]]).out, "Nothing is being read aloud.\n")
        XCTAssertEqual(output(["playback", "stop"], ["tts.stop": ["stopped": true]]).out, "Read-aloud stopped.\n")
    }

    func testDictationHistoryJobs() {
        XCTAssertEqual(output(["dictation", "start"], ["dictation.start": ["state": "recording"]]).out,
                       "Recording. Stop with: voice-hub dictation stop\n")
        XCTAssertEqual(output(["dictation", "stop"], ["dictation.stop": ["job_id": "j1", "state": "queued"]]).out,
                       "Recording stopped. Transcribing (job j1).\n")
        XCTAssertEqual(output(["-y", "dictation", "cancel"], ["dictation.cancel": ["cancelled": 0]]).out, "There was nothing to cancel.\n")
        XCTAssertEqual(output(["dictation", "insert-last"], ["dictation.insert_last": ["outcome": "inserted", "reason": nil, "target": "Notes"]]).out,
                       "Inserted into Notes.\n")
        XCTAssertEqual(output(["dictation", "insert-last"], ["dictation.insert_last": ["outcome": "held", "reason": "Notes is not in front", "target": "Notes"]]).out,
                       "Not inserted: Notes is not in front. The transcript is kept; try again when the right text field has focus.\n")

        let entries: JSONValue = ["entries": [
            ["index": 1, "id": "e1", "date": "2026-10-03T18:00:00Z", "text": "Hello there", "chars": 11],
            ["index": 2, "id": "e2", "date": "2026-10-02T07:30:00Z",
             "text": "A much longer transcript that goes on and on past the preview width\nwith a second line", "chars": 87],
        ]]
        XCTAssertEqual(output(["history", "list"], ["history.list": entries]).out, """
        1  2026-10-03 20:00  Hello there
        2  2026-10-02 09:30  A much longer transcript that goes on and on past the previ…

        """)
        XCTAssertEqual(output(["history", "list", "--full"], ["history.list": entries]).out, """
        1  2026-10-03 20:00  (11 characters)
        Hello there

        2  2026-10-02 09:30  (87 characters)
        A much longer transcript that goes on and on past the preview width
        with a second line

        """)
        XCTAssertEqual(output(["history", "list"], ["history.list": ["entries": []]]).out, "No transcripts yet.\n")
        XCTAssertEqual(output(["history", "show", "1"], ["history.show": ["entry": ["text": "Just the text"]]]).out, "Just the text\n")
        XCTAssertEqual(output(["history", "copy-last"], ["history.copy_last": ["copied": true, "chars": 1]]).out,
                       "Copied the transcript (1 character) to the clipboard.\n")
        XCTAssertEqual(output(["--yes", "history", "clear"], ["history.clear": ["cleared": 2]]).out, "Deleted 2 transcripts.\n")

        let jobs: JSONValue = ["jobs": [["id": "j1", "state": "failed", "created_at": "2026-10-03T18:00:00Z", "target": "Safari",
                                         "needs_insert": false, "retryable": true, "error": "audio decode failed"],
                                        ["id": "j2", "state": "ready", "created_at": "2026-10-03T18:05:00Z", "target": nil,
                                         "needs_insert": true, "retryable": false, "error": nil]]]
        XCTAssertEqual(output(["jobs", "list"], ["jobs.list": jobs]).out, """
        j1  failed  2026-10-03 20:00  for Safari  can retry  error: audio decode failed
        j2  ready  2026-10-03 20:05  needs Insert

        """)
        XCTAssertEqual(output(["jobs", "list"], ["jobs.list": ["jobs": []]]).out, "No dictation jobs.\n")
        XCTAssertEqual(output(["--yes", "jobs", "discard", "j1"], ["jobs.discard": ["discarded": true]]).out, "Discarded job j1.\n")
    }

    func testModels() {
        var turbo = Fixtures.model.objectValue!
        turbo["id"] = "large-v3-turbo"
        turbo["title"] = "Whisper large-v3-turbo"
        turbo["installed"] = false
        turbo["verified"] = nil
        turbo["selected"] = false
        turbo["default"] = false
        turbo["optional"] = true
        turbo["size_on_disk"] = nil
        turbo["bytes"] = 1_624_555_275
        let kokoro: JSONValue = ["id": "kokoro", "title": "Kokoro", "installed": true, "bundled": true, "verified": nil,
                                 "bytes": nil, "size_on_disk": 340_000_000, "downloadable": false]
        let piper: JSONValue = ["id": "piper", "title": "Piper", "installed": true, "verified": nil, "downloadable": false,
                                "voices": ["en_US-ljspeech-high"]]
        let list: JSONValue = ["models": [Fixtures.model, .object(turbo), kokoro, piper],
                               "install": ["running": true, "model": "large-v3-turbo", "bytes": 812_277_637, "total": 1_624_555_275]]
        XCTAssertEqual(output(["models", "list"], ["models.list": list]).out, """
        large-v3        Whisper large-v3: installed, verified, 3.1 GB, selected, default
        large-v3-turbo  Whisper large-v3-turbo: not downloaded, 1.6 GB, optional
        kokoro          Kokoro: bundled, 340 MB
        piper           Piper: installed, not checked yet, voices: en_US-ljspeech-high
        Download in progress: large-v3-turbo 49% (812 MB of 1.6 GB)

        """)
        XCTAssertEqual(output(["models", "repair", "large-v3"], ["models.install": ["model": "large-v3", "outcome": "verified_existing"]]).out,
                       "large-v3 is intact; nothing needed repairing.\n")
        XCTAssertEqual(output(["--yes", "models", "remove", "large-v3-turbo"],
                              ["models.remove": ["model": "large-v3-turbo", "removed": true, "freed_bytes": 1_624_555_275, "selection": "large-v3"]]).out,
                       "Removed large-v3-turbo and freed 1.6 GB. Speech to text uses large-v3.\n")
        XCTAssertEqual(output(["models", "disable", "piper"], ["models.enable": ["engine": "piper", "enabled": false]]).out, "Piper is off.\n")
    }

    func testSettingsAndAudio() {
        let theme: JSONValue = ["key": "interface.theme", "value": "retro", "type": "enum", "title": "Theme", "description": "",
                                "allowed": ["standard", "retro"], "min": nil, "max": nil, "default": "standard",
                                "applies": "live", "section": "Interface"]
        let language: JSONValue = ["key": "interface.language", "value": "system", "type": "enum", "title": "Language",
                                   "description": "App language.", "allowed": ["system", "en", "fr"], "default": "system",
                                   "applies": "relaunch", "section": "Interface"]
        let sound: JSONValue = ["key": "dictation.sound", "value": true, "type": "bool", "title": "Sound", "section": "Speech to Text"]
        XCTAssertEqual(output(["settings", "list"], ["settings.list": ["settings": [Fixtures.setting, sound, theme, language]]]).out, """
        Text to Speech
          tts.speed = 1.25  (0.5 to 2)

        Speech to Text
          dictation.sound = on

        Interface
          interface.theme = retro  (standard, retro)
          interface.language = system  (system, en, fr)  [after relaunch]

        """)
        XCTAssertEqual(output(["settings", "get", "tts.speed"], ["settings.get": ["setting": Fixtures.setting]]).out, """
        tts.speed = 1.25
        Speed: Settings → Text to Speech → Speed. How fast Voice Hub reads aloud: Speak, Speak Selection, the read-selection shortcut and voice previews. 1.0 is normal speed; values are rounded to the nearest 0.05. The local API always uses normal speed.
        Allowed: 0.5 to 2
        Default: 1

        """)
        XCTAssertEqual(output(["settings", "set", "interface.language", "fr"],
                              ["settings.set": ["setting": language, "changed": true]]).out,
                       "interface.language is now system. It takes effect after Voice Hub restarts.\n")
        XCTAssertEqual(output(["settings", "set", "tts.speed", "1.25"], ["settings.set": ["setting": Fixtures.setting, "changed": false]]).out,
                       "tts.speed was already 1.25.\n")
        // #19: a clear a keyboard did not take is still a clear, and says so.
        let warning = "Mic key did not get its macOS function back on every keyboard: a keyboard kept Voice Hub's key mapping. Voice Hub tries again when a shortcut or keyboard changes, or when it opens."
        func clearedSlot(warning: JSONValue) -> JSONValue {
            ["key": "shortcuts.stop_speech.1", "value": nil, "type": "shortcut", "title": "Stop speech, shortcut 1",
             "description": "", "default": nil, "applies": "live", "section": "Macros",
             "display": nil, "status": nil, "warning": warning]
        }
        let cleared = clearedSlot(warning: .string(warning))
        let clear = output(["settings", "set", "shortcuts.stop_speech.1", "none"], ["settings.set": ["setting": cleared, "changed": true]])
        XCTAssertEqual(clear.out, "shortcuts.stop_speech.1 is now none.\n\(warning)\n")
        XCTAssertEqual(clear.code, 0, "the slot was cleared")
        XCTAssertTrue(output(["settings", "get", "shortcuts.stop_speech.1"], ["settings.get": ["setting": cleared]]).out
                        .hasSuffix("\n\(warning)\n"))
        let quiet = clearedSlot(warning: .null)
        XCTAssertEqual(output(["settings", "set", "shortcuts.stop_speech.1", "none"], ["settings.set": ["setting": quiet, "changed": true]]).out,
                       "shortcuts.stop_speech.1 is now none.\n", "null warning: nothing added")
        XCTAssertEqual(output(["audio", "devices"], ["audio.devices": [
            "inputs": [["uid": "BuiltInMicrophoneDevice", "name": "MacBook Pro Microphone", "selected": false, "default": true],
                       ["uid": "AppleUSBAudioEngine:Mic:1", "name": "USB Mic", "selected": true, "default": false]],
            "outputs": [], "microphone": "AppleUSBAudioEngine:Mic:1", "speaker": "system"]]).out, """
        Microphones:
          MacBook Pro Microphone  [uid BuiltInMicrophoneDevice]  (system default)
          USB Mic  [uid AppleUSBAudioEngine:Mic:1]  (used by Voice Hub)
        Speakers:
          none found
          Voice Hub uses: the system default speaker

        """)
    }

    /// Automatic, and a saved device that is unplugged: the list says what
    /// Voice Hub uses even when no connected device is marked. Two devices
    /// with the same name are told apart by uid.
    func testAudioDevicesWhenAutomaticOrUnplugged() {
        let builtIn: JSONValue = ["uid": "BuiltInMicrophoneDevice", "name": "MacBook Pro Microphone", "selected": false, "default": true]
        XCTAssertEqual(output(["audio", "devices"], ["audio.devices": [
            "inputs": [builtIn], "outputs": [], "microphone": "automatic", "speaker": "AirPods-uid"]]).out, """
        Microphones:
          MacBook Pro Microphone  [uid BuiltInMicrophoneDevice]  (system default)
          Voice Hub uses: automatic (the system default microphone)
        Speakers:
          none found
          Voice Hub uses: saved device AirPods-uid, which is not connected

        """)
        let twins: JSONValue = ["audio.devices": [
            "inputs": [["uid": "USB-1", "name": "USB Mic", "selected": false, "default": false],
                       ["uid": "USB-2", "name": "USB Mic", "selected": false, "default": false]],
            "outputs": [], "microphone": "USB-0", "speaker": "system"]]
        let text = output(["audio", "devices"], twins.objectValue!).out
        XCTAssertTrue(text.contains("  USB Mic  [uid USB-1]\n  USB Mic  [uid USB-2]\n"), text)
        XCTAssertTrue(text.contains("  Voice Hub uses: saved device USB-0, which is not connected\n"), text)
    }

    func testNetworkAndKeys() {
        XCTAssertEqual(output(["network", "status"], ["network.status": Fixtures.network]).out, """
        Local API: on, ready at 127.0.0.1:8788
        \(CLIPlatform.thisMachineTitle): open, no key needed
        Local network: closed: no device is paired yet (voice-hub --yes pair <name>)
        Tailscale: off
        Port: 8788
        API keys: 0 active, 0 in total

        """)
        let lan: JSONValue = ["key": "network.lan", "value": true, "applies": "live"]
        XCTAssertTrue(output(["--yes", "network", "lan", "on"], ["settings.set": ["setting": lan, "changed": true], "network.status": Fixtures.network])
                        .out.hasPrefix("network.lan is now on.\nLocal API: on, ready at 127.0.0.1:8788\n"))
        // The refusal reason stays visible when a key name is logged too.
        XCTAssertEqual(output(["network", "access-log"], ["network.access_log": ["entries": [
            ["time": "2026-10-03T18:00:01Z", "client_ip": "100.101.102.103", "network": "tailscale", "method": "POST", "route": "/stt",
             "status": 200, "duration_ms": 812, "key": "desk-pi", "auth": "key"],
            ["time": "2026-10-03T18:00:02Z", "client_ip": "100.101.102.104", "network": "tailscale", "method": "GET", "route": "/voices",
             "status": 401, "duration_ms": 1, "key": nil, "auth": "missing_key"],
            ["time": "2026-10-03T18:00:03Z", "client_ip": "100.101.102.104", "network": "tailscale", "method": "POST", "route": "/tts",
             "status": 401, "duration_ms": 0, "key": "phone-2", "auth": "revoked_key"],
            ["time": "2026-10-03T18:00:04Z", "client_ip": "100.101.102.103", "network": "tailscale", "method": "POST", "route": "/tts",
             "status": 403, "duration_ms": 0, "key": "desk-pi", "auth": "missing_scope"],
            ["time": "2026-10-03T18:00:05Z", "client_ip": "127.0.0.1", "network": "loopback", "method": "POST", "route": "/stt",
             "status": 200, "duration_ms": 3820, "key": "desk-pi", "auth": "local"],
            ["time": "2026-10-03T18:00:06Z", "client_ip": "127.0.0.1", "network": "loopback", "method": "GET", "route": "/health",
             "status": 200, "duration_ms": 0, "key": nil, "auth": "open"]]]]).out, """
        2026-10-03 20:00:01  POST /stt  200  100.101.102.103 (tailscale)  key desk-pi  812 ms
        2026-10-03 20:00:02  GET /voices  401  100.101.102.104 (tailscale)  missing_key  1 ms
        2026-10-03 20:00:03  POST /tts  401  100.101.102.104 (tailscale)  revoked_key (key phone-2)  0 ms
        2026-10-03 20:00:04  POST /tts  403  100.101.102.103 (tailscale)  missing_scope (key desk-pi)  0 ms
        2026-10-03 20:00:05  POST /stt  200  127.0.0.1 (loopback)  local (key desk-pi)  3820 ms
        2026-10-03 20:00:06  GET /health  200  127.0.0.1 (loopback)  open  0 ms

        """)

        var used = Fixtures.keyInfo.objectValue!
        used["last_used_at"] = "2026-10-03T18:00:00Z"
        used["last_client"] = "tailscale"
        used["expires_at"] = "2026-12-31T22:59:59Z"
        let legacy: JSONValue = ["id": "0a1b2c3d", "name": "legacy-shared-token", "scopes": ["stt", "tts"], "status": "active",
                                 "created_at": "2026-09-01T07:15:00Z", "expires_at": nil, "last_used_at": nil,
                                 "legacy": true, "ephemeral": false]
        let older: JSONValue = ["id": "9e8d7c6b", "name": "old", "scopes": ["tts"], "status": "revoked", "expires_at": nil,
                                "last_used_at": nil, "legacy": false, "ephemeral": false]
        XCTAssertEqual(output(["keys", "list"], ["keys.list": ["keys": [.object(used), legacy, older]]]).out, """
        desk-pi  id 3f9a1c2e  scopes stt  active  created 2026-10-03 20:00  expires 2026-12-31 23:59  last used 2026-10-03 20:00 (tailscale)
        legacy-shared-token  id 0a1b2c3d  scopes stt, tts  active  created 2026-09-01 09:15  expires never  last used never  [imported shared token]
        old  id 9e8d7c6b  scopes tts  revoked  created unknown  expires never  last used never

        """)
        XCTAssertEqual(output(["keys", "list"], ["keys.list": ["keys": []]]).out,
                       "No API keys. Create one with: voice-hub --yes keys create <name> --scope stt\n")

        let created = output(["--yes", "keys", "create", "desk-pi", "--scope", "stt"],
                             ["keys.create": ["key": Fixtures.keyInfo, "secret": "vhk_3f9a1c2e_exampleSecretNotRealExampleSecretNotRea"]])
        XCTAssertEqual(created.out, "vhk_3f9a1c2e_exampleSecretNotRealExampleSecretNotRea\n", "only the secret goes to stdout")
        XCTAssertEqual(created.err, "Created key \"desk-pi\" (id 3f9a1c2e) with scopes stt; it never expires.\nCopy the secret now. Voice Hub keeps only a fingerprint and can't show it again.\n")

        var revoked = Fixtures.keyInfo.objectValue!
        revoked["status"] = "revoked"
        XCTAssertEqual(output(["--yes", "keys", "revoke", "desk-pi"], ["keys.revoke": ["key": .object(revoked)]]).out,
                       "Revoked key desk-pi (id 3f9a1c2e). Devices using it can no longer connect.\n")
    }

    /// "open" only when the JSON says open: right after a change the listener
    /// may still be restarting, and the text must not contradict the JSON.
    func testNetworkStatusWhileTheListenerStarts() {
        let starting = Fixtures.value(#"{"api":{"address":null,"enabled":true,"error":null,"state":"starting"},"keys":{"active":1,"total":1},"lan":{"addresses":["192.0.2.5"],"open":false,"reason":"open","switch":true},"loopback":{"open":false},"port":8788,"require_key_local":false,"tailscale":{"addresses":[],"open":false,"reason":"switch_off","switch":false}}"#)
        XCTAssertEqual(CLIRender.networkStatus(starting), """
        Local API: on, starting
        \(CLIPlatform.thisMachineTitle): opening: listener starting
        Local network: opening: listener starting
        Tailscale: off
        Port: 8788
        API keys: 1 active, 1 in total
        """)
        let ready = Fixtures.value(#"{"api":{"address":"0.0.0.0:8788","enabled":true,"error":null,"state":"ready"},"keys":{"active":1,"total":1},"lan":{"addresses":["192.0.2.5"],"open":true,"reason":"open","switch":true},"loopback":{"open":true},"port":8788,"require_key_local":false,"tailscale":{"addresses":[],"open":false,"reason":"switch_off","switch":false}}"#)
        XCTAssertTrue(CLIRender.networkStatus(ready).contains("\n\(CLIPlatform.thisMachineTitle): open, no key needed\nLocal network: open (192.0.2.5)\n"))
        let failed = Fixtures.value(#"{"api":{"address":null,"enabled":true,"error":"Address already in use","state":"failed"},"keys":{"active":1,"total":1},"lan":{"addresses":[],"open":false,"reason":"failed","switch":true},"loopback":{"open":false},"port":8788,"require_key_local":false,"tailscale":{"addresses":[],"open":false,"reason":"switch_off","switch":false}}"#)
        XCTAssertTrue(CLIRender.networkStatus(failed).hasPrefix("Local API: on, failed (Address already in use)\n\(CLIPlatform.thisMachineTitle): closed: the listener failed\nLocal network: closed: the listener failed\n"))
        let off = Fixtures.value(#"{"api":{"address":null,"enabled":false,"error":null,"state":"stopped"},"keys":{"active":0,"total":0},"lan":{"addresses":[],"open":false,"reason":"switch_off","switch":false},"loopback":{"open":false},"port":8788,"require_key_local":false,"tailscale":{"addresses":[],"open":false,"reason":"switch_off","switch":false}}"#)
        XCTAssertTrue(CLIRender.networkStatus(off).hasPrefix("Local API: off\n\(CLIPlatform.thisMachineTitle): closed\nLocal network: off\n"))
    }

    /// Issue #80: the server's name and ID, the MagicDNS name and the paired
    /// devices. An older server's status (no such fields) prints as before.
    func testNetworkStatusShowsTheServerAndItsPairedDevices() {
        let status = Fixtures.value(#"{"api":{"address":"0.0.0.0:8788","enabled":true,"error":null,"state":"ready"},"devices":[{"expires_at":null,"id":"3f9a1c2e","last_client":"tailscale","last_used_at":"2026-10-03T18:00:00Z","name":"my-macbook","scopes":["stt","tts"]},{"expires_at":null,"id":"9e8d7c6b","last_client":"lan","last_used_at":"2026-10-02T09:30:00Z","name":"studio-mac","scopes":["stt","tts"]},{"expires_at":null,"id":"0a1b2c3d","last_client":null,"last_used_at":null,"name":"phone","scopes":["stt"]}],"keys":{"active":3,"total":3},"lan":{"addresses":["192.0.2.10"],"open":true,"reason":"open","switch":true},"loopback":{"open":true},"port":8788,"require_key_local":false,"server":{"id":"6f1c2b3a-0000-4000-8000-00000000ab12","name":"speech-box","platform":"linux","version":"1.6.60"},"tailscale":{"addresses":["100.64.0.5"],"dns_name":"speech-box.example.ts.net","open":true,"reason":"open","switch":true}}"#)
        XCTAssertEqual(CLIRender.networkStatus(status, timeZone: TimeZone(identifier: "UTC")!), """
        This server: speech-box (id 6f1c2b3a…), port 8788
        Local API: on, ready at 0.0.0.0:8788
        \(CLIPlatform.thisMachineTitle): open, no key needed
        Local network: open (192.0.2.10)
        Tailscale: open (100.64.0.5), MagicDNS speech-box.example.ts.net
        Port: 8788
        Reach: Any device on your local network or tailnet can reach port 8788. Only paired devices can use speech.
        API keys: 3 active, 3 in total
        Paired devices (keys):
          my-macbook  speech-to-text, read-aloud  last used 2026-10-03 18:00 over Tailscale
          studio-mac  speech-to-text, read-aloud  last used 2026-10-02 09:30 over Local network
          phone  speech-to-text  never used
        Revoke one: voice-hub keys revoke <name> --yes
        """)
        let none = Fixtures.value(#"{"api":{"address":"127.0.0.1:8788","enabled":true,"error":null,"state":"ready"},"devices":[],"keys":{"active":0,"total":0},"lan":{"addresses":[],"open":false,"reason":"switch_off","switch":false},"loopback":{"open":true},"port":8788,"require_key_local":false,"server":{"id":null,"name":null,"platform":"linux","version":null},"tailscale":{"addresses":[],"dns_name":null,"open":false,"reason":"switch_off","switch":false}}"#)
        let text = CLIRender.networkStatus(none)
        XCTAssertTrue(text.hasPrefix("This server: unnamed (no server ID), port 8788\n"), text)
        XCTAssertTrue(text.contains("\nTailscale: off\n"), text)
        XCTAssertTrue(text.contains("\nReach: Only \(CLIPlatform.thisMachine) can reach Voice Hub. To let other devices in: voice-hub --yes network lan on (or tailscale on).\n"), text)
        XCTAssertTrue(text.hasSuffix("\nPaired devices: none yet. Pair one with: voice-hub --yes pair <name>"), text)
        // An older server: exactly the lines it printed before.
        XCTAssertTrue(CLIRender.networkStatus(Fixtures.network).hasPrefix("Local API: on"))
        XCTAssertFalse(CLIRender.networkStatus(Fixtures.network).contains("Paired devices"))
        XCTAssertFalse(CLIRender.networkStatus(Fixtures.network).contains("Reach:"))
    }

    /// #96: a switched-on network with no device yet, then with a code waiting.
    func testNetworkStatusSaysWhenItIsClosedUntilADeviceIsPairedAndWhenACodeWaits() {
        let closed = Fixtures.value(#"{"api":{"address":"127.0.0.1:8788","enabled":true,"error":null,"state":"ready"},"devices":[],"keys":{"active":0,"total":0},"lan":{"addresses":["192.0.2.10"],"open":false,"reason":"no_keys","switch":true},"loopback":{"open":true},"pairing":null,"port":8788,"require_key_local":false,"server":{"id":null,"name":"box","platform":"linux","version":null},"tailscale":{"addresses":[],"dns_name":null,"open":false,"reason":"switch_off","switch":false}}"#)
        let text = CLIRender.networkStatus(closed, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(text.contains("\nLocal network: closed: no device is paired yet (voice-hub --yes pair <name>)\n"), text)
        XCTAssertTrue(text.contains("\nReach: Closed until a device is paired: voice-hub --yes pair <name>.\n"), text)
        XCTAssertFalse(text.contains("Pairing:"), text)

        let waiting = Fixtures.value(#"{"api":{"address":"0.0.0.0:8788","enabled":true,"error":null,"state":"ready"},"devices":[],"keys":{"active":0,"total":0},"lan":{"addresses":["192.0.2.10"],"open":true,"reason":"open","switch":true},"loopback":{"open":true},"pairing":{"client":"laptop","expires_at":"2026-11-15T18:05:00Z","replaces":false},"port":8788,"require_key_local":false,"server":{"id":null,"name":"box","platform":"linux","version":null},"tailscale":{"addresses":[],"dns_name":null,"open":false,"reason":"switch_off","switch":false}}"#)
        let open = CLIRender.networkStatus(waiting, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(open.contains("\nReach: Any device on your local network can reach port 8788 while the pairing code waits. Only the code's device can pair.\n"), open)
        XCTAssertTrue(open.contains("\nPairing: a code for laptop is waiting until 2026-11-15 18:05\n"), open)
        XCTAssertFalse(open.contains("Found on the network"), "no discovery field: nothing said")
    }

    /// #96: the Reach sentence follows each network's own `open` state, not its
    /// switch: a switched-on network whose listener failed or is still starting
    /// is never said to be reachable, and a mixed state names each network.
    func testTheReachLineFollowsEachNetworksOpenState() {
        func network(lan: String, tailscale: String) -> String {
            #"{"api":{"address":null,"enabled":true,"error":null,"state":"ready"},"devices":[{"expires_at":null,"id":"3f9a1c2e","last_client":null,"last_used_at":null,"name":"my-macbook","scopes":["stt","tts"]}],"keys":{"active":1,"total":1},"lan":\#(lan),"loopback":{"open":true},"pairing":null,"port":8788,"require_key_local":false,"server":{"id":null,"name":"box","platform":"linux","version":null},"tailscale":\#(tailscale)}"#
        }
        let open = #"{"addresses":["192.0.2.10"],"open":true,"reason":"open","switch":true}"#
        let openTailnet = #"{"addresses":["100.64.0.5"],"dns_name":null,"open":true,"reason":"open","switch":true}"#
        let starting = #"{"addresses":["192.0.2.10"],"open":false,"reason":"open","switch":true}"#
        let startingTailnet = #"{"addresses":["100.64.0.5"],"dns_name":null,"open":false,"reason":"open","switch":true}"#
        let failed = #"{"addresses":[],"open":false,"reason":"failed","switch":true}"#
        let failedTailnet = #"{"addresses":[],"dns_name":null,"open":false,"reason":"failed","switch":true}"#
        let off = #"{"addresses":[],"dns_name":null,"open":false,"reason":"switch_off","switch":false}"#
        func reach(_ lan: String, _ tailscale: String) -> String {
            CLIRender.reachLine(Fixtures.value(network(lan: lan, tailscale: tailscale))) ?? "nil"
        }

        // Switched on, but the listener failed: nothing can reach it.
        let failedLine = reach(failed, off)
        XCTAssertEqual(failedLine, "Closed: the listener failed, so no other device can reach port 8788 yet (see the lines above).")
        XCTAssertFalse(failedLine.contains("Any device"), failedLine)
        // Switched on, listener still starting.
        let startingLine = reach(starting, off)
        XCTAssertEqual(startingLine, "Opening: the listener is still starting, so no other device can reach port 8788 yet.")
        XCTAssertFalse(startingLine.contains("Any device"), startingLine)
        // Both switched on, neither open: still nobody can reach it.
        XCTAssertEqual(reach(starting, startingTailnet), startingLine)
        XCTAssertEqual(reach(failed, startingTailnet), failedLine, "a failure is named before a start")
        XCTAssertEqual(reach(failed, failedTailnet), failedLine)

        // Mixed: only the open network is reachable, the other says why not.
        XCTAssertEqual(reach(open, failedTailnet),
                       "Any device on your local network can reach port 8788. Only paired devices can use speech. The tailnet is closed: its listener failed.")
        XCTAssertEqual(reach(starting, openTailnet),
                       "Any device on your tailnet can reach port 8788. Only paired devices can use speech. The local network isn't open yet: its listener is still starting.")
        // Both open: as before.
        XCTAssertEqual(reach(open, openTailnet),
                       "Any device on your local network or tailnet can reach port 8788. Only paired devices can use speech.")
        // The whole status text carries the same sentence under the network rows.
        let text = CLIRender.networkStatus(Fixtures.value(network(lan: failed, tailscale: off)))
        XCTAssertTrue(text.contains("\nReach: Closed: the listener failed, so no other device can reach port 8788 yet"), text)
        XCTAssertFalse(text.contains("Any device"), text)
    }

    /// #96: Bonjour, said only when it is on or can't be.
    func testNetworkStatusSaysWhetherTheServerCanBeFound() {
        func status(_ discovery: String) -> String {
            let json = #"{"api":{"address":"0.0.0.0:8788","enabled":true,"error":null,"state":"ready"},"devices":[],"discovery":"\#(discovery)","keys":{"active":1,"total":1},"lan":{"addresses":["192.0.2.10"],"open":true,"reason":"open","switch":true},"loopback":{"open":true},"pairing":null,"port":8788,"require_key_local":false,"server":{"id":null,"name":"box","platform":"linux","version":null},"tailscale":{"addresses":[],"dns_name":null,"open":false,"reason":"switch_off","switch":false}}"#
            return CLIRender.networkStatus(Fixtures.value(json))
        }
        XCTAssertTrue(status("on").contains("\nPort: 8788\nFound on the network: yes (Bonjour, _voicehub._tcp)\nReach:"), status("on"))
        XCTAssertTrue(status("unavailable").contains("\nFound on the network: no, avahi-publish-service is missing or failed (sudo apt install avahi-utils)\n"))
        XCTAssertFalse(status("off").contains("Found on the network"))
    }

    /// After `network lan|tailscale|port|api|require-key` the command waits up
    /// to 3 seconds for the restarted listener before printing.
    func testNetworkChangeWaitsForTheListener() {
        let cli = CLIHarness()
        let lan: JSONValue = ["key": "network.lan", "value": true, "applies": "live"]
        let starting = Fixtures.value(Fixtures.networkJSON.replacingOccurrences(
            of: #"{"address":"127.0.0.1:8788","enabled":true,"error":null,"state":"ready"}"#,
            with: #"{"address":null,"enabled":true,"error":null,"state":"starting"}"#))
        var answers = 0
        cli.control.handler = { request, _ in
            if request.cmd == "settings.set" { return ControlReply(result: ["setting": lan, "changed": true]) }
            answers += 1
            return ControlReply(result: answers < 3 ? starting : Fixtures.network)
        }
        let run = cli.run(["--yes", "network", "lan", "on"])
        XCTAssertEqual(run.code, 0, run.err)
        XCTAssertTrue(run.out.hasPrefix("network.lan is now on.\nLocal API: on, ready at 127.0.0.1:8788\n\(CLIPlatform.thisMachineTitle): open, no key needed\n"), run.out)
        XCTAssertEqual(cli.control.commands, ["settings.set", "network.status", "network.status", "network.status"])
        XCTAssertEqual(cli.system.sleeps, [0.25, 0.25])

        // A listener that never settles: the last answer is printed after 3 seconds.
        let stuck = CLIHarness()
        stuck.control.handler = { request, _ in
            request.cmd == "settings.set" ? ControlReply(result: ["setting": lan, "changed": true]) : ControlReply(result: starting)
        }
        let late = stuck.run(["network", "port", "8790"])
        XCTAssertEqual(late.code, 0)
        XCTAssertTrue(late.out.contains("\nLocal API: on, starting\n"))
        XCTAssertEqual(stuck.system.sleeps.reduce(0, +), 3, accuracy: 0.001)

        // Turning the API off does not wait for a listener that will not come.
        let off = CLIHarness()
        let stopped = Fixtures.value(Fixtures.networkJSON.replacingOccurrences(
            of: #"{"address":"127.0.0.1:8788","enabled":true,"error":null,"state":"ready"}"#,
            with: #"{"address":null,"enabled":false,"error":null,"state":"stopped"}"#))
        off.control.replies = ["settings.set": ["setting": lan, "changed": true], "network.status": stopped]
        XCTAssertEqual(off.run(["network", "api", "off"]).code, 0)
        XCTAssertTrue(off.system.sleeps.isEmpty)
    }

    /// Kokoro has two files: the app sends `sha256: null` and one digest per file.
    func testModelVerifiedShowsEachFile() {
        XCTAssertEqual(output(["models", "verify", "kokoro"], ["models.verify": Fixtures.value(Fixtures.kokoroVerifiedJSON)]).out, """
        kokoro is intact (2 files checked):
          kokoro-model: SHA-256 7d5df8ecf7d4b1878015a32686053fd0eebe2bc377234608764cc0ef3636a6c5
          kokoro-voices: SHA-256 bca610b8308e8d99f32e6fe4197e7ec01679264efed0cac9140fe9c29f1fbf7d

        """)
        XCTAssertEqual(output(["models", "verify", "large-v3"], ["models.verify": [
            "model": "large-v3", "verified": true, "sha256": "64d1",
            "assets": [["id": "whisper-large-v3", "sha256": "64d1"]]]]).out, "large-v3 is intact (SHA-256 64d1).\n")
    }

    func testApp() {
        XCTAssertEqual(output(["app", "info"], ["app.info": Fixtures.appInfo]).out,
                       "Voice Hub 1.6.43 (build 1.6.43), bundle com.driptothebone.voicehub, process 53519, control protocol 1.\n")
        XCTAssertEqual(output(["app", "launch"], ["app.info": Fixtures.appInfo]).out, "Voice Hub is already running (1.6.43).\n")
    }

    func testJobRetryThatSavedToHistory() {
        XCTAssertEqual(output(["jobs", "retry", "J1"], ["jobs.retry": ["saved_to_history": true,
                                                                       "job": ["id": "J1", "state": "delivered", "error": nil]]]).out,
                       "Saved the transcript of job J1 to history.\n")
        XCTAssertEqual(output(["jobs", "retry", "J1"], ["jobs.retry": ["job": ["id": "J1", "state": "queued"]]]).out,
                       "Retrying job J1 (queued).\n")
    }

    func testStorageAndUpdateCheck() {
        XCTAssertEqual(output(["storage"], ["storage": ["bytes": 12_288, "size": "12 KB"]]).out,
                       "Voice Hub's own files use 12 KB (transcript history and app support, excluding models).\n")
        XCTAssertEqual(output(["update", "check"], ["update.check": ["outcome": "up_to_date", "checked": true, "current": "1.6.43"]]).out,
                       "Voice Hub 1.6.43 is up to date.\n")
        XCTAssertEqual(output(["update", "check"], ["update.check": [
            "outcome": "update_available", "checked": true, "current": "1.6.43", "latest": "1.7.0",
            "page": "https://github.com/driptothebone/voice-hub/releases/tag/v1.7.0"]]).out,
                       "Version 1.7.0 is available (you have 1.6.43).\nDownload page: https://github.com/driptothebone/voice-hub/releases/tag/v1.7.0\n")
        XCTAssertEqual(output(["update", "check"], ["update.check": [
            "outcome": "local_build", "checked": false, "current": "1.6.43",
            "message": "This is a local build. It is updated from source, not from GitHub releases."]]).out,
                       "This is a local build. It is updated from source, not from GitHub releases.\n")
        XCTAssertEqual(output(["update", "check"], ["update.check": [
            "outcome": "no_published_release", "checked": true, "message": "No published release found yet."]]).out,
                       "No published release found yet.\n")
        let cli = CLIHarness()
        cli.control.errors["update.check"] = ControlError(.failed, "Couldn't reach GitHub.", hint: "Check the internet connection and try again later.")
        let failed = cli.run(["update", "check"])
        XCTAssertEqual(failed.code, 1)
        XCTAssertEqual(failed.err, "voice-hub: Couldn't reach GitHub.\nHint: Check the internet connection and try again later.\n")
    }

    func testHelpIsPrintedOnStdout() {
        let cli = CLIHarness()
        let help = cli.run(["help", "network"])
        XCTAssertEqual(help.code, 0)
        XCTAssertTrue(help.out.hasPrefix("voice-hub network: "))
        XCTAssertTrue(help.out.contains("voice-hub network require-key on|off"))
        XCTAssertTrue(cli.run([]).out.contains("Exit codes:"))
        XCTAssertTrue(cli.control.sent.isEmpty, "help never contacts the app")
    }

    /// The help says how to get an interrupted transcription back, what the
    /// doctor's exit codes mean, and that --port is only for HTTP.
    func testHelpExplainsJobsDoctorAndPort() {
        let transcribe = CLISpecs.help(["transcribe"])
        XCTAssertTrue(transcribe.contains("voice-hub transcribe --job <id>"), transcribe)
        XCTAssertTrue(transcribe.contains("there is no time limit on the command's side"), transcribe)
        XCTAssertTrue(transcribe.contains("  --job ID"), transcribe)
        let doctor = CLISpecs.help(["doctor"])
        XCTAssertTrue(doctor.contains("Failed \(CLIPlatform.sameMachine) HTTP checks are warnings."), doctor)
        XCTAssertTrue(doctor.contains("Exit 0: nothing needs a person (warnings and notes may still be listed); 7: at least one \"action\" problem; 3: Voice Hub is not running."), doctor)
        XCTAssertTrue(CLISpecs.topLevel.contains("--port PORT        HTTP API port, used only for HTTP: with --host, or when \(CLIPlatform.thisMachine)'s"))
        XCTAssertTrue(CLISpecs.topLevel.contains("\(CLIPlatform.thisMachine) gets a command: that is always the control channel."))
    }
}
