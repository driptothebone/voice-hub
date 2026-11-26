# Privacy and local data

Voice Hub is local-first. It has no account, telemetry, hosted transcription, automatic model upload, or hosted speech backend. With the default **This Mac** setting, speech stays on your Mac. Selecting **Speech servers** in **Settings → Models** allows audio and text to be sent to the Voice Hub servers you added. Keys for those servers are saved in the macOS Keychain.

## Data kept on the machine

- In-flight dictation recordings persist under `$HOME/Library/Application Support/VoiceHub/recordings` so queued work can survive a crash or restart. They are removed after the job finishes or is discarded. Retryable failures can retain the original recording.
- Recent transcripts use `$HOME/Library/Application Support/VoiceHub/transcript-history.json`.
- Queue metadata, enabled-model state, network state, and source-build settings use the same Application Support root.
- Models default to `$HOME/Library/Application Support/VoiceHub/Models` and can be relocated with `VOICEHUB_MODELS_ROOT`.
- Temporary conversion/playback audio uses the per-user system temporary directory. Playback uses a private mode-0700 directory and mode-0600 files, removed after each call.
- Diagnostics use `Diagnostics/voicehub.log` inside Application Support, in a private mode-0700 directory with mode-0600 logs. They retain operational status and application names, never document identifiers. Rotation keeps at most two 1 MiB files. Review logs before sharing them.
- Widget status separately retains a transcript preview of up to 140 characters. Clearing Recent removes transcript history, not widget status.

To remove these Application Support files, quit Voice Hub first. Models in an overridden model root, macOS preferences and any speech server keys in the Keychain are separate. Use **Settings → Models → Speech servers** to remove saved server keys.

## Permissions

Microphone access records dictation. Accessibility and Automation may be used to inspect the focused destination, read selected text, and insert a completed transcript safely. The global hotkey itself uses macOS hotkey APIs and does not require Accessibility.

A source build can be ad-hoc signed. macOS associates permission grants with the exact application identity/build, so rebuilding can prompt again. Voice Hub does not ask users to bypass platform security.

## Network and downloads

The optional API is off on a fresh install and, when turned on, binds to loopback. `/health` is intentionally unauthenticated and exposes only a health-safe projection; other routes can expose speech results and job state. Local network and Tailscale access are opt-in and require a usable key for speech requests. A waiting pairing code can open those networks for `/health` and `POST /pair` before a key exists; otherwise without a usable key the listener stays on loopback. Keys reach only speech routes, never settings, history, models or the access log. Voice Hub stores only a salted fingerprint of each key (`api-keys.json` in Application Support), never the secret. LAN traffic is plain HTTP, including audio, results and the key. Use a protected transport such as Tailscale for sensitive remote use; this is not a public-internet service. Browser Origin headers and unsupported Host names are rejected.

The HTTP access log (`server-access.jsonl`) keeps recent request metadata: time, peer address, network kind, method, route, status, duration, the key's name and the authorization result. It never contains audio, text, headers or key secrets.

The `voice-hub` command talks to the app over a local Unix socket (`control/voicehub.sock` in Application Support) that only your user account can open; normal same-Mac control commands do not need the HTTP API. The command can also use HTTP explicitly with `--host` or as a fallback for speech and status commands.

**Check for Updates** (Settings → About, or `voice-hub update check`; the public app bundle ID only) sends one HTTPS request to `api.github.com` for the latest published release, and only when you click it or run the command. The request includes the Voice Hub version in `User-Agent`; GitHub receives the usual connection metadata, including your IP address. The app sends no speech or account data, and it never downloads or installs anything: an available update is a link to its release page.

Model setup contacts only the HTTPS origins recorded in `scripts/model-manifest.json`, verifies complete byte counts and SHA-256 values, and activates files atomically. After runtime and model setup, speech processing can operate offline.

The Git repository includes no model weights, generated runtime, recordings, transcripts, app bundle, or DMG. The downloadable macOS release contains local speech executables but no model weights. Its in-app installer downloads the Kokoro and Whisper defaults, or any optional models you request, only when you start a download or a repair (in the app or with `voice-hub`) into the current user's Application Support directory; model downloads do not upload audio or text.
