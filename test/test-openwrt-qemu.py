#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Regression tests for the checksum-pinned OpenWrt System-QEMU harness."""
from __future__ import annotations

import ast
import gzip
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
QEMU_SCRIPT = ROOT / "test/openwrt-system-qemu.sh"
QEMU_LIB = ROOT / "test/openwrt-system-qemu-lib.sh"

source = QEMU_SCRIPT.read_text(encoding="utf-8")
checks = 0


def check(condition: bool, message: str) -> None:
    global checks
    if not condition:
        raise SystemExit(f"FAIL: {message}")
    checks += 1
    print(f"  ok   - {message}")


check("set clock_command [format {" in source and
      "printf 'QEMU_CLOCK_READY=%%s' \"$clock_rc\"" in source and
      "if date -u -s '%s'" in source,
      "clock command emits its numeric marker only after the date command executes")
check("set network_command {" in source and
      "printf 'QEMU_NETWORK_READY=%s' \"$network_rc\"" in source,
      "network setup is a Tcl-braced shell script with a runtime-only marker")
check("set smoke_command [format {" in source and
      "printf 'QEMU_SMOKE_DONE=%%s' \"$rc\"" in source,
      "guest smoke command emits its actual exit status after execution")
check("echo QEMU_CLOCK_READY=0" not in source and
      "echo QEMU_NETWORK_READY=0" not in source and
      "echo QEMU_SMOKE_DONE=0" not in source,
      "expect cannot mistake an echoed command line for a successful marker")
check(r"QEMU_CLOCK_READY=\\$?" not in source and
      r"QEMU_NETWORK_READY=\\$?" not in source and
      r"QEMU_SMOKE_DONE=\\$?" not in source,
      "the old double-escaped shell status expansion is absent")
check('2>/dev/null; then break; fi' in source,
      "transient HTTP readiness-probe errors do not pollute CI output")
check('qemu_decompress_verified_image "$IMAGE_GZ" "$DISK"' in source,
      "the QEMU harness uses the independently tested image decompressor")
check("install -m 0644 /tmp/zirgozar-build.pem" not in source and
      "cp /tmp/zirgozar-build.pem /etc/apk/keys/zirgozar-build.pem" in source and
      "chmod 0644 /etc/apk/keys/zirgozar-build.pem" in source,
      "the guest uses BusyBox cp/chmod rather than GNU install")
check("test -x /etc/init.d/zirgozar-deps" in source and
      "test -L /etc/rc.d/S94zirgozar-deps" in source and
      "/etc/init.d/zirgozar-deps start" in source,
      "both guest installers execute the enabled S94 dependency bootstrap")
check("apk info -e dnsmasq-full" in source and
      "opkg list-installed dnsmasq-full" in source and
      "opkg list-installed dnsmasq " in source,
      "the guest verifies the full provider and absence of the conflicting stock opkg package")


with tempfile.TemporaryDirectory(prefix="zgz-qemu-test-") as directory:
    work = Path(directory)
    qemu_img = work / "qemu-img"
    qemu_img.write_text(
        '#!/bin/sh\n'
        '[ "$1" = info ] && [ "$2" = -f ] && [ "$3" = raw ] && [ -s "$4" ]\n',
        encoding="utf-8",
    )
    qemu_img.chmod(0o755)

    def invoke(archive: Path, label: str) -> tuple[subprocess.CompletedProcess[str], bytes, str]:
        disk = work / f"{label}.img"
        summary = work / f"{label}.summary"
        diagnostic = work / f"{label}.gzip.log"
        summary.write_text("", encoding="utf-8")
        command = (
            '. "$1"; '
            'qemu_decompress_verified_image "$2" "$3" "$4" "$5" "$6"'
        )
        result = subprocess.run(
            ["sh", "-c", command, "sh", str(QEMU_LIB), str(archive), str(disk),
             str(qemu_img), str(summary), str(diagnostic)],
            capture_output=True, text=True, check=False,
        )
        return result, disk.read_bytes() if disk.exists() else b"", summary.read_text(encoding="utf-8")

    image = b"official OpenWrt raw image fixture\x00" * 50
    good_archive = work / "good.img.gz"
    good_archive.write_bytes(gzip.compress(image))
    result, output, summary = invoke(good_archive, "good")
    check(result.returncode == 0 and output == image and not summary,
          "a normal gzip image decompresses and passes qemu-img inspection")

    trailer_archive = work / "trailer.img.gz"
    trailer_archive.write_bytes(gzip.compress(image) + b"official-mirror-trailing-bytes")
    result, output, summary = invoke(trailer_archive, "trailer")
    check(result.returncode == 0 and output == image and summary.startswith("INFO "),
          "only the exact gzip trailing-garbage warning is accepted after full output")

    corrupt_archive = work / "corrupt.img.gz"
    corrupt_archive.write_bytes(b"not a gzip stream")
    result, output, summary = invoke(corrupt_archive, "corrupt")
    check(result.returncode != 0 and not summary,
          "corrupt gzip input is rejected rather than mistaken for a benign trailer")

# The second guest test boots the official kernel/rootfs and installs the
# built package with the native apk/opkg implementation. These checks protect
# its release-specific network, retry and live LuCI assertions from regressions.
SMOKE_SCRIPT = ROOT / "test/openwrt-qemu-smoke.py"
smoke_source = SMOKE_SCRIPT.read_text(encoding="utf-8")
ast.parse(smoke_source, filename=str(SMOKE_SCRIPT))
check("ip addr add 10.0.2.15/24 dev eth1" in smoke_source and
      "ip route add default via 10.0.2.2 dev eth1" in smoke_source and
      "nameserver 10.0.2.3" in smoke_source and
      "uci -q get network.wan" not in smoke_source,
      "the guest uses deterministic SLIRP WAN/DNS setup instead of an optional UCI WAN section")
check("class ConnectProxyHandler" in smoke_source and
      "def do_CONNECT" in smoke_source and
      "def do_GET" in smoke_source and
      "def _allowed_host" in smoke_source and
      'host.lower() == "downloads.openwrt.org"' in smoke_source and
      "urllib.request.urlopen(request, timeout=60)" in smoke_source and
      "uclient-fetch -4 -T 25 -O /dev/null --proxy=" in smoke_source and
      "opkg update" in smoke_source and
      "apk --timeout 20 update" in smoke_source,
      "the guest uses a host-TLS or CONNECT relay restricted to official OpenWrt HTTPS feeds")
check("nslookup downloads.openwrt.org 10.0.2.3" in smoke_source and
      "proxy.shutdown()" in smoke_source and
      "proxy.server_close()" in smoke_source,
      "the guest performs a real DNS lookup and the temporary proxy is always closed")
check("apk --timeout 20 update" in smoke_source and
      'for attempt in 1 2 3; do' in smoke_source and
      "exit 1; fi" in smoke_source and
      "timeout=120" in smoke_source,
      "APK feed refresh uses bounded idle time, retries transient failures and fails closed")
check("apk --timeout 30 add" in smoke_source and
      "opkg update" in smoke_source and
      "for attempt in 1 2 3; do" in smoke_source,
      "both native package managers exercise bounded/retried installation preparation")
check('child.sendline(f"( {command} ); __zgz_rc=$?; echo {marker}$__zgz_rc")' in smoke_source,
      "guest commands run in a subshell so set -e cannot kill the status-reporting shell")
check("zirgozar-deps start" in smoke_source and
      "opkg list-installed dnsmasq-full" in smoke_source and
      "apk info -e dnsmasq-full" in smoke_source,
      "the S94 runtime dependency service replaces stock dnsmasq with dnsmasq-full")
check("ls -l /etc/config/zirgozar_server | cut -c 2-10" in smoke_source and
      "rw-------" in smoke_source and
      "stat -c %a" not in smoke_source and
      "timeout=30" in smoke_source and
      "test -x /usr/libexec/rpcd/luci.zirgozar" in smoke_source,
      "short BusyBox-safe guest commands verify the package payload and private config mode without stat")
check("apk --timeout 120 add luci uhttpd uhttpd-mod-ubus" in smoke_source and
      "opkg install luci uhttpd uhttpd-mod-ubus" in smoke_source,
      "the guest installs the official LuCI framework on both package-manager paths")
check("/cgi-bin/luci/admin/services/zirgozar/settings" in smoke_source and
      '("settings", "profiles", "nodes", "github_tunnel")' in smoke_source and
      '("navigation.js", "i18n.js", "status.js")' in smoke_source,
      "the running LuCI dispatcher, Zirgozar service route, all principal views and shared modules are requested over HTTP")
check("ubus call luci.zirgozar health '{}'" in smoke_source and
      "luci.zirgozar" in smoke_source and
      "/luci-static/resources/view/zirgozar/github_tunnel.js" in smoke_source,
      "the real rpcd health method and GitHub Tunnel LuCI asset are exercised after install")

print(f"openwrt-qemu: {checks} passed, 0 failed")
