#!/bin/bash
# Builds build/Archive Folders.app. Pass "install" to also copy it to /Applications.
# Signs ad hoc unless --bundle-id or --cert IDENTITY is given.
set -euo pipefail
cd "$(dirname "$0")"

USAGE="Usage: $0 [install] [--adhoc | --bundle-id | --cert IDENTITY]"
INSTALL=false
# Signing: ad hoc by default. Permissions (Accessibility, Keychain) are tied to the designated requirement:
#   --adhoc      the build's hash, so they are lost on every rebuild
#   --bundle-id  ad hoc, with the bundle identifier as the requirement
#   --cert       IDENTITY, a certificate in the keychain
SIGN_MODE=adhoc
SIGN_IDENTITY=
while [[ $# -gt 0 ]]; do
    case "$1" in
        install) INSTALL=true ;;
        --adhoc) SIGN_MODE=adhoc ;;
        --bundle-id) SIGN_MODE=bundle-id ;;
        --cert)
            [[ $# -ge 2 ]] || { echo "$USAGE" >&2; exit 2; }
            SIGN_MODE=cert
            SIGN_IDENTITY=$2
            shift
            ;;
        *) echo "$USAGE" >&2; exit 2 ;;
    esac
    shift
done

# Signs the bundle or binary $1 as SIGN_MODE says; further arguments go to codesign.
sign() {
    local target=$1
    shift
    case "$SIGN_MODE" in
        adhoc) codesign --force --sign - "$@" "$target" ;;
        cert) codesign --force --sign "$SIGN_IDENTITY" "$@" "$target" ;;
        bundle-id)
            local id="" args=("$@") i
            if [[ -d "$target" ]]; then
                id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$target/Contents/Info.plist")
            fi
            for ((i = 0; i < ${#args[@]}; i++)); do
                [[ "${args[i]}" == --identifier ]] && id=${args[i + 1]}
            done
            codesign --force --sign - --requirements "=designated => identifier \"$id\"" "$@" "$target"
            ;;
    esac
}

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

# Finder extension: New Zip Archive in the right-click menu. Finder only loads it sandboxed.
MENU="$APP/Contents/PlugIns/FinderMenu.appex"
mkdir -p "$MENU/Contents/MacOS"
xcrun swiftc -O -swift-version 5 -parse-as-library -application-extension -module-name FinderMenu -target "$TARGET" \
    -framework FinderSync -Xlinker -e -Xlinker _NSExtensionMain \
    FinderMenu/FinderMenu.swift Sources/FinderMenuRequest.swift -o "$MENU/Contents/MacOS/FinderMenu"
cp FinderMenu/Info.plist "$MENU/Contents/Info.plist"
sign "$MENU" --entitlements FinderMenu/FinderMenu.entitlements

sign "$APP"
echo "Built $APP"

if $INSTALL; then
    osascript -e 'quit app "Archive Folders"' 2>/dev/null || true
    rm -rf "/Applications/$NAME.app"
    cp -R "$APP" /Applications/
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/$NAME.app"
    /System/Library/CoreServices/pbs -update

    # Register and turn on the Finder extension. Replacing the app can drop the registration a moment later, so this
    # repeats until it is listed as on ("+"). Finder then starts the new version by itself.
    EXTENSION=local.morris.archive-folders.finder-menu
    pkill -x FinderMenu || true
    REGISTERED=false
    for _ in {1..10}; do
        pluginkit -a "/Applications/$NAME.app/Contents/PlugIns/FinderMenu.appex" || true
        pluginkit -e use -i "$EXTENSION" || true
        sleep 1
        if [[ "$(pluginkit -m -i "$EXTENSION")" == *+* ]]; then REGISTERED=true; break; fi
    done
    if ! $REGISTERED; then
        echo "The Finder extension could not be turned on. Turn it on in System Settings > General > Login Items & Extensions." >&2
        exit 1
    fi
    echo "Registered the Services items and the Finder extension"
    echo "Installed /Applications/$NAME.app"
fi
