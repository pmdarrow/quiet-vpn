#!/bin/bash
# Run as the intended login user. Only the fixed system installation steps need root.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "$(dirname "$0")/.."
label=me.pmdarrow.QuietVPN.helper
tool="/Library/PrivilegedHelperTools/$label"
plist="/Library/LaunchDaemons/$label.plist"
products="$PWD/.build/Xcode/Build/Products/Release"
# The app the helper will accept. Defaults to the build output; scripts/install.sh passes /Applications.
app="${2:-$products/QuietVPN.app}"
helper="$products/QuietVPNHelper"
user_id="$(id -u)"
if [[ "$user_id" == 0 ]]; then
    echo "Run as your login user. The script will request administrator access when needed." >&2
    exit 1
fi

unload_helper() {
    if sudo /bin/launchctl print "system/$label" > /dev/null 2>&1; then
        sudo /bin/launchctl bootout "system/$label"
    fi
}

case "${1:-}" in
    uninstall)
        unload_helper
        sudo /bin/rm -f "$plist" "$tool"
        echo "Removed QuietVPN's helper. The app and Keychain entry are unchanged."
        exit 0
        ;;
    check|install) ;;
    *) echo "Usage: scripts/helper.sh check|install|uninstall [QuietVPN.app]" >&2; exit 2 ;;
esac

release='!(entitlement["com.apple.security.get-task-allow"] exists)'
codesign --verify --strict -R="$release" "$app"
codesign --verify --strict -R="identifier \"$label\" and $release" "$helper"
hash=$(codesign -dv --verbose=4 "$app" 2>&1 | sed -n 's/^CDHash=//p')
[[ "$hash" =~ ^[a-f0-9]{40}$ ]] || { echo "Expected a single native app signature." >&2; exit 1; }
codesign --verify --strict -R="identifier \"me.pmdarrow.QuietVPN\" and cdhash H\"$hash\"" "$app"

config=$(mktemp "${TMPDIR:-/tmp}/QuietVPN.XXXXXXXX")
trap 'rm -f "$config"' EXIT
cat > "$config" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key>
    <array><string>$tool</string><string>$user_id</string><string>$hash</string></array>
    <key>MachServices</key><dict><key>$label</key><true/></dict>
    <key>RunAtLoad</key><true/>
    <key>ProcessType</key><string>Adaptive</string>
</dict>
</plist>
PLIST
plutil -lint -s "$config"
current() {
    cmp -s "$config" "$plist" && cmp -s "$helper" "$tool" &&
        launchctl print "system/$label" >/dev/null 2>&1
}
if [[ "$1" == check ]]; then
    echo "Verified app, helper, client signing requirement and launchd configuration."
    if current; then
        echo "This build's helper is installed and registered."
    else
        echo "This build needs scripts/helper.sh install before it can connect."
    fi
    exit 0
fi
if current; then
    echo "QuietVPN's helper is already installed for this build."
    exit 0
fi

if pgrep -x QuietVPN >/dev/null; then
    echo "Quit QuietVPN before installing the helper." >&2
    exit 1
fi
sudo -v
unload_helper
if [[ ! -d /Library/PrivilegedHelperTools ]]; then
    sudo /usr/bin/install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
fi
sudo /usr/bin/install -o root -g wheel -m 755 "$helper" "$tool"
sudo /usr/bin/install -o root -g wheel -m 644 "$config" "$plist"
codesign --verify --strict "$tool"
cmp "$helper" "$tool"
cmp "$config" "$plist"
sudo /bin/launchctl bootstrap system "$plist"
echo "Installed QuietVPN's helper for this build and user. No VPN connection was started."
