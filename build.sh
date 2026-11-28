#!/bin/bash
# Builds build/Archive Folders.app. Pass "install" to also copy it to /Applications.
set -euo pipefail
cd "$(dirname "$0")"

# SwiftUI's macros ship with Xcode, not the Command Line Tools.
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

NAME="Archive Folders"
APP="build/$NAME.app"
TARGET="$(uname -m)-apple-macos14.0"

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

if [[ -f Tools/IconRenderer/main.swift ]]; then
    xcrun swiftc -O -target "$TARGET" Tools/IconRenderer/main.swift -o build/icon-renderer
    build/icon-renderer build/AppIcon.iconset
    iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
fi

xcrun swiftc -O -swift-version 5 -parse-as-library -target "$TARGET" \
    -import-objc-header Sources/Bridging.h -larchive \
    Sources/*.swift -o "$APP/Contents/MacOS/ArchiveFolders"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "install" ]]; then
    osascript -e 'quit app "Archive Folders"' 2>/dev/null || true
    rm -rf "/Applications/$NAME.app"
    cp -R "$APP" /Applications/
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/$NAME.app"
    /System/Library/CoreServices/pbs -update
    echo "Installed /Applications/$NAME.app"
fi
