# Shared by install.sh and uninstall.sh. Run as your login user from the project directory.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH
id=me.pmdarrow.QuietVPN
target=/Applications/QuietVPN.app
built="$PWD/.build/Xcode/Build/Products/Release/QuietVPN.app"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [[ "$(id -u)" == 0 ]]; then
    echo "Run as your login user. The script will request administrator access when needed." >&2
    exit 1
fi

as_needed() { if [[ -w /Applications ]]; then "$@"; else sudo "$@"; fi; }

quit_app() {
    pgrep -x QuietVPN >/dev/null || return 0
    echo "Quitting QuietVPN…"
    pkill -TERM -x QuietVPN || true
    for _ in $(seq 50); do pgrep -x QuietVPN >/dev/null || return 0; sleep 0.2; done
    echo "QuietVPN didn't quit. Quit it from the menu bar and try again." >&2
    exit 1
}

# Refuse to replace or delete anything at the target that isn't QuietVPN.
check_target() {
    [[ -e "$target" ]] || return 0
    local found
    found=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/Contents/Info.plist" 2>/dev/null || true)
    if [[ "$found" != "$id" ]]; then
        echo "$target exists but isn't QuietVPN. Move it away first." >&2
        exit 1
    fi
}
