# Command-line tool

`voice-hub` lets you use and configure Voice Hub without opening its window: from Terminal, from a script, or through an agent acting for you on this Mac. Everything the app shows or lets you change has a command: transcription and read-aloud, live dictation, history, the failed-jobs queue, models, every setting, network access, pairing, API keys and app control. [App ↔ CLI parity](#app--cli-parity) lists each button and switch with its command. Only the approvals macOS keeps for a person have none ([What the command cannot do](#what-the-command-cannot-do)).

The command does not run speech models itself. It asks the running Voice Hub app to do the work.

- [Install](#install)
- [How it talks to the app](#how-it-talks-to-the-app)
- [Options and environment](#options-and-environment)
- [Output and JSON](#output-and-json)
- [Exit codes](#exit-codes)
- [When the app is not running](#when-the-app-is-not-running)
- [Commands](#commands)
- [Settings keys](#settings-keys)
- [Actions that delete something](#actions-that-delete-something)
- [Commands that share a secret or grant control](#commands-that-share-a-secret-or-grant-control)
- [App ↔ CLI parity](#app--cli-parity)
- [Remote use](#remote-use)
- [What the command cannot do](#what-the-command-cannot-do)

## Install

The command is on by default. When Voice Hub starts, it links its bundled tool as `~/.local/bin/voice-hub` by itself, with no click needed. Add `~/.local/bin` to your `PATH` if your shell does not already include it. You do not need to turn on the HTTP API to use the command.

- It makes the link only where nothing is at that path yet, or where the link is already Voice Hub's (it points into a Voice Hub app; the app's bundle identifier decides, not its name or path). A file, folder or link that belongs to another program is left exactly as it is, never overwritten, followed or removed.
- **Settings → Agents** shows where it is and has **Remove** and **Install** (put it back). The same from Terminal: `voice-hub cli status`, `voice-hub cli remove`, and `cli install` run from inside the app (see [cli](#cli)).
- When you remove it, Voice Hub remembers that and does not put it back at the next launch, until you install it again.
- The link points into the app, so the command always matches the installed app. If you move the app, the next launch of the moved app fixes a link that points to the old place of a Voice Hub app that can still be identified (its `Info.plist` is there and names Voice Hub, but its tool is gone). A link into an app that is gone altogether cannot be shown to be Voice Hub's, whatever the folder is called (`Voice Hub (1).app`), so it is treated as another program's link and left alone by launch, **Install** and **Remove**: move it away yourself. A link into another copy of Voice Hub that still works is left alone at launch; **Install** switches it to this copy.
- Isolated test copies (including a copy started with `VOICEHUB_APP_SUPPORT_DIR`) never touch `~/.local/bin`.

You can also run the tool straight from the bundle, without the link:

```bash
"/Applications/Voice Hub.app/Contents/MacOS/voice-hub" status
```

## How it talks to the app

On this Mac, `voice-hub` talks to the running app over a **local control channel**: a Unix socket inside Voice Hub's Application Support folder (`control/voicehub.sock`).

- Only your user account can open it. The folder is private to you (mode 0700), the socket is mode 0600, and the app also checks that the connecting process runs as the same user.
- It is not a network port. Nothing on your local network or Tailscale can reach it, whatever keys exist, and a web page in your browser cannot reach it either.
- It works whether or not the HTTP API is on, and it never needs an API key, even with **Require a key from this Mac too** turned on. Software running as you can already drive your apps; that setting protects the HTTP API from other accounts and casual scripts.

`voice-hub transcribe`, `voices`, `speak --out` and `speak --play` go through the same channel, so they work with the HTTP API off. If the control channel is missing (for example, an older Voice Hub without it), the commands that also work remotely (`status`, `voices`, `transcribe` and `speak`) fall back to the HTTP API on `127.0.0.1:<port>`, which then has to be on (the port defaults to 8788, or 18788 when running the CLI from a test bundle configured for that port). In that fallback, plain `speak` gets the audio from the API and plays it on this computer instead of in the app. If **Require a key from this Mac too** is on, the fallback also needs a key in `VOICEHUB_API_KEY`, and sending it needs `--yes`.

`--host 127.0.0.1` (or `localhost`, `::1`) still means this Mac: the command uses the control channel, and `--port` only changes where the HTTP fallback looks. Neither option chooses which app the control channel reaches. To talk to a test copy instead of the installed app, set `VOICEHUB_APP_SUPPORT_DIR` or `VOICEHUB_CONTROL_SOCKET`.

## Options and environment

```text
voice-hub [--json] [--yes|-y] [--launch] [--host HOST] [--port PORT] [--api-key KEY | --api-key-file FILE|-] <command> ...
```

Options can go before or after the command.

| Option | Meaning |
|---|---|
| `--json` | Print one JSON object instead of human text (see [Output and JSON](#output-and-json)). |
| `--yes`, `-y` | Confirm an action that deletes something, one that shares a secret or grants control, or one that uses an API key you give it ([see below](#commands-that-share-a-secret-or-grant-control)). Pass it only after the user said yes. |
| `--launch` | Start Voice Hub first if it is not running. |
| `--host HOST` | Use Voice Hub's HTTP API on another device (see [Remote use](#remote-use)). A loopback address (`127.0.0.1`, `localhost`, `::1`) counts as this Mac: the command still uses the control channel. |
| `--port PORT` | HTTP API port (default 8788, or `VOICEHUB_SERVER_PORT`). It applies only to HTTP: a `--host` device, or the fallback to `127.0.0.1` when the control channel is missing. Commands on this Mac use the control channel whatever the port. |
| `--api-key KEY` | API key for HTTP use: another device, or the local fallback while **Require a key from this Mac too** is on. Prefer `VOICEHUB_API_KEY`, so the key does not end up in your shell history or the process list. Giving a key (this, `--token` or `--api-key-file`) needs `--yes` (exit 6 without it, before anything is read or sent); a key from `VOICEHUB_API_KEY` or `VOICEHUB_TOKEN` needs `--yes` when it would be sent to an HTTP API. |
| `--api-key-file FILE` | Read that key from the first line of `FILE`, or from stdin with `-` (`… \| voice-hub --api-key-file - --host … status`), so it never appears on a command line or in a chat. Needs `--yes`, checked before the file or stdin is read. Cannot be combined with `--api-key`. |
| `--help`, `-h` | Help for any command, for example `voice-hub keys create --help`. |
| `--version` | The command's own version. |

| Environment variable | Meaning |
|---|---|
| `VOICEHUB_API_KEY` | API key for HTTP use (see `--api-key`). |
| `VOICEHUB_TOKEN` | Older name for the same thing, still read (and `--token` as an older spelling of `--api-key`). |
| `VOICEHUB_SERVER_PORT` | Default HTTP port. Like `--port`, it applies only to HTTP. |
| `VOICEHUB_APP_PATH` | Which `Voice Hub.app` `voice-hub app launch` opens. |
| `VOICEHUB_APP_SUPPORT_DIR` | Use an isolated Voice Hub state folder (testing). The command looks for the control socket inside it. |
| `VOICEHUB_CONTROL_SOCKET` | Exact control socket path (testing). |

The command never prints an API key, except the new secret that `keys create` hands out once and the one-time code and link that `pair` hands out, both only with `--yes`. With `--to-file` they go only into a new private file.

## Output and JSON

By default the command prints readable text: results on standard output, progress and notes on standard error.

With `--json` it prints exactly one JSON object on standard output:

- success: `{"ok": true, ...result fields}`
- failure: `{"ok": false, "error": {"code": "...", "message": "...", "hint": "..."}}`. `hint` is the next step, or `null`; some errors add `details`, such as the allowed values.

The field names in this document are stable. New fields may be added, so ignore fields you do not know. Times are ISO 8601 in UTC (`2026-10-03T18:00:00Z`) and a missing value is `null`. The examples below are wrapped for reading; real output is a single line.

Long operations (`models download`, `models repair`, `models verify`, `transcribe` and `dictation stop --wait`) first print progress as JSON Lines, one object per line with an `event` field, and the final object last:

```json
{"event":"progress","model":"large-v3-turbo","bytes":104857600,"total":1624555275}
{"event":"progress","model":"large-v3-turbo","bytes":209715200,"total":1624555275}
{"ok":true,"model":"large-v3-turbo","outcome":"downloaded"}
```

A script can read the last line, or skip every line that has an `event` field.

## Exit codes

| Code | Meaning | JSON `error.code` |
|---:|---|---|
| 0 | Success. | |
| 1 | The request failed. | `failed`, `internal`, `protocol`, `timeout` |
| 2 | Usage error or invalid value (including an admin command used with a remote `--host`). | `bad_request`, `invalid_argument`, `unknown_command` |
| 3 | Voice Hub is not running, or the control channel or HTTP API cannot be reached. | `not_running` |
| 4 | API key missing, wrong, expired or revoked, key without the needed scope, or a refused caller. | `unauthorized`, `forbidden` |
| 5 | No such setting, key, job, history entry or voice, or a model name Voice Hub does not know. | `not_found` |
| 6 | An action that deletes something, shares a secret, grants control or uses an API key was not confirmed with `--yes`. | `confirmation_required` |
| 7 | A person has to approve or change something in macOS first, such as the Microphone. | `needs_human` |
| 8 | Busy: a download is running, the model is in use, a recording is in progress, or the HTTP API is overloaded (`server busy` or `job queue full`). Try again later. | `busy` |
| 9 | Unavailable: the engine is off, the model is not downloaded, or the feature is not in this build. | `unavailable` |

Whisper models: asking for any managed id (`base`, `small`, `medium`, `large-v3`, `large-v3-turbo`) while it is not downloaded exits 9, with the matching `voice-hub models download <id>` hint. That includes `transcribe` without `--model` while the selected model is absent. Any other model name that is not on this Mac (for example `--model tiny`, which Voice Hub cannot download) exits 5. No selection is substituted.

## When the app is not running

The command never edits Voice Hub's saved settings behind its back; it always asks the running app. If Voice Hub is not running, commands that need it exit with code 3, with the hint `voice-hub app launch`. The exceptions are `app launch`, `app open`, `app relaunch`, the `cli` link commands, `app quit` (which exits 0 and reports `"was_running": false` when the app is already stopped), `help` and `--version`, plus the HTTP fallback described in [How it talks to the app](#how-it-talks-to-the-app). Add `--launch` to start the app automatically and then run the command:

```bash
voice-hub app launch
voice-hub --launch status
```

`app launch` opens the app in the background and waits up to 20 seconds for it to answer. If it is already running, nothing changes.

## Commands

| Group | Commands |
|---|---|
| Use | [`status`](#status), [`voices`](#voices), [`languages`](#languages), [`transcribe`](#transcribe), [`speak`](#speak), [`playback`](#playback) |
| Dictation | [`dictation`](#dictation), [`history`](#history), [`jobs`](#jobs) |
| Configure | [`models`](#models), [`settings`](#settings), [`audio devices`](#audio-devices) |
| Access | [`network`](#network), [`keys`](#keys), [`pair`](#pair) |
| App | [`app`](#app), [`cli`](#cli), [`storage`](#storage), [`update check`](#update-check), [`doctor`](#doctor), [`help`](#help) |
| Speech servers | [`servers`](#servers) (Mac only) |

### status

```bash
voice-hub status
```

App version, engines, dictation and playback state, and network access at a glance.

```json
{"ok": true,
 "app": {"version": "1.6.65", "build": "1.6.65", "pid": 4242},
 "engines": {"whisper": {"enabled": true, "ready": true, "model": "large-v3",
                         "model_installed": true, "language": "en"},
             "kokoro": {"enabled": true, "ready": true, "selected": true, "voice": "River"},
             "piper": {"enabled": false, "ready": false, "selected": false, "voice": null}},
 "dictation": {"state": "idle", "queued": 0, "held": 0, "failed": 0,
               "shortcut": "F16", "shortcut_registered": true},
 "playback": "idle",
 "network": {...same as network status...}}
```

`dictation.state` is `idle`, `recording` or `transcribing`; `playback` is `idle`, `generating`, `playing` or `paused`. `enabled` is the saved switch in **Settings → Models**; `ready` means the engine can be used now. For Whisper that needs the switch on, `whisper-cli`, and the **selected** model (`model`) downloaded: dictation and `voice-hub transcribe` never fall back to another installed model. `model_installed` says whether that selected model is on this Mac, so `"ready": false, "model_installed": false` means download it (`voice-hub models download <id>`) or pick an installed one (`voice-hub settings set stt.model <id>`); the human output reads `Whisper: unavailable (model large-v3 not downloaded)`. When the answer comes from the HTTP API instead (the fallback, or `--host`), it holds only `app` and `engines`, plus `"via": "http"`; there, Whisper's `ready` means at least one Whisper model is installed (`/stt` takes any installed model by name), and `model` and `model_installed` are absent.

### voices

```bash
voice-hub voices [--engine kokoro|piper]
```

With no `--engine` or with `--engine kokoro`, the JSON is the HTTP API's [`/voices`](API.md#voices) answer plus `"ok": true`:

```json
{"ok": true, "engine": "kokoro", "default": "River", "count": 32,
 "voices": [{"name": "River", "id": "af_river", "locale": "en-US",
             "group": "American English", "gender": "female", "installed": true}, ...],
 "unavailable": [...]}
```

`--engine piper` returns `engine`, `count` and `voices`, with `id` and `name` for each callable Piper voice. It does not include a `default` field.

### languages

```bash
voice-hub languages
```

```json
{"ok": true,
 "dictation": [{"code": "auto", "name": "Auto-detect"}, {"code": "en", "name": "English"}, {"code": "fr", "name": "French"},
               {"code": "es", "name": "Spanish"}],
 "speech": [{"locale": "en-US", "name": "American English", "voices": 20}, ...]}
```

### transcribe

```bash
voice-hub transcribe <file> [--language auto|en|fr|es] [--model base|small|medium|large-v3|large-v3-turbo]
voice-hub transcribe --job <id>
```

Transcribes an existing audio file (WAV, Ogg, MP3 or anything FFmpeg can read, up to 512 MiB). Without `--language` and `--model`, Voice Hub uses the dictation language and model chosen in Settings. Fresh installs use `auto` (Auto-detect); an explicit saved language is preserved. An explicit `--model` must be installed, or the command fails; Voice Hub never swaps in a different model.

The command always hands the file to Voice Hub as a background job (`POST /stt?async=1`: through the control channel on this Mac, over HTTP with `--host` or in the HTTP fallback) and then polls the job (`GET /jobs/<id>`). The command has no overall wait limit, but a lost connection can stop polling and the engine still has its [execution limits](API.md#queue-behavior). Progress goes to standard error, or to JSON Lines with `--json`, and the result comes last:

```json
{"event":"progress","state":"uploading","bytes":151726}
{"event":"progress","job_id":"6F1C2A4E-…","state":"queued","queue_position":1}
{"event":"progress","job_id":"6F1C2A4E-…","state":"running"}
{"ok":true,"job_id":"6F1C2A4E-…","text":"Remember to call the dentist on Monday."}
```

- If the job fails, or you interrupt the command, it prints the job id. An interrupted job keeps running in Voice Hub, and a finished result expires after five minutes (and can be evicted earlier): `voice-hub transcribe --job <id>` waits for that job and prints its text (`voice-hub help transcribe`).
Any managed `--model` while that model is not downloaded exits 9, and so does a run without `--model` while the selected model is absent. The hint names its download command; an unknown id exits 5.
- The transcript is not added to dictation history and is never typed into another app.

### speak

```bash
voice-hub speak "<text>" [--voice NAME] [--out file.wav | --play]
voice-hub speak --selection
```

Without `--out` or `--play`, the app reads the text aloud exactly like its **Speak** button: same engine, speaker and speed as in Settings.

`--selection` presses the **Speak** button itself: the app reads the text in its Speak box, or, when that is empty, the text selected in the app you used last (selection capture needs Accessibility and Automation for System Events). JSON: `{"ok": true, "started": true, "source": "speak_box"}` (or `"selection"`). If the button would refuse (Kokoro not downloaded), it exits 9 with the same words.

```json
{"ok": true, "speaking": true, "engine": "kokoro", "voice": "River"}
```

With `--out`, Voice Hub synthesizes the text with Kokoro (or Piper with `--voice piper:en_US-ljspeech-high`) and the command writes a WAV file instead of playing it. The file name must end in `.wav`.

```bash
voice-hub speak "Hello from Voice Hub" --voice River --out greeting.wav
```

```json
{"ok": true, "out": "greeting.wav", "bytes": 104448}
```

With `--play`, the command gets the audio the same way and plays it on this computer with `afplay`, instead of having the app speak it. `--play` and `--out` cannot be combined (exit 2). Remote `speak` (see [Remote use](#remote-use)) and the HTTP fallback play the audio the same way and print the same result:

```json
{"ok": true, "played": true, "bytes": 104448}
```

Audio for `--out` and `--play` is made by the same route as the HTTP API's `/tts`, so it is always at normal speed; the **Speed** setting applies only to the app's own read-aloud.

A voice you name must exist (`voice-hub voices`); otherwise the command exits 5 and lists the available voices. It never falls back to a different voice.

### playback

```bash
voice-hub playback pause     # pause, or resume if paused
voice-hub playback stop
```

```json
{"ok": true, "state": "paused"}
{"ok": true, "stopped": true}
```

`state` is `paused`, `playing` or `idle`.

### dictation

Live dictation with the Mac's microphone, controlled from the command line.

```bash
voice-hub dictation start
voice-hub dictation stop [--insert] [--wait]
voice-hub dictation toggle
voice-hub dictation cancel --yes
voice-hub dictation insert-last
```

- `start` begins recording: `{"ok": true, "state": "recording"}`. Already recording is fine. If Whisper is off or no Whisper model is installed, it exits 9 (so the Microphone prompt cannot appear before a model is downloaded). If the Microphone is not approved, it exits 7: the first time, macOS shows its prompt; click **Allow** and run the command again. If access was refused, turn it on in **System Settings → Privacy & Security → Microphone**.
- `stop` stops recording and queues the transcription: `{"ok": true, "job_id": "…", "state": "queued"}`.
  - By default the transcript is **not typed into any app**. It goes to history and becomes the last transcript (and to the clipboard if **Also copy each transcript to the clipboard** is on).
  - `--insert` behaves exactly like pressing the dictation shortcut: Voice Hub inserts the text into the destination at stop (falling back to the start target if needed), with the usual safety checks.
  - `--wait` waits for the transcript. Progress lines (`{"event": "progress", "job_id": "…", "state": "transcribing"}`) come first, then `{"ok": true, "job_id": "…", "text": "…", "delivery": "none"}`. `delivery` is `none`, `inserted`, `pasted`, `copied`, `held` (waiting for **Insert**) or `no_speech`.
  - Not recording: exit 2.
- `toggle` is the same as pressing the dictation shortcut: `{"ok": true, "state": "recording"}` or `{"ok": true, "state": "queued"}`.
- `cancel --yes` throws away the recording in progress and every queued job: `{"ok": true, "cancelled": 2}`.
- `insert-last` inserts the most recent transcript into the app that is in front (never Voice Hub itself), with the same checks as automatic insertion: `{"ok": true, "outcome": "inserted", "reason": null, "target": "TextEdit"}`. `outcome` is `inserted`, `pasted`, `copied` or `held`; `reason` explains a hold. No transcript yet: exit 5.

### history

Recent transcripts (up to 20, newest first; entry 1 is the newest).

```bash
voice-hub history list [--limit N] [--full]
voice-hub history show <N|id>
voice-hub history copy [<N>]
voice-hub history copy-last
voice-hub history clear --yes
```

```json
{"ok": true, "entries": [{"index": 1, "id": "…", "date": "2026-10-03T18:00:00Z",
                          "text": "Remember to call the dentist on Monday.", "chars": 39,
                          "origin": "this_mac", "origin_server": null}]}
```

`origin` says where the transcript was made: `server` (a Voice Hub speech server in Settings → Models), `this_mac` (this Mac's own models, including every fallback) or `unknown` (saved before Voice Hub recorded it). With `server`, `origin_server` is the name that server had in the list, or `null` for transcripts made before servers had names (older server entries may have no saved name). A dictation entry's `id` is its job's id, so a retried or recovered job is never listed twice.

- `list` shows 20 entries unless `--limit` says otherwise. Human output shortens long text; `--full` shows all of it. JSON always has the full text, however long the transcripts are: nothing is cut.
- `show <N|id>` returns `{"ok": true, "entry": {...}}`.
- `copy [<N>]` copies entry N (default 1) to the clipboard; `copy-last` copies the most recent transcript: `{"ok": true, "copied": true, "chars": 39}`.
- `clear --yes` deletes all history: `{"ok": true, "cleared": 12}`.

### jobs

The dictation queue: recordings waiting for transcription, transcripts held for **Insert**, and failed jobs. The list never contains transcript text.

```bash
voice-hub jobs list
voice-hub jobs retry <id>
voice-hub jobs discard <id> --yes
voice-hub jobs insert <id>
```

```json
{"ok": true, "jobs": [{"id": "…", "state": "failed", "created_at": "2026-10-03T18:00:00Z",
                       "target": "Safari", "needs_insert": false, "retryable": true,
                       "error": "audio decode failed", "chars": null, "insertion": "paste"}]}
```

`state` is `queued`, `transcribing`, `ready` or `failed`. `insertion` is `paste` (insert into the target app) or `none` (history only).

- `retry <id>` runs a failed job again while its recording is still kept: `{"ok": true, "job": {...}}`. A job that cannot be retried exits 2.
- A history-only job (`insertion: none`, from `voice-hub dictation stop` without `--insert`) whose transcript could not be saved to history (for example, the disk is full) is never dropped and never inserted. It stays in the list as `failed` and `retryable`, with `error` saying so; its recording and transcript are kept, and across a restart too, as long as Voice Hub can still write its small job list. `retry` then saves the kept transcript to history without transcribing again and answers `{"ok": true, "saved_to_history": true, "job": {..., "state": "delivered", "error": null}}` (the job then leaves the list); if saving still fails, it exits 1 and the job stays.
- `discard <id> --yes` deletes the job and its recording: `{"ok": true, "discarded": true}`.
- `insert <id>` is the popover's **Insert** button for a held transcript: `{"ok": true, "outcome": "inserted", "reason": null}`.

### models

```bash
voice-hub models list
voice-hub models download <id>
voice-hub models verify <id>
voice-hub models repair <id>
voice-hub models cancel
voice-hub models remove <id> --yes
voice-hub models enable <engine>
voice-hub models disable <engine>
```

Model ids:

| Id | What | Size |
|---|---|---|
| `large-v3` | Whisper large-v3, the default speech-to-text model. | 3.1 GB download; leave 3.7 GB free |
| `large-v3-turbo` | Whisper large-v3-turbo, optional: faster and slightly less accurate. | about 1.6 GB |
| `base` | Whisper base, optional: much smaller and less accurate. | 148 MB |
| `small` | Whisper small, optional. | 488 MB |
| `medium` | Whisper medium, optional. | 1.5 GB |
| `kokoro` | Kokoro text-to-speech (model + voices, 354 MB). A download, like large-v3; no model ships in the app. | 354 MB |
| `piper` | Piper `en_US-ljspeech-high` voice (model + config), optional. Also needs the Piper runtime; see docs/MODEL-DISTRIBUTION.md. | 114 MB |

```json
{"ok": true,
 "models": [{"id": "large-v3", "engine": "whisper", "kind": "stt", "title": "Whisper large-v3",
             "default": true, "optional": false, "bundled": false, "installed": true,
             "verified": true, "verified_at": "2026-10-03T18:00:00Z", "bytes": 3095033483,
             "size_on_disk": 3095033483, "selected": true, "downloadable": true, "removable": true},
            ...],
 "install": {"running": false, "model": null, "bytes": null, "total": null}}
```

`verified` is `true` after a full SHA-256 check, `false` if the file changed since or failed, and `null` if it was never fully checked.

- `download <id>` downloads a model and checks its exact size and SHA-256 before using it, with progress lines: `{"ok": true, "model": "large-v3", "outcome": "downloaded"}` (or `verified_existing` when a good copy is already there). Downloading large models takes time and disk space; agents must ask first. One download runs at a time (exit 8 otherwise). If the command is interrupted, the download continues in the app; stop it with `voice-hub models cancel`. An interrupted download restarts from the beginning on retry. Downloading `large-v3-turbo` does not select it; choose it with `voice-hub settings set stt.model large-v3-turbo`.
- `verify <id>` hashes the installed file: `{"ok": true, "model": "large-v3", "verified": true, "sha256": "…"}`. A size or SHA-256 mismatch, or a missing file, exits 1 with the hint `voice-hub models repair <id>`.
- `repair <id>` verifies the model and downloads a fresh copy only if the check fails.
- `cancel` stops the download, repair or check that is running, like Settings' **Cancel** button: `{"ok": true, "model": "large-v3", "operation": "download", "cancelled": true}`. A model that was already installed stays untouched. Nothing running exits 5.
- `remove <id> --yes` deletes a downloaded model: `{"ok": true, "model": "large-v3-turbo", "removed": true, "freed_bytes": 1624555275, "selection": "large-v3"}`. Models are never inside the app, so every downloaded model can be removed; a read-only models folder exits 9 and a model in use exits 8.
- `enable <engine>` / `disable <engine>` turn `whisper`, `kokoro` or `piper` on or off: `{"ok": true, "engine": "kokoro", "enabled": true}`. Turning on an engine whose model is missing exits 9 and says what to download. Downloading never turns an engine on or selects it.
  - Whisper's answer also has `ready`: `{"ok": true, "engine": "whisper", "enabled": false, "ready": false}`. `enabled` is the saved switch (Settings → Models → Whisper); `ready` is true when Whisper can transcribe now, by the same rule as `status`: the switch is on and the **selected** model (`stt.model`) is downloaded. Turning Whisper off is saved even when no Whisper model is downloaded, and it stays off after a later download. Left on, Whisper becomes ready by itself once the selected model is downloaded.
  - `disable whisper` while a dictation is recording, waiting or transcribing exits 8 and changes nothing, because turning Whisper off would discard it. Finish it with `voice-hub dictation stop`, or discard it with `voice-hub dictation cancel --yes`, then try again. `voice-hub settings set engines.whisper off` follows the same rule.

### settings

```bash
voice-hub settings list
voice-hub settings get <key>
voice-hub settings set <key> <value>
```

`settings list --json` describes every setting, so a script or agent can learn the app without this document:

```json
{"ok": true,
 "settings": [{"key": "tts.speed", "value": 1.0, "type": "number", "title": "Speed",
               "description": "Read-aloud speed for Speak and Speak Selection.",
               "allowed": null, "min": 0.5, "max": 2.0, "default": 1.0,
               "applies": "live", "section": "Text to Speech"}, ...]}
```

`type` is `bool`, `int`, `number`, `string`, `enum`, `shortcut` or `device`. `allowed` lists the accepted values when there is a fixed set. `applies` is `live` or `relaunch`.

- `get <key>` returns `{"ok": true, "setting": {...}}`. An unknown key exits 5 and lists the available keys in `error.details.available`.
- `set <key> <value>` returns `{"ok": true, "setting": {...}, "changed": true}`. Setting the value a setting already has is fine and returns `"changed": false`. An invalid value exits 2 and the message lists the allowed values.

On/off values accept `on`/`off`, `true`/`false`, `yes`/`no` and `1`/`0`. All keys are listed in [Settings keys](#settings-keys).

Turning `network.api`, `network.lan` or `network.tailscale` on, or `network.require_key_local` off, grants control: it needs `--yes` ([see below](#commands-that-share-a-secret-or-grant-control)). The other direction, and every other setting, does not.

### audio devices

```bash
voice-hub audio devices
```

```json
{"ok": true,
 "inputs": [{"uid": "BuiltInMicrophoneDevice", "name": "Built-in Microphone",
             "selected": false, "default": true}],
 "outputs": [{"uid": "BuiltInSpeakerDevice", "name": "Built-in Speakers",
              "selected": false, "default": true}]}
```

Use a `uid` or exact `name` with `settings set audio.microphone` or `audio.speaker`. These choices apply to Voice Hub only; your Mac's default devices do not change.

### network

```bash
voice-hub network status
voice-hub network api on|off          # on needs --yes
voice-hub network lan on|off          # on needs --yes
voice-hub network tailscale on|off    # on needs --yes
voice-hub network port <n>
voice-hub network require-key on|off  # off needs --yes
voice-hub network access-log [--limit N]
```

Opening access grants control, so `api on`, `lan on`, `tailscale on` and `require-key off` need `--yes` (exit 6 without it, with nothing changed). Closing it never does.

The switches are the same as `settings set network.*`. A change can restart the listener, so after `api`, `lan`, `tailscale`, `port` or `require-key` the command waits up to 3 seconds for the listener to leave `starting`/`stopped`, then prints the new status (the JSON also carries `"changed"`).

```json
{"ok": true,
 "api": {"enabled": true, "state": "ready", "address": "0.0.0.0:8788", "error": null},
 "port": 8788,
 "require_key_local": false,
 "loopback": {"open": true},
 "lan": {"switch": false, "open": false, "reason": "switch_off", "addresses": []},
 "tailscale": {"switch": true, "open": true, "reason": "open", "addresses": ["100.64.0.5"],
               "dns_name": "studio-mac.example.ts.net"},
 "keys": {"active": 1, "total": 2},
 "server": {"id": "6f1c2b3a-5d4e-4f60-8a7b-9c0d1e2f3a4b", "name": "studio-mac", "platform": "macos", "version": "1.6.65"},
 "devices": [{"id": "3f9a1c2e", "name": "my-macbook", "scopes": ["stt", "tts"], "expires_at": null,
              "last_used_at": "2026-10-03T18:00:00Z", "last_client": "tailscale"}],
 "pairing": null}
```

- `api.state` is `ready`, `starting`, `failed` or `stopped`.
- `reason` says why a remote switch is open or closed: `open`, `switch_off`, `api_off`, `no_keys` (the switch is on, but it stays closed until a device is paired or a usable key exists; a waiting pairing code opens it too) or `failed`.
- `open` is `true` only while the listener is ready and admits that network; trust it over `reason`. The human output prints `open` only when the JSON says `"open": true`. While the listener is still starting or restarting, a line that is about to open (This Mac, or a switch whose `reason` is `open`) reads `opening: listener starting` (or the listener's other state) instead.
- `server` is who this server is: its server ID (the same `id` as `GET /health`, `null` if its `server-id` file can't be read), name, platform (`macos` for this release) and version.
- `tailscale.dns_name` is this machine's MagicDNS name from `tailscale status --json`, or `null` when the `tailscale` command is missing or reports none. `network status` asks `tailscale` (at most once a minute, given up after 2 seconds); the `network` object of `status` and `doctor` shows the last name it got, or `null` before the first ask.
- `pairing` is the pairing code that waits for a device (`voice-hub pair`), or `null`: `{"client": "laptop", "expires_at": "…", "replaces": false}`. It never holds the code. The human output prints "Pairing: a code for laptop is waiting until 18:05", and a `Reach:` line that says in one sentence who can reach the port and what stops them.
- `discovery` says whether other devices find this server on the local network (Bonjour, `_voicehub._tcp`): `on` while the Local network listener is open, `off` otherwise. The record holds the server ID, name, platform, `v` and `pair=1` while a pairing code waits; no address and no secret. Being found grants nothing: a code or a key is still needed.
- `devices` lists the active keys (the same values `keys list` shows for them): what each may do, when it was last used and over which network (`last_client`: `loopback`, `lan` or `tailscale`). No secrets and no client addresses; `access-log` has those addresses. The human output prints them as "Paired devices" with the revoke command.
- `require-key on` turns on **Require a key from this Mac too**: loopback HTTP clients then need a key too. The `voice-hub` command itself never needs one.
- `access-log` shows the newest entries (50 unless `--limit` says otherwise), oldest first:

```json
{"ok": true, "entries": [{"time": "2026-10-03T18:00:00Z", "client_ip": "100.64.0.6",
                          "network": "tailscale", "method": "POST", "route": "/stt", "status": 200,
                          "duration_ms": 5321, "key": "transcription-client", "auth": "key"}]}
```

`key` is the name of the key the request sent, when Voice Hub recognises it, or `null`. `auth` is how the request was decided: `open` (`/health` and `/pair`), `local`, `key`, `missing_key`, `invalid_key`, `expired_key`, `revoked_key`, `missing_scope`, `no_remote_key`, `refused_network`, `refused_browser` or `refused_host`. `local` means a request from this Mac with **Require a key from this Mac too** off: it is allowed whatever key it sends, and if that key is an active key, `key` still names it (the key decided nothing). The log never contains a secret, a header, audio or text.

The human output shows one line per request. An allowed key request ends in `key <name>`; any other result that names a key shows both, as `<result> (key <name>)`, for example `revoked_key (key phone)` or `local (key transcription-client)`.

### keys

Named API keys let other devices use the HTTP API. See [API.md](API.md#named-api-keys) for what each key can reach.

```bash
voice-hub keys list
voice-hub --yes keys create <name> [--scope stt,tts] [--expires YYYY-MM-DD|Nd|never] [--to-file FILE]
voice-hub keys revoke <name|id> --yes
voice-hub keys rename <name|id> <new-name>
```

```json
{"ok": true,
 "keys": [{"id": "3f9a1c2e", "name": "transcription-client", "scopes": ["stt"],
           "created_at": "2026-10-03T18:00:00Z", "expires_at": "2027-01-01T22:59:59Z",
           "revoked_at": null, "last_used_at": "2026-10-03T18:05:00Z", "last_client": "tailscale",
           "status": "active", "legacy": false, "ephemeral": false}]}
```

- `create` hands out a secret, so it needs `--yes` (exit 6 without it, and no key is made). It makes a new key and prints its secret **once**: Voice Hub keeps only a salted fingerprint and cannot show it again.
- `--to-file FILE` writes the secret (one line) to `FILE` instead: a new file, readable by you only (mode 600). An existing `FILE` is never overwritten; the command then stops before any key is made. Nothing prints the secret, and the JSON has `"secret_file": "FILE"` instead of `"secret"`. Send it on without showing it, for example `ssh transcription-client 'umask 077; cat > ~/.config/voice-hub/key' < FILE`, then delete `FILE`.

  ```json
  {"ok": true, "key": {"id": "3f9a1c2e", "name": "transcription-client", "scopes": ["stt"], ...},
   "secret": "vhk_3f9a1c2e_example-secret-shown-once"}
  ```

  - Name: 1 to 64 letters, digits, `.`, `_` or `-`, unique among keys that are not revoked.
  - `--scope`: `stt`, `tts` or `stt,tts`. Give each device only what it needs. Without `--scope` the key gets both.
  - `--expires`: a date (`2027-01-01` means the end of that day, 23:59:59 in this Mac's time zone; `expires_at` shows that moment in UTC, such as `2027-01-01T22:59:59Z` in Paris), a number of days from now (`90d`) or `never` (the default). An expired key stops working; create a new one.
  - Secrets start with `vhk_`. Store them in a file only you can read, or in your password manager; never paste them into chats, logs or issues.
- `list` never shows secrets. `status` is `active`, `expired` or `revoked`. `legacy: true` marks `legacy-shared-token`, the access token imported from an earlier version. `ephemeral: true` marks a temporary key from the `VOICEHUB_SERVER_TOKEN` launch variable, which is never saved.
- `revoke --yes` turns a key off at once without affecting the others: `{"ok": true, "key": {...}}`. Revoking an already revoked key is fine. Revoked keys stay in the list so you can see when they were revoked.
- `rename` changes a key's name; its secret stays the same: `{"ok": true, "key": {...}}`.
- `revoke` and `rename` take a key's name or its id. Voice Hub looks for an exact name (upper or lower case does not matter) among keys that are not revoked first, then for an exact id, then for a revoked key with that name. It never acts on a different key than the one you named, and the result shows which key it changed.

Remote access closes by itself when the last usable key is revoked or expires, unless a pairing code is waiting.

### pair

Run on a speech server (a Voice Hub that another Mac sends its dictation and read-aloud to) to let one client in:

```bash
voice-hub --yes pair <client-name>
CODE=$(voice-hub --yes pair laptop)
voice-hub --yes pair laptop --to-file laptop.pairing
voice-hub pair --cancel
```

`pair` hands out a code that gets a device its own key and lets new devices reach the pairing route, so it needs `--yes` (exit 6 without it; nothing opens).

- It prints a **one-time code** such as `K7QM-2XFD`, alone on stdout, and on stderr a `voicehub://pair?…` link, this machine's Local network and Tailscale addresses that are on, and its port. Code and link work **once**, for **5 minutes**. On the client, open the link, or add this server in Voice Hub's Settings → Models → Add… and type the code. On a Mac running as the server, Settings → Local API → Add a device… opens the same kind of code. The client sends the code once to `POST /pair` ([API](API.md#pairing)) and gets its own key (`stt,tts`, never expires, named `<client-name>`) straight into its Keychain: no key is shown or copied here.
- The key is made only when the code is used; a code that ends unused leaves nothing behind. It ends when it is used, after 5 minutes, after **5 wrong codes**, when the server stops, or when another `pair` replaces it (one code at a time).
- While the code waits, the Local network and Tailscale switches that are on let devices reach `/health` and `POST /pair` even before any key exists; every other route still needs a key.
- The name follows the `keys create` rules. A name already used by a key that is not revoked is paired again: the old key is revoked when the new code is used, in the same write as the new key, and the notes (and `"replaces": true`) say so. Revoke a device with `voice-hub --yes keys revoke <client-name>`.
- `--to-file FILE` writes the code (line 1) and the link (line 2) to a new file readable by you only, instead of the terminal; nothing prints them, and the JSON has `"secret_file"` instead of `pairing.code` and `pairing.link`. An existing `FILE` is never overwritten (nothing opens).
- `pair --cancel` ends the code that is waiting, like **Cancel** in Settings: `{"ok": true, "closed": true, "client": "laptop"}` (`"closed": false` when nothing waited). It closes access, so it needs no `--yes`.
- If neither Local network nor Tailscale is on, or the API is off, nothing opens and it says what to turn on (exit 9).
- Treat the code and the link like a password until they are used. They are never written to the access log, diagnostics or `network status`.
- `voice-hub --yes keys create` still hands out a key once, for scripts and for older clients that paste a key.

```json
{"ok": true,
 "pairing": {"client": "laptop", "code": "K7QM-2XFD",
             "link": "voicehub://pair?code=K7QM-2XFD&id=6f1c…&name=speech-box&platform=macos&port=8788&a=192.0.2.10&a=100.64.0.5",
             "expires_at": "2026-11-15T18:05:00Z", "replaces": false,
             "server": {"id": "6f1c…", "name": "speech-box", "platform": "macos", "version": "1.6.65"},
             "port": 8788,
             "addresses": [{"network": "lan", "address": "192.0.2.10"}, {"network": "tailscale", "address": "100.64.0.5"}]}}
```

`addresses` lists the networks whose switch is on, Local network first.

### servers

The client side of `pair`: this Mac's list of speech servers, as in Settings → Models → Speech servers. The app makes every change with the same code as that pane, so the rules are the same, and an open Settings window shows the change at once.

```bash
voice-hub servers list
voice-hub servers found [--seconds N]
voice-hub servers add <host[:port]> (--code CODE|- | --code-file FILE) [--server-id ID] [--name NAME]   # needs --yes
voice-hub servers add --link URL|- | --link-file FILE [--name NAME]   # needs --yes
voice-hub servers add <host[:port]> --key-file FILE|- [--name NAME]   # needs --yes
voice-hub servers pair-again <server> (--code CODE|- | --code-file FILE | --key-file FILE|-)   # needs --yes
voice-hub servers rename <server> <name>
voice-hub servers move <server> up|down
voice-hub servers address add|remove <server> <ip>
voice-hub servers remove <server>        # needs --yes
voice-hub servers remove-key <server>    # needs --yes
voice-hub servers reset                  # needs --yes
voice-hub servers check <server>
```

`<server>` is the server's `id`, its name as listed (upper or lower case does not matter; a name two servers share is refused with their ids), or its number in `servers list` (1 is asked first).

**Adding a server.** On the server, run `voice-hub --yes pair <this-mac-name>`; then on this Mac:

```bash
voice-hub --yes servers add 100.64.0.7 --code -          # type or pipe the code
voice-hub --yes servers add --link-file laptop.pairing   # the file pair --to-file wrote
```

- `add`, `pair-again` and `remove` need `--yes` ([below](#commands-that-share-a-secret-or-grant-control)): without it they exit 6 before the code, link or key is read or anything is sent.
- The code, link or key never has to be typed into a chat: `-` reads it from stdin (first line), `--code-file`, `--link-file` and `--key-file` from a file (first line, at most 4 KiB; from a `pair --to-file` file, `--link-file` takes the link line). A key is never accepted on the command line. Nothing prints them, and errors never repeat them.
- With an address, the code goes to that address only, after its `/health` answers as a Voice Hub that is waiting for a device; with a link, only to an address whose `/health` `id` is the server the link names. The key that comes back goes straight into this Mac's Keychain. Nothing is saved until the server proved itself with that key (the same binding steps as Connect). Then, like Connect, speech runs on the speech servers (`speech.engine` becomes `servers`) and the server is checked once.
- `--server-id ID` (with an address and a code only) is how a server from `servers found` is added: the code goes only to the server whose `/health` `id` is `ID` (the `server_id` that `found` showed, and prints in its suggested command); if another server answers at that address by then, nothing is sent (`refused`, reason `other_device`) and the address is not saved as typed. Without it, whoever answers at the typed address gets the code, as when you type the address in Settings. A `server_id` that is not a server id is refused (exit 2) before anything is sent, never read as "any server".
- `--key-file` is for an older server without pairing codes (outcome `older_server`, exit 9): a key made there with `voice-hub --yes keys create <name> --to-file FILE`. It is saved as Settings saves a pasted key (Use a key instead), then checked.
- A server that is already in the list is not sent the code (exit 1, `already_added`, the `server` it is): use `pair-again`. A port is 1024 to 65535 (8788 when left out); write IPv6 with a port as `[2001:db8::7]:8788`.

```json
{"ok": true, "outcome": "added", "speech_engine": "servers",
 "server": {"position": 1, "id": "c0ffee00-…", "name": "Studio", "display_name": "Studio", "reported_name": "speech-box",
            "port": 8788, "bound": true, "server_id": "6f1c…", "key_name": "my-macbook", "has_key": true, "damaged": false,
            "addresses": [{"host": "100.64.0.5", "network": "tailscale", "source": "server", "dns_name": null, "removable": false}],
            "light": {"state": "not_checked", "title": "Not checked", "detail": "…"}},
 "light": {"state": "ready", "title": "Ready", "detail": "Speech to text and read-aloud run on this server.",
           "engines": {"whisper": true, "kokoro": true, "piper": false}}}
```

When adding or pairing again does not work, nothing is added, no key is kept, and `error.details.outcome` says why: `wrong_code` (exit 4, with `tries_left`), `code_closed` (exit 4: used or expired), `not_waiting` (no code waits there), `older_server` (exit 9), `refused` (no address answered as that server; `reason` is `network_closed`, `other_device`, `unverified`, `blocked_here` or `unreachable`), `unfinished` (the code was used but no usable key came back), `not_saved` (the Keychain or the list refused it), `same_server`, `already_added`, `invalid` (exit 2), `cancelled` (before the code was sent) or `abandoned` (after). For `unfinished`, `not_saved` and `abandoned` the server may have made a key this Mac did not keep: the hint names it (`voice-hub --yes keys revoke <name>` on the server; `key_name`). If the command is stopped (Ctrl-C) while it pairs, the app stops before it sends the code or saves anything. The same holds for `--key-file`: stopped before the key is saved, after the Keychain returned, or before the list is written, nothing is saved and the Keychain item holds the key it held before (none, for a new server). A list the store refuses to write (`not_saved`) leaves the key as it was too: no orphan key, no replaced key. A server removed while its key was being replaced stays removed (`gone`, exit 1); a rename, address or move made meanwhile is kept, because `pair-again --key-file` writes only the key (and, in the same write, forgets the replaced key's name).

**The other commands.**

- `list`: `{"ok": true, "speech_engine": "servers", "list_unreadable": false, "maximum": 32, "servers": [<server>, …]}`, each server as above, in order. `light` here is only `not_set_up` (no address or no key) or `not_checked`; `check` asks the server. Keys are never shown, only `has_key`.
- `found`: looks for `--seconds` (1 to 30, default 3), like Found on this network: `{"ok": true, "seconds": 3, "state": "ready", "servers": [{"server_id": "6f1c…", "name": "speech-box", "platform": "macos", "pairing": true, "host": "100.64.0.5", "port": 8788, "added": null}]}`. `pairing: true` means a code waits there; `added` is the entry it already is. Being found grants nothing. If macOS does not let Voice Hub use the local network it exits 7 (a person allows it in System Settings → Privacy & Security → Local Network).
- `pair-again`: a new code (or key) for a server in the list, like Pair again… (or Edit → Key): `{"ok": true, "outcome": "paired_again", "server": …, "light": …}`. The code goes only to that server's own addresses, and the new key replaces this Mac's key for it; name, addresses and place stay. On the server use the `key_name` from `list`, so the old key is replaced there too. After a new key, `key_name` is the name the server gives that key when it is checked (`/server/info`), or `null` until it is known; it is never the replaced key's name.
- `rename`: `{"ok": true, "server": …, "duplicate_of": null}`; `""` goes back to the server's own name. Two servers may share a name (`duplicate_of` names the other).
- `move`: one place `up` (asked sooner) or `down`: `{"ok": true, "server": …, "moved": true}` (`false` when it is already first or last). It answers `moved: true` only once the list was saved and read back; if the list can't be written it exits 1 and the order is unchanged.
- `address add`: the address must answer as that server and accept this Mac's key before it is saved, so the key never goes to another device. Only a bound server (`bound: true`) can get one. `address remove`: only a typed address (`removable: true`), never the last one; addresses from the server or found on the network are replaced when the server reports new ones. Both answer `{"ok": true, "server": …}`.
- `remove`: removes the server and deletes this Mac's key for it: `{"ok": true, "removed": <server>, "key_name": "my-macbook", "key_deleted": true}`. The list stops naming the key first; if the Keychain then refuses to delete it (or an earlier item of this server that a key change could not delete is still there), the server is still removed, `key_deleted` is `false` and the command says `Key stays in the Keychain for now; Voice Hub removes it on the next change.` (nothing uses that key any more). The key still works on the server until it is revoked there: `voice-hub --yes keys revoke <key_name>`. `key_name` is only ever the name the server gave for the key this Mac uses now; it is `null` when that is not known (for example right after `pair-again --key-file` when the check could not ask the server), and then the command names no key: find it on the server with `voice-hub keys list`.
- `remove-key`: deletes only this Mac's key (Edit → Remove key); the server stays listed as not set up: `{"ok": true, "server": …, "key_name": …, "key_deleted": true}` (`key_name` is `null` when not known, as for `remove`). `key_deleted` is `false` when an earlier Keychain item of this server (left by a key change whose deletion the Keychain refused) may still hold a key; the command then says `A copy of the key stays in the Keychain for now; Voice Hub removes it on the next change.`
- `reset`: only when `list` says `list_unreadable: true` (a list this version can't read: it is kept as it is, speech runs on this Mac, and every other `servers` command that changes or uses it exits 1 with the hint to reset): replaces it with an empty list and answers like `list`.
- `check`: asks the server now, like Check: `{"ok": true, "server": …, "light": {"state": "ready", …}}`. `state` is `ready` (with `engines`), `offline` (with `cause`: `unreachable`, `timeout`, `refused`, `error`, `blocked_on_this_mac` or `network_closed` and its `network`), `bad_key` (with `problem`: `missing`, `invalid`, `revoked`, `expired` or `missing_scope`) or `not_set_up`; `title` and `detail` are the words Settings shows. It exits 0 whatever the state; a name the server reports is saved, as in Settings. A server that was added while it ran an older Voice Hub (`"bound": false`) and has been updated since is bound by the check, with the key this Mac already has, once its `/server/info` confirms the ID its `/health` reports: `server_id`, `key_name` and the addresses it reports are saved, and the local network is used when it answers there. No new key, no pairing again. An older server, a refused key and an ID that `/server/info` does not confirm change nothing.

### cli

```bash
voice-hub cli status
voice-hub cli remove
"/Applications/Voice Hub.app/Contents/MacOS/voice-hub" cli install
```

The `~/.local/bin/voice-hub` link (see [Install](#install)). These run without the app.

```json
{"ok": true, "link": "<home>/.local/bin/voice-hub", "state": "linked",
 "target": "/Applications/Voice Hub.app/Contents/MacOS/voice-hub", "target_present": true,
 "tool": "/Applications/Voice Hub.app/Contents/MacOS/voice-hub", "removed_by_user": false, "on_path": true}
```

- `state` is `linked` (this copy), `other_copy` (another Voice Hub app; `target_present` says whether its tool still exists), `missing` or `foreign` (another program's file, or a link whose target cannot be shown to be a Voice Hub app, such as one into an app that is gone: `target` is `null`, it is never shown or touched).
- `tool` is the tool this command would link: itself, when it runs from inside Voice Hub.app, else `null`. `on_path` says whether `~/.local/bin` is in this shell's `PATH`.
- `install` links this copy, replacing a link into another Voice Hub, and forgets a removal. Run it from inside the app (a copy outside Voice Hub.app exits 9). Another program's file: exit 1, nothing changed.
- `remove` removes Voice Hub's link (never another program's file: exit 1) and remembers it, so the app leaves it removed (`"removed_by_user": true`). The marker is `~/.config/voice-hub/cli-link-removed`.

### app

```bash
voice-hub app launch
voice-hub app open
voice-hub app quit
voice-hub app relaunch
voice-hub app info
```

- `relaunch` is Settings' **Relaunch** (after a language change): `quit`, then `launch`. JSON: the `launch` answer plus `"was_running"`.

- `launch` starts Voice Hub in the background and waits up to 20 seconds until it answers. Already running is fine. It opens `VOICEHUB_APP_PATH` if set, otherwise the app that contains the command.
- `open` starts the app if needed and shows the full Dashboard window, including when both icons are off. It never changes Dock/menu-bar preferences. JSON: `{"ok": true, "opened": true}`. Reopening from Finder or Spotlight also shows Dashboard.

| Command | Control request | JSON result |
| --- | --- | --- |
| `app open` | `app.open` | `{"ok": true, "opened": true}` |

- `quit` quits Voice Hub and waits up to 10 seconds for it to close: `{"ok": true, "running": false, "was_running": true}`. If Voice Hub was not running, nothing happens and the command still exits 0: `{"ok": true, "running": false, "was_running": false}`. While a dictation is recording, `quit` exits 8 and Voice Hub keeps running, because quitting would lose the recording: stop it with `voice-hub dictation stop` (or discard it with `voice-hub dictation cancel --yes`), then quit. If a recording starts in the moment after Voice Hub accepted the quit, Voice Hub stays open to keep it, and the command notices within about a second and exits 8 with the same hint. Dictations already waiting or transcribing are saved on disk and continue after the next launch, so they do not block quitting.
- `info`:

```json
{"ok": true, "app": "Voice Hub", "version": "1.6.65", "build": "1.6.65",
 "bundle_id": "com.driptothebone.voicehub", "pid": 4242, "control_protocol": 1}
```

### storage

```bash
voice-hub storage
```

How much disk space Voice Hub's own files use: the number Settings shows under **Storage** (transcript history and app support, excluding models). It only reads; nothing is deleted. Speech models are listed with their sizes by `voice-hub models list`.

```json
{"ok": true, "bytes": 12288, "size": "12 KB",
 "path": "<home>/Library/Application Support/VoiceHub", "excludes": ["models", "whisper-runtime"]}
```

`path` is an absolute path at runtime; `<home>` above stands for your home directory. `size` is the same text Settings shows. Human output: `Voice Hub's own files use 12 KB (transcript history and app support, excluding models).`

### update check

```bash
voice-hub update check [--open]
```

- `--open` is **Open Download Page**: when an update is available, the command opens its release page (`https`, from the check itself) in your browser and adds `"opened": true`. If you pass `--open` and there is no page to open, it reports `"opened": false`.

This is the same check as **Settings → About → Check for Updates**. Voice Hub checks GitHub for updates only when you run this command or click the button, and it never downloads or installs anything: an available update is a link to its release page.

```json
{"ok": true, "outcome": "update_available", "checked": true, "current": "1.6.65",
 "latest": "1.7.0", "page": "https://github.com/driptothebone/voice-hub/releases/tag/v1.7.0",
 "message": "Version 1.7.0 is available."}
```

- `outcome` is `up_to_date`, `update_available` (with `latest` and `page`), `no_published_release` or `local_build`. `checked` says whether GitHub was asked.
- A build with a bundle ID other than `com.driptothebone.voicehub` is updated from source, so it answers at once without contacting GitHub: `{"ok": true, "outcome": "local_build", "checked": false, "current": "1.6.65", "bundle_id": "com.example.voicehub", "message": "This is a local build. It is updated from source, not from GitHub releases."}`.
- If GitHub cannot be reached, the command exits 1 with the hint to try again later.

### doctor

```bash
voice-hub doctor [--deep]
```

Checks everything a person may need to fix: macOS approvals, models, network access and the dictation shortcut. Each issue comes with the exact step to take.

```json
{"ok": true,
 "app": {"version": "1.6.65", "build": "1.6.65", "bundle_id": "com.driptothebone.voicehub", "running": true},
 "permissions": {
   "microphone": {"status": "not_determined",
                  "action": "Start a dictation (voice-hub dictation start, or the dictation shortcut) and click Allow when macOS asks"},
   "accessibility": {"status": "not_granted",
                     "action": "System Settings → Privacy & Security → Accessibility → turn on Voice Hub"},
   "automation": {"status": "unknown", "action": null, "note": "System Events isn't running, so this can't be checked now. …"},
   "local_network": {"status": "unknown", "note": "macOS doesn't let apps check this. …"},
   "firewall": {"status": "on", "stealth": false, "note": "If you turn on Local network or Tailscale access … allow Voice Hub …"},
   "gatekeeper": {"status": "passed", "note": "The app is running, so macOS already allowed it to open."},
   "keychain": {"status": "not_used", "note": "Voice Hub keeps no passwords or keys in the Keychain."}},
 "models": {...same as models list...},
 "network": {...same as network status...},
 "dictation": {"shortcut": "F16", "registered": true, "whisper_enabled": true, "whisper_ready": true},
 "probe": {"address": "127.0.0.1:8788", "health": {"ok": true, "status": 200},
           "voices": {"ok": true, "status": 200}},
 "issues": [{"id": "microphone", "severity": "info",
             "message": "macOS hasn't asked about the microphone yet. It will ask the first time you dictate; approve it then.",
             "action": "Start a dictation (voice-hub dictation start, or the dictation shortcut) and click Allow when macOS asks"},
            {"id": "accessibility", "severity": "info",
             "message": "Without Accessibility, Voice Hub can't type transcripts straight into apps …; it pastes from the clipboard instead.",
             "action": "System Settings → Privacy & Security → Accessibility → turn on Voice Hub"}]}
```

- `permissions.*.status` values: microphone `granted`, `denied`, `not_determined` or `restricted`; accessibility `granted` or `not_granted`; automation (System Events) `granted`, `denied`, `not_determined` or `unknown`; firewall `on`, `off` or `unknown`; keychain `not_used`, or `used` while the API key for a speech server is saved (the report never contains the key). macOS gives apps no way to read the Local Network setting, so it is always `unknown`, with a note.
- `issues[].severity` is one of:
  - `action`: a person must change something in System Settings before the feature can work. Only a Microphone that is denied or restricted is reported this way.
  - `warning`: something does not work yet, and the `action` is usually a `voice-hub` command. Examples: no dictation model downloaded, a network switch that is on but closed, Automation denied, a failed same-Mac HTTP check.
  - `info`: worth knowing, nothing is broken. Examples: macOS has not asked about the Microphone yet (it asks at the first dictation), Accessibility is not granted (Voice Hub pastes instead).
- When the HTTP API is on, doctor also makes the same requests a local agent such as Hermes makes, without a key: `GET /health` and `GET /voices` on `127.0.0.1:<port>`, reported under `probe` (`{"skipped": "api_off"}` when the API is off). `--deep` also synthesizes a short phrase with `POST /tts` and transcribes it back with `POST /stt` (`probe.tts`, `probe.stt`), which takes a few seconds. A failed check is a `warning` issue: `api_probe_<check>`, or `api_require_key_local` when **Require a key from this Mac too** refuses the keyless request.
- `dictation.whisper_enabled` is the saved Whisper switch; `whisper_ready` is true when Whisper can transcribe now (the switch is on and the selected model is downloaded, as in `status`). While no Whisper model is downloaded, the dictation shortcuts are off on purpose, so doctor reports the missing model, not a shortcut conflict.
- Exit code: 7 when at least one issue has severity `action`; otherwise 0, even when `issues` lists warnings or info, so read `issues` as well; 3 when Voice Hub is not running.

### help

```bash
voice-hub help
voice-hub help keys
voice-hub keys create --help
voice-hub --version
```

## Settings keys

`voice-hub settings list --json` is the authoritative list for the installed version; this table describes the current one.

| Key | Type | Values | Default | In Settings |
|---|---|---|---|---|
| `tts.engine` | enum | `kokoro`, `piper` | `kokoro` | Text to Speech → Engine |
| `tts.voice` | string | a voice of the current engine (`voice-hub voices`) | `River` | Text to Speech → Voice |
| `tts.speed` | number | 0.5 to 2.0, in steps of 0.05 | 1.0 | Text to Speech → Speed |
| `stt.model` | enum | installed Whisper models (`base`, `small`, `medium`, `large-v3-turbo`, or custom ids); `large-v3` is always accepted | `large-v3` | Speech to Text → Model |
| `stt.language` | enum | `auto`, `en`, `fr`, `es` | `auto` | Speech to Text → Dictation language |
| `dictation.sound` | bool | on/off | on | Play a sound when dictation finishes |
| `dictation.insertion_mode` | enum | `checked` (verify before inserting), `direct` | `checked` | Verify before inserting |
| `dictation.auto_copy` | bool | on/off | off | Also copy each transcript to the clipboard |
| `shortcuts.dictation.1`, `.2` | shortcut | see below, or `none` | `F16`, none | Speech to text → Macros → Start/stop dictation |
| `shortcuts.read_selection.1`, `.2` | shortcut | see below, or `none` | none | Text to speech → Macros → Read selected text aloud |
| `shortcuts.pause_resume.1`, `.2` | shortcut | see below, or `none` | none | Text to speech → Macros → Pause/resume speech |
| `shortcuts.stop_speech.1`, `.2` | shortcut | see below, or `none` | none | Text to speech → Macros → Stop speech |
| `audio.microphone` | device | `automatic`, or a device uid or exact name | `automatic` | Speech to text → Microphone |
| `audio.speaker` | device | `system`, or a device uid or exact name | `system` | Text to speech → Speaker |
| `interface.theme` | enum | `standard`, `retro` | `retro` | Appearance → Theme |
| `interface.coloured_menu_bar_icon` | bool | on/off | on | Appearance → Colour menu-bar icon |
| `interface.accent_colour` | enum | `app`, `system` | `app` | Appearance → Accent colour (Standard theme only) |
| `interface.crt_sweep` | bool | on/off | on | Appearance → CRT refresh sweep (Retro only; off under Reduce Motion) |
| `interface.language` | enum | `system`, `en`, `fr` (applies after relaunch) | `system` | Appearance → App language |
| `interface.show_in_dock` | bool | on/off | off | Appearance → Show in Dock (independent of window/menu bar) |
| `interface.show_in_menu_bar` | bool | on/off | on | Appearance → Show in menu bar (independent; both icons may be off) |
| `engines.whisper`, `engines.kokoro` | bool | on/off (`engines.whisper` is the saved switch; see [`models`](#models)) | on | Models |
| `engines.piper` | bool | on/off (turning it on needs the Piper voice and runtime) | off | Models |
| `network.api` | bool | on/off | off | Local API → Enable local API |
| `network.lan` | bool | on/off | off | Local network (Wi-Fi/LAN) |
| `network.tailscale` | bool | on/off | off | Tailscale |
| `network.port` | int | 1024 to 65535 | 8788 | Port |
| `network.require_key_local` | bool | on/off | off | Require a key from this Mac too |
| `speech.engine` | enum | `this_mac`, `servers` | `this_mac` | Models → Speech engine (`servers`: the speech servers in the list, first one first; this Mac's models stay the automatic backup) |

`speech.engine` also returns `servers`, the list in order (`id`, `name`, `host`, `port`), read-only. Servers are added, paired again, moved and removed with [`voice-hub servers`](#servers) or in Settings → Models, because each one needs the key it issued (`voice-hub --yes pair <name>` on the server); the keys go to the macOS Keychain only, one per server. No setting shows or accepts a key, and the command never prints one.

`tts.speed` applies to the app's own read-aloud (Speak, Speak Selection, the read-selection shortcut and voice previews). The HTTP API keeps normal speed.

**Shortcuts** are written as modifiers and a key joined by `+`: `F16`, `cmd+shift+d`, `ctrl+opt+r`. Modifiers are `cmd`, `opt` (or `alt`), `ctrl` and `shift`; the symbols `⌘ ⌥ ⌃ ⇧` work too. Keys are F1 to F20, A to Z, 0 to 9, `space`, `return`, `tab`, `esc`, `delete`, the arrow keys, `home`, `end`, `pageup` and `pagedown`. Function keys work on their own; any other key needs at least one of `cmd`, `opt` or `ctrl` (`shift` alone is not enough). Standard macOS shortcuts such as `cmd+c` are refused. The error says why. `none` clears the slot.

The special top-row keys of recent Mac keyboards work as one-press shortcuts too: `mic` (the microphone key), `dnd` (Do Not Disturb) and `spotlight`, each on its own, without modifiers (`microphone`, `do not disturb` and the names Settings shows, such as `Mic key`, work as well). These keys send no key code, so while Voice Hub runs it maps each assigned one to a free F13–F20 key in each keyboard's own user key mapping (the one `hidutil --matching` changes) and listens for that key. Only Voice Hub's own entries are added and removed, keyboard by keyboard, so remaps you made for one keyboard stay; a mapping you made yourself that already sends the key to F13–F20 is reused, never changed. A keyboard plugged in later gets the entry too. If the mapping cannot be written to every keyboard, the key is refused and the slot keeps its previous shortcut. The mapping is removed when you clear the shortcut or quit Voice Hub. If a keyboard does not take the removal, `set … none` still clears the slot, and the slot's `warning` (shown after the command, `null` otherwise) says the key's macOS function did not come back on every keyboard; Voice Hub tries again when a shortcut or keyboard changes, or when it opens, and the warning stays until the mapping is gone, after a relaunch of Voice Hub too. A keyboard that is unplugged is planned for again too, so a special key it kept off works again. A mapping you made yourself is reused only if no other mapping sends the same F-key: otherwise that other key would fire the same shortcut, and the special key is refused. While a special key is assigned, its macOS function (Dictation, Do Not Disturb, Spotlight) does not work. A special key that another slot already holds, or that has no free F13–F20 key left, is refused. `get` shows its name (`mic`) as the value and `Mic key` as `display`, never the F-key behind it.

Examples:

```bash
voice-hub settings set tts.voice Emma
voice-hub settings set tts.speed 1.2
voice-hub settings set stt.language fr
voice-hub settings set shortcuts.dictation.2 cmd+shift+d
voice-hub settings set shortcuts.dictation.1 mic
voice-hub settings set dictation.auto_copy on
voice-hub settings set interface.theme standard
voice-hub settings get stt.model --json
```

## Actions that delete something

`history clear`, `jobs discard`, `models remove`, `keys revoke`, `dictation cancel`, `servers remove-key` and `servers reset` delete data or cut off access. They need `--yes`:

- In an interactive Terminal without `--yes`, the command asks `Type yes to continue:`.
- In a script, or with `--json`, it exits 6 without doing anything.

Agents should ask the person before passing `--yes`.

## Commands that share a secret or grant control

A command that hands out or accepts a secret, or grants control, behaves like a command that deletes something. These need `--yes`:

| Command | Why |
|---|---|
| `keys create` | hands out an API key's secret |
| `pair <client-name>` | hands out a one-time pairing code and link, and lets new devices reach the pairing route |
| `network api on`, `settings set network.api on` | programs on this computer can use the HTTP API without a key |
| `network lan on`, `network tailscale on` (and `settings set network.lan\|network.tailscale on`) | other devices can reach the HTTP API |
| `network require-key off`, `settings set network.require_key_local off` | programs on this computer no longer need a key |
| `servers add` | sends a one-time pairing code to a speech server (or saves a key you give it), keeps the key in the Keychain and runs speech on the servers |
| `servers pair-again` | sends a new pairing code (or saves a key) and replaces this Mac's key for that server |
| `servers remove` | removes a speech server and deletes this Mac's key for it |

- Without `--yes` they exit 6 (`confirmation_required`) before anything is read, created or sent, with the message `This shares a secret / grants control: check with the user first.` and what the command would do. They never prompt, not even in a Terminal: the person who agrees is the user, so an agent must ask them, and pass `--yes` only after they said yes. The same words are in each command's `--help`.
- The app checks it too: the control request needs `"confirm": true`, so a client that skips the command gets the same refusal.
- Credential input needs `--yes` as well. A key given with `--api-key`, `--token` or `--api-key-file FILE|-` (a file or stdin) exits 6 without it, before the file or stdin is read and before any request is made, whatever the command; `help` and `--version` use no key and need nothing. A key from `VOICEHUB_API_KEY` or `VOICEHUB_TOKEN` is never sent to an HTTP API without `--yes` either (exit 6 before the request); commands that stay on this Mac's control channel never send it, so they need nothing for it.
- Secrets never have to appear in a chat or a terminal: `--to-file FILE` puts a new secret into a new private file (mode 600, never overwriting anything), `--api-key-file FILE|-` reads the key for another device from a file or from stdin (`voice-hub --yes --api-key-file ~/.config/voice-hub/laptop.key --host … transcribe a.wav`), and `servers add|pair-again` read a code, link or key with `-` (stdin), `--code-file`, `--link-file` or `--key-file`. `--to-file` keeps the file it made (created exclusively, mode 600) until the secret is written into it through that same handle; if something else is put at that path meanwhile, the command fails (exit 1) without writing to, emptying or removing it.
- Commands that close access (`api off`, `lan off`, `require-key on`, `pair --cancel`, `keys revoke` which already needs `--yes` as a removal) and every reading command (`keys list`, `network status`) need no `--yes`, and never show a secret.

## App ↔ CLI parity

Every action in the popover and in Settings, and the command that does it. `scripts/tests/test_cli_parity.py` checks that each button and switch in the app's sources is listed here and that each command exists.

| Where | In the app | Command |
|---|---|---|
| Popover | Dictate / stop | `voice-hub dictation toggle` (or `dictation start`, `dictation stop`) |
| Popover | Cancel a recording | `voice-hub dictation cancel --yes` |
| Popover | Copy the last transcript | `voice-hub history copy-last` |
| Popover | Recent transcripts (copy one) | `voice-hub history list`, `voice-hub history copy <N>` |
| Popover | **Insert** (a held transcript) | `voice-hub jobs insert <id>` |
| Popover | **Retry** | `voice-hub jobs retry <id>` |
| Popover | Discard a job | `voice-hub jobs discard <id> --yes` |
| Popover | Speak box + **Speak** / Speak Selection | `voice-hub speak "<text>"`, `voice-hub speak --selection` |
| Popover | **Clear** (the Speak box) | none needed: the command takes the text itself and has no Speak box |
| Popover | Pause / resume, Stop | `voice-hub playback pause`, `voice-hub playback stop` |
| Popover | Open Accessibility settings | none: a macOS approval for a person (`voice-hub doctor` names it) |
| Popover | Settings gear, Models button | `voice-hub app open` |
| Appearance | **Theme**, **Accent colour**, **CRT refresh sweep**, **Colour menu-bar icon** | `voice-hub settings set interface.theme\|interface.accent_colour\|interface.crt_sweep\|interface.coloured_menu_bar_icon <value>` |
| Appearance | **App language**, **Relaunch** | `voice-hub settings set interface.language <value>`, `voice-hub app relaunch` |
| Appearance | **Show in Dock**, **Show in menu bar** | `voice-hub settings set interface.show_in_dock\|interface.show_in_menu_bar on\|off` |
| Speech to Text | **Model**, **Dictation language** | `voice-hub settings set stt.model\|stt.language <value>` |
| Speech to Text | **Play a sound when dictation finishes**, **Also copy each transcript to the clipboard**, **Verify before inserting** | `voice-hub settings set dictation.sound\|dictation.auto_copy\|dictation.insertion_mode <value>` |
| Speech to Text | **Microphone** | `voice-hub audio devices`, `voice-hub settings set audio.microphone <uid>` |
| Speech to Text, Text to Speech | Macros: a shortcut slot, Clear this shortcut, **Special key** (Mic, Do Not Disturb, Spotlight) | `voice-hub settings set shortcuts.<action>.<1\|2> <keys\|mic\|dnd\|spotlight\|none>` |
| Speech to Text | **Storage**, **Clear history** | `voice-hub storage`, `voice-hub history clear --yes` |
| Text to Speech | **Engine**, **Voice**, **Speed** | `voice-hub settings set tts.engine\|tts.voice\|tts.speed <value>`, `voice-hub voices` |
| Text to Speech | Preview this voice | `voice-hub speak "<sentence>" --voice <id>` |
| Text to Speech | **Speaker** | `voice-hub settings set audio.speaker <uid>` |
| Models | **Whisper**, **Kokoro**, **Piper** switches | `voice-hub models enable\|disable <engine>` |
| Models | Download, **Verify**, **Repair**, **Delete**, Cancel | `voice-hub models download\|verify\|repair <id>`, `voice-hub models remove <id> --yes`, `voice-hub models cancel` |
| Models | Speech servers: **Run speech on** | `voice-hub settings set speech.engine this_mac\|servers` |
| Models | Speech servers: **Add…**, **Use a pairing code**, Connect | `voice-hub --yes servers add <host[:port]> --code -`, `voice-hub --yes servers add --link-file FILE` |
| Models | Speech servers: Found on this network, **Add** (a found server) | `voice-hub servers found`, then the command it prints: `voice-hub --yes servers add <host:port> --server-id <server_id> --code -` |
| Models | Speech servers: **Use a key instead** | `voice-hub --yes servers add <host[:port]> --key-file FILE` |
| Models | Speech servers: **Check**, ↑ / ↓ | `voice-hub servers check <server>`, `voice-hub servers move <server> up\|down` |
| Models | Speech servers: **Pair again…**, **Edit** (a new key) | `voice-hub --yes servers pair-again <server> --code -` (or `--key-file FILE`) |
| Models | Speech servers: detail, name **Save**, **Add an address**, an address's **Remove** | `voice-hub servers list`, `voice-hub servers rename <server> <name>`, `voice-hub servers address add\|remove <server> <ip>` |
| Models | Speech servers: **Remove**, **Remove key**, **Reset list** | `voice-hub --yes servers remove <server>`, `voice-hub --yes servers remove-key <server>`, `voice-hub --yes servers reset` |
| Models | Speech servers: **Edit** (another address or port of an older, unbound server) | none: remove it and add it again (`servers remove`, `servers add`) |
| Models | Speech servers: **Download in Models** | `voice-hub models download <id>` |
| Local API | **Enable local API** | `voice-hub --yes network api on`, `voice-hub network api off` |
| Local API | **Local network (Wi-Fi/LAN)**, **Tailscale** | `voice-hub --yes network lan\|tailscale on`, `voice-hub network lan\|tailscale off` |
| Local API | **Port** | `voice-hub network port <n>` |
| Local API | **Require a key from this Mac too** | `voice-hub network require-key on`, `voice-hub --yes network require-key off` |
| Local API | **Show access log** | `voice-hub network access-log` |
| Local API | **Add a device…**, **Show pairing code**, **Pair again**, **New code**, Copy link | `voice-hub --yes pair <name>` (`--to-file FILE` for the code and link) |
| Local API | Cancel (a waiting code) | `voice-hub pair --cancel` |
| Local API | **Create key…** (**Speech to text**, **Text to speech**, **Expires**), Copy | `voice-hub --yes keys create <name> --scope … --expires … [--to-file FILE]` |
| Local API | **Revoke** | `voice-hub keys revoke <name\|id> --yes` |
| Agents | **Install**, **Remove** (the `~/.local/bin/voice-hub` link) | `voice-hub cli install`, `voice-hub cli remove`, `voice-hub cli status` |
| About | **Check for Updates**, **Open Download Page** | `voice-hub update check`, `voice-hub update check --open` |

Dialog buttons (**Cancel**, **OK**, **Done**, **Close**, **Create**, **Copy**) confirm or close the step above them; on the command line `--yes` (or nothing) plays that part.

## Remote use

With `--host` set to another machine's address, the command uses that machine's HTTP API. Only these commands work remotely:

- `status` (it reads `/health`, which needs no key),
- `voices`,
- `transcribe` (submitted as a job on that Mac and followed with `GET /jobs/<id>` using the same key, as on this Mac),
- `speak` (with `--out`, or played on the computer you run the command on: `{"ok": true, "played": true, "bytes": …}`).

Apart from `help` and `--version`, other commands are local-only and exit 2 with "works only on this Mac". Run it on that Mac instead. `--port` (or `VOICEHUB_SERVER_PORT`) sets the remote Mac's API port.

The key comes from `--api-key` or `--api-key-file`, then `VOICEHUB_API_KEY`, then the older `VOICEHUB_TOKEN`. Prefer a file, so the key never appears on a command line. Using a key needs `--yes` (ask the user first); without it the command exits 6 before the key is read or anything is sent:

```bash
voice-hub --yes --api-key-file ~/.config/voice-hub/laptop.key --host 100.64.0.5 transcribe meeting.m4a --language en
```

The remote Mac must have its API on, the matching network switch on and a key with the right scope (`stt` for `transcribe`, `tts` for `voices` and `speak`). Use its numeric address; host names are refused.

## What the command cannot do

Some steps need a person at the Mac, because macOS only accepts a human click for them:

- **Open** on the standard downloaded-app confirmation, after the [download verification checks](INSTALL.md) pass.
- the **Microphone**, **Accessibility**, **Automation** and **Local Network** approvals,
- the macOS firewall's prompt to accept incoming connections.

Voice Hub uses the keychain only to keep the key of each speech server you add, if you add one.

Run `voice-hub doctor` to see which approvals are missing and the exact click for each. Exit code 7 from any command means the same thing: ask the person to do the step in the message, then run the command again. Never try to work around these prompts.

The full HTTP contract, including jobs and the OpenAI-compatible routes, is in [API.md](API.md). The step-by-step setup guide for agents is [AGENT-SETUP.md](AGENT-SETUP.md).
