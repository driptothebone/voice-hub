#!/usr/bin/env bash
# Build the provenance-recorded external macOS whisper.cpp source runtime.
set -euo pipefail

# Shared fleet floor; no cleanup daemon or implicit deletion.
python3 "$(dirname "$0")/bounded_build.py" guard --repo "$(dirname "$0")"

[ "$(uname -s)" = "Darwin" ] || { echo "macOS is required" >&2; exit 1; }
for command_name in git cmake python3 xcrun; do
  command -v "$command_name" >/dev/null 2>&1 || { echo "missing $command_name" >&2; exit 1; }
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMMIT="a8d002cfd879315632a579e73f0148d06959de36"
WORK="${VOICEHUB_WHISPER_BUILD_ROOT:-${TMPDIR:-/tmp}/voicehub-whisper-macos}"
DEST="${VOICEHUB_WHISPER_RUNTIME_ROOT:-$HOME/Library/Application Support/VoiceHub/whisper-runtime}"
SOURCE="$WORK/whisper.cpp"
BUILD="$WORK/build"
DEPLOYMENT_TARGET="${VOICEHUB_MACOS_DEPLOYMENT_TARGET:-14.0}"
case "$DEPLOYMENT_TARGET" in
  14|14.0) DEPLOYMENT_TARGET="14.0" ;;
  *) echo "VOICEHUB_MACOS_DEPLOYMENT_TARGET must be 14.0 for the supported runtime" >&2; exit 2 ;;
esac

mkdir -p "$WORK"
WORK="$(cd "$WORK" && pwd -P)"
SOURCE="$WORK/whisper.cpp"
BUILD="$WORK/build"
# Reuse only an unchanged, exact pinned source checkout; never overwrite it.
if [ -d "$SOURCE/.git" ]; then
  test "$(git -C "$SOURCE" rev-parse HEAD)" = "$COMMIT"
  test -z "$(git -C "$SOURCE" status --porcelain)"
else
  test ! -e "$SOURCE"
  git init -q "$SOURCE"
  git -C "$SOURCE" remote add origin https://github.com/ggerganov/whisper.cpp.git
  git -C "$SOURCE" fetch --depth 1 origin "$COMMIT"
  git -C "$SOURCE" checkout --detach --force "$COMMIT"
fi
test "$(git -C "$SOURCE" rev-parse HEAD)" = "$COMMIT"
rm -rf "$BUILD"
PREFIX_FLAGS="$(python3 "$ROOT/scripts/native_build_paths.py" cmake-flags "$WORK")"
python3 "$ROOT/scripts/native_build_paths.py" provenance "$WORK"

cmake -S "$SOURCE" -B "$BUILD" \
  -DCMAKE_BUILD_TYPE=Release \
  "-DCMAKE_C_FLAGS=$PREFIX_FLAGS" \
  "-DCMAKE_CXX_FLAGS=$PREFIX_FLAGS" \
  "-DCMAKE_OBJC_FLAGS=$PREFIX_FLAGS" \
  "-DCMAKE_OBJCXX_FLAGS=$PREFIX_FLAGS" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
  -DWHISPER_BUILD_TESTS=OFF \
  -DWHISPER_BUILD_EXAMPLES=ON \
  -DBUILD_SHARED_LIBS=ON \
  -DGGML_BACKEND_DL=OFF
cmake --build "$BUILD" --config Release --target whisper-cli -j "$(sysctl -n hw.ncpu)"

rm -rf "$DEST"
mkdir -p "$DEST/bin" "$DEST/lib"
python3 "$ROOT/VoiceHub/build/vendor_dylibs.py" "$DEST/bin" "$DEST/lib" "$BUILD/bin/whisper-cli"
mv "$DEST/bin/whisper-cli" "$DEST/bin/whisper-real"
cp "$ROOT/VoiceHub/build/whisper_wrapper.sh" "$DEST/bin/whisper-cli"
chmod 0755 "$DEST/bin/whisper-cli"
printf '%s\n' "$COMMIT" > "$DEST/SOURCE-COMMIT"
printf '%s\n' \
  'CMAKE_BUILD_TYPE=Release' \
  'CMAKE_OSX_ARCHITECTURES=arm64' \
  "CMAKE_OSX_DEPLOYMENT_TARGET=$DEPLOYMENT_TARGET" \
  'WHISPER_BUILD_TESTS=OFF' \
  'WHISPER_BUILD_EXAMPLES=ON' \
  'BUILD_SHARED_LIBS=ON' \
  'GGML_BACKEND_DL=OFF' \
  'compiler_file_debug_prefix=native-build' > "$DEST/BUILD-CONFIG"

python3 "$ROOT/VoiceHub/build/verify_runtime_manifest.py" write "$DEST"
python3 "$ROOT/VoiceHub/build/verify_runtime_manifest.py" verify "$DEST"
python3 "$ROOT/VoiceHub/build/verify_macos_deployment_target.py" --maximum "$DEPLOYMENT_TARGET" "$DEST"
"$DEST/bin/whisper-real" --help >/dev/null
printf 'Whisper runtime ready: %s\nCommit: %s\n' "$DEST" "$COMMIT"
