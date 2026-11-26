#!/usr/bin/env bash
# Build an LGPL ffmpeg/ffprobe for Voice Hub.
#
# WHY THIS EXISTS
# ---------------
# Homebrew's ffmpeg is built --enable-gpl --enable-version3 --enable-libx264
# --enable-libx265, which makes it **GPLv3** and drags H.264/H.265 *video*
# encoders into an audio-only app. build.sh used to vendor whatever `ffmpeg`
# happened to be on PATH, so the shipped bundle inherited that.
#
# Voice Hub only ever asks ffmpeg for three things:
#   1. normalize to 16 kHz mono pcm_s16le   (Services.normalizeToWhisperWav)
#   2. -f segment -segment_time 30 -c copy  (Services.chunkedTranscribe)
#   3. -c:a libopus -b:a 64k                (Services.encodeOgg)
#   4. -c:a libmp3lame                     (OpenAI speech MP3)
# Neither codec needs a GPL component. LAME's encoder library is LGPL-2.0-or-later
# (the optional LAME frontend is not bundled); build it as a replaceable dylib
# alongside FFmpeg and ship its corresponding source and license.
# Building without --enable-gpl yields
# "License: LGPL version 2.1 or later", which we satisfy by shipping ffmpeg as
# separate replaceable dylibs + offering the source (see THIRD-PARTY-NOTICES.md).
#
# libopus is required for #3 and is BSD-3-Clause — it does NOT force GPL.
#
# Two packaging traps are guarded below; do not remove these checks.
# ---------------------------------------------------------------
# (1) pkg-config may not exist on this machine, and ffmpeg's configure silently
#     degrades to `pkg_config=false` when `pkg-config --version` fails, then
#     reports "opus not found using pkg-config". The shim MUST answer --version.
# (2) THE DYLD FALLBACK LIE. A --enable-shared ffmpeg built but never installed
#     has install names pointing at a prefix that does not exist yet. dyld then
#     falls back to /opt/homebrew/lib and you end up TESTING HOMEBREW'S GPL
#     BUILD while believing you are testing yours — `ffmpeg -encoders` will
#     happily list libx264 in a --disable-gpl build. Always stage the dylibs and
#     verify with DYLD_PRINT_LIBRARIES that your own libs are the ones loading.
#
# Usage: ./scripts/build-lgpl-ffmpeg.sh [workdir]
# Output: $VOICEHUB_FFMPEG_ROOT/{bin,lib}, or the Voice Hub app-support default.

set -euo pipefail

# Shared fleet floor; no cleanup daemon or implicit deletion.
python3 "$(dirname "$0")/bounded_build.py" guard --repo "$(dirname "$0")"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPOSITORY_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

FFMPEG_VERSION="8.1"
OPUS_VERSION="1.5.2"
LAME_VERSION="3.100"
LAME_SHA256="ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e"
FFMPEG_SHA256="b072aed6871998cce9b36e7774033105ca29e33632be5b6347f3206898e0756a"
OPUS_SHA256="65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1"
WORK="${1:-${TMPDIR:-/tmp}/voicehub-lgpl-ffmpeg}"
DEST="${VOICEHUB_FFMPEG_ROOT:-$HOME/Library/Application Support/VoiceHub/ffmpeg-lgpl}"
DEPLOYMENT_TARGET="${VOICEHUB_MACOS_DEPLOYMENT_TARGET:-14.0}"
case "$DEPLOYMENT_TARGET" in
  14|14.0) DEPLOYMENT_TARGET="14.0" ;;
  *) echo "VOICEHUB_MACOS_DEPLOYMENT_TARGET must be 14.0 for the supported runtime" >&2; exit 2 ;;
esac
export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path --sdk macosx)}"
export CC="${CC:-$(xcrun --find clang)}"
export CPPFLAGS="${CPPFLAGS:-} -isysroot $SDKROOT"
export CFLAGS="${CFLAGS:-} -arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET"
export LDFLAGS="${LDFLAGS:-} -arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET -isysroot $SDKROOT"

mkdir -p "$WORK"
WORK="$(cd "$WORK" && pwd -P)"
# Map __FILE__ and debug compilation paths before compiling any dependency.
PREFIX_FLAGS="$(python3 "$SCRIPT_DIR/native_build_paths.py" flags "$WORK")"
export CFLAGS="$CFLAGS $PREFIX_FLAGS"
python3 "$SCRIPT_DIR/native_build_paths.py" provenance "$WORK"
cd "$WORK"

sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
fetch_verified() {
  local file="$1" url="$2" expected="$3"
  if [ ! -f "$file" ]; then
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 30 \
      -o "$file.part" "$url"
    mv "$file.part" "$file"
  fi
  local actual; actual="$(sha256 "$file")"
  [ "$actual" = "$expected" ] || {
    echo "FATAL: checksum mismatch for $file" >&2
    echo "expected $expected" >&2
    echo "actual   $actual" >&2
    exit 1
  }
}

echo "==> fetching and verifying sources"
fetch_verified "opus-$OPUS_VERSION.tar.gz" \
  "https://downloads.xiph.org/releases/opus/opus-$OPUS_VERSION.tar.gz" "$OPUS_SHA256"
fetch_verified "lame-$LAME_VERSION.tar.gz" \
  "https://downloads.sourceforge.net/project/lame/lame/$LAME_VERSION/lame-$LAME_VERSION.tar.gz" "$LAME_SHA256"
fetch_verified "ffmpeg-$FFMPEG_VERSION.tar.xz" \
  "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz" "$FFMPEG_SHA256"
rm -rf "opus-$OPUS_VERSION" "lame-$LAME_VERSION" "ffmpeg-$FFMPEG_VERSION" prefix shim
tar xzf "opus-$OPUS_VERSION.tar.gz"
tar xzf "lame-$LAME_VERSION.tar.gz"
tar xf "ffmpeg-$FFMPEG_VERSION.tar.xz"

PREFIX="$WORK/prefix"
mkdir -p "$PREFIX/lib" "$PREFIX/include/opus" "$WORK/shim"

echo "==> building libopus (BSD-3-Clause), static"
if [ ! -f "$PREFIX/lib/libopus.a" ]; then
  (
    cd "opus-$OPUS_VERSION"
    ./configure --disable-shared --enable-static --disable-doc --disable-extra-programs >/dev/null
    make -j"$(sysctl -n hw.ncpu)" >/dev/null
  )
  # staged by hand rather than `make install` (keeps the build self-contained)
  cp "opus-$OPUS_VERSION/.libs/libopus.a" "$PREFIX/lib/"
  cp "opus-$OPUS_VERSION"/include/*.h "$PREFIX/include/opus/"
fi

echo "==> building libmp3lame (LGPL), shared and replaceable"
(
  cd "lame-$LAME_VERSION"
  ./configure --prefix="$PREFIX" --disable-frontend --disable-static --enable-shared >/dev/null
  # LAME 3.100's export list names retired APIs (e.g. lame_init_old), which
  # Apple ld refuses as undefined. Remove the export-list switch from the
  # *generated* Makefile only; libtool exports defined symbols normally.
  # The upstream archive stays byte-for-byte unmodified and rebuildable.
  python3 - <<'PY'
from pathlib import Path
p = Path("libmp3lame/Makefile")
s = p.read_text()
needle = "-export-symbols $(top_srcdir)/include/libmp3lame.sym"
assert s.count(needle) == 1, "LAME build recipe changed"
p.write_text(s.replace(needle, ""))
PY
  make -j"$(sysctl -n hw.ncpu)" >/dev/null
  make install >/dev/null
)

echo "==> writing pkg-config shim (must answer --version; see trap 1)"
cat > "$WORK/shim/pkg-config" <<SHIM
#!/bin/sh
PREFIX="$PREFIX"
case "\$1" in
  --version) echo "0.29.2"; exit 0;;
  --help)    echo "shim";   exit 0;;
esac
want=""
for a in "\$@"; do case "\$a" in opus|libopus) want=opus;; libmp3lame) want=lame;; esac; done
[ -n "\$want" ] || exit 1
out=""
for a in "\$@"; do
  case "\$a" in
    --exists)     exit 0;;
    --modversion) if [ "\$want" = lame ]; then echo "$LAME_VERSION"; else echo "$OPUS_VERSION"; fi; exit 0;;
    --cflags*)    if [ "\$want" = lame ]; then out="\$out -I\$PREFIX/include"; else out="\$out -I\$PREFIX/include/opus"; fi;;
    --libs*)      if [ "\$want" = lame ]; then out="\$out -L\$PREFIX/lib -lmp3lame"; else out="\$out -L\$PREFIX/lib -lopus"; fi;;
  esac
done
[ -n "\$out" ] && echo \$out
exit 0
SHIM
chmod +x "$WORK/shim/pkg-config"

echo "==> configuring ffmpeg as LGPL"
cd "ffmpeg-$FFMPEG_VERSION"
if [ ! -f config.h ]; then
  ./configure \
    --prefix="$PREFIX/ff" \
    --datadir=share/ffmpeg \
    --pkg-config="$WORK/shim/pkg-config" \
    --extra-cflags="-I$PREFIX/include" \
    --extra-ldflags="-L$PREFIX/lib" \
    --disable-gpl --disable-nonfree --disable-version3 \
    --enable-shared --disable-static \
    --enable-libopus --enable-libmp3lame \
    --disable-doc --disable-htmlpages --disable-manpages --disable-txtpages \
    --disable-ffplay --disable-debug
fi
grep -q '^#define FFMPEG_LICENSE "LGPL version 2\.1 or later"$' config.h \
  || { echo "FATAL: configure did not yield an LGPL build"; exit 1; }
grep -q '^#define CONFIG_GPL 0$' config.h \
  && grep -q '^#define CONFIG_NONFREE 0$' config.h \
  && grep -q '^#define CONFIG_VERSION3 0$' config.h \
  || { echo "FATAL: forbidden ffmpeg license flags are enabled"; exit 1; }

# Configure records absolute build arguments in a compiled display string.
# Normalize that one generated macro before compilation; keep exact arguments
# in non-shipped work receipts and config.mak. This is not binary patching.
python3 "$SCRIPT_DIR/native_build_paths.py" ffmpeg-config "$WORK" config.h

echo "==> compiling"
make -j"$(sysctl -n hw.ncpu)" >/dev/null
echo "==> installing into the isolated build prefix"
make install >/dev/null

echo "==> staging to $DEST"
rm -rf "$DEST"
python3 "$REPOSITORY_ROOT/VoiceHub/build/vendor_dylibs.py" \
  "$DEST/bin" "$DEST/lib" \
  "$PREFIX/ff/bin/ffmpeg" "$PREFIX/ff/bin/ffprobe"

cat > "$DEST/SOURCE-VERSIONS" <<RECEIPT
ffmpeg_version=$FFMPEG_VERSION
ffmpeg_sha256=$FFMPEG_SHA256
opus_version=$OPUS_VERSION
opus_sha256=$OPUS_SHA256
lame_version=$LAME_VERSION
lame_sha256=$LAME_SHA256
RECEIPT
cat > "$DEST/BUILD-CONFIG" <<RECEIPT
license=LGPL-2.1-or-later
configure=--disable-gpl --disable-nonfree --disable-version3 --enable-shared --disable-static --enable-libopus --enable-libmp3lame --disable-doc --disable-htmlpages --disable-manpages --disable-txtpages --disable-ffplay --disable-debug
macos_deployment_target=$DEPLOYMENT_TARGET
cc=clang
cflags=-arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET; file/debug prefixes mapped to native-build
ldflags=-arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET; macOS SDK
configuration_display=build-root replaced by <build>; exact arguments retained in non-shipped work receipts
datadir=share/ffmpeg
RECEIPT
python3 "$REPOSITORY_ROOT/VoiceHub/build/verify_runtime_manifest.py" write "$DEST"
python3 "$REPOSITORY_ROOT/VoiceHub/build/verify_runtime_manifest.py" verify "$DEST"
python3 "$REPOSITORY_ROOT/VoiceHub/build/verify_macos_deployment_target.py" --maximum "$DEPLOYMENT_TARGET" "$DEST"

echo "==> verifying (see trap 2 — this check is the point)"
loaded_output="$(DYLD_PRINT_LIBRARIES=1 "$DEST/bin/ffmpeg" -hide_banner -encoders 2>&1 >/dev/null)"
loaded_foreign="$(python3 - "$DEST/lib" "$loaded_output" <<'PY'
import os
import sys

allowed = os.path.realpath(sys.argv[1]) + os.sep
foreign = 0
for line in sys.argv[2].splitlines():
    if not line.startswith("dyld[") or "]: " not in line:
        continue
    payload = line.split("]: ", 1)[1]
    if payload.startswith("<") and "> " in payload:
        path = payload.split("> ", 1)[1]
    elif payload.startswith("loaded: "):
        path = payload[len("loaded: "):]
    else:
        path = payload
    basename = os.path.basename(path)
    if basename.startswith(("libav", "libswresample", "libswscale", "libmp3lame")):
        foreign += not os.path.realpath(path).startswith(allowed)
print(foreign)
PY
)"
[ "$loaded_foreign" = "0" ] || { echo "FATAL: ffmpeg loaded $loaded_foreign libav* dylibs from OUTSIDE $DEST/lib"; exit 1; }
encoders="$("$DEST/bin/ffmpeg" -hide_banner -encoders 2>/dev/null)"
if grep -qE "libx264|libx265" <<< "$encoders"; then
  echo "FATAL: GPL video encoders present — this is not an LGPL build"; exit 1
fi
grep -q libopus <<< "$encoders" || { echo "FATAL: libopus encoder missing"; exit 1; }
grep -q libmp3lame <<< "$encoders" || { echo "FATAL: libmp3lame encoder missing"; exit 1; }
"$DEST/bin/ffmpeg" -buildconf | grep -q -- '--disable-gpl' || { echo "FATAL: GPL not disabled"; exit 1; }
"$DEST/bin/ffmpeg" -L 2>/dev/null | grep -q 'version 2.1 of the License' || { echo "FATAL: LGPL license missing"; exit 1; }
"$DEST/bin/ffmpeg" -version >/dev/null
"$DEST/bin/ffprobe" -version >/dev/null
python3 "$REPOSITORY_ROOT/VoiceHub/build/verify_runtime_manifest.py" verify "$DEST"
python3 "$REPOSITORY_ROOT/VoiceHub/build/verify_macos_deployment_target.py" --maximum "$DEPLOYMENT_TARGET" "$DEST"

echo "OK: LGPL ffmpeg staged at $DEST"
"$DEST/bin/ffmpeg" -version 2>/dev/null | sed -n '1p'
