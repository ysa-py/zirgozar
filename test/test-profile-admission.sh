#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# Route admission against a core that can say no.
#
# `zgz-profile tick` used to call the core's AddOutbound and ignore the answer:
# an unreachable API, a rejected configuration or an outbound that was never
# stored all ended in "re-entered balancing", an eligible row in the registry,
# and an open DNS gate - an admission that had not happened, reported as one.
# Admission is now only ever observed, never inferred:
#
#   no core binary      there is no balancer to be in; nothing is refused
#   already listed      the core says it holds the route
#   AddOutbound ok      the core accepted it
#   anything else       not admitted: not eligible, gate closed, reason given
#
# The workers here are real local SOCKS5 servers answering real probes, and the
# core is a stand-in whose AddOutbound and RemoveOutbound can be made to fail on
# demand. That proves the monitor's logic; it does not prove that Tor, Psiphon
# or Aether connect.

unset RIG_XRAY
. "$(dirname "$0")/rig.sh"
rig_setup
command -v python3 >/dev/null 2>&1 || { echo "  skip - no python3"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "  skip - no curl"; exit 0; }
. "$ZGZ_LIB/zgz-common.sh"
P="$ZGZ_LIB/zgz-profile"

printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
printf '{"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":10808}]}}\n' > "$ZGZ_ETC/best.json"
printf 'protocol=aether\nhost=auto\nport=443\n' > "$ZGZ_ETC/best.meta"
rig_set enabled 1; rig_set aether_profile c; rig_set profile_c_mode dual-reverse
rig_set profile_port_min 32220; rig_set profile_port_max 32299
rig_set route_probe_timeout 4
rig_set route_probe_url http://127.0.0.1:32210/generate_204
rig_set route_probe_url2 http://127.0.0.1:32210/generate_204
rig_set route_egress_url http://127.0.0.1:32210/ip
rig_set route_egress_secs 3600
rig_set route_fail_threshold 1
rig_set route_recover_threshold 1
rig_set route_quarantine_secs 4
rig_set route_dns_failfast 1

# The stored outbound of every route, exactly as the real service leaves them:
# admission has nothing to offer without them, and inventing one here would
# test a state no installation is ever in.
"$ZGZ_LIB/zgz-mkconfig" nogeo > "$RIG/gen.json" 2> "$RIG/gen.err" || {
	bad "no configuration: $(tail -1 "$RIG/gen.err" 2>/dev/null)"; rig_report; exit 1
}

WR="$ZGZ_RUN/workers"; mkdir -p "$WR"
printf '203.0.113.7\n' > "$RIG/egress.txt"

# --- the stand-in core: `api lso|ado|rmo` over one tag file, with a mode file
# that decides whether AddOutbound and RemoveOutbound are accepted.
TAGS="$RIG/core/tags"
CMODE="$RIG/core/mode"
: > "$TAGS"; echo accept > "$CMODE"
export ZGZ_FAKE_XRAY_TAGS="$TAGS" ZGZ_FAKE_XRAY_MODE="$CMODE"
export ZGZ_FAKE_XRAY_STICKY="$RIG/fake-sticky"
make_core() {
	cat > "$RIG/core/xray" <<'FAKE'
#!/bin/sh
# `api lso` is answered the way the real handler service answers it: one
# JSON document whose `outbounds` array carries a `tag` per outbound. The
# product reads that structure rather than a text pattern, so a stand-in
# that only looked grep-able would leave the real document shape untested.
[ "$1" = api ] || exit 2
state="$ZGZ_FAKE_XRAY_TAGS"; modefile="$ZGZ_FAKE_XRAY_MODE"
[ -f "$state" ] || : > "$state"
mode() { cat "$modefile" 2>/dev/null || echo accept; }
case "$2" in
	lso)
		printf '{\n  "outbounds": [\n'
		_lso_first=1
		while IFS= read -r t; do
			[ -n "$t" ] || continue
			[ "$_lso_first" = 1 ] || printf ',\n'
			printf '    {"tag": "%s"}' "$t"
			_lso_first=0
		done < "$state"
		printf '\n  ]\n}\n'
		;;
	ado)
		[ "$(mode)" = accept ] || exit 1
		[ -f "$5" ] || exit 1
		for t in $(grep -o '"tag": *"[^"]*"' "$5" | sed 's/.*: *"\(.*\)"/\1/'); do
			grep -Fxq "$t" "$state" 2>/dev/null || printf '%s\n' "$t" >> "$state"
		done
		;;
	rmo)
		[ "$(mode)" = accept ] || exit 1
		# A tag the core agrees to drop and then keeps: the only way to
		# prove that a leave checks the listing again instead of trusting
		# its own request.
		grep -Fxq "$5" "$ZGZ_FAKE_XRAY_STICKY" 2>/dev/null && exit 0
		grep -Fxv "$5" "$state" > "$state.new" 2>/dev/null || true
		mv -f "$state.new" "$state"
		;;
	*) exit 2 ;;
esac
exit 0
FAKE
	chmod +x "$RIG/core/xray"
}
make_core

# --- the isolated resolver the DNS gate fronts. It only has to be a process
# the shipped dns_gate_pid() recognises and can signal.
cat > "$RIG/bin/dnsmasq" <<'RES'
#!/bin/sh
trap '' HUP
while :; do sleep 5; done
RES
chmod +x "$RIG/bin/dnsmasq"
printf 'servers-file=%s\n' "$ZGZ_RUN/resolver.servers" > "$ZGZ_RUN/resolver.conf"
"$RIG/bin/dnsmasq" --conf-file="$ZGZ_RUN/resolver.conf" &
DNSP=$!
echo "$DNSP" > "$ZGZ_RUN/resolver.pid"
# The two workers are named by start_worker, so their variables are only ever
# written dynamically; declare them for the trap below and for the reader.
WP_c_tor=''; WP_c_psiphon=''
trap 'kill $DNSP 2>/dev/null; kill $SITE 2>/dev/null; kill $WP_c_tor $WP_c_psiphon 2>/dev/null' EXIT
sleep 0.3

# --- the site every probe reaches, and one stand-in worker per route.
cat > "$RIG/site.py" <<'SITE'
import sys, http.server
RIG = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/ip"):
            body = open(RIG + "/egress.txt").read().strip().encode() + b"\n"
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(204); self.end_headers()
    def log_message(self, *a):
        pass
http.server.ThreadingHTTPServer(("127.0.0.1", 32210), H).serve_forever()
SITE

cat > "$RIG/worker.py" <<'WPS'
import socket, sys, threading
RIG, PORT = sys.argv[1], int(sys.argv[2])
def mode():
    try:
        return open("%s/mode.%d" % (RIG, PORT)).read().strip()
    except Exception:
        return "ok"
def pump(a, b):
    try:
        while True:
            d = a.recv(4096)
            if not d:
                break
            b.sendall(d)
    except Exception:
        pass
    for s in (a, b):
        try:
            s.shutdown(socket.SHUT_RDWR)
        except Exception:
            pass
def serve(c):
    try:
        c.recv(262); c.sendall(b"\x05\x00")
        h = c.recv(4)
        if h[3] == 1:
            c.recv(4)
        elif h[3] == 3:
            c.recv(c.recv(1)[0])
        else:
            c.recv(16)
        c.recv(2)
        if mode() == "fail":
            c.sendall(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00"); c.close(); return
        u = socket.create_connection(("127.0.0.1", 32210))
        c.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
        threading.Thread(target=pump, args=(u, c), daemon=True).start()
        pump(c, u)
    except Exception:
        pass
    try:
        c.close()
    except Exception:
        pass
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", PORT)); s.listen(32)
open("%s/worker.%d.ready" % (RIG, PORT), "w").write("1")
while True:
    conn, _ = s.accept()
    threading.Thread(target=serve, args=(conn,), daemon=True).start()
WPS

start_worker() {
	mkdir -p "$WR/$1"
	rm -f "$RIG/worker.$2.ready"
	python3 "$RIG/worker.py" "$RIG" "$2" >"$RIG/worker.$2.out" 2>&1 &
	_wp=$!
	echo "$_wp" > "$WR/$1/pid"
	proc_start_id "$_wp" > "$WR/$1/start"
	i=0
	while [ ! -f "$RIG/worker.$2.ready" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
	eval "WP_$(echo "$1" | tr - _)=$_wp"
	return 0
}

python3 "$RIG/site.py" "$RIG" >"$RIG/site.out" 2>&1 & SITE=$!
"$P" routes > "$RIG/routes.tsv"
TOR="$(awk -F'\t' '$1 == "C_TOR_REVERSE_OUT" { print $3 }' "$RIG/routes.tsv")"
PSI="$(awk -F'\t' '$1 == "C_PSIPHON_REVERSE_OUT" { print $3 }' "$RIG/routes.tsv")"
[ -n "$TOR" ] && [ -n "$PSI" ] || { echo "  skip - this build has no dual-reverse routes"; exit 0; }
for p in "$TOR" "$PSI"; do printf 'ok\n' > "$RIG/mode.$p"; done
mode() { printf '%s\n' "$2" > "$RIG/mode.$1"; }
start_worker c-tor "$TOR"
start_worker c-psiphon "$PSI"
sleep 0.4
{
	printf '%s\t127.0.0.1\t%s\t%s\tc\t%s\t%s\t%s\trunning\n' \
		"$TOR" C_TOR_AETHER_OUTPUT c-tor "$WP_c_tor" "$(cat "$WR/c-tor/start")" "$(date +%s)"
	printf '%s\t127.0.0.1\t%s\t%s\tc\t%s\t%s\t%s\trunning\n' \
		"$PSI" C_PSIPHON_AETHER_OUTPUT c-psiphon "$WP_c_psiphon" "$(cat "$WR/c-psiphon/start")" "$(date +%s)"
} > "$WR/port-manifest.tsv"

J() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }
S() { "$P" status json > "$RIG/s.json" 2> "$RIG/s.err"; }
RS() { J "[r for r in d['routes'] if r['route']=='$1'][0]$2" < "$RIG/s.json"; }
tick() { "$P" tick >/dev/null 2>>"$RIG/tick.err" || true; }
gate_follow() { "$P" dns-gate follow >/dev/null 2>&1; "$P" dns-gate status > "$RIG/g.json" 2>&1; }
gate_state() { J "d['state']" < "$RIG/g.json"; }
gate_why() { J "d['reason']" < "$RIG/g.json"; }
evc() { # pattern -> a number, always
	_ev_n="$(grep -c "$1" "$WR/events.log" 2>/dev/null)"
	printf '%s\n' "${_ev_n:-0}"
}
resolver_seen() { "$P" dns-gate status | J "d['resolver']"; }

# The first verification of a route happens here, against the core this setup
# installed and already configured to hold the routes it is told to hold. That
# is the only tick on which `verified: probe ... admitted` can honestly fire -
# a route whose previous state was not yet TRAFFIC_VERIFIED - and it must not
# be produced later by a machine with no core (the ADM-002 defect did exactly
# that, which is why this suite used to see the event in the section below).
: > "$TAGS"
for _t in C_TOR_REVERSE_OUT C_PSIPHON_REVERSE_OUT; do "$P" route-tags "$_t" >> "$TAGS"; done
tick
check "$(evc 'C_TOR_REVERSE_OUT verified: probe .* admitted (')" 1 \
	'the first verification is admitted by a core that is really there'

echo "== with no core there is nothing to ask, and nothing is refused"
# This section used to assert `eligible 1` under the message "admission is not
# reported as refused when no core exists". That reading is the defect: "not
# refused" is not "admitted". With no core binary there is no balancer holding
# the route, so a verified route stays unadmitted, the refusal the machine
# cannot have received is still not invented, and nothing the user configured
# is touched. The original expectation is kept below as the regression
# reference this assertion replaces (was: eligible 1).
_cfg_before="$(cksum "$ZGZ_ETC/best.json" "$ZGZ_ETC/bridge.json" 2>/dev/null)"
_adm_ev_before="$(evc 're-entered balancing')"
rm -f "$RIG/core/xray"
tick; S; gate_follow
check "$(RS C_TOR_REVERSE_OUT "['state']")" TRAFFIC_VERIFIED 'the worker is verified by a real probe'
check "$(RS C_TOR_REVERSE_OUT "['eligible']")" 0 'with no core nothing holds the route, so it is not admitted (was: 1)'
check "$(RS C_TOR_REVERSE_OUT "['reason']")" 'verified by probe, but there is no core installed to hold a route' \
	'the reason distinguishes "no core" from "the core refused"'
check "$(evc 're-entered balancing')" "$_adm_ev_before" 'no admission event is invented for a machine with no core'
check "$(evc 'but the core did not admit the route')" 0 'and no refusal is invented for a machine with no core'
check "$(resolver_seen)" True 'the gate still sees a resolver to manage'
check "$(gate_state)" closed 'but client DNS is refused: there is no core to answer it'
check "$(gate_why)" 'no core is installed to hold an admitted route' 'and the reason names the real cause'
check "$([ "$(cksum "$ZGZ_ETC/best.json" "$ZGZ_ETC/bridge.json" 2>/dev/null)" = "$_cfg_before" ] && printf same)" same \
	'the user configuration is untouched by a machine with no core'

echo "== the core accepts the route, and the gate opens"
make_core; echo accept > "$CMODE"; : > "$TAGS"
tick; S; gate_follow
check "$(RS C_TOR_REVERSE_OUT "['state']")" TRAFFIC_VERIFIED 'still verified'
check "$(RS C_TOR_REVERSE_OUT "['eligible']")" 1 'an accepted AddOutbound makes the route eligible'
check "$(RS C_PSIPHON_REVERSE_OUT "['eligible']")" 1 'the other reverse route of the pair is admitted too'
check "$(evc 'C_TOR_REVERSE_OUT re-entered balancing')" 1 'the re-entry is in the event log'
check "$(evc 'C_TOR_REVERSE_OUT verified: probe .* admitted (')" 1 'and so is the admission'
check "$(gate_state)" open 'the DNS gate opens while the core holds a route'
check "$(grep -c '^server=127.0.0.1#' "$ZGZ_RUN/resolver.servers" 2>/dev/null)" 1 \
	'the resolver is pointed at the core'

echo "== the core restarts and refuses the route: admission must fail closed"
# The API state is gone after a restart, and this core will not take the
# outbound back. Everything about the worker still looks healthy.
echo reject > "$CMODE"; : > "$TAGS"
: > "$RIG/tick.err"
adm_before="$(evc 'C_TOR_REVERSE_OUT verified: probe .* admitted (')"
tick; S; gate_follow
check "$(cat "$RIG/tick.err")" "" 'the refusal is not an error on stderr'
check "$(RS C_TOR_REVERSE_OUT "['state']")" TRAFFIC_VERIFIED 'the probe still passes: the worker is fine'
check "$(RS C_TOR_REVERSE_OUT "['eligible']")" 0 'but a refused route is not eligible'
check "$(RS C_PSIPHON_REVERSE_OUT "['eligible']")" 0 'nor is its sibling'
check "$(evc 'C_TOR_REVERSE_OUT verified: probe .* admitted (')" "$adm_before" 'no new admission is claimed'
check "$(evc 'C_TOR_REVERSE_OUT .*but the core did not admit the route')" 1 'the refusal is in the event log'
check "$(RS C_TOR_REVERSE_OUT "['reason']")" 'verified by probe, but the core did not admit the route' \
	'the report says why it carries nothing'
check "$(gate_state)" closed 'the DNS gate closes while nothing is admitted'
check "$(grep -c '^# zirgozar: no verified route' "$ZGZ_RUN/resolver.servers" 2>/dev/null)" 1 \
	'the resolver is refused rather than pointed at a core that holds no route'
"$P" route-enter C_TOR_REVERSE_OUT >/dev/null 2>&1
check "$?" 1 'route-enter reports the refusal in its exit status'

echo "== the core takes the route back"
echo accept > "$CMODE"; : > "$TAGS"
tick; S; gate_follow
check "$(RS C_TOR_REVERSE_OUT "['eligible']")" 1 'the route is eligible again'
check "$(evc 'C_TOR_REVERSE_OUT re-entered balancing')" 2 'and the re-entry is recorded'
check "$(gate_state)" open 'the gate reopens with the route'

echo "== a core that refuses to drop a quarantined route says so"
echo reject > "$CMODE"
mode "$PSI" fail
tick; S
check "$(RS C_PSIPHON_REVERSE_OUT "['state']")" QUARANTINED 'the route is quarantined by its failed probe'
check "$(RS C_PSIPHON_REVERSE_OUT "['eligible']")" 0 'and out of balancing either way'
check "$(evc 'C_PSIPHON_REVERSE_OUT the core refused removal')" 1 'the refused removal is reported, not swallowed'
mode "$PSI" ok
echo accept > "$CMODE"

echo "== a stored outbound that is not there can never be admitted"
mv "$WR/routes/C_TOR_REVERSE_OUT.outbound.json" "$WR/routes/C_TOR_REVERSE_OUT.outbound.json.away" 2>/dev/null
echo reject > "$CMODE"; : > "$TAGS"
tick; S
check "$(RS C_TOR_REVERSE_OUT "['eligible']")" 0 'a route with nothing to offer is not eligible'
check "$(evc 'C_TOR_REVERSE_OUT .*but the core did not admit the route')" 2 'and the refusal is reported again'
mv "$WR/routes/C_TOR_REVERSE_OUT.outbound.json.away" "$WR/routes/C_TOR_REVERSE_OUT.outbound.json" 2>/dev/null

# A route is not always one tag: a weighted route carries its replicas in the
# same outbound, and "out of the balancer" has to mean every one of them.
echo "== a route with replicas enters and leaves as one"
printf '{"outbounds":[{"tag":"REPLICA_A"},{"tag":"REPLICA_A_W2"}]}\n' > "$WR/routes/REPLICA_A.outbound.json"
echo accept > "$CMODE"; : > "$TAGS"
"$P" route-enter REPLICA_A
check "$?" 0 'route-enter accepts a route that holds two tags'
check "$(grep -c '^REPLICA_A' "$TAGS")" 2 'and the core holds both of them'
"$P" route-leave REPLICA_A
check "$?" 0 'route-leave takes both tags out'
check "$(grep -c '^REPLICA_A' "$TAGS")" 0 'and nothing of the route is left'
"$P" route-enter REPLICA_A >/dev/null 2>&1
echo reject > "$CMODE"
"$P" route-leave REPLICA_A >/dev/null 2>&1
check "$?" 1 'a core that refuses the tags refuses the route'
echo accept > "$CMODE"; rm -f "$WR/routes/REPLICA_A.outbound.json"

echo "== a leave is verified against everything the route owns, not only what it expected"
# The closing check used to re-read only the tags the stored outbound named.
# That file is the thing an upgrade, a restored backup or a hand edit leaves
# shorter than the core, so a stale weight replica the core agreed to drop and
# then kept would pass a check that only re-read the list it started from.
printf '{"outbounds":[{"tag":"REPLICA_A"},{"tag":"REPLICA_A_W2"}]\n' > "$WR/routes/REPLICA_A.outbound.json"
echo accept > "$CMODE"; : > "$TAGS"; : > "$RIG/fake-sticky"
printf '%s\n' REPLICA_A REPLICA_A_W2 REPLICA_A_W9 > "$TAGS"
printf '%s\n' REPLICA_A_W9 > "$RIG/fake-sticky"
"$P" route-leave REPLICA_A >/dev/null 2>&1
check "$?" 1 'a tag the route owns that is still there fails the leave'
check "$(grep -c '^REPLICA_A' "$TAGS")" 1 'the core kept exactly the tag it claimed to drop'
check "$(grep -c '^REPLICA_A_W2$' "$TAGS")" 0 'and the tags it really dropped are gone'

: > "$RIG/fake-sticky"
"$P" route-leave REPLICA_A >/dev/null 2>&1
check "$?" 0 'once the core really drops it, the same route leaves'
check "$(grep -c '^REPLICA_A' "$TAGS")" 0 'and nothing of the route is left'

echo "== a tag that is not this route's is not this route's to remove"
printf '%s\n' REPLICA_AX REPLICA_A_Wnine > "$TAGS"
"$P" route-leave REPLICA_A >/dev/null 2>&1
check "$?" 0 'a similarly named outbound does not block the leave'
check "$(grep -c '^REPLICA_A' "$TAGS")" 2 'and it is still there afterwards'
check "$(grep -c '^REPLICA_AX$' "$TAGS")" 1 'REPLICA_AX is not REPLICA_A'
check "$(grep -c '^REPLICA_A_Wnine$' "$TAGS")" 1 'and _Wnine is not a weight replica'
echo accept > "$CMODE"; rm -f "$WR/routes/REPLICA_A.outbound.json" "$RIG/fake-sticky"

echo "== teardown leaves nothing of this suite behind"
kill $DNSP $SITE $WP_c_tor $WP_c_psiphon 2>/dev/null
trap - EXIT
wait $DNSP 2>/dev/null; wait $SITE 2>/dev/null
wait $WP_c_tor 2>/dev/null; wait $WP_c_psiphon 2>/dev/null
check "$(kill -0 $DNSP 2>/dev/null; echo $?)" 1 'the stand-in resolver is gone'
check "$(kill -0 $SITE 2>/dev/null; echo $?)" 1 'the stand-in site is gone'
check "$(kill -0 $WP_c_tor 2>/dev/null; echo $?)" 1 'the stand-in worker is gone'

rig_report
