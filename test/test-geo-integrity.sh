#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Test-only stubs exercise the shipped geo integrity functions without a network.
set -eu

ROOT="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
mkdir -p "$TMP/lib" "$TMP/bin" "$TMP/etc/geo" "$TMP/source" "$TMP/run"
SCRIPT="\${ZGZ_GEO_SCRIPT:-$ROOT/package/zirgozar/files/zgz-geo}"

export TMP TEST_GEO_DIR="$TMP/etc/geo" TEST_SOURCE_DIR="$TMP/source"
export ZGZ_LIB="$TMP/lib" ZGZ_ETC="$TMP/etc" ZGZ_RUN="$TMP/run"
export GEO_SHA="" GEOSITE_SHA="" GEO_SIGN_KEY="" GEO_SIG_URL="" GEOSITE_SIG_URL=""
export GEOIP_URL="https://geo.test/geoip.dat"
export GEOSITE_URL="https://geo.test/geosite.dat"

cat > "$TMP/lib/zgz-common.sh" <<'COMMON'
cfg() {
  case "$1" in
    geo_dir) printf '%s\n' "$TEST_GEO_DIR" ;;
    geoip_url) printf '%s\n' "$GEOIP_URL" ;;
    geosite_url) printf '%s\n' "$GEOSITE_URL" ;;
    geoip_sha256) printf '%s\n' "$GEO_SHA" ;;
    geosite_sha256) printf '%s\n' "$GEOSITE_SHA" ;;
    geo_sign_key) printf '%s\n' "$GEO_SIGN_KEY" ;;
    geoip_sig_url) printf '%s\n' "$GEO_SIG_URL" ;;
    geosite_sig_url) printf '%s\n' "$GEOSITE_SIG_URL" ;;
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
  https://sig.test/geosite.sig)
    [ -n "$out" ]
    cp "$TEST_SOURCE_DIR/geosite.sig" "$out"
    ;;
  https://github.com/bootmortis/*) exit 22 ;;
  *) exit 22 ;;
esac
CURL
chmod 0755 "$TMP/bin/curl"

cat > "$TMP/bin/usign" <<'USIGN'
#!/bin/sh
set -eu
pub=''
msg=''
sig=''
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

set_old_geo_pair() {
  printf 'old-geoip\n' > "$TEST_GEO_DIR/geoip.dat"
  printf 'old-geosite\n' > "$TEST_GEO_DIR/geosite.dat"
  _old_ip_sha="$(sha256sum "$TEST_GEO_DIR/geoip.dat" | cut -d ' ' -f1)"
  _old_site_sha="$(sha256sum "$TEST_GEO_DIR/geosite.dat" | cut -d ' ' -f1)"
  OLD_IP_SIG="valid:$_old_ip_sha"
  OLD_SITE_SIG="valid:$_old_site_sha"
  printf '%s\n' "$OLD_IP_SIG" > "$TEST_GEO_DIR/geoip.dat.sig"
  printf '%s\n' "$OLD_SITE_SIG" > "$TEST_GEO_DIR/geosite.dat.sig"
}

assert_old_geo_pair() {
  grep -qx 'old-geoip' "$TEST_GEO_DIR/geoip.dat"
  grep -qx 'old-geosite' "$TEST_GEO_DIR/geosite.dat"
  [ "$(cat "$TEST_GEO_DIR/geoip.dat.sig")" = "$OLD_IP_SIG" ]
  [ "$(cat "$TEST_GEO_DIR/geosite.dat.sig")" = "$OLD_SITE_SIG" ]
  sh "$SCRIPT" verify > "$TMP/verify.out" 2>&1 || {
    cat "$TMP/verify.out" >&2
    return 1
  }
  grep -qx 'geoip: ok' "$TMP/verify.out"
  grep -qx 'geosite: ok' "$TMP/verify.out"
}

make_path_without() {
  _path="$1"
  _omit="$2"
  mkdir -p "$_path"
  for _cmd in sh dirname pwd cp wc basename sha256sum cut tr rm mkdir date cat grep tail head sed sort chmod mv curl usign; do
    [ "$_cmd" = "$_omit" ] && continue
    _resolved="$(command -v "$_cmd" 2>/dev/null)" || continue
    case "$_resolved" in
      /*) ln -s "$_resolved" "$_path/$_cmd" ;;
    esac
  done
}

# Prepare two realistic source files and prove both optional digests work.
set_old_geo_pair
printf 'new-geoip\n' > "$TEST_SOURCE_DIR/geoip.dat"
printf 'new-geosite\n' > "$TEST_SOURCE_DIR/geosite.dat"

good_ip_sha="$(sha256sum "$TEST_SOURCE_DIR/geoip.dat" | cut -d ' ' -f1)"
export GEO_SHA="$good_ip_sha"
if ! sh "$SCRIPT" update geoip > "$TMP/update-good-ip.out" 2>&1; then
  cat "$TMP/update-good-ip.out" >&2
  echo "FAIL: correct geoip SHA-256 update was rejected" >&2
  exit 1
fi
grep -qx 'new-geoip' "$TEST_GEO_DIR/geoip.dat"
sh "$SCRIPT" verify > "$TMP/verify-ip.out"
grep -qx 'geoip: ok' "$TMP/verify-ip.out"
printf 'PASS: correct geoip SHA-256 is enforced and offline verify reports OK\n'

good_site_sha="$(sha256sum "$TEST_SOURCE_DIR/geosite.dat" | cut -d ' ' -f1)"
export GEOSITE_SHA="$good_site_sha"
if ! sh "$SCRIPT" update geosite > "$TMP/update-good-site.out" 2>&1; then
  cat "$TMP/update-good-site.out" >&2
  echo "FAIL: correct geosite SHA-256 update was rejected" >&2
  exit 1
fi
grep -qx 'new-geosite' "$TEST_GEO_DIR/geosite.dat"
sh "$SCRIPT" verify > "$TMP/verify-site.out"
grep -qx 'geosite: ok' "$TMP/verify-site.out"
printf 'PASS: correct geosite SHA-256 is independently enforced\n'
export GEO_SHA="" GEOSITE_SHA=""

# A configured digest is a hard requirement; an unavailable utility fails closed.
export GEO_SIGN_KEY="$TMP/public.key"
export GEO_SIG_URL="https://sig.test/geoip.sig"
export GEOSITE_SIG_URL="https://sig.test/geosite.sig"
printf 'test-public-key\n' > "$GEO_SIGN_KEY"
set_old_geo_pair
good_ip_sha="$(sha256sum "$TEST_SOURCE_DIR/geoip.dat" | cut -d ' ' -f1)"
export GEO_SHA="$good_ip_sha"
make_path_without "$TMP/no-sha-bin" sha256sum
if PATH="$TMP/no-sha-bin" sh "$SCRIPT" update geoip > "$TMP/update-no-sha.out" 2>&1; then
  echo "FAIL: update was accepted without the configured SHA-256 utility" >&2
  exit 1
fi
export GEO_SHA=""
assert_old_geo_pair
test ! -e "$TEST_GEO_DIR/geoip.dat.new"
printf 'PASS: configured SHA-256 fails closed when sha256sum is unavailable and the signed old pair is intact\n'

# Configure detached signatures for both data files and verify both installed pairs.
export GEO_SIGN_KEY="$TMP/public.key"
export GEO_SIG_URL="https://sig.test/geoip.sig"
export GEOSITE_SIG_URL="https://sig.test/geosite.sig"
printf 'test-public-key\n' > "$GEO_SIGN_KEY"
_ip_sha="$(sha256sum "$TEST_SOURCE_DIR/geoip.dat" | cut -d ' ' -f1)"
_site_sha="$(sha256sum "$TEST_SOURCE_DIR/geosite.dat" | cut -d ' ' -f1)"
printf 'valid:%s\n' "$_ip_sha" > "$TEST_SOURCE_DIR/geoip.sig"
printf 'valid:%s\n' "$_site_sha" > "$TEST_SOURCE_DIR/geosite.sig"

if ! sh "$SCRIPT" update geoip > "$TMP/update-good-ip-sig.out" 2>&1; then
  cat "$TMP/update-good-ip-sig.out" >&2
  echo "FAIL: valid configured geoip signature was rejected" >&2
  exit 1
fi
if ! sh "$SCRIPT" update geosite > "$TMP/update-good-site-sig.out" 2>&1; then
  cat "$TMP/update-good-site-sig.out" >&2
  echo "FAIL: valid configured geosite signature was rejected" >&2
  exit 1
fi
grep -qx 'new-geoip' "$TEST_GEO_DIR/geoip.dat"
grep -qx 'new-geosite' "$TEST_GEO_DIR/geosite.dat"
test -s "$TEST_GEO_DIR/geoip.dat.sig"
test -s "$TEST_GEO_DIR/geosite.dat.sig"
sh "$SCRIPT" verify > "$TMP/verify-signed.out"
grep -qx 'geoip: ok' "$TMP/verify-signed.out"
grep -qx 'geosite: ok' "$TMP/verify-signed.out"
printf 'PASS: both geo databases fetch, verify and retain detached signatures\n'

REAL_MV="$(command -v mv)"
export REAL_MV
mkdir -p "$TMP/fail-mv-bin"
cat > "$TMP/fail-mv-bin/mv" <<'MV'
#!/bin/sh
set -eu
dest=''
for arg do dest="$arg"; done
if [ "$dest" = "$MV_FAIL_DEST" ] && [ ! -e "$MV_FAIL_MARKER" ]; then
  : > "$MV_FAIL_MARKER"
  exit 73
fi
exec "$REAL_MV" "$@"
MV
chmod 0755 "$TMP/fail-mv-bin/mv"

# An ordinary failure while installing either member must restore the old pair.
set_old_geo_pair
MV_FAIL_MARKER="$TMP/fail-signature-rename.once"
if PATH="$TMP/fail-mv-bin:$PATH" MV_FAIL_DEST="$TEST_GEO_DIR/geoip.dat.sig" MV_FAIL_MARKER="$MV_FAIL_MARKER" \
  sh "$SCRIPT" update geoip > "$TMP/fail-signature-rename.out" 2>&1; then
  echo "FAIL: injected signature rename failure was accepted" >&2
  exit 1
fi
assert_old_geo_pair
test ! -e "$TEST_GEO_DIR/geoip.dat.new"
test ! -e "$TEST_GEO_DIR/geoip.dat.sig.new"
test ! -e "$TEST_GEO_DIR/geoip.dat.rollback"
test ! -e "$TEST_GEO_DIR/geoip.dat.sig.rollback"
printf 'PASS: failed signature rename restores the previous data/signature pair\n'

set_old_geo_pair
MV_FAIL_MARKER="$TMP/fail-data-rename.once"
if PATH="$TMP/fail-mv-bin:$PATH" MV_FAIL_DEST="$TEST_GEO_DIR/geoip.dat" MV_FAIL_MARKER="$MV_FAIL_MARKER" \
  sh "$SCRIPT" update geoip > "$TMP/fail-data-rename.out" 2>&1; then
  echo "FAIL: injected data rename failure was accepted" >&2
  exit 1
fi
assert_old_geo_pair
test ! -e "$TEST_GEO_DIR/geoip.dat.new"
test ! -e "$TEST_GEO_DIR/geoip.dat.sig.new"
test ! -e "$TEST_GEO_DIR/geoip.dat.rollback"
test ! -e "$TEST_GEO_DIR/geoip.dat.sig.rollback"
printf 'PASS: failed data rename restores the previous data/signature pair\n'

# Missing signature URL/file, missing usign, invalid signatures and unsafe URLs
# are all hard failures while a trusted key is configured.
set_old_geo_pair
export GEO_SIG_URL=""
if sh "$SCRIPT" update geoip > "$TMP/missing-url.out" 2>&1; then
  echo "FAIL: missing configured signature URL was accepted" >&2
  exit 1
fi
assert_old_geo_pair
export GEO_SIG_URL="https://sig.test/geoip.sig"
printf 'PASS: missing signature URL is fail-closed\n'

set_old_geo_pair
mv "$TEST_SOURCE_DIR/geoip.sig" "$TEST_SOURCE_DIR/geoip.sig.saved"
if sh "$SCRIPT" update geoip > "$TMP/missing-signature.out" 2>&1; then
  echo "FAIL: missing detached signature was accepted" >&2
  exit 1
fi
mv "$TEST_SOURCE_DIR/geoip.sig.saved" "$TEST_SOURCE_DIR/geoip.sig"
assert_old_geo_pair
printf 'PASS: missing detached signature is fail-closed and preserves the previous pair\n'

make_path_without "$TMP/no-usign-bin" usign
set_old_geo_pair
if PATH="$TMP/no-usign-bin" sh "$SCRIPT" update geoip > "$TMP/no-usign.out" 2>&1; then
  echo "FAIL: update was accepted without the configured usign utility" >&2
  exit 1
fi
assert_old_geo_pair
printf 'PASS: configured signature fails closed when usign is unavailable\n'

set_old_geo_pair
printf 'invalid-signature\n' > "$TEST_SOURCE_DIR/geoip.sig"
if sh "$SCRIPT" update geoip > "$TMP/bad-signature.out" 2>&1; then
  echo "FAIL: invalid detached signature was accepted" >&2
  exit 1
fi
assert_old_geo_pair
test ! -e "$TEST_GEO_DIR/geoip.dat.new"
test ! -e "$TEST_GEO_DIR/geoip.dat.sig.new"
printf 'PASS: invalid detached signature is fail-closed and preserves the previous pair\n'

set_old_geo_pair
export GEO_SIG_URL="http://sig.test/geoip.sig"
if sh "$SCRIPT" update geoip > "$TMP/http-signature.out" 2>&1; then
  echo "FAIL: non-HTTPS signature URL was accepted" >&2
  exit 1
fi
assert_old_geo_pair
printf 'PASS: configured signature URL must use HTTPS\n'

set_old_geo_pair
export GEO_SIG_URL="https://sig.test/geoip.sig"
head -c 5000 /dev/zero > "$TEST_SOURCE_DIR/geoip.sig"
if sh "$SCRIPT" update geoip > "$TMP/oversized-signature.out" 2>&1; then
  echo "FAIL: oversized detached signature was accepted" >&2
  exit 1
fi
assert_old_geo_pair
printf 'PASS: oversized detached signature is rejected and previous pair is preserved\n'
