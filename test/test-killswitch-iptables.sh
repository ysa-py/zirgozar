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
export IPT_LOG NFT_LOG
cat > "$RIG/bin/iptables" <<'IPTABLES'
#!/bin/sh
printf '%s\n' "$*" >> "$IPT_LOG"
case " $* " in *" -C "*) exit 1 ;; esac
exit 0
IPTABLES
cat > "$RIG/bin/ip6tables" <<'IP6TABLES'
#!/bin/sh
exit 1
IP6TABLES
cat > "$RIG/bin/nft" <<'NFT'
#!/bin/sh
case " $* " in *" delete table "*) echo "$*" >> "$NFT_LOG" ;; esac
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

: > "$IPT_LOG"
rig_set firewall_backend nft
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
