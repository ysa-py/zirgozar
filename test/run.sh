#!/bin/sh
#
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# Everything, in the order of how much it needs to run.
#
#   sh test/run.sh
#   RIG_XRAY=/path/to/xray sh test/run.sh
#
# test-package and test-stats need nothing at all. test-rules needs an nft on
# the machine and skips itself without one. test-config checks what it can
# without a core and a great deal more with one, which is why the release
# build sets RIG_XRAY.

cd "$(dirname "$0")/.." || exit 1

rc=0
if [ -n "${RIG_APK:-}" ] && [ -n "${RIG_PACKAGE_DIST:-}" ]; then
	python3 test/test-unified-packages.py --apk "$RIG_APK" \
		--arch "${RIG_PACKAGE_ARCH:-arm_cortex-a7_neon-vfpv4}" --dist "$RIG_PACKAGE_DIST" || rc=1
else
	echo "  skip - package-manager migration needs RIG_APK and RIG_PACKAGE_DIST"
fi
sh test/test-package-publish.sh || rc=1
sh test/test-lkg.sh || rc=1
sh test/test-brain-recover-init.sh || rc=1
sh test/test-profile-lock.sh || rc=1
sh test/test-rig-isolation.sh || rc=1
sh test/test-profile-numbers.sh || rc=1
node test/test-profiles-ui.js || rc=1
node test/test-i18n.js || rc=1
sh test/test-start-cancel.sh || rc=1
sh test/test-acl-l2tp.sh || rc=1
sh test/test-country-routing.sh || rc=1
sh test/test-routing-settings.sh || rc=1
sh test/test-transport.sh || rc=1
node test/test-direct-rules-ui.js || rc=1
sh test/test-direct-rules.sh || rc=1
python3 test/test-build-xray-version.py || rc=1
python3 test/test-lx-releases.py || rc=1
if command -v ucode >/dev/null 2>&1; then
	python3 test/test-lx-config.py || rc=1
fi
if [ -n "${RIG_UCODE_MODULE_DIR:-}" ]; then
	if command -v ucode >/dev/null 2>&1; then
		python3 test/test-gt-auth-ucode.py "$(command -v ucode)" "$RIG_UCODE_MODULE_DIR" || rc=1
	else
		echo "  FAIL - RIG_UCODE_MODULE_DIR was set, but ucode is not installed"
		rc=1
	fi
else
	echo "  skip - router Ucode signer vector needs RIG_UCODE_MODULE_DIR (ucode digest module path)"
fi
python3 test/test-unified-update.py || rc=1
python3 test/test-rpcd-reload.py || rc=1
sh test/test-nodes-reload.sh || rc=1
sh test/test-inuse.sh || rc=1
sh test/test-openconnect.sh || rc=1
sh test/test-native-bootstrap.sh || rc=1
sh test/test-tunnel-endpoints.sh || rc=1
sh test/test-tunnel-connect.sh || rc=1
sh test/test-openvpn-test.sh || rc=1
sh test/test-dnsmasq-install.sh || rc=1
sh test/test-core-check.sh || rc=1
sh test/test-xray-merge-mask.sh || rc=1
python3 test/test-server-wireguard.py || rc=1
python3 test/test-haproxy-console.py || rc=1
sh test/test-finalmask-check.sh || rc=1
sh test/test-ci-control.sh || rc=1
python3 test/test-ci-audit.py || rc=1
sh test/test-release-key-tool.sh || rc=1
sh test/test-patterniha.sh || rc=1
sh test/test-lx-options.sh || rc=1
sh test/test-dns-bootstrap.sh || rc=1
sh test/test-balancing.sh || rc=1
sh test/test-balancing-worker.sh || rc=1
sh test/test-killswitch-iptables.sh || rc=1
# The profile suites run under the release build with a check-count floor, so
# a suite that skipped itself or ran half its checks fails there. They are
# listed here too, otherwise `sh test/run.sh` says "all suites passed" for a
# machine that never ran them: CI was stricter than the command the README
# tells a contributor to run. Those that need a core, dnsmasq or root print
# "skip" here and are counted as passing, which is why the floors exist.
for t in test/test-package.sh test/test-led.sh test/test-package-install.sh test/test-sources.sh test/test-profile-nodes.sh test/test-schedule.sh test/test-backup.sh test/test-connectivity.sh test/test-health.sh test/test-dns.sh test/test-versions.sh test/test-stats.sh test/test-rules.sh test/test-acl.sh test/test-config.sh test/test-encrypted-dns.sh test/test-config-modes.sh test/test-aether.sh test/test-aether-topology.sh test/test-l2tp.sh test/test-ikev2.sh test/test-exit-cache.sh test/test-wan-isp.sh test/test-probe.sh test/test-probe-coreless.sh test/test-profiles.sh test/test-profile-routes.sh test/test-profile-health.sh test/test-profile-ports.sh test/test-profile-monitor.sh test/test-profile-start.sh test/test-profile-settings.sh test/test-profile-dns.sh test/test-profile-dnsgate.sh test/test-profile-weighted.sh test/test-profile-pipes.sh test/test-profile-ipv6.sh test/test-profile-events.sh test/test-profile-admission.sh test/test-profile-json.sh test/test-profile-gate.sh test/test-profile-singleflight.sh test/test-log-redaction.sh test/test-diag-bundle.sh test/test-sbom.sh test/test-block-capability.sh test/test-block-enforcement.sh test/test-profile-stress.sh; do
	echo
	echo "######## $t"
	sh "$t" || rc=1
done

echo
if [ "$rc" = "0" ]; then
	echo "######## no suite returned failure; inspect skip lines for unexecuted checks"
else
	echo "######## something failed"
fi
exit "$rc"
