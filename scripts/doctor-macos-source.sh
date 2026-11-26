#!/usr/bin/env bash
# Diagnose the documented macOS source STT prerequisites without changing state.
set -euo pipefail
[ "$(uname -s)" = Darwin ] || { echo "Voice Hub source doctor is for macOS." >&2; exit 2; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODELS_ROOT="${VOICEHUB_MODELS_ROOT:-$HOME/Library/Application Support/VoiceHub/Models}"
RUNTIME_ROOT="${VOICEHUB_WHISPER_RUNTIME_ROOT:-$HOME/Library/Application Support/VoiceHub/whisper-runtime}"
MANIFEST="${VOICEHUB_MODEL_MANIFEST:-$ROOT/scripts/model-manifest.json}"
fail=0

resolve_executable() {
  local override="$1" name="$2"; shift 2
  if [ -n "$override" ]; then printf '%s\n' "$override"; return; fi
  local from_path
  from_path="$(command -v "$name" 2>/dev/null || true)"
  if [ -n "$from_path" ] && [ -x "$from_path" ]; then printf '%s\n' "$from_path"; return; fi
  local candidate
  for candidate in "$@"; do
    if [ -x "$candidate" ]; then printf '%s\n' "$candidate"; return; fi
  done
}

WHISPER="$(resolve_executable "${VOICEHUB_WHISPER_CLI:-}" whisper-cli \
  "$RUNTIME_ROOT/bin/whisper-cli" "$RUNTIME_ROOT/bin/whisper-real" \
  /opt/homebrew/bin/whisper-cli /usr/local/bin/whisper-cli)"
if [ -n "$WHISPER" ] && "$WHISPER" --help >/dev/null 2>&1; then
  echo "OK compatible whisper-cli: $WHISPER"
  case "$WHISPER" in "$RUNTIME_ROOT"/*)
    if [ -f "$RUNTIME_ROOT/SHA256SUMS" ]; then
      python3 "$ROOT/VoiceHub/build/verify_runtime_manifest.py" verify "$RUNTIME_ROOT" || fail=1
    fi;;
  esac
else
  echo "MISSING OR INCOMPATIBLE whisper-cli"; fail=1
fi

FFMPEG="$(resolve_executable "${VOICEHUB_FFMPEG:-}" ffmpeg /opt/homebrew/bin/ffmpeg /usr/local/bin/ffmpeg)"
FFPROBE="$(resolve_executable "${VOICEHUB_FFPROBE:-}" ffprobe /opt/homebrew/bin/ffprobe /usr/local/bin/ffprobe)"
if [ -n "$FFMPEG" ] && "$FFMPEG" -version >/dev/null 2>&1; then echo "OK ffmpeg: $FFMPEG"; else echo "MISSING OR INCOMPATIBLE ffmpeg"; fail=1; fi
if [ -n "$FFPROBE" ] && "$FFPROBE" -version >/dev/null 2>&1; then echo "OK ffprobe: $FFPROBE"; else echo "MISSING OR INCOMPATIBLE ffprobe"; fail=1; fi

if python3 - "$MANIFEST" "$MODELS_ROOT" <<'PY'
from pathlib import Path
import hashlib, json, sys
manifest = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
asset = next(item for item in manifest["assets"] if item["id"] == "whisper-large-v3")
path = Path(sys.argv[2]) / asset["install"]
if not path.is_file() or path.stat().st_size != int(asset["bytes"]):
    raise SystemExit(1)
state = hashlib.sha256()
with path.open("rb") as handle:
    for block in iter(lambda: handle.read(1024 * 1024), b""):
        state.update(block)
if state.hexdigest() != asset["sha256"].lower():
    raise SystemExit(1)
print(f"OK large-v3 model: {path}")
PY
then :; else echo "MISSING OR INVALID large-v3 model"; fail=1; fi

[ "$fail" = 0 ] || {
  echo "Run scripts/bootstrap-models.sh --stt and install or build the missing runtime; doctor made no changes." >&2
  exit 1
}
echo "Voice Hub macOS source STT prerequisites are ready."
