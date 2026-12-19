#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ! -e .deps/libOpenVPN.a || scripts/bootstrap.sh -nt .deps/libOpenVPN.a ]]; then
    scripts/bootstrap.sh
fi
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
