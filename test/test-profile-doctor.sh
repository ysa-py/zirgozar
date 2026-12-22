#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# `zgz-profile doctor` against real stand-in workers: one SOCKS5 listener
# per worker port (main output and reverse carrier), owned by processes
# recorded in the manifest the way `zgz-profile run` leaves it. Doctor has
# to tell the stages apart with a stable code each:
#
#   mark      the core outbound recorded for the route dials the manifest
#             port with the bypass mark ([E_MARK_ROUTE] when it does not)
#   exit      the route listener answers a real request ([E_TUNNEL_DOWN]
#             for a reverse worker's main output)
#   dns       DNS through the route answers ([E_DNS_LOOP] when it does not)
#   worker    the recorded process is alive ([E_WORKER_DEAD])
#   bind      the listener is bound and ours ([E_BIND])
#   leak      a released manifest port is still bound ([E_TEARDOWN_LEAK])
#
# The TLS stage stays "unknown" here: the probe URL is plain HTTP, so no
# HTTPS/ALPN measurement is configured and the route reads degraded, not
# failed. These stand-ins prove doctor's staging, not a real tunnel.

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
rig_set route_dns_verify_url http://127.0.0.1:32010/dns-query

# Prepare allocates the ports a real run would use, carrier included.
"$P" prepare c-tor >/dev/null
"$P" prepare c-psiphon >/dev/null
WR="$ZGZ_RUN/workers"; mkdir -p "$WR"
MAN="$WR/port-manifest.tsv"
TOR="$(awk -F'\t' '$3 == "C_TOR_AETHER_OUTPUT" { print $1; exit }' "$MAN")"
TORC="$(awk -F'\t' '$3 == "C_TOR_REVERSE_INTERNAL" { print $1; exit }' "$MAN")"
PSI="$(awk -F'\t' '$3 == "C_PSIPHON_AETHER_OUTPUT" { print $1; exit }' "$MAN")"
PSIC="$(awk -F'\t' '$3 == "C_PSIPHON_REVERSE_INTERNAL" { print $1; exit }' "$MAN")"
for p in "$TOR" "$TORC" "$PSI" "$PSIC"; do printf 'ok\n' > "$RIG/mode.$p"; done
mode() { printf '%s\n' "$2" > "$RIG/mode.$1"; }

cat > "$RIG/site.py" <<'SITE'
import sys, http.server
RIG = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/dns-query"):
            body = b'{"Status":0,"Answer":[{"name":"example.com","type":1,"TTL":60,"data":"93.184.216.34"}]}'
            self.send_response(200)
            self.send_header("Content-Type", "application/dns-json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path.startswith("/ip"):
            body = b"203.0.113.7\n"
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

python3 "$RIG/site.py" "$RIG" >"$RIG/site.out" 2>&1 & SITE=$!
CARRIERS=""
start_listener() { # port
	rm -f "$RIG/worker.$1.ready"
	python3 "$RIG/worker.py" "$RIG" "$1" >"$RIG/worker.$1.out" 2>&1 &
	_lp=$!
	i=0
	while [ ! -f "$RIG/worker.$1.ready" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
	echo "$_lp"
}
# The worker process doctor sees: it owns the main listener, and the
# manifest records it for every port of that worker, as `run` does.
start_worker() { # worker port carrierport
	mkdir -p "$WR/$1"
	_wp="$(start_listener "$2")"
	echo "$_wp" > "$WR/$1/pid"
	proc_start_id "$_wp" > "$WR/$1/start"
	date +%s > "$WR/$1/started"
	_cp="$(start_listener "$3")"
	CARRIERS="$CARRIERS $_cp"
	eval "WP_$(echo "$1" | tr - _)=$_wp"
	eval "CP_$(echo "$1" | tr - _)=$_cp"
}
start_worker c-tor "$TOR" "$TORC"
start_worker c-psiphon "$PSI" "$PSIC"
sleep 0.4
# shellcheck disable=SC2154 # assigned dynamically (eval) by the helpers above
trap 'kill $SITE $WP_c_tor $WP_c_psiphon $CARRIERS $DUMMY 2>/dev/null' EXIT

# The manifest as `run` leaves it: the recorded worker owns every port.
awk -F'\t' -v w1=c-tor -v p1="$WP_c_tor" -v s1="$(cat "$WR/c-tor/start")" \
	-v w2=c-psiphon -v p2="$WP_c_psiphon" -v s2="$(cat "$WR/c-psiphon/start")" \
	'BEGIN { OFS = "\t" } NF {
		if ($4 == w1) { $6 = p1; $7 = s1; $9 = "running" }
		if ($4 == w2) { $6 = p2; $7 = s2; $9 = "running" }
		print }' "$MAN" > "$MAN.new" && mv -f "$MAN.new" "$MAN"

mkdir -p "$WR/routes"
outbound() { # tag port -> the file zgz-mkconfig writes for a route
	printf '{"outbounds":[{"tag":"%s","protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":%s}]},"streamSettings":{"sockopt":{"mark":255}}}]}\n' \
		"$1" "$2" > "$WR/routes/$1.outbound.json"
}
outbound C_TOR_REVERSE_OUT "$TOR"
outbound C_PSIPHON_REVERSE_OUT "$TOR"

J() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }
RS() { J "[r for r in d['routes'] if r['route']=='$1'][0]$2" < "$RIG/doc.json"; }
CHK() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=[x for x in d["routes"] if x["route"]==sys.argv[2]][0]; c=[x for x in r["checks"] if x["stage"]==sys.argv[3]][0]; print(c[sys.argv[4]])' "$RIG/doc.json" "$1" "$2" "$3"; }
doc() { "$P" doctor json > "$RIG/doc.json" 2> "$RIG/doc.err"; echo $? > "$RIG/doc.rc"; }

echo "== a wrong core outbound is named, per route"
doc
check "$(cat "$RIG/doc.rc")" 1 'doctor exits 1 when a stage failed'
check "$(cat "$RIG/doc.err")" '' 'and writes nothing to stderr'
check "$(J "d['overall']" < "$RIG/doc.json")" failed 'overall is failed'
check "$(CHK C_TOR_REVERSE_OUT mark status)" ok 'the correct outbound passes the mark stage'
check "$(CHK C_TOR_REVERSE_OUT exit status)" ok 'and its route answers'
check "$(CHK C_TOR_REVERSE_OUT dns status)" ok 'and DNS through it answers'
check "$(CHK C_PSIPHON_REVERSE_OUT mark status)" failed 'a wrong port in the psiphon outbound fails its mark stage'
check "$(CHK C_PSIPHON_REVERSE_OUT mark code)" E_MARK_ROUTE 'with the mark-route code'
check "$(CHK C_PSIPHON_REVERSE_OUT exit status)" ok 'while the route itself still answers, which is how the stages stay apart'
"$P" doctor > "$RIG/doc.txt" 2>/dev/null; _rc=$?
check "$_rc" 1 'the human form also exits 1'
check "$(grep -c 'E_MARK_ROUTE' "$RIG/doc.txt")" 1 'and names the code once'

echo "== fixed outbound: degraded only by the unmeasured TLS stage"
outbound C_PSIPHON_REVERSE_OUT "$PSI"
doc
check "$(cat "$RIG/doc.rc")" 0 'doctor exits 0 when nothing failed'
check "$(J "d['overall']" < "$RIG/doc.json")" degraded 'overall is degraded (TLS not measured over plain HTTP)'
check "$(CHK C_PSIPHON_REVERSE_OUT mark status)" ok 'the mark stage passes once the outbound matches the manifest'
check "$(CHK C_PSIPHON_REVERSE_OUT tls status)" unknown 'the TLS stage says unknown rather than inventing an ALPN'
check "$(J "d['leaks']" < "$RIG/doc.json")" '' 'and no listener is reported leaked'

echo "== a route listener that refuses is the exit stage"
mode "$PSI" fail
doc
check "$(cat "$RIG/doc.rc")" 1 'doctor exits 1'
check "$(CHK C_PSIPHON_REVERSE_OUT exit status)" failed 'the psiphon exit stage fails'
check "$(CHK C_PSIPHON_REVERSE_OUT exit code)" E_TUNNEL_DOWN 'a reverse main output reports as the tunnel stage'
check "$(CHK C_PSIPHON_REVERSE_OUT dns status)" blocked 'and DNS below it is blocked, not failed on its own'
check "$(RS C_TOR_REVERSE_OUT "['verdict']")" degraded 'the sibling is untouched'
mode "$PSI" ok

echo "== a dead worker owns nothing: worker and bind stages fail"
kill "$WP_c_psiphon" 2>/dev/null
i=0
while port_in_use "$PSI" && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
doc
check "$(cat "$RIG/doc.rc")" 1 'doctor exits 1'
check "$(CHK C_PSIPHON_REVERSE_OUT worker status)" failed 'the worker stage fails'
check "$(CHK C_PSIPHON_REVERSE_OUT worker code)" E_WORKER_DEAD 'with the worker-dead code'
check "$(CHK C_PSIPHON_REVERSE_OUT bind status)" failed 'the bind stage fails when nothing listens'
check "$(CHK C_PSIPHON_REVERSE_OUT bind code)" E_BIND 'the bind stage reports the missing listener'
check "$(CHK C_PSIPHON_REVERSE_OUT carrier status)" blocked 'stages below a dead worker are blocked'
check "$(RS C_PSIPHON_REVERSE_OUT "['verdict']")" failed 'the route verdict is failed'

echo "== a released port still bound is a teardown leak"
python3 -m http.server "$PSI" --bind 127.0.0.1 >"$RIG/dummy.out" 2>&1 & DUMMY=$!
i=0
while [ "$(port_owner_pid "$PSI" 2>/dev/null)" != "$DUMMY" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
check "$(port_owner_pid "$PSI" 2>/dev/null)" "$DUMMY" 'the dummy listener really holds the dead worker port'
doc
check "$(J "'$PSI:c-psiphon' in d['leaks']" < "$RIG/doc.json")" True 'the dead worker port still bound is reported as leaked'
"$P" doctor > "$RIG/doc.txt" 2>/dev/null
check "$(grep -c 'E_TEARDOWN_LEAK' "$RIG/doc.txt")" 1 'and the human form names the leak code'
kill "$DUMMY" 2>/dev/null; DUMMY=""

echo "== no profile selected"
rig_set aether_profile ''
"$P" doctor json > "$RIG/doc.json" 2> "$RIG/doc.err"; _rc=$?
check "$_rc" 0 'doctor exits 0 with no profile'
check "$(J "d['overall']" < "$RIG/doc.json")" no_profile 'and reports no_profile in JSON'
check "$("$P" doctor)" 'doctor: no profile is enabled (legacy single-instance mode)' 'and says so in words'
rig_set aether_profile c

echo "== the diag harness over the same rig"
# The psiphon main worker is dead in this rig; diag must say so in both
# forms and exit 1, while the tor sibling stays degraded, not failed.
"$RIG_SRC/scripts/diag_psiphon_tor.sh" --quick --json "$RIG/diag.json" > "$RIG/diag.txt" 2> "$RIG/diag.err"; _rc=$?
check "$_rc" 1 'diag exits 1 when a stage failed'
check "$(cat "$RIG/diag.err")" '' 'and writes nothing to stderr'
check "$(grep -c 'C_PSIPHON_REVERSE_OUT' "$RIG/diag.txt")" 1 'and names the dead route in the human summary'
check "$(J "d['overall']" < "$RIG/diag.json")" failed 'the JSON overall is failed'
check "$(J "[r for r in d['routes'] if r['route']=='C_PSIPHON_REVERSE_OUT'][0]['verdict']" < "$RIG/diag.json")" failed 'the psiphon verdict is failed in JSON'
check "$(J "[r for r in d['routes'] if r['route']=='C_TOR_REVERSE_OUT'][0]['verdict']" < "$RIG/diag.json")" degraded 'the tor verdict stays degraded in JSON'
check "$(J "'E_WORKER_DEAD' in d['errors']" < "$RIG/diag.json")" True 'the JSON errors carry the worker code'
check "$(J "'E_BIND' in d['errors']" < "$RIG/diag.json")" True 'and the bind code'
check "$(J "[r for r in d['routes'] if r['route']=='C_TOR_REVERSE_OUT'][0]['bind']" < "$RIG/diag.json")" listening 'the independent bind audit sees the tor listener'
check "$(J "[r for r in d['routes'] if r['route']=='C_TOR_REVERSE_OUT'][0]['mark']" < "$RIG/diag.json")" ok 'the independent mark audit passes tor'
check "$(J "[r for r in d['workers'] if r['worker']=='c-psiphon'][0]['psiphon']" < "$RIG/diag.json")" reverse 'the plan is in the JSON (c-psiphon carries psiphon reverse)'

rig_report
