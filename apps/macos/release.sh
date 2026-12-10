#!/usr/bin/env bash
# Builds a signed and notarized Doppler DMG for direct distribution.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Doppler.app"
IDENTITY="${SIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-doppler-notary}"

if [ -z "$IDENTITY" ]; then
  IDENTITY="$(security find-identity -v -p codesigning | awk '/ "Developer ID Application: / { print $2 }')"
  case "$IDENTITY" in
    "") echo "No valid Developer ID Application signing identity found." >&2; exit 1 ;;
    *$'\n'*) echo "Multiple Developer ID Application signing identities found. Set SIGN_IDENTITY." >&2; exit 1 ;;
  esac
fi

if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  printf 'Notary profile %q is unavailable. Run: xcrun notarytool store-credentials %q --apple-id <email> --team-id <TEAMID>\n' \
    "$NOTARY_PROFILE" "$NOTARY_PROFILE" >&2
  exit 1
fi

# Ad hoc here: the app is re-signed below, so the local "Doppler Local" key is never needed.
SIGN_IDENTITY=- ./build.sh
echo "==> Signing $APP for distribution"
codesign --force --options runtime --timestamp --entitlements Resources/Doppler.entitlements --sign "$IDENTITY" "$APP"
codesign --verify --strict --verbose=2 "$APP"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
FINAL_DMG="$PWD/build/Doppler-$VERSION.dmg"
STAGE="$(mktemp -d "$PWD/build/.doppler-release.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
DMG="$STAGE/Doppler-$VERSION.dmg"
mkdir "$STAGE/image"
cp -R "$APP" "$STAGE/image/"
ln -s /Applications "$STAGE/image/Applications"
hdiutil create -volname Doppler -srcfolder "$STAGE/image" -ov -format UDZO "$DMG"
codesign --timestamp --sign "$IDENTITY" "$DMG"

echo "==> Submitting $DMG for notarization"
SUBMIT_EXIT=0
SUBMISSION="$(xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)" || SUBMIT_EXIT=$?
STATUS="$(printf '%s' "$SUBMISSION" | plutil -extract status raw -o - - 2>/dev/null || true)"
if [ "$SUBMIT_EXIT" -ne 0 ] || [ "$STATUS" != Accepted ]; then
  printf 'Notarization failed (status: %s, exit: %s).\n' "${STATUS:-unknown}" "$SUBMIT_EXIT" >&2
  SUBMISSION_ID="$(printf '%s' "$SUBMISSION" | plutil -extract id raw -o - - 2>/dev/null || true)"
  if [ -n "$SUBMISSION_ID" ]; then
    xcrun notarytool log "$SUBMISSION_ID" --keychain-profile "$NOTARY_PROFILE" >&2
  fi
  exit 1
fi

xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl --assess --type open --context context:primary-signature -v "$DMG"

mv -f "$DMG" "$FINAL_DMG"

printf 'Done: %s\n' "$FINAL_DMG"
printf 'gh release create v%s %q --title "Doppler %s" --generate-notes\n' "$VERSION" "$FINAL_DMG" "$VERSION"
