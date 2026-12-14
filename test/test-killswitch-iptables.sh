#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Exercise the shipped iptables kill-switch path with failing IPv6 commands.

. "$(dirname "$0")/rig.sh"
rig_setup

rig_set lan_zone br-lan
rig_set firewall_backend iptables
rig_set kill_switch 1
rig_set ipv6 block

IPT_LOG="$RIG/iptables.log"
NFT_LOG="$RIG/nft-delete.log"
NFT_STATUS_FILE="$RIG/nft-status"
export IPT_LOG NFT_LOG NFT_STATUS_FILE
cat > "$RIG/bin/iptables" <<'IPTABLES'
#!/bin/sh
printf '%s\n' "$*" >> "$IPT_LOG"
case " $* " in
	*" -S ZGZ_KS "*)
		[ "${IPT_CHAIN:-0}" = 1 ] || exit 1
		echo '-N ZGZ_KS'
		[ "${IPT_DROP:-0}" = 1 ] && echo '-A ZGZ_KS -j DROP'
		if [ "${IPT_DNS:-0}" = 1 ]; then
			for _p in 53 853 5353; do
				for _proto in tcp udp; do echo "-A ZGZ_KS -p $_proto --dport $_p -j DROP"; done
			done
		fi
		exit 0 ;;
	*" -C "*) [ "${IPT_V4_JUMP:-0}" = 1 ] && exit 0 || exit 1 ;;
esac
exit 0
IPTABLES
cat > "$RIG/bin/ip6tables" <<'IP6TABLES'
#!/bin/sh
case " $* " in
	*" -S ZGZ_KS6 "*)
		[ "${IP6_CHAIN:-0}" = 1 ] || exit 1
		echo '-N ZGZ_KS6'
		[ "${IP6_DROP:-0}" = 1 ] && echo '-A ZGZ_KS6 -j DROP'
		if [ "${IP6_DNS:-0}" = 1 ]; then
			for _p in 53 853 5353; do
				for _proto in tcp udp; do echo "-A ZGZ_KS6 -p $_proto --dport $_p -j DROP"; done
			done
		fi
		exit 0 ;;
	*" -C "*) [ "${IP6_JUMP:-0}" = 1 ] && exit 0 || exit 1 ;;
esac
exit 1
IP6TABLES
cat > "$RIG/bin/nft" <<'NFT'
#!/bin/sh
case " $* " in
	*" list table inet zirgozar_ks "*)
		[ -f "$NFT_STATUS_FILE" ] || exit 1
		echo 'table inet zirgozar_ks {'
		exit 0 ;;
	*" list chain inet zirgozar_ks forward "*)
		[ -f "$NFT_STATUS_FILE" ] || exit 1
		cat "$NFT_STATUS_FILE"
		exit 0 ;;
	*" delete table "*) echo "$*" >> "$NFT_LOG" ;;
esac
exit 1
NFT
chmod +x "$RIG/bin/iptables" "$RIG/bin/ip6tables" "$RIG/bin/nft"

if sh "$RIG/lib/zgz-rules" ks up >/dev/null 2>&1; then
	bad 'refused incomplete IPv6 kill switch instead of reporting success'
else
	ok 'reports failure when a required IPv6 rule cannot be installed'
fi
if [ ! -s "$NFT_LOG" ]; then
	ok 'does not remove a previous firewall backend before replacement succeeds'
else
	bad 'does not remove a previous firewall backend before replacement succeeds'
fi
if grep -q -- '-i br-lan -j ZGZ_KS' "$IPT_LOG"; then
	ok 'retains the IPv4 guard while reporting failed IPv6 setup'
else
	bad 'retains the IPv4 guard while reporting failed IPv6 setup'
fi
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: no$'; then
	ok 'status does not claim protection without the IPv6 chain'
else
	bad 'status does not claim protection without the IPv6 chain'
fi
IPT_V4_JUMP=1 IPT_CHAIN=1 IPT_DROP=0 IP6_CHAIN=1 IP6_JUMP=1 IP6_DROP=1
export IPT_V4_JUMP IPT_CHAIN IPT_DROP IP6_CHAIN IP6_JUMP IP6_DROP
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: no$'; then
	ok 'does not claim IPv4 protection when the chain has no terminal drop'
else
	bad 'does not claim IPv4 protection when the chain has no terminal drop'
fi
IPT_DROP=1 IP6_DROP=0
export IPT_DROP IP6_DROP
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: no$'; then
	ok 'does not claim IPv6 protection when the chain has no terminal drop'
else
	bad 'does not claim IPv6 protection when the chain has no terminal drop'
fi
IP6_DROP=1
export IP6_DROP
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: yes$'; then
	ok 'reports protection when both required family jumps are present'
else
	bad 'reports protection when both required family jumps are present'
fi
rig_set encrypted_dns_policy strict
IPT_DNS=0 IP6_DNS=1
export IPT_DNS IP6_DNS
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: no$'; then
	ok 'strict DNS status rejects missing IPv4 DNS drops'
else
	bad 'strict DNS status rejects missing IPv4 DNS drops'
fi
IPT_DNS=1 IP6_DNS=0
export IPT_DNS IP6_DNS
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: no$'; then
	ok 'strict DNS status rejects missing IPv6 DNS drops'
else
	bad 'strict DNS status rejects missing IPv6 DNS drops'
fi
IP6_DNS=1
export IP6_DNS
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: yes$'; then
	ok 'strict DNS status requires its DNS rules on both families'
else
	bad 'strict DNS status requires its DNS rules on both families'
fi
rig_unset encrypted_dns_policy
IPT_DNS=0 IP6_DNS=0
export IPT_DNS IP6_DNS
IPT_V4_JUMP=0
export IPT_V4_JUMP
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: no$'; then
	ok 'does not claim protection when the IPv4 forwarding jump is missing'
else
	bad 'does not claim protection when the IPv4 forwarding jump is missing'
fi
IPT_V4_JUMP=1 IP6_JUMP=0
export IPT_V4_JUMP IP6_JUMP
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: no$'; then
	ok 'does not claim protection when the required IPv6 forwarding jump is missing'
else
	bad 'does not claim protection when the required IPv6 forwarding jump is missing'
fi

rig_set firewall_backend nft
IPT_V4_JUMP=1 IPT_CHAIN=1 IPT_DROP=1 IP6_CHAIN=1 IP6_JUMP=1 IP6_DROP=1
export IPT_V4_JUMP IPT_CHAIN IPT_DROP IP6_CHAIN IP6_JUMP IP6_DROP
cat > "$NFT_STATUS_FILE" <<'RULES'
chain forward {
	type filter hook forward priority -5; policy accept;
}
RULES
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: yes$'; then
	ok 'falls back to the intact iptables guard when nft replacement is incomplete'
else
	bad 'falls back to the intact iptables guard when nft replacement is incomplete'
fi
IPT_V4_JUMP=0 IPT_CHAIN=0 IP6_CHAIN=0
export IPT_V4_JUMP IPT_CHAIN IP6_CHAIN
cat > "$NFT_STATUS_FILE" <<'RULES'
chain forward {
	type filter hook forward priority -5; policy accept;
	iifname != { "br-lan" } return
	counter packets 0 bytes 0 drop
}
RULES
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: yes$'; then
	ok 'nft status recognizes the LAN guard and terminal drop rule'
else
	bad 'nft status recognizes the LAN guard and terminal drop rule'
fi
cat > "$NFT_STATUS_FILE" <<'RULES'
chain forward {
	type filter hook forward priority -5; policy accept;
}
RULES
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: no$'; then
	ok 'nft status rejects an empty forward hook'
else
	bad 'nft status rejects an empty forward hook'
fi
cat > "$NFT_STATUS_FILE" <<'RULES'
chain forward {
	type filter hook forward priority -5; policy accept;
	iifname != { "br-guest" } return
	counter packets 0 bytes 0 drop
}
RULES
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: no$'; then
	ok 'nft status rejects a guard that omits the LAN device'
else
	bad 'nft status rejects a guard that omits the LAN device'
fi
cat > "$NFT_STATUS_FILE" <<'RULES'
chain forward {
	type filter hook forward priority -5; policy accept;
	iifname != { "br-lan" } return
}
RULES
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: no$'; then
	ok 'nft status rejects a LAN hook without its terminal drop'
else
	bad 'nft status rejects a LAN hook without its terminal drop'
fi
rig_set encrypted_dns_policy strict
cat > "$NFT_STATUS_FILE" <<'RULES'
chain forward {
	type filter hook forward priority -5; policy accept;
	iifname != { "br-lan" } return
	counter packets 0 bytes 0 drop
}
RULES
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: no$'; then
	ok 'nft strict-DNS status rejects missing DNS-port drops'
else
	bad 'nft strict-DNS status rejects missing DNS-port drops'
fi
cat >> "$NFT_STATUS_FILE" <<'RULES'
	meta l4proto { tcp, udp } th dport { 53, 853, 5353 } counter packets 0 bytes 0 drop
RULES
if sh "$RIG/lib/zgz-rules" ks status 2>/dev/null | grep -q '^killswitch: yes$'; then
	ok 'nft strict-DNS status verifies required DNS ports'
else
	bad 'nft strict-DNS status verifies required DNS ports'
fi
rig_unset encrypted_dns_policy
rm -f "$NFT_STATUS_FILE"

: > "$IPT_LOG"
if sh "$RIG/lib/zgz-rules" ks up >/dev/null 2>&1; then
	bad 'reports nftables replacement failure'
else
	ok 'reports nftables replacement failure'
fi
if [ ! -s "$IPT_LOG" ]; then
	ok 'does not tear down iptables before nftables replacement succeeds'
else
	bad 'does not tear down iptables before nftables replacement succeeds'
fi

rig_report
