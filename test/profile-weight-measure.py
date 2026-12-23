#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# Measures, against a real Xray, how a generated route balancer really spreads
# connections. Two counting SOCKS5 stand-ins play the route workers' listeners
# (they are stand-ins and are reported as such: this proves the balancer's
# distribution, not a VPN connection). Usage:
#   profile-weight-measure.py XRAY GEN_JSON WORKDIR N [leave TAG|enter TAG ...]
import json
import os
import socket
import socketserver
import subprocess
import sys
import threading
import time

xray, gen, work, n = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
zgz_profile = os.environ['ZGZ_PROFILE']
with open(gen) as _gen_fh:
    cfg = json.load(_gen_fh)
routes = {}
def endpoint_port(settings):
    """The endpoint port of a SOCKS outbound, in the flat form Xray requires
    from 26.12.22 on, or in the nested form older configs still carry."""
    if 'port' in settings:
        return settings['port']
    return settings['servers'][0]['port']


for o in cfg['outbounds']:
    if o.get('protocol') == 'socks' and o['tag'].split('_W')[0] in ('C_TOR_REVERSE_OUT', 'C_PSIPHON_REVERSE_OUT'):
        routes[o['tag'].split('_W')[0]] = endpoint_port(o['settings'])
counts = {t: 0 for t in routes}
lock = threading.Lock()

class Echo(socketserver.BaseRequestHandler):
    def handle(self):
        d = self.request.recv(16)
        self.request.sendall(d)

class Socks(socketserver.BaseRequestHandler):
    tag = None
    def handle(self):
        s = self.request
        s.recv(262); s.sendall(b'\x05\x00')
        h = s.recv(4)
        if h[3] == 1: s.recv(4)
        elif h[3] == 3: s.recv(s.recv(1)[0])
        elif h[3] == 4: s.recv(16)
        s.recv(2)
        with lock: counts[self.tag] += 1
        s.sendall(b'\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00')
        t = socket.create_connection(('127.0.0.1', ECHO_PORT)); t.sendall(s.recv(16)); s.sendall(t.recv(16)); t.close()

class Srv(socketserver.ThreadingTCPServer):
    allow_reuse_address = True; daemon_threads = True

echo = Srv(('127.0.0.1', 0), Echo); ECHO_PORT = echo.server_address[1]
threading.Thread(target=echo.serve_forever, daemon=True).start()
for tag, port in routes.items():
    h = type('H' + tag, (Socks,), {'tag': tag})
    srv = Srv(('127.0.0.1', port), h); threading.Thread(target=srv.serve_forever, daemon=True).start()

api = 19853
ent = 19854
cfg['inbounds'] = [{'tag': 'api-in', 'listen': '127.0.0.1', 'port': api, 'protocol': 'dokodemo-door', 'settings': {'address': '127.0.0.1'}},
                   {'tag': 'zgz-routes', 'listen': '127.0.0.1', 'port': ent, 'protocol': 'socks', 'settings': {'udp': False}}]
cfg.pop('burstObservatory', None)  # the observatory stays: a random balancer with a fallback needs the feature
cfg['dns'] = {'servers': ['127.0.0.1']}
cfg['routing']['rules'] = [r for r in cfg['routing']['rules'] if r.get('inboundTag') == ['api-in'] or 'balancerTag' in r]
with open(work + '/live.json', 'w') as _cfg_fh:
    json.dump(cfg, _cfg_fh)
with open(work + '/live.log', 'w') as _log_fh:
    proc = subprocess.Popen([xray, 'run', '-config', work + '/live.json'], stdout=_log_fh, stderr=subprocess.STDOUT)
for _ in range(50):
    try: socket.create_connection(('127.0.0.1', ent), timeout=0.2).close(); break
    except OSError: time.sleep(0.1)

def one():
    c = socket.create_connection(('127.0.0.1', ent), timeout=5)
    c.sendall(b'\x05\x01\x00'); c.recv(2)
    c.sendall(b'\x05\x01\x00\x01\x7f\x00\x00\x01' + ECHO_PORT.to_bytes(2, 'big')); r = c.recv(10)
    if r[1] != 0: c.close(); return False
    c.sendall(b'ping'); ok = c.recv(16) == b'ping'; c.close(); return ok

def burst():
    for k in counts: counts[k] = 0
    okc = sum(1 for _ in range(n) if one())
    return {'ok': okc, 'attempts': n, 'per_route': dict(counts)}

env = dict(os.environ, ZGZ_XRAY_BIN=xray)
result = {'phases': []}
try:
    result['phases'].append(dict(phase='initial', **burst()))
    for step in sys.argv[5:]:
        act, tag = step.split(':')
        subprocess.run(['sh', zgz_profile, 'route-' + act, tag], env=env, check=False)
        time.sleep(0.5)
        result['phases'].append(dict(phase=step, **burst()))
finally:
    proc.terminate(); proc.wait(5)
print(json.dumps(result))
