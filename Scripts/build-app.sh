#!/bin/bash
# Builds PerchBrowser.app with SwiftPM (no full Xcode needed) and ad-hoc signs it.
# Usage: Scripts/build-app.sh [debug|release]   → build/PerchBrowser.app
#
# The SwiftPM scratch directory lives OUTSIDE the project on purpose: ~/Documents is often synced by
# iCloud, and SwiftPM's SQLite build database (".build/…/build.db") fails there with "disk I/O error".
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"

# SwiftUI macros (the Settings window) only resolve with Xcode's toolchain, not the Command Line Tools.
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
SCRATCH="${PERCH_SCRATCH:-$HOME/Library/Caches/PerchBrowser-build}"
mkdir -p "$SCRATCH"

swift build -c "$CONFIG" --scratch-path "$SCRATCH"
BIN="$(swift build -c "$CONFIG" --scratch-path "$SCRATCH" --show-bin-path)/PerchBrowser"

APP="build/PerchBrowser.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/PerchBrowser"

# --- Filter lists (content blocking) ----------------------------------------------------------------
# Bundled EasyList text files; the app converts them to WebKit rules at launch (see Blocklists.swift).
cp PerchBrowser/Blocklists/*.txt "$APP/Contents/Resources/"

# --- Reader mode ------------------------------------------------------------------------------------
# Mozilla Readability.js (Apache-2.0; see the notice in Blocklists/NOTICE.txt). Loaded by ReaderMode.swift.
cp PerchBrowser/Readability.js "$APP/Contents/Resources/"

# --- Icon -------------------------------------------------------------------------------------------
# 1) Flat fallback: always present, needs no Xcode.
cp PerchBrowser/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# 2) Layered Icon Composer icon (Default / Dark / Clear / Tinted styles). Compiled by `actool`, which ships with
#    Xcode but not with the Command Line Tools. If it is unavailable or fails, the flat icon above is used.
XCODE_DEV="${DEVELOPER_DIR:-}"
if [ -z "$XCODE_DEV" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    XCODE_DEV=/Applications/Xcode.app/Contents/Developer
fi
if [ -n "$XCODE_DEV" ]; then
    ICON_OUT="$(mktemp -d)"
    if DEVELOPER_DIR="$XCODE_DEV" xcrun actool PerchBrowser/AppIcon.icon \
           --compile "$ICON_OUT" --platform macosx --minimum-deployment-target 15.0 \
           --app-icon AppIcon --output-partial-info-plist "$ICON_OUT/partial.plist" >/dev/null 2>&1 \
       && [ -f "$ICON_OUT/Assets.car" ]; then
        cp "$ICON_OUT/Assets.car" "$APP/Contents/Resources/"
        [ -f "$ICON_OUT/AppIcon.icns" ] && cp "$ICON_OUT/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
        echo "Layered icon compiled (Assets.car)"
    else
        echo "note: layered icon not compiled; using the flat AppIcon.icns"
    fi
    rm -rf "$ICON_OUT"
fi

# Resolve the Xcode build variables used in Info.plist (single source of truth: project.pbxproj).
PBX="PerchBrowser.xcodeproj/project.pbxproj"
pbx_val() {
    awk -F'= ' -v k="$1" '$0 ~ k" = " { gsub(/;/, "", $2); print $2; exit }' "$PBX"
}
BUNDLE_ID="$(pbx_val PRODUCT_BUNDLE_IDENTIFIER)"
VERSION="$(pbx_val MARKETING_VERSION)"
BUILD_NUM="$(pbx_val CURRENT_PROJECT_VERSION)"

sed -e 's/\$(EXECUTABLE_NAME)/PerchBrowser/g' \
    -e 's/\$(PRODUCT_NAME)/PerchBrowser/g' \
    -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/${BUNDLE_ID}/g" \
    -e "s/\$(MARKETING_VERSION)/${VERSION}/g" \
    -e "s/\$(CURRENT_PROJECT_VERSION)/${BUILD_NUM}/g" \
    -e 's/\$(MACOSX_DEPLOYMENT_TARGET)/15.0/g' \
    PerchBrowser/Info.plist > "$APP/Contents/Info.plist"

codesign --force --sign - --entitlements PerchBrowser/PerchBrowser.entitlements "$APP" 2>/dev/null || codesign --force --sign - "$APP"
echo "Built $APP"
