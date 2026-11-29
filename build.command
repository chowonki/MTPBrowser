#!/bin/bash
cd "$(dirname "$0")"
echo "=== MTP Browser build $(date) ===" > build.log
osascript -e 'quit app "MTP Browser"' 2>/dev/null; sleep 1
OPEN=0 bash ./build-app.sh 2>&1 | tee -a build.log
RC=${PIPESTATUS[0]}
echo "EXIT=$RC" >> build.log
if [ "$RC" = "0" ]; then : > debug.log; open --env MTP_LOG="$PWD/debug.log" --env MTP_SELFTEST="${MTP_SELFTEST:-0}" "build/MTP Browser.app"; fi
