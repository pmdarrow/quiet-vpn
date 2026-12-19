"""Optional integration test. Requires an OpenVPN 2.7 server executable, no root or tun device."""
from pathlib import Path
import plistlib
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import time

root = Path(__file__).resolve().parents[1]
server = Path(sys.argv[1]).resolve()
CONNECT_RELEASE = "3.9.1-6051"  # Keep in step with connectRelease in Bridge/Core.mm
openssl = Path(subprocess.check_output(["brew", "--prefix", "openssl@3"], text=True).strip()) / "bin/openssl"


def run_client(work, args, command, *, timeout, capture=False):
    # A new server per case isolates the peer information across clients.
    with tempfile.TemporaryFile(mode="w+") as log:
        process = subprocess.Popen(args, cwd=work, stdout=log, stderr=log)
        try:
            time.sleep(0.4)
            if process.poll() is not None:
                raise RuntimeError("Local test server did not start")
            result = subprocess.run(command, cwd=work, capture_output=capture, text=True,
                                    check=True, timeout=timeout)
        finally:
            if process.poll() is None:
                process.terminate()
            process.wait(timeout=5)
        log.seek(0)
        fields = re.findall(r"peer info: ((?:IV|UV)_[A-Z0-9_]+)=(.*)$", log.read(), re.M)
    return result, fields


def check_reconnect(work, args, port, reference):
    mode = "--loopback-connect" if reference else "--loopback"
    _, fields = run_client(work, args, [root / ".build/Tests", mode, work, port], timeout=20)
    gui = f"OCmacOS_{CONNECT_RELEASE}" if reference else "QuietVPN_1.0"
    assert [v for k, v in fields if k == "IV_GUI_VER"] == [gui] * 2, "Unexpected client on reconnect"
    assert [v for k, v in fields if k == "UV_ASCLI_VER"] == ([CONNECT_RELEASE] * 2 if reference else [])
    assert not {"UV_UUID", "UV_PLAT_REL", "IV_ACC"}.intersection(dict(fields))
    print(f"Verified {gui} on both handshakes without device sharing or posture checks.", flush=True)


def check_peer_info(app, work, args, port):
    """Exercise the signed CLI with disposable keys. Keep identifiers out of test logs."""
    cli = app / "Contents/MacOS/QuietVPN"
    bundle = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    version = bundle["CFBundleShortVersionString"]
    registry = subprocess.check_output(["ioreg", "-rd1", "-c", "IOPlatformExpertDevice"], text=True)
    expected = {
        "UV_UUID": re.search(r'"IOPlatformUUID" = "([0-9A-Fa-f-]+)"', registry)[1].upper(),
        "UV_PLAT_REL": ".".join(subprocess.check_output(["sw_vers", flag], text=True).strip()
                                for flag in ("-productVersion", "-buildVersion")),
        "UV_ASCLI_VER": f"{version}-{bundle['CFBundleVersion']}",
    }
    profile = Path(work, "test.ovpn")
    config = f"client\ndev tun\nremote 127.0.0.1 {port} udp4\nremote-cert-tls server\n"
    for tag, filename in [("ca", "ca.crt"), ("cert", "client.crt"), ("key", "client.key")]:
        config += f"<{tag}>\n{Path(work, filename).read_text()}</{tag}>\n"
    # The app always identifies as OpenVPN Connect, shares device identity and advertises posture checks.
    expected["UV_ASCLI_VER"] = CONNECT_RELEASE
    for push in (False, True):
        profile.write_text(config + ("push-peer-info\n" if push else ""))
        result, fields = run_client(work, args, [cli, "--trace-gateway", "--summary", profile],
                                    timeout=12, capture=True)
        assert result.stdout.splitlines() == [
            "No complete device posture request reached QuietVPN.",
            "Gateway allowed tunnel setup. No interface was created.",
        ]
        assert not result.stderr
        assert expected["UV_UUID"] not in result.stdout + result.stderr
        # OpenVPN 2 replaces spaces with underscores when logging peer information.
        assert [v for k, v in fields if k == "IV_GUI_VER"] == [f"OCmacOS_{CONNECT_RELEASE}"]
        assert "IV_ACC" in dict(fields)
        for key, value in expected.items():
            values = [v for k, v in fields if k == key]
            # Device fields are sent only when the profile requests peer information.
            assert values == ([value] if push else []), f"Unexpected {key} sharing or value"
    print("Peer info matched this Mac and the OpenVPN Connect identity.")


with tempfile.TemporaryDirectory(prefix="quiet-vpn-") as work:
    def run(*args):
        subprocess.run([openssl, *args], cwd=work, check=True, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL)

    run("req", "-new", "-x509", "-newkey", "rsa:2048", "-noenc", "-days", "1",
        "-subj", "/CN=Test CA", "-addext", "basicConstraints=critical,CA:TRUE",
        "-keyout", "ca.key", "-out", "ca.crt")
    for role in ("client", "server"):
        run("req", "-new", "-newkey", "rsa:2048", "-noenc", "-subj", f"/CN={role}",
            "-keyout", f"{role}.key", "-out", f"{role}.csr")
        Path(work, "extensions").write_text("keyUsage=digitalSignature,keyEncipherment\n"
                                            f"extendedKeyUsage={role}Auth\n")
        run("x509", "-req", "-in", f"{role}.csr", "-CA", "ca.crt", "-CAkey", "ca.key",
            "-set_serial", str(secrets.randbits(64)), "-days", "1", "-extfile", "extensions",
            "-out", f"{role}.crt")
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind(("127.0.0.1", 0))
        port = str(sock.getsockname()[1])
    args = [server, "--local", "127.0.0.1", "--port", port, "--proto", "udp4", "--dev", "null",
            "--tls-server", "--float", "--dh", "none", "--ca", "ca.crt", "--cert", "server.crt",
            "--key", "server.key", "--ifconfig-noexec", "--route-noexec", "--verb", "3"]
    for value in ("topology subnet", "ifconfig 10.77.0.2 255.255.255.0", "route-gateway 10.77.0.1",
                  "route 10.77.0.0 255.255.255.0", "ifconfig-ipv6 ab:0:0:1a2::2/64 ab:0:0:1a2::1",
                  "route-ipv6 ab:0:0:8000::/49", "dns server 0 address 10.77.0.1"):
        args.extend(["--push", value])
    check_reconnect(work, args, port, reference=False)
    check_reconnect(work, args, port, reference=True)
    if len(sys.argv) == 3:
        check_peer_info(Path(sys.argv[2]).resolve(), work, args, port)
