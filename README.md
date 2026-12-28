# QuietVPN

QuietVPN is a menu bar VPN client for CloudConnexa on Apple Silicon Macs running macOS 26. It replaces OpenVPN Connect for day-to-day use.

<img src="docs/screenshot.png" alt="QuietVPN menu while connected" width="231">

## Why

OpenVPN Connect works, but it's noisy:

- It drops the connection and waits for you to click Connect again.
- Every reconnect opens a browser tab for Google sign-in.
- It sends all of your DNS lookups through the VPN, not just the internal ones.

QuietVPN stays connected and stays out of the way. It starts at login, connects on its own, and reconnects after sleep, network changes and drops. Google sign-in runs in a hidden window. The window appears only when Google really needs you, for example for a password or a 2FA code. With a [passkey or 1Password](#google-sign-in), you only approve a prompt instead. Once you list your internal domains, such as `db.example.com`, only lookups for those go to the VPN's DNS server. Everything else uses your normal DNS.

## Install

You need Xcode 27 and Homebrew. Run this as your login user from the project directory.

```sh
scripts/install.sh
```

This builds a release and copies it to `/Applications/QuietVPN.app`. It also installs the privileged helper and opens the app. Run it again to update. It quits the running app first.

QuietVPN uses Homebrew's `openssl@3` on the 3.5 LTS branch, starting at 3.5.10. If you already have an older patch or OpenSSL 3.6, run `brew upgrade openssl@3` first. OpenSSL is built into the app, so rerun `scripts/install.sh` after each update. The build and test scripts check the static libraries for changes, and the release build verifies the OpenSSL version in the executable.

The app is signed locally ("ad hoc"), so each build has a new signature, and the helper trusts only the build it was installed for. That's why updating asks for your administrator password.

### Google sign-in

Google asks you to prove it's you from time to time, often about once a week for work accounts. QuietVPN signs in from its own private window, so it can't use the login or passkeys saved in your browser. The first time Google asks, choose how to sign in:

- **Passkey**. Sign in to Google once and press **Create a passkey**. After that, you approve with Touch ID or your Mac password. It works only on this Mac. Your company's Google settings may not allow passkeys.
- **1Password**. QuietVPN finds the login for your VPN profile's Google account. It requests the password and 2FA code separately as Google asks for each. You may see more than one 1Password approval prompt. This needs the 1Password app, its command-line tool (`brew install 1password-cli`) and **Integrate with 1Password CLI** turned on in 1Password's Developer settings. macOS also asks to let QuietVPN access data from other apps, which is how it reaches 1Password. Google may also send a prompt to your phone, which you can ignore.

**Sign In Manually** shows Google's page so you can enter your password and 2FA code yourself. QuietVPN offers the choice again the next time Google asks. To switch, use **Google Sign-In…** in the menu. You can set up both and switch without setting either up again. **Remove…** makes QuietVPN forget one. After removing a passkey, also remove it on [Google's passkey page](https://myaccount.google.com/signinoptions/passkeys).

### Development

```sh
scripts/build.sh                 # build into .build/Xcode/Build/Products/Release
scripts/helper.sh install        # install the helper for that build (rerun after every build)
open .build/Xcode/Build/Products/Release/QuietVPN.app
scripts/test.sh                  # offline tests
```

`project.yml` generates the Xcode project, via XcodeGen. `App/Icon.swift` draws the menu bar and app icons, and `scripts/icon.sh` rebuilds `App/AppIcon.icns` from it.

## Uninstall

```sh
scripts/uninstall.sh
```

This removes the app, its login item, the helper, its settings, its passkey and its log. If you made a passkey, remove it on [Google's passkey page](https://myaccount.google.com/signinoptions/passkeys) too. To also clear the saved Google session, delete `~/Library/WebKit/me.pmdarrow.QuietVPN` and `~/Library/HTTPStorages/me.pmdarrow.QuietVPN*`.

## How it works

- **Profiles** are read from OpenVPN Connect (`~/Library/Application Support/OpenVPN Connect/profiles`) on every connection. Import there once, then pick it from the **Profile** submenu.
- **Settings** (chosen profile, internal domains, Google account, menu options) live in `defaults read me.pmdarrow.QuietVPN`. Nothing goes in the Keychain.
- **Google sign-in** runs in a hidden WebKit window with its own session, separate from your browser. QuietVPN remembers and selects accounts only on `https://accounts.google.com`. If Google only wants that account confirmed, QuietVPN presses Next for you. While it answers with a passkey or 1Password, the window is on screen but fully transparent, because Google's page stops partway otherwise. QuietVPN reloads CloudConnexa’s last page once if it hangs. If a page still stalls or needs input, the window shows the current hostname in its title. WebKit stores cookies under `~/Library`. QuietVPN never saves your password.
- **Google passkey** (optional) is QuietVPN's own, separate from any in your browser or password manager. This Mac's Secure Enclave holds the key, which can't be copied to another Mac. macOS asks for Touch ID or your Mac password before each use, and may accept a Touch ID unlock from the last few minutes. QuietVPN uses it only on `https://accounts.google.com`. It works for your whole Google account, not just the VPN.
- **1Password** (optional) uses the `op` tool after QuietVPN verifies its signature. Setup searches login summaries, checks the username and password field metadata, and discards the output of a test code request. QuietVPN saves the chosen item's IDs and the Google account. At sign-in it verifies the account before each request and handles the password or current code in memory, once per step, only on `https://accounts.google.com`. It never requests the full item, notes or the secret used to generate codes.
- **Split DNS**: only the domains listed in the **Internal Domains** window resolve through the VPN, via a temporary macOS resolver entry. The list starts empty, which sends all lookups through the VPN, like OpenVPN Connect. Add your network's internal zones to switch to split DNS. Your normal DNS settings are untouched.
- **Tunnel**: OpenVPN 3 Core runs in the app. A root helper, started by launchd at boot, creates the `utun` interface, routes for the VPN's private ranges and the DNS entry. It only accepts this app build from your user, never sees your profile or sign-in, and cleans up on disconnect.
- **CloudConnexa**: For interoperability testing, QuietVPN identifies itself as OpenVPN Connect 3.9.1 (6051). It shares device info when asked and answers posture checks (client info, local time, antivirus).
- **Antivirus checks** currently support the CrowdStrike Falcon sensor on macOS. QuietVPN checks the running sensor's system extension path and code signature before reporting its name, executable path and status. It refuses unknown process filters, including requests that mix supported and unsupported filters. A gateway that requires another antivirus product or an unsupported check may prevent sign-in.

## Troubleshooting

If QuietVPN reports “Sign-in blocked: unexpected destination”, it stopped the connection without retrying. Sign-in pages, redirects and pop-ups must use HTTPS on the standard port at `auth.openvpn.com`, `sso-backend.openvpn.com`, `accounts.google.com` or your own CloudConnexa host. QuietVPN also allows the main page to pass through `/accounts/SetSID` on `accounts.youtube.com` and specific regional accounts hosts from a local copy of [Google's domain list](https://www.google.com/supported_domains). It never fills credentials on those hosts. QuietVPN blocks untrusted embedded frames without interrupting the main page. It reads the CloudConnexa host from `OVPN_FRIENDLY_PROFILE_NAME` in the selected profile. Check that the profile came from your organization and still names the correct host.

To see what QuietVPN did and why it disconnected:

```sh
tail -n 100 ~/Library/Logs/QuietVPN.log
```

Sign-in logs record stages such as “Google” and “VPN callback”, blocked loads and error codes. They omit hostnames, paths, parameters, cookie names and account details. You can still check the hostname in the sign-in window title. Older entries move to `QuietVPN.old.log`, up to 1 MB per file. Updating leaves existing entries intact, so review older logs before sharing them.

To see why a gateway rejects the connection without changing any network settings:

```sh
/Applications/QuietVPN.app/Contents/MacOS/QuietVPN --trace-gateway --summary [profile.ovpn]
```

Leave out `--summary` to see the raw gateway messages. Treat that output as sensitive. To check DNS while connected, run `scutil --dns`. With internal domains set, you should see a resolver for each of them and an unchanged default resolver. With an empty list, the VPN's DNS server is the default resolver.

## License

QuietVPN is released under the [MIT License](LICENSE). The build downloads and links third-party libraries under their own licenses: OpenVPN 3 Core (used under MPL 2.0), Asio (Boost Software License), OpenSSL 3.5 LTS (Apache 2.0) and LZ4 (BSD).
