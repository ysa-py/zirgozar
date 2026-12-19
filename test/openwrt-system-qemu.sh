#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Boot the official OpenWrt x86/64 system image, install the package built by
# this matrix job, and verify real apk post-install + rpcd registration.
set -eu

ROOT="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
if [ "$#" -eq 1 ]; then
	APK_FILE="$1"
else
	set -- "$ROOT"/dist/zirgozar-*.apk
	[ "$#" -eq 1 ] || {
		echo "expected exactly one dist/zirgozar-*.apk, found $#"
		exit 1
	}
	APK_FILE="$1"
fi
[ -s "$APK_FILE" ] || { echo "package is missing or empty: $APK_FILE"; exit 1; }

# This checksum is pinned to the official OpenWrt 25.12.6 x86/64 release index.
OPENWRT_URL="https://downloads.openwrt.org/releases/25.12.6/targets/x86/64/openwrt-25.12.6-x86-64-generic-ext4-combined.img.gz"
OPENWRT_SHA256="f8538784d0288b4133a99ac2a68443e4922ffde6343e80df56a5882364b9d499"

for tool in curl gzip sha256sum python3 qemu-img qemu-system-x86_64 expect; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "required System-QEMU test tool is missing: $tool"
		exit 1
	}
done

WORK_DIR="$(mktemp -d /tmp/zirgozar-system-qemu.XXXXXX)"
HTTP_PID=""
cleanup() {
	if [ -n "$HTTP_PID" ]; then
		kill "$HTTP_PID" 2>/dev/null || true
		wait "$HTTP_PID" 2>/dev/null || true
	fi
	rm -rf "$WORK_DIR"
}
trap cleanup EXIT HUP INT TERM

WEBROOT="$WORK_DIR/http"
mkdir -p "$WEBROOT"
cp "$APK_FILE" "$WEBROOT/zirgozar.apk"

cat > "$WEBROOT/guest-smoke.sh" <<'GUEST'
#!/bin/sh
set -eu

. /etc/openwrt_release
[ "$DISTRIB_RELEASE" = "25.12.6" ]
[ "$(uname -m)" = "x86_64" ]
echo "PASS: booted official OpenWrt 25.12.6 x86_64 system image"

# QEMU user networking uses 10.0.2.2 as the host/gateway and 10.0.2.3
# as its DNS proxy. Wait for the x86 NIC driver and netifd to create br-lan:
# the serial console can become available before those asynchronous services.
NETDEV=''
attempt=0
while [ "$attempt" -lt 60 ]; do
	if ip link show dev br-lan >/dev/null 2>&1; then
		NETDEV=br-lan
		break
	fi
	attempt=$((attempt + 1))
	sleep 1
done
# Some custom x86 images have no bridge; use the raw NIC only as a fallback.
if [ -z "$NETDEV" ] && ip link show dev eth0 >/dev/null 2>&1; then
	NETDEV=eth0
fi
[ -n "$NETDEV" ] || { echo "neither br-lan nor eth0 appeared"; exit 1; }
ip link set dev "$NETDEV" up
ip addr replace 10.0.2.15/24 dev "$NETDEV"
ip route replace default via 10.0.2.2 dev "$NETDEV"
printf 'nameserver 10.0.2.3\n' > /tmp/zirgozar-resolv.conf
ln -sf /tmp/zirgozar-resolv.conf /etc/resolv.conf
ip route get 10.0.2.2 | grep -q 'dev '
echo "PASS: configured deterministic QEMU guest address, route and DNS"

attempt=0
while [ "$attempt" -lt 20 ]; do
	if uclient-fetch -q -O /tmp/zirgozar.apk "http://10.0.2.2:__HTTP_PORT__/zirgozar.apk"; then
		break
	fi
	attempt=$((attempt + 1))
	sleep 2
done
[ -s /tmp/zirgozar.apk ]
echo "PASS: downloaded the x86_64 APK into the running guest"

apk update
echo "PASS: refreshed the official OpenWrt APK indexes"
apk add --allow-untrusted --no-interactive --force-non-repository /tmp/zirgozar.apk
apk info -e zirgozar >/dev/null
echo "PASS: installed the real Zirgozar APK and resolved its OpenWrt dependencies"

test -s /etc/config/zirgozar
test -s /etc/config/zirgozar_gt_rotate
UCI_PERMS="$(ls -ld /etc/config/zirgozar_gt_rotate)"
UCI_MODE="$(printf '%s\n' "$UCI_PERMS" | awk '{print $1}')"
echo "UCI_CONFIG_PERMS=$UCI_PERMS"
[ "$UCI_MODE" = "-rw-------" ] || { echo "unexpected GitHub rotation UCI mode: $UCI_PERMS"; exit 1; }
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
/usr/libexec/zirgozar/zgz-gt-provision version > /tmp/gt-provision-version.txt
test -s /tmp/gt-provision-version.txt
sh -n /usr/libexec/rpcd/luci.zirgozar
[ "$(uci -q get zirgozar.config.enabled)" = "0" ]
/usr/libexec/zirgozar/zgz-gt-crypto github status > /tmp/gt-github-status.json
test -s /tmp/gt-github-status.json
echo "PASS: package files, init scripts, UCI defaults and Go helper execute in OpenWrt"

if ! /usr/libexec/zgz-rpc ensure; then
	echo "ERROR: the supported zgz-rpc recovery helper could not register luci.zirgozar" >&2
	ubus list 2>/dev/null | grep -E '(^|[[:space:]])luci\.zirgozar([[:space:]]|$)' >&2 || true
	logread 2>/dev/null | grep -E 'rpcd|luci\.zirgozar' | tail -n 60 >&2 || true
	exit 1
fi
ubus list 2>/dev/null | grep -Fxq luci.zirgozar || {
	echo "ERROR: zgz-rpc ensure returned success but the ubus object is absent" >&2
	logread 2>/dev/null | grep -E 'rpcd|luci\.zirgozar' | tail -n 60 >&2 || true
	exit 1
}
if ! ubus call luci.zirgozar health '{}' > /tmp/zirgozar-ubus-health.json; then
	echo "ERROR: registered luci.zirgozar health call failed" >&2
	cat /tmp/zirgozar-ubus-health.json 2>/dev/null >&2 || true
	exit 1
fi
cat /tmp/zirgozar-ubus-health.json
HEALTH_JSON="$(cat /tmp/zirgozar-ubus-health.json)"
EXPECTED_VERSION="$(cat /etc/zirgozar/version)"
ucode -e 'let v=json(ARGV[0]); exit(type(v)=="object" && v.ok==true && v.version==ARGV[1] ? 0 : 1);' "$HEALTH_JSON" "$EXPECTED_VERSION"
echo "PASS: zgz-rpc ensure registered luci.zirgozar and returned a live ubus health response"

echo "OPENWRT_SYSTEM_QEMU_ACCEPTANCE=PASS"
GUEST
chmod 0755 "$WEBROOT/guest-smoke.sh"

HTTP_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("0.0.0.0", 0)); print(s.getsockname()[1]); s.close()')"
# Substitute the dynamically selected host port into the guest-side smoke script.
sed -i "s/__HTTP_PORT__/$HTTP_PORT/g" "$WEBROOT/guest-smoke.sh"
if grep -q '__HTTP_PORT__' "$WEBROOT/guest-smoke.sh"; then
	echo "guest smoke script still contains an unresolved HTTP port placeholder" >&2
	exit 1
fi
HTTP_LOG="$WORK_DIR/http.log"
python3 -m http.server "$HTTP_PORT" --bind 0.0.0.0 --directory "$WEBROOT" >"$HTTP_LOG" 2>&1 &
HTTP_PID=$!

attempt=0
while [ "$attempt" -lt 20 ]; do
	if curl -fsS "http://127.0.0.1:$HTTP_PORT/zirgozar.apk" -o /dev/null; then
		break
	fi
	attempt=$((attempt + 1))
	sleep 1
done
[ "$attempt" -lt 20 ] || { echo "host package HTTP server did not start"; cat "$HTTP_LOG"; exit 1; }

IMAGE_GZ="$WORK_DIR/openwrt.img.gz"
DISK="$WORK_DIR/openwrt.img"
QEMU_LOG="$WORK_DIR/qemu-serial.log"
# The guest clock is not guaranteed to match the CI host; set it before HTTPS feeds.
QEMU_NOW="$(date -u '+%Y-%m-%d %H:%M:%S')"
[ -n "$QEMU_NOW" ] || { echo "could not read CI host UTC clock"; exit 1; }
curl -fsSL --http1.1 --connect-timeout 20 --max-time 180 \
	--retry 5 --retry-all-errors --retry-delay 5 \
	-o "$IMAGE_GZ" "$OPENWRT_URL"
printf '%s  %s\n' "$OPENWRT_SHA256" "$IMAGE_GZ" | sha256sum --check
gzip -dc "$IMAGE_GZ" > "$DISK"
qemu-img info "$DISK"

echo "Booting OpenWrt system image under QEMU; package: $(basename "$APK_FILE")"
if ! QEMU_BIN="$(command -v qemu-system-x86_64)" \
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
	-re {Please press Enter to activate this console} {
		send -- "\r"
		exp_continue
	}
	-re {OpenWrt login:} {
		send -- "root\r"
		exp_continue
	}
	-re {login:} {
		send -- "root\r"
		exp_continue
	}
	-re {Password:} {
		send -- "\r"
		exp_continue
	}
	-re {root@.*#} {}
	timeout {
		puts stderr "timed out waiting for the OpenWrt serial login shell"
		exit 1
	}
	eof {
		puts stderr "QEMU exited before the OpenWrt serial login shell was ready"
		exit 1
	}
}

# The guest has no RTC device: set valid UTC before any HTTPS/APK operation.
send -- "date -u -s '$env(QEMU_NOW)' >/dev/null 2>&1; echo QEMU_CLOCK_READY=\$?\r"
expect {
	-re {QEMU_CLOCK_READY=0} {}
	-re {QEMU_CLOCK_READY=[1-9][0-9]*} {
		puts stderr "could not set OpenWrt guest clock before HTTPS package operations"
		exit 1
	}
	timeout {
		puts stderr "timed out setting the OpenWrt guest clock"
		exit 1
	}
}

# Configure networking only after OpenWrt's NIC driver and netifd have
# produced the bridge. The root console becomes available earlier than that.
send -- "NETDEV=''; attempt=0; while ! ip link show dev br-lan >/dev/null 2>&1; do attempt=\$((attempt + 1)); test \$attempt -lt 60 || break; sleep 1; done; if ip link show dev br-lan >/dev/null 2>&1; then NETDEV=br-lan; else NETDEV=eth0; fi; ip link set dev \$NETDEV up && ip addr replace 10.0.2.15/24 dev \$NETDEV && ip route replace default via 10.0.2.2 dev \$NETDEV && printf 'nameserver 10.0.2.3\\n' > /tmp/zirgozar-resolv.conf && ln -sf /tmp/zirgozar-resolv.conf /etc/resolv.conf; echo QEMU_NETWORK_READY=\$?\r"
expect {
	-re {QEMU_NETWORK_READY=0} {}
	-re {QEMU_NETWORK_READY=[1-9][0-9]*} {
		puts stderr "could not configure OpenWrt guest networking before script download"
		exit 1
	}
	timeout {
		puts stderr "timed out configuring OpenWrt guest networking"
		exit 1
	}
}
send -- "uclient-fetch -q -O /tmp/guest-smoke.sh http://10.0.2.2:$env(HTTP_PORT)/guest-smoke.sh && sh /tmp/guest-smoke.sh > /tmp/guest-smoke.log 2>&1; rc=\$?; cat /tmp/guest-smoke.log; echo QEMU_SMOKE_DONE=\$rc\r"
expect {
	-re {QEMU_SMOKE_DONE=0} {}
	-re {QEMU_SMOKE_DONE=[1-9][0-9]*} {
		puts stderr "OpenWrt guest acceptance script reported failure"
		exit 1
	}
	timeout {
		puts stderr "timed out waiting for the OpenWrt guest acceptance script"
		exit 1
	}
	eof {
		puts stderr "QEMU exited while the OpenWrt guest acceptance script was running"
		exit 1
	}
}
send -- "poweroff\r"
expect eof
EXPECT
then
	echo "OpenWrt System-QEMU acceptance failed. Last serial output:"
	tail -n 180 "$QEMU_LOG" 2>/dev/null || true
	echo "Host package server log:"
	cat "$HTTP_LOG" 2>/dev/null || true
	exit 1
fi

echo "PASS: official OpenWrt 25.12.6 x86_64 boot, APK install, init files, Go helper and LuCI ubus RPC"
