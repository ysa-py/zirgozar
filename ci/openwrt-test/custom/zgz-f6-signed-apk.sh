#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Signed APK path: the untrusted baseline was installed by guest-test.sh;
# remove it, reject a valid but unrelated public key, then trust the exact
# public key exported by the package build and install without --allow-untrusted.
set -eu

if [ "$PACKAGE_FORMAT" = ipk ]; then
  printf 'WARN: signed APK verification is not applicable on the OpenWrt 24.10 opkg/IPK path\n'
  exit 0
fi
[ "$PACKAGE_FORMAT" = apk ]

apk del zirgozar
rm -f /etc/apk/keys/zirgozar.pem

uclient-fetch -q -O /tmp/zirgozar-bad.pem "$HOST_BASE/zirgozar-bad.pem"
install -m 0644 /tmp/zirgozar-bad.pem /etc/apk/keys/zirgozar.pem
if apk verify /tmp/zirgozar.pkg > /tmp/zirgozar-bad-key.log 2>&1; then
  echo "FAIL: APK verifier accepted a public key unrelated to the build signer"
  exit 1
fi
if apk info -e zirgozar >/dev/null 2>&1; then
  echo "FAIL: package became installed after a rejected signature check"
  exit 1
fi
printf 'PASS: APK verification rejected an unrelated public key before installation\n'

uclient-fetch -q -O /tmp/zirgozar-build.pem "$HOST_BASE/zirgozar-build.pem"
printf '%s  %s\n' "$PUBKEY_SHA256" /tmp/zirgozar-build.pem | sha256sum --check
install -m 0644 /tmp/zirgozar-build.pem /etc/apk/keys/zirgozar.pem
apk verify /tmp/zirgozar.pkg
apk add --no-interactive --force-non-repository /tmp/zirgozar.pkg
apk info -e zirgozar >/dev/null
printf 'PASS: signed APK verified and installed without --allow-untrusted\n'
