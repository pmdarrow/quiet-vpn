#!/bin/bash
# Fetch pinned source trees and build the architecture-local engine. No sudo.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .deps
cd .deps
fetch() {
    local dest="$1" repo="$2" rev="$3" hash="$4"
    if [[ -f "$dest/.revision" && "$(cat "$dest/.revision")" == "$rev" ]]; then return; fi
    [[ -e "$dest.tar.gz" ]] || gh api "repos/$repo/tarball/$rev" > "$dest.tar.gz.part"
    [[ -e "$dest.tar.gz" ]] || mv "$dest.tar.gz.part" "$dest.tar.gz"
    echo "$hash  $dest.tar.gz" | shasum -a 256 --check
    local temp
    temp=$(mktemp -d "$dest.XXXXXXXX")
    tar -xzf "$dest.tar.gz" --strip-components 1 -C "$temp"
    if [[ "$dest" == asio ]]; then
        for p in core/deps/asio/patches/*.patch; do patch -s -d "$temp" -p1 < "$p"; done
    fi
    echo "$rev" > "$temp/.revision"
    if [[ -d "$dest" ]]; then mv "$dest" "$temp.previous"; fi
    mv "$temp" "$dest"
}
fetch core OpenVPN/openvpn3 4f3bdef73245d4ee9e8216c5d65baccc9568f6ef 9bafb9c27280bd3d746cd3a9c5fdad14bb14291fe01bf445be30a3cac9c578e7
fetch asio chriskohlhoff/asio 147f7225a96d45a2807a64e443177f621844e51c 52f8247013481f01c01cd369abfae3905ddd56df7c0455c58d513476e0eef534

prefix=$(brew --prefix)
openssl="$prefix/opt/openssl@3"
libs=("$openssl/lib/libssl.a" "$openssl/lib/libcrypto.a" "$prefix/opt/lz4/lib/liblz4.a")
for lib in "${libs[@]}"; do test -f "$lib" || { echo "Missing $lib. Install openssl@3 and lz4."; exit 1; }; done
version=$(awk -F'"' '/^# *define OPENSSL_VERSION_STR / { print $2 }' "$openssl/include/openssl/opensslv.h")
if [[ ! "$version" =~ ^3\.5\.([0-9]+)$ ]] || (( BASH_REMATCH[1] < 10 )); then
    echo "QuietVPN requires OpenSSL 3.5 LTS (3.5.10 or later in 3.5.x). Found $version. Run brew upgrade openssl@3." >&2
    exit 1
fi

# Homebrew can switch to an older-dated bottle. Compare the actual static
# libraries on every build, including tests, instead of relying on timestamps.
inputs=$(printf '%s\n' "$version" "$(uname -m)"
         shasum -a 256 ../scripts/bootstrap.sh core/.revision asio/.revision "${libs[@]}")
if [[ -f libOpenVPN.a && -f libOpenVPN.inputs && "$(cat libOpenVPN.inputs)" == "$inputs" ]]; then
    exit 0
fi
echo "Building OpenVPN 3 with OpenSSL $version"
flags=(-Os -DNDEBUG -mmacosx-version-min=26.0 -isystem core -isystem asio/asio/include -I"$openssl/include" -I"$prefix/opt/lz4/include" -DASIO_STANDALONE -DUSE_ASIO -DUSE_TUN_BUILDER -DUSE_OPENSSL -DHAVE_LZ4)
# Observe validated inbound messages before Core trims AUTH_FAILED reasons or
# discards unsupported ACC requests. Also require enough room for an ACC
# header and payload before Core fragments a reply. Leave pinned sources intact.
# This patch modifies OpenVPN 3 Core, so it is covered by MPL 2.0, not this project's MIT license.
mkdir -p overlay/openvpn/client
patch -s -F 0 -o overlay/openvpn/client/cliproto.hpp core/openvpn/client/cliproto.hpp <<'PATCH'
@@ -72,1 +72,3 @@
-namespace openvpn::ClientProto {
+void quietvpn_log_gateway_message(const std::string &msg) noexcept;
+
+namespace openvpn::ClientProto {
@@ -265,1 +267,3 @@
-        for (auto fragment : proto_context.conf().app_control_config.format_message(proto, message))
+        if (proto_context.conf().app_control_config.max_msg_size < 32)
+            throw std::invalid_argument("ACC message size too small");
+        for (auto fragment : proto_context.conf().app_control_config.format_message(proto, message))
@@ -945,1 +949,1 @@
-        // OPENVPN_LOG("SERVER: " << sanitize_control_message(msg));
+        quietvpn_log_gateway_message(msg);
PATCH
xcrun clang++ -std=c++17 -isystem overlay "${flags[@]}" -c core/client/ovpncli.cpp -o ovpncli.o
xcrun clang++ -std=c++17 "${flags[@]}" -c core/openvpn/crypto/data_epoch.cpp -o epoch.o
for src in xkey_helper xkey_provider; do
    xcrun clang "${flags[@]}" -c "core/openvpn/openssl/xkey/$src.c" -o "$src.o"
done
xcrun libtool -no_warning_for_no_symbols -static -o libOpenVPN.new.a ovpncli.o epoch.o xkey_helper.o xkey_provider.o "${libs[@]}"
mv libOpenVPN.new.a libOpenVPN.a
printf '%s\n' "$inputs" > libOpenVPN.inputs
