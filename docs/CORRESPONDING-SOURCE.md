# Corresponding source policy

Each Voice Hub macOS release redistributes a self-contained speech runtime. Its DMG carries the applicable license texts and a checksum-verified `corresponding-source` directory. Voice Hub's own source is MIT licensed in the repository.

The embedded `soundfile` package supplies its Python interface, but Voice Hub replaces
its prebuilt native library with a source-built lean libsndfile 1.2.2 runtime. That
runtime is arm64/macOS 14.0, enables neither MPEG (LAME/mpg123) nor external codec
libraries, and records its exact CMake configuration in the app's `ThirdParty` receipt.

## Bundled copyleft components

A distributor must provide the exact applicable license text and complete corresponding source for the distributed version, including build scripts and patches. This release contains:

| Component | Bundled version | License | Upstream source |
|---|---|---|---|
| eSpeak NG | 1.52.0 | GPL-3.0-or-later | <https://github.com/espeak-ng/espeak-ng/releases/tag/1.52.0> |
| phonemizer-fork | 3.3.2 | GPL-3.0-or-later | <https://pypi.org/project/phonemizer-fork/3.3.2/#files> |
| piper-tts | 1.8.0 | GPL-3.0-or-later | <https://pypi.org/project/piper-tts/1.8.0/#files> |
| eSpeak NG (linked by piper-tts) | commit `724808c5a83f9ef95fdd0db886ba7ba537ff224a` | GPL-3.0-or-later | <https://github.com/espeak-ng/espeak-ng/tree/724808c5a83f9ef95fdd0db886ba7ba537ff224a> |
| FFmpeg | 8.1 | LGPL-2.1-or-later | <https://ffmpeg.org/releases/ffmpeg-8.1.tar.xz> |
| LAME (libmp3lame) | 3.100 | LGPL-2.0-or-later | <https://downloads.sourceforge.net/project/lame/lame/3.100/lame-3.100.tar.gz> |
| libsndfile | 1.2.2, lean source build | LGPL-2.1-or-later | <https://github.com/libsndfile/libsndfile/releases/download/1.2.2/libsndfile-1.2.2.tar.xz> |

`scripts/fetch-corresponding-source.sh` is the fail-closed preparation tool for those exact archives. Its output is packaged only after its checksums and the runtime being packaged have been byte-verified together.

The release provides corresponding source inside the DMG and may also attach the same archive beside the binary at no charge. No personal address is embedded in the repository or application.

## LGPL replacement

The bundle keeps FFmpeg/FFprobe, their dylibs, and libsndfile as separate files. `scripts/build-lgpl-ffmpeg.sh` records the LGPL-only configuration. `scripts/build-libsndfile-macos.sh` disables MPEG and external codecs, then records static-string and dynamic-link audits. Replacing an LGPL library invalidates the bundle signature and requires re-signing by the recipient. The final bytes, dynamic-library paths, architecture set, deployment targets, and source archives are audited together.

Do not publish until these obligations are verified against the exact package.

## Source kit layout and verification

The disk image preserves this document at `docs/CORRESPONDING-SOURCE.md` and
duplicates it as `SOURCE-OFFER.txt`. License texts are available at both the
root and the `licenses/` paths referenced by the notices.

The `corresponding-source/build-material` directory is a standalone native
runtime kit with builders in `scripts/` and their helpers in `VoiceHub/build/`,
including the Whisper wrapper. Its README explains the required tools, separate
work/output directories, and archive reuse. It does not contain the first-party
application assembly source. Keep the matching application source revision and
build receipt with the release records.

From `corresponding-source`, verify archives with `shasum -a 256 -c SHA256SUMS`.
From `corresponding-source/build-material`, verify the build kit with
`shasum -a 256 -c ../BUILD-MATERIAL-SHA256SUMS`. Packaging checks both manifests
before and after staging and refuses a missing helper or mismatched checksum.

These checks establish file integrity and kit layout. They do not by themselves
establish full source-to-binary reproducibility or complete attribution coverage.

## Kokoro and source delivery

The first-party MIT license does not cover the bundled GPL eSpeak NG and
phonemizer-fork components used by Kokoro, nor the GPL piper-tts runtime and its
statically linked eSpeak NG. Preserve their corresponding source,
required build/integration material, and license notices. The source kit includes
the upstream eSpeak native/data build recipes and a byte-matching provenance
record under `build-material/third-party/espeakng-loader/`.

For downloadable releases, provide equivalent, no-additional-charge
source access alongside the binary under GPLv3 section 6(d), with clear directions
on the download page. This policy is not a section 6(b) written offer. A separate
physical-product written-offer route would need its own complete terms and
fulfillment contact; do not substitute a vague source-on-request statement.
