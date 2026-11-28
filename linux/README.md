# Voice Hub on Linux

> **Status: experimental.** Build it from this source tree; there is no
> packaged Linux release yet, and the macOS download does not include it.
> Everything below was run on one x86_64 Debian 13 machine
> without systemd. On ARM64 (an NVIDIA GB10 machine, Ubuntu 24.04, Swift
> 6.4.2) the tests, `scripts/contract-test.py` and `install.sh` were run, with
> both the CPU and the CUDA build of Whisper, and the systemd user service was
> installed, started and restarted there. Not tried yet: a reboot with the
> service enabled, and the Tailscale switch with a real second device.

On Linux, Voice Hub is a headless speech server, `voice-hub-server`, plus the
`voice-hub` command. The server is built from the macOS app's own Swift
sources (`VoiceHub/`): the same HTTP API (`/health`, `/server/info`, `/voices`, `/stt`, `/tts`,
`/jobs`, the OpenAI-compatible routes, see [../docs/API.md](../docs/API.md)),
the same named API keys and the same model manifest. There is no window,
dictation, hotkey or read-aloud on Linux.

Engines: Whisper (whisper.cpp) for speech to text; Kokoro for text to speech;
Piper (`en_US-ljspeech-high` only) as an optional second voice engine that is
never chosen automatically.

## What you need

- Swift 6 for Linux, for your machine's architecture (x86_64 or aarch64):
  <https://www.swift.org/install/linux/>. Tested with Swift 6.4.2 on x86_64.
- Ubuntu/Debian packages:

  ```bash
  sudo apt install python3 python3-venv ffmpeg git cmake build-essential libcurl4-openssl-dev
  ```

  Python must be 3.12 or 3.13 (Kokoro does not support 3.14 yet). Ubuntu
  24.04 ships 3.12.
- Optional, for Whisper on an NVIDIA GPU: the CUDA toolkit (`nvcc`), see
  [Whisper on an NVIDIA GPU](#whisper-on-an-nvidia-gpu).

## Install

From the repository root:

```bash
./linux/install.sh
```

It takes a few minutes and installs, for the current user only:

| What | Where |
|---|---|
| `voice-hub-server`, `voice-hub` (release builds, Swift runtime linked in) | `~/.local/bin/` |
| Helper scripts, voice list, model installer and manifest | `~/.local/share/voice-hub/` |
| `whisper-cli`, built from whisper.cpp at the pinned commit in `build-whisper.sh` | `~/.local/share/voicehub/whisper-runtime/bin/` |
| Python environment for Kokoro and Piper, from the hash-pinned `requirements/linux.lock` | `~/.local/share/voicehub/Models/kokoro/runtime/venv/` |
| systemd user service | `~/.config/systemd/user/voice-hub-server.service` |

If the machine has a systemd user session, the installer enables and starts
the service. Options: `--prefix DIR` (instead of `~/.local`), `--jobs N`,
`--cuda`, `--no-cuda`, `--no-whisper-build`, `--no-tts-runtime`,
`--no-service`, `--no-start`.

### Whisper on an NVIDIA GPU

By default `whisper-cli` is built for the CPU. With an NVIDIA GPU and the CUDA
toolkit installed, build it for the GPU instead:

```bash
./linux/install.sh --cuda
```

The installer looks for `nvcc` on `PATH`, in `$CUDA_HOME` and in
`/usr/local/cuda`, and stops if it finds none; it never switches to the CPU
build by itself. Later runs without `--cuda` or `--no-cuda` keep the kind of
build that is installed, and `--no-cuda` goes back to the CPU build. Only
Whisper uses the GPU; Kokoro and Piper run on the CPU.

Measured on the ARM64 GB10 machine with `large-v3` and a 20-second recording:
35 seconds on the CPU build, 3 seconds on the CUDA build.

No speech model is downloaded by the installer. Download the ones you want;
each file's size and SHA-256 are checked against `scripts/model-manifest.json`
before it is used:

```bash
voice-hub models download kokoro       # 354 MB, text to speech
voice-hub models download large-v3     # 3.1 GB, the default Whisper model
voice-hub models list
voice-hub doctor
```

Smaller Whisper models are `base`, `small`, `medium` and `large-v3-turbo`.
Downloading one does not select it: `voice-hub settings set stt.model base`.
Piper: `voice-hub models download piper`, then `voice-hub models enable piper`.

## Run

With systemd:

```bash
systemctl --user status voice-hub-server
journalctl --user -u voice-hub-server -f
systemctl --user restart voice-hub-server
```

To keep it running when you are not logged in: `sudo loginctl enable-linger $USER`.

Without systemd, run `~/.local/bin/voice-hub-server` in a terminal.

The server listens on `127.0.0.1:8788` only. Programs on the same computer
need no key:

```bash
curl http://127.0.0.1:8788/health
curl -X POST -H 'Content-Type: application/json' \
  -d '{"text":"Hello","voice":"River"}' http://127.0.0.1:8788/tts -o hello.wav
curl -X POST --data-binary @hello.wav 'http://127.0.0.1:8788/stt?language=en'
voice-hub speak "Hello" --out hello.wav
voice-hub transcribe recording.wav --language en
```

An unknown voice or model is refused (`400`); nothing is swapped in.

## Let another device use it (Tailscale)

Other devices can connect only when you switch a network on **and** a usable
API key exists. Until then the switch stays closed.

1. Create a key on this computer. The secret is shown once; copy it to the
   client:

   ```bash
   voice-hub --yes keys create laptop --scope stt,tts
   ```

   Use `--scope stt` or `--scope tts` to allow only one of them, and
   `--expires 30d` for a key that runs out.

2. Switch on Tailscale (or `voice-hub --yes network lan on` for the local network):

   ```bash
   voice-hub --yes network tailscale on
   voice-hub network status        # shows this computer's addresses
   ```

3. On the client, call the numeric address (MagicDNS names are refused) and
   send the key:

   ```bash
   curl -X POST "http://100.x.y.z:8788/stt?language=en" \
     -H "Authorization: Bearer $VOICEHUB_API_KEY" --data-binary @clip.wav
   export VOICEHUB_API_KEY='vhk_...'
   voice-hub --host 100.x.y.z transcribe clip.wav --language en
   voice-hub --host 100.x.y.z speak "Hello" --out hello.wav
   ```

   A Hermes or other agent on the client needs the same two things: the
   address `http://100.x.y.z:8788` and the key in an `Authorization: Bearer`
   header.

`voice-hub keys list` shows the keys, `voice-hub keys revoke laptop --yes`
cuts a device off, and `voice-hub network tailscale off` closes the network
again. The API has no TLS; Tailscale encrypts the connection, a plain local
network does not.

What was checked here: with the local-network switch on, requests from this
computer's private address got no answer until a key existed; then no key or
a wrong key got `401`, a `tts`-only key got `403` on `/stt`, the right key got
`200` with a WAV, and `voice-hub --host <address> speak` worked. Revoking the
key closed the network again, and loopback stayed keyless throughout.
Tailscale itself was not available on the test machine.

## Settings

These are saved in `~/.local/share/voicehub/` and survive restarts:

- `voice-hub network api|lan|tailscale on|off`, `voice-hub network port <n>`,
  `voice-hub network require-key on|off` (require a key from this computer too)
  → `server-settings.json`
- `voice-hub settings set stt.model <id>`, `stt.language <code>`
  → `Models/whisper/config.json`
- `voice-hub models enable|disable whisper|kokoro|piper` (or `settings set engines.<name>`)
  → `Models/models-enabled.json`

`voice-hub settings list` shows all of them. The Mac-only settings (read-aloud,
dictation, shortcuts, audio devices, appearance) do not exist on Linux.

For a one-off override, put `NAME=value` lines in
`~/.config/voicehub/voice-hub-server.env` (read by the service) or set them
when starting the server: `VOICEHUB_SERVER_PORT`, `VOICEHUB_SERVER_BIND`
(`loopback`, `lan`, `tailscale`, `network`), `VOICEHUB_SERVER_ENABLED`,
`VOICEHUB_WHISPER_CLI`, `VOICEHUB_FFMPEG`, `VOICEHUB_FFPROBE`,
`VOICEHUB_APP_SUPPORT_DIR` (data folder), `VOICEHUB_MODELS_ROOT`. An override
wins over the saved setting while it is set.

## Use it from the Mac app

In the Mac app, open **Settings → Models → Speech servers**, choose **Add…**
and enter this computer's numeric address. Pair with a one-time code
(`voice-hub --yes pair <name>` here) or use a key from step 1, then set
**Run speech on** to the servers. The Mac sends dictation and read-aloud to
them in list order, and its own models stay the automatic backup. The same
steps work from the Mac's command line: see `voice-hub servers` in
[../docs/CLI.md](../docs/CLI.md#servers).

## Uninstall

```bash
systemctl --user disable --now voice-hub-server
rm ~/.config/systemd/user/voice-hub-server.service
rm ~/.local/bin/voice-hub-server ~/.local/bin/voice-hub
rm -r ~/.local/share/voice-hub
```

`~/.local/share/voicehub` holds your keys, models and logs; delete it only if
you want those gone too.

## Developing

```bash
cd VoiceHub
swift build --product voice-hub-server --product voice-hub
swift test
```

`swift test` on Linux runs VoiceCoreTests, VoiceHubCLITests and
VoiceHubControlTests (the Mac-only parts are left out by `Package.swift`).
The tests never use `~/.local/share/voicehub`: unless you set
`VOICEHUB_APP_SUPPORT_DIR` yourself, the VoiceCoreTests runner gets its own
temporary data folder (removed when it exits), and its log goes there too.
A debug server finds its helper scripts in `VoiceHub/`; point it at a
throwaway data folder with `VOICEHUB_APP_SUPPORT_DIR`.
