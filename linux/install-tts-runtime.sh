#!/usr/bin/env bash
# Creates the Python runtime that voice-hub-server uses for Kokoro and Piper on
# Linux: a virtual environment at <models>/kokoro/runtime/venv (where
# VoiceHub/kokoro-synth.sh looks for it), installed only from the hash-pinned
# requirements/linux.lock (wheels only, no source builds). Piper runs from the
# same environment as `python -m piper`.
#
# usage: linux/install-tts-runtime.sh [--models-root DIR] [--python PYTHON] [--force]
#   --models-root  default: $VOICEHUB_MODELS_ROOT, else <data>/Models where <data>
#                  is $VOICEHUB_APP_SUPPORT_DIR, $XDG_DATA_HOME/voicehub or
#                  ~/.local/share/voicehub (the same rule as voice-hub-server)
#   --python       Python 3.12 or 3.13 for the environment (default: found on PATH)
#   --force        rebuild the environment even when it already works
# Model files are separate: voice-hub models download kokoro (or piper).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCK="${VOICEHUB_TTS_LOCK:-$SCRIPT_DIR/../requirements/linux.lock}"
[ -f "$LOCK" ] || LOCK="$SCRIPT_DIR/linux.lock"   # installed copy (<prefix>/share/voice-hub)

if [ -n "${VOICEHUB_APP_SUPPORT_DIR:-}" ]; then
    DATA_DIR="$VOICEHUB_APP_SUPPORT_DIR"
elif [ -n "${XDG_DATA_HOME:-}" ] && [ "${XDG_DATA_HOME#/}" != "$XDG_DATA_HOME" ]; then
    DATA_DIR="$XDG_DATA_HOME/voicehub"
else
    DATA_DIR="$HOME/.local/share/voicehub"
fi
MODELS_ROOT="${VOICEHUB_MODELS_ROOT:-$DATA_DIR/Models}"
PYTHON=""
FORCE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --models-root) MODELS_ROOT="$2"; shift 2 ;;
        --python) PYTHON="$2"; shift 2 ;;
        --force) FORCE=1; shift ;;
        -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

if [ "$(uname -s)" != "Linux" ]; then
    echo "install-tts-runtime.sh is for Linux; the macOS app carries its own runtime." >&2
    exit 1
fi
[ -f "$LOCK" ] || { echo "missing requirements lock: $LOCK" >&2; exit 1; }
# kokoro-onnx 0.5.0 supports Python 3.10-3.13 and the lock is compiled for
# 3.12+, so the venv needs 3.12 or 3.13. Without --python, the first
# suitable one of python3, python3.13, python3.12 on PATH (then /usr/bin) is used.
suitable() {
    command -v "$1" >/dev/null 2>&1 \
        && "$1" -c 'import sys; sys.exit(0 if (3, 12) <= sys.version_info[:2] <= (3, 13) else 1)' 2>/dev/null
}
if [ -z "$PYTHON" ]; then
    for candidate in python3 python3.13 python3.12 /usr/bin/python3 /usr/bin/python3.13 /usr/bin/python3.12; do
        if suitable "$candidate"; then PYTHON="$candidate"; break; fi
    done
    [ -n "$PYTHON" ] || { echo "Kokoro/Piper need Python 3.12 or 3.13 with venv (Debian/Ubuntu: sudo apt install python3 python3-venv)" >&2; exit 1; }
elif ! suitable "$PYTHON"; then
    echo "Kokoro/Piper need Python 3.12 or 3.13; $PYTHON is not one" >&2
    exit 1
fi

RUNTIME="$MODELS_ROOT/kokoro/runtime"
VENV="$RUNTIME/venv"
check() {
    [ -x "$VENV/bin/python3" ] && "$VENV/bin/python3" -I -B -c \
        'import kokoro_onnx, onnxruntime, soundfile, espeakng_loader, piper' >/dev/null 2>&1
}
if [ "$FORCE" -eq 0 ] && check; then
    echo "TTS runtime already installed: $VENV"
    exit 0
fi

mkdir -p "$RUNTIME"
# A venv records its own path, so it is built in place. Voice Hub treats an
# executable venv/bin/python3 as "runtime present", so a failed install
# removes the half-built environment instead of leaving it behind.
rm -rf "$VENV"
trap 'check || rm -rf "$VENV"' EXIT
if ! "$PYTHON" -m venv "$VENV"; then
    echo "could not create a virtual environment (Debian/Ubuntu: sudo apt install python3-venv)" >&2
    exit 1
fi
PYTHONDONTWRITEBYTECODE=1 "$VENV/bin/python3" -m pip install --quiet --disable-pip-version-check \
    --require-hashes --only-binary=:all: --no-deps -r "$LOCK"
check || { echo "TTS runtime installed but its packages do not import" >&2; exit 1; }
echo "installed TTS runtime: $VENV ($("$VENV/bin/python3" -c 'import platform; print(platform.python_version(), platform.machine())'))"
