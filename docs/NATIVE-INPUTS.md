# Native inputs: portable setup, separate from models

Run from this source checkout on Apple Silicon macOS with Xcode/SDK, Python 3,
CMake, make, git and curl already available. This recipe does not install tools.
Compiler inputs and build outputs belong in project-managed ignored `build/`,
not Application Support, an installed app or a model store.

For the complete embedded app/DMG build, also install **uv** and put it on `PATH`.
The tracked app builder uses uv to fetch relocatable CPython **3.13.13**, then
installs `requirements/embed-macos-arm64.lock` with pip's `--require-hashes`.
That package/download step needs network access and is separate from native
compilation. The complete embedded release currently requires Apple Silicon;
the bounded release configuration reserves **8 GiB** above its disk-space floor.
No existing virtual environment, installed app, model store or signing credential
is required for a disposable compilation check: explicitly use
`VOICEHUB_SIGN_IDENTITY=-` and leave `VOICEHUB_SIGN_KEYCHAIN` unset. Never install
or publish that ad-hoc verification build.

`python3 scripts/native_inputs.py` **only prints** the exact shell recipe;
`--json` prints its plan. Review it, then execute the printed commands only when
native downloads/builds are authorized. Do not blindly `eval` the output.
`--check` is read-only: it checks required paths and hashes all upstream archives
against the **current tracked** `fetch-corresponding-source.sh` entries. Missing
inputs return 1; planning never creates them or downloads anything.

The plan always sets all four bounded-release input roots explicitly:

| Environment | Project-managed input root |
|---|---|
| `VOICEHUB_FFMPEG_ROOT` | `build/native-inputs/ffmpeg-lgpl-mp3` |
| `VOICEHUB_WHISPER_RUNTIME_ROOT` | `build/native-inputs/whisper-runtime` |
| `VOICEHUB_SNDFILE_RUNTIME_ROOT` | `build/native-inputs/libsndfile-lean-macos14-arm64` |
| `VOICEHUB_CORRESPONDING_SOURCE` | `build/native-inputs/corresponding-source` |

These are absolute paths derived from the current checkout, not machine-specific
paths or `.build-inputs`. Keep the printed exports in the shell used for the
bounded build. Scratch is separate under `build/native-work/{ffmpeg,whisper,libsndfile}`;
`VOICEHUB_WHISPER_BUILD_ROOT` and `VOICEHUB_SNDFILE_BUILD_ROOT` are set explicitly,
and FFmpeg receives its work root as its positional argument. Deployment target
is explicitly `14.0`. Existing verified native inputs should be reused after the
checks below; do not rebuild unchanged dependencies for every review.

## Pinned builders

The printed commands call the existing tracked builders, in order:

1. `bash scripts/build-lgpl-ffmpeg.sh <project>/build/native-work/ffmpeg`:
   FFmpeg 8.1, libopus 1.5.2, LAME 3.100, with pinned SHA-256 values;
   shared LGPL FFmpeg/libmp3lame, not Homebrew's GPL video build.
2. `bash scripts/build-whisper-macos.sh`: whisper.cpp commit
   `a8d002cfd879315632a579e73f0148d06959de36` (no model download).
3. `bash scripts/build-libsndfile-macos.sh`: libsndfile 1.2.2, pinned SHA-256,
   MPEG/external codecs disabled. Its existing recipe locally ad-hoc signs only
   the generated dylib; this is not app signing or a permission-grant change.
4. `bash scripts/fetch-corresponding-source.sh <VOICEHUB_CORRESPONDING_SOURCE>`:
   current upstream archives and the exact tracked native build material.

Builders replace their own work/output directories. Inspect those paths first;
never point them at source, installed binaries, live data or sole recovery copies.
The builders check available disk space before bulk work. Use
`python3 scripts/bounded_build.py run` to assemble the embedded app and DMG.

The corresponding-source set includes **both** `piper_tts-1.8.0.tar.gz` and
`espeak-ng-724808c5a83f9ef95fdd0db886ba7ba537ff224a.tar.gz`, in addition to the
Kokoro loader's separate eSpeak 1.52.0, phonemizer, FFmpeg, Opus, LAME and
libsndfile archives. An older directory without the two Piper archives is not
complete. The tracked fetch recipe is authoritative, not an old directory name
or its old `SHA256SUMS`. No historical input directory is automatically adopted.

## Native build-path privacy

FFmpeg and Whisper producers map compiler file/debug prefixes to `native-build`
(including C/C++ and Objective-C). FFmpeg uses the neutral `share/ffmpeg` preset
data path; no presets are bundled. Its generated `FFMPEG_CONFIGURATION` display
macro replaces the work root with `<build>` before compilation. The actual
configure options, LGPL flags and `config.mak` install/link settings are unchanged.
`ffmpeg -buildconf` therefore describes the build without a private work path.
`scripts/native_build_paths.py` is included in the public/source build kit.

Exact local paths/flags stay in **non-shipped** `BUILD-PROVENANCE.json` and
`ffmpeg-config-provenance.json` under the disposable work root, alongside the
native build logs/CMake cache. Runtime `BUILD-CONFIG` receipts use portable
metadata. No privacy gate or compiled binary string is patched. A pinned, clean
Whisper source checkout is reused; a changed/mismatched checkout fails closed.

The bounded regression suite compiles tiny real C/C++/Objective-C fixtures and
FFmpeg-style generated configuration strings under test paths
with spaces: `python3 -m unittest discover -s scripts/tests -p test_native_build_paths.py -v`.
These tests do not claim full upstream builds support whitespace in every
Autotools/make path; use the printed native-work roots for real upstream builds.

## Check before reuse / packaging

```sh
python3 scripts/native_inputs.py --check
# With the printed environment exports set, repeat for each of the three runtime roots:
python3 VoiceHub/build/verify_runtime_manifest.py verify "$VOICEHUB_FFMPEG_ROOT"
python3 VoiceHub/build/verify_macos_deployment_target.py --maximum 14.0 "$VOICEHUB_FFMPEG_ROOT"
# Repeat both commands for VOICEHUB_WHISPER_RUNTIME_ROOT and VOICEHUB_SNDFILE_RUNTIME_ROOT.
(cd "$VOICEHUB_CORRESPONDING_SOURCE" && shasum -a 256 -c SHA256SUMS)
(cd "$VOICEHUB_CORRESPONDING_SOURCE/build-material" && shasum -a 256 -c ../BUILD-MATERIAL-SHA256SUMS)
```

If only Voice Hub's `whisper_wrapper.sh` has changed, reuse the verified
Whisper runtime: refresh its staged launcher and regenerate the manifest rather
than recompiling the decoder. Run this from the root of the checkout supplying
the new wrapper, with `VOICEHUB_WHISPER_RUNTIME_ROOT` pointing at the
project-managed staging directory above (not an installed runtime):

```sh
python3 VoiceHub/build/verify_runtime_manifest.py verify "$VOICEHUB_WHISPER_RUNTIME_ROOT"
install -m 0755 VoiceHub/build/whisper_wrapper.sh "$VOICEHUB_WHISPER_RUNTIME_ROOT/bin/whisper-cli"
python3 VoiceHub/build/verify_runtime_manifest.py write "$VOICEHUB_WHISPER_RUNTIME_ROOT"
python3 VoiceHub/build/verify_runtime_manifest.py verify "$VOICEHUB_WHISPER_RUNTIME_ROOT"
cmp VoiceHub/build/whisper_wrapper.sh "$VOICEHUB_WHISPER_RUNTIME_ROOT/bin/whisper-cli"
```

The path/archive check is not runtime provenance, toolchain readiness, LGPL audit,
full source-material equivalence, or a clean-room build proof. Keep the existing
builder gates and [corresponding-source policy](CORRESPONDING-SOURCE.md).

## Three separate concerns

- **Compiler/native inputs:** the four roots above, compiler caches and the pinned
  Python package inputs used by app assembly. The recipe does not install Python
  dependencies or assemble an application.
- **Release signing/privacy inputs:** selected signing identity,
  optional explicit signing keychain, public-source allowlist/external privacy
  policy and the release gates in [BUILD-STORAGE.md](BUILD-STORAGE.md) and
  [PUBLIC-RELEASE.md](PUBLIC-RELEASE.md). They are not compiler runtimes or models;
  this recipe sets none of them and performs no keychain, signing-identity,
  permission, installation or publication changes.
- **Downloadable user models:** app-managed runtime data, excluded from build
  fingerprints and bundles. Whisper large-v3 and Kokoro remain the defaults;
  Piper and large-v3-turbo remain supported optional choices. A user's decision
  to retain only the defaults locally does not remove those capabilities.
  Native setup never invokes model bootstrap, changes selection or writes models.
