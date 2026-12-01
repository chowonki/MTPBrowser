#!/bin/bash
# Builds "MTP Browser.app" (+ zip/dmg) from the Swift package. Run on a Mac with Xcode 16+ (Xcode 26 recommended).
set -euo pipefail
cd "$(dirname "$0")"

CONFIG=${CONFIG:-release}
APP_NAME="MTP Browser"
OUT=build
APP="$OUT/$APP_NAME.app"

if [ -f .clean-next ]; then rm -f .clean-next; echo "▸ clean"; rm -rf .build; fi
echo "▸ swift build ($CONFIG, arm64)"
swift build -c "$CONFIG" --arch arm64
BIN="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)/MTPBrowser"

echo "▸ assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MTPBrowser"
# SwiftPM stamps the binary with sdk = deployment target, which can make AppKit fall back to an
# older look. Record the real SDK so the window gets the current Finder (Liquid Glass) appearance.
SDKVER=$(xcrun --sdk macosx --show-sdk-version)
xcrun vtool -set-build-version macos 26.0 "$SDKVER" -replace -output "$APP/Contents/MacOS/MTPBrowser" "$APP/Contents/MacOS/MTPBrowser"
echo "▸ build version: macOS 26.0, SDK $SDKVER"
cp Support/Info.plist "$APP/Contents/Info.plist"
cp Sources/CLibUSB/COPYING.LGPL "$APP/Contents/Resources/libusb-LICENSE.txt"

echo "▸ icon"
ICONSET="$OUT/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s Support/AppIcon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) Support/AppIcon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

# Everything in the bundle must be world-readable: installed by the pkg as root, an unreadable
# Info.plist makes macOS report the app as damaged.
chmod -R u=rwX,go=rX "$APP"

echo "▸ codesign (ad-hoc)"
codesign --force --deep --sign - "$APP"

echo "▸ packaging"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Support/Info.plist)
rm -f "$OUT/MTPBrowser-$VERSION.zip" "$OUT/MTPBrowser-$VERSION.dmg"
ditto -c -k --keepParent "$APP" "$OUT/MTPBrowser-$VERSION.zip"
DMGDIR="$OUT/dmg"; rm -rf "$DMGDIR"; mkdir -p "$DMGDIR"
cp -R "$APP" "$DMGDIR/"; ln -s /Applications "$DMGDIR/Applications"
# macOS 27+: diskutil image (hdiutil create is deprecated); older systems fall back to hdiutil.
if ! diskutil image create from --format UDZO --volumeName "$APP_NAME" "$DMGDIR" "$OUT/MTPBrowser-$VERSION.dmg" >/dev/null 2>&1; then
  hdiutil create -volname "$APP_NAME" -srcfolder "$DMGDIR" -ov -format UDZO "$OUT/MTPBrowser-$VERSION.dmg" >/dev/null
fi
rm -rf "$DMGDIR"

echo "▸ pkg"
PKGROOT="$OUT/pkgroot"; rm -rf "$PKGROOT"; mkdir -p "$PKGROOT/Applications"
cp -R "$APP" "$PKGROOT/Applications/"
pkgbuild --root "$PKGROOT" --identifier "$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" Support/Info.plist)" \
  --version "$VERSION" --install-location / "$OUT/MTPBrowser-$VERSION.pkg" >/dev/null
rm -rf "$PKGROOT"

echo "✓ $APP"
echo "✓ $OUT/MTPBrowser-$VERSION.zip, $OUT/MTPBrowser-$VERSION.dmg, $OUT/MTPBrowser-$VERSION.pkg"
[[ "${OPEN:-1}" == "1" ]] && open "$APP" || true
