#!/usr/bin/env bash
# Build the lean libsndfile dylib used by the embedded soundfile wheel.
# MPEG (LAME/mpg123) and external codec support are intentionally disabled:
# Voice Hub does not use them, and this keeps no unused codec implementations
# statically incorporated into the distributed libsndfile binary.
set -euo pipefail

# Shared fleet floor; no cleanup daemon or implicit deletion.
python3 "$(dirname "$0")/bounded_build.py" guard --repo "$(dirname "$0")"

[ "$(uname -s)" = "Darwin" ] || { echo "macOS is required" >&2; exit 1; }
for command_name in cmake curl shasum xcrun otool strings; do
  command -v "$command_name" >/dev/null 2>&1 || { echo "missing $command_name" >&2; exit 1; }
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="1.2.2"
SHA256="3799ca9924d3125038880367bf1468e53a1b7e3686a934f098b7e1d286cdb80e"
WORK="${VOICEHUB_SNDFILE_BUILD_ROOT:-${TMPDIR:-/tmp}/voicehub-libsndfile}"
DEST="${VOICEHUB_SNDFILE_RUNTIME_ROOT:-$HOME/Library/Application Support/VoiceHub/libsndfile-lean}"
DEPLOYMENT_TARGET="${VOICEHUB_MACOS_DEPLOYMENT_TARGET:-14.0}"
case "$DEPLOYMENT_TARGET" in
  14|14.0) DEPLOYMENT_TARGET="14.0" ;;
  *) echo "VOICEHUB_MACOS_DEPLOYMENT_TARGET must be 14.0 for the supported runtime" >&2; exit 2 ;;
esac

ARCHIVE="$WORK/libsndfile-$VERSION.tar.xz"
SOURCE="$WORK/libsndfile-$VERSION"
BUILD="$WORK/build"
mkdir -p "$WORK"
if [ ! -f "$ARCHIVE" ]; then
  curl -fsSL --retry 5 --retry-all-errors --connect-timeout 30 -o "$ARCHIVE.part" \
    "https://github.com/libsndfile/libsndfile/releases/download/$VERSION/libsndfile-$VERSION.tar.xz"
  mv "$ARCHIVE.part" "$ARCHIVE"
fi
[ "$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')" = "$SHA256" ] || {
  echo "FATAL: libsndfile source checksum mismatch" >&2; exit 1;
}
rm -rf "$SOURCE" "$BUILD" "$DEST"
tar xJf "$ARCHIVE" -C "$WORK"
cmake -S "$SOURCE" -B "$BUILD" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
  -DBUILD_SHARED_LIBS=ON \
  -DBUILD_TESTING=OFF \
  -DENABLE_MPEG=OFF \
  -DENABLE_EXTERNAL_LIBS=OFF
cmake --build "$BUILD" --config Release -j "$(sysctl -n hw.ncpu)"
LIBRARY="$(find "$BUILD" -type f -name 'libsndfile*.dylib' | head -1)"
[ -n "$LIBRARY" ] || { echo "FATAL: libsndfile dylib was not built" >&2; exit 1; }
mkdir -p "$DEST"
cp "$LIBRARY" "$DEST/libsndfile_arm64.dylib"
install_name_tool -id '@rpath/libsndfile_arm64.dylib' "$DEST/libsndfile_arm64.dylib"
codesign --force --sign - "$DEST/libsndfile_arm64.dylib"

# Audit both the compiled feature receipt and the final Mach-O dependency graph.
grep -q '^#define HAVE_MPEG 0$' "$BUILD/src/config.h" || { echo "FATAL: MPEG codecs enabled" >&2; exit 1; }
grep -q '^#define HAVE_EXTERNAL_XIPH_LIBS 0$' "$BUILD/src/config.h" || { echo "FATAL: external codecs enabled" >&2; exit 1; }
if strings "$DEST/libsndfile_arm64.dylib" | grep -Eiq 'mpg123|libmp3lame|LAME '; then
  echo "FATAL: forbidden MPEG codec implementation remains in libsndfile" >&2; exit 1
fi
if otool -L "$DEST/libsndfile_arm64.dylib" | grep -Eiq 'mpg123|mp3lame|libFLAC|libvorbis|libopus'; then
  echo "FATAL: unexpected external codec dependency remains in libsndfile" >&2; exit 1
fi
cat > "$DEST/SOURCE-VERSIONS" <<EOF
libsndfile_version=$VERSION
libsndfile_sha256=$SHA256
EOF
cat > "$DEST/BUILD-CONFIG" <<EOF
cmake=-DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=$DEPLOYMENT_TARGET -DBUILD_SHARED_LIBS=ON -DBUILD_TESTING=OFF -DENABLE_MPEG=OFF -DENABLE_EXTERNAL_LIBS=OFF
mpeg=disabled
external_codecs=disabled
static_codec_audit=PASS:no-mpg123-or-libmp3lame-strings
dynamic_codec_audit=PASS:no-mpg123-lame-flac-vorbis-or-opus-links
EOF
python3 "$ROOT/VoiceHub/build/verify_runtime_manifest.py" write "$DEST"
python3 "$ROOT/VoiceHub/build/verify_runtime_manifest.py" verify "$DEST"
python3 "$ROOT/VoiceHub/build/verify_macos_deployment_target.py" --maximum "$DEPLOYMENT_TARGET" "$DEST"
printf 'Lean libsndfile runtime ready: %s\n' "$DEST"
