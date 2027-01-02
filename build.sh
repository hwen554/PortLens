#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
EXECUTABLE="$(/usr/bin/plutil -extract CFBundleExecutable raw Info.plist)"
APP="$PWD/$EXECUTABLE.app"
CACHE="${TMPDIR:-/tmp}/PortLensSwiftCache"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$CACHE"
xcrun swiftc -O -module-cache-path "$CACHE" -target arm64-apple-macosx14.0 Source/*.swift -o "$APP/Contents/MacOS/$EXECUTABLE" -framework SwiftUI -framework AppKit
cp Resources/Redis.svg Resources/Devicon-LICENSE.txt Resources/PortLensIcon.png Resources/AppIcon.icns "$APP/Contents/Resources/"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built: $APP"
