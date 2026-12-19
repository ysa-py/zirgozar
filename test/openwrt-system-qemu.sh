#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# One parameterized OpenWrt x86_64 system-QEMU acceptance runner.
set -eu
ROOT="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
OPENWRT_VERSION="$OPENWRT_VERSION"
PACKAGE_FORMAT="$PACKAGE_FORMAT"
OUTPUT_DIR="$QEMU_OUTPUT_DIR"
mkdir -p "$OUTPUT_DIR"
SUMMARY="$OUTPUT_DIR/summary.txt"
: > "$SUMMARY"
WORK_DIR=""
HTTP_PID=""
FINAL_FAIL=0
QEMU_RC=0

fail() { printf 'FAIL: %s\n' "$*" >> "$SUMMARY"; FINAL_FAIL=1; }
record_pass() { printf 'PASS: %s\n' "$*" >> "$SUMMARY"; }

finish() {
  rc=$?
  trap - EXIT HUP INT TERM
  if [ -n "$HTTP_PID" ]; then
    if kill -0 "$HTTP_PID" 2>/dev/null; then
      if kill "$HTTP_PID"; then
        wait_rc=0
        if wait "$HTTP_PID"; then wait_rc=0; else wait_rc=$?; fi
        if [ "$wait_rc" -ne 143 ] && [ "$wait_rc" -ne 0 ]; then
          fail "host HTTP server stopped with unexpected status $wait_rc"
        fi
      else
        kill_rc=$?
        fail "could not stop host HTTP server (kill exit $kill_rc)"
      fi
    fi
  fi
  if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
    for log in qemu-serial.log http.log qemu-img-info.txt; do
      if [ -s "$WORK_DIR/$log" ]; then
        if ! cp "$WORK_DIR/$log" "$OUTPUT_DIR/$log"; then fail "could not preserve $log"; fi
      fi
    done
    if ! rm -rf "$WORK_DIR"; then fail "could not clean temporary QEMU workspace"; fi
  fi
  if [ "$rc" -ne 0 ] || [ "$FINAL_FAIL" -ne 0 ]; then
    sed -i '/^RESULT: /d' "$SUMMARY"
    if ! grep -q '^FAIL:' "$SUMMARY"; then fail "OpenWrt QEMU runner exited with status $rc"; fi
    printf 'RESULT: FAIL\n' >> "$SUMMARY"
    exit 1
  fi
  tail_line="$(tail -n 1 "$SUMMARY")"
  if [ "$tail_line" != "RESULT: PASS" ]; then
    sed -i '/^RESULT: /d' "$SUMMARY"
    fail "guest summary was missing RESULT: PASS"
    printf 'RESULT: FAIL\n' >> "$SUMMARY"
    exit 1
  fi
  exit 0
}
trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

case "$OPENWRT_VERSION:$PACKAGE_FORMAT" in
  25.12.6:apk)
    OPENWRT_URL="https://downloads.openwrt.org/releases/25.12.6/targets/x86/64/openwrt-25.12.6-x86-64-generic-ext4-combined.img.gz"
    OPENWRT_SHA256="f8538784d0288b4133a99ac2a68443e4922ffde6343e80df56a5882364b9d499"
    ;;
  24.10.8:ipk)
    OPENWRT_URL="https://downloads.openwrt.org/releases/24.10.8/targets/x86/64/openwrt-24.10.8-x86-64-generic-ext4-combined.img.gz"
    OPENWRT_SHA256="23872c64fdb66d0765e0d17f71453a66e7a91e9ecb10606d5f738e6d166e14ae"
    ;;
  *)
    fail "unsupported OpenWrt/package format pair: $OPENWRT_VERSION/$PACKAGE_FORMAT"
    exit 2
    ;;
esac
if [ "$#" -eq 1 ]; then
  PACKAGE_FILE="$1"
else
  case "$PACKAGE_FORMAT" in
    apk) set -- "$ROOT"/dist/zirgozar-*.apk ;;
    ipk) set -- "$ROOT"/dist/zirgozar_*_x86_64.ipk ;;
  esac
  if [ "$#" -ne 1 ]; then
    fail "expected exactly one $PACKAGE_FORMAT package for $OPENWRT_VERSION; found $#"
    exit 1
  fi
  PACKAGE_FILE="$1"
fi
[ -s "$PACKAGE_FILE" ] || { fail "package is missing or empty: $PACKAGE_FILE"; exit 1; }

for tool in curl gzip sha256sum python3 qemu-img qemu-system-x86_64 expect openssl; do
  command -v "$tool" >/dev/null 2>&1 || { fail "required System-QEMU test tool missing: $tool"; exit 1; }
done
WORK_DIR="$(mktemp -d "$RUNNER_TEMP/zirgozar-system-qemu.XXXXXX")"
WEBROOT="$WORK_DIR/http"
mkdir -p "$WEBROOT/custom"
cp "$PACKAGE_FILE" "$WEBROOT/zirgozar.pkg"

if [ "$PACKAGE_FORMAT" = apk ]; then
  [ -s "$ROOT/dist/zirgozar-build.pem" ] || { fail "APK build public key is missing"; exit 1; }
  cp "$ROOT/dist/zirgozar-build.pem" "$WEBROOT/zirgozar-build.pem"
  PUBKEY_SHA256="$(sha256sum "$WEBROOT/zirgozar-build.pem" | awk '{print $1}')"
  openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$WORK_DIR/bad-key.pem"
  chmod 0600 "$WORK_DIR/bad-key.pem"
  openssl pkey -in "$WORK_DIR/bad-key.pem" -pubout -out "$WEBROOT/zirgozar-bad.pem"
else
  PUBKEY_SHA256="$(printf '%064d' 0)"
  : > "$WEBROOT/zirgozar-build.pem"
  : > "$WEBROOT/zirgozar-bad.pem"
fi

for scenario in "$ROOT"/ci/openwrt-test/custom/zgz-*.sh; do
  [ -f "$scenario" ] || { fail "no custom QEMU scenario found"; exit 1; }
  cp "$scenario" "$WEBROOT/custom/$(basename "$scenario")"
  printf '%s\n' "$(basename "$scenario")" >> "$WEBROOT/custom/index.txt"
done
cp "$ROOT/test/test-geo-integrity.sh" "$WEBROOT/custom/geo-integrity-test.sh"
printf '%s\n' "geo-integrity-test.sh" >> "$WEBROOT/custom/index.txt"
[ -s "$WEBROOT/custom/index.txt" ] || { fail "custom scenario index is empty"; exit 1; }

HTTP_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("0.0.0.0", 0)); print(s.getsockname()[1]); s.close()')"
SUMMARY_START="ZGZ_SUMMARY_START_$$_$(date +%s)"
SUMMARY_END="ZGZ_SUMMARY_END_$$_$(date +%s)"
GUEST="$WORK_DIR/guest-test.sh"
cp "$ROOT/ci/openwrt-test/guest-test.sh" "$GUEST"
python3 - "$GUEST" "$OPENWRT_VERSION" "$PACKAGE_FORMAT" "$HTTP_PORT" "$PUBKEY_SHA256" "$SUMMARY_START" "$SUMMARY_END" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
for old, new in zip(
    ("__OPENWRT_VERSION__", "__PACKAGE_FORMAT__", "__HTTP_PORT__", "__PUBKEY_SHA256__", "__SUMMARY_START__", "__SUMMARY_END__"),
    sys.argv[2:],
):
    if s.count(old) != 1:
        raise SystemExit(f"unexpected placeholder count: {old}")
    s = s.replace(old, new)
p.write_text(s)
PY
chmod 0755 "$GUEST"

HTTP_LOG="$WORK_DIR/http.log"
python3 -m http.server "$HTTP_PORT" --bind 0.0.0.0 --directory "$WEBROOT" > "$HTTP_LOG" 2>&1 &
HTTP_PID=$!
attempt=0
while [ "$attempt" -lt 20 ]; do
  if curl -fsS "http://127.0.0.1:$HTTP_PORT/zirgozar.pkg" -o /dev/null; then break; fi
  attempt=$((attempt + 1))
  sleep 1
done
[ "$attempt" -lt 20 ] || { fail "host HTTP server did not start"; exit 1; }
record_pass "host HTTP server served the package and custom acceptance payloads"

QEMU_NOW="$(date -u '+%Y-%m-%d %H:%M:%S')"
[ -n "$QEMU_NOW" ] || { fail "could not read CI host UTC clock"; exit 1; }
IMAGE_GZ="$WORK_DIR/openwrt.img.gz"
DISK="$WORK_DIR/openwrt.img"
QEMU_LOG="$WORK_DIR/qemu-serial.log"
curl -fsSL --http1.1 --connect-timeout 20 --max-time 180 --retry 5 --retry-all-errors --retry-delay 5 -o "$IMAGE_GZ" "$OPENWRT_URL"
printf '%s  %s\n' "$OPENWRT_SHA256" "$IMAGE_GZ" | sha256sum --check
record_pass "official OpenWrt $OPENWRT_VERSION image SHA-256 verified"
gzip -dc "$IMAGE_GZ" > "$DISK"
qemu-img info "$DISK" > "$WORK_DIR/qemu-img-info.txt"
record_pass "official OpenWrt system image decompressed and inspected"

SUMMARY_START="$SUMMARY_START" SUMMARY_END="$SUMMARY_END" QEMU_BIN="$(command -v qemu-system-x86_64)" \
QEMU_DISK="$DISK" QEMU_LOG="$QEMU_LOG" HTTP_PORT="$HTTP_PORT" QEMU_NOW="$QEMU_NOW" \
expect <<'EXPECT' || QEMU_RC=$?
set timeout 600
log_file -a $env(QEMU_LOG)
set summary_start $env(SUMMARY_START)
set summary_end $env(SUMMARY_END)
spawn $env(QEMU_BIN) \
  -machine pc,accel=tcg -cpu qemu64 -m 1024 -smp 2 \
  -drive file=$env(QEMU_DISK),format=raw,if=ide \
  -boot order=c \
  -netdev user,id=wan0,net=10.0.2.0/24,host=10.0.2.2,dhcpstart=10.0.2.15 \
  -device e1000,netdev=wan0 \
  -display none -serial stdio -monitor none -no-reboot
expect {
  -re {Please press Enter to activate this console} { send -- "\r"; exp_continue }
  -re {OpenWrt login:} { send -- "root\r"; exp_continue }
  -re {login:} { send -- "root\r"; exp_continue }
  -re {Password:} { send -- "\r"; exp_continue }
  -re {root@.*#} {}
  timeout { puts stderr "timed out waiting for the OpenWrt serial login shell"; exit 1 }
  eof { puts stderr "QEMU exited before the OpenWrt serial login shell was ready"; exit 1 }
}
send -- "date -u -s '$env(QEMU_NOW)' >/dev/null 2>&1; echo QEMU_CLOCK_READY=\$?\r"
expect {
  -re {QEMU_CLOCK_READY=0} {}
  -re {QEMU_CLOCK_READY=[1-9][0-9]*} { puts stderr "could not set OpenWrt guest clock"; exit 1 }
  timeout { puts stderr "timed out setting the OpenWrt guest clock"; exit 1 }
}
send -- "NETDEV=''; attempt=0; while ! ip link show dev br-lan >/dev/null 2>&1; do attempt=\$((attempt + 1)); test \$attempt -lt 60 || break; sleep 1; done; if ip link show dev br-lan >/dev/null 2>&1; then NETDEV=br-lan; else NETDEV=eth0; fi; ip link set dev \$NETDEV up && ip addr replace 10.0.2.15/24 dev \$NETDEV && ip route replace default via 10.0.2.2 dev \$NETDEV && printf 'nameserver 10.0.2.3\\n' > /tmp/zirgozar-resolv.conf && ln -sf /tmp/zirgozar-resolv.conf /etc/resolv.conf; echo QEMU_NETWORK_READY=\$?\r"
expect {
  -re {QEMU_NETWORK_READY=0} {}
  -re {QEMU_NETWORK_READY=[1-9][0-9]*} { puts stderr "could not configure OpenWrt guest networking"; exit 1 }
  timeout { puts stderr "timed out configuring guest networking"; exit 1 }
}
send -- "uclient-fetch -q -O /tmp/guest-test.sh http://10.0.2.2:$env(HTTP_PORT)/guest-test.sh; fetch_rc=\$?; if [ \$fetch_rc -eq 0 ]; then sh /tmp/guest-test.sh > /tmp/guest-test.log 2>&1; guest_rc=\$?; else guest_rc=\$fetch_rc; fi; cat /tmp/guest-test.log; echo $summary_start; cat /tmp/summary.txt; echo $summary_end; echo QEMU_SMOKE_DONE=\$guest_rc\r"
expect {
  -re {QEMU_SMOKE_DONE=0} {}
  -re {QEMU_SMOKE_DONE=[1-9][0-9]*} { puts stderr "OpenWrt guest acceptance script reported failure"; set guest_failed 1 }
  timeout { puts stderr "timed out waiting for OpenWrt guest acceptance script"; set guest_failed 1 }
  eof { puts stderr "QEMU exited during OpenWrt guest acceptance"; set guest_failed 1 }
}
send -- "poweroff\r"
expect {
  eof {}
  timeout { puts stderr "OpenWrt guest did not shut down"; set guest_failed 1 }
}
if {[info exists guest_failed] && $guest_failed == 1} { exit 1 }
EXPECT

if [ -s "$QEMU_LOG" ]; then
  python3 "$ROOT/test/collect-openwrt-summary.py" "$QEMU_LOG" "$SUMMARY_START" "$SUMMARY_END" "$SUMMARY" || fail "could not extract a valid guest summary from serial log"
else
  fail "QEMU produced no serial log"
fi
if [ "$QEMU_RC" -ne 0 ]; then fail "QEMU guest boot, package installation or acceptance failed (expect exit $QEMU_RC)"; fi
[ "$FINAL_FAIL" -eq 0 ] || exit 1
tail_line="$(tail -n 1 "$SUMMARY")"
[ "$tail_line" = "RESULT: PASS" ] || { fail "guest summary is not terminal RESULT: PASS"; exit 1; }
# Keep summary.txt byte-for-byte identical to the validated guest summary.
exit 0
