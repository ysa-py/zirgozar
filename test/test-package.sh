#!/bin/sh
#
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# The checks that catch a thing being written down in two places and only
# changed in one.
#
#   sh test/test-package.sh
#
# None of this needs a router, a core or a network. All of it has bitten this
# project before: a helper added to one packaging path and not the other, a
# menu entry naming a view that was never shipped, an rpcd method the web
# interface is not allowed to call.

. "$(dirname "$0")/rig.sh"

ROOT="$RIG_SRC"
. "$ROOT/build/packages.inc.sh"

echo "== every shell script parses"
for f in "$ROOT"/package/zirgozar/files/zgz-* "$ROOT"/package/zirgozar/files/zirgozar.init "$ROOT"/package/zirgozar/files/zirgozar-deps.init "$ROOT"/package/zirgozar/files/zirgozar-led.init "$ROOT"/package/zirgozar/files/zirgozar-dns.init "$ROOT"/package/zirgozar/files/zirgozar-server.init \
         "$ROOT"/package/zirgozar/files/zirgozar-killswitch.init "$ROOT"/package/zirgozar/files/zirgozar-killswitch.hotplug \
         "$ROOT"/package/zirgozar/files/luci.zirgozar "$ROOT"/package/zirgozar/files/luci.zirgozar_clients "$ROOT"/package/zirgozar/files/zirgozar-clients.init "$ROOT"/build/*.sh "$ROOT"/test/*.sh; do
	case "$f" in *zgz-parse|*zgz-sbconfig|*zgz-sbstats|*zgz-l2tpconfig|*zgz-ikev2config|*zgz-delta-plan|*zgz-aether-scan-result|*zgz-xray-profile|*zgz-gt-auth) continue ;; esac
	if sh -n "$f" 2>/dev/null; then
		ok "$(basename "$f")"
	else
		bad "$(basename "$f") does not parse"
	fi
done

echo "== a fresh LuCI install brings its own resolver, web server and ubus bridge"
_ZGZ_DEPS=" $ZGZ_DEPS "
_MAKE_DEPS="$(sed -n 's/^[[:space:]]*DEPENDS:=//p' "$ROOT/package/zirgozar/Makefile")"
_DEP_MISSING=0
for _dep in dnsmasq uhttpd uhttpd-mod-ubus; do
	case "$_ZGZ_DEPS" in
		*" $_dep "*) : ;;
		*) bad "standalone package is missing $_dep dependency"; _DEP_MISSING=1 ;;
	esac
	case " $_MAKE_DEPS " in
		*" +$_dep "*) : ;;
		*) bad "OpenWrt Makefile package is missing +$_dep dependency"; _DEP_MISSING=1 ;;
	esac
done
[ "$_DEP_MISSING" -ne 0 ] || ok "both package definitions declare the virtual dnsmasq provider plus uhttpd and uhttpd-mod-ubus"

echo "== dnsmasq-full is installed transactionally by the automatic dependency service"
if grep -Fq 'echo "dnsmasq-full curl ca-bundle ip-full flock"' "$ROOT/package/zirgozar/files/zgz-deps" &&
   grep -Fq 'install_dnsmasq_full "$_m"' "$ROOT/package/zirgozar/files/zgz-deps" &&
   grep -Fq 'postinst_step 15 /etc/init.d/zirgozar-deps enable' "$ROOT/build/packages.inc.sh"; then
	ok "the runtime bootstrap replaces stock dnsmasq with dnsmasq-full after package installation"
else
	bad "dnsmasq-full must be installed by the S94 dependency bootstrap, not as a conflicting package-manager prerequisite"
fi

echo "== the awk parser compiles"
if echo '' | awk -f "$ROOT/package/zirgozar/files/zgz-parse" >/dev/null 2>&1; then
	ok "zgz-parse"
else
	bad "zgz-parse does not compile"
fi

echo "== upgrading preserves saved DNS, server and client settings"
(
	upgrade="$(mktemp -d)" || exit 1
	trap 'rm -rf "$upgrade"' EXIT
	for format in standalone sdk; do
		root="$upgrade/$format"
		mkdir -p "$root/etc/config" || exit 1
		case "$format" in
			standalone) source="$ROOT/build/packages.inc.sh"; unescape='s/\\\$/\$/g' ;;
			sdk) source="$ROOT/package/zirgozar/Makefile"; unescape='s/\$\$/\$/g' ;;
		esac
		sed -n '/^# Preserve saved settings/,/^# Preserve cores/{ /^# Preserve cores/d; p; }' "$source" |
			sed -e "$unescape" -e "s|/etc/|$root/etc/|g" > "$root/save.sh"
		sed -n '/^upgrade_configs=/,/^fi$/p' "$source" |
			sed -e "$unescape" -e "s|/etc/|$root/etc/|g" > "$root/restore.sh"
		grep -q 'tar -cf' "$root/save.sh" && grep -q 'tar -xf' "$root/restore.sh" || exit 1
		for config in zirgozar zirgozar_server zirgozar_clients; do
			printf 'saved %s\n' "$config" > "$root/etc/config/$config"
			cp "$root/etc/config/$config" "$root/$config.expected"
		done
		chmod 0644 "$root/etc/config/zirgozar_server"
		sh "$root/save.sh" || exit 1
		for config in zirgozar zirgozar_server zirgozar_clients; do
			printf 'package default\n' > "$root/etc/config/$config"
		done
		sh "$root/restore.sh" || exit 1
		for config in zirgozar zirgozar_server zirgozar_clients; do
			cmp "$root/$config.expected" "$root/etc/config/$config" || exit 1
		done
		[ "$(stat -c %a "$root/etc/config/zirgozar_server")" = 600 ] || exit 1
		[ ! -e "$root/etc/zirgozar/.config-before-upgrade.tar" ] || exit 1
	done
) && ok "both package hooks preserve installed configuration files" ||
	bad "a package hook overwrites installed configuration files"

echo "== the two packaging paths ship the same helpers"
MK=$(sed -n 's/^ZGZ_SCRIPTS:=//p' "$ROOT/package/zirgozar/Makefile" | tr ' ' '\n' | grep . | sort)
INC=$(sed -n 's/^ZGZ_SCRIPTS="//p' "$ROOT/build/packages.inc.sh" | tr -d '"' | tr ' ' '\n' | grep . | sort)
if [ "$MK" = "$INC" ]; then
	ok "package/zirgozar/Makefile and build/packages.inc.sh agree"
else
	bad "package/zirgozar/Makefile and build/packages.inc.sh disagree"
	printf '%s\n' "$MK" > "$RIG/mk.list"
	printf '%s\n' "$INC" > "$RIG/inc.list"
	diff "$RIG/mk.list" "$RIG/inc.list" || true
fi

echo "== dnsmasq provider migration is automatic and shared by both package builders"
if grep -Fq 'DEPENDS:=+dnsmasq +jshn' "$ROOT/package/zirgozar/Makefile" &&
   ! grep -Fq 'DEPENDS:=+dnsmasq-full' "$ROOT/package/zirgozar/Makefile" &&
   grep -Fq 'ZGZ_DEPS="dnsmasq jshn' "$ROOT/build/packages.inc.sh" &&
   ! grep -Fq 'ZGZ_DEPS="dnsmasq-full ' "$ROOT/build/packages.inc.sh" &&
   grep -Fq '$(INSTALL_BIN) ./files/zirgozar-deps.init $(1)/etc/init.d/zirgozar-deps' "$ROOT/package/zirgozar/Makefile" &&
   grep -Fq 'install -m 0755 "$f/zirgozar-deps.init" "$i/etc/init.d/zirgozar-deps"' "$ROOT/build/packages.inc.sh" &&
   grep -Fq 'postinst_step 15 /etc/init.d/zirgozar-deps enable' "$ROOT/build/packages.inc.sh" &&
   grep -Fq '/etc/init.d/zirgozar-deps enable' "$ROOT/package/zirgozar/Makefile" &&
   grep -Fq 'export START=94' "$ROOT/package/zirgozar/files/zirgozar-deps.init" &&
   grep -Fq 'export STOP=11' "$ROOT/package/zirgozar/files/zirgozar-deps.init" &&
   grep -Fq 'START=95' "$ROOT/package/zirgozar/files/zirgozar.init" &&
   grep -Fq 'dnsmasq_full_installed()' "$ROOT/package/zirgozar/files/zgz-common.sh" &&
   grep -Fq 'zgz-deps" install' "$ROOT/package/zirgozar/files/zirgozar-deps.init" &&
   grep -Fq 'dnsmasq_full_installed' "$ROOT/package/zirgozar/files/zirgozar.init"; then
	ok "IPK/APK builders defer the dnsmasq-full replacement to the enabled S94 bootstrap before S95"
else
	bad "dnsmasq-full provider migration is not staged consistently or is not ordered before the tunnel"
fi

echo "== optional Rust package is separate from the shell fallback"
_stage_brain="$RIG/brain-stage"
mkdir -p "$RIG/brain-fixture"
printf 'fixture\n' > "$RIG/brain-fixture/zgz-brain"
if stage_brain "$_stage_brain/missing" "$ROOT" "$RIG/brain-fixture/missing" 2>/dev/null; then
	bad "missing optional binary was accepted"
else
	ok "missing optional binary is not required by the main package"
fi
stage_brain "$_stage_brain" "$ROOT" "$RIG/brain-fixture/zgz-brain" || exit 1
check "$(stat -c %a "$_stage_brain/zgz-brain/usr/libexec/zirgozar/zgz-brain")" 755 "optional Rust helper is executable"
cmp -s "$ROOT/LICENSE" "$_stage_brain/zgz-brain/usr/share/doc/zgz-brain/LICENSE" && ok "optional package includes its license" || bad "optional package license missing"

# Both package formats must build the optional package from the same stage.
# Structural, because building a real .apk needs an OpenWrt SDK: the release
# workflow verifies dist/zgz-brain-*.apk and dist/zgz-brain_*.ipk and fails
# if a builder drops the package.
for _b in build-apk.sh build-ipk.sh; do
	if grep -q 'stage_brain "$WORK" "$ROOT" "$ROOT/prebuilt/$ARCH/zgz-brain"' "$ROOT/build/$_b" \
		&& grep -q 'finalize zgz-brain "$ARCH"' "$ROOT/build/$_b"; then
		ok "$_b builds zgz-brain when its binary exists"
	else
		bad "$_b does not build the optional zgz-brain package"
	fi
done

echo "== GitHub rotation UCI commits stay private after every LuCI write"
if sh "$ROOT/test/test-gt-uci-permissions.sh"; then
	ok "LuCI UCI commit wrapper restores 0600 and fails closed on symlinks/errors"
else
	bad "LuCI UCI commit wrapper does not preserve private permissions"
fi

echo "== release builder and OpenWrt Makefile stage the same GitHub provisioner assets"
if grep -Fq 'install -m 0755 "$rot/zirgozar-gt-provision.init" "$i/etc/init.d/zirgozar-gt-provision"' "$ROOT/build/packages.inc.sh" \
	&& grep -Fq 'install -m 0755 "$gt_crypto" "$i/usr/libexec/zirgozar/zgz-gt-provision"' "$ROOT/build/packages.inc.sh" \
	&& grep -Fq 'install -m 0644 "$root/.github/workflows/gt-rotate-dispatch.yml" "$i/usr/share/zirgozar/github-tunnel/gt-rotate-dispatch.yml"' "$ROOT/build/packages.inc.sh" \
	&& grep -Fq 'install -m 0644 "$rot/gh-account-rotator.mjs" "$i/usr/share/zirgozar/github-tunnel/gh-account-rotator.mjs"' "$ROOT/build/packages.inc.sh" \
	&& grep -Fq '$(INSTALL_BIN) ./files/../../../contrib/github-tunnel-proxy/rotate/zirgozar-gt-provision.init $(1)/etc/init.d/zirgozar-gt-provision' "$ROOT/package/zirgozar/Makefile" \
	&& grep -Fq '$(INSTALL_BIN) ./files/../../../prebuilt/$(ARCH_PACKAGES)/zgz-gt-crypto $(1)/usr/libexec/zirgozar/zgz-gt-provision' "$ROOT/package/zirgozar/Makefile" \
	&& grep -Fq '$(INSTALL_DATA) ./files/../../../.github/workflows/gt-rotate-dispatch.yml $(1)/usr/share/zirgozar/github-tunnel/gt-rotate-dispatch.yml' "$ROOT/package/zirgozar/Makefile" \
	&& grep -Fq '$(INSTALL_DATA) ./files/../../../contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs $(1)/usr/share/zirgozar/github-tunnel/gh-account-rotator.mjs' "$ROOT/package/zirgozar/Makefile" \
	&& grep -Fq 'postinst_step 15 /etc/init.d/zirgozar-gt-provision enable' "$ROOT/build/packages.inc.sh" \
	&& grep -Fq 'postinst_step 15 /etc/init.d/zirgozar-gt-provision start' "$ROOT/build/packages.inc.sh" \
	&& grep -Fq '/etc/init.d/zirgozar-gt-provision enable || true' "$ROOT/package/zirgozar/Makefile" \
	&& grep -Fq '/etc/init.d/zirgozar-gt-provision start || true' "$ROOT/package/zirgozar/Makefile" \
	&& grep -Fq 'golang-x-crypto.LICENSE' "$ROOT/build/packages.inc.sh" \
	&& grep -Fq 'golang-x-sys.LICENSE' "$ROOT/build/packages.inc.sh" \
	&& grep -Fq 'chmod 0600 /etc/config/zirgozar_gt_rotate' "$ROOT/build/packages.inc.sh" \
	&& grep -Fq 'chmod 0600 /etc/config/zirgozar_gt_rotate' "$ROOT/package/zirgozar/Makefile" \
	&& grep -Fq 'install -m 0600 "$rot/zirgozar_gt_rotate.config" "$i/etc/config/zirgozar_gt_rotate"' "$ROOT/build/packages.inc.sh" \
	&& grep -Fq '$(INSTALL_CONF) ./files/../../../contrib/github-tunnel-proxy/rotate/zirgozar_gt_rotate.config $(1)/etc/config/zirgozar_gt_rotate' "$ROOT/package/zirgozar/Makefile"; then
	ok "builder and OpenWrt Makefile install identical GitHub provisioning assets"
else
	bad "builder and OpenWrt Makefile have different GitHub provisioning assets"
fi

echo "== both archive builders preserve the private server UCI mode after normalization"
for _builder in build/build-ipk.sh build/build-apk.sh; do
	_normalize_line="$(grep -nF 'find "$idir" -type f -exec chmod 0644 {} +' "$ROOT/$_builder" | cut -d: -f1)"
	_private_line="$(grep -nF 'chmod 0600 "$idir/etc/config/zirgozar_server"' "$ROOT/$_builder" | cut -d: -f1)"
	if [ -n "$_normalize_line" ] && [ -n "$_private_line" ] && [ "$_private_line" -gt "$_normalize_line" ]; then
		ok "$_builder restores mode 0600 after generic file normalization"
	else
		bad "$_builder can publish the server UCI file with an unsafe mode"
	fi
done

echo "== the release builder stages all GitHub provisioner assets and bundled licenses"
(
	_stage_root="$RIG/zirgozar-main-stage"
	_fixture_bin="$RIG/zirgozar-bin-fixture"
	mkdir -p "$_fixture_bin"
	printf '#!/bin/sh\nexit 0\n' > "$_fixture_bin/zgz-amnezia"
	printf '#!/bin/sh\nexit 0\n' > "$_fixture_bin/zgz-gt-crypto"
	chmod 0755 "$_fixture_bin/zgz-amnezia" "$_fixture_bin/zgz-gt-crypto"
	stage_zgz "$_stage_root" "$ROOT" "$_fixture_bin/zgz-amnezia" "$_fixture_bin/zgz-gt-crypto" || exit 1
	for _file in \
		etc/init.d/zirgozar-deps \
		etc/init.d/zirgozar-gt-provision \
		etc/init.d/zirgozar-gt-rotate \
		usr/libexec/zirgozar/zgz-gt-provision \
		usr/share/zirgozar/github-tunnel/gt-rotate-dispatch.yml \
		usr/share/zirgozar/github-tunnel/gh-account-rotator.mjs \
		usr/share/doc/zirgozar/golang-x-crypto.LICENSE \
		usr/share/doc/zirgozar/golang-x-sys.LICENSE; do
		test -s "$_stage_root/zirgozar/$_file" || { echo "missing staged file: $_file"; exit 1; }
	done
	cmp "$ROOT/tools/gtcrypto/vendor/golang.org/x/crypto/LICENSE" "$_stage_root/zirgozar/usr/share/doc/zirgozar/golang-x-crypto.LICENSE"
	cmp "$ROOT/tools/gtcrypto/vendor/golang.org/x/sys/LICENSE" "$_stage_root/zirgozar/usr/share/doc/zirgozar/golang-x-sys.LICENSE"
	[ "$(stat -c %a "$_stage_root/zirgozar/etc/config/zirgozar_gt_rotate")" = 600 ]
	grep -Fq '/etc/init.d/zirgozar-gt-provision enable' "$_stage_root/zirgozar.postinst"
	grep -Fq '/etc/init.d/zirgozar-gt-provision start' "$_stage_root/zirgozar.postinst"
	grep -Fq '/etc/init.d/zirgozar-deps enable' "$_stage_root/zirgozar.postinst"
	grep -Fq '$(INSTALL_DATA) ./files/../../../tools/gtcrypto/vendor/golang.org/x/crypto/LICENSE' "$ROOT/package/zirgozar/Makefile"
	grep -Fq '$(INSTALL_DATA) ./files/../../../tools/gtcrypto/vendor/golang.org/x/sys/LICENSE' "$ROOT/package/zirgozar/Makefile"
) && ok "release stage contains provisioner, alias, workflow, JS helper, Go licenses and starts the queue" || bad "release staging is missing a required GitHub provisioner file, license or startup command"

echo "== the x86_64 package build includes a real OpenWrt System-QEMU install gate"
if grep -Fq "Boot OpenWrt 25.12.6 in System QEMU and install the x86_64 APK" "$ROOT/.github/workflows/release.yml" \
	&& grep -Fq "Boot OpenWrt 24.10.8 in System QEMU and install the x86_64 IPK" "$ROOT/.github/workflows/release.yml" \
	&& grep -Fq "OPENWRT_VERSION: '24.10.8'" "$ROOT/.github/workflows/release.yml" \
	&& grep -Fq "PACKAGE_FORMAT: ipk" "$ROOT/.github/workflows/release.yml" \
	&& grep -Fq "APK_SIGNED_INSTALL: '1'" "$ROOT/.github/workflows/release.yml" \
	&& grep -Fq "APK_SIGNING_PUBLIC_KEY: dist/zirgozar-build.pem" "$ROOT/.github/workflows/release.yml" \
	&& grep -Fq "name: openwrt-test-25.12.6" "$ROOT/.github/workflows/release.yml" \
	&& grep -Fq "name: openwrt-test-24.10.8" "$ROOT/.github/workflows/release.yml" \
	&& grep -Fq 'SUMMARY="$OUTPUT_DIR/summary.txt"' "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "RESULT: PASS" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "RESULT: FAIL" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "23872c64fdb66d0765e0d17f71453a66e7a91e9ecb10606d5f738e6d166e14ae" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "if: matrix.openwrt_arch == 'x86_64'" "$ROOT/.github/workflows/release.yml" \
	&& grep -Fq "openwrt-25.12.6-x86-64-generic-ext4-combined.img.gz" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "f8538784d0288b4133a99ac2a68443e4922ffde6343e80df56a5882364b9d499" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq 'PACKAGE_NAME="zirgozar.$PACKAGE_FORMAT"' "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq 'uclient-fetch -q -O "/tmp/$PACKAGE_NAME" "http://10.0.2.2:$HTTP_PORT/$PACKAGE_NAME"' "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq 'apk add --allow-untrusted --no-interactive --force-non-repository "/tmp/$PACKAGE_NAME"' "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq 'opkg install "/tmp/$PACKAGE_NAME"' "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "ip addr replace 10.0.2.15/24" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "ip route replace default via 10.0.2.2" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq -- '-re {root@.*#} {}' "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq 'while [ "$attempt" -lt 60 ]' "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "neither br-lan nor eth0 appeared" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq 'UCI_MODE=' "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq '[ "$UCI_MODE" = "-rw-------" ]' "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "unexpected GitHub rotation UCI mode:" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "QEMU_CLOCK_READY" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "QEMU_NETWORK_READY" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "QEMU_SMOKE_DONE" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "/usr/libexec/zgz-rpc ensure" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "test -x /usr/libexec/zgz-rpc" "$ROOT/test/openwrt-system-qemu.sh" \
	&& ! grep -Fq "/etc/init.d/rpcd reload" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "supported zgz-rpc recovery helper" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq "v.ok==true && v.version==ARGV[1]" "$ROOT/test/openwrt-system-qemu.sh" \
	&& grep -Fq 'chmod 0600 /etc/config/zirgozar_gt_rotate' "$ROOT/build/packages.inc.sh" \
	&& grep -Fq 'chmod 0600 /etc/config/zirgozar_gt_rotate' "$ROOT/package/zirgozar/Makefile"; then
	ok "the x86_64 build boots the checksum-pinned OpenWrt image, installs the APK and checks secure UCI permissions"
else
	bad "the System-QEMU boot/install/permission gate is incomplete"
fi

echo "== every helper named actually exists"
for s in $MK; do
	if [ -f "$ROOT/package/zirgozar/files/$s" ]; then
		ok "$s"
	else
		bad "$s is named by the packaging but is not in the tree"
	fi
done

echo "== every helper in the tree is packaged"
MK_LINE=" $(printf '%s ' $MK)"
for f in "$ROOT"/package/zirgozar/files/zgz-*; do
	b=$(basename "$f")
	case "$b" in zgz-common.sh) continue ;; esac
	case "$MK_LINE" in
		*" $b "*) ok "$b is packaged" ;;
		*) bad "$b is in the tree but no packaging installs it" ;;
	esac
done

echo "== the web interface can call what the backend implements"
ACL=$(tr -d ' \t\n' < "$ROOT/package/luci-app-zirgozar/root/usr/share/rpcd/acl.d/luci-app-zirgozar.json" |
	sed 's/"luci\.zirgozar":\[/\n/g' | sed -n '2,$p' | sed 's/\].*//' |
	grep -o '"[a-z_]*"' | tr -d '"' | sort -u | tr '\n' ' ')
IMPL=$(sed -n '/^	call)/,/esac/p' "$ROOT/package/zirgozar/files/luci.zirgozar" |
	sed -n 's/^\t\t\t\([a-z_]*\)).*/\1/p' | sort -u | tr '\n' ' ')
if [ "$ACL" = "$IMPL" ]; then
	ok "the ACL lists exactly the methods rpcd implements ($IMPL)"
else
	bad "ACL [$ACL] does not match implemented [$IMPL]"
fi

echo "== every method the views call is in the ACL"
for m in $(grep -ho "method: *'[a-z_]*'" "$ROOT"/package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar/*.js |
           sed "s/.*'\\([a-z_]*\\)'.*/\\1/" | sort -u); do
	case " $ACL " in
		*" $m "*) ok "$m" ;;
		*) bad "the web interface calls $m, which the ACL does not allow" ;;
	esac
done

echo "== the menu names views that are shipped"
MENU="$ROOT/package/luci-app-zirgozar/root/usr/share/luci/menu.d/luci-app-zirgozar.json"
for v in $(grep -o '"path": *"[^"]*"' "$MENU" | cut -d'"' -f4); do
	# An alias - the old address of a page that has moved - names a menu
	# entry, not a view.
	case "$v" in
		admin/*)
			if grep -q "\"$v\": *{" "$MENU"; then ok "alias to $v"; else bad "the menu aliases $v, which is not in it"; fi
			continue
			;;
	esac
	if [ -s "$ROOT/package/luci-app-zirgozar/root/www/luci-static/resources/view/$v.js" ]; then
		ok "$v.js"
	else
		bad "the menu points at $v.js, which is not in the tree"
	fi
done

echo "== every view file is reachable from the menu"
for f in "$ROOT"/package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar/*.js; do
	b="zirgozar/$(basename "$f" .js)"
	if grep -q "\"$b\"" "$MENU"; then
		ok "$b"
	else
		bad "$b is shipped but nothing in the menu leads to it"
	fi
done

echo "== the versions agree"
V_INC=$(sed -n 's/^VERSION=//p' "$ROOT/build/packages.inc.sh")
R_INC=$(sed -n 's/^RELEASE=//p' "$ROOT/build/packages.inc.sh")
for mk in package/zirgozar/Makefile package/luci-app-zirgozar/Makefile package/zgz-brain/Makefile; do
	V=$(sed -n 's/^PKG_VERSION:=//p' "$ROOT/$mk")
	R=$(sed -n 's/^PKG_RELEASE:=//p' "$ROOT/$mk")
	if [ "$V" = "$V_INC" ] && [ "$R" = "$R_INC" ]; then
		ok "$mk is $V-r$R"
	else
		bad "$mk is $V-r$R but packages.inc.sh says $V_INC-r$R_INC"
	fi
done

echo "== settings the scripts read all have a default in the shipped config"
CONF="$ROOT/package/zirgozar/files/zirgozar.config"
# Capitals too: some options are named that way - fragment_maxSplit -
# and a name cut short at its first capital is a name that is never found.
scan_err="$(mktemp)" || exit 1
settings_read="$(find "$ROOT/package/zirgozar/files" -maxdepth 1 -type f \
    -exec grep -ho 'cfg\(_bool\)\? [a-zA-Z_0-9]*' {} + 2> "$scan_err" |
    awk '{print $2}' | sort -u)"
if [ -s "$scan_err" ]; then
	bad "settings scan emitted a diagnostic: $(cat "$scan_err")"
else
	ok 'settings scan visits files only, without directory-read warnings'
fi
rm -f "$scan_err"
for k in $settings_read; do
	case "$k" in enabled) continue ;; esac
	# a commented default counts: it documents the setting and its value
	if grep -Eq "(option|list) $k " "$CONF"; then
		:
	else
		bad "the scripts read '$k' but /etc/config/zirgozar ships no default for it"
	fi
done
ok "checked every setting the scripts read"

echo "== no function ends in a bare && test"
# Such a function returns non-zero and, called unguarded from a script under
# set -e, takes the whole script down. It is the single most common way this
# codebase has broken.
# One file at a time, regular files only: mawk stops reading altogether at a
# directory argument ("read error (Is a directory)") and gawk carries on, so the
# same glob found nothing on one machine and the real function on another.
FOUND=""
for _f in "$ROOT"/package/zirgozar/files/*; do
	[ -f "$_f" ] || continue
	FOUND="$FOUND$(awk '
	/^[a-z_0-9]+\(\) \{/ { fn = $1; last = "" }
	/^\}/ { if (fn != "" && last ~ /^\[.*\][ \t]*&&/) print FILENAME ": " fn; fn = "" }
	{ if ($0 !~ /^[[:space:]]*(#|$)/) { last = $0; sub(/^[[:space:]]+/, "", last) } }
' "$_f" 2>/dev/null)"
done
if [ -z "$FOUND" ]; then
	ok "none"
else
	bad "these would kill a caller running under set -e: $FOUND"
fi

# The web interface has two packaging paths too, and only one of them was
# being checked. The OpenWrt Makefile installed overview.js and neither of the
# other two views: a package built that way was one page and two blank ones,
# and nothing said so, because the shell builders - which the releases use -
# ship all three.
echo "== every file the web interface needs is in both packaging paths"
LUCI_FILES="www/luci-static/resources/view/zirgozar/subscribe.js
www/luci-static/resources/view/zirgozar/geoview.js
www/luci-static/resources/view/zirgozar/nodes.js
www/luci-static/resources/view/zirgozar/traffic.js
www/luci-static/resources/view/zirgozar/acl.js
www/luci-static/resources/view/zirgozar/settings.js
www/luci-static/resources/view/zirgozar/log.js
www/luci-static/resources/view/zirgozar/server.js
www/luci-static/resources/zirgozar/i18n.js
www/luci-static/resources/zirgozar/logfa.js
www/luci-static/resources/zirgozar/status.js
www/luci-static/resources/zirgozar/qr.js
www/luci-static/resources/zirgozar/nodelink.js
www/luci-static/resources/zirgozar/toml.js
usr/share/luci/menu.d/luci-app-zirgozar.json
usr/share/rpcd/acl.d/luci-app-zirgozar.json"
# And every page the menu opens: a view added to the menu and to the tree but
# not to a packaging path is a page that answers "not found" on the router.
for v in $(grep -o '"path": *"[^"]*"' "$ROOT/package/luci-app-zirgozar/root/usr/share/luci/menu.d/luci-app-zirgozar.json" |
           cut -d'"' -f4 | grep -v '^admin/'); do
	LUCI_FILES="$LUCI_FILES
www/luci-static/resources/view/$v.js"
done
for f in "$ROOT"/package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/*.js; do
	LUCI_FILES="$LUCI_FILES
www/luci-static/resources/zirgozar/$(basename "$f")"
done
MISSING=""
for f in $LUCI_FILES; do
	[ -f "$ROOT/package/luci-app-zirgozar/root/$f" ] || MISSING="$MISSING $f(not in the tree)"
	case "$f" in
		www/luci-static/resources/view/zirgozar/users/*.js)
			grep -Fq "${f%/*}/*.js" "$ROOT/package/zirgozar/Makefile" || MISSING="$MISSING $f(Makefile)"
			grep -Fq "${f%/*}/\"*.js" "$ROOT/build/packages.inc.sh" || MISSING="$MISSING $f(packages.inc.sh)"
			continue
			;;
	esac
	grep -qw "$(basename "$f")" "$ROOT/package/zirgozar/Makefile" || MISSING="$MISSING $f(Makefile)"
	# Without the extension: the shell builder installs the three views from a
	# loop over their names, so the file name never appears in it whole.
	grep -qw "$(basename "$f" .js)" "$ROOT/build/packages.inc.sh" || MISSING="$MISSING $f(packages.inc.sh)"
done
if [ -z "$MISSING" ]; then
	ok "all of them, in both"
else
	bad "missing:$MISSING"
fi

echo "== the staged web package contains every application module"
(
	_stage="$(mktemp -d)"
	trap 'rm -rf "$_stage"' EXIT
	. "$ROOT/build/packages.inc.sh"
	printf 'exit 0\n' > "$_stage/zirgozar.postinst"
	stage_luci_assets "$_stage" "$ROOT"
	stage_luci "$_stage" "$ROOT"
	[ ! -e "$_stage/luci-app-zirgozar/www" ] || exit 1
	cmp -s "$ROOT/LICENSE" "$_stage/luci-app-zirgozar/usr/share/doc/luci-app-zirgozar/LICENSE" || exit 1
	for _file in $LUCI_FILES; do
		cmp -s "$ROOT/package/luci-app-zirgozar/root/$_file" "$_stage/zirgozar/$_file" || exit 1
	done
) && ok 'all application modules reach the staged package unchanged' || bad 'an application module is missing or changed in the staged package'

echo "== every bundled font and its license reaches the package"
(
	set -e
	_font_stage="$(mktemp -d)"
	trap 'rm -rf "$_font_stage"' EXIT
	. "$ROOT/build/packages.inc.sh"
	printf 'exit 0\n' > "$_font_stage/zirgozar.postinst"
	stage_luci_assets "$_font_stage" "$ROOT"
	for _font in "$ROOT"/package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/fonts/*; do
		_font_name="$(basename "$_font")"
		grep -Fq "fonts/$_font_name" "$ROOT/package/zirgozar/Makefile"
		cmp "$_font" "$_font_stage/zirgozar/www/luci-static/resources/zirgozar/fonts/$_font_name"
	done
) && ok 'font bytes and licenses are included in both packaging paths' || bad 'a font or its license is missing from the package'

# A shared helper must not take a variable name away from whoever called it.
#
# There is no `local` in this shell, so every name a function assigns is
# global. download_checked kept its partial file in _tmp; an installer
# kept the file it wanted in _tmp; and after the download the caller's path
# pointed at the temporary name that had just been moved away. The core
# downloaded perfectly and the program then reported that it "will not run on
# this router - probably built for a different processor", about a build that
# was correct. Driven for real here, because the collision only shows when the
# helper actually runs.
echo "== a helper does not overwrite its caller's variables"
mkdir -p "$RIG/work"
PAYLOAD="$RIG/work/payload.bin"
dd if=/dev/urandom of="$PAYLOAD" bs=1024 count=8 2>/dev/null

write_caller() {
	# The helper out of the tree, not out of the rig: this suite is the one
	# that needs nothing, and it never calls rig_setup - so $RIG/lib exists
	# only on a machine where some other suite has already run. That is why
	# this passed on a development router and failed on a clean runner.
	cat > "$RIG/work/caller.sh" <<CALLER
. "$ROOT/package/zirgozar/files/zgz-common.sh"
_tmp="$RIG/work/dest.bin"
_url="$1"
download_checked "\$_url" "\$_tmp" 8192 >/dev/null 2>&1
printf '%s|%s\n' "\$_tmp" "\$_url"
CALLER
}

run_caller() {
	ZGZ_RUN="$RIG/run" ZGZ_ETC="$RIG/etc" \
		sh "$RIG/work/caller.sh" 2>"$RIG/work/caller.err"
	echo "$?" > "$RIG/work/caller.rc"
}

# When this goes wrong it goes wrong silently - the caller dies and hands back
# nothing, and "expected X, got []" says which of a dozen things happened only
# if you already know. So say what the shell said.
caller_why() {
	printf '     exit %s' "$(cat "$RIG/work/caller.rc" 2>/dev/null)"
	if [ -s "$RIG/work/caller.err" ]; then
		printf ', stderr: %s' "$(head -3 "$RIG/work/caller.err" | tr '\n' ' ')"
	fi
	printf '\n'
	printf '     sh is %s\n' "$(readlink -f /bin/sh 2>/dev/null || echo /bin/sh)"
}

# The collision happens where the helper assigns, which is before it transfers
# anything - so the transfer is not allowed to decide whether this check means
# something. A download that cannot possibly work exercises it just as well,
# and does it on every machine: whether curl here will fetch a file:// URL at
# all is not this project's business, and a check that depends on it fails
# somewhere eventually for a reason that has nothing to do with what it checks.
NOWHERE="file://$RIG/work/there-is-no-such-file"
write_caller "$NOWHERE"
GOT="$(run_caller)"
if [ "$GOT" = "$RIG/work/dest.bin|$NOWHERE" ]; then
	ok "a download that fails leaves the caller's _tmp and _url alone"
else
	bad "a download that fails leaves the caller's _tmp and _url alone (got [$GOT])"
	caller_why
fi

# And where curl will fetch one, that the file lands where it was asked to.
if command -v curl >/dev/null 2>&1 && curl -fsS "file://$PAYLOAD" -o /dev/null 2>/dev/null; then
	rm -f "$RIG/work/dest.bin"
	write_caller "file://$PAYLOAD"
	check "$(run_caller)" "$RIG/work/dest.bin|file://$PAYLOAD" \
		"a download that works leaves them alone too"
	if [ -s "$RIG/work/dest.bin" ]; then
		ok "and the file is where it was asked to put it"
	else
		bad "and the file is where it was asked to put it"
	fi
else
	echo "  skip - curl here will not fetch a file:// URL"
fi

# Every string the web interface shows has a Persian translation.
#
# The dictionary is keyed on the English source string, so a string added to a
# view and not to the dictionary is not an error at runtime - it simply comes
# back in English, on a page the reader has set to Persian, next to Persian.
# Which is the same thing as an untranslated interface and nothing says so.
echo "== every string in the views is in the Persian dictionary"
I18N="$ROOT/package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/i18n.js"
sed -n "s/^	'\(.*\)':.*/\1/p" "$I18N" | sort -u > "$RIG/keys.txt"
grep -ho "_('[^']*')" "$ROOT"/package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar/*.js |
	sed "s/^_('//; s/')$//" | sort -u > "$RIG/used.txt"
UNTRANSLATED="$(comm -23 "$RIG/used.txt" "$RIG/keys.txt")"
if [ -z "$UNTRANSLATED" ]; then
	ok "all $(wc -l < "$RIG/used.txt" | tr -d ' ') of them"
else
	bad "not translated:"
	printf '%s\n' "$UNTRANSLATED" | sed 's/^/       /'
fi

# A translation that loses a %d or a %s does not read oddly - .format() puts
# the number nowhere and the sentence is missing the only part of it that was
# not already known.
echo "== the translations keep their placeholders"
BADFMT=""
while IFS= read -r k; do
	[ -n "$k" ] || continue
	v="$(sed -n "s/^	'$(printf '%s' "$k" | sed 's/[]\/$*.^[]/\\&/g')': *'\(.*\)',*$/\1/p" "$I18N" | head -1)"
	[ -n "$v" ] || continue
	kn="$(printf '%s' "$k" | grep -o '%[ds]' | sort | tr -d '\n')"
	vn="$(printf '%s' "$v" | grep -o '%[ds]' | sort | tr -d '\n')"
	[ "$kn" = "$vn" ] || BADFMT="$BADFMT $k"
done < "$RIG/used.txt"
if [ -z "$BADFMT" ]; then
	ok "none lost or invented"
else
	bad "placeholders differ in:$BADFMT"
fi

# The one file in this package that is not code, and the one that arrived at
# two megabytes. A router's flash is the scarce thing here and the page draws
# this 46 pixels tall, so a picture bigger than the whole web interface is a
# mistake worth catching before it is released rather than after.
echo "== the artwork is a size a router can afford"
LOGO="$ROOT/package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/logo.png"
if [ -f "$LOGO" ]; then
	BYTES=$(wc -c < "$LOGO" | tr -d ' ')
	if [ "$BYTES" -le 65536 ]; then
		ok "logo.png is $BYTES bytes"
	else
		bad "logo.png is $BYTES bytes - it goes into the flash of every router this is installed on"
	fi
	MISS=""
	grep -q 'logo.png' "$ROOT/package/zirgozar/Makefile" || MISS="$MISS Makefile"
	grep -q 'logo.png' "$ROOT/build/packages.inc.sh" || MISS="$MISS packages.inc.sh"
	if [ -z "$MISS" ]; then
		ok "and both packaging paths install it"
	else
		bad "logo.png is in the tree but not installed by:$MISS"
	fi
else
	echo "  skip - no logo.png in the tree"
fi

# The question nothing used to ask.
#
# "The core is running and the rules are in place" was taken for a working
# tunnel, and a node that completes a TCP handshake and then carries nothing
# satisfies both of those for ever - so the network stayed pointed into a dead
# tunnel, the whole house lost the internet, and the page said everything was
# fine. The healer asks zgz-test whether a request actually gets through
# now, and the first thing that has to be true of that question is that it
# answers safely when there is nothing chosen at all.
echo "== asking whether the tunnel carries traffic is safe with nothing chosen"
mkdir -p "$RIG/hc/etc" "$RIG/hc/run"
OUT="$(ZGZ_ETC="$RIG/hc/etc" ZGZ_RUN="$RIG/hc/run" \
       ZGZ_LIB="$ROOT/package/zirgozar/files" \
       sh "$ROOT/package/zirgozar/files/zgz-test" current 2>/dev/null)"
RC=$?
if [ "$RC" != "0" ]; then
	ok "it fails rather than claiming a tunnel that does not exist works"
else
	bad "it reported success with no node chosen"
fi
check "$OUT" "0" "and says nothing got through"

# The script that runs after the package is unpacked, which nothing ever
# checked. It is written into the package as text by a builder, so a syntax
# error in it would not show up until an install on somebody's router - and an
# install whose postinst dies half way leaves rpcd never told about the web
# interface, which is a page where every button does nothing and nothing says
# why. That happened.
echo "== the postinst the builder writes is valid shell"
sed -n '/zirgozar.postinst" <<EOF/,/^EOF$/p' "$ROOT/build/packages.inc.sh" |
	sed '1d;$d' > "$RIG/postinst.sh"
if [ -s "$RIG/postinst.sh" ] && sh -n "$RIG/postinst.sh" 2>/dev/null; then
	ok "it parses"
else
	bad "the generated postinst does not parse"
fi
if grep -q 'zgz-rpc ensure' "$RIG/postinst.sh" && ! grep -q '/etc/init.d/rpcd reload' "$RIG/postinst.sh"; then
	ok "and it verifies RPC execution without leaking reloads"
else
	bad "the postinst does not verify RPC execution safely"
fi

# Nothing may call `timeout` directly.
#
# It is not on every router. A stock OpenWrt 25.12 image has no timeout at all
# - not even as a busybox applet - and there `timeout 15 cmd || true` exits 127
# and runs nothing, silently, because the `|| true` swallows it. Every such
# call in this program was one that mattered: rpcd never learned the web
# interface existed, the crontab was never reloaded, Connect ran a restart that
# never happened, dnsmasq was never told to send lookups down the tunnel, and
# installing the missing dependencies installed nothing. A whole program that
# did nothing on a freshly flashed router, and said nothing about it.
#
# `bounded` in the helper does the same job with a watchdog when timeout is
# missing. The packaging scripts, which cannot source the helper, carry their
# own two-line version.
echo "== nothing calls timeout, which a stock OpenWrt does not have"
BARE=$(grep -rnE '(^|[[:space:]])timeout[[:space:]]+[0-9]' \
	"$ROOT/package" "$ROOT/build" 2>/dev/null |
	grep -v -e 'command -v timeout' -e 'timeout 5 true' || true)
if [ -z "$BARE" ]; then
	ok "none"
else
	bad "these do nothing at all on a router without timeout:"
	printf '%s\n' "$BARE" | sed 's/^/       /'
fi

# And the fallback has to actually bound something, or it is a worse lie than
# the one it replaces.
echo "== bounded returns what the command returned, and cuts a hang short"
cat > "$RIG/bt.sh" <<BT
ZGZ_RUN="$RIG/bt/run"; ZGZ_ETC="$RIG/bt/etc"
. "$ROOT/package/zirgozar/files/zgz-common.sh"
ZGZ_HAVE_TIMEOUT=0
bounded 5 true; echo "true=\$?"
bounded 5 sh -c 'exit 7'; echo "seven=\$?"
_t0=\$(date +%s)
bounded 2 sleep 20 >/dev/null 2>&1; echo "hang=\$?"
echo "took=\$(( \$(date +%s) - _t0 ))"
BT
mkdir -p "$RIG/bt/run" "$RIG/bt/etc"
BT_OUT="$(sh "$RIG/bt.sh" 2>/dev/null)"
check "$(printf '%s\n' "$BT_OUT" | sed -n 's/^true=//p')" "0" "a command that works reports success"
check "$(printf '%s\n' "$BT_OUT" | sed -n 's/^seven=//p')" "7" "and one that fails reports its own status"
BT_TOOK="$(printf '%s\n' "$BT_OUT" | sed -n 's/^took=//p')"
if [ -n "$BT_TOOK" ] && [ "$BT_TOOK" -le 6 ]; then
	ok "a twenty-second hang is cut short after two ($BT_TOOK s)"
else
	bad "the watchdog did not cut the hang short (took ${BT_TOOK:-?} s)"
fi

# A timeout that is there and does not work: /usr/bin/timeout linked to a
# busybox built without the applet, which answers everything with 127. It
# was found on a freshly flashed 25.12 router, where every bounded call -
# starting the tunnel among them - failed at once.
echo "== a timeout that exists but does not run is not used"
mkdir -p "$RIG/bt/bin"
cat > "$RIG/bt/bin/timeout" <<'FAKE'
#!/bin/sh
echo "timeout: applet not found" >&2
exit 127
FAKE
chmod 755 "$RIG/bt/bin/timeout"
cat > "$RIG/bt2.sh" <<BT
PATH="$RIG/bt/bin:\$PATH"
ZGZ_RUN="$RIG/bt/run"; ZGZ_ETC="$RIG/bt/etc"
. "$ROOT/package/zirgozar/files/zgz-common.sh"
bounded 5 true; echo "true=\$?"
bounded 5 sh -c 'exit 7'; echo "seven=\$?"
echo "have=\$ZGZ_HAVE_TIMEOUT"
BT
BT2_OUT="$(sh "$RIG/bt2.sh" 2>/dev/null)"
check "$(printf '%s\n' "$BT2_OUT" | sed -n 's/^true=//p')" "0" "the command still runs, through the watchdog"
check "$(printf '%s\n' "$BT2_OUT" | sed -n 's/^seven=//p')" "7" "and its own status still comes back"
check "$(printf '%s\n' "$BT2_OUT" | sed -n 's/^have=//p')" "0" "the broken timeout was recognised as not working"

# A page asks for the node list and the subscriptions before either exists -
# nothing read yet, or only nodes added by hand. The answer has to be JSON
# all the same: it was the start of one with the empty answer glued on.
echo "== the web interface's lists, before there is anything in them"
# Out of the tree and into a folder of its own: this suite never calls
# rig_setup, so $RIG/lib is there only where another suite ran first.
ZGZ_RUN="$RIG/ul/run"; ZGZ_ETC="$RIG/ul/etc"
export ZGZ_RUN ZGZ_ETC
rm -rf "$RIG/ul"; mkdir -p "$ZGZ_RUN" "$ZGZ_ETC"
: > "$RIG/ul/jshn.sh"
sed -e "s|^ZGZ_LIB=/usr/libexec|ZGZ_LIB=$ROOT/package/zirgozar/files|" -e "s|/usr/share/libubox/jshn.sh|$RIG/ul/jshn.sh|" \
	"$ROOT/package/zirgozar/files/luci.zirgozar" > "$RIG/ul/luci.zirgozar"
for m in nodes subs; do
	check "$(sh "$RIG/ul/luci.zirgozar" call $m 2>/dev/null)" "{\"$m\":[],\"count\":0}" "$m with nothing read yet is an empty list"
done
printf 'n0\tOne\tvless\ta.example.com\t443\t{}\n' > "$ZGZ_RUN/candidates.tsv"
case "$(sh "$RIG/ul/luci.zirgozar" call nodes 2>/dev/null)" in
	'{"nodes":[{"tag":"n0","label":"One",'*'],"count":1,"groups":[]}') ok "and nodes with a list is that list" ;;
	*) bad "and nodes with a list is that list" ;;
esac

echo "== every script of the web interface parses"
# One stray quote in one file and a whole page stops loading - the Runtime
# Logs page did, over logfa.js. LuCI's files end in a top-level return, so
# each is read as the body of a function, the way LuCI itself runs it.
if command -v node >/dev/null 2>&1; then
	for _js in "$RIG_SRC"/package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/*.js \
	           "$RIG_SRC"/package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar/*.js; do
		if node -e 'new Function(require("fs").readFileSync(process.argv[1], "utf8"))' "$_js" 2>"$RIG/js.err"; then
			ok "parses: ${_js##*/resources/}"
		else
			bad "parses: ${_js##*/resources/}: $(grep -m1 -i 'error' "$RIG/js.err")"
		fi
	done
else
	echo "  skip - no node on this machine"
fi

echo "== one version everywhere"
_pv="$(sed -n 's/^VERSION=//p' "$ROOT/build/packages.inc.sh")-r$(sed -n 's/^RELEASE=//p' "$ROOT/build/packages.inc.sh")"
for mk in "$ROOT/package/zirgozar/Makefile" "$ROOT/package/luci-app-zirgozar/Makefile"; do
	check "$(sed -n 's/^PKG_VERSION:=//p' "$mk")-r$(sed -n 's/^PKG_RELEASE:=//p' "$mk")" "$_pv" "$(basename "$(dirname "$mk")") Makefile is $_pv"
done
# The web pages compare this with the installed version; left behind, every
# visit reloads them once more.
check "$(sed -n "s/^var BUILD = '\(.*\)';$/\1/p" "$ROOT/package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/ui.js")" "$_pv" "ui.js BUILD is $_pv"

rig_report
