#!/usr/bin/env bash
# Builds and installs Voice Hub's headless Linux server from this source tree:
#
#   <prefix>/bin/voice-hub-server   the speech server (HTTP API + control channel)
#   <prefix>/bin/voice-hub          the command-line tool
#   <prefix>/share/voice-hub/       helper scripts, voice catalog, Info-Voice.plist,
#                                   model installer + manifest, Python lock
#   <data>/whisper-runtime/bin/whisper-cli   whisper.cpp at the pinned commit
#   <data>/Models/kokoro/runtime/venv        Python runtime for Kokoro and Piper
#   ~/.config/systemd/user/voice-hub-server.service
#
# <prefix> defaults to ~/.local; <data> is $XDG_DATA_HOME/voicehub, else
# ~/.local/share/voicehub. No speech model is downloaded; afterwards run
#   voice-hub models download kokoro      (354 MB)
#   voice-hub models download large-v3    (3.1 GB; or base, small, medium, large-v3-turbo)
#
# usage: linux/install.sh [--prefix DIR] [--jobs N] [--cuda | --no-cuda]
#                         [--no-whisper-build] [--no-tts-runtime]
#                         [--no-service] [--no-start]
#   --cuda         build whisper-cli for an NVIDIA GPU (needs the CUDA toolkit)
#   --no-cuda      build whisper-cli for the CPU
#                  With neither, an existing whisper-cli keeps the kind it was
#                  built as; a first install is a CPU build.
#   --no-service   do not install the systemd user unit
#   --no-start     install the unit but do not enable or start it
set -euo pipefail

if [ "$(uname -s)" != "Linux" ]; then
    echo "linux/install.sh must run on Linux." >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PREFIX="$HOME/.local"
WITH_WHISPER=1
WITH_CUDA=keep
WITH_TTS=1
WITH_SERVICE=1
START_SERVICE=1
JOBS="${VOICEHUB_BUILD_JOBS:-$(getconf _NPROCESSORS_ONLN)}"
while [ $# -gt 0 ]; do
    case "$1" in
        --prefix) PREFIX="$2"; shift 2 ;;
        --jobs) JOBS="$2"; shift 2 ;;
        --cuda) WITH_CUDA=1; shift ;;
        --no-cuda) WITH_CUDA=0; shift ;;
        --no-whisper-build) WITH_WHISPER=0; shift ;;
        --no-tts-runtime) WITH_TTS=0; shift ;;
        --no-service) WITH_SERVICE=0; START_SERVICE=0; shift ;;
        --no-start) START_SERVICE=0; shift ;;
        -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
    esac
done
case "$PREFIX" in /*) ;; *) echo "--prefix must be an absolute path" >&2; exit 2 ;; esac

absolute_or() { case "${1:-}" in /*) printf '%s' "$1" ;; *) printf '%s' "$2" ;; esac; }
DATA_DIR="${VOICEHUB_APP_SUPPORT_DIR:-$(absolute_or "${XDG_DATA_HOME:-}" "$HOME/.local/share")/voicehub}"
CONFIG_HOME="$(absolute_or "${XDG_CONFIG_HOME:-}" "$HOME/.config")"
CACHE_HOME="$(absolute_or "${XDG_CACHE_HOME:-}" "$HOME/.cache")"
UNIT_DIR="$CONFIG_HOME/systemd/user"
SHARE_DIR="$PREFIX/share/voice-hub"
BIN_DIR="$PREFIX/bin"

missing=()
for command_name in swift python3 ffmpeg ffprobe; do
    command -v "$command_name" >/dev/null 2>&1 || missing+=("$command_name")
done
if [ "$WITH_WHISPER" -eq 1 ]; then
    for command_name in git cmake; do
        command -v "$command_name" >/dev/null 2>&1 || missing+=("$command_name")
    done
    command -v c++ >/dev/null 2>&1 || command -v g++ >/dev/null 2>&1 || missing+=("C++ compiler")
fi
if [ "${#missing[@]}" -gt 0 ]; then
    echo "Missing: ${missing[*]}" >&2
    echo "Debian/Ubuntu: sudo apt install python3 python3-venv ffmpeg git cmake build-essential libcurl4-openssl-dev" >&2
    echo "Swift 6 for Linux: https://www.swift.org/install/linux/" >&2
    exit 1
fi

echo "==> Building voice-hub-server and voice-hub (release, $(uname -m))"
# The Swift runtime is linked statically, so the installed programs keep
# working without the toolchain; static Foundation links the system libcurl
# (needs its development package). VOICEHUB_SWIFT_BUILD_FLAGS adds extra
# `swift build` arguments, e.g. "-Xlinker -L/some/lib".
# shellcheck disable=SC2206
SWIFT_FLAGS=(-c release --static-swift-stdlib -j "$JOBS" ${VOICEHUB_SWIFT_BUILD_FLAGS:-})
if ! (cd "$REPO_ROOT/VoiceHub" && swift build "${SWIFT_FLAGS[@]}" --product voice-hub-server \
    && swift build "${SWIFT_FLAGS[@]}" --product voice-hub); then
    echo "Build failed. If the linker says 'cannot find -lcurl', install libcurl's development" >&2
    echo "package (Debian/Ubuntu: sudo apt install libcurl4-openssl-dev) and run this again." >&2
    exit 1
fi
BUILD_DIR="$(cd "$REPO_ROOT/VoiceHub" && swift build "${SWIFT_FLAGS[@]}" --show-bin-path)"

echo "==> Installing into $PREFIX"
mkdir -p "$BIN_DIR" "$SHARE_DIR/scripts" "$SHARE_DIR/build"
install -m 0755 "$REPO_ROOT/VoiceHub/build/whisper_wrapper.sh" "$SHARE_DIR/build/whisper_wrapper.sh"
install -m 0755 "$BUILD_DIR/voice-hub-server" "$BIN_DIR/voice-hub-server"
install -m 0755 "$BUILD_DIR/voice-hub" "$BIN_DIR/voice-hub"
# voice-hub-server finds these next to itself, in <prefix>/share/voice-hub.
install -m 0644 "$REPO_ROOT/VoiceHub/helper_supervisor.py" "$SHARE_DIR/helper_supervisor.py"
install -m 0755 "$REPO_ROOT/VoiceHub/kokoro-synth.sh" "$SHARE_DIR/kokoro-synth.sh"
install -m 0644 "$REPO_ROOT/VoiceHub/kokoro-voices.json" "$SHARE_DIR/kokoro-voices.json"
install -m 0644 "$REPO_ROOT/VoiceHub/Info-Voice.plist" "$SHARE_DIR/Info-Voice.plist"
install -m 0644 "$REPO_ROOT/scripts/model_bootstrap.py" "$SHARE_DIR/scripts/model_bootstrap.py"
install -m 0644 "$REPO_ROOT/scripts/model-manifest.json" "$SHARE_DIR/scripts/model-manifest.json"
install -m 0644 "$REPO_ROOT/requirements/linux.lock" "$SHARE_DIR/linux.lock"
install -m 0755 "$SCRIPT_DIR/install-tts-runtime.sh" "$SHARE_DIR/install-tts-runtime.sh"

mkdir -p "$DATA_DIR"
chmod 0700 "$DATA_DIR"
if [ "$WITH_WHISPER" -eq 1 ]; then
    pinned="$(sed -n 's/^WHISPER_COMMIT="\(.*\)"$/\1/p' "$SCRIPT_DIR/build-whisper.sh")"
    built="$(cat "$DATA_DIR/whisper-runtime/ThirdParty/whisper/SOURCE-COMMIT" 2>/dev/null || true)"
    built_cuda=0
    if [ -x "$DATA_DIR/whisper-runtime/bin/whisper-cli" ] \
        && grep -qx 'GGML_CUDA=ON' "$DATA_DIR/whisper-runtime/ThirdParty/whisper/BUILD-CONFIG" 2>/dev/null; then
        built_cuda=1
    fi
    [ "$WITH_CUDA" = keep ] && WITH_CUDA="$built_cuda"
    whisper_kind="CPU"
    [ "$WITH_CUDA" -eq 1 ] && whisper_kind="CUDA"
    if [ -x "$DATA_DIR/whisper-runtime/bin/whisper-cli" ] && [ "$built" = "$pinned" ] \
        && [ "$built_cuda" = "$WITH_CUDA" ]; then
        echo "==> whisper-cli ($whisper_kind) is already built at the pinned commit"
    else
        echo "==> Building whisper.cpp ($whisper_kind) at the pinned commit"
        VOICEHUB_INSTALL_DIR="$DATA_DIR/whisper-runtime" VOICEHUB_WHISPER_SRC="$CACHE_HOME/voicehub/whisper.cpp" \
            VOICEHUB_BUILD_JOBS="$JOBS" VOICEHUB_WHISPER_CUDA="$WITH_CUDA" "$SCRIPT_DIR/build-whisper.sh"
    fi
fi
if [ "$WITH_TTS" -eq 1 ]; then
    echo "==> Python runtime for Kokoro and Piper"
    VOICEHUB_APP_SUPPORT_DIR="$DATA_DIR" VOICEHUB_TTS_LOCK="$REPO_ROOT/requirements/linux.lock" \
        "$SCRIPT_DIR/install-tts-runtime.sh"
fi

have_user_systemd() {
    command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1
}
if [ "$WITH_SERVICE" -eq 1 ]; then
    mkdir -p "$UNIT_DIR"
    sed "s|@BINDIR@|$BIN_DIR|g" "$SCRIPT_DIR/systemd/voice-hub-server.service.in" \
        > "$UNIT_DIR/voice-hub-server.service"
    chmod 0644 "$UNIT_DIR/voice-hub-server.service"
    echo "==> Installed $UNIT_DIR/voice-hub-server.service"
    if [ "$START_SERVICE" -eq 1 ] && have_user_systemd; then
        if systemctl --user is-active --quiet voicehub.service 2>/dev/null; then
            echo "The old Python service voicehub.service is running and holds the same port." >&2
            echo "Stop it first: systemctl --user disable --now voicehub.service" >&2
            exit 1
        fi
        systemctl --user daemon-reload
        systemctl --user enable voice-hub-server.service
        systemctl --user restart voice-hub-server.service
        systemctl --user --no-pager status voice-hub-server.service || true
    elif [ "$START_SERVICE" -eq 1 ]; then
        echo "No systemd user session here; start the server by hand: $BIN_DIR/voice-hub-server"
    fi
fi

cat <<EOF

Voice Hub is installed.
  Server:   $BIN_DIR/voice-hub-server (listens on 127.0.0.1:8788 only)
  Command:  $BIN_DIR/voice-hub
  Data:     $DATA_DIR
Next:
  voice-hub models download kokoro
  voice-hub models download large-v3      (or: base, small, medium, large-v3-turbo)
  voice-hub doctor
EOF
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) echo "Add $BIN_DIR to PATH to run voice-hub by name." ;; esac
if [ "$WITH_WHISPER" -eq 1 ] && [ "$WITH_CUDA" -eq 0 ] \
    && { command -v nvcc >/dev/null 2>&1 || [ -x /usr/local/cuda/bin/nvcc ]; }; then
    echo "This machine has the NVIDIA CUDA toolkit. Whisper was built for the CPU;"
    echo "run this again with --cuda for the much faster GPU build."
fi
