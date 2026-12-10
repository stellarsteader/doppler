#!/usr/bin/env bash
# Builds "Doppler.app" into apps/macos/build/. No Apple Developer account needed.
#   ./build.sh            build
#   ./build.sh --install  build and install in /Applications
#   ./build.sh --install --replace  allow a change of signing identity
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Doppler.app"
IDENTITY="${SIGN_IDENTITY:-Doppler Local}"

if [ "$#" -gt 2 ] || { [ "$#" -ge 1 ] && [ "$1" != "--install" ]; } ||
   { [ "$#" -eq 2 ] && [ "$2" != "--replace" ]; }; then
  echo "Usage: $0 [--install [--replace]]" >&2
  exit 1
fi

swift build -c release --disable-sandbox
BIN="$(swift build -c release --disable-sandbox --show-bin-path)/Doppler"

if [ ! -f build/AppIcon.icns ] || [ -n "$(find Scripts/make_icon.swift ../../assets/logo -type f -newer build/AppIcon.icns)" ]; then
  echo "==> Drawing app icon"
  mkdir -p build/AppIcon.iconset
  swift Scripts/make_icon.swift ../../assets/logo build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Doppler"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/Sounds/*.wav "$APP/Contents/Resources/"

# No -v: a self-signed certificate isn't "valid" (trusted) by default, but codesign can still
# use it, and that's all macOS needs to keep permissions across rebuilds.
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$IDENTITY\""; then
  echo "==> Signing with \"$IDENTITY\""
  # No hardened runtime: that would need an audio-input entitlement and only matters for notarization.
  codesign --force --deep --sign "$IDENTITY" "$APP"
else
  echo "==> Signing ad hoc (no \"$IDENTITY\" identity found)"
  codesign --force --deep --sign - "$APP"
fi

signer() {
  codesign -dvv "$1" 2>&1 | awk '
    /^Authority=/ && !leaf { sub(/^Authority=/, ""); print; leaf=1 }
    /^Signature=adhoc$/ { print "ad hoc" }
  '
}

permission_reminder() {
  echo "macOS will treat this as a different app. Accessibility must be allowed again."
  echo "In System Settings → Privacy & Security → Accessibility, remove the old Doppler entry and allow the new one."
}

if [ "${1:-}" = "--install" ]; then
  echo "==> Installing to /Applications"
  # Other apps share this name, so never replace one that isn't this app.
  # The legacy bundle ID is accepted so older local installs can still be upgraded.
  INSTALLED="/Applications/Doppler.app"
  REPLACING_SIGNER=false
  SWAP=false
  if [ -e "$INSTALLED" ] || [ -L "$INSTALLED" ]; then
    INSTALLED_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALLED/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$INSTALLED_ID" != "com.stellarsteader.doppler" ] && [ "$INSTALLED_ID" != "dev.doppler.mac" ]; then
      echo "$INSTALLED is a different app, so it was not replaced." >&2
      exit 1
    fi
    SWAP=true
  fi

  STAGE="$(mktemp -d "$(dirname "$INSTALLED")/.doppler-install.XXXXXX")"
  trap 'rm -rf "$STAGE"' EXIT
  cp -R "$APP" "$STAGE/Doppler.app"
  codesign --verify --strict "$STAGE/Doppler.app"

  if [ "$SWAP" = true ]; then
    OLD_SIGNER="$(signer "$INSTALLED" || true)"
    NEW_SIGNER="$(signer "$STAGE/Doppler.app" || true)"
    REQUIREMENT="$(codesign -d -r- "$INSTALLED" 2>&1 | sed -n 's/^designated => //p' || true)"
    if [ -z "$OLD_SIGNER" ] || [ -z "$NEW_SIGNER" ] || [ "$OLD_SIGNER" = "ad hoc" ] || [ "$NEW_SIGNER" = "ad hoc" ] ||
       [ -z "$REQUIREMENT" ] || ! codesign --verify -R "=$REQUIREMENT" "$STAGE/Doppler.app" 2>/dev/null; then
      REPLACING_SIGNER=true
      printf 'Installed signer: %s\nNew signer: %s\n' "${OLD_SIGNER:-unknown}" "${NEW_SIGNER:-unknown}"
      if [ "${2:-}" != "--replace" ]; then
        permission_reminder >&2
        echo "To replace it anyway, run ./build.sh --install --replace." >&2
        exit 1
      fi
    fi
  fi

  # Ask only the installed copy to quit. Exchange bundles atomically on the destination volume.
  swift - "$STAGE/Doppler.app" "$INSTALLED" "$SWAP" <<'SWIFT'
import AppKit
import Darwin

let source = CommandLine.arguments[1]
let destination = CommandLine.arguments[2]
let replacing = CommandLine.arguments[3] == "true"
if replacing {
    let url = URL(fileURLWithPath: destination).resolvingSymlinksInPath()
    let running = NSWorkspace.shared.runningApplications.filter {
        $0.bundleURL?.resolvingSymlinksInPath().path == url.path
    }
    for app in running { app.terminate() }
    let deadline = Date().addingTimeInterval(5)
    while running.contains(where: { !$0.isTerminated }) {
        if Date() >= deadline {
            fputs("Doppler is still running. Quit the installed copy and try again.\n", stderr)
            exit(1)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
}
if renamex_np(source, destination, UInt32(replacing ? RENAME_SWAP : RENAME_EXCL)) != 0 {
    perror("Installing Doppler")
    exit(1)
}
SWIFT
  if [ "$REPLACING_SIGNER" = true ]; then permission_reminder; fi
  echo "Done. Open it with:  open \"/Applications/Doppler.app\""
else
  echo "Done: $APP"
fi
