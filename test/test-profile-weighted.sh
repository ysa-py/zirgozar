#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# Weighted route distribution against a real Xray: the share each route gets is
# MEASURED over real connections through the generated balancer (the routes'
# listeners are counting SOCKS stand-ins, so this proves the balancer, not a
# VPN link). Also: all copies of a route leave and re-enter the balancer
# together, and a quarantined route gets no traffic at all.
# Needs RIG_XRAY and python3; without them it says so and passes nothing.

. "$(dirname "$0")/rig.sh"
rig_setup
XRAY="${RIG_XRAY:-$(command -v xray 2>/dev/null)}"
if [ -z "$XRAY" ] || [ ! -x "$XRAY" ] || ! command -v python3 >/dev/null 2>&1; then echo "  skip - no xray binary or python3 (set RIG_XRAY)"; exit 0; fi
. "$ZGZ_LIB/zgz-common.sh"
export ZGZ_XRAY_BIN="$XRAY" ZGZ_PROFILE="$ZGZ_LIB/zgz-profile"

printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
printf '{"protocol":"socks","settings":{"address":"127.0.0.1","port":10808}}\n' > "$ZGZ_ETC/best.json"
printf 'protocol=aether\nhost=auto\nport=443\n' > "$ZGZ_ETC/best.meta"
rig_set enabled 1
rig_set aether_profile c; rig_set profile_c_mode dual-reverse
rig_set api_port 19853

reps() { "$ZGZ_LIB/zgz-profile" replicas | tr '\t\n' '= ' | sed 's/ $//'; }

# --- the arithmetic: gcd reduction, bounded total, never a route with no copy
rig_set route_weight_C_TOR_REVERSE_OUT 2; rig_set route_weight_C_PSIPHON_REVERSE_OUT 4
check "$(reps)" 'C_TOR_REVERSE_OUT=1 C_PSIPHON_REVERSE_OUT=2' 'weights 2:4 reduce to 1:2'
rig_set route_weight_C_TOR_REVERSE_OUT 3; rig_set route_weight_C_PSIPHON_REVERSE_OUT 1
check "$(reps)" 'C_TOR_REVERSE_OUT=3 C_PSIPHON_REVERSE_OUT=1' 'weights 3:1 stay 3:1'
rig_set route_weight_C_TOR_REVERSE_OUT 100; rig_set route_weight_C_PSIPHON_REVERSE_OUT 1
check "$(reps)" 'C_TOR_REVERSE_OUT=24 C_PSIPHON_REVERSE_OUT=1' 'weights 100:1 are bounded to 24 copies and the small route keeps one'
rig_set route_weight_C_TOR_REVERSE_OUT 3; rig_set route_weight_C_PSIPHON_REVERSE_OUT 1

# --- the generated configuration
rig_set route_mode weighted; sed -i '/^route_pin=/d' "$RIG/uci.conf"
"$ZGZ_LIB/zgz-mkconfig" nogeo > "$RIG/gen.json" 2> "$RIG/gen.err"
# As in test-profile-routes.sh: the canonical blackhole earns one known
# deprecation warning from Xray 26.12.22+, which find_xray's per-core
# conversion removes on the router. Any other warning still fails here.
if "$XRAY" run -test -config "$RIG/gen.json" > "$RIG/test.out" 2>&1 && ! grep Warning "$RIG/test.out" | grep -v 'blackhole" outbound is deprecated' | grep -q .; then ok 'Xray accepts the weighted configuration without any warning'; else bad "Xray rejected the weighted configuration: $(grep -v Info "$RIG/test.out" | head -3)"; fi
check "$(grep -o '"tag": *"C_TOR_REVERSE_OUT[_W0-9]*"' "$RIG/gen.json" | wc -l | tr -d ' ')" 3 'C-TOR appears as three outbounds'
check "$(grep -o '"tag": *"C_PSIPHON_REVERSE_OUT[_W0-9]*"' "$RIG/gen.json" | wc -l | tr -d ' ')" 1 'C-PSIPHON appears once'
if grep -q '"type":"random"' "$RIG/gen.json" && ! grep -q 'leastLoad' "$RIG/gen.json"; then ok 'the balancer is a uniform random pick (no leastLoad cost bias)'; else bad 'weighted mode did not produce a random balancer'; fi
check "$("$ZGZ_LIB/zgz-profile" route-tags C_TOR_REVERSE_OUT | tr '\n' ' ')" 'C_TOR_REVERSE_OUT C_TOR_REVERSE_OUT_W2 C_TOR_REVERSE_OUT_W3 ' 'the monitor knows every copy of a route'

# --- measured distribution (real Xray, real connections to counting stand-ins)
N=400
python3 "$(dirname "$0")/profile-weight-measure.py" "$XRAY" "$RIG/gen.json" "$RIG" "$N" leave:C_TOR_REVERSE_OUT enter:C_TOR_REVERSE_OUT > "$RIG/measure.json" 2> "$RIG/measure.err" || true
if [ ! -s "$RIG/measure.json" ]; then bad "measurement failed: $(head -3 "$RIG/measure.err")"; rig_report; exit 1; fi
M="$RIG/measure.json"
pj() { python3 -c "import json,sys; d=json.load(open('$M'))['phases'][$1]; $2"; }
check "$(pj 0 'print(d["ok"]==d["attempts"])')" True "weighted: all $N connections through the balancer succeeded"
SHARE="$(pj 0 'print(round(100*d["per_route"]["C_TOR_REVERSE_OUT"]/d["attempts"],1))')"
echo "  info - measured: C-TOR got ${SHARE}% of $N connections (configured 3:1 = 75%)"
if python3 -c "import sys; s=float('$SHARE'); sys.exit(0 if 65<=s<=85 else 1)"; then ok "the measured C-TOR share ${SHARE}% is within 65-85% of the configured 75%"; else bad "measured share ${SHARE}% is not near 75%"; fi
check "$(pj 1 'print(d["per_route"]["C_TOR_REVERSE_OUT"], d["per_route"]["C_PSIPHON_REVERSE_OUT"], d["ok"])')" "0 $N $N" 'quarantined C-TOR (all copies removed) gets no traffic; C-PSIPHON carries all of it'
SHARE2="$(pj 2 'print(round(100*d["per_route"]["C_TOR_REVERSE_OUT"]/d["attempts"],1))')"
if python3 -c "import sys; s=float('$SHARE2'); sys.exit(0 if 65<=s<=85 else 1)"; then ok "after re-entry the measured C-TOR share is ${SHARE2}% again"; else bad "after re-entry the share is ${SHARE2}%"; fi
check "$(pj 2 'print(d["ok"]==d["attempts"])')" True 'all connections succeeded after re-entry'
rig_report
