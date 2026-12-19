#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Guest-side acceptance contract. The host runner substitutes validated
# version, format, port, summary markers and public-key digest values.
set -eu

OPENWRT_VERSION='__OPENWRT_VERSION__'
PACKAGE_FORMAT='__PACKAGE_FORMAT__'
HTTP_PORT='__HTTP_PORT__'
PUBKEY_SHA256='__PUBKEY_SHA256__'
SUMMARY_START='__SUMMARY_START__'
SUMMARY_END='__SUMMARY_END__'
SUMMARY=/tmp/summary.txt
HOST_BASE="http://10.0.2.2:$HTTP_PORT"
LAST_CHECK="initial guest setup"

export OPENWRT_VERSION PACKAGE_FORMAT HTTP_PORT PUBKEY_SHA256 HOST_BASE

: > "$SUMMARY"
record_pass() { printf 'PASS: %s\n' "$*" | tee -a "$SUMMARY"; }

finish() {
  rc=$?
  trap - EXIT
  if [ "$rc" -ne 0 ]; then
    if ! grep -q '^FAIL:' "$SUMMARY"; then
      printf 'FAIL: %s (exit %s)\n' "$LAST_CHECK" "$rc" | tee -a "$SUMMARY"
    fi
  fi
  if grep -q '^FAIL:' "$SUMMARY"; then result=FAIL; else result=PASS; fi
  printf 'RESULT: %s\n' "$result" | tee -a "$SUMMARY"
  exit "$rc"
}
trap finish EXIT HUP INT TERM

LAST_CHECK="OpenWrt release and architecture"
. /etc/openwrt_release
[ "$DISTRIB_RELEASE" = "$OPENWRT_VERSION" ]
[ "$(uname -m)" = "x86_64" ]
record_pass "booted official OpenWrt $OPENWRT_VERSION x86_64 system image"

LAST_CHECK="guest network bootstrap"
NETDEV=''
attempt=0
while [ "$attempt" -lt 60 ]; do
  if ip link show dev br-lan >/dev/null 2>&1; then NETDEV=br-lan; break; fi
  attempt=$((attempt + 1))
  sleep 1
done
if [ -z "$NETDEV" ] && ip link show dev eth0 >/dev/null 2>&1; then NETDEV=eth0; fi
[ -n "$NETDEV" ]
ip link set dev "$NETDEV" up
ip addr replace 10.0.2.15/24 dev "$NETDEV"
ip route replace default via 10.0.2.2 dev "$NETDEV"
printf 'nameserver 10.0.2.3\n' > /tmp/zirgozar-resolv.conf
ln -sf /tmp/zirgozar-resolv.conf /etc/resolv.conf
ip route get 10.0.2.2 | grep -q 'dev '
record_pass "configured deterministic QEMU guest address, route and DNS"

LAST_CHECK="download locally built package"
attempt=0
while [ "$attempt" -lt 20 ]; do
  if uclient-fetch -q -O /tmp/zirgozar.pkg "$HOST_BASE/zirgozar.pkg"; then break; fi
  attempt=$((attempt + 1))
  sleep 2
done
[ -s /tmp/zirgozar.pkg ]
record_pass "downloaded the x86_64 package built in this workflow"

LAST_CHECK="version-specific package-manager installation"
case "$PACKAGE_FORMAT" in
  apk)
    apk update
    apk add --allow-untrusted --no-interactive --force-non-repository /tmp/zirgozar.pkg
    apk info -e zirgozar >/dev/null
    record_pass "baseline APK install completed with the existing --allow-untrusted path"
    ;;
  ipk)
    opkg update
    opkg install /tmp/zirgozar.pkg
    opkg status zirgozar | grep -q '^Status: .* installed'
    record_pass "installed the real Zirgozar IPK using OpenWrt opkg"
    ;;
  *)
    echo "unsupported package format: $PACKAGE_FORMAT" >&2
    exit 1
    ;;
esac

LAST_CHECK="download and execute custom acceptance scenarios"
mkdir -p /tmp/zirgozar-custom
uclient-fetch -q -O /tmp/zirgozar-custom/index.txt "$HOST_BASE/custom/index.txt"
[ -s /tmp/zirgozar-custom/index.txt ]
while IFS= read -r scenario; do
  case "$scenario" in
    ''|*[!A-Za-z0-9._-]*) echo "invalid custom scenario name: $scenario" >&2; exit 1 ;;
  esac
  scenario_path="/tmp/zirgozar-custom/$scenario"
  scenario_log="$scenario_path.log"
  uclient-fetch -q -O "$scenario_path" "$HOST_BASE/custom/$scenario"
  chmod 0755 "$scenario_path"
  if sh "$scenario_path" > "$scenario_log" 2>&1; then
    cat "$scenario_log" | tee -a "$SUMMARY"
  else
    scenario_rc=$?
    cat "$scenario_log" | tee -a "$SUMMARY"
    LAST_CHECK="custom scenario $scenario"
    exit "$scenario_rc"
  fi
done < /tmp/zirgozar-custom/index.txt

LAST_CHECK="summary handoff"
[ -s "$SUMMARY" ]
echo "$SUMMARY_START"
cat "$SUMMARY"
echo "$SUMMARY_END"
