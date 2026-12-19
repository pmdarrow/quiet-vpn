#!/bin/bash
# Build a release and install it like any other app: QuietVPN.app in /Applications plus its helper.
# Run as your login user. sudo is used only for the helper, or if /Applications isn't writable.
cd "$(dirname "$0")/.."
source scripts/common.sh

cdhash() { codesign -dv --verbose=4 "$1" 2>&1 | sed -n 's/^CDHash=//p'; }

check_target

# Build tools and libraries from Homebrew. Only missing ones are installed; nothing is upgraded.
if ! command -v brew >/dev/null; then
    echo "Install Homebrew first: https://brew.sh" >&2
    exit 1
fi
missing=()
for formula in xcodegen gh openssl@3 lz4; do
    brew list --formula "$formula" >/dev/null 2>&1 || missing+=("$formula")
done
if (( ${#missing[@]} )); then
    echo "Installing ${missing[*]} with Homebrew…"
    brew install "${missing[@]}"
fi

scripts/build.sh
quit_app

# Copy next to the destination, check it, then swap it in so a failed copy never leaves a broken app.
staging="/Applications/.QuietVPN.app.installing"
as_needed rm -rf "$staging"
as_needed ditto "$built" "$staging"
codesign --verify --strict "$staging"
if [[ "$(cdhash "$staging")" != "$(cdhash "$built")" ]]; then
    as_needed rm -rf "$staging"
    echo "The copied app doesn't match the build." >&2
    exit 1
fi
as_needed rm -rf "$target"
as_needed mv "$staging" "$target"

# Point Launch Services, the login item and the helper at the installed copy, not the build folder.
"$built/Contents/MacOS/QuietVPN" --unregister-login-item || true
"$lsregister" -u "$built" 2>/dev/null || true
"$lsregister" -f "$target"
scripts/helper.sh install "$target"

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$target/Contents/Info.plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$target/Contents/Info.plist")
echo "Installed QuietVPN $version ($build) in /Applications."
open "$target"
