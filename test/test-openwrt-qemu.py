#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Regression tests for the checksum-pinned OpenWrt System-QEMU harness."""
from __future__ import annotations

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
check('apk add --no-interactive --no-cache luci uhttpd uhttpd-mod-ubus' in source and
      'opkg install luci uhttpd uhttpd-mod-ubus' in source,
      "both package managers install the official LuCI stack and HTTP ubus module")
check('/etc/init.d/rpcd start' in source and '/etc/init.d/uhttpd start' in source and
      'http://127.0.0.1/cgi-bin/luci' in source,
      "the guest starts rpcd/uhttpd and exercises the live LuCI CGI endpoint")
check('admin/services/zirgozar/settings' in source and
      'settings profiles nodes github_tunnel' in source and
      'navigation.js i18n.js status.js' in source,
      "the guest fetches the real Zirgozar service route, views and shared LuCI modules over HTTP")
check('uhttpd served four real Zirgozar LuCI views' in source and
      'LuCI backend RPC returned healthy Zirgozar version' in source,
      "the guest acceptance records web assets and post-start RPC health")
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

print(f"openwrt-qemu: {checks} passed, 0 failed")
