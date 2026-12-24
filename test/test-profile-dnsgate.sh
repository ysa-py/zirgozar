#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# Fast failure of DNS when no route is verified. Real Xray (the configuration
# zgz-mkconfig generates for Profile C dual-reverse), a real dnsmasq started on
# the configuration zgz-dns-local generates, and the real `zgz-profile
# dns-gate` / `monitor`. Each route is a local SOCKS5 stand-in that answers DNS
# with an address of its own.
#
# The defect: with every route out of the balancer the core's fallback is
# "block", the core never answers, and the resolver in front of it - whose only
# upstream is the core - leaves clients waiting. The test first proves the
# silence (so the fix is measured against a real problem), then that the gate
# turns it into an immediate REFUSED for A, AAAA, UDP and TCP, that nothing was
# forwarded anywhere else, that the resolver was neither restarted nor given a
# second upstream, that a healthy route is undisturbed, that a pin is honoured,
# that recovery reopens it, and that under fail-fast nothing but a verified
# pass ever opens it: the monitor's own start, its signals and its shutdown
# close it, a stale registry or an unreadable core answer never reopens it,
# and route_dns_failfast=0 remains the one documented way to keep it open.
# Needs RIG_XRAY and dnsmasq (RIG_DNSMASQ); says so and passes nothing otherwise.

. "$(dirname "$0")/rig.sh"
rig_setup
XRAY="${RIG_XRAY:-$(command -v xray 2>/dev/null)}"
DNSMASQ="${RIG_DNSMASQ:-$(command -v dnsmasq 2>/dev/null)}"
if [ -z "$XRAY" ] || [ ! -x "$XRAY" ]; then echo "  skip - no xray binary (set RIG_XRAY)"; exit 0; fi
if [ -z "$DNSMASQ" ] || [ ! -x "$DNSMASQ" ]; then echo "  skip - no dnsmasq binary (set RIG_DNSMASQ)"; exit 0; fi
command -v python3 >/dev/null 2>&1 || { echo "  skip - no python3"; exit 0; }
. "$ZGZ_LIB/zgz-common.sh"

printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
printf '{"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":10808}]}}\n' > "$ZGZ_ETC/best.json"
printf 'protocol=aether\nhost=auto\nport=443\n' > "$ZGZ_ETC/best.meta"
rig_set enabled 1; rig_set aether_profile c; rig_set profile_c_mode dual-reverse; rig_set route_mode auto
rig_set dns_port 21053; rig_set dnsmasq_port 21054; rig_set lan_zone lo; rig_set route_health_interval 3600
# The gate asks the live core which routes it holds, over `api-in`. The
# harness below rewrites that inbound's port, so the configuration has to be
# generated with the same port the harness will bind, or the two disagree and
# every honest answer looks like an API that will not answer.
rig_set api_port 21853
"$ZGZ_LIB/zgz-mkconfig" nogeo > "$RIG/gen.json" 2> "$RIG/gen.err" || { bad "no configuration: $(cat "$RIG/gen.err")"; rig_report; exit 1; }
sh "$ZGZ_LIB/zgz-dns-local" config > "$ZGZ_RUN/resolver.conf" 2> "$RIG/dnsconf.err" || { bad "no resolver configuration: $(cat "$RIG/dnsconf.err")"; rig_report; exit 1; }
sh "$ZGZ_LIB/zgz-dns-local" hosts >/dev/null 2>&1 || true
mkdir -p "$ZGZ_RUN/workers"

PYOUT="$RIG/py.out"
XRAY="$XRAY" DNSMASQ="$DNSMASQ" GEN="$RIG/gen.json" WORK="$RIG" python3 - > "$PYOUT" 2>&1 <<'PY'
import json, os, re, signal, socket, struct, subprocess, threading, time, http.server

XRAY, DNSMASQ, GEN, WORK = os.environ['XRAY'], os.environ['DNSMASQ'], os.environ['GEN'], os.environ['WORK']
RUN = os.environ['ZGZ_RUN']; LIB = os.environ['ZGZ_LIB']; UCI = os.environ['ZGZ_TEST_UCI']
CORE, FRONT = 21053, 21054
cfg = json.load(open(GEN))
def port_of(s):
    # Flat endpoint first (what zgz-mkconfig writes since Xray 26.12.22),
    # nested `servers[0]` kept for configs that still carry the old shape.
    return s['port'] if 'port' in s else s['servers'][0]['port']


ports = {o['tag']: port_of(o['settings']) for o in cfg['outbounds'] if o['tag'].endswith('_REVERSE_OUT')}
TOR, PSI = 'C_TOR_REVERSE_OUT', 'C_PSIPHON_REVERSE_OUT'
ANSWER = {TOR: '192.0.2.10', PSI: '192.0.2.20'}

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self): self.send_response(204); self.end_headers()
    def log_message(self, *a): pass
web = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H); wport = web.server_address[1]
threading.Thread(target=web.serve_forever, daemon=True).start()

def dns_reply(q, ip):
    qid = q[:2]; i = 12
    while q[i]: i += q[i] + 1
    qend = i + 5; qtype = struct.unpack('>H', q[i+1:i+3])[0]
    ans = b''; cnt = 0
    if qtype == 1:
        ans = b'\xc0\x0c' + struct.pack('>HHIH', 1, 1, 30, 4) + socket.inet_aton(ip); cnt = 1
    return qid + struct.pack('>HHHHH', 0x8180, 1, cnt, 0, 0) + q[12:qend] + ans

class Route:
    def __init__(s, tag): s.tag, s.port, s.srv, s.up = tag, ports[tag], None, False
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
            if atyp == 1: c.recv(4)
            elif atyp == 3: c.recv(c.recv(1)[0])
            else: c.recv(16)
            port = struct.unpack('>H', c.recv(2))[0]
            c.sendall(b'\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00')
            if port == 53:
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

cfg['inbounds'] = [i for i in cfg['inbounds'] if i['tag'] not in ('tproxy-in', 'poison-in', 'poison-redir', 'redir-in')]
for i in cfg['inbounds']:
    i['listen'] = '127.0.0.1'
    i['port'] = {'dns-in': CORE, 'api-in': 21853}.get(i['tag'], i['port'] + 20000)
for o in cfg['outbounds']:
    o.get('streamSettings', {}).get('sockopt', {}).pop('mark', None)
cfg['log'] = {'loglevel': 'info'}
cfg['observatory']['probeUrl'] = 'http://example.invalid/generate_204'
cfg['observatory']['probeInterval'] = '1s'
json.dump(cfg, open(WORK + '/gate-live.json', 'w'))

def q(name, qtype=1, tcp=False, timeout=4):
    m = struct.pack('>HHHHHH', 0x1234, 0x0100, 1, 0, 0, 0) + b''.join(bytes([len(x)]) + x.encode() for x in name.split('.')) + b'\0' + struct.pack('>HH', qtype, 1)
    t0 = time.time()
    try:
        if tcp:
            s = socket.create_connection(('127.0.0.1', FRONT), timeout=timeout); s.sendall(struct.pack('>H', len(m)) + m)
            d = s.recv(512)[2:]
        else:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(timeout); s.sendto(m, ('127.0.0.1', FRONT)); d, _ = s.recvfrom(512)
        an = struct.unpack('>H', d[6:8])[0]
        ip = socket.inet_ntoa(d[-4:]) if an and qtype == 1 else None
        return {'rcode': d[3] & 15, 'answers': an, 'ip': ip, 'secs': time.time() - t0}
    except Exception as e:
        return {'error': type(e).__name__, 'secs': time.time() - t0}

def say(k, v): print('%s=%s' % (k, v), flush=True)
def gate(*a): return subprocess.run([LIB + '/zgz-profile', 'dns-gate'] + list(a), capture_output=True, text=True)
def gstate(): return json.loads(gate('status').stdout)['state']
def setcfg(k, v):
    keep = [l for l in open(UCI).read().splitlines() if not l.startswith(k + '=')]
    if v is not None: keep.append('%s=%s' % (k, v))
    open(UCI, 'w').write('\n'.join(keep) + '\n')
def registry(rows):
    with open(RUN + '/workers/route-registry.tsv', 'w') as f:
        for tag, el in rows:
            f.write('\t'.join([tag, 'w', str(ports[tag]), 'TRAFFIC_VERIFIED' if el else 'QUARANTINED', str(el), '10', '0', '0', 'in-use', 'chain', 'x', 'worker', '']) + '\n')
def wait_ip(want, tries=15):
    for n in range(tries):
        r = q('r%d.example.com' % n, 1)
        if r.get('ip') in want: return r
        time.sleep(1)
    return r

for r in routes.values(): r.start()
px = subprocess.Popen([XRAY, 'run', '-config', WORK + '/gate-live.json'], stdout=open(WORK + '/gate-xray.log', 'w'), stderr=subprocess.STDOUT)
time.sleep(2.0)
dm = subprocess.Popen([DNSMASQ, '--keep-in-foreground', '--conf-file=' + RUN + '/resolver.conf', '--log-facility=' + WORK + '/dnsmasq.log', '--log-queries'],
                      stdout=open(WORK + '/dnsmasq.out', 'w'), stderr=subprocess.STDOUT)
time.sleep(1.5)
both = set(ANSWER.values())
try:
    say('resolver_up', dm.poll() is None and os.path.exists(RUN + '/resolver.pid'))
    say('conf_servers_file', open(RUN + '/resolver.servers').read().strip())

    # healthy: both routes admitted, the gate is open, answers come through the front end
    registry([(TOR, 1), (PSI, 1)])
    say('follow_rc_open', gate('follow').returncode); say('state_open', gstate())
    r = wait_ip(both); say('healthy_ip', r.get('ip') in both)
    pid_before = dm.pid

    # one route quarantined: still open, the survivor answers everything
    routes[TOR].stop(); time.sleep(3)
    registry([(TOR, 0), (PSI, 1)]); gate('follow'); say('state_one_down', gstate())
    seen = {q('o%d.example.com' % n).get('ip') for n in range(8)}
    say('one_down_isolated', seen == {ANSWER[PSI]})

    # every route down. First the problem, unmitigated: the gate is still open.
    routes[PSI].stop(); time.sleep(3)
    r = q('problem.example.com', 1, timeout=3); say('before_gate', 'silent' if r.get('error') == 'TimeoutError' else 'answered:%s' % r)

    # then the gate follows the registry
    registry([(TOR, 0), (PSI, 0)]); say('follow_rc_closed', gate('follow').returncode); say('state_closed', gstate())
    body = open(RUN + '/resolver.servers').read()
    say('servers_empty', not any(l.strip() and not l.lstrip().startswith('#') for l in body.splitlines()))
    time.sleep(0.3)
    res = {'udp_a': q('x1.example.com', 1), 'udp_aaaa': q('x2.example.com', 28), 'tcp_a': q('x3.example.com', 1, True), 'tcp_aaaa': q('x4.example.com', 28, True)}
    for k, v in res.items(): say('closed_' + k, ('rcode=%s secs=%.2f' % (v['rcode'], v['secs'])) if 'rcode' in v else ('error=%s secs=%.2f' % (v.get('error'), v['secs'])))
    say('same_resolver_process', dm.poll() is None and dm.pid == pid_before)
    say('gate_idempotent', gate('follow').returncode == 0 and gstate() == 'closed')

    # a pin on a route that is down closes the gate although the other route is admitted
    registry([(TOR, 0), (PSI, 1)]); setcfg('route_pin', TOR); gate('follow'); say('pin_down_closed', gstate())
    setcfg('route_pin', PSI); gate('follow'); say('pin_up_open', gstate())
    setcfg('route_pin', None)
    # the switch: off means open, whatever the registry says
    registry([(TOR, 0), (PSI, 0)]); setcfg('route_dns_failfast', 0); gate('follow'); say('switch_off_open', gstate())
    setcfg('route_dns_failfast', None); gate('follow'); say('switch_on_closed', gstate())

    # recovery
    routes[TOR] = Route(TOR); routes[TOR].start()
    registry([(TOR, 1), (PSI, 0)]); gate('follow'); say('state_recovered', gstate())
    r = wait_ip({ANSWER[TOR]}, 40); say('recovered_ip', r.get('ip') == ANSWER[TOR]); say('xray_alive', px.poll() is None)

    # --- the monitor's own lifecycle may never open the gate. Every state
    # below is read from the gate's own state file, with the tick lock held
    # so that "closed because the lifecycle closed it" is distinguishable
    # from "closed because a pass said so": while the lock is held every
    # pass of the monitor is skipped, so the only writer is the lifecycle.
    def gbody(): return open(RUN + '/resolver.servers').read().strip()
    def greason(): return json.loads(gate('status').stdout)['reason']
    def count_servers(): return sum(1 for l in gbody().splitlines() if l.startswith('server='))
    lock = None
    def lock_tick(secs=120):
        global lock
        unlock_tick()
        lock = subprocess.Popen(['sh', '-c', 'exec 8>"%s/tick.flock"; flock -n 8 || exit 1; sleep %d' % (RUN, secs)])
        time.sleep(0.3)
    def unlock_tick():
        global lock
        if lock is None: return
        lock.terminate()
        try: lock.wait(timeout=3)
        except Exception: lock.kill()
        lock = None
    def start_mon():
        return subprocess.Popen([LIB + '/zgz-profile', 'monitor'], stdout=subprocess.DEVNULL, stderr=open(WORK + '/monitor.err', 'w'))
    def stop_mon(m, sig):
        t0 = time.time(); m.send_signal(sig)
        try: m.wait(timeout=5); return '%.1f' % (time.time() - t0)
        except Exception: m.kill(); m.wait(); return 'hung'
    def proc_start(pid):
        s = open('/proc/%d/stat' % pid).read()
        return s[s.rindex(')') + 2:].split()[19]

    # a stale registry can never reopen the resolver: the core is gone, the
    # rows still say eligible, and the answer a client gets is a refusal
    registry([(TOR, 1), (PSI, 1)])
    px.terminate(); px.wait(); time.sleep(0.4)
    say('stale_rc', gate('follow').returncode); say('stale_state', gstate())
    r = q('stale.example.com', 1, timeout=3)
    say('stale_answer', ('rcode=%s' % r['rcode']) if 'rcode' in r else ('error=%s' % r.get('error')))
    say('stale_body', gbody()); say('stale_reason', greason())

    # a core whose answer nobody can read is never an admission
    xbin = os.path.dirname(LIB) + '/core/xray'
    wrapper = open(xbin).read() if os.path.exists(xbin) else ''
    open(xbin, 'w').write('#!/bin/sh\nprintf \'%s\' \'{"outbounds": [\'\n'); os.chmod(xbin, 0o755)
    gate('follow'); say('malformed_state', gstate()); say('malformed_reason', greason())

    # the core answers, and what it answers is not this route: a refusal is
    # a decision, and the gate closes because of it, saying which it was
    open(xbin, 'w').write('#!/bin/sh\n[ "$2" = lso ] || exit 1\nprintf \'%s\' \'{"outbounds":[{"tag":"NOT_THIS_ROUTE"}]}\'\n'); os.chmod(xbin, 0o755)
    gate('follow'); say('refused_state', gstate()); say('refused_reason', greason())
    if wrapper:
        open(xbin, 'w').write(wrapper); os.chmod(xbin, 0o755)
    else:
        try: os.remove(xbin)
        except OSError: pass

    # a gate file that cannot be replaced fails the apply, and the state
    # does not claim a successful open
    os.rename(RUN + '/resolver.servers', RUN + '/resolver.servers.bak')
    os.mkdir(RUN + '/resolver.servers')
    say('writefail_rc', gate('open').returncode)
    say('writefail_state', gstate())
    os.rmdir(RUN + '/resolver.servers')
    os.rename(RUN + '/resolver.servers.bak', RUN + '/resolver.servers')

    # a resolver whose recorded start identity no longer matches the live
    # one is never signaled, and nothing is written as open
    rpid = int(open(RUN + '/resolver.pid').read().strip())
    sbak = open(RUN + '/resolver.start').read() if os.path.exists(RUN + '/resolver.start') else ''
    open(RUN + '/resolver.start', 'w').write('%d 1\n' % rpid)
    say('stalepid_rc', gate('open').returncode)
    say('stalepid_state', gstate()); say('stalepid_body', gbody())
    open(RUN + '/resolver.start', 'w').write(sbak if sbak else '%d %s\n' % (rpid, proc_start(rpid)))

    # old open gate + stale-eligible registry + no core, every pass locked
    # out: the monitor's start closes the gate before anything is verified
    # and names its own start as the reason
    registry([(TOR, 1), (PSI, 1)])
    gate('open')
    say('single_upstream', count_servers())
    lock_tick()
    mon = start_mon()
    for n in range(40):
        time.sleep(0.25)
        if gstate() == 'closed': break
    say('mon_start_state', gstate()); say('mon_start_reason', greason()); say('mon_start_body', gbody())

    # SIGTERM, SIGINT and SIGHUP: none of them may reopen what only a
    # verified pass may open (SIGTERM is how procd stops the service)
    for name, sig in (('term', signal.SIGTERM), ('int', signal.SIGINT), ('hup', signal.SIGHUP)):
        if name != 'term':
            mon = start_mon(); time.sleep(0.4)
        gate('open')  # an old open state under the running monitor
        say('mon_%s_before' % name, gstate())
        say('mon_%s_exit' % name, stop_mon(mon, sig))
        say('mon_%s_state' % name, gstate()); say('mon_%s_reason' % name, greason())

    # with the lock released a pass takes over the decision - and with no
    # verified worker in the rig it still closes, with its own reason
    unlock_tick()
    subprocess.run([LIB + '/zgz-profile', 'tick'], capture_output=True, text=True)
    say('mon_tick_state', gstate()); say('mon_tick_reason', greason())

    # the main switch off: the monitor ends by itself and the gate is left
    # closed under fail-fast, not reopened
    setcfg('route_health_interval', 1)
    mon = start_mon()
    time.sleep(1.5)
    setcfg('enabled', 0)
    for n in range(30):
        time.sleep(0.5)
        if mon.poll() is not None: break
    if mon.poll() is None: mon.kill(); mon.wait()
    say('switchoff_exited', mon.poll())
    say('switchoff_state', gstate()); say('switchoff_reason', greason())
    setcfg('enabled', 1); setcfg('route_health_interval', 3600)

    # the one documented override: route_dns_failfast=0 keeps the user's
    # choice, at start and at stop alike
    setcfg('route_dns_failfast', 0)
    lock_tick()
    gate('close')
    mon = start_mon()
    for n in range(40):
        time.sleep(0.25)
        if gstate() == 'open': break
    say('override_start_state', gstate()); say('override_start_reason', greason())
    say('override_term_exit', stop_mon(mon, signal.SIGTERM))
    say('override_term_state', gstate())
    setcfg('route_dns_failfast', None)
    unlock_tick()

    # a monitor restart over a stale-eligible registry is still closed: the
    # old rows never become a reason to open
    registry([(TOR, 1), (PSI, 1)])
    lock_tick()
    mon = start_mon()
    for n in range(40):
        time.sleep(0.25)
        if gstate() == 'closed': break
    say('restart_state', gstate()); say('restart_reason', greason())
    stop_mon(mon, signal.SIGTERM); unlock_tick()

    # an empty outbound set leaves the gate closed
    registry([])
    gate('follow'); say('empty_state', gstate())

    # the front end is gone: nothing to gate, nothing claimed
    dm.terminate(); dm.wait(); time.sleep(0.3)
    say('unavailable_rc', gate('follow').returncode); say('state_unavailable', gstate())
finally:
    for p in (px, dm):
        try: p.terminate(); p.wait(timeout=5)
        except Exception: pass
    web.shutdown()
PY

val() { sed -n "s/^$1=//p" "$PYOUT" | tail -1; }
if ! grep -q '^resolver_up=' "$PYOUT"; then bad "the harness did not run: $(tail -8 "$PYOUT")"; rig_report; exit 1; fi
check "$(val resolver_up)" True 'the real dnsmasq started on the generated resolver configuration'
check "$(val conf_servers_file)" 'server=127.0.0.1#21053' 'the resolver forwards to the core only (through a servers-file)'
check "$(val follow_rc_open)" 0 'dns-gate follow succeeds with routes admitted'
check "$(val state_open)" open 'the gate is open while routes are admitted'
check "$(val healthy_ip)" True 'a healthy lookup is answered through a route'
check "$(val state_one_down)" open 'one quarantined route leaves the gate open'
check "$(val one_down_isolated)" True 'the surviving route answers every lookup'
check "$(val before_gate)" silent 'without the gate the lookup gets no reply at all (the defect, measured)'
check "$(val follow_rc_closed)" 0 'dns-gate follow succeeds when no route is admitted'
check "$(val state_closed)" closed 'the gate closes when no route is admitted'
check "$(val servers_empty)" True 'the resolver has no upstream while closed (nothing is forwarded anywhere)'
for k in udp_a udp_aaaa tcp_a tcp_aaaa; do
	v="$(val closed_$k)"
	case "$v" in
		'rcode=5 secs='*) s="${v#*secs=}"; if awk -v s="$s" 'BEGIN { exit !(s < 1.0) }'; then ok "closed $k: REFUSED in ${s}s"; else bad "closed $k: REFUSED but after ${s}s"; fi ;;
		*) bad "closed $k: expected an immediate REFUSED, got [$v]" ;;
	esac
done
check "$(val same_resolver_process)" True 'the resolver process was neither restarted nor replaced'
check "$(val gate_idempotent)" True 'applying the same state again changes nothing'
check "$(val pin_down_closed)" closed 'a pinned route that is down closes the gate even though another route is admitted'
check "$(val pin_up_open)" open 'a pinned route that is admitted keeps it open'
check "$(val switch_off_open)" open 'route_dns_failfast=0 leaves the resolver open'
check "$(val switch_on_closed)" closed 'and turning it back on closes it again when nothing is admitted'
check "$(val state_recovered)" open 'the gate reopens when a verified route is admitted again'
check "$(val recovered_ip)" True 'lookups are answered through the recovered route'
check "$(val xray_alive)" True 'the core stayed up through failure and recovery'
check "$(val stale_rc)" 0 'dns-gate follow still succeeds with a stale registry and no core'
check "$(val stale_state)" closed 'a registry that still says eligible with the core gone does not open the gate'
check "$(val stale_answer)" 'rcode=5' 'and the client gets an immediate refusal, not a timeout'
check "$(val stale_body)" '# zirgozar: no verified route - lookups are refused, not forwarded' 'the resolver body carries only the refusal, no upstream at all'
check "$(val malformed_state)" closed 'a core answer nobody can read is never an admission'
check "$(val malformed_reason)" 'the core could not be asked whether it holds the route' 'and the reason says the answer was not a decision'
check "$(val refused_state)" closed 'a core that answers "not held" closes the gate'
check "$(val refused_reason)" 'the core answered and does not hold the route' 'and the reason names the refusal, not an unknown'
case "$(val writefail_rc)" in 0) bad 'a gate file that cannot be replaced still reported success' ;; *) ok 'a gate file that cannot be replaced fails the apply' ;; esac
check "$(val writefail_state)" closed 'and the state does not claim a successful open'
check "$(val stalepid_state)" unavailable 'a resolver whose recorded start identity no longer matches is never signaled'
if printf '%s' "$(val stalepid_body)" | grep -q '^server='; then bad 'a stale pid wrote an upstream into the gate body'; else ok 'and no upstream is written on its behalf'; fi
check "$(val single_upstream)" 1 'the open gate configures exactly one upstream, the core itself'
check "$(val mon_start_state)" closed 'a monitor starting over an old open gate closes it before anything is verified'
check "$(val mon_start_reason)" 'the monitor started; no pass has verified anything yet' 'and names its own start as the reason - no pass has decided anything'
check "$(val mon_start_body)" '# zirgozar: no verified route - lookups are refused, not forwarded' 'the resolver reads a refusal while the monitor has verified nothing'
case "$(val mon_term_exit)" in hung|'') bad 'the monitor did not stop on SIGTERM' ;; *) if awk -v s="$(val mon_term_exit)" 'BEGIN { exit !(s < 3) }'; then ok "the monitor stops on SIGTERM in $(val mon_term_exit)s (not after a whole interval)"; else bad "the monitor took $(val mon_term_exit)s to stop"; fi ;; esac
check "$(val mon_term_state)" closed 'SIGTERM leaves the gate closed, not open'
check "$(val mon_term_reason)" 'the monitor stopped' 'and the reason is the stop itself'
check "$(val mon_int_state)" closed 'SIGINT does not reopen the gate either'
check "$(val mon_int_reason)" 'the monitor stopped' 'saying the same'
check "$(val mon_hup_state)" closed 'and neither does SIGHUP'
check "$(val mon_hup_reason)" 'the monitor stopped' 'saying the same'
if [ "$(val mon_tick_state)" = closed ] && [ -n "$(val mon_tick_reason)" ] && [ "$(val mon_tick_reason)" != "$(val mon_start_reason)" ]; then
	ok 'once the lock is released a pass takes over the decision, and it still closes'
else
	bad "after the lock: state=$(val mon_tick_state) reason=$(val mon_tick_reason)"
fi
check "$(val switchoff_exited)" 0 'the monitor ends by itself when the main switch goes off'
check "$(val switchoff_state)" closed 'and the gate is closed under fail-fast, not reopened'
check "$(val switchoff_reason)" 'the main switch is off' 'with the reason that actually happened'
check "$(val override_start_state)" open 'route_dns_failfast=0 keeps the user choice: the monitor starts with the gate open'
check "$(val override_start_reason)" 'fast failure is switched off' 'recorded as the override it is'
check "$(val override_term_state)" open 'and stopping it does not override that choice either'
check "$(val restart_state)" closed 'a monitor restart over a stale-eligible registry is still closed'
check "$(val restart_reason)" 'the monitor started; no pass has verified anything yet' 'the stale registry never becomes a reason to open'
check "$(val empty_state)" closed 'an empty outbound set leaves the gate closed'
check "$(val unavailable_rc)" 0 'with no isolated resolver running the gate is a no-op, not an error'
check "$(val state_unavailable)" unavailable 'and it reports "unavailable" instead of claiming protection'
# Everything the resolver forwarded went to the core and nowhere else.
if grep -E 'forwarded .* to ' "$RIG/dnsmasq.log" | grep -v 'to 127\.0\.0\.1' >/dev/null 2>&1; then bad 'dnsmasq forwarded a lookup to a server other than the core'; else ok 'dnsmasq forwarded only to the core (127.0.0.1)'; fi
if grep -E 'from DNS accepted .*\[(dns-remote|zgz-routes) -> direct\]' "$RIG/gate-xray.log" >/dev/null 2>&1; then bad 'a resolver lookup left through the direct outbound'; else ok 'no lookup left through the direct outbound'; fi
[ ! -s "$RIG/monitor.err" ] && ok 'the monitor wrote nothing to stderr' || bad "monitor stderr: $(head -3 "$RIG/monitor.err")"
# ------------------------------------------------- the direct-mode front
# `dns_mode direct` with `dns_direct_front=1` sends the LAN to the very resolver
# that was exercised above, so the gate applies to it unchanged. What is
# checked here is exactly that claim and nothing more: the real `zgz-dns`
# decision (where the LAN goes, whether a front is used) and the real resolver
# renderer (one upstream, the core, and the gate's servers-file). The refusal
# itself is the one measured above, on this same resolver.
DEV="$ZGZ_LIB/zgz-dns"
rig_set dns_mode direct
rig_set dns_direct_front 1
plan="$(sh "$DEV" plan 2>&1)"
check "$(printf '%s\n' "$plan" | sed -n 's/^mode=//p')" direct 'front: the mode is still direct'
check "$(printf '%s\n' "$plan" | sed -n 's/^target=//p')" 21054 'front: LAN queries land on the isolated resolver'
check "$(printf '%s\n' "$plan" | sed -n 's/^front=//p')" yes 'front: reported as in use'
sh "$ZGZ_LIB/zgz-dns-local" config > "$RIG/front.conf" 2>/dev/null
# The upstream lives in the servers-file - that is exactly what makes the gate
# possible - so "one upstream, and it is the core" is a statement about it.
grep -q '^servers-file=' "$RIG/front.conf" && ok 'front: the resolver reads its upstreams from the gate file' || bad 'front: no servers-file, the gate could not close'
check "$(grep -c '^server=' "$ZGZ_RUN/resolver.servers" 2>/dev/null)" 1 'front: exactly one upstream is configured'
grep -qx 'server=127.0.0.1#21053' "$ZGZ_RUN/resolver.servers" 2>/dev/null && ok 'front: and that upstream is the core, not a public resolver' || bad "front: unexpected upstream: $(cat "$ZGZ_RUN/resolver.servers" 2>/dev/null)"
# Turning it back off restores the documented behaviour without changing the
# resolver: the mode is the only thing that moved.
rig_set dns_direct_front 0
plan="$(sh "$DEV" plan 2>&1)"
check "$(printf '%s\n' "$plan" | sed -n 's/^target=//p')" 21053 'legacy: LAN queries go straight to the core again'
check "$(printf '%s\n' "$plan" | sed -n 's/^front=//p')" no 'legacy: no front is reported'
sh "$ZGZ_LIB/zgz-dns-local" config > "$RIG/legacy.conf" 2>/dev/null
if cmp -s "$RIG/front.conf" "$RIG/legacy.conf"; then ok 'the resolver itself is identical either way (no hidden second path)'; else bad 'the resolver configuration depends on the front setting'; fi
rig_set dns_mode dnsmasq

rig_report
