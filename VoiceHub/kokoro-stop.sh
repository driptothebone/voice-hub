#!/bin/bash
# Signal only the active caller in this user's private playback directory.
set -euo pipefail
PLAYBACK="${VOICEHUB_PLAYBACK_DIR:-$(getconf DARWIN_USER_TEMP_DIR)voicehub-playback}"
[ -d "$PLAYBACK" ] && [ ! -L "$PLAYBACK" ] && [ -O "$PLAYBACK" ] || exit 0
if [ -f "$PLAYBACK/lock/pid" ] && [ ! -L "$PLAYBACK/lock/pid" ]; then
    read -r pid < "$PLAYBACK/lock/pid"
    case "$pid" in ''|*[!0-9]*) exit 1;; esac
    kill -TERM "$pid" 2>/dev/null || true
fi
