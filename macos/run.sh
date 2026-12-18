#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_TYPE="debug"
OPEN_IN_BG=false
INSTALL_APP=false

for arg in "$@"; do
    case "$arg" in
        release) BUILD_TYPE="release" ;;
        --open) OPEN_IN_BG=true ;;
        --install) INSTALL_APP=true ;;
    esac
done

cd "$SCRIPT_DIR"
if [[ "$BUILD_TYPE" == "release" ]]; then
    swift build -c release
    BIN_PATH="$SCRIPT_DIR/.build/release/OrpheusApp"
else
    swift build
    BIN_PATH="$SCRIPT_DIR/.build/debug/OrpheusApp"
fi

APP_BUNDLE="$SCRIPT_DIR/.build/Orpheus.app"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$SCRIPT_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/OrpheusApp"
cp "$SCRIPT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
cp "$SCRIPT_DIR/Resources/logo.png" "$APP_BUNDLE/Contents/Resources/logo.png"
codesign --force --deep --sign - --identifier com.norbey.orpheus "$APP_BUNDLE"
touch "$APP_BUNDLE"

TARGET_APP="$APP_BUNDLE"
if $INSTALL_APP; then
    INSTALLED_APP="/Applications/Orpheus.app"
    rm -rf "$INSTALLED_APP"
    ditto "$APP_BUNDLE" "$INSTALLED_APP"
    touch "$INSTALLED_APP"
    TARGET_APP="$INSTALLED_APP"
    echo "Installed $INSTALLED_APP"
fi

if $OPEN_IN_BG; then
    open --env "ORPHEUS_REPO_PATH=$REPO_DIR" "$TARGET_APP"
else
    export ORPHEUS_REPO_PATH="$REPO_DIR"
    exec "$TARGET_APP/Contents/MacOS/OrpheusApp"
fi
