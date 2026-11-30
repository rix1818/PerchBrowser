#!/bin/bash
# Builds a release PerchBrowser.app and installs it into /Applications.
# "Open at Login" only works from /Applications, so run this instead of opening build/ directly.
# Usage: Scripts/install-app.sh
set -euo pipefail
cd "$(dirname "$0")/.."

Scripts/build-app.sh release

# Quit a running copy so the new one replaces it cleanly.
pkill -x PerchBrowser 2>/dev/null || true
sleep 1

rm -rf /Applications/PerchBrowser.app
cp -R build/PerchBrowser.app /Applications/
echo "Installed /Applications/PerchBrowser.app"

open /Applications/PerchBrowser.app
