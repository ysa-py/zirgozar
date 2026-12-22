#!/bin/sh
# shellcheck disable=SC2154 # assigned dynamically (eval) by the test helpers
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# `zgz-profile health`: independent, dependency-aware layers.
#
# Every worker listener is a real local SOCKS5 server whose behaviour a test
# switches per listener (ok / fail / down), reached with real curl requests.
# Profiles a, b and c (dual-reverse) give four routes: PROFILE_A_OUT (Aether over
# Tor reverse, Psiphon chain exit), PROFILE_B_OUT (Psiphon reverse, Tor chain
# exit), and C_TOR_REVERSE_OUT / C_PSIPHON_REVERSE_OUT (independent reverse
# workers). One layer at a time
# is broken and the verdict must name that layer and no other, siblings must
# stay healthy and nothing may be restarted, removed or changed by looking.
# These are stand-ins for the services; they prove the diagnostic logic, not
# that real Tor / Psiphon / Aether connect.

unset RIG_XRAY
. "$(dirname "$0")/rig.sh"
rig_setup
command -v python3 >/dev/null 2>&1 || { echo "  skip - no python3"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "  skip - no curl"; exit 0; }
. "$ZGZ_LIB/zgz-common.sh"
P="$ZGZ_LIB/zgz-profile"

printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
rig_set enabled 1; rig_set aether_profile 'a b c'; rig_set profile_c_mode dual-reverse
rig_set profile_port_min 31820; rig_set profile_port_max 31899
rig_set route_probe_timeout 4; rig_set route_probe_url http://127.0.0.1:31810/generate_204; rig_set route_probe_url2 http://127.0.0.1:31810/generate_204

WR="$ZGZ_RUN/workers"; mkdir -p "$WR"
# listener name <TAB> worker <TAB> port
LST="PROFILE_A_AETHER_OUTPUT a 31820
PROFILE_A_TOR_REVERSE a 31821
PROFILE_A_PSIPHON_CHAIN a 31822
PROFILE_B_AETHER_OUTPUT b 31827
PROFILE_B_PSIPHON_REVERSE b 31828
PROFILE_B_TOR_CHAIN b 31829
C_TOR_AETHER_OUTPUT c-tor 31823
C_TOR_REVERSE_INTERNAL c-tor 31824
C_PSIPHON_AETHER_OUTPUT c-psiphon 31825
C_PSIPHON_REVERSE_INTERNAL c-psiphon 31826"
mode() { printf '%s\n' "$2" > "$RIG/mode.$1"; sleep 0.6; }   # port mode
for p in 31820 31821 31822 31823 31824 31825 31826 31827 31828 31829; do printf 'ok\n' > "$RIG/mode.$p"; done

# Worker processes: one real process each, recorded with its start identity.
for w in a b c-tor c-psiphon; do
	mkdir -p "$WR/$w"; sleep 600 & eval "WP_$(echo $w | tr - _)=$!"
	# shellcheck disable=SC2154 # assigned dynamically (eval) by the test helpers
	eval "_p=\$WP_$(echo $w | tr - _)"; echo "$_p" > "$WR/$w/pid"; proc_start_id "$_p" > "$WR/$w/start"
done
{ echo "$LST" | while read -r n w p; do printf '%s\t127.0.0.1\t%s\t%s\tx\t-\t-\t0\treserved\n' "$p" "$n" "$w"; done; } > "$WR/port-manifest.tsv"

cat > "$RIG/standin.py" <<'PY'
import os, socket, struct, sys, threading, time, http.server
RIG = sys.argv[1]; PORTS = list(range(31820, 31830))
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self): self.send_response(204); self.end_headers()
    def log_message(self, *a): pass
web = http.server.ThreadingHTTPServer(("127.0.0.1", 31810), H)
threading.Thread(target=web.serve_forever, daemon=True).start()
def mode(p):
    try: return open("%s/mode.%d" % (RIG, p)).read().strip()
    except Exception: return "ok"
def pump(a, b):
    try:
        while True:
            d = a.recv(4096)
            if not d: break
            b.sendall(d)
    except Exception: pass
    for s in (a, b):
        try: s.shutdown(socket.SHUT_RDWR)
        except Exception: pass
def serve(c, p):
    try:
        c.recv(262); c.sendall(b"\x05\x00"); h = c.recv(4)
        if h[3] == 1: c.recv(4)
        elif h[3] == 3: c.recv(c.recv(1)[0])
        else: c.recv(16)
        c.recv(2)
        if mode(p) == "fail": c.sendall(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00"); c.close(); return
        u = socket.create_connection(("127.0.0.1", 31810))
        c.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
        threading.Thread(target=pump, args=(u, c), daemon=True).start(); pump(c, u)
    except Exception: pass
    try: c.close()
    except Exception: pass
socks = {}
def loop(p, s):
    while True:
        try: c, _ = s.accept()
        except Exception: return
        threading.Thread(target=serve, args=(c, p), daemon=True).start()
open(RIG + "/standin.ready", "w").write("1")
while True:
    for p in PORTS:
        want = mode(p) != "down"
        if want and p not in socks:
            s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", p)); s.listen(16)
            socks[p] = s; threading.Thread(target=loop, args=(p, s), daemon=True).start()
        elif not want and p in socks:
            try:
                sk = socks.pop(p); sk.shutdown(socket.SHUT_RDWR); sk.close()
            except Exception: pass
    time.sleep(0.2)
PY
rm -f "$RIG/standin.ready"
python3 "$RIG/standin.py" "$RIG" >"$RIG/standin.out" 2>&1 & SIP=$!
# shellcheck disable=SC2154 # assigned dynamically (eval) by the test helpers
trap 'kill $SIP $WP_a $WP_b $WP_c_tor $WP_c_psiphon 2>/dev/null' EXIT
i=0; while [ ! -f "$RIG/standin.ready" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done; sleep 0.6

J() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }
H() { "$P" health json 2>"$RIG/h.err" > "$RIG/h.json"; }
D() { "$P" doctor json > "$RIG/d.json" 2>"$RIG/d.err"; DRC=$?; }
R() { J "[r for r in d['routes'] if r['route']=='$1'][0]$2" < "$RIG/h.json"; }   # route accessor
snapshot() { { find "$WR" -type f ! -name '*.new' -exec cksum {} + 2>/dev/null | sort; for w in $WP_a $WP_b $WP_c_tor $WP_c_psiphon; do kill -0 $w 2>/dev/null && echo "alive $w"; done; } | cksum; }

echo "== everything healthy"
S0="$(snapshot)"; T0=$(date +%s); H; T1=$(date +%s)
check "$(J "d['overall']" < "$RIG/h.json")" healthy 'overall: healthy'
check "$(J "d['routes_healthy']" < "$RIG/h.json")/$(J "d['routes_total']" < "$RIG/h.json")" 4/4 'all four routes healthy'
check "$(R PROFILE_A_OUT "['layers']")" "{'worker': 'ok', 'carrier': 'ok', 'aether': 'ok', 'app_exit': 'ok'}" 'chain route: every layer measured and ok'
check "$(R PROFILE_B_OUT "['layers']")" "{'worker': 'ok', 'carrier': 'ok', 'aether': 'ok', 'app_exit': 'ok'}" 'Topology B: Psiphon reverse carrier, Aether output and Tor chain exit each answer an HTTP probe'
check "$(R PROFILE_B_OUT "['exit_kind']")/$(R PROFILE_B_OUT "['layers']['carrier']")/$(R PROFILE_B_OUT "['layers']['app_exit']")" 'tor-chain-exit/ok/ok' 'Topology B labels Tor as the exit and Psiphon as the carrier'
check "$(R C_TOR_REVERSE_OUT "['layers']")" "{'worker': 'ok', 'carrier': 'ok', 'aether': 'ok', 'app_exit': 'not_applicable'}" 'reverse route: no application exit is claimed'
check "$(J "d['xray']" < "$RIG/h.json")" unknown 'Xray is "unknown" when there is no core to ask (not invented as ok)'
check "$(J "d['warp']['standalone']+d['warp']['aether_native']" < "$RIG/h.json")" unobservableunobservable 'WARP is reported as unobservable, not made up'
[ $((T1 - T0)) -le 12 ] && ok "layers are probed in parallel (took $((T1 - T0))s)" || bad "health took $((T1 - T0))s"
check "$(snapshot)" "$S0" 'looking changes nothing: no state file, no process'
check "$(cat "$RIG/h.err")" "" 'no stderr output'
D
check "$DRC" 0 'doctor exits zero only when the end-to-end route probes pass'
check "$(J "d['ok']" < "$RIG/d.json")/$(J "d['error_codes']" < "$RIG/d.json")" 'True/[]' 'doctor JSON carries a healthy result and an empty error-code list'
check "$(J "d['report']['routes_total']" < "$RIG/d.json")" 4 'doctor embeds the complete layer health evidence'

echo "== one layer at a time"
mode 31824 fail; H     # C-TOR's Tor reverse carrier
check "$(R C_TOR_REVERSE_OUT "['verdict']")" carrier_failure 'C-TOR carrier down: carrier_failure'
check "$(R C_TOR_REVERSE_OUT "['layers']['aether']")" blocked 'Aether is "blocked by the carrier", not accused'
check "$(R C_PSIPHON_REVERSE_OUT "['verdict']")" healthy 'C-PSIPHON (sibling) is untouched and healthy'
check "$(R PROFILE_A_OUT "['verdict']")" healthy 'Profile A is untouched and healthy'
check "$(J "d['overall']" < "$RIG/h.json")" degraded 'overall: degraded, not failed'
D
check "$DRC" 1 'doctor exit status rejects a degraded topology'
check "$(J "d['error_codes']" < "$RIG/d.json")" "['E_CARRIER_PROBE']" 'doctor attributes the failure to the reverse carrier boundary'
mode 31824 ok

mode 31820 fail; H     # Aether's own output of profile A
check "$(R PROFILE_A_OUT "['layers']")" "{'worker': 'ok', 'carrier': 'ok', 'aether': 'failed', 'app_exit': 'blocked'}" 'Aether failing: aether failed, exit blocked, carrier ok'
check "$(R PROFILE_A_OUT "['verdict']")" aether_failure 'verdict: aether_failure'
mode 31820 ok

mode 31822 fail; H     # the Psiphon chain exit of profile A
check "$(R PROFILE_A_OUT "['layers']")" "{'worker': 'ok', 'carrier': 'ok', 'aether': 'ok', 'app_exit': 'failed'}" 'exit failing while Aether works: only app_exit failed'
check "$(R PROFILE_A_OUT "['verdict']")" app_exit_failure 'verdict: app_exit_failure (not an Aether or carrier fault)'
mode 31822 ok

mode 31826 down; H     # the listener is gone altogether
check "$(R C_PSIPHON_REVERSE_OUT "['verdict']")" carrier_failure 'a carrier listener that vanished is a carrier failure'
check "$(R C_TOR_REVERSE_OUT "['verdict']")" healthy 'C-TOR is untouched'
mode 31826 ok

echo "== a dead worker never takes a healthy sibling down"
kill $WP_c_psiphon; sleep 0.3; H
check "$(R C_PSIPHON_REVERSE_OUT "['verdict']")" worker_failure 'dead C-PSIPHON worker: worker_failure'
check "$(R C_PSIPHON_REVERSE_OUT "['layers']['carrier']")/$(R C_PSIPHON_REVERSE_OUT "['layers']['aether']")" blocked/blocked 'its other layers are blocked, not blamed'
check "$(R C_TOR_REVERSE_OUT "['verdict']")" healthy 'C-TOR still healthy'
kill -0 $WP_c_tor 2>/dev/null && kill -0 $WP_a 2>/dev/null && ok 'sibling worker processes are still running (health never kills anything)' || bad 'a sibling worker disappeared'

echo "== nothing healthy: fail closed"
for p in 31820 31821 31822 31823 31824 31825 31826 31827 31828 31829; do printf 'fail\n' > "$RIG/mode.$p"; done; sleep 0.6; H
check "$(J "d['overall']" < "$RIG/h.json")" fail_closed_no_route 'every route broken: overall fail_closed_no_route'
check "$(J "d['routes_healthy']" < "$RIG/h.json")" 0 'zero healthy routes counted'
D
check "$DRC" 1 'doctor fails closed when no route is healthy'
check "$(J "'E_NO_HEALTHY_ROUTE' in d['error_codes']" < "$RIG/d.json")" True 'doctor reports the fail-closed gate code'

echo "== no profile"
rig_set aether_profile ''
H; check "$(J "d['overall']" < "$RIG/h.json")" no_profile 'no profile enabled: says so'
D
check "$DRC" 2 'doctor distinguishes an unconfigured profile from a healthy topology'
check "$(J "d['error_codes']" < "$RIG/d.json")" "['E_NO_PROFILE']" 'doctor reports the missing topology code'

# Where a client's query lands, and whether anything can refuse it: the mode
# decides, and health says which it is instead of leaving it to be inferred.
rig_set aether_profile c
rig_set dns_mode dnsmasq
H; check "$(J "d['dns']['mode']+'/'+d['dns']['front']+'/'+d['dns']['client_port']" < "$RIG/h.json")" 'dnsmasq/yes/1054' 'dnsmasq mode: LAN goes to the resolver, which can refuse'
rig_set dns_mode direct
H; check "$(J "d['dns']['mode']+'/'+d['dns']['front']+'/'+d['dns']['client_port']" < "$RIG/h.json")" 'direct/no/1053' 'direct mode, front off: LAN goes to the core, no gate to close'
rig_set dns_direct_front 1
H; check "$(J "d['dns']['mode']+'/'+d['dns']['front']+'/'+d['dns']['client_port']" < "$RIG/h.json")" 'direct/yes/1054' 'direct mode with the opt-in front: LAN goes to the resolver'
rig_set dns_direct_front 0
rig_set dns_mode dnsmasq
# Written to a file, then read: piping straight into grep -q closes the pipe
# as soon as it matches, and the printf that was still writing reports
# "I/O error" - which this repository treats as a defect wherever it appears.
H; "$P" health > "$RIG/h.txt" 2>/dev/null
grep -q 'dns mode: dnsmasq   front resolver: yes' "$RIG/h.txt" && ok 'the text form says the same thing' || bad 'the text form does not report the dns mode'
rig_set aether_profile ''
rig_set aether_profile 'a c'
"$P" health >"$RIG/h.txt" 2>&1; check "$(head -1 "$RIG/h.txt" | cut -d' ' -f1)" overall: 'text form has the overall line'
grep -q '^ROUTE' "$RIG/h.txt" && ok 'text form has the layer table' || bad 'text table missing'
rig_report
