#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Boot official OpenWrt x86/64 images in QEMU and install the real packages.

This is an isolated integration test. It never uses a self-hosted runner,
GitHub write token, router credentials, production VPN profile, or live tunnel.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import http.server
import json
import pathlib
import re
import secrets
import shlex
import shutil
import socket
import subprocess
import threading
import time
import urllib.error
import urllib.request

try:
    import pexpect
except ImportError as exc:
    raise SystemExit("missing pexpect; install Ubuntu package python3-pexpect") from exc


IMAGES = {
    "24.10.8": {
        "rootfs": "cf39cd1043fbff86ad2936c951fd6afe607437acf3531082cf11b20febc95b03",
        "kernel": "75e5ec1a12c6e253173cf51a2ae5ab13380931849ab4588407e72c51cac562f3",
    },
    "25.12.6": {
        "rootfs": "8c243392d09b960a9f0edbfd996153bec213435b0034e6b2db9437115c5178ec",
        "kernel": "8f70595f3a6eec3112e007450a1a600153904deffa52ab368712342583cb387c",
    },
}
# Official release images may boot with the default hostname "(none)" until
# UCI system configuration is applied. Match the root shell independently of
# the hostname so the serial harness does not wait forever for "OpenWrt".
PROMPT = re.compile(r"root@[^\r\n]*# ?")


def verify_console_prompt_pattern() -> None:
    """Fail fast if the serial matcher stops recognizing stock OpenWrt prompts."""
    samples = ("root@(none):~#", "root@OpenWrt:~#", "root@router:/#")
    for sample in samples:
        if PROMPT.search(sample) is None:
            raise RuntimeError(f"serial console prompt matcher rejected: {sample}")


def log(message: str) -> None:
    print(message, flush=True)


def require_tool(name: str) -> None:
    if shutil.which(name) is None:
        raise RuntimeError(f"required host executable not found: {name}")


def available_tcp_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        return int(probe.getsockname()[1])


def run_host(command: list[str], *, timeout: int = 180) -> None:
    log("+ " + shlex.join(command))
    subprocess.run(command, check=True, timeout=timeout)


def download(url: str, destination: pathlib.Path, expected_sha256: str) -> None:
    request = urllib.request.Request(
        url, headers={"User-Agent": "zirgozar-openwrt-qemu-ci/1"}
    )
    last_error: Exception | None = None
    for attempt in range(1, 4):
        try:
            log(f"Downloading {url} (attempt {attempt}/3)")
            with urllib.request.urlopen(request, timeout=60) as response:
                with destination.open("wb") as target:
                    shutil.copyfileobj(response, target)
            digest = hashlib.sha256(destination.read_bytes()).hexdigest()
            if digest != expected_sha256:
                raise RuntimeError(
                    f"SHA-256 mismatch for {destination.name}: "
                    f"got {digest}, expected {expected_sha256}"
                )
            log(f"Verified SHA-256 {digest}  {destination.name}")
            return
        except Exception as exc:
            last_error = exc
            destination.unlink(missing_ok=True)
            if attempt < 3:
                time.sleep(attempt * 3)
    raise RuntimeError(f"download failed for {url}: {last_error}")


class AssetHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler API
        assets: dict[str, pathlib.Path] = self.server.assets  # type: ignore[attr-defined]
        file_path = assets.get(self.path)
        if file_path is None or not file_path.is_file():
            self.send_error(404)
            return
        size = file_path.stat().st_size
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(size))
        self.end_headers()
        with file_path.open("rb") as source:
            shutil.copyfileobj(source, self.wfile)

    def log_message(self, _format: str, *_args: object) -> None:
        return


def guest_command(child: pexpect.spawn, command: str, timeout: int = 90) -> str:
    marker = "__ZGZ_RC_" + secrets.token_hex(8) + "__"
    child.sendline(f"{command}; __zgz_rc=$?; echo {marker}$__zgz_rc")
    child.expect(re.escape(marker) + r"([0-9]+)", timeout=timeout)
    output = child.before
    code = int(child.match.group(1))
    child.expect(PROMPT, timeout=20)
    if code != 0:
        raise RuntimeError(
            f"guest command failed ({code}): {command}\n"
            f"guest output:\n{output[-5000:]}"
        )
    return output


def wait_for_http(url: str, expected_fragment: bytes | None = None, allow_access_denied: bool = False) -> bytes:
    last_error: Exception | None = None
    for _ in range(30):
        try:
            request = urllib.request.Request(
                url, headers={"User-Agent": "zirgozar-openwrt-qemu-ci/1"}
            )
            try:
                with urllib.request.urlopen(request, timeout=5) as response:
                    body = response.read()
                    if response.status != 200:
                        raise RuntimeError(f"unexpected HTTP status {response.status}")
            except urllib.error.HTTPError as response:
                if not allow_access_denied or response.code not in (401, 403):
                    raise
                body = response.read()
            if expected_fragment and expected_fragment not in body:
                raise RuntimeError("served LuCI asset did not contain expected content")
            return body
        except Exception as exc:
            last_error = exc
            time.sleep(2)
    raise RuntimeError(f"LuCI HTTP endpoint did not become ready: {last_error}")


def main() -> int:
    verify_console_prompt_pattern()
    parser = argparse.ArgumentParser()
    parser.add_argument("--release", required=True, choices=sorted(IMAGES))
    parser.add_argument("--format", required=True, choices=("ipk", "apk"))
    parser.add_argument("--main-package", required=True, type=pathlib.Path)
    parser.add_argument("--luci-package", required=True, type=pathlib.Path)
    parser.add_argument("--public-key", type=pathlib.Path)
    parser.add_argument("--work-dir", required=True, type=pathlib.Path)
    args = parser.parse_args()

    if args.format == "apk" and not args.public_key:
        parser.error("--public-key is required for APK installation")
    if args.format == "ipk" and args.public_key:
        parser.error("--public-key is only used for APK installation")
    for package in (args.main_package, args.luci_package):
        if not package.is_file() or package.stat().st_size == 0:
            raise RuntimeError(f"package is missing or empty: {package}")
    if args.public_key and (not args.public_key.is_file() or args.public_key.stat().st_size == 0):
        raise RuntimeError(f"APK public key is missing or empty: {args.public_key}")

    for executable in ("qemu-system-x86_64", "e2fsck", "resize2fs", "truncate"):
        require_tool(executable)

    work = args.work_dir.resolve()
    work.mkdir(parents=True, exist_ok=True)
    release_base = f"https://downloads.openwrt.org/releases/{args.release}/targets/x86/64"
    rootfs_gz = work / "openwrt-rootfs.img.gz"
    rootfs = work / "openwrt-rootfs.img"
    kernel = work / "openwrt-kernel.bin"

    download(
        f"{release_base}/openwrt-{args.release}-x86-64-generic-ext4-rootfs.img.gz",
        rootfs_gz,
        IMAGES[args.release]["rootfs"],
    )
    download(
        f"{release_base}/openwrt-{args.release}-x86-64-generic-kernel.bin",
        kernel,
        IMAGES[args.release]["kernel"],
    )
    log("Expanding verified ext4 root filesystem to a sparse 1 GiB disk image")
    with gzip.open(rootfs_gz, "rb") as source, rootfs.open("wb") as target:
        shutil.copyfileobj(source, target)
    run_host(["truncate", "-s", "1G", str(rootfs)])
    fsck = subprocess.run(
        ["e2fsck", "-f", "-y", str(rootfs)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        check=False,
        timeout=120,
    )
    log(fsck.stdout[-4000:])
    if fsck.returncode not in (0, 1):
        raise RuntimeError(f"e2fsck failed with exit status {fsck.returncode}")
    run_host(["resize2fs", str(rootfs)], timeout=120)

    token = secrets.token_urlsafe(24)
    assets: dict[str, pathlib.Path] = {
        f"/{token}/{args.main_package.name}": args.main_package.resolve(),
        f"/{token}/{args.luci_package.name}": args.luci_package.resolve(),
    }
    if args.public_key:
        assets[f"/{token}/{args.public_key.name}"] = args.public_key.resolve()

    server = http.server.ThreadingHTTPServer(("0.0.0.0", 0), AssetHandler)
    server.assets = assets  # type: ignore[attr-defined]
    server_thread = threading.Thread(target=server.serve_forever, daemon=True)
    server_thread.start()
    asset_port = server.server_address[1]
    http_port = available_tcp_port()

    qemu_log_path = work / f"openwrt-{args.release}-serial.log"
    qemu_log = qemu_log_path.open("w", encoding="utf-8", errors="replace")
    qemu_args = [
        "-machine", "pc",
        "-accel", "tcg,thread=multi",
        "-cpu", "max",
        "-m", "1024",
        "-smp", "2",
        "-nographic",
        "-no-reboot",
        "-monitor", "none",
        "-serial", "stdio",
        "-kernel", str(kernel),
        "-drive", f"file={rootfs},format=raw,if=virtio",
        "-append", "root=/dev/vda console=ttyS0 rootwait",
        # Match OpenWrt's own qemustart --user-network wiring: the first NIC
        # is the default LAN (192.168.1.1), the second is a DHCP WAN.
        "-netdev",
        f"user,id=lan,net=192.168.1.0/24,host=192.168.1.2,"
        f"hostfwd=tcp:127.0.0.1:{http_port}-192.168.1.1:80",
        "-device", "virtio-net-pci,id=devlan,netdev=lan,mac=52:54:00:12:34:01",
        "-netdev", "user,id=wan",
        "-device", "virtio-net-pci,id=devwan,netdev=wan,mac=52:54:00:12:34:02",
    ]

    child: pexpect.spawn | None = None
    try:
        log(f"Booting official OpenWrt {args.release} x86/64 in QEMU TCG")
        child = pexpect.spawn(
            "qemu-system-x86_64",
            qemu_args,
            encoding="utf-8",
            codec_errors="replace",
            timeout=10,
        )
        child.logfile = qemu_log
        deadline = time.monotonic() + 210
        while True:
            remaining = max(1, int(deadline - time.monotonic()))
            if remaining <= 1:
                raise RuntimeError("OpenWrt did not reach its serial console within 210 seconds")
            result = child.expect(
                [r"Please press Enter to activate this console", PROMPT],
                timeout=remaining,
            )
            if result == 0:
                child.sendline("")
            else:
                break

        version_output = guest_command(
            child,
            "cat /etc/openwrt_release; uname -a; "
            "test -e /etc/openwrt_version",
            timeout=30,
        )
        if args.release not in version_output:
            raise RuntimeError(
                f"booted image version does not match {args.release}:\n{version_output}"
            )
        log("OpenWrt boot confirmed from the guest's own /etc/openwrt_release")

        # QEMU SLIRP has a deterministic guest-side network tuple. Configure
        # it directly: stock rootfs images do not consistently ship a WAN UCI
        # section, so relying on ifup wan is not portable across releases.
        guest_command(
            child,
            "set -e; "
            "ip link set dev eth1 up; "
            "ip addr flush dev eth1; "
            "ip addr add 10.0.2.15/24 dev eth1; "
            "ip route del default 2>/dev/null || true; "
            "ip route add default via 10.0.2.2 dev eth1; "
            "printf 'nameserver 10.0.2.3\\n' > /tmp/resolv.conf; "
            "ln -sf /tmp/resolv.conf /etc/resolv.conf",
            timeout=30,
        )
        guest_command(
            child,
            "set -e; "
            "for attempt in $(seq 1 30); do "
            "ip -4 -o addr show dev eth1 | grep -q 'inet 10[.]0[.]2[.]' && break; "
            "sleep 1; done; "
            "ip -4 -o addr show dev eth1; "
            "ip -4 route; "
            "ip -4 -o addr show dev eth1 | grep -q 'inet 10[.]0[.]2[.]'; "
            "ip -4 route show default | grep -q 'via 10[.]0[.]2[.]2'; "
            "grep -q '^nameserver 10[.]0[.]2[.]3$' /etc/resolv.conf",
            timeout=45,
        )
        # Exercise the guest's real WAN/DNS path before attempting repository
        # access. The package feeds must be reachable from inside OpenWrt.
        guest_command(
            child,
            "wget -T 25 -q -O /dev/null https://downloads.openwrt.org/",
            timeout=45,
        )
        log("Guest WAN + HTTPS/DNS access verified")

        main_url = (
            f"http://192.168.1.2:{asset_port}/{token}/{args.main_package.name}"
        )
        luci_url = (
            f"http://192.168.1.2:{asset_port}/{token}/{args.luci_package.name}"
        )
        # Keep each package's real filename and extension. apk-tools
        # identifies local APK archives from their .apk path; an extensionless
        # temporary name is parsed as a package constraint instead.
        guest_main_package = f"/tmp/{args.main_package.name}"
        guest_luci_package = f"/tmp/{args.luci_package.name}"
        guest_command(
            child,
            f"wget -T 30 -q -O {shlex.quote(guest_main_package)} "
            f"{shlex.quote(main_url)} && "
            f"wget -T 30 -q -O {shlex.quote(guest_luci_package)} "
            f"{shlex.quote(luci_url)} && "
            f"test -s {shlex.quote(guest_main_package)} && "
            f"test -s {shlex.quote(guest_luci_package)}",
            timeout=90,
        )

        if args.format == "apk":
            key_url = f"http://192.168.1.2:{asset_port}/{token}/{args.public_key.name}"
            guest_command(
                child,
                "mkdir -p /etc/apk/keys && "
                f"wget -T 30 -q -O /etc/apk/keys/zirgozar-ci.rsa.pub "
                f"{shlex.quote(key_url)} && "
                "chmod 0644 /etc/apk/keys/zirgozar-ci.rsa.pub",
                timeout=60,
            )
            guest_command(
                child,
                "set -e; "
                "for attempt in 1 2 3; do "
                "if apk --timeout 20 --progress=false update; then exit 0; fi; "
                "if [ \"$attempt\" -eq 3 ]; then exit 1; fi; "
                "sleep 3; "
                "done; exit 1",
                timeout=120,
            )
            # apk-tools treats local archives as relative file
            # constraints (./name.apk), not arbitrary absolute constraints.
            guest_command(
                child,
                "cd /tmp && apk --timeout 30 --progress=false add "
                f"{shlex.quote('./' + args.main_package.name)} "
                f"{shlex.quote('./' + args.luci_package.name)}",
                timeout=300,
            )
            guest_command(
                child,
                "apk info -e zirgozar && apk info -e luci-app-zirgozar && "
                "apk info -e uhttpd && apk info -e uhttpd-mod-ubus",
                timeout=30,
            )
        else:
            guest_command(
                child,
                "set -e; "
                "for attempt in 1 2 3; do "
                "if opkg update; then exit 0; fi; "
                "if [ \"$attempt\" -eq 3 ]; then exit 1; fi; "
                "sleep 3; "
                "done; exit 1",
                timeout=240,
            )
            guest_command(
                child,
                "cd /tmp && opkg install "
                f"{shlex.quote('./' + args.main_package.name)} "
                f"{shlex.quote('./' + args.luci_package.name)}",
                timeout=360,
            )
            guest_command(
                child,
                "opkg status zirgozar && opkg status luci-app-zirgozar && "
                "opkg status uhttpd && opkg status uhttpd-mod-ubus",
                timeout=30,
            )
        log(f"Both {args.format.upper()} packages installed successfully inside OpenWrt")

        guest_command(
            child,
            "set -e; "
            "test -x /etc/init.d/zirgozar; "
            "test -x /etc/init.d/uhttpd; "
            "test -s /etc/config/uhttpd; "
            "test -x /usr/libexec/rpcd/luci.zirgozar; "
            "test -x /usr/libexec/zirgozar/zgz-gt-crypto; "
            "test -s /etc/config/zirgozar; "
            "test -s /etc/config/zirgozar_server; "
            "test -s /www/luci-static/resources/view/zirgozar/github_tunnel.js; "
            "test -s /usr/share/luci/menu.d/luci-app-zirgozar.json; "
            "test -s /usr/share/rpcd/acl.d/luci-app-zirgozar.json; "
            "test \"$(stat -c %a /etc/config/zirgozar_server)\" = 600",
            timeout=60,
        )
        log("Package payload, LuCI view/menu/ACL, RPC backend and private config mode verified")

        guest_command(
            child,
            "/etc/init.d/rpcd restart && /etc/init.d/uhttpd restart && sleep 3",
            timeout=60,
        )
        # Exercise the actual rpcd object and Zirgozar health method, not just
        # the presence of the backend script and ACL on disk.
        rpc_health = guest_command(
            child,
            "set -e; "
            "ubus list | grep -Fx 'luci.zirgozar'; "
            "health=\"$(ubus call luci.zirgozar health '{}')\"; "
            "printf '%s\\n' \"$health\"; "
            "printf '%s\\n' \"$health\" | grep -Eq '\\"ok\\"[[:space:]]*:[[:space:]]*true'; "
            "printf '%s\\n' \"$health\" | grep -Eq '\\"version\\"[[:space:]]*:'",
            timeout=30,
        )
        if '"ok"' not in rpc_health or '"version"' not in rpc_health:
            raise RuntimeError("rpcd did not return a valid Zirgozar health response")
        log("LuCI rpcd integration passed: health returned the installed version")
        static_path = "/luci-static/resources/view/zirgozar/github_tunnel.js"
        static_body = wait_for_http(f"http://127.0.0.1:{http_port}{static_path}")
        luci_body = wait_for_http(f"http://127.0.0.1:{http_port}/cgi-bin/luci", allow_access_denied=True)
        if b"GitHub" not in static_body and b"github" not in static_body:
            raise RuntimeError("served GitHub Tunnel LuCI asset did not match expected view")
        if not luci_body:
            raise RuntimeError("LuCI dispatcher returned an empty response")
        log(
            "LuCI HTTP verification passed: dispatcher responds and "
            f"GitHub Tunnel view is served ({len(static_body)} bytes)"
        )

        summary = {
            "status": "PASS",
            "release": args.release,
            "architecture": "x86_64",
            "package_format": args.format,
            "openwrt_boot": True,
            "wan_https": True,
            "zirgozar_installed": True,
            "luci_compat_package_installed": True,
            "luci_static_view_http": 200,
            "luci_dispatcher_http": "responded",
            "private_server_config_mode": "0600",
            "serial_log": str(qemu_log_path),
        }
        summary_path = work / "result.json"
        summary_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
        log(json.dumps(summary, indent=2))
        return 0
    finally:
        if child is not None:
            try:
                child.terminate(force=True)
                child.close(force=True)
            except Exception:
                pass
        qemu_log.close()
        server.shutdown()
        server.server_close()
        server_thread.join(timeout=3)
        for image in (rootfs_gz, rootfs, kernel):
            image.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130) from None
    except Exception as error:
        log(f"OPENWRT QEMU INTEGRATION TEST FAILED: {error}")
        raise SystemExit(1) from error
 /etc/resolv.conf",
            timeout=45,
        )
        # Exercise the guest's real WAN/DNS path before attempting repository
        # access. The package feeds must be reachable from inside OpenWrt.
        guest_command(
            child,
            "wget -T 25 -q -O /dev/null https://downloads.openwrt.org/",
            timeout=45,
        )
        log("Guest WAN + HTTPS/DNS access verified")

        main_url = (
            f"http://192.168.1.2:{asset_port}/{token}/{args.main_package.name}"
        )
        luci_url = (
            f"http://192.168.1.2:{asset_port}/{token}/{args.luci_package.name}"
        )
        # Keep each package's real filename and extension. apk-tools
        # identifies local APK archives from their .apk path; an extensionless
        # temporary name is parsed as a package constraint instead.
        guest_main_package = f"/tmp/{args.main_package.name}"
        guest_luci_package = f"/tmp/{args.luci_package.name}"
        guest_command(
            child,
            f"wget -T 30 -q -O {shlex.quote(guest_main_package)} "
            f"{shlex.quote(main_url)} && "
            f"wget -T 30 -q -O {shlex.quote(guest_luci_package)} "
            f"{shlex.quote(luci_url)} && "
            f"test -s {shlex.quote(guest_main_package)} && "
            f"test -s {shlex.quote(guest_luci_package)}",
            timeout=90,
        )

        if args.format == "apk":
            key_url = f"http://192.168.1.2:{asset_port}/{token}/{args.public_key.name}"
            guest_command(
                child,
                "mkdir -p /etc/apk/keys && "
                f"wget -T 30 -q -O /etc/apk/keys/zirgozar-ci.rsa.pub "
                f"{shlex.quote(key_url)} && "
                "chmod 0644 /etc/apk/keys/zirgozar-ci.rsa.pub",
                timeout=60,
            )
            guest_command(child, "apk update", timeout=240)
            # apk-tools treats local archives as relative file
            # constraints (./name.apk), not arbitrary absolute constraints.
            guest_command(
                child,
                "cd /tmp && apk add "
                f"{shlex.quote('./' + args.main_package.name)} "
                f"{shlex.quote('./' + args.luci_package.name)}",
                timeout=360,
            )
            guest_command(
                child,
                "apk info -e zirgozar && apk info -e luci-app-zirgozar && "
                "apk info -e uhttpd && apk info -e uhttpd-mod-ubus",
                timeout=30,
            )
        else:
            guest_command(child, "opkg update", timeout=300)
            guest_command(
                child,
                "cd /tmp && opkg install "
                f"{shlex.quote('./' + args.main_package.name)} "
                f"{shlex.quote('./' + args.luci_package.name)}",
                timeout=360,
            )
            guest_command(
                child,
                "opkg status zirgozar && opkg status luci-app-zirgozar && "
                "opkg status uhttpd && opkg status uhttpd-mod-ubus",
                timeout=30,
            )
        log(f"Both {args.format.upper()} packages installed successfully inside OpenWrt")

        guest_command(
            child,
            "set -e; "
            "test -x /etc/init.d/zirgozar; "
            "test -x /etc/init.d/uhttpd; "
            "test -s /etc/config/uhttpd; "
            "test -x /usr/libexec/rpcd/luci.zirgozar; "
            "test -x /usr/libexec/zirgozar/zgz-gt-crypto; "
            "test -s /etc/config/zirgozar; "
            "test -s /etc/config/zirgozar_server; "
            "test -s /www/luci-static/resources/view/zirgozar/github_tunnel.js; "
            "test -s /usr/share/luci/menu.d/luci-app-zirgozar.json; "
            "test -s /usr/share/rpcd/acl.d/luci-app-zirgozar.json; "
            "test \"$(stat -c %a /etc/config/zirgozar_server)\" = 600",
            timeout=60,
        )
        log("Package payload, LuCI view/menu/ACL, RPC backend and private config mode verified")

        guest_command(
            child,
            "/etc/init.d/rpcd restart && /etc/init.d/uhttpd restart && sleep 3",
            timeout=60,
        )
        static_path = "/luci-static/resources/view/zirgozar/github_tunnel.js"
        static_body = wait_for_http(f"http://127.0.0.1:{http_port}{static_path}")
        luci_body = wait_for_http(f"http://127.0.0.1:{http_port}/cgi-bin/luci", allow_access_denied=True)
        if b"GitHub" not in static_body and b"github" not in static_body:
            raise RuntimeError("served GitHub Tunnel LuCI asset did not match expected view")
        if not luci_body:
            raise RuntimeError("LuCI dispatcher returned an empty response")
        log(
            "LuCI HTTP verification passed: dispatcher responds and "
            f"GitHub Tunnel view is served ({len(static_body)} bytes)"
        )

        summary = {
            "status": "PASS",
            "release": args.release,
            "architecture": "x86_64",
            "package_format": args.format,
            "openwrt_boot": True,
            "wan_https": True,
            "zirgozar_installed": True,
            "luci_compat_package_installed": True,
            "luci_static_view_http": 200,
            "luci_dispatcher_http": "responded",
            "private_server_config_mode": "0600",
            "serial_log": str(qemu_log_path),
        }
        summary_path = work / "result.json"
        summary_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
        log(json.dumps(summary, indent=2))
        return 0
    finally:
        if child is not None:
            try:
                child.terminate(force=True)
                child.close(force=True)
            except Exception:
                pass
        qemu_log.close()
        server.shutdown()
        server.server_close()
        server_thread.join(timeout=3)
        for image in (rootfs_gz, rootfs, kernel):
            image.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130) from None
    except Exception as error:
        log(f"OPENWRT QEMU INTEGRATION TEST FAILED: {error}")
        raise SystemExit(1) from error
 /etc/resolv.conf",
            timeout=45,
        )
        # Exercise the guest's real WAN/DNS path before attempting repository
        # access. The package feeds must be reachable from inside OpenWrt.
        guest_command(
            child,
            "wget -T 25 -q -O /dev/null https://downloads.openwrt.org/",
            timeout=45,
        )
        log("Guest WAN + HTTPS/DNS access verified")

        main_url = (
            f"http://192.168.1.2:{asset_port}/{token}/{args.main_package.name}"
        )
        luci_url = (
            f"http://192.168.1.2:{asset_port}/{token}/{args.luci_package.name}"
        )
        # Keep each package's real filename and extension. apk-tools
        # identifies local APK archives from their .apk path; an extensionless
        # temporary name is parsed as a package constraint instead.
        guest_main_package = f"/tmp/{args.main_package.name}"
        guest_luci_package = f"/tmp/{args.luci_package.name}"
        guest_command(
            child,
            f"wget -T 30 -q -O {shlex.quote(guest_main_package)} "
            f"{shlex.quote(main_url)} && "
            f"wget -T 30 -q -O {shlex.quote(guest_luci_package)} "
            f"{shlex.quote(luci_url)} && "
            f"test -s {shlex.quote(guest_main_package)} && "
            f"test -s {shlex.quote(guest_luci_package)}",
            timeout=90,
        )

        if args.format == "apk":
            key_url = f"http://192.168.1.2:{asset_port}/{token}/{args.public_key.name}"
            guest_command(
                child,
                "mkdir -p /etc/apk/keys && "
                f"wget -T 30 -q -O /etc/apk/keys/zirgozar-ci.rsa.pub "
                f"{shlex.quote(key_url)} && "
                "chmod 0644 /etc/apk/keys/zirgozar-ci.rsa.pub",
                timeout=60,
            )
            guest_command(
                child,
                "set -e; "
                "for attempt in 1 2 3; do "
                "if apk --timeout 20 --progress=false update; then exit 0; fi; "
                "if [ \"$attempt\" -eq 3 ]; then exit 1; fi; "
                "sleep 3; "
                "done; exit 1",
                timeout=120,
            )
            # apk-tools treats local archives as relative file
            # constraints (./name.apk), not arbitrary absolute constraints.
            guest_command(
                child,
                "cd /tmp && apk --timeout 30 --progress=false add "
                f"{shlex.quote('./' + args.main_package.name)} "
                f"{shlex.quote('./' + args.luci_package.name)}",
                timeout=300,
            )
            guest_command(
                child,
                "apk info -e zirgozar && apk info -e luci-app-zirgozar && "
                "apk info -e uhttpd && apk info -e uhttpd-mod-ubus",
                timeout=30,
            )
        else:
            guest_command(
                child,
                "set -e; "
                "for attempt in 1 2 3; do "
                "if opkg update; then exit 0; fi; "
                "if [ \"$attempt\" -eq 3 ]; then exit 1; fi; "
                "sleep 3; "
                "done; exit 1",
                timeout=240,
            )
            guest_command(
                child,
                "cd /tmp && opkg install "
                f"{shlex.quote('./' + args.main_package.name)} "
                f"{shlex.quote('./' + args.luci_package.name)}",
                timeout=360,
            )
            guest_command(
                child,
                "opkg status zirgozar && opkg status luci-app-zirgozar && "
                "opkg status uhttpd && opkg status uhttpd-mod-ubus",
                timeout=30,
            )
        log(f"Both {args.format.upper()} packages installed successfully inside OpenWrt")

        guest_command(
            child,
            "set -e; "
            "test -x /etc/init.d/zirgozar; "
            "test -x /etc/init.d/uhttpd; "
            "test -s /etc/config/uhttpd; "
            "test -x /usr/libexec/rpcd/luci.zirgozar; "
            "test -x /usr/libexec/zirgozar/zgz-gt-crypto; "
            "test -s /etc/config/zirgozar; "
            "test -s /etc/config/zirgozar_server; "
            "test -s /www/luci-static/resources/view/zirgozar/github_tunnel.js; "
            "test -s /usr/share/luci/menu.d/luci-app-zirgozar.json; "
            "test -s /usr/share/rpcd/acl.d/luci-app-zirgozar.json; "
            "test \"$(stat -c %a /etc/config/zirgozar_server)\" = 600",
            timeout=60,
        )
        log("Package payload, LuCI view/menu/ACL, RPC backend and private config mode verified")

        guest_command(
            child,
            "/etc/init.d/rpcd restart && /etc/init.d/uhttpd restart && sleep 3",
            timeout=60,
        )
        # Exercise the actual rpcd object and Zirgozar health method, not just
        # the presence of the backend script and ACL on disk.
        rpc_health = guest_command(
            child,
            "set -e; "
            "ubus list | grep -Fx 'luci.zirgozar'; "
            "health=\"$(ubus call luci.zirgozar health '{}')\"; "
            "printf '%s\\n' \"$health\"; "
            "printf '%s\\n' \"$health\" | grep -Eq '\\"ok\\"[[:space:]]*:[[:space:]]*true'; "
            "printf '%s\\n' \"$health\" | grep -Eq '\\"version\\"[[:space:]]*:'",
            timeout=30,
        )
        if '"ok"' not in rpc_health or '"version"' not in rpc_health:
            raise RuntimeError("rpcd did not return a valid Zirgozar health response")
        log("LuCI rpcd integration passed: health returned the installed version")
        static_path = "/luci-static/resources/view/zirgozar/github_tunnel.js"
        static_body = wait_for_http(f"http://127.0.0.1:{http_port}{static_path}")
        luci_body = wait_for_http(f"http://127.0.0.1:{http_port}/cgi-bin/luci", allow_access_denied=True)
        if b"GitHub" not in static_body and b"github" not in static_body:
            raise RuntimeError("served GitHub Tunnel LuCI asset did not match expected view")
        if not luci_body:
            raise RuntimeError("LuCI dispatcher returned an empty response")
        log(
            "LuCI HTTP verification passed: dispatcher responds and "
            f"GitHub Tunnel view is served ({len(static_body)} bytes)"
        )

        summary = {
            "status": "PASS",
            "release": args.release,
            "architecture": "x86_64",
            "package_format": args.format,
            "openwrt_boot": True,
            "wan_https": True,
            "zirgozar_installed": True,
            "luci_compat_package_installed": True,
            "luci_static_view_http": 200,
            "luci_dispatcher_http": "responded",
            "private_server_config_mode": "0600",
            "serial_log": str(qemu_log_path),
        }
        summary_path = work / "result.json"
        summary_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
        log(json.dumps(summary, indent=2))
        return 0
    finally:
        if child is not None:
            try:
                child.terminate(force=True)
                child.close(force=True)
            except Exception:
                pass
        qemu_log.close()
        server.shutdown()
        server.server_close()
        server_thread.join(timeout=3)
        for image in (rootfs_gz, rootfs, kernel):
            image.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130) from None
    except Exception as error:
        log(f"OPENWRT QEMU INTEGRATION TEST FAILED: {error}")
        raise SystemExit(1) from error
 /etc/resolv.conf",
            timeout=45,
        )
        # Exercise the guest's real WAN/DNS path before attempting repository
        # access. The package feeds must be reachable from inside OpenWrt.
        guest_command(
            child,
            "wget -T 25 -q -O /dev/null https://downloads.openwrt.org/",
            timeout=45,
        )
        log("Guest WAN + HTTPS/DNS access verified")

        main_url = (
            f"http://192.168.1.2:{asset_port}/{token}/{args.main_package.name}"
        )
        luci_url = (
            f"http://192.168.1.2:{asset_port}/{token}/{args.luci_package.name}"
        )
        # Keep each package's real filename and extension. apk-tools
        # identifies local APK archives from their .apk path; an extensionless
        # temporary name is parsed as a package constraint instead.
        guest_main_package = f"/tmp/{args.main_package.name}"
        guest_luci_package = f"/tmp/{args.luci_package.name}"
        guest_command(
            child,
            f"wget -T 30 -q -O {shlex.quote(guest_main_package)} "
            f"{shlex.quote(main_url)} && "
            f"wget -T 30 -q -O {shlex.quote(guest_luci_package)} "
            f"{shlex.quote(luci_url)} && "
            f"test -s {shlex.quote(guest_main_package)} && "
            f"test -s {shlex.quote(guest_luci_package)}",
            timeout=90,
        )

        if args.format == "apk":
            key_url = f"http://192.168.1.2:{asset_port}/{token}/{args.public_key.name}"
            guest_command(
                child,
                "mkdir -p /etc/apk/keys && "
                f"wget -T 30 -q -O /etc/apk/keys/zirgozar-ci.rsa.pub "
                f"{shlex.quote(key_url)} && "
                "chmod 0644 /etc/apk/keys/zirgozar-ci.rsa.pub",
                timeout=60,
            )
            guest_command(child, "apk update", timeout=240)
            # apk-tools treats local archives as relative file
            # constraints (./name.apk), not arbitrary absolute constraints.
            guest_command(
                child,
                "cd /tmp && apk add "
                f"{shlex.quote('./' + args.main_package.name)} "
                f"{shlex.quote('./' + args.luci_package.name)}",
                timeout=360,
            )
            guest_command(
                child,
                "apk info -e zirgozar && apk info -e luci-app-zirgozar && "
                "apk info -e uhttpd && apk info -e uhttpd-mod-ubus",
                timeout=30,
            )
        else:
            guest_command(child, "opkg update", timeout=300)
            guest_command(
                child,
                "cd /tmp && opkg install "
                f"{shlex.quote('./' + args.main_package.name)} "
                f"{shlex.quote('./' + args.luci_package.name)}",
                timeout=360,
            )
            guest_command(
                child,
                "opkg status zirgozar && opkg status luci-app-zirgozar && "
                "opkg status uhttpd && opkg status uhttpd-mod-ubus",
                timeout=30,
            )
        log(f"Both {args.format.upper()} packages installed successfully inside OpenWrt")

        guest_command(
            child,
            "set -e; "
            "test -x /etc/init.d/zirgozar; "
            "test -x /etc/init.d/uhttpd; "
            "test -s /etc/config/uhttpd; "
            "test -x /usr/libexec/rpcd/luci.zirgozar; "
            "test -x /usr/libexec/zirgozar/zgz-gt-crypto; "
            "test -s /etc/config/zirgozar; "
            "test -s /etc/config/zirgozar_server; "
            "test -s /www/luci-static/resources/view/zirgozar/github_tunnel.js; "
            "test -s /usr/share/luci/menu.d/luci-app-zirgozar.json; "
            "test -s /usr/share/rpcd/acl.d/luci-app-zirgozar.json; "
            "test \"$(stat -c %a /etc/config/zirgozar_server)\" = 600",
            timeout=60,
        )
        log("Package payload, LuCI view/menu/ACL, RPC backend and private config mode verified")

        guest_command(
            child,
            "/etc/init.d/rpcd restart && /etc/init.d/uhttpd restart && sleep 3",
            timeout=60,
        )
        static_path = "/luci-static/resources/view/zirgozar/github_tunnel.js"
        static_body = wait_for_http(f"http://127.0.0.1:{http_port}{static_path}")
        luci_body = wait_for_http(f"http://127.0.0.1:{http_port}/cgi-bin/luci", allow_access_denied=True)
        if b"GitHub" not in static_body and b"github" not in static_body:
            raise RuntimeError("served GitHub Tunnel LuCI asset did not match expected view")
        if not luci_body:
            raise RuntimeError("LuCI dispatcher returned an empty response")
        log(
            "LuCI HTTP verification passed: dispatcher responds and "
            f"GitHub Tunnel view is served ({len(static_body)} bytes)"
        )

        summary = {
            "status": "PASS",
            "release": args.release,
            "architecture": "x86_64",
            "package_format": args.format,
            "openwrt_boot": True,
            "wan_https": True,
            "zirgozar_installed": True,
            "luci_compat_package_installed": True,
            "luci_static_view_http": 200,
            "luci_dispatcher_http": "responded",
            "private_server_config_mode": "0600",
            "serial_log": str(qemu_log_path),
        }
        summary_path = work / "result.json"
        summary_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
        log(json.dumps(summary, indent=2))
        return 0
    finally:
        if child is not None:
            try:
                child.terminate(force=True)
                child.close(force=True)
            except Exception:
                pass
        qemu_log.close()
        server.shutdown()
        server.server_close()
        server_thread.join(timeout=3)
        for image in (rootfs_gz, rootfs, kernel):
            image.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130) from None
    except Exception as error:
        log(f"OPENWRT QEMU INTEGRATION TEST FAILED: {error}")
        raise SystemExit(1) from error
