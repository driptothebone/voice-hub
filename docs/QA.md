# Quality assurance

Automated tests cover queue persistence, API contracts, authentication, localization, listener scope, delivery decisions, and voice resolution. The packaged release must also be exercised as a real app with real model processes.

## Automated gates

```bash
cd VoiceHub
swift test

cd ..
python3 -m compileall -q scripts
python3 scripts/audit-public-tree.py
python3 -m unittest discover -s scripts/tests -v
```

## macOS release checks

### Busy navigation and capture-health regressions (isolated)

Allow **4 GiB** of compiler headroom before running each command. Use a fresh explicit scratch task directory outside the checkout
as `TMPDIR`; output paths must be its children. Reuse the same build path.

```bash
python3 scripts/check-busy-navigation.py --output "$TMPDIR/navigation" --build-path "$TMPDIR/native-build"
python3 scripts/check-busy-navigation.py --group capture-write --output "$TMPDIR/capture-write" --build-path "$TMPDIR/native-build"
python3 scripts/check-settings-open-responsiveness.py --output "$TMPDIR/settings-latency"
```

- Navigation uses the real state/delegate/window/content path with DEBUG-only
  startup and activation suppression. It checks first/retained Dashboard and
  Settings openings in both themes with idle/recording/transcribing **display-only**
  states. Its own windows are alpha-zero and ignore mouse events. Standard uses
  an Aqua test-app appearance and opaque white backing for transparent material
  snapshots; this does not change macOS appearance or reconstruct view content.
- Capture-write runs the actual `EngineRecorder` callback and health getters on
  synthetic PCM with controlled slow/failing offline file writes. It checks main
  health-read latency, completed-frame accounting, error reporting and finalized
  WAV length. The audio engine is never started and no input device is bound.
- Settings-latency compiles the production Settings model against controlled
  external I/O boundaries, checking first/repeated opens and main-thread reads.

These probes use disposable preferences/data/model paths and need no model
download, microphone, clipboard, installed app or speech worker. Ordinary
`swift test` skips the opt-in native fixtures unless their runner configures
isolation. They do **not** prove physical menu/popover delivery, real microphone
capture, transcription-worker contention, or the cause of a reported incident.
On the exact packaged app, also test the first Dashboard/Settings press after fresh
launch, then repeat during actual capture and actual transcription, in both themes.

### Cold-start Recent regression (isolated)

Run the source-linked render regression in a fresh process per language:

```bash
python3 scripts/check-popover-regressions.py --recent-only --direct-recent-actions --host popover --output /absolute/scratch/recent
```

Check free space before compiling. This uses an inactive,
invisible NSPopover with synthetic history, never the installed app, microphone,
or clipboard. It asserts that the first toggle creates a visible attached row,
changes the rendered row pixels, preserves compact size, and closes cleanly.
The parent VoicePopover must remain uninstrumented: reading presentation state
in a debug print changes SwiftUI dependency tracking and masked the cold-start
three-press failure. This is rendering/action-state evidence, not OS pointer
delivery evidence. The UI check on the packaged app remains: after quit
and relaunch, the very first Recent press opens the list; a second closes it.

Launch the exact app you intend to distribute. Record the app version/build, macOS version, machine architecture, selected Whisper model, and signing identity.

### Dictation

| Scenario | Expected result |
|---|---|
| Short English dictation | Accurate transcript inserted into the intended text field at stop. |
| Short French dictation | Accurate transcript with the intended language setting. |
| Five-minute recording | No missing middle, decoder loop, or repeated hallucination. |
| Proper nouns and punctuation | No destructive post-processing; legitimate repetition is preserved. |
| Start recording #2 while #1 transcribes | Recording starts immediately; both jobs finish in order. |
| Change apps while transcription runs | Text returns only to the captured safe destination. |
| Change browser page or focus the address bar | Automatic insertion is held; manual insertion remains available. |
| Close the original target | No wrong-app paste; transcript remains recoverable. |
| Quit with a queued recording | Relaunch restores/requeues it; source audio is retained. |

Recordings at least 90 seconds must use independent 30-second Whisper chunks. If FFmpeg is unavailable, the fallback should be visible in diagnostics rather than silently presented as equivalent quality.

### TTS

| Scenario | Expected result |
|---|---|
| Kokoro default voice | Speech starts, progress state is accurate, and Stop works. |
| Two concurrent Kokoro jobs through `/tts` | Both finish without corrupting the eSpeak cache. |
| Unknown explicit Kokoro voice | Returns a clear error; no silent fallback speaker. |
| Speaker selection | Changes only Voice Hub output, not the macOS system default. |

### UI and permissions

- Open every navigation row using the whole row, not only its trailing icon.
- Inspect light/dark appearance and English/French localization.
- Verify Microphone, Accessibility, and Automation prompts against the exact signed app.
- Confirm recent transcripts, settings persistence, enabled engines, hotkey recording, completion sound, and server status.

## API checks

With an isolated test copy running, set `PORT` to its HTTP port. Run the contract test with **Require a key from this Mac too** off:

```bash
python3 scripts/contract-test.py --host 127.0.0.1 --port "$PORT"
```

Turn the setting on for the next check. Use a disposable key from the isolated copy in `~/.config/voice-hub/qa-client.key` (mode 600). Expect `401` without it and `200` with it:

```bash
curl -sS -o /dev/null -w '%{http_code}\n' "http://127.0.0.1:$PORT/server/info"
(
  set -e
  umask 077
  header=$(mktemp "${TMPDIR:-/tmp}/voicehub-header.XXXXXXXX")
  trap 'rm -f "$header"' EXIT
  { printf 'Authorization: Bearer '; cat "$HOME/.config/voice-hub/qa-client.key"; } > "$header"
  curl -q -sS -o /dev/null -w '%{http_code}\n' -H @"$header" "http://127.0.0.1:$PORT/server/info"
)
```

Also verify:

- the API is off and loopback-only on a fresh install;
- Local network and Tailscale stay closed with no usable key or waiting pairing code ("Closed: create a key first.") and open once a key exists;
- loopback requests without a key succeed by default, including `/stt` (raw audio, `Accept: application/json`) and `/tts` (`{"text":…,"voice":"River"}`, `Accept: audio/wav`) requests;
- with **Require a key from this Mac too** on, a keyless loopback request returns `401 missing_key`;
- from another device, or with **Require a key from this Mac too** on, missing, wrong, revoked and expired keys return `401` with the matching `reason` outside `/health`, and a key without the route's scope returns `403 missing_scope`;
- from this Mac with that option off, a placeholder, wrong, revoked or out-of-scope key still gets `200`; the access log shows `local`, with the key's name when it is an active key; an async job submitted that way (for example `/stt?async=1` with a `tts`-only key) can be polled with the same headers (`200`, never `404`);
- with no usable key or waiting code, remote connections receive no HTTP answer; if only one remote switch is on, clients on the other network can receive `403 network_closed`;
- after revoking the last key with no code waiting, new remote connections receive no HTTP answer; an existing connection can return `403` at request-header admission, but an upload already admitted is not reauthorized;
- where keys are checked, a key cannot poll another key's job (`404`);
- the access log shows key names and results, never secrets;
- `large-v3` is the default STT model, and `large-v3-turbo` is used only when selected or requested;
- `POST /v1/audio/transcriptions` with `model=large-v3-turbo` while turbo is not downloaded returns `400`; `model=whisper-1` uses the model selected in Settings;
- unknown engines return `400`;
- disabled engines return `503`;
- async audio can be downloaded as soon as the job is done; retrieve it promptly because completed results expire and may be evicted.

## Command-line checks

Against the same test copy (set `VOICEHUB_APP_SUPPORT_DIR` to its state folder):

- `voice-hub doctor` reports the approvals of the exact app; it exits 7 only while the Microphone is denied or restricted, and otherwise 0 with any missing Accessibility or Automation approval, missing model or failed same-Mac HTTP check listed in `issues` as `info` or `warning` with its fix;
- `voice-hub status --json`, `settings list --json` and `models list --json` match the shapes in `docs/CLI.md`;
- `voice-hub settings set` changes the visible setting in the app, and setting the same value twice reports `"changed": false`;
- `voice-hub --yes keys create` shows the secret once; `keys list` never shows it;
- destructive commands without `--yes` exit 6 and change nothing;
- with the app quit, commands exit 3 (`app quit` itself exits 0 with `"was_running": false`), and `voice-hub app launch` starts it;
- `voice-hub transcribe` runs as a job: progress lines carry its `job_id`, and interrupting it prints the id; with the selected model not downloaded it exits 9, and with an unknown `--model` it exits 5;
- right after `voice-hub --yes network lan on` (with a key), the human status prints `open` only once the listener is ready;
- `--port` changes only the HTTP fallback: with the control socket present, `--host 127.0.0.1 --port <other>` still reaches the app on the control channel;
- the control socket is mode 0600 inside a mode-0700 folder and is not reachable over TCP.

## Binary compliance checks

For the downloadable macOS release:

- `otool -L` confirms the app executable does not link bundled GPL/LGPL speech libraries directly;
- FFmpeg reports LGPL and contains no `libx264`/`libx265` encoders;
- the app carries no model files (no `VoiceHub_HOME/models`, no Kokoro/Whisper weights); the in-app Kokoro and `large-v3` installers reject any size/hash mismatch;
- the DMG remains below GitHub's 2 GiB per-asset limit;
- GPL/LGPL texts, notices, and corresponding-source material ship beside the binary;
- no private paths, credentials, development notes, or unrelated artifacts exist in the archive.

Verify on macOS 14 as well if claiming support for it; a deployment-target check alone is not a first-run test.

Never report a manual scenario as passing unless it was run against the exact app or DMG, as applicable.
