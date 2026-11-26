#!/usr/bin/env bash
# Package a public, self-signed Voice Hub candidate. It never installs or
# notarizes anything. The DMG contains the app, Applications link and all notices.
set -euo pipefail

# Disk-headroom floor; no cleanup daemon or implicit deletion.
python3 "$(dirname "$0")/../scripts/bounded_build.py" guard --repo "$(dirname "$0")"
cd "$(dirname "$0")"
APP="${VOICEHUB_PACKAGE_APP:-dist/Voice Hub.app}"
SOURCE_ROOT="$(cd .. && pwd)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || true)"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist" 2>/dev/null || true)"
[ -d "$APP" ] || { echo "Missing $APP — run ./build.sh first." >&2; exit 1; }
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+)*$ && "$BUILD" =~ ^[0-9]+(\.[0-9]+)*$ ]] || {
  echo "Missing or invalid app version metadata." >&2; exit 1;
}
DMG="${VOICEHUB_PACKAGE_OUTPUT_DIR:-dist}/Voice-Hub-${VERSION}-${BUILD}-arm64.dmg"
# Explicit staged distribution outputs must never overwrite another candidate.
if [ -n "${VOICEHUB_PACKAGE_OUTPUT_DIR:-}" ]; then
  [ ! -e "$DMG" ] && [ ! -L "$DMG" ] || { echo "Existing staged DMG refused." >&2; exit 1; }
  mkdir -p "$VOICEHUB_PACKAGE_OUTPUT_DIR"
fi
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/voice-hub-dmg.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT

[ "$(uname -m)" = arm64 ] || { echo "this first candidate is arm64-only" >&2; exit 1; }
RUNTIME="$APP/Contents/Resources/VoiceHub_HOME"
REQUIRED_PATHS=(
  "$APP/Contents/MacOS/VoiceApp"
  "$APP/Contents/PlugIns/VoiceWidget.appex"
  "$RUNTIME/python/bin/python3"
  "$RUNTIME/bin/ffmpeg"
  "$RUNTIME/bin/ffprobe"
  "$RUNTIME/bin/whisper"
  "$RUNTIME/bin/whisper-real"
  "$RUNTIME/ThirdParty/model-manifest.json"
  "$RUNTIME/SHA256SUMS"
)
for required in "${REQUIRED_PATHS[@]}"; do
  [ -e "$required" ] || { echo "refusing incomplete app: missing $required" >&2; exit 1; }
done
# No model ships in the app: Whisper and Kokoro are downloaded from Settings →
# Models and verified against the pinned manifest. Refuse any model folder or
# weight file (Kokoro model/voices, Whisper ggml) anywhere in the app. (Generic
# *.onnx is not matched: onnxruntime's own package carries tiny sample graphs.)
[ ! -e "$RUNTIME/models" ] || { echo "refusing app with bundled models: $RUNTIME/models (every model is an in-app download)" >&2; exit 1; }
BUNDLED_WEIGHTS="$(find "$APP" -type f \( -name 'kokoro-*.onnx' -o -name 'voices-*.bin' -o -name 'ggml-*.bin' \) -print -quit)"
[ -z "$BUNDLED_WEIGHTS" ] || { echo "refusing app with a bundled model file: $BUNDLED_WEIGHTS" >&2; exit 1; }
python3 build/verify_runtime_manifest.py verify "$RUNTIME"
python3 build/verify_macos_deployment_target.py --maximum 14.0 "$APP"
/usr/bin/codesign --verify --strict --verbose=2 "$APP"

# APFS clone-copy avoids a second multi-gigabyte physical runtime during staging.
cp -cR "$APP" "$STAGING/Voice Hub.app"
ln -s /Applications "$STAGING/Applications"
cp "$SOURCE_ROOT/LICENSE" "$STAGING/LICENSE"
cp "$SOURCE_ROOT/THIRD-PARTY-NOTICES.md" "$STAGING/THIRD-PARTY-NOTICES.md"
cp "$SOURCE_ROOT/licenses/GPL-3.0.txt" "$STAGING/GPL-3.0.txt"
cp "$SOURCE_ROOT/licenses/LGPL-2.1.txt" "$STAGING/LGPL-2.1.txt"
cp "$SOURCE_ROOT/docs/CORRESPONDING-SOURCE.md" "$STAGING/SOURCE-OFFER.txt"
# The public guide has no release pin. Use this image's exact name in its copy.
sed "s/^   dmg=''$/   dmg='${DMG##*/}'/" "$SOURCE_ROOT/docs/INSTALL.md" > "$STAGING/INSTALL.txt"
grep -Fxq "   dmg='${DMG##*/}'" "$STAGING/INSTALL.txt" || {
  echo "Install guide filename placeholder missing." >&2; exit 1;
}
# Preserve paths referenced by LICENSE and THIRD-PARTY-NOTICES.md as well as
# the convenient root-level copies used by Finder readers.
mkdir -p "$STAGING/docs" "$STAGING/licenses"
cp "$SOURCE_ROOT/docs/CORRESPONDING-SOURCE.md" "$STAGING/docs/CORRESPONDING-SOURCE.md"
cp -R "$SOURCE_ROOT/licenses/." "$STAGING/licenses/"

# If a future runtime redistributes GPL/LGPL code, the caller must supply exact,
# checksum-verified corresponding source before a DMG is made.
if [ -d "$APP/Contents/Resources/VoiceHub_HOME" ]; then
  : "${VOICEHUB_CORRESPONDING_SOURCE:?set VOICEHUB_CORRESPONDING_SOURCE to exact corresponding-source material}"
  [ -f "$VOICEHUB_CORRESPONDING_SOURCE/SHA256SUMS" ] || { echo "missing corresponding-source SHA256SUMS" >&2; exit 1; }
  (cd "$VOICEHUB_CORRESPONDING_SOURCE" && shasum -a 256 -c SHA256SUMS)
  (cd "$VOICEHUB_CORRESPONDING_SOURCE/build-material" && shasum -a 256 -c ../BUILD-MATERIAL-SHA256SUMS)
  for material in scripts/build-lgpl-ffmpeg.sh scripts/build-libsndfile-macos.sh scripts/build-whisper-macos.sh scripts/bounded_build.py VoiceHub/build/vendor_dylibs.py VoiceHub/build/verify_runtime_manifest.py VoiceHub/build/verify_macos_deployment_target.py VoiceHub/build/whisper_wrapper.sh; do
    [ -f "$VOICEHUB_CORRESPONDING_SOURCE/build-material/$material" ] || { echo "incomplete build material: $material" >&2; exit 1; }
  done
  cp -R "$VOICEHUB_CORRESPONDING_SOURCE" "$STAGING/corresponding-source"
  # Verify the transported bytes, not only the source directory before copying.
  (cd "$STAGING/corresponding-source" && shasum -a 256 -c SHA256SUMS)
  (cd "$STAGING/corresponding-source/build-material" && shasum -a 256 -c ../BUILD-MATERIAL-SHA256SUMS)
fi

rm -f "$DMG"
hdiutil create -volname "Voice Hub" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null
hdiutil verify "$DMG" >/dev/null
DMG_BYTES="$(stat -f %z "$DMG")"
[ "$DMG_BYTES" -lt 2147483648 ] || { echo "DMG exceeds GitHub's 2 GiB per-asset limit: $DMG_BYTES bytes" >&2; exit 1; }
# Record the bare filename so `shasum -c` works from a user's download folder.
(cd "$(dirname "$DMG")" && shasum -a 256 "$(basename "$DMG")") > "$DMG.sha256"
echo "Built: $DMG"
echo "To verify the download and install Voice Hub, follow INSTALL.txt."
