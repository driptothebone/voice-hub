#!/bin/bash
# Build, bundle, and sign the Voice Hub menu-bar app:
#   dist/Voice Hub.app     (TTS + STT + model selection + dictation hotkey)
#
# Set VOICEHUB_SIGN_IDENTITY to a stable Developer ID or local identity so TCC
# grants (Microphone, Automation) survive rebuilds. The ad-hoc default is useful
# only for local compilation and smoke tests.
set -euo pipefail

# Disk-headroom floor; no cleanup daemon or implicit deletion.
python3 "$(dirname "$0")/../scripts/bounded_build.py" guard --repo "$(dirname "$0")"
cd "$(dirname "$0")"
APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info-Voice.plist)"
APP_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Info-Voice.plist)"

# Pass --embed (or EMBED=1) to produce a runtime-complete app: the Python
# runtime and vendored binaries are embedded under Contents/Resources. No model
# ships in the app: Whisper large-v3 and Kokoro are downloaded from Settings →
# Models, hash-verified, into per-user storage. Adds hundreds of MB and several
# minutes, so plain dev builds skip it and use the system/dev runtime.
EMBED="${EMBED:-0}"
case "${1:-}" in
  "") ;;
  --embed) EMBED=1 ;;
  *) echo "usage: ./build.sh [--embed]" >&2; exit 2 ;;
esac

echo "Building (release)..."
# SwiftPM's default build backend (Xcode 27) records the deployment target as the
# linked SDK version. macOS picks the app's look from that number, so a 14.0 stamp
# renders the whole UI in the legacy pre-Liquid-Glass style. Pin the real SDK.
MIN_MACOS=14.0
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
swift build -c release \
  -Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_MACOS" -Xlinker "$SDK_VERSION" 2>&1
LINKED_SDK="$(otool -l .build/release/VoiceApp | awk '/LC_BUILD_VERSION/{f=1} f&&$1=="sdk"{print $2; exit}')"
[ "$LINKED_SDK" = "$SDK_VERSION" ] || {
  echo "FATAL: VoiceApp records SDK ${LINKED_SDK:-unknown}, expected $SDK_VERSION (legacy UI styling)." >&2
  exit 1
}

# The dock icon is the owner-approved identity (assets/identity/VoiceHub-identity.icns,
# red pixel mic inside the CRT TV), copied to Resources/VoiceHub.icns. Refuse to
# bundle any other icon: the old generated one shipped by mistake (spec 2026-10-01).
APP_ICON_SHA256=e803816d1bb215975f6e465becb1b596a2d9e76a93675b531f848036186b665c
[ "$(shasum -a 256 Resources/VoiceHub.icns | cut -d' ' -f1)" = "$APP_ICON_SHA256" ] || {
  echo "FATAL: Resources/VoiceHub.icns is not the approved identity icon ($APP_ICON_SHA256)." >&2
  exit 1
}

# Signing: explicit VOICEHUB_SIGN_IDENTITY wins; otherwise auto-detect the
# stable local identity (its DR keeps TCC grants across rebuilds). Only fall
# back to ad-hoc when neither exists, and say so loudly:
# an ad-hoc DR is a bare cdhash, so installing such a build drops Microphone/
# Accessibility grants and re-prompts on every rebuild.
if [ -n "${VOICEHUB_SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY="$VOICEHUB_SIGN_IDENTITY"
elif security find-identity -v -p codesigning 2>/dev/null | grep -Fq '"VoiceHub Local Code Signing"'; then
  SIGN_IDENTITY="VoiceHub Local Code Signing"
else
  SIGN_IDENTITY="-"
  echo "WARNING: signing AD-HOC (no VOICEHUB_SIGN_IDENTITY, no local cert)." >&2
  echo "         Do NOT install this build over a TCC-granted app." >&2
fi
# Optional: sign from one exact keychain (codesign --keychain) instead of the
# user's keychain search list, which depends on HOME. Unset = search list.
SIGN_KEYCHAIN_ARGS=()
if [ -n "${VOICEHUB_SIGN_KEYCHAIN:-}" ]; then
  [ "$SIGN_IDENTITY" != "-" ] || { echo "FATAL: VOICEHUB_SIGN_KEYCHAIN needs a named VOICEHUB_SIGN_IDENTITY." >&2; exit 1; }
  [ -f "$VOICEHUB_SIGN_KEYCHAIN" ] || { echo "FATAL: signing keychain not found: $VOICEHUB_SIGN_KEYCHAIN" >&2; exit 1; }
  # No -v: a self-signed identity is untrusted, so -v would hide it.
  security find-identity -p codesigning "$VOICEHUB_SIGN_KEYCHAIN" 2>/dev/null | grep -Fq "\"$SIGN_IDENTITY\"" \
    || { echo "FATAL: no \"$SIGN_IDENTITY\" signing identity in $VOICEHUB_SIGN_KEYCHAIN" >&2; exit 1; }
  SIGN_KEYCHAIN_ARGS=(--keychain "$VOICEHUB_SIGN_KEYCHAIN")
fi
BUNDLE_ID="${VOICEHUB_BUNDLE_ID:-com.driptothebone.voicehub}"
WIDGET_BUNDLE_ID="$BUNDLE_ID.widget"
SDK_PATH="$(xcrun --show-sdk-path --sdk macosx)"
case "$(uname -m)" in
  arm64) HOST_ARCH="arm64" ;;
  x86_64) HOST_ARCH="x86_64" ;;
  *) echo "unsupported macOS architecture: $(uname -m)" >&2; exit 1 ;;
esac
WIDGET_TARGET="${VOICEHUB_WIDGET_TARGET:-$HOST_ARCH-apple-macos14.0}"
if [ "$EMBED" = "1" ] && [ "$HOST_ARCH" != "arm64" ]; then
  echo "embedded release builds currently require Apple silicon (onnxruntime 1.28.0)" >&2
  exit 1
fi

# build_widget <app-bundle-dir>
# Build the WidgetKit extension (.appex) and embed it in the app's PlugIns/.
# SwiftPM can't emit an .appex, so we compile it directly with swiftc — this keeps
# build.sh self-contained (no Xcode dependency) and in lockstep with the Xcode
# VoiceWidget target: SAME sources, entitlements, bundle id, and signing identity.
# macOS will NOT register an unsandboxed WidgetKit extension, so the appex MUST be
# signed with VoiceWidget.entitlements (sandbox + temporary-exception file grant).
build_widget() {
  local appdir="$1"
  local appex="$appdir/Contents/PlugIns/VoiceWidget.appex"

  echo "Building VoiceWidget.appex..."
  mkdir -p "$appex/Contents/MacOS"

  swiftc -O -target "$WIDGET_TARGET" -sdk "$SDK_PATH" \
    -framework WidgetKit -framework SwiftUI -framework AppIntents \
    -o "$appex/Contents/MacOS/VoiceWidget" \
    Sources/VoiceWidget/VoiceWidget.swift \
    Sources/VoiceCore/VoiceWidgetBridge.swift
  strip -S "$appex/Contents/MacOS/VoiceWidget"

  cat > "$appex/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleDisplayName</key><string>Voice Hub</string>
	<key>CFBundleExecutable</key><string>VoiceWidget</string>
	<key>CFBundleIdentifier</key><string>$WIDGET_BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>VoiceWidget</string>
	<key>CFBundlePackageType</key><string>XPC!</string>
	<key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
	<key>CFBundleVersion</key><string>$APP_BUILD</string>
		<key>CFBundleAllowMixedLocalizations</key><true/>
		<key>CFBundleLocalizations</key>
		<array><string>en</string><string>fr</string></array>
	<key>NSExtension</key>
	<dict>
		<key>NSExtensionPointIdentifier</key>
		<string>com.apple.widgetkit-extension</string>
	</dict>
</dict>
</plist>
PLIST

  # Localize the widget too. The appex resolves LocalizedStringKey against
  # ITS OWN bundle, so the .lproj must live inside the appex Resources — copied
  # BEFORE signing so they are sealed. Without this the widget shows English on
  # a French system even though the app is translated.
  if compgen -G "Localizations/*.lproj" > /dev/null; then
    mkdir -p "$appex/Contents/Resources"
    for lproj in Localizations/*.lproj; do
      cp -R "$lproj" "$appex/Contents/Resources/"
    done
  fi

  # Sign the appex FIRST (inside-out) WITH its sandbox entitlements.
  codesign --force --sign "$SIGN_IDENTITY" ${SIGN_KEYCHAIN_ARGS[@]+"${SIGN_KEYCHAIN_ARGS[@]}"} \
    --identifier "$WIDGET_BUNDLE_ID" \
    --entitlements Xcode/VoiceWidget.entitlements \
    "$appex"
}

# embed_runtime <app-bundle-dir>
# Make the .app runtime-complete: embed relocatable Python + vendored
# ffmpeg/ffprobe/whisper + ggml backend plugins + TTS scripts under
# Contents/Resources/VoiceHub_HOME. Paths.swift resolves all of this from
# Bundle.main at runtime; the spawned scripts get VOICEHUB_HOME from Services.
# Bundled runtimes: Whisper and Kokoro. NO model weights: large-v3 and Kokoro
# are downloaded in-app into the models folder. The Piper runtime (piper-tts)
# is bundled; Piper voices are downloaded in-app like every other model.
embed_runtime() {
  local appdir="$1"
  local RES="$appdir/Contents/Resources/VoiceHub_HOME"
  local BINP="$RES/bin" LIBP="$RES/lib"
  local MODEL_MANIFEST="../scripts/model-manifest.json"

  echo "Embedding speech runtime (no models)..."
  rm -rf "$RES"
  mkdir -p "$BINP" "$LIBP" "$RES/scripts" "$RES/ThirdParty"

  # --- Relocatable Python (uv) + hash-locked Kokoro + Piper deps (NO torch, NO weights) ---
  local UV; UV="$(command -v uv)"
  [ -z "$UV" ] && { echo "embed: uv not found"; exit 1; }
  local PYTHON_VERSION="${VOICEHUB_PYTHON_VERSION:-3.13.13}"
  echo "  installing relocatable Python $PYTHON_VERSION..."
  "$UV" python install --no-bin --install-dir "$RES/pythons" "$PYTHON_VERSION"
  SRC="$(find "$RES/pythons" -maxdepth 1 -type d -name "cpython-$PYTHON_VERSION-*" | head -1)"
  [ -n "$SRC" ] || { echo "embed: cpython not found after uv install"; exit 1; }
  SRC="$(cd "$SRC" && pwd -P)"
  cp -R "$SRC" "$RES/python"
  rm -rf "$RES/pythons"
  find "$RES/python" -name EXTERNALLY-MANAGED -delete
  local PYBIN="$RES/python/bin/python3"
  local PYTHON_LOCK="../requirements/embed-macos-arm64.lock"
  [ -f "$PYTHON_LOCK" ] || { echo "embed: missing $PYTHON_LOCK" >&2; exit 1; }
  echo "  installing hash-locked TTS Python dependencies..."
  "$PYBIN" -m ensurepip --upgrade >/dev/null
  "$PYBIN" -m pip install --quiet --require-hashes -r "$PYTHON_LOCK"
  # ONNX Runtime and piper-tts wheels include incidental neural weights (ONNX
  # examples; Piper's Arabic/Hebrew diacritizers). Strip those, and refuse any
  # newly introduced model payload. Piper voices are in-app downloads.
  python3 build/strip_runtime_models.py "$RES/python/lib/python3.13/site-packages"
  local SNDFILE_RUNTIME="${VOICEHUB_SNDFILE_RUNTIME_ROOT:-$HOME/Library/Application Support/VoiceHub/libsndfile-lean}"
  [ -f "$SNDFILE_RUNTIME/libsndfile_arm64.dylib" ] || {
    echo "embed: missing lean libsndfile runtime at $SNDFILE_RUNTIME" >&2
    echo "       run ./scripts/build-libsndfile-macos.sh first" >&2
    exit 1
  }
  python3 build/verify_runtime_manifest.py verify "$SNDFILE_RUNTIME"
  install -m 0755 "$SNDFILE_RUNTIME/libsndfile_arm64.dylib" \
    "$RES/python/lib/python3.13/site-packages/_soundfile_data/libsndfile_arm64.dylib"
  python3 build/relocate_python_runtime.py "$RES/python" "$SRC"
  PYTHONDONTWRITEBYTECODE=1 "$PYBIN" -c \
    'import kokoro_onnx, onnxruntime, piper, piper.espeakbridge, soundfile, sys, sysconfig; assert sysconfig.get_config_var("BINDIR") == sys.prefix + "/bin"'

  # --- Vendor ffmpeg / ffprobe + dylibs (vendor_dylibs.py ad-hoc re-signs each) ---
  # Pinned to the reviewed LGPL build. This used to vendor `$(command -v ffmpeg)`,
  # which picked up whatever was on PATH — Homebrew's ffmpeg is GPLv3
  # (--enable-gpl --enable-version3 --enable-libx264 --enable-libx265) and it
  # shipped H.264/H.265 video encoders inside an audio app. Build the LGPL one
  # with ./scripts/build-lgpl-ffmpeg.sh. Never point this back at PATH.
  local FFDIR="${VOICEHUB_FFMPEG_ROOT:-$HOME/Library/Application Support/VoiceHub/ffmpeg-lgpl}"
  if [ ! -x "$FFDIR/bin/ffmpeg" ] || [ ! -x "$FFDIR/bin/ffprobe" ]; then
    echo "ERROR: LGPL ffmpeg missing at $FFDIR" >&2
    echo "       run ./scripts/build-lgpl-ffmpeg.sh first (see THIRD-PARTY-NOTICES.md)" >&2
    exit 1
  fi
  python3 build/verify_runtime_manifest.py verify "$FFDIR"
  local ffconf
  ffconf="$("$FFDIR/bin/ffmpeg" -hide_banner -buildconf 2>&1)"
  if grep -q -- '--enable-gpl' <<< "$ffconf" || ! grep -q -- '--enable-libmp3lame' <<< "$ffconf"; then
    echo "ERROR: ffmpeg must be LGPL and include libmp3lame: $FFDIR" >&2
    exit 1
  fi
  if ! "$FFDIR/bin/ffmpeg" -hide_banner -encoders 2>/dev/null | grep -q 'libmp3lame'; then
    echo "ERROR: LGPL ffmpeg has no libmp3lame encoder" >&2
    exit 1
  fi
  if "$FFDIR/bin/ffmpeg" -hide_banner -encoders 2>/dev/null | grep -qE "libx264|libx265"; then
    echo "ERROR: $FFDIR/bin/ffmpeg carries GPL video encoders — refusing to ship it" >&2
    exit 1
  fi
  echo "  vendoring ffmpeg/ffprobe (LGPL)..."
  python3 build/vendor_dylibs.py "$BINP" "$LIBP" \
    "$FFDIR/bin/ffmpeg" "$FFDIR/bin/ffprobe"
  mkdir -p "$RES/ThirdParty/ffmpeg"
  cp "$FFDIR/SOURCE-VERSIONS" "$FFDIR/BUILD-CONFIG" "$FFDIR/SHA256SUMS" \
    "$RES/ThirdParty/ffmpeg/"

  # --- Vendor whisper.cpp built from the reviewed immutable source commit. ---
  echo "  vendoring provenance-recorded whisper-cli..."
  local WHISPER_COMMIT="a8d002cfd879315632a579e73f0148d06959de36"
  local WHISPER_RUNTIME="${VOICEHUB_WHISPER_RUNTIME_ROOT:-$HOME/Library/Application Support/VoiceHub/whisper-runtime}"
  [ -x "$WHISPER_RUNTIME/bin/whisper-real" ] || {
    echo "embed: missing reviewed Whisper runtime at $WHISPER_RUNTIME" >&2
    echo "       run ./scripts/build-whisper-macos.sh first" >&2
    exit 1
  }
  python3 build/verify_runtime_manifest.py verify "$WHISPER_RUNTIME"

  # Copy to an isolated in-bundle staging tree and verify again before moving
  # the exact checked bytes into their final executable/library locations.
  local WHISPER_STAGE="$RES/ThirdParty/whisper-runtime-stage"
  mkdir -p "$WHISPER_STAGE/bin" "$WHISPER_STAGE/lib"
  cp "$WHISPER_RUNTIME/SOURCE-COMMIT" "$WHISPER_STAGE/SOURCE-COMMIT"
  cp "$WHISPER_RUNTIME/BUILD-CONFIG" "$WHISPER_STAGE/BUILD-CONFIG"
  cp "$WHISPER_RUNTIME/SHA256SUMS" "$WHISPER_STAGE/SHA256SUMS"
  cp "$WHISPER_RUNTIME/bin/whisper-real" "$WHISPER_STAGE/bin/whisper-real"
  cp "$WHISPER_RUNTIME/bin/whisper-cli" "$WHISPER_STAGE/bin/whisper-cli"
  cp "$WHISPER_RUNTIME/lib/"* "$WHISPER_STAGE/lib/"
  python3 build/verify_runtime_manifest.py verify "$WHISPER_STAGE"
  [ "$(cat "$WHISPER_STAGE/SOURCE-COMMIT")" = "$WHISPER_COMMIT" ] || {
    echo "embed: Whisper runtime provenance does not match $WHISPER_COMMIT" >&2
    exit 1
  }

  mkdir -p "$RES/ThirdParty/whisper"
  mv "$WHISPER_STAGE/SOURCE-COMMIT" "$RES/ThirdParty/whisper/SOURCE-COMMIT"
  mv "$WHISPER_STAGE/BUILD-CONFIG" "$RES/ThirdParty/whisper/BUILD-CONFIG"
  mv "$WHISPER_STAGE/SHA256SUMS" "$RES/ThirdParty/whisper/SHA256SUMS"
  mv "$WHISPER_STAGE/bin/whisper-real" "$BINP/whisper-real"
  cmp build/whisper_wrapper.sh "$WHISPER_STAGE/bin/whisper-cli"
  mv "$WHISPER_STAGE/bin/whisper-cli" "$BINP/whisper"
  for f in "$WHISPER_STAGE/lib/"*; do
    [ ! -e "$LIBP/${f##*/}" ] || {
      echo "embed: duplicate Whisper library basename: ${f##*/}" >&2
      exit 1
    }
    mv "$f" "$LIBP/"
  done
  rmdir "$WHISPER_STAGE/bin" "$WHISPER_STAGE/lib" "$WHISPER_STAGE"
  cp "$PYTHON_LOCK" "$RES/ThirdParty/python-requirements.lock"
  mkdir -p "$RES/ThirdParty/libsndfile"
  cp "$SNDFILE_RUNTIME/SOURCE-VERSIONS" "$SNDFILE_RUNTIME/BUILD-CONFIG" \
    "$SNDFILE_RUNTIME/SHA256SUMS" "$RES/ThirdParty/libsndfile/"

  python3 build/vendor_dylibs.py --verify-only "$BINP/whisper-real" "$LIBP/"*.dylib
  chmod +x "$BINP/whisper"

  # --- No model weights. Every model (Whisper large-v3, Kokoro) is downloaded
  # from the app into the writable models folder and checked against this
  # pinned manifest (exact size + SHA-256) before use. ---
  cp "$MODEL_MANIFEST" "$RES/ThirdParty/model-manifest.json"

  # --- TTS scripts (read from the bundle, given VOICEHUB_HOME) ---
  cp voicehub-speak.sh kokoro-synth.sh helper_supervisor.py "$RES/scripts/"
  chmod +x "$RES/scripts/"*.sh
  # THE canonical voice catalog must land beside the scripts — they locate it as
  # a sibling of themselves, and Paths.kokoroVoiceCatalog resolves it here too.
  # Without it the app falls back to an archive-derived English-only catalog.
  cp kokoro-voices.json "$RES/scripts/"
  cp ../scripts/model_bootstrap.py "$RES/scripts/model_bootstrap.py"

  python3 build/verify_runtime_manifest.py materialize "$RES"
  python3 build/vendor_dylibs.py --sanitize-tree "$RES"
  python3 build/verify_runtime_manifest.py write "$RES"
  python3 build/verify_runtime_manifest.py verify "$RES"

  echo "  embedded runtime size: $(du -sh "$RES" | cut -f1)"
}

# bundle <ProductName> <AppName> <Info.plist> <bundle-id>
bundle() {
  local product="$1" appname="$2" plist="$3" bundleid="$4"
  local appdir="dist/$appname.app"
  local binary=".build/release/$product"

  echo "Bundling $appname.app ($bundleid)..."
  rm -rf "$appdir"
  mkdir -p "$appdir/Contents/MacOS" "$appdir/Contents/Resources"
  cp "$binary" "$appdir/Contents/MacOS/$product"
  strip -S "$appdir/Contents/MacOS/$product"
  # The CLI is a separate SwiftPM executable, built by the release build above.
  # Keep it inside the signed app so Settings can link to the exact installed copy.
  [ -x .build/release/voice-hub ] || { echo "FATAL: voice-hub CLI was not built" >&2; exit 1; }
  cp .build/release/voice-hub "$appdir/Contents/MacOS/voice-hub"
  strip -S "$appdir/Contents/MacOS/voice-hub"
  cp "$plist" "$appdir/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundleid" "$appdir/Contents/Info.plist"
  cp Resources/VoiceHub.icns "$appdir/Contents/Resources/"
  # The SwiftPM resource bundle is not copied by this hand-built app bundle.
  # Install the same font at the app resource root for runtime registration.
  cp Sources/TicToolsTheme/Resources/PressStart2P-Regular.ttf "$appdir/Contents/Resources/"
  cp ../licenses/PressStart2P-OFL.txt "$appdir/Contents/Resources/"
  mkdir -p "$appdir/Contents/Resources/VoiceHubScripts"
  install -m 0755 build/whisper_wrapper.sh "$appdir/Contents/Resources/VoiceHubScripts/whisper_wrapper.sh"
  cp voicehub-speak.sh kokoro-synth.sh helper_supervisor.py kokoro-stop.sh kokoro-voices.json \
    "$appdir/Contents/Resources/VoiceHubScripts/"
  # The model installer + pinned manifest travel here too (Paths prefers these
  # copies), so a patch deploy that replaces VoiceHubScripts also delivers new
  # model entries such as large-v3-turbo. The VoiceHub_HOME copies stay.
  cp ../scripts/model_bootstrap.py ../scripts/model-manifest.json \
    "$appdir/Contents/Resources/VoiceHubScripts/"

  # Localizations (EN/FR). Copy the .lproj bundles so SwiftUI Text and
  # NSLocalizedString resolve against the app bundle. Dev `swift build` has no
  # bundle → strings fall back to their English keys, which is correct.
  if [ -d Localizations ]; then
    for lproj in Localizations/*.lproj; do
      cp -R "$lproj" "$appdir/Contents/Resources/"
    done
  fi

  build_widget "$appdir"

  if [ "$EMBED" = "1" ]; then
    embed_runtime "$appdir"
  fi

  # Never ship the builder's home path or user name: compiled-in source paths
  # (#filePath) and native build prefixes (FFmpeg's configure line, ggml asserts)
  # leaked both into earlier DMGs. Rebuild the input from a neutral path instead.
  local builder_name; builder_name="$(id -un)"
  local leak_patterns=(-e "$HOME/")
  local leaks
  if [ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] && [ "$builder_name" = runner ]; then
    # The standard hosted account name can occur inside Swift symbol names.
    # Keep the full home-path check and reject the account name as a whole word.
    leaks="$(grep -rlaF "${leak_patterns[@]}" "$appdir" || true)"
    leaks+="$(grep -rlaFw -e "$builder_name" "$appdir" || true)"
  else
    [ "${#builder_name}" -lt 4 ] || leak_patterns+=(-e "$builder_name")
    leaks="$(grep -rlaF "${leak_patterns[@]}" "$appdir" || true)"
  fi
  [ -z "$leaks" ] || {
    echo "FATAL: the app contains this machine's home path or user name:" >&2
    echo "$leaks" >&2
    exit 1
  }

  # Sign the OUTER app WITHOUT --deep, so the already-signed appex keeps its own
  # signature + sandbox entitlements (a --deep re-sign would strip them and the
  # widget would silently stop registering). Signing the bundle still signs the
  # main executable and seals the nested appex + embedded Resources.
  codesign --force --sign "$SIGN_IDENTITY" ${SIGN_KEYCHAIN_ARGS[@]+"${SIGN_KEYCHAIN_ARGS[@]}"} \
    --identifier "$bundleid" \
    "$appdir"
  # Verify the app's own seal. With --embed, Resources holds ad-hoc-signed helper
  # binaries (ffmpeg/whisper/python) that run as their own processes — a --deep
  # --strict pass flags those by design, so only deep-verify the non-embedded build.
  if [ "$EMBED" = "1" ]; then
    codesign --verify --verbose=2 "$appdir"
  else
    codesign --verify --deep --strict --verbose=2 "$appdir"
  fi
  echo "Built: $appdir"
}

bundle VoiceApp    "Voice Hub"    Info-Voice.plist    "$BUNDLE_ID"

echo ""
echo "Done. To install:"
echo "  cp -R \"dist/Voice Hub.app\" /Applications/"
echo "To make DMGs:  ./make-dmg.sh"
