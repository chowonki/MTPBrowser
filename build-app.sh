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

# With the Developer ID certificate (paid team): embed the FSKit extension and sign for distribution.
# FSKIT=0 skips the extension; NOTARIZE=1 also notarizes and staples the app, dmg and pkg.
DEVID_APP="Developer ID Application: wonki cho (T998ZQDGUB)"
DEVID_PKG="Developer ID Installer: wonki cho (T998ZQDGUB)"
SIGN_ID=""
APP_ENTITLEMENTS=""
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$DEVID_APP"; then SIGN_ID="$DEVID_APP"; fi

if [[ -n "$SIGN_ID" && "${FSKIT:-1}" == "1" ]]; then
  echo "▸ FSKit extension (Developer ID)"
  ( cd FSExtension
    python3 gen_project.py >/dev/null
    rm -rf build/MTPFSHost.xcarchive build/export
    xcodebuild -project MTPFS.xcodeproj -scheme MTPFSHost -configuration Release -derivedDataPath build/dd \
      -archivePath build/MTPFSHost.xcarchive -allowProvisioningUpdates archive -quiet
    xcodebuild -exportArchive -archivePath build/MTPFSHost.xcarchive -exportPath build/export \
      -exportOptionsPlist exportOptions.plist -allowProvisioningUpdates -quiet )
  mkdir -p "$APP/Contents/Extensions"
  ditto FSExtension/build/export/MTPFSHost.app/Contents/Extensions/MTPFS.appex "$APP/Contents/Extensions/MTPFS.appex"
  # The stand-in host has the same bundle ID: its Developer ID profile grants the app
  # com.apple.developer.fskit.mount (mount under /Volumes so Finder lists the phone).
  cp FSExtension/build/export/MTPFSHost.app/Contents/embedded.provisionprofile "$APP/Contents/embedded.provisionprofile"
  APP_ENTITLEMENTS=Support/MTPBrowser.entitlements
  # Every copy of the extension that LaunchServices sees is a candidate FSKit may launch, and copies in
  # build folders break it. Unregister and delete the intermediates; only the installed app should count.
  LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  for p in FSExtension/build/export/MTPFSHost.app \
           FSExtension/build/dd/Build/Intermediates.noindex/ArchiveIntermediates/MTPFSHost/InstallationBuildProductsLocation/Applications/MTPFSHost.app; do
    [ -e "$p" ] && "$LSREG" -u "$PWD/$p" 2>/dev/null || true
  done
  rm -rf FSExtension/build/export FSExtension/build/MTPFSHost.xcarchive FSExtension/build/dd/Build/Intermediates.noindex/ArchiveIntermediates
fi

notarize() {  # $1 = file to submit (zip/dmg/pkg)
  echo "  notarizing $(basename "$1")…"
  xcrun notarytool submit "$1" --keychain-profile AppsPad --wait | grep -E "status:" | tail -1
}

if [[ -n "$SIGN_ID" ]]; then
  echo "▸ codesign ($SIGN_ID)"
  # The extension keeps its own signature (and provisioning profile); sign only the app around it.
  codesign --force --options runtime --timestamp ${APP_ENTITLEMENTS:+--entitlements "$APP_ENTITLEMENTS"} --sign "$SIGN_ID" "$APP"
  codesign --verify --deep --strict "$APP"
  if [[ "${NOTARIZE:-0}" == "1" ]]; then
    ditto -c -k --keepParent "$APP" "$OUT/notarize-app.zip"
    notarize "$OUT/notarize-app.zip"; rm -f "$OUT/notarize-app.zip"
    xcrun stapler staple "$APP" >/dev/null
  fi
else
  echo "▸ codesign (ad-hoc)"
  codesign --force --deep --sign - "$APP"
fi

echo "▸ packaging"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Support/Info.plist)
rm -f "$OUT/MTPBrowser-$VERSION.zip" "$OUT/MTPBrowser-$VERSION.dmg" "$OUT/MTPBrowser-$VERSION.pkg"
ditto -c -k --keepParent "$APP" "$OUT/MTPBrowser-$VERSION.zip"
DMGDIR="$OUT/dmg"; rm -rf "$DMGDIR"; mkdir -p "$DMGDIR"
cp -R "$APP" "$DMGDIR/"; ln -s /Applications "$DMGDIR/Applications"
# macOS 27+: diskutil image (hdiutil create is deprecated); older systems fall back to hdiutil.
if ! diskutil image create from --format UDZO --volumeName "$APP_NAME" "$DMGDIR" "$OUT/MTPBrowser-$VERSION.dmg" >/dev/null 2>&1; then
  hdiutil create -volname "$APP_NAME" -srcfolder "$DMGDIR" -ov -format UDZO "$OUT/MTPBrowser-$VERSION.dmg" >/dev/null
fi
rm -rf "$DMGDIR"
if [[ -n "$SIGN_ID" ]]; then codesign --force --timestamp --sign "$SIGN_ID" "$OUT/MTPBrowser-$VERSION.dmg"; fi

echo "▸ pkg"
PKGROOT="$OUT/pkgroot"; rm -rf "$PKGROOT"; mkdir -p "$PKGROOT/Applications"
cp -R "$APP" "$PKGROOT/Applications/"
PKGSIGN=()
if [[ -n "$SIGN_ID" ]] && security find-identity -v 2>/dev/null | grep -q "$DEVID_PKG"; then PKGSIGN=(--sign "$DEVID_PKG" --timestamp); fi
# Always install into /Applications (not over a copy found elsewhere, e.g. ~/Applications), and
# quit a running app first (Support/pkg-scripts: preinstall quits it, postinstall reopens it).
COMPONENTS="$OUT/components.plist"
pkgbuild --analyze --root "$PKGROOT" "$COMPONENTS" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$COMPONENTS"
pkgbuild --root "$PKGROOT" --component-plist "$COMPONENTS" --scripts Support/pkg-scripts --identifier "$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" Support/Info.plist)" \
  --version "$VERSION" --install-location / "${PKGSIGN[@]}" "$OUT/MTPBrowser-$VERSION.pkg" >/dev/null
rm -rf "$PKGROOT" "$COMPONENTS"

if [[ -n "$SIGN_ID" && "${NOTARIZE:-0}" == "1" ]]; then
  notarize "$OUT/MTPBrowser-$VERSION.dmg"; xcrun stapler staple "$OUT/MTPBrowser-$VERSION.dmg" >/dev/null
  if [[ ${#PKGSIGN[@]} -gt 0 ]]; then notarize "$OUT/MTPBrowser-$VERSION.pkg"; xcrun stapler staple "$OUT/MTPBrowser-$VERSION.pkg" >/dev/null; fi
fi

# The app in build/ carries the extension too; keep it out of LaunchServices (install it to use it).
[ -d "$APP/Contents/Extensions" ] && /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$PWD/$APP" 2>/dev/null || true

echo "✓ $APP"
echo "✓ $OUT/MTPBrowser-$VERSION.zip, $OUT/MTPBrowser-$VERSION.dmg, $OUT/MTPBrowser-$VERSION.pkg"
[[ "${OPEN:-1}" == "1" ]] && open "$APP" || true
