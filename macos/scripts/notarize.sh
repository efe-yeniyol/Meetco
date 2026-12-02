#!/usr/bin/env bash
# Signs build/Meetco-macOS.dmg with a Developer ID certificate, sends it to Apple's notary
# service, and staples the ticket so Gatekeeper opens the app without a warning, even offline.
# Usage: scripts/notarize.sh   (run `make dmg` with a Developer ID identity first)
#
# Required:
#   MEETCO_SIGN_IDENTITY   "Developer ID Application: Name (TEAMID)" or its SHA-1
# Credentials for notarytool, one of:
#   APPLE_API_KEY_PATH + APPLE_API_KEY_ID + APPLE_API_ISSUER   (App Store Connect API key)
#   APPLE_ID + APPLE_APP_PASSWORD + APPLE_TEAM_ID              (app-specific password)
#   NOTARY_PROFILE                                             (from `xcrun notarytool store-credentials`)
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/Meetco.app"
DMG="build/Meetco-macOS.dmg"
IDENTITY="${MEETCO_SIGN_IDENTITY:?Set MEETCO_SIGN_IDENTITY to a Developer ID Application certificate}"

[[ -f "$DMG" ]] || { echo "❌ $DMG not found. Run make dmg first." >&2; exit 1; }

# The app inside must already carry a Developer ID signature with hardened runtime and a timestamp.
codesign --verify --deep --strict "$APP"
# Read the details once: piping codesign straight into `grep -q` can fail under pipefail
# (grep exits early, codesign gets SIGPIPE), which reported a valid signature as missing on CI.
SIGNATURE="$(codesign -dvv "$APP" 2>&1)"
signature_summary() { grep -E "^(Authority|TeamIdentifier|Timestamp|CodeDirectory)" <<<"$SIGNATURE" >&2 || true; }
grep -q "Authority=Developer ID Application" <<<"$SIGNATURE" \
  || { echo "❌ $APP is not signed with a Developer ID Application certificate:" >&2; signature_summary; exit 1; }
grep -q "flags=.*runtime" <<<"$SIGNATURE" \
  || { echo "❌ $APP is not signed with hardened runtime:" >&2; signature_summary; exit 1; }

codesign --force --sign "$IDENTITY" --timestamp "$DMG"

if [[ -n "${APPLE_API_KEY_PATH:-}" ]]; then
  AUTH=(--key "$APPLE_API_KEY_PATH" --key-id "${APPLE_API_KEY_ID:?}" --issuer "${APPLE_API_ISSUER:?}")
elif [[ -n "${APPLE_ID:-}" ]]; then
  AUTH=(--apple-id "$APPLE_ID" --password "${APPLE_APP_PASSWORD:?}" --team-id "${APPLE_TEAM_ID:?}")
elif [[ -n "${NOTARY_PROFILE:-}" ]]; then
  AUTH=(--keychain-profile "$NOTARY_PROFILE")
else
  echo "❌ No notarization credentials. See the header of this script." >&2
  exit 1
fi

echo "📤 Submitting $DMG for notarization (usually takes a few minutes)…"
OUT="$(xcrun notarytool submit "$DMG" "${AUTH[@]}" --wait --output-format json)"
echo "$OUT"
ID="$(echo "$OUT" | plutil -extract id raw - 2>/dev/null || true)"
STATUS="$(echo "$OUT" | plutil -extract status raw - 2>/dev/null || true)"
if [[ "$STATUS" != "Accepted" ]]; then
  echo "❌ Notarization status: ${STATUS:-unknown}" >&2
  [[ -n "$ID" ]] && xcrun notarytool log "$ID" "${AUTH[@]}" >&2 || true
  exit 1
fi

xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
# The app inside the DMG is covered by the same ticket; staple it too for the .zip download.
xcrun stapler staple "$APP"
spctl --assess --type open --context context:primary-signature -v "$DMG"
echo "✅ Notarized and stapled $DMG"
