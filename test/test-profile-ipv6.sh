#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# IPv6 must not walk around the profile routes.
#
# A working A record says nothing about the AAAA path, and `ipv6 off` ("leave
# IPv6 alone") sends forwarded IPv6 straight out of the WAN. While a profile
# runs, ipv6_effective() turns `off` into `block` (profile_ipv6_direct=1 opts
# out). Part 1 checks the decision and the ruleset that is generated from it.
# Part 2 (needs root, nft and network namespaces; otherwise it prints "skip")
# loads that ruleset into a router namespace and sends real IPv6 TCP and UDP
# through it from a client namespace to a server namespace, counting what the
# server actually received - the route used is measured, not inferred.

. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"
P="$ZGZ_LIB/zgz-profile"
printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
rig_set lan_zone lan0

reset() { for k in ipv6 aether_profile profile_ipv6_direct; do sed -i "/^$k=/d" "$RIG/uci.conf"; done; }
eff() { ( . "$ZGZ_LIB/zgz-common.sh"; ipv6_effective ); }
dump() { sh "$ZGZ_LIB/zgz-rules" dump 2>/dev/null; }
rejects() { dump | grep -c 'meta nfproto ipv6 counter reject'; }

echo "== the decision"
reset;                                                   check "$(eff)" off   'no profile, ipv6 off: left alone (upstream behaviour kept)'
rig_set aether_profile c;                                check "$(eff)" block 'profile on, ipv6 off: enforced as block'
rig_set profile_ipv6_direct 1;                           check "$(eff)" off   'profile on, profile_ipv6_direct=1: left alone, by choice'
reset; rig_set ipv6 proxy; rig_set aether_profile c;     check "$(eff)" proxy 'profile on, ipv6 proxy: honoured'
reset; rig_set ipv6 block;                               check "$(eff)" block 'ipv6 block: honoured'
reset; rig_set aether_profile c; rig_set profile_ipv6_direct on; check "$(eff)" off 'profile_ipv6_direct accepts "on"'
reset; rig_set aether_profile c
printf '%s\n' '{"type":"warp","id":"w"}' > "$ZGZ_ETC/bridge.json"
check "$(eff)" off 'a profile is only "on" with an Aether node: other nodes are untouched'
printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"

echo "== the generated ruleset"
reset;                                          check "$(rejects)" 0 'no profile, ipv6 off: no IPv6 reject rule'
rig_set aether_profile c;                       check "$(rejects)" 1 'profile on, ipv6 off: IPv6 is refused'
rig_set profile_ipv6_direct 1;                  check "$(rejects)" 0 'profile_ipv6_direct=1: no IPv6 reject rule'
reset; rig_set aether_profile c; rig_set profile_ipv6_direct maybe
if "$P" check-settings >"$RIG/cs.out" 2>&1; then bad "profile_ipv6_direct=maybe was accepted"; else ok "profile_ipv6_direct=maybe is refused ($(head -1 "$RIG/cs.out"))"; fi
rig_set profile_ipv6_direct 1
if "$P" check-settings >"$RIG/cs.out" 2>&1; then ok "profile_ipv6_direct=1 is accepted"; else bad "profile_ipv6_direct=1 was refused: $(cat "$RIG/cs.out")"; fi
check "$(grep -c 'option profile_ipv6_direct' "$ZGZ_LIB/../../../package/zirgozar/files/zirgozar.config" 2>/dev/null || grep -c 'option profile_ipv6_direct' "$(dirname "$0")/../package/zirgozar/files/zirgozar.config")" 1 'a default is shipped in the UCI config'

echo "== real IPv6 through a router namespace"
SUDO=""
[ "$(id -u)" = 0 ] || { command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null && SUDO="sudo -n"; }
if { [ "$(id -u)" = 0 ] || [ -n "$SUDO" ]; } && command -v ip >/dev/null 2>&1 && command -v nft >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 &&
   $SUDO ip netns add zgz6probe 2>/dev/null; then
	$SUDO ip netns del zgz6probe
	N=$$
	ZR=zgz6r$N ZC=zgz6c$N ZS=zgz6s$N
	cleanup() {
		[ -z "$SPID" ] || $SUDO kill $SPID 2>/dev/null
		for n in $ZR $ZC $ZS; do $SUDO ip netns del $n 2>/dev/null; done
	}
	trap cleanup EXIT
	for n in $ZR $ZC $ZS; do $SUDO ip netns add $n; $SUDO ip -n $n link set lo up; done
	$SUDO ip link add lan0 type veth peer name c0
	$SUDO ip link add wan0 type veth peer name s0
	$SUDO ip link set lan0 netns $ZR; $SUDO ip link set c0 netns $ZC
	$SUDO ip link set wan0 netns $ZR; $SUDO ip link set s0 netns $ZS
	$SUDO ip -n $ZR addr add 2001:db8:a::1/64 dev lan0 nodad; $SUDO ip -n $ZR addr add 2001:db8:b::1/64 dev wan0 nodad; $SUDO ip -n $ZR addr add fd00:b::1/64 dev wan0 nodad
	$SUDO ip -n $ZC addr add 2001:db8:a::2/64 dev c0 nodad;    $SUDO ip -n $ZS addr add 2001:db8:b::2/64 dev s0 nodad; $SUDO ip -n $ZS addr add fd00:b::2/64 dev s0 nodad
	for p in "$ZR lan0" "$ZR wan0" "$ZC c0" "$ZS s0"; do set -- $p; $SUDO ip -n $1 link set $2 up; done
	$SUDO ip netns exec $ZR sysctl -qw net.ipv6.conf.all.forwarding=1
	$SUDO ip -n $ZC -6 route add default via 2001:db8:a::1
	$SUDO ip -n $ZS -6 route add 2001:db8:a::/64 via 2001:db8:b::1
	sleep 1

	# The server counts what really reaches it, TCP and UDP.
	cat > "$RIG/srv.py" <<'PY'
import socket, sys, threading
tcp = socket.socket(socket.AF_INET6, socket.SOCK_STREAM); tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
tcp.bind(("::", 8080)); tcp.listen(16)
udp = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM); udp.bind(("::", 8081))
def t():
    while True:
        c, _ = tcp.accept(); open(sys.argv[1], "a").write("t\n"); c.sendall(b"ok"); c.close()
def u():
    while True:
        d, a = udp.recvfrom(64); open(sys.argv[1], "a").write("u\n"); udp.sendto(b"ok", a)
threading.Thread(target=t, daemon=True).start(); u()
PY
	cat > "$RIG/cli.py" <<'PY'
import socket, sys, time
kind = sys.argv[1]; dst = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else "2001:db8:b::2"; t0 = time.time()
try:
    if kind == "tcp":
        s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM); s.settimeout(4); s.connect((dst, 8080)); r = s.recv(8)
    else:
        s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM); s.settimeout(2); s.connect((dst, 8081)); s.send(b"x"); r = s.recv(8)
    print("reached %.2f" % (time.time() - t0))
except ConnectionRefusedError: print("refused %.2f" % (time.time() - t0))
except OSError as e: print("%s %.2f" % ("timeout" if "timed out" in str(e) else "error:" + str(e.errno), time.time() - t0))
PY
	: > "$RIG/srv.log"
	$SUDO ip netns exec $ZS python3 "$RIG/srv.py" "$RIG/srv.log" & SPID=$!
	sleep 1
	via() { $SUDO ip netns exec $ZC python3 "$RIG/cli.py" "$1" "$2"; }
	served() { grep -c "^$1$" "$RIG/srv.log"; }
	load() { # strip only what this kernel may lack (tproxy); everything else must load
		$SUDO ip netns exec $ZR nft delete table inet zirgozar >/dev/null 2>&1
		dump | grep -v 'tproxy' > "$RIG/ruleset.nft"
		$SUDO ip netns exec $ZR nft -f "$RIG/ruleset.nft" 2>"$RIG/nft.err" || bad "ruleset did not load: $(head -2 "$RIG/nft.err" | tr '\n' ' ')"
	}
	first() { echo "$1" | cut -d' ' -f1; }

	r="$(via tcp)"; check "$(first "$r")" reached 'baseline, no ruleset: IPv6 TCP is forwarded (the path is real)'
	r="$(via udp)"; check "$(first "$r")" reached 'baseline, no ruleset: IPv6 UDP is forwarded'

	reset; load
	r="$(via tcp)"; check "$(first "$r")" reached 'no profile, ipv6 off: IPv6 TCP still goes through (unchanged for existing installs)'

	reset; rig_set aether_profile c; load
	s0=$(served t); u0=$(served u)
	r="$(via tcp)"; check "$(first "$r")" refused "profile on, ipv6 off: IPv6 TCP is refused ($r s)"
	[ "$(echo "$r" | cut -d' ' -f2 | cut -d. -f1)" -lt 2 ] && ok 'the refusal is immediate, not a timeout' || bad "the refusal took $r"
	r="$(via udp)"; check "$(first "$r")" refused "profile on, ipv6 off: IPv6 UDP is refused ($r s)"
	check "$(( $(served t) - s0 ))/$(( $(served u) - u0 ))" 0/0 'the server saw no TCP and no UDP: nothing went out directly'
	cnt="$($SUDO ip netns exec $ZR nft list ruleset 2>/dev/null | grep 'meta nfproto ipv6 counter packets' | sed -n 's/.*packets \([0-9]*\).*/\1/p' | head -1)"
	[ "${cnt:-0}" -ge 2 ] && ok "the reject rule's own counter shows the hits ($cnt packets)" || bad "reject counter is '${cnt:-none}'"

	rig_set profile_ipv6_direct 1; load
	r="$(via tcp)"; check "$(first "$r")" reached 'profile_ipv6_direct=1: IPv6 passes again, by explicit choice'

	reset; rig_set aether_profile c; load
	r="$(via tcp fd00:b::2)"; check "$(first "$r")" reached 'a private (ULA) destination is exempt on purpose: LAN-internal traffic is not tunnelled'

	reset; rig_set aether_profile c; rig_set ipv6 block; load
	r="$(via tcp)"; check "$(first "$r")" refused 'ipv6 block with a profile: refused'
else
	echo "  skip - needs root (or sudo -n), nft, ip, python3 and network namespaces"
fi
rig_report
