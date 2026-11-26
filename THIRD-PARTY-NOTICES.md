# Third-party notices

Voice Hub's first-party source is MIT licensed; see `LICENSE`. The downloadable macOS release carries the reviewed runtime components listed below. It carries no model weights: the models listed further down are downloaded by the app on request from their upstream locations, not redistributed by Voice Hub, and their licenses are listed for reference.

Full license texts retained for runtime packagers are `licenses/GPL-3.0.txt`, `licenses/LGPL-2.1.txt` (FFmpeg), and `licenses/LGPL-2.0.txt` (LAME; copied from the verified 3.100 `COPYING`), with upstream LAME attribution in `licenses/LAME-LICENSE.md`. See `docs/CORRESPONDING-SOURCE.md` before distributing a binary.

The reviewed native audio dependency is a lean source-built libsndfile 1.2.2 runtime when that runtime is packaged.

## Source/runtime components

| Component | Reviewed version/revision | License | Source-release status |
|---|---|---|---|
| whisper.cpp / ggml | commit `a8d002cfd879315632a579e73f0148d06959de36` | MIT | Bundled arm64 runtime; source build script and provenance receipt included. |
| FFmpeg | 8.1 | LGPL-2.1-or-later | Bundled audited LGPL-only arm64 runtime. |
| libopus | 1.5.2 | BSD-3-Clause | Statically linked into the audited FFmpeg build. |
| LAME (libmp3lame) | 3.100 | LGPL-2.0-or-later | Replaceable shared MP3 encoder linked to FFmpeg; source archive and upstream license shipped in corresponding source. No GPL ffmpeg flags. |
| libsndfile | 1.2.2, lean source build | LGPL-2.1-or-later | Replaces the soundfile wheel's native library; MPEG (LAME/mpg123) and external codecs are disabled and audited. |
| Kokoro ONNX | 0.5.0 | MIT | Bundled primary TTS runtime (the Kokoro model itself is a download; see below). |
| ONNX Runtime | 1.28.0 | MIT | Bundled arm64 Python runtime dependency. |
| eSpeak NG | 1.52.0 | GPL-3.0-or-later | Bundled phonemizer runtime dependency. |
| phonemizer-fork | 3.3.2 | GPL-3.0-or-later | Bundled Kokoro phonemization dependency. |
| piper-tts | 1.8.0 | GPL-3.0-or-later | Bundled optional Piper TTS runtime (voices are downloads). Its wheel statically links eSpeak NG commit `724808c5a83f9ef95fdd0db886ba7ba537ff224a` (GPL-3.0-or-later) and carries its espeak-ng-data. Its incidental Arabic/Hebrew diacritizer weights are stripped at packaging. |
| CPython and Python packages | exact versions and hashes in `requirements/embed-macos-arm64.lock` | individual upstream licenses | Bundled relocatable runtime. |
| Press Start 2P font | tic-tools theme kit copy (`VoiceHub/Sources/TicToolsTheme/Resources`), SHA-256 `7b939b816f8ce185dd8c2c59e85fb05d3dcd5cde0c0b0de4a1651cb5af9c2c2b` | SIL Open Font License 1.1 | Bundled for the Retro CRT title and headings; copyright and full license in `licenses/PressStart2P-OFL.txt`. |

The Swift application launches speech engines as separate processes and does not link them into the first-party executable. This does not erase the license obligations of any component a distributor bundles.

`scripts/build-lgpl-ffmpeg.sh` is constrained to the LGPL configuration and excludes GPL/nonfree/x264/x265 options. `scripts/build-libsndfile-macos.sh` builds the wheel replacement from the exact libsndfile source archive with MPEG and external codecs disabled, then audits static strings and dynamic links. `scripts/fetch-corresponding-source.sh` records the exact upstream archives and checksums shipped beside the application. All are checked against the exact candidate before distribution.

## Models and voice assets (downloaded, not bundled)

| Asset | Digest authority | License/provenance |
|---|---|---|
| Whisper `ggml-large-v3.bin` | exact size and SHA-256 in `scripts/model-manifest.json` | MIT distribution terms; converted OpenAI Whisper large-v3 weights from the reviewed whisper.cpp model repository revision. |
| Whisper `ggml-base.bin`, `ggml-small.bin`, `ggml-medium.bin`, `ggml-large-v3-turbo.bin` | exact size and SHA-256 in the manifest | MIT; same whisper.cpp model repository revision. Optional. |
| Kokoro `kokoro-v1.0.onnx` | exact size and SHA-256 in the manifest | Apache-2.0; `thewh1teagle/kokoro-onnx` model-files-v1.0, fetched from the checksum-identical Hugging Face mirror `ExNihilus/kokoro-onnx` at a pinned revision. |
| Kokoro `voices-v1.0.bin` | exact size and SHA-256 in the manifest | Apache-2.0; same reviewed release. |
| Piper `en_US-ljspeech-high.onnx` and `.onnx.json` | exact size and SHA-256 in the manifest | MIT model repository (`rhasspy/piper-voices`, pinned revision); trained from scratch on the public-domain LJ Speech dataset. Optional; runs on the bundled `piper-tts` runtime. |

No asset is trusted by filename alone. The app's installer (Settings → Models) and the bootstrap download from the upstream URL in the manifest to a temporary sibling, enforce size and digest, and activate atomically.

Menu-bar icon drawing routines were adapted from Open-Wispr under MIT terms. Additions or version changes require matching notice, license, provenance, and test updates.

## Supplemental license copies and provenance

`licenses/Kokoro-ATTRIBUTION.md` preserves the model-card credits, including the
Koniwa and SIWIS training-data attributions and their Creative Commons links.

The packager includes the complete `licenses/` directory. In addition to GPL/LGPL
texts it contains:

- `whisper.cpp-MIT.txt`: LICENSE at the exact Whisper commit listed above.
- `kokoro-onnx-MIT.txt`: LICENSE from the packaged 0.5.0 distribution.
- `libopus-BSD.txt`: full COPYING from the packaged 1.5.2 source archive.
- `Apache-2.0.txt`: the full Apache license, copied from FlatBuffers v25.12.19,
  for FlatBuffers and the Apache-licensed model assets.
- `Open-Wispr-MIT.txt`: human37's upstream notice at commit
  `7ab4e62e8f182f3ecc2116e1094a1eb4416a248f`; corresponding icon routines match,
  but the exact historical adaptation revision remains unrecorded.
- `espeakng-loader-MIT.txt`: loader upstream notice at commit
  `0ddc87adf77e5850d7eeb542ac8a87d421b64daa`; this is not a claim that this
  commit built the packaged 0.2.4 wheel. The bundled eSpeak native library
  remains GPL-licensed, independently of the loader's MIT license.

ONNX Runtime includes LICENSE and ThirdPartyNotices.txt under its Python package
directory. Other installed Python distributions retain their individual notices.
The packaged eSpeak loader files and native library were byte-matched to their
upstream wheel/native archive. Build recipes and evidence are retained in
`third-party/espeakng-loader/` and copied into the corresponding-source kit.
This does not claim an independent byte-reproducible rebuild or complete binary
compliance. Verify the final package's source/dependency/attribution coverage.
