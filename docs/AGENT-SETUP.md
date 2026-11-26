# Setting up Voice Hub with a coding agent

This guide is for coding agents (Hermes, Claude, Codex and similar) that install and set up Voice Hub for a user, end to end. Contributors changing the code should read [CONTRIBUTING.md](../CONTRIBUTING.md).

Voice Hub is a macOS menu-bar app for local speech-to-text (Whisper) and text-to-speech (Kokoro). Speech processing runs on the user’s Mac by default. Optional speech servers can receive audio or text when selected. After the first launch you can do almost everything with the `voice-hub` command; only macOS approvals need the user's own clicks.

## Safety rules for you, the agent

- **Ask the user first** before you: install or replace an app, download a speech model (for example 3.1 GB for Whisper large-v3 or 354 MB for Kokoro), turn on the HTTP API, turn on Local network or Tailscale access, create an API key, or add anything to their shell `PATH`.
- **Never click or bypass a macOS approval yourself.** Ask the user to do it, naming the exact click. Never disable Gatekeeper, remove quarantine flags, or work around an administrator's policy. If macOS blocks the verified app or reports malware, stop and tell the user.
- **Never print, log, paste or commit an API key secret.** Use `keys create --to-file FILE` to write the secret directly into a private file, and `--api-key-file FILE` to use it without printing or passing the value as a command-line argument.
- Give each remote device its own key with only the scope it needs. Never expose the API to the public internet.
- Use `--json` and check exit codes. Pass `--yes` (which can authorize actions such as deleting data or granting access) only after the user agreed to that specific action.

## 1. Download and verify

Check the requirements:

- macOS 14 or later on **Apple silicon** (there is no Intel build): `sw_vers -productVersion` and `uname -m` (expect `arm64`).
- At least **3.7 GB free** for the Whisper large-v3 model, or about 2 GB for the lighter large-v3-turbo: `df -h ~`.

Get the app:

1. Download the versioned DMG and its `.sha256` file from the project's GitHub Releases page (https://github.com/driptothebone/voice-hub/releases/latest).
2. In the download folder, run `shasum -a 256 -c Voice-Hub-<version>-<build>-arm64.dmg.sha256` with the exact file name. Continue only if it prints `OK`. Also run `spctl -a -t open --context context:primary-signature -vv <dmg>` (replace `<dmg>` with the signed, notarized DMG's path). Continue only if it reports `accepted` and `source=Notarized Developer ID`.
3. Ask the user before installing. Open the DMG and copy **Voice Hub.app** to Applications. Eject the DMG and start the copy in Applications, not the one inside the disk image. Ask the user to click **Open** if macOS asks for first-open confirmation. If macOS blocks the verified app, stop.

The command-line tool ships inside the app. You can run it from there straight away:

```bash
VH="/Applications/Voice Hub.app/Contents/MacOS/voice-hub"
"$VH" --version
```

Once Voice Hub has started, it links the tool as `~/.local/bin/voice-hub` by itself (`"$VH" cli status` says whether it is there). Ask before adding `~/.local/bin` to the user's `PATH`. If the user removed the link, leave it removed unless they ask: `"$VH" cli install` puts it back. The rest of this guide writes `voice-hub`; use `"$VH"` if the link is not there.

Commands that hand out a secret or grant control (`keys create`, `pair`, turning on `network api`, `lan` or `tailscale`, turning off `require-key`) refuse without `--yes` and exit 6 with "check with the user first". Ask the user each time, and pass `--yes` only after they agree. Use `--to-file FILE` so a key or pairing code never shows up in this conversation, and `--api-key-file FILE` to read one. Using an API key with the command (`--api-key`, `--api-key-file`, or `VOICEHUB_API_KEY` sent to an HTTP API) needs `--yes` too: it exits 6 before the key is read or anything is sent.

Full details: [INSTALL.md](INSTALL.md). Building from source instead: [Build from source](../README.md#build-from-source).

## 2. Download models

No speech model ships in the app. For default read-aloud, download Kokoro (`voice-hub models download kokoro`, 354 MB). Dictation and transcription need a Whisper model:

| Model | Size | Notes |
|---|---|---|
| `large-v3` | 3.1 GB (leave 3.7 GB free) | The default and most accurate. |
| `large-v3-turbo` | about 1.6 GB | Optional: faster and slightly less accurate. Used only if chosen explicitly. |

```bash
voice-hub models list --json
```

Ask the user which model they want and confirm the download size, then:

```bash
voice-hub models download large-v3 --json
```

Progress arrives as JSON Lines (`{"event":"progress","model":"large-v3","bytes":…,"total":…}`); the last line is the result, `{"ok":true,"model":"large-v3","outcome":"downloaded"}`. The download is checked against its exact size and SHA-256 before Voice Hub uses it. If it fails or is interrupted, run `voice-hub models repair large-v3` (an interrupted download starts again from the beginning). Exit code `8` means another download is already running.

If the user chose turbo, download it and select it explicitly; Voice Hub never switches to it on its own:

```bash
voice-hub models download large-v3-turbo --json
voice-hub settings set stt.model large-v3-turbo
```

Check that dictation is ready: `voice-hub status --json` should show `"whisper": {"enabled": true, "ready": true, ...}`.

## 3. Ask the user for each macOS approval

First-open confirmation happens in step 1; ask for the other approvals when the user tries a feature that needs them. macOS accepts these only from a person. Ask for each one when it is needed, say why, and name the exact click:

| Approval | When | What the user clicks |
|---|---|---|
| **Open** (Gatekeeper) | First launch after downloading | Click **Open** on the standard confirmation after verification. If macOS blocks the app or reports malware, stop. |
| **Microphone** | First dictation | **Allow** on "Voice Hub would like to access the microphone". If refused earlier: **System Settings → Privacy & Security → Microphone →** turn on **Voice Hub**. |
| **Accessibility** (optional) | When inserting a transcript or reading a selection | **System Settings → Privacy & Security → Accessibility →** turn on **Voice Hub**. It helps with direct insertion and destination checks, and is required for Speak Selection. |
| **Automation → System Events** (optional) | First Speak Selection or paste | **OK** on "Voice Hub wants access to control System Events". Later: **System Settings → Privacy & Security → Automation → Voice Hub → System Events**. |
| **Local Network** and the firewall prompt | When using optional network features | Allow Local Network for discovering or connecting to speech servers. Allow incoming connections only if other devices should reach Voice Hub on this Mac. |

Voice Hub needs no Screen Recording, Input Monitoring or Full Disk Access; never ask for those. It uses the macOS Keychain only to store the optional speech servers' keys, when the user adds one in Settings → Models; never ask for, print or pass that key.

Check the state at any time with:

```bash
voice-hub doctor --json
```

Each entry in `issues` has a `severity`, a plain `message` and the exact `action`:

- `action`: a person must change something in System Settings. `doctor` reports this only for a Microphone that is denied or restricted, and then exits `7`.
- `warning`: something does not work yet, such as no dictation model, a network switch that is on but closed, Automation denied, or a failed same-Mac HTTP check. The `action` is usually a `voice-hub` command; ask the user before running one that downloads, opens access or deletes something.
- `info`: worth knowing, nothing is broken: for example macOS has not asked about the Microphone yet, or Accessibility is not granted (use Copy Last if automatic insertion fails).

`doctor` exits `0` whenever no issue has severity `action`, even if warnings remain, so always read `issues`. Exit code `7` from any other command also means a person must do something first; `3` means Voice Hub is not running (start it with `voice-hub app launch`). macOS does not let apps read the Local Network setting, so `doctor` reports it as `unknown`; if a remote device cannot connect, ask the user to check **System Settings → Privacy & Security → Local Network → Voice Hub**. More detail: [PERMISSIONS.md](PERMISSIONS.md).

To trigger the Microphone prompt on purpose, first download and select a Whisper model (step 2); before that, `voice-hub dictation start` exits `9` and no prompt appears. Then run `voice-hub dictation start` while the user is at the Mac: it exits `7` and macOS shows the prompt. After the user clicks **Allow**, run `voice-hub dictation start` again and then `voice-hub dictation cancel --yes` (with their agreement) to discard the test.

## 4. Settings

Learn every setting, its current value and its allowed values:

```bash
voice-hub settings list --json
```

Ask the user about the choices that matter to them, then set them. Setting a value twice is harmless.

```bash
voice-hub voices                                   # pick a voice name
voice-hub settings set tts.voice Emma
voice-hub settings set tts.speed 1.1               # 0.5 to 2.0
voice-hub settings set stt.language fr             # auto, en, fr or es
voice-hub settings set shortcuts.dictation.1 F16   # or cmd+shift+d, or none
voice-hub settings set dictation.auto_copy on      # also copy each transcript to the clipboard
voice-hub settings set interface.theme standard    # or retro
voice-hub audio devices                            # then audio.microphone / audio.speaker
```

The full table is in [CLI.md](CLI.md#settings-keys). An invalid value exits `2` and the message lists the allowed values.

## 5. Network and keys

Do this only if the user wants other programs or devices to use Voice Hub. Each step is a separate choice; ask before each.

1. **HTTP API on this Mac:** `voice-hub --yes network api on`. It listens on `127.0.0.1:8788`, this Mac only. Programs on this Mac need no key by default.
2. **Optional: require a key from this Mac too:** `voice-hub network require-key on`. Tell the user honestly what it does: it stops other user accounts and casual scripts, but it is not a hard wall against software running as them, which can still use the `voice-hub` command.
3. **Other devices:** create one key per device with only the scope it needs, then turn on the network they use. Tailscale is the safer choice; on a shared or untrusted Wi-Fi, use Tailscale only.

   ```bash
   voice-hub --yes keys create transcription-client --scope stt --expires 365d --to-file transcription-client.key
   voice-hub --yes network tailscale on      # or: voice-hub --yes network lan on
   voice-hub network status --json
   ```

   Transfer the private key file to the intended device over a protected connection. Do not open it or include its contents in your reply. Scopes: `stt` (speech to text), `tts` (text to speech, including the voice list). No key can ever change settings, read history, manage models or read the access log.

   A switch turned on with neither a usable key nor a waiting pairing code stays closed and `network status` shows `"reason": "no_keys"`; create a key first.
4. **Review:** `voice-hub keys list` shows each key's last use and network, and `voice-hub network access-log` shows recent callers with the key name and result. Revoke a key that is no longer needed (with the user's agreement): `voice-hub keys revoke <name> --yes`.

If the user upgraded from a version with an access token, you will see a key named `legacy-shared-token` and **Require a key from this Mac too** turned on, so existing callers keep working. Suggest giving each caller its own key, then revoking `legacy-shared-token`.

## 6. Connect an agent or a device

### Same Mac: command-provider pattern, no key

A local agent such as Hermes can use Voice Hub as its speech provider with two small commands, one for speech to text and one for text to speech. Each reads a file, calls Voice Hub on `127.0.0.1`, and writes a file. No key is needed (unless **Require a key from this Mac too** is on).

- **Speech to text:** POST the audio file's bytes to `http://127.0.0.1:8788/stt` with `Content-Type` set to the audio type (`audio/ogg`, `audio/wav`, …) and `Accept: application/json`. Write the `text` field of the JSON answer to the output file.
- **Text to speech:** POST `{"text": "…", "voice": "River"}` to `http://127.0.0.1:8788/tts` with `Content-Type: application/json` and `Accept: audio/wav`. Write the returned bytes (a WAV file) to the output file.

```bash
curl -sS -X POST http://127.0.0.1:8788/stt \
  -H "Content-Type: audio/ogg" -H "Accept: application/json" --data-binary @in.ogg
curl -sS -X POST http://127.0.0.1:8788/tts \
  -H "Content-Type: application/json" -H "Accept: audio/wav" \
  -d '{"text":"Hello","voice":"River"}' -o out.wav
```

Make the base URL configurable (default `http://127.0.0.1:8788`) and use a long timeout: long recordings take minutes. If the agent should not depend on the HTTP API being on, it can call `voice-hub transcribe <file> --json` and `voice-hub speak "<text>" --voice River --out <file>.wav` instead, which use the local control channel. `voice-hub transcribe` runs as a job in Voice Hub and polls for its result; skip the progress lines (they have an `event` field) and read the last line. If it is interrupted it prints the job id; `voice-hub help transcribe` explains how to fetch the result.

### Another machine: a key with the right scope

Example: a Raspberry Pi that sends recordings to Voice Hub for transcription over Tailscale.

1. On the Mac, with the user's agreement: `voice-hub --yes keys create transcription-client --scope stt --to-file transcription-client.key`, `voice-hub --yes network api on`, `voice-hub --yes network tailscale on`. Note the Mac's Tailscale address from `voice-hub network status`.
2. Transfer the key securely to `~/.config/voice-hub/transcription-client.key` on the Pi (mode 600). This example creates a private temporary header file and removes it when curl exits. Do not print the file. Replace the example address with the Mac’s numeric Tailscale address:

   ```bash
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

   Use the Mac's numeric Tailscale address; host names are refused.

A remote agent such as Hermes uses the same adapter pattern with the Mac's numeric address as the base URL. Give the adapter a private key file (use `--scope stt,tts` if it needs both routes); have it set the bearer header without logging it or passing the key in command-line arguments. Leave the key unset for default same-Mac use. If the `voice-hub` command is installed on the client, it can read the file directly: `voice-hub --yes --api-key-file ~/.config/voice-hub/transcription-client.key --host 100.64.0.5 transcribe question.wav --json` (replace the example address).

Remote answers: `401` means the key is missing, wrong, revoked or expired (the `reason` field says which); `403` with `"reason": "missing_scope"` means the key lacks the scope; `403` without a reason means the request came through a browser or used a host name instead of the numeric address, or that remote access closed before the request headers were admitted. If the switch for that network is off while the other one is on, the answer is `403` with `"error": "network_closed"`, the `network` (`lan` or `tailscale`) and a `hint` with the command to run on the server (for example `voice-hub --yes network lan on`). With both switches off, or neither a usable key nor a waiting pairing code on the Mac, new remote connections get no HTTP answer: the connection is refused or closed (curl: "Connection refused" or "Empty reply from server"). On the Mac, `voice-hub network access-log` shows such attempts as `refused_network` or `no_remote_key`.

Test a key from the device that will use it. On the Mac itself, with **Require a key from this Mac too** off, Voice Hub does not check keys at all: any key, even a wrong one, gets the same answer as no key, and the access log only notes the key's name. Full contract: [API.md](API.md).

## 7. Verify and report

```bash
voice-hub doctor --json           # exit 7 = a person must act; on 0, still read issues
voice-hub status --json
# If both Kokoro and Whisper are ready, in your scratch directory:
voice-hub speak "Voice Hub is ready" --out voice-hub-check.wav
voice-hub transcribe voice-hub-check.wav --json
```

If the API is on, `voice-hub doctor` also makes the same keyless requests a local agent makes; `voice-hub doctor --deep` additionally round-trips a short phrase through text to speech and back. Delete your test files afterwards.

Then tell the user, in plain words:

- what you installed and where, and the version from `voice-hub app info`;
- which model is installed and selected;
- which approvals are granted and which are still missing (from `doctor`), with the click for each;
- which settings you changed;
- whether the HTTP API, Local network and Tailscale are on, and whether a key is required from this Mac;
- which keys you created (names and scopes only, never secrets) and where each secret was stored;
- anything you skipped, and why.
