#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

CONFIG="${1:-debug}"

swift build -c "$CONFIG"

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
APP_DIR="$ROOT_DIR/build/SmartConnectMac.app"
CONTENTS="$APP_DIR/Contents"

rm -rf "$APP_DIR"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Frameworks" "$CONTENTS/Resources" "$CONTENTS/Helpers"

ICON_PATH="$ROOT_DIR/Sources/SmartConnectMac/Resources/AppIcon.icns"
if [ ! -f "$ICON_PATH" ] || [ "$ROOT_DIR/Scripts/generate-app-icon.swift" -nt "$ICON_PATH" ]; then
    swift "$ROOT_DIR/Scripts/generate-app-icon.swift" "$ICON_PATH"
fi

cp "$BIN_DIR/SmartConnectMac" "$CONTENTS/MacOS/SmartConnectMac"
cp "$BIN_DIR/SmartConnectDockProxy" "$CONTENTS/Helpers/SmartConnectDockProxy"
chmod +x "$CONTENTS/Helpers/SmartConnectDockProxy"
cp -R "$BIN_DIR/WebRTC.framework" "$CONTENTS/Frameworks/WebRTC.framework"
cp "$ROOT_DIR/Sources/SmartConnectMac/Resources/Info.plist" "$CONTENTS/Info.plist"
cp "$ICON_PATH" "$CONTENTS/Resources/AppIcon.icns"

if ! otool -l "$CONTENTS/MacOS/SmartConnectMac" | grep -q '@executable_path/../Frameworks'; then
    install_name_tool -add_rpath '@executable_path/../Frameworks' "$CONTENTS/MacOS/SmartConnectMac"
fi

codesign --force --sign - "$CONTENTS/Frameworks/WebRTC.framework"
codesign --force --sign - "$CONTENTS/Helpers/SmartConnectDockProxy"
codesign --force --sign - "$APP_DIR"
touch "$APP_DIR"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" || true

echo "Built $APP_DIR"
