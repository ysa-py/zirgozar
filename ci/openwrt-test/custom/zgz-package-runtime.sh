#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Package payload, permissions, executable helpers and live rpcd/ubus contract.
set -eu

test -s /etc/config/zirgozar
test -s /etc/config/zirgozar_gt_rotate
UCI_PERMS="$(ls -ld /etc/config/zirgozar_gt_rotate)"
UCI_MODE="$(printf '%s\n' "$UCI_PERMS" | awk '{print $1}')"
[ "$UCI_MODE" = "-rw-------" ]
printf 'PASS: persistent UCI configuration is present and the rotation config is mode 0600\n'

test -x /etc/init.d/zirgozar
test -x /etc/init.d/zirgozar-gt-provision
test -x /etc/init.d/zirgozar-gt-rotate
test -x /usr/libexec/zirgozar/zgz-gt-crypto
test -x /usr/libexec/zirgozar/zgz-gt-provision
test -s /usr/share/zirgozar/github-tunnel/gt-rotate-dispatch.yml
test -s /usr/share/zirgozar/github-tunnel/gh-account-rotator.mjs
test -s /usr/share/doc/zirgozar/golang-x-crypto.LICENSE
test -s /usr/share/doc/zirgozar/golang-x-sys.LICENSE
test -L /etc/rc.d/S96zirgozar-gt-provision
test -x /usr/libexec/rpcd/luci.zirgozar
test -x /usr/libexec/zgz-rpc
sh -n /etc/init.d/zirgozar
sh -n /etc/init.d/zirgozar-gt-provision
sh -n /etc/init.d/zirgozar-gt-rotate
sh -n /usr/libexec/rpcd/luci.zirgozar
[ "$(uci -q get zirgozar.config.enabled)" = "0" ]
/usr/libexec/zirgozar/zgz-gt-provision version > /tmp/gt-provision-version.txt
test -s /tmp/gt-provision-version.txt
/usr/libexec/zirgozar/zgz-gt-crypto github status > /tmp/gt-github-status.json
test -s /tmp/gt-github-status.json
printf 'PASS: init scripts, provisioning alias, Go helper, licences and safe UCI defaults are installed\n'

/usr/libexec/zgz-rpc ensure
ubus list | grep -Fxq luci.zirgozar
ubus call luci.zirgozar health '{}' > /tmp/zirgozar-ubus-health.json
HEALTH_JSON="$(cat /tmp/zirgozar-ubus-health.json)"
EXPECTED_VERSION="$(cat /etc/zirgozar/version)"
ucode -e 'let v=json(ARGV[0]); exit(type(v)=="object" && v.ok==true && v.version==ARGV[1] ? 0 : 1);' "$HEALTH_JSON" "$EXPECTED_VERSION"
printf 'PASS: rpcd registered luci.zirgozar and its health RPC returned the installed version\n'
