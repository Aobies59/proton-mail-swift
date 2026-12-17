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
