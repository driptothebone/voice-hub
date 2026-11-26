#!/bin/bash
# VoiceHub - Synthesize Kokoro TTS to a WAV file (NO playback).
# Used by Voice Hub's network server (/tts) to serve audio to local clients.
# Args: $1=textfile  $2=outwav  $3=configpath  [$4=voice-name-override]
#       [$5=speed: 0.5 to 2.0, default 1.0; out of range is clamped, anything
#        that is not a number means 1.0. Only the app's own read-aloud passes it.]
#
# This is voicehub-speak.sh's synthesis half with the mpv playback removed, so
# the TTS output (voice mapping, text cleaning, quality) stays byte-identical to
# local Speak. Keep the Python block in sync with voicehub-speak.sh.
#
# The Kokoro weights always come from the models folder (VOICEHUB_MODELS_ROOT,
# which the app passes); no model ships inside the app. When VOICEHUB_HOME is
# set (packaged .app) Python comes from the bundle; otherwise from the models
# folder's Kokoro venv.

# The embedded interpreter lives inside a signed app bundle. Never create new
# __pycache__ files there, including when this helper is invoked directly.
export PYTHONDONTWRITEBYTECODE=1
umask 077
# File growth is bounded even when invoked outside the app.
# Lower the file-size limit to 256 MiB, never raise it. Inside the app the
# helper supervisor already set a lower hard limit (128 MiB); raising past it
# fails with EPERM and, under `set -e`, killed every Speak with status 1
# before Kokoro ran (owner report 2026-11-10, broken since 1.6.29).
cur="$(ulimit -f)"
if [ "$cur" = unlimited ] || [ "$cur" -gt 262144 ]; then ulimit -f 262144; fi

TEXTFILE="$1"
OUTWAV="$2"
CONFIG="$3"
VOICE_OVERRIDE="${4:-}"
SPEED="${5:-}"
# THE canonical voice catalog ships as a sibling of this script (repo working
# copy in dev, VoiceHub_HOME/scripts in the packaged app), so it is found the
# same way in both without any path plumbing. Resolve before the cd below.
CATALOG="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/kokoro-voices.json"

MODELS_ROOT="${VOICEHUB_MODELS_ROOT:-$HOME/Library/Application Support/VoiceHub/Models}"
KOKORO_ROOT="$MODELS_ROOT/kokoro"
if [ -n "$VOICEHUB_HOME" ]; then
    KOKORO_DIR="$VOICEHUB_HOME"
    PY="$VOICEHUB_HOME/python/bin/python3"
else
    KOKORO_DIR="$KOKORO_ROOT/runtime"
    PY=""
fi
KOKORO_MODEL="${VOICEHUB_KOKORO_MODEL:-$KOKORO_ROOT/kokoro-v1.0.onnx}"
KOKORO_VOICES="${VOICEHUB_KOKORO_VOICES:-$KOKORO_ROOT/voices-v1.0.bin}"

[ -z "$TEXTFILE" ] || [ ! -f "$TEXTFILE" ] && exit 1
[ -z "$OUTWAV" ] && exit 1

cd "$KOKORO_DIR" || exit 1
if [ -n "$PY" ] && [ -x "$PY" ]; then
    RUN=("$PY")
else
    source venv/bin/activate
    RUN=(python3)
fi

"${RUN[@]}" -I -B - "$TEXTFILE" "$OUTWAV" "$CONFIG" "$VOICE_OVERRIDE" "$CATALOG" "$KOKORO_MODEL" "$KOKORO_VOICES" "$SPEED" << 'PYEOF'
import json, math, os, re, shutil, sys
import soundfile as sf
from kokoro_onnx import Kokoro

# --- kokoro_onnx off-by-one guard (Voice Hub) --------------------------------
# When a phoneme batch lands on the MAX_PHONEME_LENGTH boundary, the library
# truncates the tokens to that length and then indexes the per-length style
# vector as voice[len(tokens)] — but that style array only has MAX entries
# (0..MAX-1), so the boundary case reads one past the end and raises IndexError,
# killing synthesis for certain inputs (deterministic per-text, NOT correlated
# with length). Pre-truncate each batch's phonemes to one below the style
# array's own length so the index can never go out of bounds. Adapts to any
# voice array size; only ever drops a single phoneme from an already-overlong
# batch the library was going to truncate anyway. Keep in sync w/ voicehub-speak.sh.
try:
    import kokoro_onnx as _kokoro_onnx
    _orig_create_audio = _kokoro_onnx.Kokoro._create_audio
    def _safe_create_audio(self, phonemes, voice, speed):
        try:
            phonemes = phonemes[: max(0, int(voice.shape[0]) - 1)]
        except Exception:
            pass
        return _orig_create_audio(self, phonemes, voice, speed)
    _kokoro_onnx.Kokoro._create_audio = _safe_create_audio
except Exception:
    pass  # if the lib's internals changed, leave synthesis exactly as-is
# -----------------------------------------------------------------------------

with open(sys.argv[1], encoding="utf-8", errors="replace") as f:
    text = f.read(32001)
if len(text) > 32000:
    raise SystemExit("speech text too long")
outfile = sys.argv[2]
config_path = sys.argv[3]
voice_override = sys.argv[4] if len(sys.argv) > 4 else ""


def parse_speed(raw):
    # Read-aloud speed from Voice Hub's Speed setting. Kokoro accepts 0.5-2.0;
    # clamp into that range, and treat anything that is not a finite number
    # (missing, empty, garbage, nan, inf) as normal speed.
    try:
        value = float(raw)
    except (TypeError, ValueError):
        return 1.0
    if not math.isfinite(value):
        return 1.0
    return min(2.0, max(0.5, value))


speed = parse_speed(sys.argv[8] if len(sys.argv) > 8 else "")

text = text.replace("→", ":").replace("←", ":").replace("—", ", ").replace("�", "")
text = re.sub(r'\*\*(.+?)\*\*', r'\1', text)
text = re.sub(r'\*(.+?)\*', r'\1', text)
text = re.sub(r'`([^`]+)`', r'\1', text)
text = re.sub(r'^#{1,6}\s+', '', text, flags=re.MULTILINE)
text = re.sub(r'^\s*[-*]\s+', '. ', text, flags=re.MULTILINE)
text = re.sub(r'^\s*\d+\.\s+', '. ', text, flags=re.MULTILINE)
text = re.sub(r'^---+$', '. ', text, flags=re.MULTILINE)
text = re.sub(r'\n\s*\n+', '. ', text)
text = text.replace('\n', ' ')
text = re.sub(r' {2,}', ' ', text)
text = re.sub(r'\.(\s*\.)+', '.', text)
text = re.sub(r'\s+([.,;:!?])', r'\1', text)
text = text.strip()

# ── Voice resolution (canonical catalog) ─────────────────────────────────────
# kokoro-voices.json — a sibling of this script — is THE mapping table. The
# Swift picker, GET /voices, POST /tts and this script all read that one file,
# so a friendly name can never mean two different things. Resolution is STRICT:
# an explicitly requested voice resolves to itself or fails loudly. The old
# `VOICES.get(name, VOICES["River"])` silently substituted River for any name it
# didn't know, so a profile configured for an unmapped voice spoke as the wrong
# person with no error anywhere in the stack. Never reintroduce a fallback here.
catalog_path = sys.argv[5] if len(sys.argv) > 5 else ""
_PREFIX_LANG = {"a": "en-us", "b": "en-gb", "e": "es", "f": "fr-fr",
                "i": "it", "p": "pt-br", "h": "hi", "j": "ja", "z": "cmn"}

try:
    with open(catalog_path, encoding="utf-8") as _f:
        _catalog = json.load(_f)
    CATALOG = _catalog.get("voices", [])
    CATALOG_DEFAULT = _catalog.get("default", "River")
except Exception:
    CATALOG, CATALOG_DEFAULT = [], "River"


def _die(msg):
    sys.stderr.write("voice error: %s\n" % msg)
    sys.exit(3)


def resolve_voice(wanted):
    key = (wanted or "").strip().lower() or CATALOG_DEFAULT.strip().lower()
    for entry in CATALOG:
        if key in (entry.get("name", "").lower(), entry.get("id", "").lower()):
            if not entry.get("served", False):
                _die("%r is not served by this build: %s" %
                     (wanted, entry.get("unavailableReason", "unsupported language")))
            return {"id": entry["id"], "lang": entry.get("lang", "en-us")}
    if not CATALOG:
        # Catalog unreadable. The network server resolves to a raw archive id
        # before calling us, so honor a well-formed raw id rather than failing
        # the whole request; a friendly name is unresolvable without the file.
        if re.match(r"^[a-z]{2}_[a-z]+$", key):
            return {"id": key, "lang": _PREFIX_LANG.get(key[0], "en-us")}
        _die("voice catalog unreadable at %r and %r is not a raw voice id" %
             (catalog_path, wanted))
    _die("unknown voice %r; available: %s" %
         (wanted, ", ".join(e["name"] for e in CATALOG if e.get("served"))))

voice_name = ""
if os.path.exists(config_path):
    try:
        with open(config_path) as f:
            voice_name = json.load(f).get("voice", "") or ""
    except Exception:
        voice_name = ""
if voice_override:
    voice_name = voice_override

voice = resolve_voice(voice_name)

# espeak-ng (C lib) mishandles SPACES in its data path and silently falls back to
# a compiled-in default that doesn't exist (the app lives in "/Applications/my
# apps/..."). If the espeak data path has a space, copy it once to a space-free
# cache and point kokoro_onnx at it via EspeakConfig. No-op on dev (no space).
kwargs = {}
try:
    import espeakng_loader
    _data = espeakng_loader.get_data_path()
    if " " in _data:
        _root = os.path.expanduser("~/.cache/voicehub")
        if " " in _root:
            _root = "/tmp/voicehub"
        _dst = os.path.join(_root, "espeak-ng-data")
        # Concurrency-safe first run: the server may synthesize two Kokoro jobs at
        # once (kokoro cap = 2). Copy to a unique temp dir then atomically rename
        # into place, so two cold starts can't half-write the same files.
        if not os.path.exists(os.path.join(_dst, "phontab")):
            os.makedirs(_root, exist_ok=True)
            _tmp = "%s.tmp.%d" % (_dst, os.getpid())
            shutil.rmtree(_tmp, ignore_errors=True)
            shutil.copytree(_data, _tmp, dirs_exist_ok=True)
            try:
                os.rename(_tmp, _dst)            # atomic if _dst is still absent
            except OSError:
                shutil.rmtree(_tmp, ignore_errors=True)  # another job won the race
        from kokoro_onnx.config import EspeakConfig
        kwargs["espeak_config"] = EspeakConfig(
            lib_path=espeakng_loader.get_library_path(), data_path=_dst)
except Exception:
    pass

kokoro = Kokoro(sys.argv[6], sys.argv[7], **kwargs)
samples, sample_rate = kokoro.create(text, voice=voice["id"], speed=speed, lang=voice["lang"])
if len(samples) / sample_rate > 3600:
    raise SystemExit("speech output too long")
sf.write(outfile, samples, sample_rate)
PYEOF

[ -f "$OUTWAV" ] || exit 1
exit 0
