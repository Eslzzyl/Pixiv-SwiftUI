#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
if (( $# )); then
    products=$1
else
    args=(-project Pixiv-SwiftUI.xcodeproj -scheme Pixiv-SwiftUI -configuration Debug -destination platform=macOS -disableAutomaticPackageResolution -skipPackageUpdates SWIFT_EMIT_LOC_STRINGS=NO)
    xcodebuild "${args[@]}" -quiet build
    products=$(xcodebuild "${args[@]}" -showBuildSettings | awk '/^    BUILT_PRODUCTS_DIR = / && !found {sub(/^    BUILT_PRODUCTS_DIR = /, ""); print; found=1}')
fi
libdir="$products/Pixiv-SwiftUI.app/Contents/MacOS"
tmp=$(mktemp -d)
trap 'rm -f "$tmp/checks"; rmdir "$tmp"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -I "$products" -Xlinker -rpath -Xlinker "$libdir" \
    "$libdir/Pixiv-SwiftUI.debug.dylib" scripts/NetworkChecks.swift -o "$tmp/checks"
"$tmp/checks" -pixivImageDomain pixiv-origin
