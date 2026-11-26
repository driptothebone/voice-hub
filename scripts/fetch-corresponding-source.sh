#!/usr/bin/env bash
# Populate corresponding-source/ with the upstream source for every copyleft
# component Voice Hub redistributes.
#
# The GPL/LGPL require that whoever can download the binary can also obtain the
# source for those components. Run this before publishing a release and ship the
# resulting directory alongside the app. See docs/CORRESPONDING-SOURCE.md.
#
# All components are shipped UNMODIFIED, so upstream release tarballs are the
# complete corresponding source. If you ever patch one of them, you must ship
# the patched source instead — update this script in the same change.

set -euo pipefail

# Disk-headroom floor; no cleanup daemon or implicit deletion.
python3 "$(dirname "$0")/bounded_build.py" guard --repo "$(dirname "$0")"

OUT="${1:-corresponding-source}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$OUT"

fetch() {
  local name="$1" url="$2" file="$OUT/$3" expected="$4"
  if [ ! -s "$file" ]; then
    echo "fetching $name"
    curl -fL --retry 5 --retry-all-errors --connect-timeout 30 \
      -o "$file.part" "$url"
    mv "$file.part" "$file"
  else
    echo "have    $name"
  fi
  local actual
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$file" | cut -d' ' -f1)"
  else
    actual="$(shasum -a 256 "$file" | cut -d' ' -f1)"
  fi
  [ "$actual" = "$expected" ] || {
    echo "checksum mismatch for $file" >&2
    echo "expected $expected" >&2
    echo "actual   $actual" >&2
    exit 1
  }
}

fetch "eSpeak NG 1.52.0" \
  "https://github.com/espeak-ng/espeak-ng/archive/refs/tags/1.52.0.tar.gz" \
  "espeak-ng-1.52.0.tar.gz" \
  "bb4338102ff3b49a81423da8a1a158b420124b055b60fa76cfb4b18677130a23"

fetch "phonemizer-fork 3.3.2" \
  "https://files.pythonhosted.org/packages/source/p/phonemizer-fork/phonemizer_fork-3.3.2.tar.gz" \
  "phonemizer_fork-3.3.2.tar.gz" \
  "10e16e827d0443b087062e21b55e805c00989cf1343b2e81e734cae5f6c0cf69"

# Piper TTS 1.8.0 (GPL-3.0) is bundled in the embedded Python. Its wheel
# statically links eSpeak NG at the exact commit pinned in its CMakeLists.txt
# (GIT_TAG 724808c), separate from the 1.52.0 copy used by Kokoro's loader.
fetch "piper-tts 1.8.0" \
  "https://files.pythonhosted.org/packages/source/p/piper-tts/piper_tts-1.8.0.tar.gz" \
  "piper_tts-1.8.0.tar.gz" \
  "830588aded347df579c91a32703e0fc2a3685d84f1e3533b14f2de69135d4904"

fetch "eSpeak NG 724808c (statically linked by piper-tts 1.8.0)" \
  "https://codeload.github.com/espeak-ng/espeak-ng/tar.gz/724808c5a83f9ef95fdd0db886ba7ba537ff224a" \
  "espeak-ng-724808c5a83f9ef95fdd0db886ba7ba537ff224a.tar.gz" \
  "7d8ebd78201923a443245362a928999977d1721c3eeba596eafc6ea8db7e243c"

fetch "FFmpeg 8.1" \
  "https://ffmpeg.org/releases/ffmpeg-8.1.tar.xz" \
  "ffmpeg-8.1.tar.xz" \
  "b072aed6871998cce9b36e7774033105ca29e33632be5b6347f3206898e0756a"

fetch "libopus 1.5.2" \
  "https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz" \
  "opus-1.5.2.tar.gz" \
  "65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1"

fetch "LAME 3.100 (libmp3lame)" \
  "https://downloads.sourceforge.net/project/lame/lame/3.100/lame-3.100.tar.gz" \
  "lame-3.100.tar.gz" \
  "ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e"

# Voice Hub builds a lean replacement for the soundfile wheel's native library from
# this exact source with ENABLE_MPEG=OFF and ENABLE_EXTERNAL_LIBS=OFF; the source
# build script and the package's exact build receipt are shipped with the candidate.
fetch "libsndfile 1.2.2 (lean build input)" \
  "https://github.com/libsndfile/libsndfile/releases/download/1.2.2/libsndfile-1.2.2.tar.xz" \
  "libsndfile-1.2.2.tar.xz" \
  "3799ca9924d3125038880367bf1468e53a1b7e3686a934f098b7e1d286cdb80e"

# Preserve the exact native build inputs beside source archives. These scripts
# reject any deployment target other than macOS 14.0 and write per-runtime
# receipts; the final DMG carries those receipts under VoiceHub_HOME/ThirdParty.
MATERIAL="$OUT/build-material"
rm -rf "$MATERIAL"
mkdir -p "$MATERIAL/scripts" "$MATERIAL/VoiceHub/build"
cp "$ROOT/scripts/build-lgpl-ffmpeg.sh" \
   "$ROOT/scripts/build-libsndfile-macos.sh" \
   "$ROOT/scripts/build-whisper-macos.sh" "$ROOT/scripts/bounded_build.py" \
   "$ROOT/scripts/native_build_paths.py" "$MATERIAL/scripts/"
cp "$ROOT/VoiceHub/build/vendor_dylibs.py" \
   "$ROOT/VoiceHub/build/verify_runtime_manifest.py" \
   "$ROOT/VoiceHub/build/verify_macos_deployment_target.py" \
   "$ROOT/VoiceHub/build/whisper_wrapper.sh" \
   "$MATERIAL/VoiceHub/build/"
mkdir -p "$MATERIAL/third-party"
cp -R "$ROOT/third-party/espeakng-loader" "$MATERIAL/third-party/espeakng-loader"
cat > "$MATERIAL/README.md" <<'EOF'
# Native runtime build material

Copy this directory and the source archives to a writable working location.
Run from this `build-material` directory on an arm64 macOS host with Xcode,
CMake, make, curl, git, and Python 3 available. This is a standalone native
runtime source kit, not the Voice Hub application source tree. Each builder's
`scripts/` and `VoiceHub/build/` dependencies are included here.

Choose separate disposable work directories and output directories: builders
replace their own work/output paths. Never point them at installed apps, models,
this source kit, or another existing project. Export these absolute paths first:
`VOICEHUB_FFMPEG_ROOT`, `VOICEHUB_WHISPER_BUILD_ROOT`,
`VOICEHUB_WHISPER_RUNTIME_ROOT`, `VOICEHUB_SNDFILE_BUILD_ROOT`, and
`VOICEHUB_SNDFILE_RUNTIME_ROOT`.

```sh
export VOICEHUB_MACOS_DEPLOYMENT_TARGET=14.0
bash scripts/build-lgpl-ffmpeg.sh /absolute/disposable/ffmpeg-work
bash scripts/build-whisper-macos.sh
bash scripts/build-libsndfile-macos.sh
```

Each builder verifies its runtime manifest and every Mach-O slice's `minos` load
command. The libsndfile builder uses libsndfile 1.2.2 with
`ENABLE_MPEG=OFF` and `ENABLE_EXTERNAL_LIBS=OFF`, then rejects LAME/mpg123
implementation strings and codec dylib links. FFmpeg 8.1, libopus 1.5.2, and LAME 3.100 are
built from checksum-verified archives. To reuse the accompanying archives without
downloading them again, copy FFmpeg, libopus and LAME into the chosen FFmpeg work
directory and libsndfile into `VOICEHUB_SNDFILE_BUILD_ROOT` before running.
Otherwise the scripts fetch and verify the same archives. whisper.cpp is fetched at the immutable
commit recorded by `build-whisper-macos.sh` and in its runtime receipt.

Verify this kit from this directory with:
`shasum -a 256 -c ../BUILD-MATERIAL-SHA256SUMS`.
Verify the archives from the parent directory with:
`shasum -a 256 -c SHA256SUMS`.

The kit does not include the first-party app assembly script `VoiceHub/build.sh`.
It rebuilds the native runtimes; rebuilding the complete app requires the matching
Voice Hub source revision and its documented build configuration. The included
eSpeak NG and phonemizer archives retain their upstream build instructions.
For the eSpeak native/data recipes and byte-matching evidence, read
`third-party/espeakng-loader/PROVENANCE.md` and the adjacent recorded recipes;
native runtime-kit verification alone does not verify those binaries' provenance.
EOF

if command -v sha256sum >/dev/null 2>&1; then
  (cd "$OUT" && sha256sum -- *.tar.gz *.tar.xz) > "$OUT/SHA256SUMS"
  (cd "$MATERIAL" && find . -type f -print0 | sort -z | xargs -0 sha256sum) > "$OUT/BUILD-MATERIAL-SHA256SUMS"
else
  (cd "$OUT" && shasum -a 256 -- *.tar.gz *.tar.xz) > "$OUT/SHA256SUMS"
  (cd "$MATERIAL" && find . -type f -print0 | sort -z | xargs -0 shasum -a 256) > "$OUT/BUILD-MATERIAL-SHA256SUMS"
fi

cat > "$OUT/README.md" <<'EOF'
# Corresponding Source

These are the complete, unmodified upstream sources for the GPL- and
LGPL-licensed components redistributed in the Voice Hub application bundle,
provided to satisfy GPLv3 §6 and the corresponding LGPL requirement.

Voice Hub applies no patches to any of them. Voice Hub's own source code is MIT
licensed and lives in the project repository.

See `../docs/CORRESPONDING-SOURCE.md` in the disk image (also supplied as
`../SOURCE-OFFER.txt`) for component versions and source policy. See
`build-material/README.md` for the standalone native runtime build instructions.
EOF

echo
echo "OK: corresponding source in $OUT/"
ls -lh "$OUT"
