#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/bootstrap.sh
if [[ ! -f App/AppIcon.icns || App/Icon.swift -nt App/AppIcon.icns ]]; then
    scripts/icon.sh
fi
xcodegen generate
# The build number counts commits, so every installed build has a distinct, increasing number.
build=$(git rev-list --count HEAD 2>/dev/null || echo 1)
xcodebuild -quiet -project QuietVPN.xcodeproj -scheme QuietVPN -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$PWD/.build/Xcode" \
    ARCHS="$(uname -m)" CURRENT_PROJECT_VERSION="$build" "$@" build
products=.build/Xcode/Build/Products/Release
codesign --verify --strict "$products/QuietVPN.app"
codesign --verify --strict "$products/QuietVPNHelper"
# Catch a stale link even if Xcode reused an existing executable.
expected=$(head -n 1 .deps/libOpenVPN.inputs)
linked=$(strings -a "$products/QuietVPN.app/Contents/MacOS/QuietVPN" | awk '/^OpenSSL [0-9]+\./ {print $2}' | sort -u)
if [[ "$linked" != "$expected" ]]; then
    echo "Expected OpenSSL $expected in QuietVPN, found '${linked:-none}'. Rebuild with scripts/build.sh clean." >&2
    exit 1
fi
echo "Verified QuietVPN with OpenSSL $linked"
