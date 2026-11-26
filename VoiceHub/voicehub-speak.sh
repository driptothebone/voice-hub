#!/bin/bash
# Speak text read from stdin. All writable state is private to this user.
# Args: [$1=configpath] [$2=voice-name-override] [$3=speed 0.5 to 2.0]
# (passed through to kokoro-synth.sh; absent arguments keep the configured
# voice and normal speed).
set -euo pipefail
umask 077
export PYTHONDONTWRITEBYTECODE=1
# Lower the file-size limit to 256 MiB, never raise it. Inside the app the
# helper supervisor already set a lower hard limit (128 MiB); raising past it
# fails with EPERM and, under `set -e`, killed every Speak with status 1
# before Kokoro ran (owner report 2026-11-10, broken since 1.6.29).
cur="$(ulimit -f)"
if [ "$cur" = unlimited ] || [ "$cur" -gt 262144 ]; then ulimit -f 262144; fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLAYBACK="${VOICEHUB_PLAYBACK_DIR:-$(getconf DARWIN_USER_TEMP_DIR)voicehub-playback}"
# mkdir is atomic; reject a substituted symlink or foreign-owned directory.
mkdir -m 700 "$PLAYBACK" 2>/dev/null || true
[ -d "$PLAYBACK" ] && [ ! -L "$PLAYBACK" ] && [ -O "$PLAYBACK" ] || exit 1
chmod 700 "$PLAYBACK"
# Keep the lock through synthesis AND playback. A contender cannot delete the
# current caller's files or state, and every normal/signal exit releases it.
# A SIGKILL (supervisor timeout, crash, force quit) skips the trap and leaves
# the lock behind; without reclaiming it every later Speak is refused while
# the app shows "Generating" forever. Reclaim only a lock whose recorded owner
# is gone, or one that never recorded an owner and is older than a few seconds.
lock_is_stale() {
    local lock="$PLAYBACK/lock" pid=""
    [ -d "$lock" ] && [ ! -L "$lock" ] && [ -O "$lock" ] || return 1
    if [ -f "$lock/pid" ] && [ ! -L "$lock/pid" ]; then
        read -r pid < "$lock/pid" || true
        case "$pid" in ''|*[!0-9]*) ;; *)
            # A live owner keeps the lock unless that PID is now another program.
            if kill -0 "$pid" 2>/dev/null; then
                ps -p "$pid" -o command= 2>/dev/null | grep -q 'voicehub-speak' && return 1
            fi
            return 0;;
        esac
    fi
    # No (valid) owner yet: a contender may be between mkdir and writing pid.
    [ $(( $(date +%s) - $(stat -f %m "$lock") )) -ge 5 ]
}
if ! mkdir -m 700 "$PLAYBACK/lock" 2>/dev/null; then
    lock_is_stale || exit 75
    rm -f "$PLAYBACK/lock/pid" "$PLAYBACK/state" "$PLAYBACK/current.wav" "$PLAYBACK/mpv.sock"
    rm -rf "$PLAYBACK"/job.*
    rmdir "$PLAYBACK/lock" 2>/dev/null || exit 75
    mkdir -m 700 "$PLAYBACK/lock" 2>/dev/null || exit 75
fi
JOB=""
CHILD=""
cleanup() {
    if [ -n "$CHILD" ]; then kill -TERM "$CHILD" 2>/dev/null || true; kill -CONT "$CHILD" 2>/dev/null || true; kill -KILL "$CHILD" 2>/dev/null || true; wait "$CHILD" 2>/dev/null || true; fi
    rm -f "$PLAYBACK/state" "$PLAYBACK/current.wav" "$PLAYBACK/mpv.sock" "$PLAYBACK/lock/pid"
    [ -z "$JOB" ] || rm -rf "$JOB"
    rmdir "$PLAYBACK/lock" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
printf '%s\n' "$$" > "$PLAYBACK/lock/pid"
JOB="$(mktemp -d "$PLAYBACK/job.XXXXXXXX")"
TEXTFILE="$JOB/input.txt"
WAVFILE="$JOB/kokoro-tts-output.wav"
# Bound stdin before running inference. The app applies the same text limit.
dd bs=1 count=128001 of="$TEXTFILE" 2>/dev/null
[ "$(stat -f %z "$TEXTFILE")" -le 128000 ] || exit 1
: > "$WAVFILE"
chmod 600 "$TEXTFILE" "$WAVFILE"
"$ROOT/kokoro-synth.sh" "$TEXTFILE" "$WAVFILE" "${1:-}" "${2:-}" "${3:-}" &
CHILD=$!
wait "$CHILD"
CHILD=""
rm -f "$TEXTFILE"
ln -s "$WAVFILE" "$PLAYBACK/current.wav"
printf 'playing\n' > "$PLAYBACK/state"
if [ -n "${VOICEHUB_HOME:-}" ]; then
    /usr/bin/afplay "$WAVFILE" &
else
    MPV_BIN="${VOICEHUB_MPV:-$(command -v mpv || true)}"
    [ -x "$MPV_BIN" ] || exit 1
    "$MPV_BIN" --no-video --no-terminal --input-ipc-server="$PLAYBACK/mpv.sock" "$WAVFILE" &
fi
CHILD=$!
wait "$CHILD"
CHILD=""
