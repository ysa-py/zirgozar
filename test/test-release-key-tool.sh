#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Regression test for tools/make-release-key.sh: it creates a matching key pair,
# never prints the private key, never overwrites a private key and never
# replaces the committed public key without an explicit acknowledgement.
set -u
cd "$(dirname "$0")/.." || exit 1
command -v openssl >/dev/null 2>&1 || { echo "  FAIL - openssl is required for this test"; exit 1; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "  ok   - $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL - $1"; }
tool="$PWD/tools/make-release-key.sh"

out="$(ZGZ_PUBLIC_KEY_PATH="$W/pub/zirgozar.pem" sh "$tool" "$W/key" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -s "$W/key/zirgozar-release.key" ] && [ -s "$W/pub/zirgozar.pem" ] && ok 'creates a key pair' || bad "create (rc=$rc)"
[ "$(stat -c %a "$W/key/zirgozar-release.key")" = 600 ] && ok 'private key is mode 0600' || bad 'private key mode'
openssl pkey -in "$W/key/zirgozar-release.key" -pubout 2>/dev/null | cmp -s - "$W/pub/zirgozar.pem" && ok 'public key matches the private key' || bad 'pair mismatch'
printf '%s' "$out" | grep -q 'BEGIN' && bad 'the tool printed key material' || ok 'no key material is printed'
printf '%s' "$out" | grep -q 'gh secret set ZGZ_RELEASE_APK_KEY' && ok 'prints the exact secret command' || bad 'no secret command'

ZGZ_PUBLIC_KEY_PATH="$W/pub/zirgozar.pem" ZGZ_REPLACE_TRUST_ANCHOR=yes sh "$tool" "$W/key" >/dev/null 2>&1
[ $? != 0 ] && ok 'refuses to overwrite an existing private key' || bad 'overwrote a private key'

before="$(cksum < "$W/pub/zirgozar.pem")"
ZGZ_PUBLIC_KEY_PATH="$W/pub/zirgozar.pem" sh "$tool" "$W/key2" >/dev/null 2>&1; rc=$?
[ "$rc" != 0 ] && [ "$(cksum < "$W/pub/zirgozar.pem")" = "$before" ] && [ ! -e "$W/key2" ] && ok 'refuses to replace the trust anchor without acknowledgement' || bad "silent trust-anchor change (rc=$rc)"
ZGZ_PUBLIC_KEY_PATH="$W/pub/zirgozar.pem" ZGZ_REPLACE_TRUST_ANCHOR=yes sh "$tool" "$W/key2" >/dev/null 2>&1
[ $? = 0 ] && [ "$(cksum < "$W/pub/zirgozar.pem")" != "$before" ] && ok 'replaces it when explicitly acknowledged' || bad 'acknowledged replacement'

git diff --quiet -- build/keys/zirgozar.pem && ok 'build/keys/zirgozar.pem was not modified' || bad 'committed key modified'

echo "release-key tool: $pass passed, $fail failed"
[ "$fail" = 0 ]
