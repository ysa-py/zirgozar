#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Test-only stubs exercise the shipped geo integrity functions without a network.
set -eu
ROOT="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
mkdir -p "$TMP/lib" "$TMP/bin" "$TMP/etc/geo" "$TMP/source"
SCRIPT="$ROOT/package/zirgozar/files/zgz-geo"
export TMP TEST_GEO_DIR="$TMP/etc/geo" TEST_SOURCE_DIR="$TMP/source"
export ZGZ_LIB="$TMP/lib" ZGZ_ETC="$TMP/etc" ZGZ_RUN="$TMP/run"
mkdir -p "$ZGZ_RUN"
export GEO_SHA="" GEO_SIGN_KEY="" GEO_SIG_URL=""
export GEOIP_URL="https://geo.test/geoip.dat"
export GEOSITE_URL="https://geo.test/geosite.dat"
cat > "$TMP/lib/zgz-common.sh" <<'COMMON'
cfg() {
  case "$1" in
    geo_dir) printf '%s\n' "$TEST_GEO_DIR" ;;
    geoip_url) printf '%s\n' "$GEOIP_URL" ;;
    geosite_url) printf '%s\n' "$GEOSITE_URL" ;;
    geoip_sha256) printf '%s\n' "$GEO_SHA" ;;
    geosite_sha256) printf '\n' ;;
    geo_sign_key) printf '%s\n' "$GEO_SIGN_KEY" ;;
    geoip_sig_url) printf '%s\n' "$GEO_SIG_URL" ;;
    geosite_sig_url) printf '\n' ;;
    *) printf '\n' ;;
  esac
}
remote_size() { wc -c < "$TEST_SOURCE_DIR/$(basename "$1")"; }
human_size() { printf '%s bytes' "$1"; }
download_checked() { cp "$TEST_SOURCE_DIR/$(basename "$1")" "$2"; }
find_xray() { printf '%s\n' "$TEST_XRAY"; }
log() { :; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
say_message() { printf '%s\n' "$*" > "$ZGZ_RUN/message"; }
clear_message() { rm -f "$ZGZ_RUN/message"; }
cfg_bool() { printf '0\n'; }
file_size() { wc -c < "$1"; }
free_bytes() { printf '999999999\n'; }
json_escape() { printf '%s' "$1"; }
geo_dir() { [ -s "$TEST_GEO_DIR/geoip.dat" ] && [ -s "$TEST_GEO_DIR/geosite.dat" ]; }
COMMON

cat > "$TMP/bin/curl" <<'CURL'
#!/bin/sh
set -eu
out=''
url=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift; out="$1" ;;
    https://*) url="$1" ;;
  esac
  shift
done
case "$url" in
  https://sig.test/geoip.sig)
    [ -n "$out" ]
    cp "$TEST_SOURCE_DIR/geoip.sig" "$out"
    ;;
  https://github.com/bootmortis/*) exit 22 ;;
  *) exit 22 ;;
esac
CURL
chmod 0755 "$TMP/bin/curl"

cat > "$TMP/bin/usign" <<'USIGN'
#!/bin/sh
set -eu
pub=''; msg=''; sig=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    -p) shift; pub="$1" ;;
    -m) shift; msg="$1" ;;
    -x) shift; sig="$1" ;;
  esac
  shift
done
[ -r "$pub" ] && [ -s "$msg" ] && [ -s "$sig" ]
expected="$(sha256sum "$msg" | cut -d ' ' -f1)"
[ "$(cat "$sig")" = "valid:$expected" ]
USIGN
chmod 0755 "$TMP/bin/usign"

cat > "$TMP/xray" <<'XRAY'
#!/bin/sh
set -eu
test -s "$XRAY_LOCATION_ASSET/geoip.dat"
test -s "$XRAY_LOCATION_ASSET/geosite.dat"
XRAY
chmod 0755 "$TMP/xray"
export TEST_XRAY="$TMP/xray"
export PATH="$TMP/bin:$PATH"

printf 'old-geoip\n' > "$TEST_GEO_DIR/geoip.dat"
printf 'old-geosite\n' > "$TEST_GEO_DIR/geosite.dat"
printf 'new-geoip\n' > "$TEST_SOURCE_DIR/geoip.dat"
printf 'new-geosite\n' > "$TEST_SOURCE_DIR/geosite.dat"
good_sha="$(sha256sum "$TEST_SOURCE_DIR/geoip.dat" | cut -d ' ' -f1)"
export GEO_SHA="$good_sha"
if ! sh "$SCRIPT" update geoip > "$TMP/update-good.out" 2>&1; then
  cat "$TMP/update-good.out" >&2
  echo "FAIL: correct SHA-256 update was rejected" >&2
  exit 1
fi
grep -qx 'new-geoip' "$TEST_GEO_DIR/geoip.dat"
sh "$SCRIPT" verify | grep -q '^geoip: ok$'
printf 'PASS: correct configured SHA-256 allows the new geo file and offline verify reports OK\n'

printf 'old-geoip\n' > "$TEST_GEO_DIR/geoip.dat"
export GEO_SHA="$(printf '%064d' 0)"
if sh "$SCRIPT" update geoip > "$TMP/update-bad-sha.out" 2>&1; then
  echo "FAIL: bad SHA-256 was accepted" >&2
  exit 1
fi
grep -qx 'old-geoip' "$TEST_GEO_DIR/geoip.dat"
test ! -e "$TEST_GEO_DIR/geoip.dat.new"
printf 'PASS: SHA-256 mismatch is fail-closed and preserves the previous geo file\n'

printf 'old-geoip\n' > "$TEST_GEO_DIR/geoip.dat"
export GEO_SHA=""
export GEO_SIGN_KEY="$TMP/public.key"
export GEO_SIG_URL="https://sig.test/geoip.sig"
printf 'test-public-key\n' > "$GEO_SIGN_KEY"
sha="$(sha256sum "$TEST_SOURCE_DIR/geoip.dat" | cut -d ' ' -f1)"
printf 'valid:%s\n' "$sha" > "$TEST_SOURCE_DIR/geoip.sig"
if ! sh "$SCRIPT" update geoip > "$TMP/update-good-sig.out" 2>&1; then
  cat "$TMP/update-good-sig.out" >&2
  echo "FAIL: valid configured usign signature was rejected" >&2
  exit 1
fi
grep -qx 'new-geoip' "$TEST_GEO_DIR/geoip.dat"
test -s "$TEST_GEO_DIR/geoip.dat.sig"
sh "$SCRIPT" verify | grep -q '^geoip: ok$'
printf 'PASS: configured detached signature is fetched, verified and retained beside the installed geo file\n'

printf 'old-geoip\n' > "$TEST_GEO_DIR/geoip.dat"
printf 'invalid-signature\n' > "$TEST_SOURCE_DIR/geoip.sig"
if sh "$SCRIPT" update geoip > "$TMP/update-bad-sig.out" 2>&1; then
  echo "FAIL: invalid detached signature was accepted" >&2
  exit 1
fi
grep -qx 'old-geoip' "$TEST_GEO_DIR/geoip.dat"
test ! -e "$TEST_GEO_DIR/geoip.dat.new"
test ! -e "$TEST_GEO_DIR/geoip.dat.sig.new"
printf 'PASS: invalid detached signature is fail-closed and preserves previous data\n'

export GEO_SIG_URL="http://sig.test/geoip.sig"
if sh "$SCRIPT" update geoip > "$TMP/update-http-sig.out" 2>&1; then
  echo "FAIL: non-HTTPS signature URL was accepted" >&2
  exit 1
fi
grep -qx 'old-geoip' "$TEST_GEO_DIR/geoip.dat"
printf 'PASS: configured signature URL must use HTTPS\n'

export GEO_SIG_URL="https://sig.test/geoip.sig"
head -c 5000 /dev/zero > "$TEST_SOURCE_DIR/geoip.sig"
if sh "$SCRIPT" update geoip > "$TMP/update-large-sig.out" 2>&1; then
  echo "FAIL: oversized signature file was accepted" >&2
  exit 1
fi
grep -qx 'old-geoip' "$TEST_GEO_DIR/geoip.dat"
printf 'PASS: oversized detached signature is rejected and previous data is preserved\n'
