#!/usr/bin/env bash
set -euo pipefail

# Luma Player Release DMG + Developer ID Signing + Apple Notarization Pipeline
#
# Usage:
#   # Full notarized release:
#   bash scripts/release-dmg.sh \
#     --developer-id "Developer ID Application: Your Name (TEAMID)" \
#     --notary-profile "luma-notary"
#
#   # Local dry-run (creates compressed DMG without notarization):
#   bash scripts/release-dmg.sh --skip-build --skip-notarize

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="Release"
DEV_ID="${LUMA_DEVELOPER_ID:-}"
NOTARY_PROFILE="${LUMA_NOTARY_PROFILE:-}"
OUTPUT_DIR="$ROOT/dist"
SKIP_BUILD=0
SKIP_NOTARIZE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --configuration) CONFIG="$2"; shift 2 ;;
    --developer-id) DEV_ID="$2"; shift 2 ;;
    --notary-profile) NOTARY_PROFILE="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --skip-notarize) SKIP_NOTARIZE=1; shift ;;
    -h|--help)
      sed -n '3,14p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

APP_PATH="$ROOT/build/Luma Player.app"

if [[ "$SKIP_BUILD" -eq 0 ]]; then
  bash "$ROOT/scripts/build-player-modern.sh" "$CONFIG"
  if [[ -n "$DEV_ID" ]]; then
    python3 "$ROOT/scripts/package-player.py" "$CONFIG" --developer-id "$DEV_ID"
  fi
elif [[ -n "$DEV_ID" ]]; then
  python3 "$ROOT/scripts/package-player.py" "$CONFIG" --developer-id "$DEV_ID"
fi

if [[ ! -d "$APP_PATH" ]]; then
  echo "ERROR: Packaged app not found at $APP_PATH" >&2
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PATH/Contents/Info.plist")"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_PATH/Contents/Info.plist")"
mkdir -p "$OUTPUT_DIR"
DMG_NAME="LumaPlayer-${VERSION}-arm64.dmg"
DMG_PATH="$OUTPUT_DIR/$DMG_NAME"
SHA_PATH="$DMG_PATH.sha256"

STAGING="$(mktemp -d "$ROOT/build/dmg-stage.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT

ditto "$APP_PATH" "$STAGING/Luma Player.app"
ln -s /Applications "$STAGING/Applications"

rm -f "$DMG_PATH" "$SHA_PATH"
echo "Creating LZMA-compressed DMG: $DMG_PATH ..."
hdiutil create \
  -volname "Luma Player ${VERSION}" \
  -srcfolder "$STAGING" \
  -ov \
  -format ULFO \
  "$DMG_PATH"

if [[ -n "$DEV_ID" ]]; then
  echo "Signing DMG with $DEV_ID ..."
  codesign --force --sign "$DEV_ID" --timestamp "$DMG_PATH"
  codesign --verify --verbose=2 "$DMG_PATH"
fi

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  if [[ -z "$DEV_ID" ]]; then
    echo "ERROR: --developer-id (or LUMA_DEVELOPER_ID) is required for notarization. Pass --skip-notarize for local testing." >&2
    exit 1
  fi
  echo "Submitting $DMG_NAME to Apple Notary Service..."
  if [[ -n "$NOTARY_PROFILE" ]]; then
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
  elif [[ -n "${APPLE_ID:-}" && -n "${APPLE_TEAM_ID:-}" && -n "${APPLE_APP_PASSWORD:-}" ]]; then
    xcrun notarytool submit "$DMG_PATH" \
      --apple-id "$APPLE_ID" \
      --team-id "$APPLE_TEAM_ID" \
      --password "$APPLE_APP_PASSWORD" \
      --wait
  else
    echo "ERROR: Set --notary-profile (or APPLE_ID + APPLE_TEAM_ID + APPLE_APP_PASSWORD)." >&2
    exit 1
  fi
  echo "Stapling notarization ticket..."
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
  echo "Assessing Gatekeeper status..."
  spctl --assess --type open --context context:primary-signature -vv "$DMG_PATH" || true
fi

shasum -a 256 "$DMG_PATH" | awk '{print $1 "  " "'"$DMG_NAME"'"}' > "$SHA_PATH"
DMG_SIZE="$(du -h "$DMG_PATH" | awk '{print $1}')"
echo ""
echo "Release DMG ready:"
echo "  Artifact : $DMG_PATH ($DMG_SIZE)"
echo "  Version  : $VERSION (build $BUILD_NUM)"
echo "  SHA-256  : $(cat "$SHA_PATH")"
