#!/bin/zsh
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$root/.build"
cd "$root"
arch="$(uname -m)"
case "$arch" in
  arm64) target="arm64-apple-macosx14.0" ;;
  *) target="x86_64-apple-macosx14.0" ;;
esac
swiftc -O -parse-as-library -swift-version 5 -target "$target" \
  Sources/OpenCodeBillingWidget/*.swift \
  -framework AppKit -framework Foundation -lsqlite3 \
  -o .build/OpenCodeBillingWidget
app="$root/.build/OpenCodeBillingWidget.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp .build/OpenCodeBillingWidget "$app/Contents/MacOS/OpenCodeBillingWidget"
identity="$("$root/scripts/ensure-signing-identity.sh")"
kc="$HOME/Library/Application Support/OpenCodeBillingWidget/signing.keychain-db"
codesign --force --sign "$identity" --keychain "$kc" \
  --identifier com.hamedpro.opencode-billing-widget \
  --requirements '=designated => identifier "com.hamedpro.opencode-billing-widget" and certificate leaf[subject.CN] = "OpenCodeBillingWidget Local Signing"' \
  "$app"
echo "built $app"
codesign -d -r- "$app" 2>&1 | tail -3
