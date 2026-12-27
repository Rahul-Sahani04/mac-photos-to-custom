#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build/cache
tmp=$(mktemp -d "$PWD/.build/test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -module-cache-path "$PWD/.build/cache" -swift-version 5 -O -parse-as-library Sources/{Library,Engine,Storage,Media,Performance,Cleanup}.swift Tests/Tests.swift -o "$tmp/tests"
ffmpeg -loglevel error -f lavfi -i 'testsrc2=s=3840x2160:r=24' -f lavfi -i 'sine=frequency=440' -t 1 -c:v libx264 -preset ultrafast -crf 10 -c:a aac "$tmp/landscape.mov"
ffmpeg -loglevel error -display_rotation 90 -i "$tmp/landscape.mov" -c copy "$tmp/source.mov"
ffmpeg -loglevel error -i "$tmp/source.mov" -frames:v 1 -q:v 1 "$tmp/test.jpg"
ffmpeg -loglevel error -i "$tmp/source.mov" -frames:v 1 -vf 'scale=400:-1,format=rgba' "$tmp/test.png"
if [[ "${1:-}" == "--window" ]]; then
    app=".build/Exporter Checks.app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$tmp"/{test.jpg,test.png,source.mov} "$app/Contents/Resources/"
    sed -e 's/PhotosExporter/ExporterChecks/g' -e 's/Photos Exporter/Exporter Checks/g' -e '/NSPhotoLibraryUsageDescription/d' -e '/CFBundleIconFile/d' Info.plist > "$app/Contents/Info.plist"
    xcrun swiftc -module-cache-path "$PWD/.build/cache" -swift-version 5 -O -parse-as-library -DGUI_TEST Sources/Dashboard.swift Sources/CleanupReview.swift Sources/Model.swift Sources/{Library,Engine,Storage,Media,Performance,Cleanup}.swift Tests/Tests.swift -o "$app/Contents/MacOS/ExporterChecks"
    codesign --force --sign - "$app"
    echo "Open $app to run the native tests."
else
    "$tmp/tests" "$tmp" "${1:-}"
fi
