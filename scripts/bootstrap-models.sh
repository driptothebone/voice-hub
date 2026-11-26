#!/usr/bin/env bash
# Download only explicitly selected, hash-verified speech assets.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="${VOICEHUB_MODEL_MANIFEST:-$ROOT/scripts/model-manifest.json}"
MODELS_ROOT="${VOICEHUB_MODELS_ROOT:-$HOME/Library/Application Support/VoiceHub/Models}"
exec python3 "$ROOT/scripts/model_bootstrap.py" --manifest "$MANIFEST" --models-root "$MODELS_ROOT" "$@"
