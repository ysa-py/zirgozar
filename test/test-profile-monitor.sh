#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# The route monitor (`zgz-profile tick`) against real stand-in workers.
#
# Every worker listener is a real local SOCKS5 server, owned by the process the
# monitor believes is the worker, reached with real curl requests; the exit
# address it reports is served by a local HTTP server whose answer this test
# changes. That makes the behaviour below measurable rather than asserted:
#
#   exit drift      the address the world sees is measured again on schedule
#                   (route_egress_secs), the old value is kept, and a change is
#                   written to the event log instead of silently overwritten.
#   route score     a 0-100 number from what was measured (loss, latency,
#                   jitter, failed probes). It is reported, never acted on: a
#                   route leaves balancing because of the thresholds the user
#                   set, not because of its score.
#   restart budget  a spent budget is given back only after the route has been
#                   healthy for a sustained period AND the core has admitted
#                   it on every one of those passes, never by the clock alone
#                   and never from health on its own: a worker that keeps
#                   hanging gets its bounded number of restarts and then is
#                   left alone, saying why, and a route the core refuses to
#                   hold buys nothing however well it probes. A dead worker
#                   is procd's to restart and does not need the budget.
#
# Plus the rule that has to keep holding: an idle route is not a broken one.
#
# These are stand-ins for Tor / Psiphon / Aether: they prove the monitor's
# logic, not that a real tunnel connects.
#
# This suite deliberately runs with no core installed at all (`RIG_XRAY` is
# unset below), so there is no balancer any route could be admitted to. A route
# here is judged, scored and quarantined on its own evidence, and `eligible` is
# 0 for every one of them - the previous `eligible 1` expectations encoded the
# admission defect (ADM-002) this suite now guards against. One section (the
# budget) temporarily installs the same `api lso|ado|rmo` stand-in core
# test-profile-admission.sh uses, because sustained health without admission
# is exactly what must NOT re-arm: the rule can only be measured with
# admission present and then withdrawn. The stand-in is removed at the end of
# that section, and every check after it runs coreless again.

unset RIG_XRAY
. "$(dirname "$0")/rig.sh"
rig_setup
command -v python3 >/dev/null 2>&1 || { echo "  skip - no python3"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "  skip - no curl"; exit 0; }
. "$ZGZ_LIB/zgz-common.sh"
P="$ZGZ_LIB/zgz-profile"

printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
printf '{"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":10808}]}}\n' > "$ZGZ_ETC/best.json"
rig_set enabled 1; rig_set aether_profile c; rig_set profile_c_mode dual-reverse
rig_set profile_port_min 32020; rig_set profile_port_max 32099
rig_set route_probe_timeout 4
rig_set route_probe_url http://127.0.0.1:32010/generate_204
rig_set route_probe_url2 http://127.0.0.1:32010/generate_204
rig_set route_egress_url http://127.0.0.1:32010/ip
rig_set route_egress_secs 1
rig_set route_health_interval 5
rig_set route_fail_threshold 1
rig_set route_recover_threshold 1
rig_set route_quarantine_secs 10
rig_set route_score_latency_ref 400

WR="$ZGZ_RUN/workers"; mkdir -p "$WR"
printf '203.0.113.7\n' > "$RIG/egress.txt"

# The ports the allocator hands out are the ports the stand-in workers own.
"$P" routes > "$RIG/routes.tsv"
TOR="$(awk -F'\t' '$1 == "C_TOR_REVERSE_OUT" { print $3 }' "$RIG/routes.tsv")"
PSI="$(awk -F'\t' '$1 == "C_PSIPHON_REVERSE_OUT" { print $3 }' "$RIG/routes.tsv")"
for p in "$TOR" "$PSI"; do printf 'ok\n' > "$RIG/mode.$p"; done
mode() { printf '%s\n' "$2" > "$RIG/mode.$1"; }

# The site every probe and the exit-address check reaches through a tunnel.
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
            self.send_response(204)
            self.end_headers()
    def log_message(self, *a):
        pass
http.server.ThreadingHTTPServer(("127.0.0.1", 32010), H).serve_forever()
SITE

# One stand-in worker per listener: it owns the port, speaks SOCKS5, forwards to
# the site, and refuses when its mode file says so.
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
        c.recv(262)
        c.sendall(b"\x05\x00")
        h = c.recv(4)
        if h[3] == 1:
            c.recv(4)
        elif h[3] == 3:
            c.recv(c.recv(1)[0])
        else:
            c.recv(16)
        c.recv(2)
        if mode() == "fail":
            c.sendall(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00")
            c.close()
            return
        u = socket.create_connection(("127.0.0.1", 32010))
        c.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
        threading.Thread(target=pump, args=(u, c), daemon=True).start()
        pump(c, u)
    except Exception:
        pass
    try:
        c.close()
    except Exception:
        pass
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", PORT))
s.listen(32)
open("%s/worker.%d.ready" % (RIG, PORT), "w").write("1")
while True:
    conn, _ = s.accept()
    threading.Thread(target=serve, args=(conn,), daemon=True).start()
WPS

# The allocator keeps a port for a worker only while the identity recorded
# in the manifest is really alive: a row whose owner has died is released
# and the next pass allocates a different port - while the stand-in below
# keeps binding the one this test knows. Every identity swap therefore
# writes the same pid and start time into the manifest as into the worker
# directory, which is the product's own stability rule ("stable across
# restarts: Xray's configuration names this port") applied to the
# stand-in's restarts.
set_owner() { # worker port pid
	[ -f "$WR/port-manifest.tsv" ] || return 0
	awk -F'\t' -v OFS='\t' -v w="$1" -v p="$2" -v np="$3" -v ns="$(proc_start_id "$3")" \
		'$4 == w { $1 = p; $6 = np; $7 = ns } { print }' "$WR/port-manifest.tsv" \
		> "$WR/port-manifest.tsv.new" && mv -f "$WR/port-manifest.tsv.new" "$WR/port-manifest.tsv"
}

# start_worker WORKER PORT: the process the monitor sees as the worker,
# owning its listener and recorded with its own pid and start identity.
start_worker() {
	mkdir -p "$WR/$1"
	rm -f "$RIG/worker.$2.ready"
	python3 "$RIG/worker.py" "$RIG" "$2" >"$RIG/worker.$2.out" 2>&1 &
	_wp=$!
	echo "$_wp" > "$WR/$1/pid"
	proc_start_id "$_wp" > "$WR/$1/start"
	set_owner "$1" "$2" "$_wp"
	i=0
	while [ ! -f "$RIG/worker.$2.ready" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
	eval "WP_$(echo "$1" | tr - _)=$_wp"
	return 0
}

python3 "$RIG/site.py" "$RIG" >"$RIG/site.out" 2>&1 & SITE=$!
start_worker c-tor "$TOR"
start_worker c-psiphon "$PSI"
sleep 0.4
# shellcheck disable=SC2154 # assigned dynamically (eval) by the test helpers
trap 'kill $SITE $WP_c_tor $WP_c_psiphon 2>/dev/null' EXIT

# The manifest as `run` leaves it: each worker owns its own listener.
{
	printf '%s\t127.0.0.1\t%s\t%s\tc\t%s\t%s\t%s\trunning\n' \
		"$TOR" C_TOR_AETHER_OUTPUT c-tor "$WP_c_tor" "$(cat "$WR/c-tor/start")" "$(date +%s)"
	printf '%s\t127.0.0.1\t%s\t%s\tc\t%s\t%s\t%s\trunning\n' \
		"$PSI" C_PSIPHON_AETHER_OUTPUT c-psiphon "$WP_c_psiphon" "$(cat "$WR/c-psiphon/start")" "$(date +%s)"
} > "$WR/port-manifest.tsv"

J() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }
S() { "$P" status json > "$RIG/s.json" 2>"$RIG/s.err"; }
RS() { J "[r for r in d['routes'] if r['route']=='$1'][0]$2" < "$RIG/s.json"; }
tick() { "$P" tick >/dev/null 2>>"$RIG/tick.err" || true; }
st() { sed -n "s/^$2=//p" "$WR/routes/$1.state" 2>/dev/null | tail -1; }
alive() { kill -0 "$1" 2>/dev/null && echo alive || echo gone; }

echo "== a healthy but unused route"
tick; S
check "$(RS C_TOR_REVERSE_OUT "['state']")" TRAFFIC_VERIFIED 'a route that answers its probe is TRAFFIC_VERIFIED'
check "$(RS C_TOR_REVERSE_OUT "['eligible']")" 0 'and, with no core installed, is not admitted to any balancer'
check "$(RS C_TOR_REVERSE_OUT "['usage']")" HEALTHY_BUT_UNUSED 'carrying no user traffic is reported as unused, not as a fault'
check "$(RS C_TOR_REVERSE_OUT "['score']")" 100 'a route that answers every probe scores 100'
check "$(RS C_PSIPHON_REVERSE_OUT "['score']")" 100 'so does its sibling'
check "$(cat "$RIG/tick.err")" "" 'no error on stderr'
check "$(st C_TOR_REVERSE_OUT quarantined_until)" "" 'an idle route is not quarantined'
check "$(alive "$WP_c_tor")$(alive "$WP_c_psiphon")" alivealive 'an idle route is not restarted either'

echo "== health alone never buys the budget back: nobody admitted this route"
# A route that flaps - one healthy tick, then hung again - would restart
# forever if a single good probe handed the budget back, and a route the
# core refuses to hold carries nothing however well it probes. The budget
# is given back only for sustained health AND admission (BRK-001, P0-2).
# There is deliberately no core in this suite, so nothing is ever admitted
# here: the streak must not even start, and a clock far past the cooldown
# must not refill anything. The budget is seeded the way a run that has
# already spent three restarts leaves it, the route is proven healthy
# above, and only the injected monotonic clock moves - no real sleeps.
rig_set route_restart_max 5
rig_set route_restart_cooldown 60
BCLOCK="$(cut -d. -f1 /proc/uptime)"
printf 'restarts=3\nlast_restart=0\nhealthy_since=0\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"
ZGZ_MONO_NOW=$((BCLOCK + 500)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 3 'one healthy tick does not refill the budget'
check "$(st C_TOR_REVERSE_OUT healthy_since)" 0 'and no streak starts either: admission, not health, is what counts'
ZGZ_MONO_NOW=$((BCLOCK + 530)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 3 'half the window of health changes nothing'
ZGZ_MONO_NOW=$((BCLOCK + 99999)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 3 'a clock far past the cooldown still does not refill it (was: 0)'
check "$("$P" events | grep -c 'restart budget re-armed after 60s of continuous health')" 0 'and no re-arm is claimed for it (was: 1)'
printf 'restarts=0\nlast_restart=0\nhealthy_since=0\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"
unset ZGZ_MONO_NOW
rig_set route_restart_max 5
rig_set route_restart_cooldown 1800

echo "== the budget returns only after sustained health AND admission"
# The same arithmetic with a core behind it: while the stand-in core holds
# the route, health accumulates and the budget is given back; the moment
# admission is withdrawn the streak breaks and no amount of clock refills
# it. The core is the same `api lso|ado|rmo` stand-in
# test-profile-admission.sh uses (answered from tag and mode files, so the
# document shape the product parses is the real one), and it is removed at
# the end of this section so every check after it runs coreless again.
TAGS="$RIG/core-tags"; CMODE="$RIG/core-mode"
: > "$TAGS"; echo accept > "$CMODE"
export ZGZ_FAKE_XRAY_TAGS="$TAGS" ZGZ_FAKE_XRAY_MODE="$CMODE"
cat > "$RIG/core/xray" <<'FAKE'
#!/bin/sh
[ "$1" = api ] || exit 2
state="$ZGZ_FAKE_XRAY_TAGS"; modefile="$ZGZ_FAKE_XRAY_MODE"
[ -f "$state" ] || : > "$state"
mode() { cat "$modefile" 2>/dev/null || echo accept; }
case "$2" in
	lso)
		printf '{"outbounds": ['
		_first=1
		while IFS= read -r t; do
			[ -n "$t" ] || continue
			[ "$_first" = 1 ] || printf ','
			printf '{"tag": "%s"}' "$t"
			_first=0
		done < "$state"
		printf ']}\n'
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
		grep -Fxv "$5" "$state" > "$state.new" 2>/dev/null || true
		mv -f "$state.new" "$state"
		;;
	*) exit 2 ;;
esac
exit 0
FAKE
chmod +x "$RIG/core/xray"
printf '{"outbounds":[{"tag":"C_TOR_REVERSE_OUT"}]}\n' > "$WR/routes/C_TOR_REVERSE_OUT.outbound.json"
printf '{"outbounds":[{"tag":"C_PSIPHON_REVERSE_OUT"}]}\n' > "$WR/routes/C_PSIPHON_REVERSE_OUT.outbound.json"
rig_set route_restart_max 5
rig_set route_restart_cooldown 60
BCLOCK="$(cut -d. -f1 /proc/uptime)"
printf 'restarts=3\nlast_restart=0\nhealthy_since=0\nquarantined_until=0\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"
ZGZ_MONO_NOW=$((BCLOCK + 500)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" "$((BCLOCK + 500))" 'admitted and healthy: the streak starts'
check "$(st C_TOR_REVERSE_OUT restarts)" 3 'but one good tick still does not refill the budget'
ZGZ_MONO_NOW=$((BCLOCK + 530)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 3 'half the window of admission-backed health is not enough'
check "$(st C_TOR_REVERSE_OUT healthy_since)" "$((BCLOCK + 500))" 'and the streak is not reset while admission holds'
ZGZ_MONO_NOW=$((BCLOCK + 561)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 0 'a sustained period of admitted health does refill it'
check "$("$P" events | grep -c 'restart budget re-armed after 60s of continuous health')" 1 'and the re-arm says why'

# admission withdrawn: no streak starts and nothing refills, however long
# the clock moves and however healthy the worker still answers. Both
# levers move together - the core refuses new adds AND holds nothing - so
# "not admitted" is what the listing really says, not an artefact of one
# half of the stand-in.
echo reject > "$CMODE"; : > "$TAGS"
printf 'restarts=2\nlast_restart=0\nhealthy_since=0\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"
ZGZ_MONO_NOW=$((BCLOCK + 700)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" 0 'without admission no streak starts, however healthy the worker'
check "$(st C_TOR_REVERSE_OUT restarts)" 2 'and the budget stays spent'
ZGZ_MONO_NOW=$((BCLOCK + 99999)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 2 'a clock far past the cooldown still buys nothing (was: 0)'
check "$("$P" events | grep -c 'restart budget re-armed after 60s of continuous health')" 1 'and no second re-arm is claimed'

# admission lost in the middle of a streak breaks it at once, and the next
# streak begins on the tick that restored it - not where the old one left
# off, so the time before the loss buys nothing either
echo accept > "$CMODE"
printf 'restarts=2\nlast_restart=0\nhealthy_since=0\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"
ZGZ_MONO_NOW=$((BCLOCK + 1000)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" "$((BCLOCK + 1000))" 'a new streak starts with the admission'
echo reject > "$CMODE"; : > "$TAGS"
ZGZ_MONO_NOW=$((BCLOCK + 1010)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" 0 'admission lost mid-streak breaks it at once'
check "$(st C_TOR_REVERSE_OUT restarts)" 2 'without giving the budget back'
echo accept > "$CMODE"
ZGZ_MONO_NOW=$((BCLOCK + 5000)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" "$((BCLOCK + 5000))" 'the next streak starts now, not where the broken one left off'
check "$(st C_TOR_REVERSE_OUT restarts)" 2 'and the long gap before it bought nothing'

# quarantine is never a healthy state: no streak, no refill
printf 'restarts=1\nlast_restart=0\nhealthy_since=0\nquarantined_until=99999999999\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"
ZGZ_MONO_NOW=$((BCLOCK + 60000)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT state)" QUARANTINED 'a quarantined route is not a healthy one'
check "$(st C_TOR_REVERSE_OUT healthy_since)" 0 'and no streak is kept for it'
check "$(st C_TOR_REVERSE_OUT restarts)" 1 'nor is the budget refilled'
printf 'quarantined_until=0\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"

# a probe flap breaks continuity: the streak resumes only from the tick
# that answered again (the failure threshold is raised so one miss is
# degradation, not quarantine - quarantine is the case above)
rig_set route_fail_threshold 3
printf 'restarts=1\nlast_restart=0\nhealthy_since=0\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"
ZGZ_MONO_NOW=$((BCLOCK + 70000)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" "$((BCLOCK + 70000))" 'the streak starts on an admitted, answering tick'
mode "$TOR" fail
ZGZ_MONO_NOW=$((BCLOCK + 70010)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" 0 'a failed probe breaks it at once'
check "$(st C_TOR_REVERSE_OUT restarts)" 1 'without refilling anything'
mode "$TOR" ok
ZGZ_MONO_NOW=$((BCLOCK + 79999)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" "$((BCLOCK + 79999))" 'the next streak begins with the tick that answered again'
check "$(st C_TOR_REVERSE_OUT restarts)" 1 'the gap before it bought nothing'
rig_set route_fail_threshold 1

# a live pid that is no longer the worker (recycled) verifies nothing:
# the start identity decides, not the number
printf 'restarts=1\nlast_restart=0\nhealthy_since=0\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"
ZGZ_MONO_NOW=$((BCLOCK + 80000)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" "$((BCLOCK + 80000))" 'the streak starts while the recorded worker is the one listening'
sleep 60 & RECYCLED=$!
echo "$RECYCLED" > "$WR/c-tor/pid"
ZGZ_MONO_NOW=$((BCLOCK + 80010)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" 0 'a recycled pid verifies nothing and breaks the streak'
check "$(st C_TOR_REVERSE_OUT restarts)" 1 'and does not refill anything'
kill "$RECYCLED" 2>/dev/null || true
echo "$WP_c_tor" > "$WR/c-tor/pid"

# the listener belongs to somebody else: the worker being alive is not
# enough for a verified pass. The restart stamp is seeded at the tick's
# own time so the breaker's backoff - which would otherwise treat this
# foreign-owned listener as a hung worker and signal it - stays closed;
# what is under test here is verification, not repair.
printf 'restarts=1\nlast_restart=%s\nhealthy_since=0\nquarantined_until=0\n' "$((BCLOCK + 81000))" >> "$WR/routes/C_TOR_REVERSE_OUT.state"
ZGZ_MONO_NOW=$((BCLOCK + 81000)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" "$((BCLOCK + 81000))" 'the streak starts with the worker owning its port'
kill "$WP_c_tor" 2>/dev/null || true
sleep 60 & FOREIGN=$!
echo "$FOREIGN" > "$WR/c-tor/pid"
proc_start_id "$FOREIGN" > "$WR/c-tor/start"
set_owner c-tor "$TOR" "$FOREIGN"
python3 - "$TOR" "$RIG" <<'HOLD' &
import socket, sys, time
port, rig = int(sys.argv[1]), sys.argv[2]
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('127.0.0.1', port)); s.listen(8)
open(rig + '/holder.ready', 'w').write('1')
time.sleep(60)
HOLD
HOLDER=$!
i=0; while [ ! -f "$RIG/holder.ready" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
ZGZ_MONO_NOW=$((BCLOCK + 81010)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" 0 'a listener owned by somebody else verifies nothing'
check "$(st C_TOR_REVERSE_OUT restarts)" 1 'and does not refill anything'
kill "$HOLDER" 2>/dev/null || true
kill "$FOREIGN" 2>/dev/null || true
rm -f "$RIG/holder.ready"
sleep 0.3
start_worker c-tor "$TOR"

# a dead worker is procd's to restart: the budget is not spent on it
printf 'restarts=1\nlast_restart=0\nhealthy_since=0\nquarantined_until=0\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"
ZGZ_MONO_NOW=$((BCLOCK + 82000)); export ZGZ_MONO_NOW
tick
kill "$WP_c_tor" 2>/dev/null || true
ZGZ_MONO_NOW=$((BCLOCK + 82010)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 1 'a dead worker does not touch the restart budget'
check "$(alive "$WP_c_tor")" gone 'the worker really is gone'
start_worker c-tor "$TOR"

# a monotonic stamp from the future is a clock that moved backwards: the
# restart counters belong to another boot and are dropped, and a health
# streak stamped in the future is restarted now instead of believed
printf 'restarts=3\nlast_restart=%s\nhealthy_since=0\nquarantined_until=0\n' "$((BCLOCK + 500000))" >> "$WR/routes/C_TOR_REVERSE_OUT.state"
ZGZ_MONO_NOW=$BCLOCK; export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 0 'restart counters from another boot are dropped, not carried over'
check "$(st C_TOR_REVERSE_OUT last_restart)" 0 'the stamp goes with them'
printf 'restarts=2\nlast_restart=0\nhealthy_since=%s\nquarantined_until=0\n' "$((BCLOCK + 500000))" >> "$WR/routes/C_TOR_REVERSE_OUT.state"
ZGZ_MONO_NOW=$BCLOCK; export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT healthy_since)" "$BCLOCK" 'a streak stamped in the future is restarted now, not believed'
check "$(st C_TOR_REVERSE_OUT restarts)" 2 'and nothing is refilled by believing it'

printf 'restarts=0\nlast_restart=0\nhealthy_since=0\nquarantined_until=0\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"
unset ZGZ_MONO_NOW
rig_set route_restart_max 5
rig_set route_restart_cooldown 1800
rig_set route_fail_threshold 1
rm -f "$RIG/core/xray" "$TAGS" "$CMODE" \
	"$WR/routes/C_TOR_REVERSE_OUT.outbound.json" "$WR/routes/C_PSIPHON_REVERSE_OUT.outbound.json"
unset ZGZ_FAKE_XRAY_TAGS ZGZ_FAKE_XRAY_MODE

echo "== the exit address is measured, and a change is reported"
check "$(RS C_TOR_REVERSE_OUT "['egress_ip']")" 203.0.113.7 'the address the world sees is measured through the route'
printf '198.51.100.9\n' > "$RIG/egress.txt"
sleep 1.2
tick; S
check "$(RS C_TOR_REVERSE_OUT "['egress_ip']")" 198.51.100.9 'a new exit address is measured on the next tick'
check "$(RS C_TOR_REVERSE_OUT "['egress_prev']")" 203.0.113.7 'the previous address is kept, not overwritten'
check "$("$P" events | grep -c 'C_TOR_REVERSE_OUT egress address changed 203.0.113.7 -> 198.51.100.9')" 1 'the change is in the event log'
check "$(st C_TOR_REVERSE_OUT egress_changed_at | grep -c '^[0-9]')" 1 'the time of the change is recorded'

echo "== the measurement interval is honoured"
rig_set route_egress_secs 3600
printf '192.0.2.55\n' > "$RIG/egress.txt"
tick; S
check "$(RS C_TOR_REVERSE_OUT "['egress_ip']")" 198.51.100.9 'nothing is measured before the interval is due'
check "$("$P" events | grep -c 'C_TOR_REVERSE_OUT egress address changed')" 1 'and no change is invented'
rig_set route_egress_secs 1

echo "== a failing route loses its place, its sibling does not"
mode "$TOR" fail
tick; S
check "$(RS C_TOR_REVERSE_OUT "['eligible']")" 0 'a route that fails its probe leaves the balancer'
check "$(RS C_TOR_REVERSE_OUT "['state']")" QUARANTINED 'and is quarantined'
check "$(RS C_TOR_REVERSE_OUT "['score'] < 60")" True 'its score drops below a working route'
check "$(RS C_PSIPHON_REVERSE_OUT "['eligible']")" 0 'the sibling, having no core to be held by either, is not admitted'
check "$(RS C_PSIPHON_REVERSE_OUT "['score']")" 100 'and its score'
check "$(alive "$WP_c_psiphon")" alive 'the healthy sibling process was never touched'
mode "$TOR" ok

echo "== a spent restart budget is not given back by the clock alone"
# This section used to assert the opposite: that a spent budget was refilled
# as soon as the cooldown had passed, whatever the route was doing, and that
# the worker was then killed again. That is the defect (BRK-001) - a hung
# worker would spend its budget, wait out the cooldown, have it refilled, be
# killed, and do it again for as long as it stayed hung, which is the loop
# the budget exists to stop. The original expectations are kept beside each
# assertion as the regression reference they were: the budget was 0 after
# the clock moved, an "re-armed after 6s" event existed, and the worker was
# restarted again after the backoff. None of that happens now.
rig_set route_restart_max 1
rig_set route_restart_cooldown 6
rig_set route_quarantine_secs 10
# The breaker reads a monotonic clock through mono_now(), and that clock is
# injected: the window is moved rather than slept through, so this is a test
# of the arithmetic instead of of how long a second takes. The base is the
# machine's real uptime, so a timestamp written by an earlier section still
# belongs to this boot and only the window itself is under test.
CLOCK="$(cut -d. -f1 /proc/uptime)"
export ZGZ_MONO_NOW="$CLOCK"
mode "$TOR" fail
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 1 'a hung worker is restarted once'
check "$(alive "$WP_c_tor")" gone 'the restart really ended the process'
# procd would start it again; the test does that by hand.
start_worker c-tor "$TOR"
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 1 'a spent budget stops the restarts'
ZGZ_MONO_NOW=$((CLOCK + 7)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 1 'a clock past the cooldown does not refill the budget (was: 0)'
check "$("$P" events | grep -c 'restart budget re-armed after 6s')" 0 'and no re-arm is claimed for it (was: 1)'
check "$(alive "$WP_c_tor")" alive 're-arming on the clock alone used to be what killed it next'
ZGZ_MONO_NOW=$((CLOCK + 18)); export ZGZ_MONO_NOW
tick
check "$(st C_TOR_REVERSE_OUT restarts)" 1 'the backoff window does not refill it either'
check "$(alive "$WP_c_tor")" alive 'so the hung worker is left alone, not restarted again'
mode "$TOR" ok
# Quarantine is wall-clock and only the monotonic clock moved here, so the
# fixture is put back the way the old sleeps used to let it expire - and
# enough passes run to rebuild the probe window from answered probes alone.
# The next section snapshots the routes as they are judged (state AND
# score) and must compare them against something the loop reproduces: the
# failed probes this section just recorded are still in the rolling window,
# and watching them slide out mid-loop would move the score without any
# setting having anything to do with it. Twenty passes replace the whole
# window, so the snapshot and every loop pass see the same samples.
printf 'quarantined_until=0\n' >> "$WR/routes/C_TOR_REVERSE_OUT.state"
_i=0
while [ "$_i" -lt 20 ]; do tick; _i=$((_i + 1)); done

echo "== a setting that is not a number"
# A save through the page is validated, but a value can arrive from an older
# configuration, a restored backup, or a hand edit of UCI. Such a value must
# fall back to its documented default, be reported, and change nothing about
# how routes are judged. Before this, comparing it with -gt was an error in
# ash: every tick printed "Illegal number" on stderr and the guard the setting
# belonged to quietly switched itself off.
S; _before="$(J "[ (r['route'], r['state'], r['score']) for r in d['routes']]" < "$RIG/s.json")"
: > "$RIG/tick.err"
for bad in route_max_latency_ms route_fail_threshold route_min_samples route_stall_secs \
	route_recover_threshold route_quarantine_secs route_probe_timeout route_health_interval; do
	# Whatever the suite had there is put back: the rest of the run depends on it.
	_keep="$(sed -n "s/^$bad=//p" "$RIG/uci.conf" | tail -1)"
	rig_set "$bad" '400ms'
	tick
	if [ -s "$RIG/tick.err" ]; then bad "a malformed $bad wrote [$(head -1 "$RIG/tick.err")] to stderr"; else ok "a malformed $bad is not an error on every tick"; fi
	if [ -n "$_keep" ]; then rig_set "$bad" "$_keep"; else rig_unset "$bad"; fi
done
S
check "$(J "[ (r['route'], r['state'], r['score']) for r in d['routes']]" < "$RIG/s.json")" "$_before" 'the routes are judged exactly as before'
check "$(J "[i['option'] for i in d['settings_ignored']]" < "$RIG/s.json")" '[]' 'and nothing stays reported once the values are gone'
rig_set route_max_latency_ms '400ms'
_ev0="$(wc -l < "$RIG/run/workers/events.log")"
tick; tick; S
check "$(J "[i['option'] for i in d['settings_ignored']]" < "$RIG/s.json")" "['route_max_latency_ms']" 'a setting that is still bad is reported, not hidden'
check "$(J "d['settings_ignored'][0]['using']" < "$RIG/s.json")" 0 'with the value actually in force'
check "$("$P" status | grep -c 'ignored setting: route_max_latency_ms=400ms is not a usable number - using 0')" 1 'and the plain status says so in words'
check "$(tail -n "+$((_ev0 + 1))" "$RIG/run/workers/events.log" | grep -c 'route_max_latency_ms=400ms is not a usable number')" 1 'the log mentions it once, not once per tick'
check "$(cat "$RIG/tick.err")" "" 'and never on stderr'
rig_unset route_max_latency_ms
: > "$RIG/tick.err"
tick; S
check "$(J "[i['option'] for i in d['settings_ignored']]" < "$RIG/s.json")" '[]' 'fixing the setting clears the report at the next pass'
check "$(cat "$RIG/tick.err")" "" 'with a clean stderr'

echo "== a failing probe below the threshold says why"
# The report has to answer "why is this route carrying nothing?" on its own.
# A route that misses one probe is out of balancing but not yet quarantined,
# and it must say how close it is to being pulled - without a quarantine it
# does not need and without a restart.
rig_set route_fail_threshold 3
mode "$PSI" fail
tick; S
check "$(RS C_PSIPHON_REVERSE_OUT "['state']")" DEGRADED 'one failed probe below the threshold is degraded'
check "$(RS C_PSIPHON_REVERSE_OUT "['eligible']")" 0 'and it is out of balancing meanwhile'
check "$(RS C_PSIPHON_REVERSE_OUT "['reason']")" 'probe failed 1 of 3; out of balancing until it answers' 'the reason counts the misses'
check "$(st C_PSIPHON_REVERSE_OUT quarantined_until)" "" 'no quarantine is started for it'
check "$(alive "$WP_c_psiphon")" alive 'and its worker is left alone'
mode "$PSI" ok
tick; S
check "$(RS C_PSIPHON_REVERSE_OUT "['state']")" TRAFFIC_VERIFIED 'one good probe puts it straight back'
rig_set route_fail_threshold 1

echo "== a state file with junk in it"
# The state file is written by this monitor, but it also survives an upgrade, a
# restored backup and a hand edit, and a power cut can leave it half written. A
# word where a number belongs must not become an error on every tick, and must
# not decide anything: the probe is what judges the route.
S
check "$(RS C_PSIPHON_REVERSE_OUT "['state']")" TRAFFIC_VERIFIED 'the route is healthy before its state file is touched'
printf 'fails=abc\noks=xyz\nquarantined_until=soon\nbytes=notanumber\nrestarts=nope\nprogress_at=0\n' \
	>> "$WR/routes/C_PSIPHON_REVERSE_OUT.state"
: > "$RIG/tick.err"
tick; S
check "$(cat "$RIG/tick.err")" "" 'junk in a state file is not an error on every tick'
check "$(RS C_PSIPHON_REVERSE_OUT "['state']")" TRAFFIC_VERIFIED 'the route is still judged on its probe'
check "$(RS C_PSIPHON_REVERSE_OUT "['eligible']")" 0 'and is not admitted - there is no core here to hold it'
check "$(st C_PSIPHON_REVERSE_OUT fails)" 0 'the junk counter is replaced by what the probe measured'
check "$(st C_PSIPHON_REVERSE_OUT quarantined_until)" 0 'and no quarantine is invented from it'
: > "$RIG/tick.err"
tick
check "$(cat "$RIG/tick.err")" "" 'and the next tick is quiet too'

echo "== decimal padding and integer overflow in persisted state"
printf 'oks=0008\nfails=0009\nquarantined_until=999999999999999999999999\n' \
	>> "$WR/routes/C_PSIPHON_REVERSE_OUT.state"
: > "$RIG/tick.err"
tick; S
check "$(cat "$RIG/tick.err")" "" 'padded or oversized counters do not abort a tick'
check "$(st C_PSIPHON_REVERSE_OUT oks)" 9 'a padded success counter increments as decimal'
check "$(st C_PSIPHON_REVERSE_OUT quarantined_until)" 0 'an overflowing quarantine timestamp is repaired'
check "$(RS C_PSIPHON_REVERSE_OUT "['state']")" TRAFFIC_VERIFIED 'overflow does not quarantine a verified route'
check "$(RS C_PSIPHON_REVERSE_OUT "['eligible']")" 0 'and it is unadmitted only for want of a core, not for overflow'
check "$(alive "$WP_c_psiphon")" alive 'numeric state repair does not restart the worker'

echo "== the main switch is authoritative"
rig_set enabled 0
check "$("$P" tick 2>&1)" 'Main switch is off - not monitoring' 'with the main switch off the monitor does nothing'
rig_set enabled 1

rig_report
