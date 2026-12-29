#!/bin/bash
# Builds a release PerchBrowser.app and installs it into /Applications.
# "Open at Login" only works from /Applications, so run this instead of opening build/ directly.
# Usage: Scripts/install-app.sh
set -euo pipefail
cd "$(dirname "$0")/.."

Scripts/build-app.sh release

# Quit a running copy so the new one replaces it cleanly. Ask politely first so it saves its tabs
# (applicationWillTerminate); force-kill only if it is still running after a few seconds.
if pgrep -x PerchBrowser >/dev/null; then
    osascript -e 'tell application "PerchBrowser" to quit' 2>/dev/null || true
    for _ in 1 2 3 4 5 6; do pgrep -x PerchBrowser >/dev/null || break; sleep 0.5; done
    pkill -x PerchBrowser 2>/dev/null || true
fi

rm -rf /Applications/PerchBrowser.app
cp -R build/PerchBrowser.app /Applications/
echo "Installed /Applications/PerchBrowser.app"

open /Applications/PerchBrowser.app
