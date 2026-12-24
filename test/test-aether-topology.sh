#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# AETH-001 topology matrix: both Psiphon/Tor pair orders through the real
# zgz-aether wrapper, over real sockets. The Aether binary is a stand-in that
# honours the wrapper's argv contract and speaks real SOCKS5 with the
# documented nesting - chain and main dial the reverse carrier's local
# endpoint once a reverse is up, the carrier and the worker's upstream exit
# directly - so every claim here is about OUR layer: listener layout, role
# flags, route-dial target, chain composition, DNS passthrough (a hop that
# resolves locally cannot reach exit.only), teardown, and structured stage
# failures. It is not Tor, not Psiphon and not Aether; the real-binary
# reproduction stays BLOCKED in AUDIT.md AETH-001.
. "$(dirname "$0")/rig.sh"
rig_setup
command -v python3 >/dev/null 2>&1 || { echo '  skip - the topology matrix needs python3'; rig_report; exit $?; }
command -v curl >/dev/null 2>&1 || { echo '  skip - the topology matrix needs curl'; rig_report; exit $?; }
. "$ZGZ_LIB/zgz-common.sh"

# --- the site every probe reaches, on the loopback only (32310).
cat > "$RIG/site.py" <<'SITE'
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"ok\n"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
http.server.ThreadingHTTPServer(("127.0.0.1", 32310), H).serve_forever()
SITE
python3 "$RIG/site.py" &
SITE_PID=$!

# --- the stand-in Aether: four SOCKS5 listeners with chain semantics.
cat > "$RIG/topo-aether.py" <<'TOP'
#!/usr/bin/env python3
import json, os, socket, struct, sys, threading

HELP = ("--config --bind --mark --upstream --protocol --scan --ip --h2 "
        "--quick-reconnect --no-fragment --masque-sni --tor --tor-bind "
        "--tor-reverse --psiphon --psiphon-bind --psiphon-reverse --gool-peer "
        "--register --log-level")
WORK = os.environ.get("TOPO_WORK", "")
RESOLVE = {b"exit.only": "127.0.0.1", b"localhost": "127.0.0.1"}

args = sys.argv[1:]
if not args or args[0] == "--help":
    print(HELP)
    sys.exit(0)
if "--register" in args:
    sys.exit(0)

def hp(text):
    host, port = text.rsplit(":", 1)
    return host, int(port)

opts = {"bind": None, "upstream": None, "tor_bind": None, "psiphon_bind": None}
roles = {"tor": "off", "psiphon": "off"}
i = 0
while i < len(args):
    a = args[i]
    if a in ("--bind", "--tor-bind", "--psiphon-bind") and i + 1 < len(args):
        opts[a[2:].replace("-", "_")] = hp(args[i + 1]); i += 2
    elif a == "--upstream" and i + 1 < len(args):
        opts["upstream"] = args[i + 1]; i += 2
    elif a in ("--tor", "--tor-reverse", "--psiphon", "--psiphon-reverse",
               "--tor-only", "--psiphon-only"):
        name, _, kind = a[2:].partition("-")
        roles[name] = kind or "chain"
        i += 1
    else:
        i += 1

if opts["bind"] is None:
    json.dump({"stage": "parse", "code": "E_MISSING_BIND"},
              open(os.path.join(WORK, "fault.json"), "w"))
    os._exit(4)

def role_listener(kind):
    if roles["tor"] == kind:
        return opts["tor_bind"]
    if roles["psiphon"] == kind:
        return opts["psiphon_bind"]
    return None

# Effective upstream: a reverse carrier replaces the process's dialer, exactly
# as the wrapper's contract says; otherwise the worker's own upstream endpoint.
carrier = role_listener("reverse")
chain = role_listener("chain")
up_url = opts["upstream"] or ""
up_ep = None
if up_url.startswith("socks5://"):
    up_ep = hp(up_url[len("socks5://"):])

listeners = {}
if chain is not None:
    listeners["chain"] = (chain, carrier or up_ep)
if carrier is not None:
    listeners["carrier"] = (carrier, None)
if up_ep is not None:
    listeners["upstream"] = (up_ep, None)
listeners["main"] = (opts["bind"], carrier or up_ep)

sockets = []
fault_flags = {"carrier": False}

def recvn(c, n):
    buf = b""
    while len(buf) < n:
        part = c.recv(n - len(buf))
        if not part:
            raise ConnectionError("peer closed")
        buf += part
    return buf

def pipe(a, b):
    def one(src, dst):
        try:
            while True:
                data = src.recv(65536)
                if not data:
                    try:
                        dst.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass
                    return
                dst.sendall(data)
        except OSError:
            pass
        finally:
            try:
                dst.close()
            except OSError:
                pass
            try:
                src.close()
            except OSError:
                pass
    t = threading.Thread(target=one, args=(a, b), daemon=True)
    t.start()
    one(b, a)

def handle(client, nxt):
    try:
        client.settimeout(15)
        head = recvn(client, 2)
        if head[0] != 5:
            client.close(); return
        methods = recvn(client, head[1])
        if 0 not in methods:
            client.sendall(b"\x05\xff"); client.close(); return
        client.sendall(b"\x05\x00")
        req = recvn(client, 4)
        if req[1] == 3:  # UDP ASSOCIATE: refused promptly, never a hang
            client.sendall(b"\x05\x07\x00\x01" + socket.inet_aton("0.0.0.0") + struct.pack("!H", 0))
            client.close(); return
        if req[1] != 1 or req[0] != 5:
            client.sendall(b"\x05\x07\x00\x01" + b"\x00" * 6); client.close(); return
        atyp = req[3]
        if atyp == 1:
            raw = recvn(client, 4); addr_block = raw; addr = socket.inet_ntoa(raw)
        elif atyp == 3:
            ln = recvn(client, 1)[0]
            raw = recvn(client, ln); addr_block = bytes([ln]) + raw; addr = raw
        elif atyp == 4:
            raw = recvn(client, 16); addr_block = raw; addr = socket.inet_ntop(socket.AF_INET6, raw)
        else:
            client.sendall(b"\x05\x08\x00\x01" + b"\x00" * 6); client.close(); return
        port_raw = recvn(client, 2)
        port = struct.unpack("!H", port_raw)[0]
        if nxt is not None:
            # Forward the request bytes unresolved: a hop must never resolve
            # what only the exit may resolve (DNS loop/leak guard). The next
            # hop speaks the full SOCKS5 conversation, so handshake first and
            # then replay the request exactly as this hop received it.
            up = socket.create_connection(nxt, timeout=5)
            up.settimeout(15)
            up.sendall(b"\x05\x01\x00")
            hs = recvn(up, 2)
            if hs[0] != 5 or hs[1] != 0:
                up.close()
                client.sendall(b"\x05\x01\x00\x01" + b"\x00" * 6)
                client.close()
                return
            up.sendall(b"\x05\x01\x00" + bytes([atyp]) + addr_block + port_raw)
            r = recvn(up, 4)
            if r[1] != 0:
                client.sendall(r[:4] + recvn(up, 6 if r[3] in (1, 4) else 0)); up.close(); client.close(); return
            if r[3] == 1:
                bnd = recvn(up, 6)
            elif r[3] == 3:
                ln = recvn(up, 1)[0]; bnd = bytes([ln]) + recvn(up, ln) + recvn(up, 2)
            elif r[3] == 4:
                bnd = recvn(up, 18)
            else:
                up.close(); client.close(); return
            client.sendall(r[:4] + bnd)
        else:
            if isinstance(addr, bytes):
                mapped = RESOLVE.get(addr)
                if mapped is None:
                    addr = socket.getaddrinfo(addr.decode(), port, proto=socket.IPPROTO_TCP)[0][4][0]
                else:
                    addr = mapped
            up = socket.create_connection((addr, port), timeout=5)
            up.settimeout(15)
            client.sendall(b"\x05\x00\x00\x01" + b"\x00" * 6)
        pipe(client, up)
    except Exception:
        try:
            client.sendall(b"\x05\x01\x00\x01" + b"\x00" * 6)
        except OSError:
            pass
        try:
            client.close()
        except OSError:
            pass

def serve(name, endpoint, nxt):
    host, port = endpoint
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        srv.bind((host, port))
    except OSError:
        json.dump({"stage": "bind", "code": "E_BIND_COLLISION",
                   "listener": name, "port": port},
                  open(os.path.join(WORK, "fault.json"), "w"))
        os._exit(3)
    srv.listen(64)
    # A timed accept lets this very thread perform the fault close: an accept()
    # blocked in another thread would keep the port alive after close() and the
    # "dead carrier" would still accept the chain's next connection.
    srv.settimeout(0.25)
    sockets.append(srv)

    def loop():
        while True:
            if fault_flags.get(name):
                try:
                    srv.close()
                except OSError:
                    pass
                with open(os.path.join(WORK, "stage.log"), "a") as fh:
                    fh.write("%s-closed fault\n" % name)
                return
            try:
                c, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            threading.Thread(target=handle, args=(c, nxt), daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()

for name, (endpoint, nxt) in listeners.items():
    serve(name, endpoint, nxt)

json.dump({"argv": args, "roles": roles,
           "bound": {n: list(e) for n, (e, _) in listeners.items()}},
          open(os.path.join(WORK, "launch.json"), "w"))
with open(os.path.join(WORK, "stage.log"), "a") as fh:
    fh.write("listeners-ready roles=%s\n" % json.dumps(roles))

def monitor():
    flag = os.path.join(WORK, "fault-carrier")
    while True:
        if os.path.exists(flag):
            fault_flags["carrier"] = True
            return
        threading.Event().wait(0.1)

threading.Thread(target=monitor, daemon=True).start()

def bye(*_):
    for s in sockets:
        try:
            s.close()
        except OSError:
            pass
    os._exit(0)

signal_mod = __import__("signal")
signal_mod.signal(signal_mod.SIGTERM, bye)
signal_mod.signal(signal_mod.SIGINT, bye)
threading.Event().wait()
TOP
chmod +x "$RIG/topo-aether.py"

trap 'kill $SITE_PID 2>/dev/null; kill ${AP:-} 2>/dev/null; kill ${COLL:-} 2>/dev/null; [ -z "${COLLSOCK:-}" ] || kill $COLLSOCK 2>/dev/null' EXIT

printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
rig_set core_aether "$RIG/topo-aether.py"

# --- both pair orders reject what they must, before anything launches.
if aether_modes_validate reverse reverse masque h2; then
	bad 'Two reverse carriers in one process must be refused'
else ok 'reverse + reverse is refused before launch (Profile C needs two workers)'; fi
if aether_modes_validate reverse off masque h3; then
	bad 'Reverse over HTTP/3 must be refused'
else ok 'reverse over HTTP/3 is refused before launch'; fi
if aether_modes_validate reverse off wg h2; then
	bad 'Reverse over plain WireGuard must be refused'
else ok 'reverse over plain WireGuard is refused before launch'; fi

wait_up() {
	_t=0
	while [ "$_t" -lt 50 ]; do
		python3 -c "import socket,sys; s=socket.create_connection(('127.0.0.1',int(sys.argv[1])),0.3); s.close()" "$1" 2>/dev/null && return 0
		_t=$((_t + 1)); sleep 0.1
	done
	return 1
}
wait_down() {
	_t=0
	while [ "$_t" -lt 50 ]; do
		python3 -c "import socket,sys; s=socket.create_connection(('127.0.0.1',int(sys.argv[1])),0.3); s.close()" "$1" 2>/dev/null || return 0
		_t=$((_t + 1)); sleep 0.1
	done
	return 1
}
probe() { # port -> body must be ok through exit.only (remote resolution)
	curl -fsS --max-time 5 -x "socks5h://127.0.0.1:$1" "http://exit.only:32310/" 2>/dev/null
}
udp_refused() { # UDP ASSOCIATE must return command-not-supported promptly
	python3 - "$1" <<'UDP'
import socket, struct, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), 3)
s.settimeout(5)
s.sendall(b"\x05\x01\x00")
assert s.recv(2) == b"\x05\x00"
s.sendall(b"\x05\x03\x00\x01" + b"\x00" * 6 + struct.pack("!H", 0))
reply = s.recv(4)
assert reply[1] == 7, reply
s.close()
UDP
}

run_order() { # $1 label, $2 main, $3 upstream, $4 tor, $5 psiphon, $6 chain-socks, $7 carrier-socks, $8 expect-roles-grep
	_label="$1"; _main="$2"; _up="$3"; _tor="$4"; _psi="$5"; _chain="$6"; _carrier="$7"
	_work="$RIG/order-$_label"
	rm -rf "$_work"; mkdir -p "$_work/state"
	printf '%s\n' 'identity-masque' > "$_work/state/identity-masque.toml"
	printf '%s\n' '{"id":"t1"}' > "$_work/bridge.json"
	cat > "$_work/override" <<OVR
id=t1
protocol=masque
scan=balanced
ip=v4
transport=h2
port_main=$_main
port_upstream=$_up
port_tor=$_tor
port_psiphon=$_psi
OVR
	case "$_label" in
		A) printf '%s\n' 'tor=reverse' 'psiphon=chain' >> "$_work/override" ;;
		B) printf '%s\n' 'tor=chain' 'psiphon=reverse' >> "$_work/override" ;;
	esac
	rm -f "$ZGZ_RUN/aether-diag.ndjson"
	TOPO_WORK="$_work" ZGZ_WORKER_DIR="$_work" "$ZGZ_LIB/zgz-aether" run > "$_work/run.log" 2>&1 &
	AP=$!
	_ok=1
	for _p in "$_main" "$_up" "$_tor" "$_psi"; do
		wait_up "$_p" || _ok=0
	done
	_j=0
	while [ ! -s "$_work/launch.json" ] && [ "$_j" -lt 30 ]; do _j=$((_j + 1)); sleep 0.1; done
	if [ "$_ok" != 1 ] || [ ! -s "$_work/launch.json" ]; then
		bad "Profile $_label: the wrapper did not bring up all four listeners"
		sed 's/^/    /' "$_work/run.log" 2>/dev/null
		return 1
	fi
	ok "Profile $_label: all four listeners are up on their own ports"

	if python3 - "$_work/launch.json" "$_label" "$_chain" "$_carrier" <<'ARGV'
import json, sys
launch = json.load(open(sys.argv[1]))
label, chain, carrier = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
roles = launch["roles"]
if label == "A":
    assert roles == {"tor": "reverse", "psiphon": "chain"}, roles
else:
    assert roles == {"tor": "chain", "psiphon": "reverse"}, roles
argv = launch["argv"]
assert "--upstream" in argv, argv
assert "--tor-bind" in argv and "--psiphon-bind" in argv, argv
bound = launch["bound"]
assert len(set(tuple(v) for v in bound.values())) == 4, bound
chain_ports = [chain]
carrier_ports = [carrier]
assert chain not in carrier_ports and carrier in [bound["carrier"][1]], (chain, carrier, bound)
ARGV
	then ok "Profile $_label: role flags, upstream dialer and four distinct listeners match the order"
	else bad "Profile $_label: argv contract for the order is wrong"; fi

	if python3 - "$ZGZ_RUN/aether-diag.ndjson" "$_label" "$_main" "$_up" "$_tor" "$_psi" <<'DIAG'
import json, sys
lines = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
label, ports = sys.argv[2], set(sys.argv[3:])
listeners = [l for l in lines if l["stage"] == "listeners" and l["result"] == "ok"]
assert listeners, lines
detail = listeners[-1]["detail"]
claimed = {kv.split("=", 1)[1] for kv in detail.split() if "=" in kv and not kv.endswith("_role=" + kv.split("=", 1)[1])}
tor_role = [kv.split("=", 1)[1] for kv in detail.split() if kv.startswith("tor_role=")][0]
psi_role = [kv.split("=", 1)[1] for kv in detail.split() if kv.startswith("psiphon_role=")][0]
want = ("reverse", "chain") if label == "A" else ("chain", "reverse")
assert (tor_role, psi_role) == want, (tor_role, psi_role)
assert ports <= claimed, (ports, claimed)
launch = [l for l in lines if l["stage"] == "launch" and l["result"] == "ok"]
assert launch, lines
DIAG
	then ok "Profile $_label: the launch diagnostics record the same listeners and roles"
	else bad "Profile $_label: launch diagnostics disagree with the running stand-in"; fi

	# Independent probes: the exit, then the chain, then Aether's own output,
	# then the worker's upstream - each through remote DNS (socks5h).
	for _pair in "carrier:$_carrier" "chain:$_chain" "main:$_main" "upstream:$_up"; do
		_what="${_pair%%:*}"; _port="${_pair##*:}"
		if [ "$(probe "$_port")" = "ok" ]; then
			ok "Profile $_label: $_what listener serves real TCP through exit.only"
		else
			bad "Profile $_label: $_what listener could not carry TCP to exit.only"
		fi
	done
	if udp_refused "$_chain"; then
		ok "Profile $_label: UDP ASSOCIATE on the chain is refused with a protocol code, not a hang"
	else
		bad "Profile $_label: UDP ASSOCIATE on the chain did not return command-not-supported"
	fi
	_r=0
	for _i in 1 2 3 4 5; do
		[ "$(probe "$_chain")" = "ok" ] || _r=1
	done
	if [ "$_r" = 0 ]; then ok "Profile $_label: five sequential chain connections all succeed"
	else bad "Profile $_label: a repeated chain connection failed"; fi

	# Fault injection: with the carrier's listener closed, the chain must fail
	# fast with a SOCKS failure instead of hanging the client.
	: > "$_work/fault-carrier"
	sleep 0.6
	if probe "$_chain" >/dev/null 2>&1; then
		bad "Profile $_label: the chain still succeeded after the carrier fault"
	else
		ok "Profile $_label: a dead carrier fails the chain promptly (no hang)"
	fi
	rm -f "$_work/fault-carrier"

	# Teardown: SIGTERM releases every listener.
	kill "$AP" 2>/dev/null
	wait "$AP" 2>/dev/null
	_t=0
	while kill -0 "$AP" 2>/dev/null && [ "$_t" -lt 30 ]; do _t=$((_t + 1)); sleep 0.1; done
	_down=1
	for _p in "$_main" "$_up" "$_tor" "$_psi"; do wait_down "$_p" || _down=0; done
	if [ "$_down" = 1 ]; then ok "Profile $_label: SIGTERM releases all four listeners"
	else bad "Profile $_label: a listener survived SIGTERM"; fi
	AP=''
}

run_order A 32311 32312 32313 32314 32314 32313
run_order B 32321 32322 32323 32324 32323 32324

# --- a bind collision is a structured stage failure, not a silent half-start.
rm -rf "$RIG/order-coll"; mkdir -p "$RIG/order-coll/state"
printf '%s\n' 'identity-masque' > "$RIG/order-coll/state/identity-masque.toml"
printf '%s\n' '{"id":"t1"}' > "$RIG/order-coll/bridge.json"
cat > "$RIG/order-coll/override" <<OVR
id=t1
protocol=masque
scan=balanced
ip=v4
transport=h2
tor=chain
psiphon=off
port_main=32311
port_upstream=32312
port_tor=32313
port_psiphon=32314
OVR
python3 -c "
import socket, time, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('127.0.0.1', 32311)); s.listen(1)
print(s.fileno(), flush=True)
time.sleep(30)
" > "$RIG/coll-holder.out" 2>&1 &
COLLSOCK=$!
_c=0
while [ ! -s "$RIG/coll-holder.out" ] && [ "$_c" -lt 30 ]; do _c=$((_c + 1)); sleep 0.1; done
if TOPO_WORK="$RIG/order-coll" ZGZ_WORKER_DIR="$RIG/order-coll" "$ZGZ_LIB/zgz-aether" run > "$RIG/order-coll/run.log" 2>&1; then
	bad 'A launch onto an occupied main port must fail'
else
	ok 'A launch onto an occupied main port fails instead of half-starting'
fi
if python3 - "$RIG/order-coll/fault.json" <<'COLL'
import json, sys
fault = json.load(open(sys.argv[1]))
assert fault["stage"] == "bind" and fault["code"] == "E_BIND_COLLISION", fault
COLL
then ok 'The bind collision is recorded as a structured stage failure'
else bad 'No structured stage record for the bind collision'; fi
kill "$COLLSOCK" 2>/dev/null
wait "$COLLSOCK" 2>/dev/null
COLLSOCK=''

rig_report
