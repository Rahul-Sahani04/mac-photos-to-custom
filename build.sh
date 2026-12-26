#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="Photos Exporter.app"
mkdir -p .build/cache "$app/Contents/MacOS" "$app/Contents/Resources"
xcrun swiftc -swift-version 5 -module-cache-path "$PWD/.build/cache" -target arm64-apple-macos27.0 -O -parse-as-library Sources/*.swift -o .build/PhotosExporter
cp Info.plist "$app/Contents/"
mv -f .build/PhotosExporter "$app/Contents/MacOS/"
xcrun swift -module-cache-path "$PWD/.build/cache" Tools/Icon.swift "$app/Contents/Resources/Exporter.icns"
codesign --force --sign - --identifier local.rsahani.PhotosExporter "$app"
codesign --verify --strict "$app"
echo "Built $PWD/$app"
