#!/bin/zsh
# JasoGuard.app 을 build/ 아래에 만든다.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/JasoGuard.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
swiftc -O -swift-version 5 Sources/main.swift \
    -framework Cocoa -framework ServiceManagement \
    -o "$APP/Contents/MacOS/JasoGuard"
codesign --force --sign - "$APP"
echo "built: $APP"
