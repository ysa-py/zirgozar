#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# The route balancer against a real Xray: generated configurations are
# accepted without deprecation warnings (the one known exception is spelled
# out at accepted() below), and a quarantined route really leaves the
# balancer (and returns) while its sibling keeps running. Needs an Xray
# binary: RIG_XRAY=/path/to/xray. Without one it says so and passes nothing.

. "$(dirname "$0")/rig.sh"
rig_setup
XRAY="${RIG_XRAY:-$(command -v xray 2>/dev/null)}"
if [ -z "$XRAY" ] || [ ! -x "$XRAY" ]; then echo "  skip - no xray binary (set RIG_XRAY)"; exit 0; fi
. "$ZGZ_LIB/zgz-common.sh"

printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
printf '{"protocol":"socks","settings":{"address":"127.0.0.1","port":10808}}\n' > "$ZGZ_ETC/best.json"
printf 'protocol=aether\nhost=auto\nport=443\n' > "$ZGZ_ETC/best.meta"
rig_set enabled 1

gen() { # profile cmode rmode
	rig_set aether_profile "$1"; rig_set profile_c_mode "$2"; rig_set route_mode "$3"; rig_clear_pin
	"$ZGZ_LIB/zgz-mkconfig" nogeo > "$RIG/gen.json" 2> "$RIG/gen.err"
}
rig_clear_pin() { sed -i '/^route_pin=/d' "$RIG/uci.conf"; }
# The generated configuration is the canonical one: flat endpoints, and the
# block outbound a blackhole. Xray 26.12.22+ warns that blackhole is
# deprecated (it is built as freedom+firewall there); on the router
# find_xray rewrites it per core before launch, which is checked separately
# below, so that one known warning is not a rejection here. Every other
# warning still is.
accepted() { "$XRAY" run -test -config "$RIG/gen.json" > "$RIG/test.out" 2>&1 && ! grep 'Warning' "$RIG/test.out" | grep -v 'blackhole" outbound is deprecated' | grep -q .; }

for combo in "c dual-reverse auto" "c dual-reverse active-active" "c dual-reverse weighted" "c dual-reverse failover" "c dual-chain auto" "a dual-chain auto" "b dual-chain auto"; do
	set -- $combo
	if gen "$1" "$2" "$3" && accepted; then ok "Xray accepts profile $1 ($2, $3) without any warning"; else bad "Xray rejected profile $1 ($2, $3): $(tail -2 "$RIG/test.out")"; fi
done
rig_set aether_profile ''
"$ZGZ_LIB/zgz-mkconfig" nogeo > "$RIG/gen.json" 2>/dev/null
if accepted; then ok 'the single-instance configuration raises no deprecation warning (freedom.domainStrategy)'; else bad "single-instance configuration: $(grep Warning "$RIG/test.out" | head -2)"; fi
if grep -q '"settings": *{ *"domainStrategy"' "$RIG/gen.json"; then bad 'a freedom outbound still carries the deprecated domainStrategy'; else ok 'no freedom outbound carries settings.domainStrategy'; fi

# What the router launches is the per-core conversion of the canonical
# config, not the canonical config itself: for a core that reads freedom
# firewall rules the blackhole becomes freedom+firewall and then no warning
# of any kind may remain. A pre-firewall core keeps the blackhole it reads.
cp "$RIG/gen.json" "$RIG/gen-modern.json"
xray_config_for "$RIG/gen-modern.json" "$XRAY" || true
_fwver="$("$XRAY" version 2>/dev/null | sed -n 's/^Xray \([0-9][0-9.]*\).*/\1/p' | head -1)"
if printf '%s\n' "$_fwver" | awk -F. 'NR == 1 { ok = $1 > 26 || ($1 == 26 && ($2 > 11 || ($2 == 11 && $3 + 0 >= 30))) } END { exit !ok }'; then
	if ! grep -q '"protocol":"blackhole"' "$RIG/gen-modern.json" && grep -q '"firewall":\[{"action":"block"' "$RIG/gen-modern.json" && "$XRAY" run -test -config "$RIG/gen-modern.json" > "$RIG/test.out" 2>&1 && ! grep -q 'Warning' "$RIG/test.out"; then
		ok 'a modern core gets freedom+firewall instead of the deprecated blackhole, with no warning'
	else
		bad "the modern conversion was refused or still warns: $(grep Warning "$RIG/test.out" 2>/dev/null | head -2)"
	fi
else
	if grep -q '"protocol":"blackhole"' "$RIG/gen-modern.json"; then ok 'a pre-firewall core keeps the blackhole outbound it can read'; else bad 'the blackhole outbound was rewritten for a core that cannot read firewall rules'; fi
fi

# --- live: quarantine removes exactly one route, re-entry restores it
gen c dual-reverse active-active
python3 - "$RIG/gen.json" "$RIG/live.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c['inbounds'] = [i for i in c['inbounds'] if i['tag'] in ('api-in',)]
c['inbounds'][0]['port'] = 19853
c.pop('observatory', None); c.pop('burstObservatory', None)
for r in c['routing']['balancers']: r.pop('fallbackTag', None)
c['dns'] = {'servers': ['127.0.0.1']}
c['routing']['rules'] = [r for r in c['routing']['rules'] if r.get('inboundTag') == ['api-in'] or 'balancerTag' in r]
json.dump(c, open(sys.argv[2], 'w'))
PY
rig_set api_port 19853
cp "$RIG"/run/workers/routes/*.outbound.json "$RIG/" 2>/dev/null
"$XRAY" run -config "$RIG/live.json" > "$RIG/live.log" 2>&1 &
XP=$!
sleep 2
export ZGZ_XRAY_BIN="$XRAY"
has() { "$XRAY" api lso -s 127.0.0.1:19853 2>/dev/null | grep -q "\"tag\": \"$1\""; }
if has C_TOR_REVERSE_OUT && has C_PSIPHON_REVERSE_OUT; then ok 'both Dual Reverse outbounds are live in Xray'; else bad 'the live core lacks a route outbound'; fi
"$XRAY" api rmo -s 127.0.0.1:19853 C_TOR_REVERSE_OUT >/dev/null 2>&1
if ! has C_TOR_REVERSE_OUT && has C_PSIPHON_REVERSE_OUT; then ok 'removing C-TOR leaves C-PSIPHON in the balancer'; else bad 'removal affected the wrong route'; fi
check "$("$XRAY" api bi -s 127.0.0.1:19853 zgz-route-balancer 2>/dev/null | grep -c 'C_PSIPHON_REVERSE_OUT')" 1 'the balancer now selects only the healthy route'
"$XRAY" api ado -s 127.0.0.1:19853 "$RIG/run/workers/routes/C_TOR_REVERSE_OUT.outbound.json" >/dev/null 2>&1
if has C_TOR_REVERSE_OUT && has C_PSIPHON_REVERSE_OUT; then ok 're-adding the stored outbound restores C-TOR'; else bad 'ado did not restore the route'; fi
check "$("$XRAY" api bi -s 127.0.0.1:19853 zgz-route-balancer 2>/dev/null | grep -c 'C_TOR_REVERSE_OUT')" 1 'the balancer selects the restored route again'
kill "$XP" 2>/dev/null; wait "$XP" 2>/dev/null
rig_report
