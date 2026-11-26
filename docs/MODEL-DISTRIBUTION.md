# Model distribution and source setup

Voice Hub ships **no model weights in the app or DMG**. Settings → Models offers **Download, Verify, Repair and Delete** for every managed model below. Each file is downloaded to a temporary sibling, checked against the manifest's exact byte count and SHA-256, and atomically activated only after both match. A failed download leaves any existing good file untouched. Deletion requires confirmation and never changes the saved selection or follows a symlink outside the model store.

| CLI download id | Download bytes | Role / licence |
|---|---:|---|
| `base` | 147,951,465 | Optional multilingual Whisper; MIT |
| `small` | 487,601,967 | Optional multilingual Whisper; MIT |
| `medium` | 1,533,763,059 | Optional multilingual Whisper; MIT |
| `large-v3` | 3,095,033,483 | Default Whisper STT; MIT |
| `large-v3-turbo` | 1,624,555,275 | Optional faster Whisper; MIT |
| `kokoro` | 353,746,785 (model + voices) | Default TTS; Apache-2.0 |
| `piper` | 114,203,981 (model + config) | Optional TTS, `en_US-ljspeech-high`; MIT model repository, public-domain LJ Speech training data |

Whisper model files are pinned to `ggerganov/whisper.cpp` revision `5359861c739e955e79d9a303bcbc70fb988958b1`. Kokoro uses the checksum-identical Hugging Face mirror `ExNihilus/kokoro-onnx` revision `9f31909e46def1b473b178c9fd330e00801fa1f4` of thewh1teagle's model-files-v1.0 release. Piper uses `rhasspy/piper-voices` revision `c10ece1aade47bb51c153c893d14e5bf8e5b7117`. The immutable URLs, per-file bytes, digests, licences and provenance are in `scripts/model-manifest.json`, cross-checked against the Swift catalog by tests.

Downloads do **not** select or enable an engine. Whisper `large-v3` remains the default; a missing selected model stays selected and fails clearly. To opt into base, for example:

```bash
voice-hub models download base
voice-hub models verify base
voice-hub settings set stt.model base
voice-hub transcribe recording.wav --model base
voice-hub models repair base
voice-hub models remove base --yes
```

The API accepts these Whisper ids strictly (`model=base` on `/stt`); no missing or unknown explicit model is replaced with another model. Foreign OpenAI aliases such as `whisper-1` use the configured default, not a smaller available model.

## Source bootstrap

```bash
./scripts/bootstrap-models.sh --stt --plan       # inspect; no writes/downloads
./scripts/bootstrap-models.sh --stt              # default large-v3 only
./scripts/bootstrap-models.sh --tts-assets       # default Kokoro model + voices only
./scripts/bootstrap-models.sh --all              # both DEFAULT asset groups
./scripts/bootstrap-models.sh --asset whisper-base
./scripts/bootstrap-models.sh --asset whisper-small
./scripts/bootstrap-models.sh --asset whisper-medium
./scripts/bootstrap-models.sh --asset whisper-large-v3-turbo
./scripts/bootstrap-models.sh --asset piper-ljspeech-model --asset piper-ljspeech-config
```

`--asset ID` is repeatable and works with `--plan` and `--verify-only`. Group selectors never fetch optional Whisper or Piper assets. Bootstrap installs assets, not executables.

Default model storage is `$HOME/Library/Application Support/VoiceHub/Models`; `VOICEHUB_MODELS_ROOT` selects another writable location. Whisper lives under `whisper/`, Kokoro under `kokoro/`, Piper under `piper/voices/`. `VOICEHUB_APP_SUPPORT_DIR` isolates state for testing. The repository never edits shell profiles, installs Homebrew, grants permissions, or writes model files elsewhere.

## macOS runtimes

STT source launches need compatible `whisper-cli`, FFmpeg and FFprobe. Use an existing compatible Whisper binary or run `./scripts/build-whisper-macos.sh`. Supply FFmpeg and FFprobe separately and run `./scripts/doctor-macos-source.sh` to check the prerequisites. The pinned Whisper runtime defaults to Application Support/VoiceHub/whisper-runtime; `VOICEHUB_WHISPER_RUNTIME_ROOT` selects a different runtime. Direct overrides are `VOICEHUB_WHISPER_CLI`, `VOICEHUB_FFMPEG`, and `VOICEHUB_FFPROBE`.

Runtime-bearing packages embed Python, ONNX, the Kokoro runtime and the Piper runtime (`piper-tts==1.8.0`), **not model weights**. The packager strips the Piper wheel's incidental Arabic/Hebrew diacritizer weights and refuses any other model file. A Piper user only downloads the voice.

Source/dev builds without the embedded runtime can point `VOICEHUB_PIPER_PYTHON` (default: Application Support/VoiceHub/piper-runtime/bin/python3) at a Python with `piper-tts==1.8.0`. Voice Hub only counts a runtime whose `piper` module is really installed, and never runs pip itself:

```sh
uv venv "$HOME/Library/Application Support/VoiceHub/piper-runtime"
uv pip install --python "$HOME/Library/Application Support/VoiceHub/piper-runtime/bin/python3" piper-tts==1.8.0
```

Then download the voice in Settings or with `voice-hub models download piper`, and explicitly enable and select it:

```bash
voice-hub models enable piper
voice-hub settings set tts.engine piper
voice-hub settings set tts.voice en_US-ljspeech-high
voice-hub speak "Hello" --voice piper:en_US-ljspeech-high --out hello.wav
```

`/tts` defaults to Kokoro and accepts `engine=piper`; an omitted Piper voice uses only `en_US-ljspeech-high`. An unknown/incomplete explicit voice fails, never falls back. Health reports a callable Piper only when its files, enabled switch and runtime are present. Missing weights, missing runtime and a disabled engine are distinct errors. Delete or repair operates on model files, not the runtime.

The downloadable Piper voice was trained from scratch on public-domain LJ Speech and is English only. See [third-party notices](../THIRD-PARTY-NOTICES.md). Offline processing works after the chosen assets and runtimes are ready.
