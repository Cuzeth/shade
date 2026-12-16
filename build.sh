#!/bin/sh
# Builds and signs build/Shade.app (universal). Pass --install to copy it to ~/Applications and restart it.
set -eu
cd "$(dirname "$0")"

APP=build/Shade.app
rm -rf build
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
# -wmo optimizes across all the source files together, as if they were one.
for arch in arm64 x86_64; do
  xcrun swiftc -O -wmo -swift-version 5 -target "$arch-apple-macos14" Sources/*.swift -o "build/Shade-$arch"
done
lipo -create build/Shade-arm64 build/Shade-x86_64 -output "$APP/Contents/MacOS/Shade"
rm build/Shade-arm64 build/Shade-x86_64

# The icon is an Icon Composer document; actool turns it into Assets.car (Liquid Glass, dark, tinted) plus Shade.icns.
mkdir -p "$APP/Contents/Resources"
xcrun actool Icon/Shade.icon --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 14.0 \
  --app-icon Shade --output-partial-info-plist build/icon-partial.plist --errors >/dev/null
rm build/icon-partial.plist

# macOS ties the Accessibility permission to the app's signature. A real certificate keeps it valid across rebuilds;
# an ad-hoc signature changes every build, so you'd have to allow Shade again each time. SIGN_IDENTITY overrides the
# default, the first Apple Development certificate in the keychain (picked by hash, since names can repeat).
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -p codesigning -v | awk '/"Apple Development/ { print $2; exit }')}"
if [ -n "$IDENTITY" ]; then
  codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP"
else
  echo "No Apple Development certificate found, signing ad hoc." >&2
  codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"
echo "Built and signed $APP"

if [ "${1:-}" = "--install" ]; then
  pkill -x Shade 2>/dev/null && sleep 0.5 || true
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Shade.app"
  cp -R "$APP" "$HOME/Applications/Shade.app"
  open "$HOME/Applications/Shade.app"
  echo "Installed to ~/Applications/Shade.app and started it"
fi
