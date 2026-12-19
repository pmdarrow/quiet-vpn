#!/bin/bash
# Builds App/AppIcon.icns from the icon drawing in App/Icon.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -module-cache-path .build/Modules App/Icon.swift scripts/icon/main.swift -o "$work/render"
"$work/render" "$work/AppIcon.iconset"
iconutil -c icns "$work/AppIcon.iconset" -o App/AppIcon.icns
