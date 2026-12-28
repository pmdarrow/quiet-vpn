#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
scripts/bootstrap.sh
xcrun clang++ -std=c++17 -mmacosx-version-min=26.0 -fobjc-arc -Os -DUSE_TUN_BUILDER -DUSE_ASIO \
    -DASIO_STANDALONE -DHAVE_LZ4 -DUSE_OPENSSL -isystem .deps/core -isystem .deps/asio/asio/include \
    -c Bridge/Core.mm -o .build/Core.o
core=(.build/Core.o .deps/libOpenVPN.a -framework SystemConfiguration -framework CoreServices -framework IOKit)
xcrun clang++ -std=c++17 -mmacosx-version-min=26.0 Tests/GatewayLog.cpp "${core[@]}" -framework Foundation -o .build/GatewayLogTests
env -u QUIETVPN_LOG_GATEWAY .build/GatewayLogTests >.build/gateway-expected 2>.build/gateway-disabled
diff -u /dev/null .build/gateway-disabled
QUIETVPN_LOG_GATEWAY=1 .build/GatewayLogTests >/dev/null 2>.build/gateway-enabled
diff -u .build/gateway-expected .build/gateway-enabled
# Guard Malloc makes any use of freed memory crash, so a session must clean up its thread before it is freed.
"$(brew --prefix)/opt/openssl@3/bin/openssl" req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test \
    -keyout .build/session-key.pem -out .build/session-cert.pem 2>/dev/null
xcrun clang++ -std=c++17 -mmacosx-version-min=26.0 -fobjc-arc Tests/SessionCleanup.mm "${core[@]}" -framework Foundation -o .build/SessionCleanupTests
DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib .build/SessionCleanupTests .build/session-cert.pem .build/session-key.pem 2>.build/session-cleanup.log ||
    { cat .build/session-cleanup.log; echo "FAIL: session cleanup"; exit 1; }
xcrun clang -mmacosx-version-min=26.0 -Wall -Wextra -c Helper/UTun.c -o .build/UTun.o
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx26.0" -module-cache-path .build/Modules \
    -import-objc-header Tests/Bridge.h Shared/*.swift Helper/Tunnel.swift Helper/Service.swift \
    App/TunnelLink.swift App/DevicePosture.swift App/ConnectProfiles.swift App/Profile.swift App/Settings.swift App/Uptime.swift \
    App/SignInWindow.swift App/GoogleMethod.swift App/Passkey.swift App/PasskeySetup.swift App/OnePassword.swift App/SignInChoice.swift App/Icon.swift App/Log.swift Tests/*.swift \
    .build/UTun.o "${core[@]}" -lc++ -o .build/Tests
codesign --force --sign - --options runtime --identifier me.pmdarrow.QuietVPN.Tests .build/Tests
.build/Tests "$@"
