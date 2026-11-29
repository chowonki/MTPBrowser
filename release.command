#!/bin/bash
# Builds fresh and publishes a GitHub release (dmg + pkg + zip) with the gh CLI on this Mac.
cd "$(dirname "$0")"
exec > release.log 2>&1
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.homebrew/bin:$PATH"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Support/Info.plist)
TAG="v$VERSION"
echo "=== release $TAG $(date) ==="
osascript -e 'with timeout of 10 seconds' -e 'quit app "MTP Browser"' -e 'end timeout' 2>/dev/null; sleep 1
OPEN=0 bash ./build-app.sh || { echo "BUILD_FAILED"; echo "EXIT=1"; exit 1; }
if ! command -v gh >/dev/null; then echo "NO_GH"; echo "EXIT=2"; exit 2; fi
gh auth status || { echo "GH_NOT_LOGGED_IN"; echo "EXIT=3"; exit 3; }
gh release create "$TAG" --repo chowonki/MTPBrowser --target main --title "MTP 브라우저 $VERSION" \
  --notes-file RELEASE_NOTES.md \
  "build/MTPBrowser-$VERSION.dmg" "build/MTPBrowser-$VERSION.pkg" "build/MTPBrowser-$VERSION.zip"
echo "EXIT=$?"
open -g "build/MTP Browser.app" --env MTP_LOG="$PWD/debug.log"
( sleep 2; osascript -e 'tell application "Terminal" to close (every window whose name contains ".command")' >/dev/null 2>&1 ) &
disown
exit 0
