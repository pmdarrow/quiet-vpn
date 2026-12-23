#!/bin/bash
# Remove QuietVPN: the app in /Applications, its login item, the helper, its settings and its log.
# The Google sign-in cookies are kept; see the README to remove them.
cd "$(dirname "$0")/.."
source scripts/common.sh

check_target
quit_app
if [[ -e "$target" ]]; then
    "$target/Contents/MacOS/QuietVPN" --unregister-login-item || true
fi
scripts/helper.sh uninstall
if [[ -e "$target" ]]; then
    "$lsregister" -u "$target" 2>/dev/null || true
    as_needed rm -rf "$target"
fi
defaults delete "$id" 2>/dev/null || true
rm -f "$HOME/Library/Logs/QuietVPN.log" "$HOME/Library/Logs/QuietVPN.old.log"
echo "Removed QuietVPN, its settings and its log. The Google session is unchanged."
