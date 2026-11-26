#!/bin/bash
# Whisper wrapper — applies a silence guard, VAD tuning, and anti-loop cleanup.
# It works in a bundled runtime or the external source runtime built by
# scripts/build-whisper-macos.sh.
export PYTHONDONTWRITEBYTECODE=1

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${VOICEHUB_HOME:-$(cd "$HERE/.." && pwd)}"
REAL_WHISPER="$HERE/whisper-real"
RUNTIME_LIB="$ROOT/lib"
# VoiceCore uses the same wrapper for a system or separately built decoder.
# The private prefix is set by the launcher, never by API/request arguments.
if [[ "${1:-}" == --voicehub-decoder ]]; then
    REAL_WHISPER="${2:-}"
    [[ "$REAL_WHISPER" == /* && -x "$REAL_WHISPER" ]] || exit 127
    shift 2
    RUNTIME_LIB=""
    # A relocated macOS source runtime still needs its sibling libraries.
    if [[ "$REAL_WHISPER" == */bin/whisper-real ]]; then
        ROOT="${REAL_WHISPER%/bin/whisper-real}"
        RUNTIME_LIB="$ROOT/lib"
    fi
fi

VAD_MODEL="$ROOT/models/whisper/ggml-silero-vad.bin"
PYBIN="$ROOT/python/bin/python3"
[ -x "$PYBIN" ] || PYBIN="$(command -v python3)"
FFMPEG="${VOICEHUB_FFMPEG:-$ROOT/bin/ffmpeg}"
[ -x "$FFMPEG" ] || FFMPEG="$(command -v ffmpeg)"

# A retry chunk has no timestamp-based cleanup and should decode the full
# pause-bounded audio without VAD. Replace the shell so the supervisor owns
# and reaps the decoder itself, even when it needs SIGKILL. VoiceCore applies
# the usual untimed whitespace normalization to the returned stdout.
SPECULATIVE=0
if [[ "${1:-}" == --voicehub-retry-chunk ]]; then
    SPECULATIVE=1
    shift
fi

# VoiceCore opts into timestamped decoding for short standalone clips. Keep
# the established no-timestamps decode for longer inputs: timestamp tokens
# change Whisper's long-window recognition, not just its output presentation.
TIMED_AUDIO=""
if [[ "${1:-}" == --voicehub-segment-timing ]]; then
    REQUEST_TIMING=1
    shift
else
    REQUEST_TIMING=0
fi

# whisper.cpp can emit a plausible token (commonly "you") for completely silent
# audio. Long-form chunking then multiplies that into one token per chunk. Reject
# only an effectively silent waveform before decoding; fail open if ffmpeg cannot
# measure it. -70 dBFS is deliberately conservative: a real sample attenuated to
# -58.3 dBFS remained fully intelligible in the large-v3 regression test.
SILENCE_DBFS_THRESHOLD=-70.0
SILENCE_CHECK='
import re

def below_threshold(stats, field, threshold):
    levels = re.findall(rf"{field}:\s*(-?(?:inf|\d+(?:\.\d+)?))\s*dB", stats, re.I)
    return bool(levels) and float(levels[-1]) <= threshold
'
AUDIO_FILES=()
EXPECT_AUDIO_FILE=0
FORWARD_ARGS=()
for ARG in "$@"; do
    case "$ARG" in
        --file=*)
            FORWARD_ARGS+=(--file "${ARG#--file=}")
            ;;
        *) FORWARD_ARGS+=("$ARG") ;;
    esac
done
for ARG in "${FORWARD_ARGS[@]}"; do
    if [[ $EXPECT_AUDIO_FILE -eq 1 ]]; then
        AUDIO_FILES+=("$ARG")
        EXPECT_AUDIO_FILE=0
        continue
    fi
    case "$ARG" in
        -f|--file) EXPECT_AUDIO_FILE=1 ;;
    esac
done

is_effectively_silent() {
    local audio_file="$1"
    [[ -n "$audio_file" && -r "$audio_file" && -x "$FFMPEG" ]] || return 1
    local stats
    stats=$("$FFMPEG" -hide_banner -nostdin -protocol_whitelist file -format_whitelist wav -i "$audio_file" \
        -af volumedetect -f null - 2>&1) || return 1
    printf '%s\n' "$stats" | "$PYBIN" -I -B -c "$SILENCE_CHECK"'
import sys
raise SystemExit(not below_threshold(sys.stdin.read(), "mean_volume", float(sys.argv[1])))
' "$SILENCE_DBFS_THRESHOLD"
}

all_inputs_effectively_silent() {
    [[ ${#AUDIO_FILES[@]} -gt 0 ]] || return 1
    local audio_file
    for audio_file in "${AUDIO_FILES[@]}"; do
        is_effectively_silent "$audio_file" || return 1
    done
}

if all_inputs_effectively_silent; then
    exit 0
fi

# For the app's single-file, plain-text request, use decoder segment timing
# internally. Strip the timing before returning text. Multiple inputs do not
# have an unambiguous mapping from a timestamp back to a file.
if [[ $REQUEST_TIMING -eq 1 && ${#AUDIO_FILES[@]} -eq 1 ]]; then
    DECODE_ARGS=()
    for ARG in "${FORWARD_ARGS[@]}"; do
        case "$ARG" in
            -nt|--no-timestamps) TIMED_AUDIO="${AUDIO_FILES[0]}" ;;
            *) DECODE_ARGS+=("$ARG") ;;
        esac
    done
    FORWARD_ARGS=("${DECODE_ARGS[@]}")
fi

# ggml 0.15 dlopens its backend plugins (CPU/Metal/BLAS) from the CURRENT WORKING
# directory. cd into the lib dir (where they're vendored) so they load with no
# Homebrew. All file/model args below are absolute, so cwd is otherwise safe.
[[ -n "$RUNTIME_LIB" && -d "$RUNTIME_LIB" ]] && cd "$RUNTIME_LIB"

ANTI_LOOP=(-mc 224 -et 2.0 -lpt -0.5)
VAD_TUNE=(-vt 0.35 -vp 200 -vsd 500 -vspd 100 -vmsd 30)
if [[ $SPECULATIVE -eq 1 ]]; then
    exec "$REAL_WHISPER" "${FORWARD_ARGS[@]}" "${ANTI_LOOP[@]}"
fi

USED_VAD=0
USE_VAD=1
[[ -f "$VAD_MODEL" ]] || USE_VAD=0
# The silero VAD path can segfault (exit 139, zero output) on some embedded
# ggml 0.15 backends — so on the packaged bundle (VOICEHUB_HOME set) skip VAD
# entirely. The no-VAD path transcribes correctly, and Services.transcribe does
# the long-form chunking independently, so VAD is not needed for correctness.
[[ -n "$VOICEHUB_HOME" ]] && USE_VAD=0
# STT tail drop (2026-09-25): the tuned VAD path also LOSES speech. On a 78 s
# message with a ~1.8 s pause it dropped the last ~20 s and invented an ending
# ("I'm just asking you to do it."), reproducibly; the no-VAD path returned the
# full text at the same latency. VAD is therefore opt-in everywhere
# (VOICEHUB_WHISPER_VAD=1), not just in the bundle. Long-form chunking in
# Services.transcribe does not depend on it.
[[ "${VOICEHUB_WHISPER_VAD:-0}" == "1" ]] || USE_VAD=0

if [[ $USE_VAD -eq 1 ]]; then
    USED_VAD=1
    CMD=("$REAL_WHISPER" "${FORWARD_ARGS[@]}" --vad -vm "$VAD_MODEL" "${VAD_TUNE[@]}" "${ANTI_LOOP[@]}")
else
    CMD=("$REAL_WHISPER" "${FORWARD_ARGS[@]}" "${ANTI_LOOP[@]}")
fi

OUTPUT=$("${CMD[@]}")
EXIT_CODE=$?

# Retry without VAD if the VAD path produced no text OR failed for any reason.
# Retry on both empty output and non-zero exit (a SIGSEGV is 139, not 0,
# so the old empty-and-clean-only check let a VAD crash return nothing).
if [[ $USED_VAD -eq 1 && ( -z "$OUTPUT" || $EXIT_CODE -ne 0 ) ]]; then
    CMD=("$REAL_WHISPER" "${FORWARD_ARGS[@]}" "${ANTI_LOOP[@]}")
    OUTPUT=$("${CMD[@]}")
    EXIT_CODE=$?
fi

# Keep the whole decode for the Swift retry selector, except for adjacent
# short segments proved to be duplicates in silent audio. Never infer a
# hallucination from words alone (many repeats are intentional).
if [[ -n "$OUTPUT" && $EXIT_CODE -eq 0 ]]; then
    printf '%s\n' "$OUTPUT" | "$PYBIN" -I -B -c "$SILENCE_CHECK"'
import subprocess
import sys

ffmpeg, audio, threshold = sys.argv[1:]
text = sys.stdin.read().strip()
if audio:
    stamp = r"(\d{2}:\d{2}:\d{2}\.\d{3})"
    line_pattern = re.compile(rf"^\[{stamp} --> {stamp}\]  (.*)$")
    lines = [line for line in text.split("\n") if line.strip()]
    segments = [line_pattern.fullmatch(line) for line in lines]
    previous = None
    pieces = []
    probes_left = 12

    def seconds(stamp):
        h, m, s = map(float, stamp.split(":"))
        return h * 3600 + m * 60 + s

    def silent(start, end):
        if not ffmpeg or end <= start:
            return False
        try:
            probe = subprocess.run(
                [ffmpeg, "-hide_banner", "-nostdin", "-protocol_whitelist", "file",
                 "-format_whitelist", "wav", "-ss", f"{start:.3f}", "-t", f"{end-start:.3f}",
                 "-i", audio, "-af", "volumedetect", "-f", "null", "-"],
                stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=1,
            )
        except (OSError, subprocess.TimeoutExpired):
            return False
        # Use peak, not mean, to avoid deleting a short speech burst in a
        # mostly quiet window. If timing/measurement is unavailable, keep it.
        return probe.returncode == 0 and below_threshold(probe.stderr, "max_volume", float(threshold))

    for line, segment in zip(lines, segments):
        if segment is None:
            previous = None
            pieces.append(line)
            continue
        start, end, words = segment.groups()
        key = words.strip().casefold()
        if key == previous and 1 <= len(key.split()) <= 12 and probes_left:
            probes_left -= 1
            if silent(seconds(start), seconds(end)):
                continue
        pieces.append(words)
        previous = key
    # whisper.cpp prints a leading space in each ordinary segment; removing
    # just the fixed timestamp prefix reproduces its no-timestamps output.
    if any(segments):
        text = "".join(pieces).strip()
# Keep the established sentence whitespace normalization, not text-only dedup.
print(" ".join(re.split(r"(?<=[.!?])\s+", text)))
' "$FFMPEG" "$TIMED_AUDIO" "$SILENCE_DBFS_THRESHOLD"
else
    printf '%s\n' "$OUTPUT"
fi

exit $EXIT_CODE
