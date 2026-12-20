#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Boot official OpenWrt x86/64 images. 25.12 covers APK (baseline and signed);
# 24.10 covers a real opkg installation of the IPK built by this commit.
set -eu

ROOT="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
. "$ROOT/test/openwrt-system-qemu-lib.sh"
OPENWRT_VERSION="${OPENWRT_VERSION:-25.12.6}"
PACKAGE_FORMAT="${PACKAGE_FORMAT:-apk}"
APK_SIGNED_INSTALL="${APK_SIGNED_INSTALL:-0}"
case "$OPENWRT_VERSION:$PACKAGE_FORMAT" in
	25.12.6:apk)
		OPENWRT_URL='https://downloads.openwrt.org/releases/25.12.6/targets/x86/64/openwrt-25.12.6-x86-64-generic-ext4-combined.img.gz'
		OPENWRT_SHA256='f8538784d0288b4133a99ac2a68443e4922ffde6343e80df56a5882364b9d499'
		;;
	24.10.8:ipk)
		OPENWRT_URL='https://downloads.openwrt.org/releases/24.10.8/targets/x86/64/openwrt-24.10.8-x86-64-generic-ext4-combined.img.gz'
		OPENWRT_SHA256='23872c64fdb66d0765e0d17f71453a66e7a91e9ecb10606d5f738e6d166e14ae'
		;;
	*)
		echo "unsupported OpenWrt/package combination: $OPENWRT_VERSION:$PACKAGE_FORMAT" >&2
		exit 2
		;;
esac
case "$APK_SIGNED_INSTALL" in 0|1) ;; *) echo "APK_SIGNED_INSTALL must be 0 or 1" >&2; exit 2 ;; esac
[ "$PACKAGE_FORMAT" = apk ] || [ "$APK_SIGNED_INSTALL" = 0 ] || {
	echo "signed APK installation is only valid for the 25.12 APK path" >&2
	exit 2
}

if [ "$#" -gt 1 ]; then
	echo "usage: OPENWRT_VERSION=... PACKAGE_FORMAT=... $0 [package-file]" >&2
	exit 2
elif [ "$#" -eq 1 ]; then
	PACKAGE_FILE="$1"
else
	case "$PACKAGE_FORMAT" in
		apk) set -- "$ROOT"/dist/zirgozar-*.apk ;;
		ipk) set -- "$ROOT"/dist/zirgozar_*_x86_64.ipk ;;
	esac
	[ "$#" -eq 1 ] || {
		echo "expected exactly one main zirgozar $PACKAGE_FORMAT package, found $#" >&2
		exit 1
	}
	PACKAGE_FILE="$1"
fi
[ -s "$PACKAGE_FILE" ] || { echo "package is missing or empty: $PACKAGE_FILE" >&2; exit 1; }

SIGN_PEM=''
if [ "$APK_SIGNED_INSTALL" = 1 ]; then
	SIGN_PEM="${APK_SIGNING_PUBLIC_KEY:-$ROOT/dist/zirgozar-build.pem}"
	[ -s "$SIGN_PEM" ] || {
		echo "the matching APK signing public key is missing: $SIGN_PEM" >&2
		exit 1
	}
fi

OUTPUT_DIR="${QEMU_OUTPUT_DIR:-${RUNNER_TEMP:-$ROOT/.ci-work}/openwrt-test-$OPENWRT_VERSION}"
mkdir -p "$OUTPUT_DIR"
SUMMARY="$OUTPUT_DIR/summary.txt"
: > "$SUMMARY"

die() {
	printf 'FAIL  %s\nRESULT: FAIL\n' "$*" >> "$SUMMARY"
	echo "$*" >&2
	exit 1
}
for tool in curl gzip sha256sum python3 qemu-img qemu-system-x86_64 expect; do
	command -v "$tool" >/dev/null 2>&1 || die "required System-QEMU test tool is missing: $tool"
done

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/zirgozar-system-qemu.XXXXXX")"
WEBROOT="$WORK_DIR/http"
HTTP_PID=''
HTTP_LOG="$WORK_DIR/http.log"
QEMU_LOG="$WORK_DIR/qemu-serial.log"
IMAGE_GZ="$WORK_DIR/openwrt.img.gz"
DISK="$WORK_DIR/openwrt.img"
cleanup() {
	rc=$?
	trap - EXIT HUP INT TERM
	if [ -s "$QEMU_LOG" ]; then
		if ! cp "$QEMU_LOG" "$OUTPUT_DIR/console.log"; then
			printf 'FAIL  could not preserve the QEMU serial log\n' >> "$SUMMARY"
			rc=1
		fi
		sed -n \
			-e 's/.*PASS: /PASS  /p' \
			-e 's/.*WARN: /WARN  /p' \
			-e 's/.*FAIL: /FAIL  /p' "$QEMU_LOG" >> "$SUMMARY"
	fi
	if [ -s "$HTTP_LOG" ]; then
		if ! cp "$HTTP_LOG" "$OUTPUT_DIR/http.log"; then
			printf 'FAIL  could not preserve the package-server log\n' >> "$SUMMARY"
			rc=1
		fi
	fi
	if [ "$rc" -eq 0 ]; then
		printf 'PASS  OpenWrt %s x86_64 System-QEMU package acceptance completed\n' "$OPENWRT_VERSION" >> "$SUMMARY"
		printf 'RESULT: PASS\n' >> "$SUMMARY"
	else
		printf 'FAIL  OpenWrt %s x86_64 System-QEMU exited with status %s\n' "$OPENWRT_VERSION" "$rc" >> "$SUMMARY"
		printf 'RESULT: FAIL\n' >> "$SUMMARY"
	fi
	if [ -n "$HTTP_PID" ] && kill -0 "$HTTP_PID" 2>/dev/null; then
		kill "$HTTP_PID"
		if wait "$HTTP_PID"; then
			:
		else
			wait_rc=$?
			[ "$wait_rc" -eq 143 ] || rc=1
		fi
	fi
	rm -rf "$WORK_DIR"
	exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$WEBROOT"
PACKAGE_NAME="zirgozar.$PACKAGE_FORMAT"
cp "$PACKAGE_FILE" "$WEBROOT/$PACKAGE_NAME"
if [ "$APK_SIGNED_INSTALL" = 1 ]; then
	cp "$SIGN_PEM" "$WEBROOT/zirgozar-build.pem"
fi

cat > "$WEBROOT/guest-smoke.sh" <<'GUEST'
#!/bin/sh
set -eu
OPENWRT_VERSION='__OPENWRT_VERSION__'
PACKAGE_FORMAT='__PACKAGE_FORMAT__'
PACKAGE_NAME='__PACKAGE_NAME__'
SIGNED_APK='__SIGNED_APK__'
HTTP_PORT='__HTTP_PORT__'

pass() { printf 'PASS: %s\n' "$*"; }
ensure_dnsmasq_full() {
	test -x /etc/init.d/zirgozar-deps
	test -L /etc/rc.d/S94zirgozar-deps
	/etc/init.d/zirgozar-deps start
	if [ "$PACKAGE_FORMAT" = apk ]; then
		apk info -e dnsmasq-full >/dev/null 2>&1
	else
		opkg list-installed dnsmasq-full 2>/dev/null | grep -q '^dnsmasq-full - '
		if opkg list-installed dnsmasq 2>/dev/null | grep -q '^dnsmasq - '; then
			echo "stock dnsmasq still owns files after the dependency bootstrap" >&2
			return 1
		fi
	fi
	pass "automatic S94 dependency bootstrap installed dnsmasq-full and removed the conflicting stock provider"
}
guest_finish() {
	rc=$?
	trap - EXIT
	if [ "$rc" -eq 0 ]; then
		pass "all OpenWrt guest assertions completed"
	else
		printf 'FAIL: guest acceptance stopped with exit status %s\n' "$rc" >&2
	fi
	exit "$rc"
}
trap guest_finish EXIT HUP INT TERM

. /etc/openwrt_release
[ "$DISTRIB_RELEASE" = "$OPENWRT_VERSION" ]
[ "$(uname -m)" = x86_64 ]
pass "booted official OpenWrt $OPENWRT_VERSION x86_64 system image"

# QEMU user networking uses 10.0.2.2 as host/gateway and 10.0.2.3 as DNS.
NETDEV=''
attempt=0
while [ "$attempt" -lt 60 ]; do
	if ip link show dev br-lan >/dev/null 2>&1; then NETDEV=br-lan; break; fi
	attempt=$((attempt + 1))
	sleep 1
done
if [ -z "$NETDEV" ] && ip link show dev eth0 >/dev/null 2>&1; then NETDEV=eth0; fi
[ -n "$NETDEV" ] || { echo "neither br-lan nor eth0 appeared" >&2; exit 1; }
ip link set dev "$NETDEV" up
ip addr replace 10.0.2.15/24 dev "$NETDEV"
ip route replace default via 10.0.2.2 dev "$NETDEV"
printf 'nameserver 10.0.2.3\n' > /tmp/zirgozar-resolv.conf
ln -sf /tmp/zirgozar-resolv.conf /etc/resolv.conf
ip route get 10.0.2.2 | grep -q 'dev '
pass "configured deterministic QEMU guest address, route and DNS"

attempt=0
while [ "$attempt" -lt 20 ]; do
	if uclient-fetch -q -O "/tmp/$PACKAGE_NAME" "http://10.0.2.2:$HTTP_PORT/$PACKAGE_NAME"; then break; fi
	attempt=$((attempt + 1))
	sleep 2
done
[ -s "/tmp/$PACKAGE_NAME" ]
pass "downloaded the x86_64 $PACKAGE_FORMAT package into the running guest"

if [ "$PACKAGE_FORMAT" = apk ]; then
	apk update
	pass "refreshed official OpenWrt APK indexes"
	# Keep the existing baseline acceptance path.
	apk add --allow-untrusted --no-interactive --force-non-repository "/tmp/$PACKAGE_NAME"
	apk info -e zirgozar >/dev/null
	pass "installed the real APK through the baseline --allow-untrusted path"
else
	opkg update
	pass "refreshed official OpenWrt opkg indexes"
	opkg install "/tmp/$PACKAGE_NAME"
	opkg list-installed | grep -Eq '^zirgozar - '
	pass "installed the real x86_64 IPK with opkg"
fi

# Simulate the enabled S94 service after the package manager has released its
# install lock. On real routers it runs automatically before the S95 service.
ensure_dnsmasq_full

verify_runtime() {
	test -s /etc/config/zirgozar
	test -s /etc/config/zirgozar_gt_rotate
	UCI_PERMS="$(ls -ld /etc/config/zirgozar_gt_rotate)"
	UCI_MODE="$(printf '%s\n' "$UCI_PERMS" | awk '{print $1}')"
	[ "$UCI_MODE" = "-rw-------" ] || {
		echo "unexpected GitHub rotation UCI mode: $UCI_PERMS (mode $UCI_MODE; expected -rw-------)" >&2
		exit 1
	}
	test -x /etc/init.d/zirgozar
	test -x /etc/init.d/zirgozar-deps
	test -L /etc/rc.d/S94zirgozar-deps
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
	/usr/libexec/zirgozar/zgz-gt-provision version > /tmp/gt-provision-version.txt
	test -s /tmp/gt-provision-version.txt
	sh -n /usr/libexec/rpcd/luci.zirgozar
	[ "$(uci -q get zirgozar.config.enabled)" = 0 ]
	/usr/libexec/zirgozar/zgz-gt-crypto github status > /tmp/gt-github-status.json
	test -s /tmp/gt-github-status.json
	if ! /usr/libexec/zgz-rpc ensure; then
		echo "ERROR: the supported zgz-rpc recovery helper could not register luci.zirgozar" >&2
		ubus list >&2
		logread | grep -E 'rpcd|luci\.zirgozar' | tail -n 60 >&2
		exit 1
	fi
	ubus list | grep -Fxq luci.zirgozar
	ubus call luci.zirgozar health '{}' > /tmp/zirgozar-ubus-health.json
	HEALTH_JSON="$(cat /tmp/zirgozar-ubus-health.json)"
	EXPECTED_VERSION="$(cat /etc/zirgozar/version)"
	ucode -e 'let v=json(ARGV[0]); exit(type(v)=="object" && v.ok==true && v.version==ARGV[1] ? 0 : 1);' "$HEALTH_JSON" "$EXPECTED_VERSION"
}
verify_runtime
pass "package files, init scripts, UCI permissions, Go helper and rpcd health verified"

if [ "$PACKAGE_FORMAT" = apk ] && [ "$SIGNED_APK" = 1 ]; then
	uclient-fetch -q -O /tmp/zirgozar-build.pem "http://10.0.2.2:$HTTP_PORT/zirgozar-build.pem"
	test -s /tmp/zirgozar-build.pem
	mkdir -p /etc/apk/keys
	cp /tmp/zirgozar-build.pem /etc/apk/keys/zirgozar-build.pem
	chmod 0644 /etc/apk/keys/zirgozar-build.pem
	apk del zirgozar
	apk add --no-interactive --force-non-repository "/tmp/$PACKAGE_NAME"
	apk info -e zirgozar >/dev/null
	pass "verified signed APK installation without --allow-untrusted"
	ensure_dnsmasq_full
	verify_runtime
	pass "signed APK reinstall preserved the expected package and rpcd health"
fi

install_and_test_luci() {
	case "$PACKAGE_FORMAT" in
		apk)
			apk add --no-interactive --no-cache luci uhttpd uhttpd-mod-ubus
			apk info -e luci >/dev/null
			apk info -e luci-base >/dev/null
			apk info -e uhttpd >/dev/null
			apk info -e uhttpd-mod-ubus >/dev/null
			;;
		ipk)
			opkg install luci uhttpd uhttpd-mod-ubus
			opkg list-installed | grep -q '^luci - '
			opkg list-installed | grep -q '^luci-base - '
			opkg list-installed | grep -q '^uhttpd - '
			opkg list-installed | grep -q '^uhttpd-mod-ubus - '
			;;
		*)
			echo "unsupported package manager for LuCI acceptance: $PACKAGE_FORMAT" >&2
			return 2
			;;
	esac
	pass "installed the official LuCI meta-package, LuCI core, uhttpd and ubus HTTP module"

	test -x /etc/init.d/rpcd
	test -x /etc/init.d/uhttpd
	uci -q get uhttpd.main >/dev/null
	uci -q delete uhttpd.main.listen_http >/dev/null 2>&1 || true
	uci -q add_list uhttpd.main.listen_http='0.0.0.0:80'
	uci commit uhttpd
	/etc/init.d/rpcd enable
	/etc/init.d/uhttpd enable
	/etc/init.d/rpcd start
	/etc/init.d/uhttpd start
	pass "enabled and started rpcd and uhttpd inside the OpenWrt guest"

	attempt=0
	while [ "$attempt" -lt 30 ]; do
		if uclient-fetch -q -O /tmp/zirgozar-luci-home.html http://127.0.0.1/cgi-bin/luci; then
			break
		fi
		attempt=$((attempt + 1))
		sleep 1
	done
	[ "$attempt" -lt 30 ] && [ -s /tmp/zirgozar-luci-home.html ] || {
		echo "LuCI did not return its local landing/login page" >&2
		logread | tail -n 80 >&2
		return 1
	}
	grep -Eiq 'luci|login' /tmp/zirgozar-luci-home.html
	pass "LuCI CGI endpoint returned a non-empty landing/login document over HTTP"

	# The service-specific route may redirect an unauthenticated session to
	# LuCI's login page; that is acceptable. A missing route or HTTP error is not.
	uclient-fetch -q -O /tmp/zirgozar-luci-service.html \
		'http://127.0.0.1/cgi-bin/luci/admin/services/zirgozar/settings'
	test -s /tmp/zirgozar-luci-service.html
	test -s /usr/share/luci/menu.d/luci-app-zirgozar.json
	test -s /usr/share/rpcd/acl.d/luci-app-zirgozar.json
	grep -q 'admin/services/zirgozar' /usr/share/luci/menu.d/luci-app-zirgozar.json
	grep -q 'luci-app-zirgozar' /usr/share/rpcd/acl.d/luci-app-zirgozar.json
	pass "the installed Zirgozar LuCI route, menu entry and rpcd ACL are present"

	for view in settings profiles nodes github_tunnel; do
		asset="/luci-static/resources/view/zirgozar/$view.js"
		uclient-fetch -q -O "/tmp/zirgozar-luci-$view.js" "http://127.0.0.1$asset"
		test -s "/tmp/zirgozar-luci-$view.js"
	done
	for asset in navigation.js i18n.js status.js; do
		uclient-fetch -q -O "/tmp/zirgozar-$asset" \
			"http://127.0.0.1/luci-static/resources/zirgozar/$asset"
		test -s "/tmp/zirgozar-$asset"
	done
	pass "uhttpd served four real Zirgozar LuCI views and shared frontend modules"

	/usr/libexec/zgz-rpc ensure >/dev/null
	ubus call luci.zirgozar health '{}' > /tmp/zirgozar-luci-health.json
	HEALTH_JSON="$(cat /tmp/zirgozar-luci-health.json)"
	EXPECTED_VERSION="$(cat /etc/zirgozar/version)"
	ucode -e 'let v=json(ARGV[0]); exit(type(v)=="object" && v.ok==true && v.version==ARGV[1] ? 0 : 1);' "$HEALTH_JSON" "$EXPECTED_VERSION"
	pass "LuCI backend RPC returned healthy Zirgozar version after web services started"
}
install_and_test_luci
GUEST
chmod 0755 "$WEBROOT/guest-smoke.sh"
sed -i \
	-e "s/__OPENWRT_VERSION__/$OPENWRT_VERSION/g" \
	-e "s/__PACKAGE_FORMAT__/$PACKAGE_FORMAT/g" \
	-e "s/__PACKAGE_NAME__/$PACKAGE_NAME/g" \
	-e "s/__SIGNED_APK__/$APK_SIGNED_INSTALL/g" \
	"$WEBROOT/guest-smoke.sh"
grep -Eq '__OPENWRT_VERSION__|__PACKAGE_FORMAT__|__PACKAGE_NAME__|__SIGNED_APK__' "$WEBROOT/guest-smoke.sh" && die "guest script contains an unresolved configuration placeholder"

HTTP_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("0.0.0.0", 0)); print(s.getsockname()[1]); s.close()')"
sed -i "s/__HTTP_PORT__/$HTTP_PORT/g" "$WEBROOT/guest-smoke.sh"
grep -q '__HTTP_PORT__' "$WEBROOT/guest-smoke.sh" && die "guest script contains an unresolved HTTP port placeholder"
python3 -m http.server "$HTTP_PORT" --bind 0.0.0.0 --directory "$WEBROOT" > "$HTTP_LOG" 2>&1 &
HTTP_PID=$!

attempt=0
while [ "$attempt" -lt 20 ]; do
	if curl -fsS "http://127.0.0.1:$HTTP_PORT/$PACKAGE_NAME" -o /dev/null 2>/dev/null; then break; fi
	if ! kill -0 "$HTTP_PID" 2>/dev/null; then
		cat "$HTTP_LOG" >&2
		die "host package HTTP server exited before becoming ready"
	fi
	attempt=$((attempt + 1))
	sleep 1
done
[ "$attempt" -lt 20 ] || die "host package HTTP server did not start"

QEMU_NOW="$(date -u '+%Y-%m-%d %H:%M:%S')"
[ -n "$QEMU_NOW" ] || die "could not read CI host UTC clock"
curl -fsSL --http1.1 --connect-timeout 20 --max-time 180 \
	--retry 5 --retry-all-errors --retry-delay 5 \
	-o "$IMAGE_GZ" "$OPENWRT_URL"
printf '%s  %s\n' "$OPENWRT_SHA256" "$IMAGE_GZ" | sha256sum --check
qemu_decompress_verified_image "$IMAGE_GZ" "$DISK" "$(command -v qemu-img)" "$SUMMARY" "$OUTPUT_DIR/image-gzip.log" ||
	die "could not decompress the checksum-verified OpenWrt image"
qemu-img info "$DISK"

echo "Booting official OpenWrt $OPENWRT_VERSION under QEMU; package: $(basename "$PACKAGE_FILE")"
if QEMU_BIN="$(command -v qemu-system-x86_64)" \
	QEMU_DISK="$DISK" QEMU_LOG="$QEMU_LOG" HTTP_PORT="$HTTP_PORT" QEMU_NOW="$QEMU_NOW" \
	expect <<'EXPECT'
set timeout 600
log_file -a $env(QEMU_LOG)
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
set clock_command [format {
if date -u -s '%s' >/dev/null 2>&1; then clock_rc=0; else clock_rc=1; fi
printf 'QEMU_CLOCK_READY=%%s' "$clock_rc"; echo
} $env(QEMU_NOW)]
append clock_command "\r"
send -- $clock_command
expect {
	-re {QEMU_CLOCK_READY=0} {}
	-re {QEMU_CLOCK_READY=[1-9][0-9]*} { puts stderr "could not set OpenWrt guest clock before package operations"; exit 1 }
	timeout { puts stderr "timed out setting the OpenWrt guest clock"; exit 1 }
}
set network_command {
NETDEV=''
attempt=0
while [ "$attempt" -lt 60 ]; do
	if ip link show dev br-lan >/dev/null 2>&1; then NETDEV=br-lan; break; fi
	attempt=$((attempt + 1))
	sleep 1
done
if [ -z "$NETDEV" ] && ip link show dev eth0 >/dev/null 2>&1; then NETDEV=eth0; fi
if [ -n "$NETDEV" ] &&
	ip link set dev "$NETDEV" up &&
	ip addr replace 10.0.2.15/24 dev "$NETDEV" &&
	ip route replace default via 10.0.2.2 dev "$NETDEV" &&
	echo 'nameserver 10.0.2.3' > /etc/resolv.conf &&
	ip route get 10.0.2.2 | grep -q 'dev '
then
	network_rc=0
else
	network_rc=1
fi
printf 'QEMU_NETWORK_READY=%s' "$network_rc"; echo
}
append network_command "\r"
send -- $network_command
expect {
	-re {QEMU_NETWORK_READY=0} {}
	-re {QEMU_NETWORK_READY=[1-9][0-9]*} { puts stderr "could not configure OpenWrt guest networking before script download"; exit 1 }
	timeout { puts stderr "timed out configuring OpenWrt guest networking"; exit 1 }
}
set smoke_command [format {
if uclient-fetch -q -O /tmp/guest-smoke.sh http://10.0.2.2:%s/guest-smoke.sh; then
	if sh /tmp/guest-smoke.sh > /tmp/guest-smoke.log 2>&1; then
		cat /tmp/guest-smoke.log
		rc=0
	else
		rc=$?
		cat /tmp/guest-smoke.log
	fi
else
	rc=$?
	echo "could not download guest acceptance script (uclient-fetch status $rc)" >&2
fi
printf 'QEMU_SMOKE_DONE=%%s' "$rc"; echo
} $env(HTTP_PORT)]
append smoke_command "\r"
send -- $smoke_command
expect {
	-re {QEMU_SMOKE_DONE=0} {}
	-re {QEMU_SMOKE_DONE=[1-9][0-9]*} { puts stderr "OpenWrt guest acceptance script reported failure"; exit 1 }
	timeout { puts stderr "timed out waiting for the OpenWrt guest acceptance script"; exit 1 }
	eof { puts stderr "QEMU exited while the OpenWrt guest acceptance script was running"; exit 1 }
}
send -- "poweroff\r"
expect eof
EXPECT
then
	echo "PASS: official OpenWrt $OPENWRT_VERSION x86_64 boot and package acceptance"
else
	rc=$?
	echo "OpenWrt System-QEMU acceptance failed. Last serial output:" >&2
	tail -n 180 "$QEMU_LOG" >&2
	echo "Host package server log:" >&2
	cat "$HTTP_LOG" >&2
	exit "$rc"
fi
