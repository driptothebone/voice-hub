#!/usr/bin/env bash
# Internal bounded-build command. No installation or implicit Apple submission.
set -euo pipefail
cd "$(dirname "$0")/.."
MODE="${VOICEHUB_DISTRIBUTION_MODE:-local}"
# Package inputs are controlled by this fingerprinted builder, never ambient
# overrides that could silently substitute a different app or output directory.
unset VOICEHUB_PACKAGE_APP VOICEHUB_PACKAGE_OUTPUT_DIR
case "$MODE" in
  local)
    bash VoiceHub/build.sh --embed
    bash VoiceHub/make-dmg.sh
    ;;
  developer-id)
    : "${VOICEHUB_DEVELOPER_ID:?select the exact Developer ID certificate}"
    : "${VOICEHUB_DEVELOPER_TEAM_ID:?select the Apple team identifier}"
    SUBMIT="${VOICEHUB_NOTARIZE:-0}"
    [[ "$SUBMIT" == 0 || "$SUBMIT" == 1 ]] || { printf 'VOICEHUB_NOTARIZE must be 0 or 1\n' >&2; exit 2; }
    if [[ "$SUBMIT" == 1 ]]; then
      : "${VOICEHUB_NOTARY_PROFILE:?select a locally stored notary credential profile}"
    fi
    # No expensive native build or existing output mutation before identity check.
    python3 scripts/developer_id_release.py check --identity "$VOICEHUB_DEVELOPER_ID" --team-id "$VOICEHUB_DEVELOPER_TEAM_ID"
    STAGE="$(pwd)/VoiceHub/dist/developer-id"
    [[ ! -e "$STAGE" && ! -L "$STAGE" ]] || { printf 'Existing Developer ID stage refused; reconcile managed output first\n' >&2; exit 1; }
    bash VoiceHub/build.sh --embed
    SUBMIT_ARGS=()
    if [[ "$SUBMIT" == 1 ]]; then
      SUBMIT_ARGS=(--submit --keychain-profile "$VOICEHUB_NOTARY_PROFILE")
    fi
    python3 scripts/developer_id_release.py prepare --input "VoiceHub/dist/Voice Hub.app" \
      --output "$STAGE/Voice Hub.app" --identity "$VOICEHUB_DEVELOPER_ID" \
      --team-id "$VOICEHUB_DEVELOPER_TEAM_ID" ${SUBMIT_ARGS[@]+"${SUBMIT_ARGS[@]}"}
    VOICEHUB_PACKAGE_APP="$STAGE/Voice Hub.app" VOICEHUB_PACKAGE_OUTPUT_DIR="$STAGE" bash VoiceHub/make-dmg.sh
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$STAGE/Voice Hub.app/Contents/Info.plist")"
    BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$STAGE/Voice Hub.app/Contents/Info.plist")"
    NAME="Voice-Hub-${VERSION}-${BUILD}-arm64.dmg"
    FINAL="$(pwd)/VoiceHub/dist/$NAME"
    [[ ! -e "$FINAL" && ! -L "$FINAL" ]] || { printf 'Existing final DMG refused; reconcile managed output first\n' >&2; exit 1; }
    if [[ "$SUBMIT" == 1 ]]; then
      python3 scripts/developer_id_release.py notarize-dmg --input "$STAGE/$NAME" --output "$FINAL" \
        --identity "$VOICEHUB_DEVELOPER_ID" --team-id "$VOICEHUB_DEVELOPER_TEAM_ID" \
        --keychain-profile "$VOICEHUB_NOTARY_PROFILE" --submit
    else
      mv "$STAGE/$NAME" "$FINAL"
      printf 'Developer ID candidate only: NOT notarized; no Apple upload requested\n'
    fi
    (cd "$(dirname "$FINAL")" && shasum -a 256 "$NAME") > "$FINAL.sha256"
    ;;
  *) printf 'Unknown VOICEHUB_DISTRIBUTION_MODE; refusing fallback\n' >&2; exit 2 ;;
esac
