#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Parameterized entry point retained by the single release.yml pipeline.
set -eu
ROOT="$(CDPATH='' cd -- "$(dirname "$0")/../.." && pwd)"
: "${OPENWRT_VERSION:?OPENWRT_VERSION must be set}"
case "$OPENWRT_VERSION" in
  25.12.6) expected_format=apk ;;
  24.10.8) expected_format=ipk ;;
  *) echo "unsupported OpenWrt QEMU release: $OPENWRT_VERSION" >&2; exit 2 ;;
esac
PACKAGE_FORMAT="${PACKAGE_FORMAT:-$expected_format}"
[ "$PACKAGE_FORMAT" = "$expected_format" ] || {
  echo "OpenWrt $OPENWRT_VERSION requires package format $expected_format, not $PACKAGE_FORMAT" >&2
  exit 2
}
export OPENWRT_VERSION PACKAGE_FORMAT
if [ -n "${PACKAGE_FILE:-}" ]; then
  exec sh "$ROOT/test/openwrt-system-qemu.sh" "$PACKAGE_FILE"
fi
exec sh "$ROOT/test/openwrt-system-qemu.sh"
