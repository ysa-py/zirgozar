#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# What the LuCI profile page writes is checked by the backend the same way
# whatever wrote it, and the per-route DNS verification only ever counts an
# answer that arrived through the route's own listener.

. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"
P="$ZGZ_LIB/zgz-profile"
printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"

# Set, check, and put back what was there (the other tests need it).
restore() { sed -i "/^$1=/d" "$RIG/uci.conf"; [ -z "$SAVED" ] || printf '%s=%s\n' "$1" "$SAVED" >> "$RIG/uci.conf"; }
save() { SAVED="$(sed -n "s/^$1=//p" "$RIG/uci.conf" | tail -1)"; }
fails() { # label key value
	save "$2"; rig_set "$2" "$3"
	if "$P" check-settings >"$RIG/cs.out" 2>&1; then bad "$1: '$3' was accepted"; else ok "$1: '$3' is refused ($(head -1 "$RIG/cs.out" | cut -c1-60))"; fi
	restore "$2"
}
passes() {
	save "$2"; rig_set "$2" "$3"
	if "$P" check-settings >"$RIG/cs.out" 2>&1; then ok "$1: '$3' is accepted"; else bad "$1: '$3' was refused: $(cat "$RIG/cs.out")"; fi
	restore "$2"
}

rig_set aether_profile c; rig_set profile_c_mode dual-reverse
check "$("$P" check-settings 2>&1)" ok 'defaults pass'
for m in auto failover active-active weighted least-latency; do passes 'route mode' route_mode "$m"; done
fails 'route mode' route_mode round-robin
fails 'profile C mode' profile_c_mode sideways
fails 'profile' aether_profile 'a d'
fails 'Psiphon mode' profile_psiphon_mode fronted
passes 'Psiphon mode' profile_psiphon_mode cdn
fails 'port min' profile_port_min 80
fails 'port min' profile_port_min abc
fails 'port max' profile_port_max 70000
fails 'worker limit' profile_max_workers 0
fails 'worker limit' profile_max_workers 99
fails 'health interval' route_health_interval 1
fails 'fail threshold' route_fail_threshold 0
fails 'recover threshold' route_recover_threshold 21
fails 'quarantine' route_quarantine_secs 5
fails 'probe timeout' route_probe_timeout 0
fails 'latency limit' route_max_latency_ms -1
fails 'stall' route_stall_secs 1
fails 'restart budget' route_restart_max 51
passes 'latency limit 0 = off' route_max_latency_ms 0
passes 'pin' route_pin C_TOR_REVERSE_OUT
fails 'pin to a route that is not enabled' route_pin PROFILE_A_OUT
fails 'pin with shell metacharacters' route_pin 'C_TOR_REVERSE_OUT;reboot'
fails 'primary' route_primary NO_SUCH_ROUTE
passes 'weight' route_weight_C_TOR_REVERSE_OUT 7
fails 'weight' route_weight_C_TOR_REVERSE_OUT 0
fails 'weight' route_weight_C_TOR_REVERSE_OUT 101

# the range may contain a port the router already uses (the allocator steps
# over it) but must keep enough free ones: 2 workers x 3 listeners
rig_set profile_port_min 10820; rig_set profile_port_max 10825
if "$P" check-settings >/dev/null 2>&1; then ok 'a range with exactly enough free ports passes'; else bad 'a range with 6 free ports was refused'; fi
rig_set profile_port_max 10824
if "$P" check-settings >/dev/null 2>&1; then bad 'a range with too few free ports passed'; else ok 'a range with too few free ports is refused'; fi
rig_set profile_port_min 10850; rig_set profile_port_max 10855
if "$P" check-settings >/dev/null 2>&1; then bad 'a range of 6 that contains the API port passed'; else ok 'reserved ports inside the range are not counted as free'; fi
sed -i '/^profile_port_/d' "$RIG/uci.conf"

# validate refuses bad settings only when a profile is on: nothing changes for
# an installation that does not use profiles.
rig_set route_mode round-robin
if "$P" validate >/dev/null 2>&1; then bad 'validate accepted a bad route mode with a profile on'; else ok 'validate refuses a bad route mode with a profile on'; fi
rig_set aether_profile ''
if "$P" validate >/dev/null 2>&1; then ok 'with no profile, validate leaves a legacy installation alone'; else bad 'validate broke a legacy installation'; fi
rig_set route_mode auto; rig_set aether_profile c

# ------------------------------------------------------------ dns-verify
# A curl that behaves per route listener and records every call. It refuses a
# call that does not go through a SOCKS listener, which is what a direct
# fallback would look like.
cat > "$RIG/bin/curl" <<'CURL'
#!/bin/sh
echo "$*" >> "$RIG/curl.log"
port=""; prev=""
for a in "$@"; do [ "$prev" = --socks5-hostname ] && port="${a##*:}"; prev="$a"; done
if [ -z "$port" ]; then echo "$*" >> "$RIG/direct.log"; exit 7; fi
mode="$(cat "$RIG/dns.$port" 2>/dev/null)"; [ -n "$mode" ] || mode=ok
case "$*" in *type=AAAA*) t=AAAA ;; *) t=A ;; esac
case "$mode:$t" in
	down:*) exit 7 ;;
	badstatus:*) printf '{"Status":2}\n200 0.050\n' ;;
	http:*) printf '{"Status":0}\n503 0.050\n' ;;
	ok:AAAA) printf '{"Status":0,"Answer":[{"name":"example.com","type":28,"data":"2606::1"}]}\n200 0.080\n' ;;
	v4only:AAAA) printf '{"Status":0}\n200 0.080\n' ;;
	v6down:AAAA) exit 7 ;;
	v6servfail:AAAA) printf '{"Status":2}\n200 0.080\n' ;;
	*:A) printf '{"Status":0,"Answer":[{"name":"example.com","type":1,"data":"93.184.216.34"}]}\n200 0.040\n' ;;
esac
CURL
chmod +x "$RIG/bin/curl"
export RIG
rig_set profile_c_mode dual-reverse
tp="$("$P" routes | awk -F'\t' '$1=="C_TOR_REVERSE_OUT"{print $3}')"
pp="$("$P" routes | awk -F'\t' '$1=="C_PSIPHON_REVERSE_OUT"{print $3}')"
: > "$RIG/curl.log"; rm -f "$RIG/direct.log"
out="$("$P" dns-verify 2>&1)"
check "$(printf '%s' "$out" | grep -o '"protected":true' | wc -l | tr -d ' ')" 2 'both routes verify DNS independently when both answer'
check "$(grep -c -- "--socks5-hostname 127.0.0.1:$tp" "$RIG/curl.log")" 2 'C-TOR is queried (A and AAAA) through its own listener'
check "$(grep -c -- "--socks5-hostname 127.0.0.1:$pp" "$RIG/curl.log")" 2 'C-PSIPHON is queried (A and AAAA) through its own listener'
[ ! -e "$RIG/direct.log" ] && ok 'no lookup was ever made outside a route listener' || bad 'a lookup bypassed the route listeners'

echo down > "$RIG/dns.$tp"
out="$("$P" dns-verify 2>&1)"
check "$(printf '%s' "$out" | grep -o '"route":"C_TOR_REVERSE_OUT"[^}]*' | grep -c '"protected":false')" 1 'a dead C-TOR is not protected'
check "$(printf '%s' "$out" | grep -o '"route":"C_PSIPHON_REVERSE_OUT"[^}]*' | grep -c '"protected":true')" 1 'C-PSIPHON stays verified while C-TOR is down (failure isolation)'
[ ! -e "$RIG/direct.log" ] && ok 'a dead listener is not retried by another way out' || bad 'a failed lookup was retried directly'
echo badstatus > "$RIG/dns.$tp"
check "$("$P" dns-verify 2>&1 | grep -o '"route":"C_TOR_REVERSE_OUT"[^}]*' | grep -c '"protected":false')" 1 'a SERVFAIL/NXDOMAIN-style status is not a success'
echo http > "$RIG/dns.$tp"
check "$("$P" dns-verify 2>&1 | grep -o '"route":"C_TOR_REVERSE_OUT"[^}]*' | grep -c '"protected":false')" 1 'an HTTP error from the resolver is not a success'
echo v4only > "$RIG/dns.$tp"
r="$("$P" dns-verify 2>&1 | grep -o '"route":"C_TOR_REVERSE_OUT"[^}]*')"
check "$(printf '%s' "$r" | grep -c '"protected":true')" 1 'IPv4 verified through the route is protected'
check "$(printf '%s' "$r" | grep -c '"aaaa":"empty"')" 1 'an empty AAAA answer is reported as empty, not as an IPv6 success'
rm -f "$RIG/dns.$tp"
"$P" dns-verify >/dev/null 2>&1
check "$("$P" dns-status | grep -c '"routes"')" 1 'the last result is kept for the page'
check "$("$P" events | grep -c 'dns-verify')" 12 'every verification is in the event log'

# --- the two address families are reported separately; one never masks the other
rig_set profile_c_mode dual-reverse
fam() { "$P" dns-verify 2>&1 | grep -o "\"route\":\"$1\"[^}]*"; }
rm -f "$RIG/dns.$tp"
r="$(fam C_TOR_REVERSE_OUT)"
check "$(printf '%s' "$r" | grep -c '"ipv4":"protected","ipv6":"protected","ipv6_protected":true,"overall":"dual-stack-protected"')" 1 'a real A and a real AAAA through the route: dual-stack protected'
echo v4only > "$RIG/dns.$tp"; r="$(fam C_TOR_REVERSE_OUT)"
check "$(printf '%s' "$r" | grep -c '"ipv4":"protected","ipv6":"empty","ipv6_protected":false,"overall":"ipv4-protected-ipv6-unverified"')" 1 'an empty AAAA is "unverified", never IPv6 protection'
echo v6down > "$RIG/dns.$tp"; r="$(fam C_TOR_REVERSE_OUT)"
check "$(printf '%s' "$r" | grep -c '"protected":true,"protected_scope":"ipv4","ipv4":"protected","ipv6":"failed","ipv6_protected":false,"overall":"ipv4-protected-ipv6-failed"')" 1 'a working A cannot mask an IPv6 transport failure'
echo v6servfail > "$RIG/dns.$tp"; r="$(fam C_TOR_REVERSE_OUT)"
check "$(printf '%s' "$r" | grep -c '"ipv6":"failed","ipv6_protected":false')" 1 'an IPv6 SERVFAIL is a failure, not an empty answer'
echo down > "$RIG/dns.$tp"; r="$(fam C_TOR_REVERSE_OUT)"
check "$(printf '%s' "$r" | grep -c '"ipv4":"failed","ipv6":"failed","ipv6_protected":false,"overall":"failed"')" 1 'a dead route fails both families'
check "$(fam C_PSIPHON_REVERSE_OUT | grep -c '"overall":"dual-stack-protected"')" 1 'the sibling route keeps its own result (route-specific failure)'
check "$("$P" events | grep -c 'overall=ipv4-protected-ipv6-failed')" 2 'the event log carries the per-family result (v6 transport failure and v6 SERVFAIL)'
rm -f "$RIG/dns.$tp"
[ ! -e "$RIG/direct.log" ] && ok 'no family was ever looked up outside a route listener (no direct IPv6 fallback)' || bad 'a lookup bypassed the route listeners'
rig_set aether_profile ''
if "$P" dns-verify >/dev/null 2>&1; then bad 'dns-verify ran with no profile'; else ok 'dns-verify refuses to run with no profile enabled'; fi
rig_report
