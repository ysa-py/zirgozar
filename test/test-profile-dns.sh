#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# DNS through the profile routes, against a real Xray and the configuration
# zgz-mkconfig really generates for Profile C (dual-reverse). Each route is a
# local SOCKS5 server that answers DNS for itself with an address of its own,
# so the test can say which route a lookup went through. Covers: UDP and TCP
# on the local resolver port, IPv4 and IPv6, failure of one route while the
# other is untouched, recovery, and the fail-closed state when no route is up
# (the lookup must be refused, never answered another way).
# Needs RIG_XRAY; without one it says so and passes nothing.

. "$(dirname "$0")/rig.sh"
rig_setup
XRAY="${RIG_XRAY:-$(command -v xray 2>/dev/null)}"
if [ -z "$XRAY" ] || [ ! -x "$XRAY" ]; then echo "  skip - no xray binary (set RIG_XRAY)"; exit 0; fi
command -v python3 >/dev/null 2>&1 || { echo "  skip - no python3"; exit 0; }
. "$ZGZ_LIB/zgz-common.sh"

printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
printf '{"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":10808}]}}\n' > "$ZGZ_ETC/best.json"
printf 'protocol=aether\nhost=auto\nport=443\n' > "$ZGZ_ETC/best.meta"
rig_set enabled 1; rig_set aether_profile c; rig_set profile_c_mode dual-reverse; rig_set route_mode auto
"$ZGZ_LIB/zgz-mkconfig" nogeo > "$RIG/gen.json" 2> "$RIG/gen.err" || { bad "no configuration: $(cat "$RIG/gen.err")"; rig_report; exit 1; }

PYOUT="$RIG/py.out"
XRAY="$XRAY" GEN="$RIG/gen.json" WORK="$RIG" python3 - > "$PYOUT" 2>&1 <<'PY'
import json, os, socket, struct, subprocess, threading, time, http.server

XRAY, GEN, WORK = os.environ['XRAY'], os.environ['GEN'], os.environ['WORK']
DNSPORT = 21053
cfg = json.load(open(GEN))
def port_of(s):
    # Flat endpoint first (what zgz-mkconfig writes since Xray 26.12.22),
    # nested `servers[0]` kept for configs that still carry the old shape.
    return s['port'] if 'port' in s else s['servers'][0]['port']


ports = {o['tag']: port_of(o['settings']) for o in cfg['outbounds'] if o['tag'].endswith('_REVERSE_OUT')}
ANSWER = {'C_TOR_REVERSE_OUT': '192.0.2.10', 'C_PSIPHON_REVERSE_OUT': '192.0.2.20'}

# --- a local web server for the observatory probe
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self): self.send_response(204); self.end_headers()
    def log_message(self, *a): pass
web = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H); wport = web.server_address[1]
threading.Thread(target=web.serve_forever, daemon=True).start()

# --- a SOCKS5 route: DNS (port 53) is answered here with the route's own address
def dns_reply(q, ip):
    qid = q[:2]; i = 12
    while q[i]: i += q[i] + 1
    qend = i + 5; qtype = struct.unpack('>H', q[i+1:i+3])[0]
    ans = b''
    cnt = 0
    if qtype == 1:
        ans = b'\xc0\x0c' + struct.pack('>HHIH', 1, 1, 30, 4) + socket.inet_aton(ip); cnt = 1
    return qid + struct.pack('>HHHHH', 0x8180, 1, cnt, 0, 0) + q[12:qend] + ans

class Route:
    def __init__(s, tag): s.tag, s.port, s.srv, s.hits, s.up = tag, ports[tag], None, 0, False
    def start(s):
        sk = socket.socket(); sk.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sk.bind(('127.0.0.1', s.port)); sk.listen(32); s.srv = sk; s.up = True
        threading.Thread(target=s.loop, daemon=True).start()
    def stop(s):
        s.up = False
        try: s.srv.close()
        except Exception: pass
    def loop(s):
        while s.up:
            try: c, _ = s.srv.accept()
            except Exception: return
            threading.Thread(target=s.serve, args=(c,), daemon=True).start()
    def serve(s, c):
        try:
            c.recv(262); c.sendall(b'\x05\x00')
            h = c.recv(4); atyp = h[3]
            if atyp == 1: host = socket.inet_ntoa(c.recv(4))
            elif atyp == 3: host = c.recv(c.recv(1)[0]).decode()
            else: host = socket.inet_ntop(socket.AF_INET6, c.recv(16))
            port = struct.unpack('>H', c.recv(2))[0]
            c.sendall(b'\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00')
            if port == 53:
                s.hits += 1
                while True:
                    l = c.recv(2)
                    if len(l) < 2: return
                    q = c.recv(struct.unpack('>H', l)[0]); r = dns_reply(q, ANSWER[s.tag])
                    c.sendall(struct.pack('>H', len(r)) + r)
            else:
                u = socket.create_connection(('127.0.0.1', wport))
                def pump(a, b):
                    try:
                        while True:
                            d = a.recv(4096)
                            if not d: break
                            b.sendall(d)
                    except Exception: pass
                    try: b.shutdown(socket.SHUT_WR)
                    except Exception: pass
                threading.Thread(target=pump, args=(u, c), daemon=True).start(); pump(c, u)
        except Exception: pass
        finally:
            try: c.close()
            except Exception: pass

routes = {t: Route(t) for t in ports}

# --- the generated configuration, without the parts that need root (TPROXY)
cfg['inbounds'] = [i for i in cfg['inbounds'] if i['tag'] not in ('tproxy-in', 'poison-in', 'poison-redir', 'redir-in')]
for i in cfg['inbounds']:
    i['listen'] = '127.0.0.1'
    i['port'] = {'dns-in': DNSPORT, 'api-in': 21853}.get(i['tag'], i['port'] + 20000)
for o in cfg['outbounds']:
    o.get('streamSettings', {}).get('sockopt', {}).pop('mark', None)
cfg['log'] = {'loglevel': 'info'}
cfg['observatory']['probeUrl'] = 'http://example.invalid/generate_204'
cfg['observatory']['probeInterval'] = '1s'
json.dump(cfg, open(WORK + '/dns-live.json', 'w'))

def q(name, qtype=1, tcp=False, timeout=4):
    m = struct.pack('>HHHHHH', 0x1234, 0x0100, 1, 0, 0, 0) + b''.join(bytes([len(x)]) + x.encode() for x in name.split('.')) + b'\0' + struct.pack('>HH', qtype, 1)
    try:
        if tcp:
            s = socket.create_connection(('127.0.0.1', DNSPORT), timeout=timeout); s.sendall(struct.pack('>H', len(m)) + m)
            d = s.recv(512)[2:]
        else:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(timeout); s.sendto(m, ('127.0.0.1', DNSPORT)); d, _ = s.recvfrom(512)
        an = struct.unpack('>H', d[6:8])[0]
        ip = socket.inet_ntoa(d[-4:]) if an and qtype == 1 else None
        return {'rcode': d[3] & 15, 'answers': an, 'ip': ip}
    except Exception as e:
        return {'error': type(e).__name__}

def say(k, v): print('%s=%s' % (k, v), flush=True)

def wait_ip(want, tcp=False, tries=12):
    for n in range(tries):
        r = q('r%d.example.com' % n + str(time.time()).replace('.', ''), 1, tcp)
        if r.get('ip') in want: return r
        time.sleep(1)
    return r

for r in routes.values(): r.start()
px = subprocess.Popen([XRAY, 'run', '-config', WORK + '/dns-live.json'], stdout=open(WORK + '/dns-live.log', 'w'), stderr=subprocess.STDOUT)
time.sleep(2.5)
both = set(ANSWER.values())
try:
    # the observatory probe URL is unresolvable by design (no direct DNS): point it at the local web server through the route
    r = wait_ip(both); say('udp_ok', r.get('ip') in both)
    r = wait_ip(both, tcp=True); say('tcp_ok', r.get('ip') in both)
    r = q('v6.example.com', 28); say('aaaa', 'rcode=%s answers=%s' % (r.get('rcode'), r.get('answers')))

    # failure isolation: C-TOR dies, C-PSIPHON must answer everything
    routes["C_TOR_REVERSE_OUT"].stop(); time.sleep(3)
    seen = set()
    for n in range(10):
        r = q('f%d.example.com' % n); seen.add(r.get('ip'))
    say('isolated', seen == {ANSWER['C_PSIPHON_REVERSE_OUT']})
    say('isolated_seen', sorted(str(x) for x in seen))
    r = q('t.example.com', 1, True); say('tcp_isolated', r.get('ip') == ANSWER['C_PSIPHON_REVERSE_OUT'])

    # recovery: C-TOR returns, and answers again without anything being restarted
    routes['C_TOR_REVERSE_OUT'] = Route('C_TOR_REVERSE_OUT'); routes['C_TOR_REVERSE_OUT'].start()
    got = set()
    # Re-admission waits for Xray's observatory to probe the returned route
    # again; a loaded CI runner needs well over 40 s for that once in a while.
    # The loop leaves at the first answer, so a healthy run costs nothing.
    for n in range(90):
        got.add(q('c%d.example.com' % n).get('ip'))
        if ANSWER['C_TOR_REVERSE_OUT'] in got: break
        time.sleep(1)
    say('recovered', ANSWER['C_TOR_REVERSE_OUT'] in got)
    say('xray_alive', px.poll() is None)

    # nothing is up: the lookup must not be answered by any other way
    for r in routes.values(): r.stop()
    time.sleep(2)
    res = [q('x%d.example.com' % n, 1, n % 2 == 1, timeout=3) for n in range(4)]
    say('closed_no_answer', all(not r.get('answers') for r in res))
finally:
    px.terminate(); px.wait(); web.shutdown()
PY

val() { sed -n "s/^$1=//p" "$PYOUT" | tail -1; }
if ! grep -q '^udp_ok=' "$PYOUT"; then bad "the DNS harness did not run: $(tail -5 "$PYOUT")"; rig_report; exit 1; fi
check "$(val udp_ok)" True 'UDP DNS on the local resolver port is answered through a route'
check "$(val tcp_ok)" True 'TCP DNS on the local resolver port is answered through a route'
case "$(val aaaa)" in 'rcode=0 answers=0') ok 'AAAA: protected resolver is IPv4-only by policy, answered as empty NOERROR (not a direct answer)' ;; *) bad "AAAA answered unexpectedly: $(val aaaa)" ;; esac
check "$(val isolated)" True "a failed C-TOR leaves every lookup answered by C-PSIPHON only ($(val isolated_seen))"
check "$(val tcp_isolated)" True 'TCP DNS also follows the surviving route'
check "$(val recovered)" True 'C-TOR re-enters the balancer by itself and answers again'
check "$(val xray_alive)" True 'the core stayed up through the failure and the recovery'
check "$(val closed_no_answer)" True 'with no route up no lookup is answered at all (fail-closed, never direct)'
# Every DNS lookup the core made on behalf of the resolver went to a route or to the blackhole.
if grep -E 'from DNS accepted .*\[(dns-remote|zgz-routes) -> direct\]' "$RIG/dns-live.log" >/dev/null 2>&1; then bad 'a resolver lookup left through the direct outbound'; else ok 'no resolver lookup left through the direct outbound'; fi
if grep -q 'zgz-routes -> block' "$RIG/dns-live.log"; then ok 'with no route up the lookup went to the blackhole (observed in the core log)'; else bad 'no blackholed lookup observed while every route was down'; fi
rig_report
