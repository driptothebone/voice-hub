# Architecture

## Product boundaries

Voice Hub is a macOS app: a Swift menu-bar/window app with the dictation workflow, local TTS integration, an HTTP service, and the `voice-hub` command-line tool that controls the running app. The app build embeds a WidgetKit extension. The Swift package also defines an experimental headless Linux server; the public release does not include a Linux package.

The app uses local subprocess engines. It does not require a cloud account or a companion application. By default, speech runs on this Mac. If you choose `Speech servers` in Settings → Models, requests can go to your configured Voice Hub servers first.

## Standalone operation

**Services Hub is optional, not a runtime dependency.** Voice Hub does not launch,
link to, or wait for that app. `VoiceHub/Package.swift` declares only local Voice
Hub targets; `VoiceAppDelegate` creates `VoiceAppState` and starts
`AppControlService` itself. The `Services` type in VoiceCore is Voice Hub's own
subprocess helper, not the Services Hub application.

- **Dictation and read-aloud:** Voice Hub launches its local Whisper, FFmpeg, Kokoro and optional Piper subprocesses directly. The packaged app contains the runtimes but no
  model: Kokoro and Whisper are one-time downloads into the models folder,
  read only from there. Source builds
  need the local engine prerequisites described in the README.
- **Models:** `ModelEnabledState.load()` falls back to Whisper/Kokoro enabled
  when no state file exists. Voice Hub owns the model installer
  and Settings switches and persists their changes itself.
- **HTTP API:** `VoiceAppState` owns `VoiceModelsServer`. The API is off on a fresh
  install; enabling it in Voice Hub starts the listener without a companion app.
  `NetworkServerStateStore.loadEffective()` uses a shared state file when present,
  otherwise Voice Hub's saved setting, otherwise off. The shared
  `network-server.json` file is an optional control bridge, not a service to connect
  to: Services Hub can mirror the switch, and previously saved switch values still
  apply when Services Hub is closed or removed. Voice Hub recreates a missing or
  unreadable bridge file from its current state.
- **Local command:** `voice-hub` connects directly to Voice Hub's private Unix
  socket. It works with the HTTP API off; Voice Hub itself must be running.
  Services Hub is not involved. Tailscale is needed only for optional Tailscale
  network access, not for local speech.

These boundaries are verified by source inspection. The automated scenario,
listener, control-socket, model-default and settings tests exercise Voice Hub's
own components in isolation; they are not a claim of a fresh-Mac packaged speech
or permissions walkthrough.

## Engine processes

The application does not link speech engines into its main executable:

```text
microphone / HTTP audio
        │
        ▼
FFmpeg normalization ──► whisper.cpp ──► transcript

text / HTTP request
        │
        ├──► Kokoro ONNX Python process ──► WAV/OGG
```

This process boundary keeps failures isolated and makes bundled copyleft components independently replaceable. It also means "enabled" does not imply a resident model process or idle model RAM.

## Dictation queue

On macOS, capture and transcription are deliberately decoupled:

1. Recording captures a fallback destination when it starts. At stop, Voice Hub uses the current target if it can identify one, recording the app, window, focus and page/window information it can verify.
2. Stopping capture persists the WAV and appends a queue manifest entry.
3. A serial Whisper worker transcribes one item at a time.
4. The delivery guard revalidates the original destination.
5. Safe destinations receive the transcript; uncertain destinations keep it for explicit insertion.
6. Audio and queue metadata remain until the job is finished or discarded. Retryable failures can keep their audio.

This permits a new recording while an earlier item is transcribing without running multiple large Whisper models concurrently.

## UI responsiveness boundaries

Settings device enumeration runs on the Settings model's existing work queue;
only the resulting device list is published on the main queue. The previous list
remains available while enumeration is pending.

`EngineRecorder` serializes callback writes and file replacement/finalization
with a file lock. A separate short-lived health lock protects completed frames
and write-failure state. Lock order is **file → health**, never the reverse;
health readers never acquire the file lock. Pending/failed writes do not count as
completed audio. This prevents disk writes from blocking UI health snapshots;
it does not make device-health queries or capture start/stop asynchronous.

The opt-in probes and their evidence limits are documented in [QA](QA.md).

## Long-form recognition

Recordings at least 90 seconds long are split into 30-second WAV segments and transcribed independently. This avoids long-context decoder degradation and repetition loops. A failed chunked path falls back to one full pass.

The macOS app checks for effective digital silence before every decoder path; the pinned Whisper wrapper repeats that guard and applies conservative decoder thresholds plus narrow mechanical de-duplication. Measurement failure is fail-open so real quiet speech still reaches Whisper.

## TTS voice resolution

`kokoro-voices.json` is the canonical mapping shared by the Swift UI, `/voices`, `/tts`, and synthesis scripts. Explicit names resolve to exactly one voice or fail. Only an omitted voice uses the configured default.

Kokoro is the local text-to-speech engine.

## Data locations

Packaged macOS app state:

```text
~/Library/Application Support/VoiceHub/
```

Source-build models default to:

```text
~/Library/Application Support/VoiceHub/Models/
```

Override model storage with `VOICEHUB_MODELS_ROOT`.

Inside the Application Support folder, `control/voicehub.sock` is the control channel's socket (present only while the app runs; the small `control/voicehub.sock.lock` beside it stays and makes startup atomic between two instances), `api-keys.json` holds key fingerprints, and `server-access.jsonl` is the HTTP access log. `VOICEHUB_APP_SUPPORT_DIR` moves the whole folder, which keeps test copies isolated from a real installation; the command finds the matching socket through the same variable.

Temporary audio used during conversion and playback is created under the system temporary directory. In-flight dictation recordings use Application Support so a crash or restart does not lose them.

## Two doors: the control channel and the HTTP API

The running app accepts requests through two separate doors with separate trust rules:

```text
voice-hub command (same user, this Mac)
        │  Unix socket <Application Support>/control/voicehub.sock
        ▼
local control channel ──► every command: use, history, models, settings, keys, network, doctor
                                                │
programs on this Mac (127.0.0.1) ──┐            ▼
other devices (LAN/Tailscale) ─────┴─► HTTP API :8788 ──► speech, jobs and pairing
                                      (named keys + scopes)
```

**Local control channel.** The `voice-hub` command (target `VoiceHubCLI`) talks to the app over an `AF_UNIX` stream socket; the wire format lives in the shared `VoiceHubControl` target. Each connection carries one request: a JSON line (`{"v":1,"id":…,"cmd":"settings.get","args":{…},"body_bytes":N}`) plus an optional binary body (audio), answered by zero or more progress event lines, one result line, an optional binary body, and a close. A line is at most 1 MiB; a result too large for one line (a long transcript history, for example) is sent as the body instead, with `"result_in_body": true` on the result line, and the client decodes it, so nothing is ever cut. Why it is local-only:

- It is a Unix socket, never a TCP port, so no LAN or Tailscale peer can reach it, whatever keys exist.
- The socket's folder is mode 0700 and refused if it is a symlink or not owned by the user; the socket is mode 0600 from the moment it is bound.
- The app checks the connecting process's user id (`getpeereid`) and refuses anyone but the same user before any command runs.
- Browsers cannot open Unix sockets. As extra protection, a first line that looks like HTTP gets `403 Forbidden` and is closed, and a request carrying an `origin` field is refused.
- Request lines (1 MiB, nested at most 64 levels) and bodies (512 MiB each, 512 MiB in total across connections) are limited, slow clients time out, and a stale socket left by a crash is replaced only by the instance holding the folder's lock and only if nothing answers on it; a running instance is never displaced.

Because only the same user can connect, the control channel is fully trusted: it needs no API key, even with **Require a key from this Mac too** on. Commands that use the speech engines (`transcribe`, `voices`, `speak --out`, `speak --play`) pass through the same request handler as the HTTP API, in process and without TCP, so both doors produce identical results. `transcribe` always submits an asynchronous job and follows it until it ends, so a long file or a queue wait never runs into a receive timeout, and the job id is known if the command is interrupted. If the app is not running, the command reports it (exit code 3) and never edits saved settings behind the app's back.

**HTTP API with named keys.** The HTTP listener serves only speech routes (`/stt`, `/tts`, `/voices`, jobs, the OpenAI-compatible audio routes, `/health`, `POST /pair`, and `/server/info`, which tells a paired device the server's ID, addresses and models). It has no settings, history, model-management or access-log routes, so no key can ever reach them. Authorization is a pure decision made from the request headers before the body is read:

1. `/health` is open to admitted peers. `POST /pair` needs a waiting one-time code, not an existing key.
2. Where rule 3 would let the request in without a key (loopback, **Require a key from this Mac too** off), a presented key never refuses it and never changes its access: the caller is a keyless local one, and the key's name is only written to the access log when it is an active key. Same-Mac OpenAI-style clients send placeholder keys, so this must not turn back into `401`/`403`. Everywhere else a presented key (`Authorization: Bearer` or `X-Voice-Hub-Token`) is checked: unknown, revoked or expired → `401`; valid but without the route's scope (`stt` or `tts`) → `403`.
3. No key: allowed from loopback unless **Require a key from this Mac too** is on; otherwise `401`.

Keys are stored in `api-keys.json` (mode 0600) as a random salt plus HMAC-SHA256 of the secret, compared in constant time; the secret is shown once at creation and never stored or logged. Revoked keys remain as tombstones. Jobs record the key that created them, and a key can poll only its own jobs; jobs made by keyless local callers or by the control channel have no owner, so no key can poll them. Same-Mac callers that need no key, and the control channel (which is how `voice-hub transcribe` follows its job), can poll every job. Revoking or renaming by name or id looks for an exact name among keys that are not revoked first (case does not matter), then an exact id, then a revoked key with that name, so a command never acts on a different key than the one named. The access log records each request's key name and authorization result, never secrets.

## Network exposure

The server binds to loopback on fresh installations, and the API itself is off until the user turns it on. The Local network and Tailscale switches bind a wildcard listener but admit only their own source ranges, and only while a usable key exists or a pairing code is waiting; otherwise the listener stays on loopback and the switch reports "create a key first".

Voice Hub checks remote access on every connection and again for every request when it admits the headers. If the last usable key is revoked or expires and no code is waiting, new remote connections close without an HTTP answer. On an existing connection, a request whose headers have not yet been admitted can get `403`; an upload already admitted is not reauthorized and can proceed if the connection stays open. The listener then rebinds to loopback.

Pair remote access with host firewall/VPN rules; the HTTP API has no TLS, so Tailscale is preferred for sensitive use. `/health` is intentionally open and contains version/build, engine switches and readiness, the server’s name, ID and platform, and whether a pairing code is waiting. Addresses are only in `/server/info`: remote callers need a valid key for this route, and loopback callers need one only when **Require a key from this Mac too** is on.

## Distribution boundary

The Git tree remains source-only. The [managed Developer ID release build](DEVELOPER-ID.md) assembles the Apple-silicon app with:

- a relocatable Python runtime;
- whisper.cpp and ggml backends;
- an in-app, hash-verified installer for the default Whisper `large-v3` and other supported [model downloads](MODEL-DISTRIBUTION.md);
- the `voice-hub` command-line tool in `Contents/MacOS/` and the widget in `Contents/PlugIns/VoiceWidget.appex`;
- the bundled Kokoro and Piper runtimes (Python/ONNX/eSpeak), without model files;
- an in-app, hash-verified installer for the Kokoro model and voices into the same per-user models folder;
- an LGPL-only FFmpeg/FFprobe build;
- license texts and third-party notices.

`VoiceHub/make-dmg.sh` refuses incomplete runtimes, requires corresponding source, and rejects an artifact at or above GitHub's 2 GiB per-file limit. No runtime-bearing binary is published until that exact DMG passes the release gate in `docs/PUBLIC-RELEASE.md`.
