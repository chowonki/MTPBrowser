#!/bin/bash
cd "$(dirname "$0")"
echo "=== MTP Browser build $(date) ===" > build.log
osascript -e 'with timeout of 10 seconds' -e 'quit app "MTP Browser"' -e 'end timeout' 2>/dev/null; sleep 1
if pgrep -f "MTP Browser.app/Contents/MacOS/MTPBrowser" >/dev/null; then
  pkill -9 -f "MTP Browser.app/Contents/MacOS/MTPBrowser"; sleep 1
  for v in /Volumes/*; do mount | grep -q "on $v (webdav" && grep -q "127.0.0.1" <(mount | grep "on $v (webdav") && umount -f "$v" 2>/dev/null; done
fi
OPEN=0 bash ./build-app.sh 2>&1 | tee -a build.log
RC=${PIPESTATUS[0]}
echo "EXIT=$RC" >> build.log
if [ "$RC" = "0" ]; then : > debug.log; open --env MTP_LOG="$PWD/debug.log" --env MTP_SELFTEST="${MTP_SELFTEST:-0}" "build/MTP Browser.app"; fi
# Close this and earlier build Terminal windows once the shell has exited (no "terminate?" prompt).
( sleep 2; osascript -e 'tell application "Terminal" to close (every window whose name contains "build.command")' >/dev/null 2>&1 ) &
disown
exit 0
