<div align="center">
  <img src="docs/images/voice-hub-header.png" width="436" alt="voice-hub" />
  <p><strong>Dictate into your Mac and have it read text aloud, without a cloud speech service.</strong></p>
  <a href="https://github.com/driptothebone/voice-hub/releases/latest">Download for macOS</a> · <a href="docs/INSTALL.md">Installation guide</a> · <a href="LICENSE">MIT license</a>
  <p><sub>Part of the <strong>tic-tools</strong> suite: visualizer · voice-hub · snippet-bar · services-hub</sub></p>
</div>

voice-hub is a menu-bar app for people who would rather speak than type, transcribe voice notes, or listen to text. It runs on Apple-silicon Macs with macOS 14 or later. No account or subscription is needed. There is no Linux desktop app yet. See [Linux](#linux) for what runs there.

voice-hub works on its own; it does not need services-hub. Dictation, read-aloud, model downloads and switches, the optional HTTP API, and the local `voice-hub` command are owned by voice-hub. services-hub can optionally mirror the API switch; leaving it uninstalled or closed does not disable these features. See [standalone operation](docs/ARCHITECTURE.md#standalone-operation) for the runtime boundaries.

## Two looks

**Retro CRT is the fun default** for new installs. Prefer native macOS controls? Choose **Settings → Appearance → Theme → Standard** — one switch away. Your saved theme choice is preserved on upgrade.

| Retro CRT — default | Standard — opt-in |
|---|---|
| <img src="docs/images/voice-hub-retro-popover.png" width="420" alt="voice-hub in the Retro CRT theme" /> | <img src="docs/images/voice-hub-standard-popover.png" width="420" alt="voice-hub in the Standard theme" /> |

## Install

1. Download the versioned `.dmg` and matching `.sha256` from [Releases](https://github.com/driptothebone/voice-hub/releases), check the download as shown in the [installation guide](docs/INSTALL.md), and drag **Voice Hub.app** into **Applications**. Open the copy in Applications, not the disk image.
2. Version **1.6.65** is signed with Apple Developer ID and notarized, with the ticket stapled to the DMG. Click **Open** if macOS asks you to confirm the download. If it still blocks the app, see the [installation guide](docs/INSTALL.md); do not disable Gatekeeper or strip quarantine. voice-hub opens its Dashboard; the gear there or in the menu bar opens Settings.
3. **No speech model is in the DMG; download the ones you need once** in **Settings → Models** (until then the panel shows an orange "Speech models missing — download in Settings" line): **Kokoro read-aloud model → Download 354 MB** for reading aloud, and **Whisper large-v3 model → Download 3.1 GB** for dictation. Leave at least **3.7 GB free** for large-v3; repair can temporarily need room for both old and new copies. If you prefer something lighter, the optional **large-v3-turbo** model is about **1.6 GB**, faster and slightly less accurate; large-v3 stays the default and voice-hub only uses turbo if you choose it. Every download is checked against its exact size and SHA-256 before use. Wait until voice-hub says the model is ready.
4. To dictate, put the cursor in a text field, click **Dictate** or press **F16**, and grant **Microphone** when macOS asks. Start again if the prompt interrupted the first attempt, then click **Stop & Transcribe** or press **F16** again. If voice-hub cannot safely insert the text, use **Copy Last** or **Recent**. To hear text aloud, type or paste it into voice-hub and click **Speak**; that needs no Microphone, Accessibility or Automation approval.

The download needs internet access; once a model is installed, speech processing works offline. **Check for Updates** (or `voice-hub update check`) makes a GitHub request only when you use it and does not install updates. [Full installation and troubleshooting steps](docs/INSTALL.md).

### Approvals macOS asks you for

macOS asks for approvals as you use the features that need them. voice-hub never asks you to turn off a protection.

| Approval | When | Needed for |
|---|---|---|
| **Open** (Gatekeeper) | First launch after downloading | Confirm you meant to open the verified download. |
| **Microphone** | First dictation | Dictation. Read-aloud works without it. |
| **Accessibility** | When voice-hub tries to insert a transcript or read selected text | Direct insertion, destination checks and **Speak Selection**. You can decline and paste transcripts yourself. |
| **Automation → System Events** | When voice-hub uses System Events for **Speak Selection** or a fallback paste | Copying a selection to read aloud, or pasting a transcript. Manual copy and paste still work without it. |
| **Local Network** and the firewall’s **incoming connections** prompt | When you use optional network features | Finding and connecting to speech servers, or letting your other devices reach this Mac. |

No Screen Recording, Input Monitoring, Full Disk Access, Camera or Contacts access. voice-hub uses the macOS Keychain only if you add a speech server: it then stores that server's key there, and nowhere else. `voice-hub doctor` shows what is approved and the exact click for anything missing. [Permissions explained](docs/PERMISSIONS.md).

## How to use it

1. **Speak → text:** Start dictation, speak, then stop. Whisper transcribes the recording on your Mac; voice-hub inserts the result if the destination is still safe, or keeps it for **Insert** or **Copy Last**.
2. **Text → speech:** Select text in another app and use **Speak Selection**, or paste it into voice-hub and click **Speak**. Kokoro generates the audio locally and plays it through your chosen speaker.
3. **Download once, use offline:** Models stay on your Mac. Internet is needed for the explicit model downloads and manual update checks, not for dictation or read-aloud.

- **Dictation:** Click **Dictate** or press F16 to start, then press again or click **Stop & Transcribe**. Local whisper.cpp runs Whisper **large-v3** by default (or large-v3-turbo if you choose it); voice-hub never silently substitutes another model. It queues recordings durably and handles one transcription at a time; you can start another recording while it works. The menu-bar state shows recording or queue progress. Audio at least 90 seconds long is split into shorter pieces, though long recordings still take time and can fail if conversion or a chunk fails.
- **Delivery and history:** voice-hub chooses the destination when you stop recording and checks it before inserting. If the destination changed, it holds the text and offers **Insert**; **Copy Last** and **Recent** let you retrieve transcripts. Recent keeps up to 20 entries on disk. If automatic insertion is blocked, use the clipboard/manual paste. Turn on **Also copy each transcript to the clipboard** if you always want a copy there. Accessibility improves destination checks but is not required for the hotkey.
- **Read aloud:** Select text in another app and click **Speak Selection**, or type/paste into voice-hub and click **Speak**. Uses Kokoro, a one-time 354 MB download in **Settings → Models**. Pick and preview voices and set the reading **Speed** in **Settings → Text to speech**. Use **Pause/Resume** to continue from the same place, or **Stop** to end the reading.

**Settings live in the Dashboard window, not inside the menu-bar popover.** Click the wide rectangular gear to open that window on Settings. The small grey footer links are **Dashboard** at bottom-left and **Quit** at bottom-right. Only one copy of voice-hub runs at a time; opening it again brings up the existing copy.

### Where to find Settings

The Dashboard's Settings directory is ordered **Appearance → Text to speech → Speech to text → Models → Local API → Agents → About**:

- **Appearance:** theme, accent colour, CRT sweep, menu-bar icon colour, app language (system, English or French), **Show in Dock** and **Show in menu bar**.
- **Text to speech:** engine, voice and preview, reading speed, per-app speaker and read-aloud Macros.
- **Speech to text:** model, dictation language, insertion checks, transcript clipboard copy, per-app microphone, dictation Macros and history.
- **Models:** download, verify, repair or delete models; choose **This Mac** or configure **Speech servers**.
- **Local API:** optional HTTP API, network access, named keys and access log.
- **Agents:** install the `voice-hub` command-line tool.
- **About:** app information and manual update checks.

Your microphone/speaker choices apply only to voice-hub, without changing the Mac's defaults. Every setting can also be read and changed with `voice-hub`; `voice-hub storage` reports storage use and `voice-hub update check` checks for updates.

## Shortcuts and mouse buttons (Macros)

Each action is independent and optional, with **up to two shortcut slots**. Shortcuts work while you are in another app; they do not need Accessibility permission just to register.

| Action | What it does | Fresh-install shortcut | Settings page |
|---|---|---|---|
| **Start/stop dictation** | Press once to record; press again to stop and transcribe. | **F16** in the first slot; second empty | Speech to text → Macros |
| **Read selected text aloud** | Reads the text selected in the app you are using. | Both empty | Text to speech → Macros |
| **Pause/resume speech** | Pauses reading; the same key or mouse button resumes where it stopped. | Both empty | Text to speech → Macros |
| **Stop speech** | Ends the current reading, rather than pausing it. | Both empty | Text to speech → Macros |

An upgrade keeps your previously chosen dictation key. The other actions do nothing from the keyboard until you add a shortcut; they do not inherit F16.

1. Open the relevant Settings page and find **Macros**.
2. Click **Add** in an empty slot, then press the key or key combination. Click an assigned slot to replace it, **×** to clear it, or **Esc** to cancel capture. Switching to another app cancels capture too.
3. For a mouse button, use your mouse software (for example Razer Synapse or Logitech's software) to map that button to a key such as **F13–F19**. Click **Add**, then press the mapped mouse button. voice-hub records the key it sends, not a raw mouse-button number.

Function keys can be used alone. Other keys need **⌘**, **⌥** or **⌃**; **Shift alone is not enough**. voice-hub refuses plain typing keys and standard macOS shortcuts such as **⌘C**. Using the same key for different actions shows a warning; a duplicated key is registered only for the first slot in action order (dictation, read selection, pause/resume, stop). A key already registered by another app or macOS can fail to activate; another hotkey tool such as **skhd** can also swallow the key before voice-hub sees it. Remove that conflicting binding or choose another key. Dictation shortcuts are off while Whisper is off or its model is unavailable.

The **Mic**, **Do Not Disturb** and **Spotlight** keys on recent Mac keyboards can be one-press shortcuts too: click a slot, then press the key on its own (or choose it under **Special key**). On a Japanese (JIS) keyboard, choose it under **Special key**: a press there cannot be told from the keyboard's own ¥, ろ or keypad comma key. These keys send no key code, so while Voice Hub runs it maps the key to a free F13–F20 key in each keyboard's own key mapping (the one `hidutil --matching` changes) and adds and removes only its own entry, so a remap you made for one keyboard stays as it is. A keyboard plugged in later gets the entry too; no extra permission is needed. While such a key is assigned, its macOS function (for example Dictation) does not work. It works again when you clear the shortcut or quit Voice Hub.

<img src="docs/images/voice-hub-retro-settings-macros.png" width="760" alt="voice-hub Dashboard Settings in Retro CRT, showing the Text to speech page and its three Macros actions with two Add slots each" />

You can also configure the slots with the command-line settings keys:

- `shortcuts.dictation.1` / `shortcuts.dictation.2`
- `shortcuts.read_selection.1` / `shortcuts.read_selection.2`
- `shortcuts.pause_resume.1` / `shortcuts.pause_resume.2`
- `shortcuts.stop_speech.1` / `shortcuts.stop_speech.2`

```bash
voice-hub settings set shortcuts.read_selection.1 F13
voice-hub settings set shortcuts.pause_resume.1 F14
voice-hub settings set shortcuts.stop_speech.1 F15
voice-hub settings set shortcuts.dictation.2 cmd+shift+d
voice-hub settings set shortcuts.stop_speech.2 none  # clear this slot
```

These are examples, not extra defaults. See the [shortcut syntax and settings reference](docs/CLI.md#settings-keys).

## Privacy and network access

Recordings and text are processed on this Mac by default. If you select **Speech servers** in **Settings → Models**, voice-hub can send audio or text to the servers you added. In-flight recordings and recent transcript history are stored locally; you can clear history in Settings. There is no account or telemetry. The explicit model download and manual update check do contact their respective hosts. See [privacy and data locations](PRIVACY.md).

The optional HTTP API is **off by default**. When you turn it on, it listens only on this Mac (`127.0.0.1:8788`); a fresh install exposes nothing beyond this Mac.

- **This Mac needs no key by default.** Apps and scripts running on this Mac can use the API without a key, so local integrations keep working unchanged. A program running as you can already read your files and drive your apps, so a key here adds friction rather than real protection. If you want one anyway, turn on **Require a key from this Mac too**. It stops other user accounts and casual scripts, but it is not a hard wall against software running as you, which can still use the `voice-hub` command. While it is off, a key sent by a program on this Mac is not checked: it never makes a request fail and only names the caller in the access log. Web pages in your browser are always refused.
- **Other devices use named API keys.** Two switches, **Local network (Wi-Fi/LAN)** and **Tailscale**, are off by default. Create one key per device (for example `transcription-client` or `phone`) with only what it needs (speech to text, text to speech) and an optional expiry. voice-hub shows the secret once and keeps only a salted fingerprint; you can rename a key or revoke it without affecting the others. With neither a usable key nor a waiting pairing code, the switch stays closed. Use **Add a device…** to pair another voice-hub app without copying a key.
- **Keys never unlock settings, history, models or the access log.** Those are available only on this Mac, in the app and through the `voice-hub` command.
- **Show access log** lists recent callers with the key name and whether access was allowed, never the secret, audio or text.

Local-network traffic is plain HTTP; prefer Tailscale for sensitive remote use and do not expose the API to the public internet. If you used an access token in an earlier version, it keeps working as a key named `legacy-shared-token` (see the [release notes](docs/RELEASE-NOTES-1.6.31.md)). The [API contract](docs/API.md) describes endpoints, keys and scopes.

## Use it from the command line or with an agent

Everything you can see or change in voice-hub can also be done with the `voice-hub` command, so you, a script or an agent on this Mac can run it without opening the window. voice-hub links it into `~/.local/bin` by itself when it starts, and never over another program's file; **Settings → Agents** shows it and can remove it (add that folder to your `PATH` if needed). Commands that hand out a secret or open access, like `keys create`, `pair` or `network lan on`, need `--yes`, so an agent has to ask you first. The command talks to the running app over a private local channel that only your user account can open, so it works with the HTTP API turned off and never needs a key on this Mac.

```bash
voice-hub status
voice-hub settings list --json             # every setting, its value and allowed values
voice-hub settings set tts.voice Emma
voice-hub --yes keys create transcription-client --scope stt --expires 90d
voice-hub transcribe recording.wav --language en --json
voice-hub speak "Hello" --voice River --out hello.wav
voice-hub doctor                           # approvals, models and network, with the next step for each
```

Every command has `--help` and `--json`, and uses [documented exit codes](docs/CLI.md#exit-codes). Use `--yes` to confirm destructive actions in scripts; the CLI also requires it for actions that share a secret or grant access. If the app is not running, the command says so (exit code 3); `voice-hub app launch` starts it. The command cannot click macOS approvals for you (first-open confirmation, Microphone, Accessibility, Automation, Local Network, firewall); `voice-hub doctor` says which ones are missing and where to click. Full reference: [CLI.md](docs/CLI.md). Setting voice-hub up with a coding agent? Point it at the [agent setup guide](docs/AGENT-SETUP.md).

### Use with Hermes or other agents

**On the same Mac, no key is needed by default.** Agents such as Hermes can use voice-hub as their speech provider through two small command adapters: one posts an audio file to `http://127.0.0.1:8788/stt` and saves the returned `text`; the other posts `{"text": "...", "voice": "River"}` to `http://127.0.0.1:8788/tts` and saves the WAV it gets back. Turn on the API first (**Enable local API**, or `voice-hub --yes network api on`).

```bash
curl -sS -X POST -H "Content-Type: audio/ogg" -H "Accept: application/json" \
  --data-binary @voice-note.ogg http://127.0.0.1:8788/stt
curl -sS -X POST -H "Content-Type: application/json" -H "Accept: audio/wav" \
  -d '{"text":"All done.","voice":"River"}' -o reply.wav http://127.0.0.1:8788/tts
```

**From another machine, use a key with only the scope it needs.** For example, a Raspberry Pi project that only transcribes, over Tailscale:

```bash
# On the Mac
voice-hub --yes keys create transcription-client --scope stt --to-file transcription-client.key
voice-hub --yes network api on
voice-hub --yes network tailscale on

# On the Pi: securely transfer the key to ~/.config/voice-hub/transcription-client.key (mode 600)
(
  set -e
  umask 077
  header=$(mktemp "${TMPDIR:-/tmp}/voicehub-header.XXXXXXXX")
  trap 'rm -f "$header"' EXIT
  { printf 'Authorization: Bearer '; cat "$HOME/.config/voice-hub/transcription-client.key"; } > "$header"
  curl -q -sS -X POST -H @"$header" \
    -H "Content-Type: audio/wav" -H "Accept: application/json" \
    --data-binary @question.wav "http://100.64.0.5:8788/stt?language=en"
)
```

Replace the example address with the Mac’s numeric Tailscale address (shown by `voice-hub network status`). Do not use its hostname. For a remote agent, set that address as the base URL and have its HTTP adapter read the key from a private file and attach the bearer header without logging it. See the [API reference](docs/API.md) and [agent setup guide](docs/AGENT-SETUP.md).

## Limits and troubleshooting

- **Platform:** macOS 14+ on Apple silicon; the Mac release does not run on Intel or Windows. Linux has the headless server only. See [Linux](#linux). The Whisper large-v3 model needs about 3.1 GB to download and at least 3.7 GB free for installation (large-v3-turbo about 1.6 GB); repair may need more. Heavy/long transcription uses CPU/GPU, memory and time, and the API limits audio uploads to 512 MiB.
- **No dictation?** Run `voice-hub doctor`, or check **Settings → Models**: download or **Verify / Repair** the Whisper model and ensure Whisper is on. Then check **System Settings → Privacy & Security → Microphone**. F16 may be missing or taken on some keyboards; change the shortcut in Settings.
- **Text did not appear?** Check the queue, **Insert**, **Copy Last** or **Recent**. Review Accessibility/Automation approvals if you want automatic insertion. The app deliberately avoids pasting into a destination it detects as changed.
- **No voice or command-line connection?** Confirm Kokoro is downloaded and on in Models. For the command, keep the app running (exit code 3 means it is not; run `voice-hub app launch`) and check that `~/.local/bin` is on `PATH`. Over HTTP from another device (or with **Require a key from this Mac too** on), `401` means the key is missing, wrong, expired or revoked, and `403` means the key lacks the needed scope; if that device’s network is closed, the connection can be refused or return `403 network_closed`. See the [API reference](docs/API.md#401-and-403). See [CLI.md](docs/CLI.md) and [permissions](docs/PERMISSIONS.md).

## Linux

There is no Linux desktop app yet. On Linux, voice-hub is an experimental headless speech server that you build from source. Your Mac can send dictation and read-aloud to it. On the Linux machine itself, the `voice-hub` command can transcribe audio files and save text as speech audio, but there is no dictation, hotkeys or read-aloud there. Setup is in [voice-hub on Linux](linux/README.md).

## Build from source

The downloadable app includes its speech runtimes, but no speech models; download the models you need in Settings. For a dictation-only development build, install Apple’s command-line developer tools (Swift and the macOS SDK), Python 3 and CMake. Make compatible `ffmpeg` and `ffprobe` available first; the Whisper builder does not install them. The builder replaces its output directory, so do not point it at a runtime you want to keep. From the repository root:

```bash
./scripts/bootstrap-models.sh --stt --plan
./scripts/bootstrap-models.sh --stt
./scripts/build-whisper-macos.sh
./scripts/doctor-macos-source.sh
VOICEHUB_SIGN_IDENTITY=- ./VoiceHub/build.sh
```

The pinned Whisper runtime and downloaded models default to `~/Library/Application Support/VoiceHub/` (models under `Models/`). The example signs ad hoc; do not use it to replace an installed release. Launch `VoiceHub/dist/Voice Hub.app` for testing. For a build that includes the speech runtimes, see [Native inputs](docs/NATIVE-INPUTS.md). These commands do not install it in Applications. The environment overrides `VOICEHUB_WHISPER_CLI`, `VOICEHUB_WHISPER_RUNTIME_ROOT`, `VOICEHUB_FFMPEG`, `VOICEHUB_FFPROBE`, `VOICEHUB_MODELS_ROOT`, `VOICEHUB_APP_SUPPORT_DIR` and `VOICEHUB_DIAGNOSTIC_LOG` support custom/isolated setups; API launch overrides are in [API.md](docs/API.md). For maintainer build/storage and release rules see [BUILD-STORAGE.md](docs/BUILD-STORAGE.md), [QA](docs/QA.md) and [release checklist](docs/PUBLIC-RELEASE.md).

## License and credits

voice-hub's own code is [MIT](LICENSE). Menu-bar icon drawing derives from **Open-Wispr** (MIT); speech uses **whisper.cpp/Whisper** and **Kokoro** models and runtime. The bundled audited FFmpeg uses LGPL components, including **LAME** for MP3 encoding. These and other dependencies retain their own licenses: [third-party notices](THIRD-PARTY-NOTICES.md) and [corresponding source](docs/CORRESPONDING-SOURCE.md). See [SECURITY.md](SECURITY.md) for security reports and [CONTRIBUTING.md](CONTRIBUTING.md) to contribute.
