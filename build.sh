#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
APP="$PWD/PortLens.app"
CACHE="${TMPDIR:-/tmp}/PortLensSwiftCache"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$CACHE"
xcrun swiftc -O -module-cache-path "$CACHE" -target arm64-apple-macosx14.0 Source/*.swift -o "$APP/Contents/MacOS/PortLens" -framework SwiftUI -framework AppKit
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built: $APP"
