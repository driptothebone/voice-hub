#!/usr/bin/env bash
set -euo pipefail

if [ "$(uname -s)" != "Linux" ]; then
    echo "build-whisper.sh must run on Linux" >&2
    exit 1
fi

for command_name in git cmake; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        echo "missing required command: $command_name" >&2
        exit 1
    fi
done
if ! command -v c++ >/dev/null 2>&1 && ! command -v g++ >/dev/null 2>&1; then
    echo "missing a C++ compiler (install build-essential or your distro equivalent)" >&2
    exit 1
fi

# VOICEHUB_WHISPER_CUDA=1 builds whisper.cpp's NVIDIA GPU backend (CUDA). It
# needs the CUDA toolkit (nvcc) to build and the NVIDIA driver and CUDA
# libraries to run. Anything else, or unset, is the CPU build. A missing
# toolkit stops the build; it never falls back to CPU by itself.
CUDA="${VOICEHUB_WHISPER_CUDA:-0}"
case "$CUDA" in
    0|1) ;;
    *) echo "VOICEHUB_WHISPER_CUDA must be 0 or 1, not '$CUDA'" >&2; exit 2 ;;
esac
if [ "$CUDA" -eq 1 ] && ! command -v nvcc >/dev/null 2>&1; then
    for cuda_root in "${CUDA_HOME:-}" "${CUDA_PATH:-}" /usr/local/cuda; do
        if [ -n "$cuda_root" ] && [ -x "$cuda_root/bin/nvcc" ]; then
            PATH="$cuda_root/bin:$PATH"
            break
        fi
    done
    if ! command -v nvcc >/dev/null 2>&1; then
        echo "VOICEHUB_WHISPER_CUDA=1 needs the NVIDIA CUDA toolkit: nvcc was not found on PATH," >&2
        echo "in \$CUDA_HOME or in /usr/local/cuda. Install it, or build without CUDA." >&2
        exit 1
    fi
fi
GGML_CUDA=OFF
[ "$CUDA" -eq 1 ] && GGML_CUDA=ON

# Installs <install dir>/bin/whisper-cli. linux/install.sh uses
# <data>/whisper-runtime, where voice-hub-server looks for it.
INSTALL_ROOT="${VOICEHUB_INSTALL_DIR:-$HOME/.local/share/voicehub/whisper-runtime}"
SOURCE_ROOT="${VOICEHUB_WHISPER_SRC:-$INSTALL_ROOT/src/whisper.cpp}"
JOBS="${VOICEHUB_BUILD_JOBS:-$(getconf _NPROCESSORS_ONLN)}"
PROVENANCE_ROOT="$INSTALL_ROOT/ThirdParty/whisper"
WHISPER_COMMIT="a8d002cfd879315632a579e73f0148d06959de36"

mkdir -p "$(dirname "$SOURCE_ROOT")" "$INSTALL_ROOT/bin" "$PROVENANCE_ROOT"
if [ ! -d "$SOURCE_ROOT/.git" ]; then
    git init "$SOURCE_ROOT"
    git -C "$SOURCE_ROOT" remote add origin https://github.com/ggerganov/whisper.cpp.git
fi
git -C "$SOURCE_ROOT" fetch --depth 1 origin "$WHISPER_COMMIT"
git -C "$SOURCE_ROOT" checkout --detach --force "$WHISPER_COMMIT"
git -C "$SOURCE_ROOT" clean -ffdqx
test "$(git -C "$SOURCE_ROOT" rev-parse HEAD)" = "$WHISPER_COMMIT"
test -z "$(git -C "$SOURCE_ROOT" status --porcelain --untracked-files=all)"

# Static libwhisper/libggml: the installed whisper-cli does not depend on the
# build folder. The CPU code is tuned for the machine it is built on (ggml's
# default GGML_NATIVE), x86_64 or aarch64: build it on the machine that runs it.
# The CUDA build links the system's CUDA libraries dynamically.
cmake -S "$SOURCE_ROOT" -B "$SOURCE_ROOT/build" \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=ON \
    -DGGML_CUDA="$GGML_CUDA"
cmake --build "$SOURCE_ROOT/build" --config Release --target whisper-cli -j "$JOBS"
install -m 0755 "$SOURCE_ROOT/build/bin/whisper-cli" "$INSTALL_ROOT/bin/whisper-cli"
printf '%s\n' "$WHISPER_COMMIT" > "$PROVENANCE_ROOT/SOURCE-COMMIT"
printf '%s\n' "$(uname -m)" > "$PROVENANCE_ROOT/ARCH"
printf '%s\n' \
    'CMAKE_BUILD_TYPE=Release' \
    'BUILD_SHARED_LIBS=OFF' \
    'WHISPER_BUILD_TESTS=OFF' \
    'WHISPER_BUILD_EXAMPLES=ON' \
    "GGML_CUDA=$GGML_CUDA" \
    'TARGET=whisper-cli' > "$PROVENANCE_ROOT/BUILD-CONFIG"
echo "installed $INSTALL_ROOT/bin/whisper-cli (GGML_CUDA=$GGML_CUDA)"
