#!/bin/bash
# Builds ProtonMail.app: Go crypto core -> Swift app -> signed .app bundle.
set -euo pipefail
cd "$(dirname "$0")"
CONFIG="${1:-release}"
APP="build/Proton Mail Swift.app"

echo "==> Go crypto core"
(cd crypto && CGO_ENABLED=1 MACOSX_DEPLOYMENT_TARGET=14.0 \
  go build -trimpath -buildmode=c-archive -o ../.build/go/libprotoncrypto.a .)

echo "==> Swift ($CONFIG)"
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/ProtonMail"

echo "==> Bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/ProtonMail"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# App icon: Apple Mail's own icon, copied from this Mac at build time so
# Apple's artwork is never stored in (or published with) this repo.
MAIL_ICON="/System/Applications/Mail.app/Contents/Resources/ApplicationIcon.icns"
if [ -f "$MAIL_ICON" ]; then
  cp "$MAIL_ICON" "$APP/Contents/Resources/AppIcon.icns"
elif [ -f Resources/AppIcon.icns ]; then
  cp Resources/AppIcon.icns "$APP/Contents/Resources/"
fi

IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')}"
if [ -n "$IDENTITY" ]; then
  codesign --force --options runtime --sign "$IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"   # ad-hoc: Keychain access must be re-allowed after each rebuild
fi
echo "Built $APP"

# Install into /Applications (override with INSTALL_DIR; empty = build only).
INSTALL_DIR="${INSTALL_DIR-/Applications}"
[ -z "$INSTALL_DIR" ] && exit 0
BUNDLE_ID="com.aobies.protonmailswift"
DEST="$INSTALL_DIR/$(basename "$APP")"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

WAS_RUNNING=0
if pgrep -x ProtonMail >/dev/null; then
  WAS_RUNNING=1
  echo "==> Quitting the running app"
  osascript -e "quit app id \"$BUNDLE_ID\"" >/dev/null 2>&1 || true
  for _ in $(seq 1 50); do pgrep -x ProtonMail >/dev/null || break; sleep 0.2; done
  if pgrep -x ProtonMail >/dev/null; then
    echo "The app did not quit; quit it and run this again." >&2
    exit 1
  fi
fi

echo "==> Installing to $DEST"
rm -rf "$DEST"
ditto "$APP" "$DEST"
# Only the installed copy should handle mailto: links and notifications.
"$LSREGISTER" -u "$APP" >/dev/null 2>&1 || true
"$LSREGISTER" -f "$DEST" >/dev/null 2>&1 || true
echo "Installed $DEST"

if [ "$WAS_RUNNING" = 1 ]; then
  echo "==> Starting the installed app"
  open "$DEST"
fi
