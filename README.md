# QuietVPN

QuietVPN is a menu bar VPN client for CloudConnexa on Apple Silicon Macs running macOS 26. It replaces OpenVPN Connect for day-to-day use.

<img src="docs/screenshot.png" alt="QuietVPN menu while connected" width="231">

## Why

OpenVPN Connect works, but it's noisy:

- It drops the connection and waits for you to click Connect again.
- Every reconnect opens a browser tab for Google sign-in.
- It sends all of your DNS lookups through the VPN, not just the internal ones.

QuietVPN stays connected and stays out of the way. It starts at login, connects on its own, and reconnects after sleep, network changes and drops. Google sign-in runs in a hidden window. The window appears only when Google really needs you, for example for a password or a 2FA code. Once you list your internal domains, such as `db.example.com`, only lookups for those go to the VPN's DNS server. Everything else uses your normal DNS.

## Install

You need Xcode 27 and Homebrew. Run this as your login user from the project directory.

```sh
scripts/install.sh
```

This builds a release and copies it to `/Applications/QuietVPN.app`. It also installs the privileged helper and opens the app. Run it again to update. It quits the running app first.

The app is signed locally ("ad hoc"), so each build has a new signature, and the helper trusts only the build it was installed for. That's why updating asks for your administrator password.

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

This removes the app, its login item, the helper and its settings. To also clear the saved Google session, delete `~/Library/WebKit/me.pmdarrow.QuietVPN` and `~/Library/HTTPStorages/me.pmdarrow.QuietVPN*`.

## How it works

- **Profiles** are read from OpenVPN Connect (`~/Library/Application Support/OpenVPN Connect/profiles`) on every connection. Import there once, then pick it from the **Profile** submenu.
- **Settings** (chosen profile, internal domains, Google account, menu options) live in `defaults read me.pmdarrow.QuietVPN`. Nothing goes in the Keychain.
- **Google sign-in** runs in a hidden WebKit window with its own session, separate from your browser. It reuses the account you first signed in with and only appears if Google asks for a password or code. Cookies are stored under `~/Library`; your password never is.
- **Split DNS**: only the domains listed in the **Internal Domains** window resolve through the VPN, via a temporary macOS resolver entry. The list starts empty, which sends all lookups through the VPN, like OpenVPN Connect. Add your network's internal zones to switch to split DNS. Your normal DNS settings are untouched.
- **Tunnel**: OpenVPN 3 Core runs in the app. A root helper, started by launchd at boot, creates the `utun` interface, routes for the VPN's private ranges and the DNS entry. It only accepts this app build from your user, never sees your profile or sign-in, and cleans up on disconnect.
- **CloudConnexa**: QuietVPN identifies itself as OpenVPN Connect 3.9.1 (6051), which OpenVPN, Inc. has authorized for interoperability testing, shares device info when asked, and answers posture checks (client info, local time, antivirus).

## Troubleshooting

To see what QuietVPN did and why it disconnected:

```sh
log show --last 1d --predicate 'subsystem == "me.pmdarrow.QuietVPN"'
```

To see why a gateway rejects the connection without changing any network settings:

```sh
/Applications/QuietVPN.app/Contents/MacOS/QuietVPN --trace-gateway --summary [profile.ovpn]
```

Leave out `--summary` to see the raw gateway messages. Treat that output as sensitive. To check DNS while connected, run `scutil --dns`. With internal domains set, you should see a resolver for each of them and an unchanged default resolver. With an empty list, the VPN's DNS server is the default resolver.

## License

QuietVPN is released under the [MIT License](LICENSE). The build downloads and links third-party libraries under their own licenses: OpenVPN 3 Core (used under MPL 2.0), Asio (Boost Software License), OpenSSL 3 (Apache 2.0) and LZ4 (BSD).
