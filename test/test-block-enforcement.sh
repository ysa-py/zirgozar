#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# The blocking outbound really blocks. A configuration that parses is not a
# configuration that filters: official Xray v26.11.9 and Xray-patterniha
# 26.11.20 accept a freedom `firewall` rule list and ignore it, so the block
# outbound would have become a plain freedom dial - a fail-open dressed up as
# a fail-closed rule. This suite takes the outbound zgz-mkconfig actually
# writes, runs it against a real core and real sockets, and requires:
#
#   * the schema the generator chose is one the core enforces
#   * a permitted destination still transfers (positive control)
#   * a blocked destination does not, and the server behind it never sees a
#     connection - which is what separates "blocked" from "the client got an
#     error somewhere else"
#   * the harness itself can detect a non-blocking outbound, by running the
#     same scenario with plain freedom and requiring it to reach
#   * the dispatcher really selected the block outbound
#   * a destination with no rule of its own still ends up blocked
#   * a route pointing at an outbound that does not exist is refused
#   * a balancer with no usable member blocks instead of dialling direct
#   * a failed primary falls back to the block outbound, not to direct
#   * a DNS query on the gated path is not answered
#   * UDP to a blocked port never reaches its endpoint
#   * IPv6 behaves the same, where the host has it
#   * restarting the core does not change any of that
#
# Needs an Xray binary: RIG_XRAY=/path/to/xray. Without one it says so and
# passes nothing.

. "$(dirname "$0")/rig.sh"
rig_setup
XRAY="${RIG_XRAY:-$(command -v xray 2>/dev/null)}"
if [ -z "$XRAY" ] || [ ! -x "$XRAY" ]; then echo "  skip - no xray binary (set RIG_XRAY)"; exit 0; fi
. "$ZGZ_LIB/zgz-common.sh"

# --- the block outbound exactly as the product writes it
printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
printf '{"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":10808}]}}\n' > "$ZGZ_ETC/best.json"
printf 'protocol=aether\nhost=auto\nport=443\n' > "$ZGZ_ETC/best.meta"
rig_set enabled 1
if ! "$ZGZ_LIB/zgz-mkconfig" nogeo > "$RIG/gen.json" 2> "$RIG/gen.err"; then
	bad "zgz-mkconfig failed: $(tail -2 "$RIG/gen.err")"
	rig_report
	exit 1
fi

BLOCK_JSON="$(python3 - "$RIG/gen.json" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
hits = [o for o in cfg.get("outbounds", []) if o.get("tag") == "block"]
print(json.dumps(hits[0], separators=(",", ":")) if len(hits) == 1 else "")
PY
)"
if [ -z "$BLOCK_JSON" ]; then
	bad 'the generated configuration has no block outbound'
	rig_report
	exit 1
fi
case "$BLOCK_JSON" in
*'"firewall"'*|*'"blackhole"'*) ok "generator chose an enforcing block schema" ;;
*) bad "generator chose a schema no core enforces: $BLOCK_JSON" ;;
esac

# A balancer with no fallbackTag is a fail-open: Xray's dispatcher answers
# from the default outbound when the balancer has nothing to give. Every
# balancer zgz-mkconfig writes must therefore name a fallback, and the
# runtime cases below prove that the fallback is what decides the outcome.
BALANCER_JSON="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("routing",{}).get("balancers",[])))' "$RIG/gen.json")"
if [ "$BALANCER_JSON" = "[]" ]; then
	ok "this profile generates no balancer to audit"
elif python3 -c 'import json,sys; bs=json.loads(sys.argv[1]); bt=json.loads(sys.argv[2])["tag"]; bad=[b.get("tag") for b in bs if not b.get("fallbackTag")]; sys.exit(1 if bad else 0)' "$BALANCER_JSON" "$BLOCK_JSON"; then
	ok "every generated balancer names a fallback outbound"
else
	bad "a generated balancer has no fallbackTag: $BALANCER_JSON"
fi

XRAY="$XRAY" BLOCK_JSON="$BLOCK_JSON" python3 - > "$RIG/matrix.out" 2>&1 <<'PY'
import json, os, socket, subprocess, sys, threading, time

XRAY = os.environ["XRAY"]
BLOCK = json.loads(os.environ["BLOCK_JSON"])
BTAG = BLOCK["tag"]
HOST = "127.0.0.1"
ALLOW, FORBID, DEAD = 18471, 18472, 18473
UDPPORT, UDPPORT_OK, DNSQ, DNSLISTEN = 18474, 18479, 18475, 18476
SOCKS = 11471
fails = 0

def ok(name, cond, detail=""):
    global fails
    if not cond:
        fails += 1
    print(("ok   - " if cond else "FAIL - ") + name + ((": " + str(detail)) if detail else ""))

def ipv6_ok():
    try:
        s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        s.bind(("::1", 0)); s.close(); return True
    except Exception:
        return False

class Srv(threading.Thread):
    def __init__(self, host, port, udp=False):
        super().__init__(daemon=True)
        self.host, self.port, self.n, self.stop = host, port, 0, False
        if udp:
            fam = socket.AF_INET6 if ":" in host else socket.AF_INET
            self.s = socket.socket(fam, socket.SOCK_DGRAM)
            self.s.bind((host, port)); self.s.settimeout(0.3)
        else:
            fam = socket.AF_INET6 if ":" in host else socket.AF_INET
            self.s = socket.socket(fam, socket.SOCK_STREAM)
            self.s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if fam == socket.AF_INET6:
                self.s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            self.s.bind((host, port)); self.s.listen(16)
        self.udp = udp
    def run(self):
        while not self.stop:
            try:
                if self.udp:
                    d, a = self.s.recvfrom(4096)
                else:
                    self.s.settimeout(0.3); c, _ = self.s.accept()
            except Exception:
                continue
            self.n += 1
            try:
                if self.udp:
                    self.s.sendto(b"pong", a)
                else:
                    c.recv(4096)
                    c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello")
                    c.close()
            except Exception:
                pass
    def close(self):
        self.stop = True
        try: self.s.close()
        except Exception: pass

allow = Srv(HOST, ALLOW); allow.start()
forbid = Srv(HOST, FORBID); forbid.start()
udpsrv = Srv(HOST, UDPPORT, udp=True); udpsrv.start()
udpok = Srv(HOST, UDPPORT_OK, udp=True); udpok.start()
dnssrv = Srv(HOST, DNSLISTEN, udp=True); dnssrv.start()

def socks_get(port, host=HOST, timeout=5, socks_host=HOST):
    try:
        s = socket.create_connection((socks_host, SOCKS), timeout)
        s.settimeout(timeout)
        s.sendall(b"\x05\x01\x00")
        if s.recv(2) != b"\x05\x00":
            s.close(); return False, "greeting"
        if ":" in host:
            s.sendall(b"\x05\x01\x00\x04" + socket.inet_pton(socket.AF_INET6, host)
                      + port.to_bytes(2, "big"))
        else:
            s.sendall(b"\x05\x01\x00\x01" + socket.inet_aton(host) + port.to_bytes(2, "big"))
        # A SOCKS5 reply is 10 bytes for IPv4, 22 for IPv6 and variable for
        # a domain - reading a fixed 10 leaves the tail of an IPv6 reply in
        # the stream, where the HTTP read then mistakes it for a response.
        r = b""
        while len(r) < 4:
            chunk = s.recv(4 - len(r))
            if not chunk:
                break
            r += chunk
        if len(r) >= 4:
            # bytes after VER/REP/RSV/ATYP: IPv4 addr+port, IPv6 addr+port
            need = {1: 6, 4: 18}.get(r[3], 0)
            while len(r) < 4 + need:
                chunk = s.recv(4 + need - len(r))
                if not chunk:
                    break
                r += chunk
        if len(r) < 2 or r[1] != 0:
            s.close(); return False, "connect=" + (r.hex() if r else "none")
        s.sendall(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        d = s.recv(4096)
        s.close()
        return (b"200" in d), (d[:30].decode(errors="replace") if d else "empty")
    except Exception as e:
        return False, f"{type(e).__name__}"

def base_cfg(block, rules=None, outbounds=None, balancers=None):
    c = {
        "log": {"loglevel": "info"},
        "inbounds": [{"tag": "s", "listen": HOST, "port": SOCKS, "protocol": "socks",
                      "settings": {"auth": "noauth", "udp": True}}],
        "outbounds": outbounds or [{"tag": "direct", "protocol": "freedom"}, block],
        "routing": {"rules": rules if rules is not None else [
            {"type": "field", "port": str(FORBID), "outboundTag": block["tag"]},
            {"type": "field", "network": "tcp,udp", "outboundTag": "direct"},
        ]},
    }
    if balancers:
        c["routing"]["balancers"] = balancers
    return c

def start(cfg, name, listen_host=HOST):
    wd = f"/tmp/zgz-block-{os.getpid()}-{name}"
    os.makedirs(wd, exist_ok=True)
    p = os.path.join(wd, "c.json")
    json.dump(cfg, open(p, "w"))
    logf = open(os.path.join(wd, "x.log"), "w")
    proc = subprocess.Popen([XRAY, "run", "-config", p], stdout=logf,
                            stderr=subprocess.STDOUT)
    for _ in range(80):
        time.sleep(0.2)
        try:
            socket.create_connection((listen_host, SOCKS), 0.3).close(); break
        except Exception:
            continue
    else:
        proc.terminate(); logf.close()
        ok(f"{name}: core started", False, "no socks listener")
        return None, None
    time.sleep(0.4)
    return proc, logf

def stop(proc, logf):
    if proc is None:
        return ""
    proc.terminate()
    try: proc.wait(timeout=6)
    except Exception: proc.kill()
    logf.close()
    return open(logf.name, errors="replace").read()

def drive(name, cfg, blocked, detour, run_test=True):
    """Start, probe, stop. Returns the core log."""
    if run_test:
        wd = f"/tmp/zgz-block-{os.getpid()}-{name}"
        os.makedirs(wd, exist_ok=True)
        p = os.path.join(wd, "c.json"); json.dump(cfg, open(p, "w"))
        t = subprocess.run([XRAY, "run", "-test", "-config", p],
                           capture_output=True, text=True, timeout=40)
        out = t.stdout + t.stderr
        ok(f"{name}: core accepts the configuration", t.returncode == 0, out.strip()[-240:])
        warns = [l for l in out.splitlines() if "Warning" in l]
        ok(f"{name}: no deprecation warning", not warns, warns[:1])
        if t.returncode != 0:
            return ""
    proc, logf = start(cfg, name)
    if proc is None:
        return ""
    try:
        before_a = allow.n
        good, d1 = socks_get(ALLOW)
        ok(f"{name}: positive control - permitted traffic still transfers", good, d1)
        ok(f"{name}: positive control reached the server", allow.n - before_a >= 1,
           allow.n - before_a)
        before_b = forbid.n
        got, d2 = socks_get(FORBID)
        time.sleep(0.5)
        egress = forbid.n - before_b
        if blocked:
            ok(f"{name}: negative control - blocked destination fails", not got, d2)
            ok(f"{name}: no unintended egress - blocked server saw nothing",
               egress == 0, egress)
        else:
            ok(f"{name}: control reaches - the harness can detect pass-through",
               got, d2)
            ok(f"{name}: control increments the server counter", egress >= 1, egress)
        txt = stop(proc, logf)
        ok(f"{name}: dispatcher selected the expected outbound",
           f"taking detour [{detour}]" in txt and "non existing outTag" not in txt)
        return txt
    except Exception as e:
        stop(proc, logf)
        ok(f"{name}: harness ran", False, f"{type(e).__name__}: {e}")
        return ""

try:
    # 0. harness soundness: plain freedom must reach, or every "blocked"
    #    result below would be worthless.
    drive("harness", base_cfg({"tag": "block", "protocol": "freedom"}),
          blocked=False, detour="block")

    # 1. the schema the product actually writes
    drive("schema", base_cfg(BLOCK), blocked=True, detour=BTAG)

    # 2. a destination with no rule of its own: the catch-all is the block
    #    outbound, so "no route matched" must still mean "no traffic".
    drive("missing-route", base_cfg(BLOCK, rules=[
        {"type": "field", "port": str(ALLOW), "outboundTag": "direct"},
        {"type": "field", "network": "tcp,udp", "outboundTag": BTAG}]),
        blocked=True, detour=BTAG)

    # 3. a route that names an outbound which does not exist. Xray accepts
    #    the configuration and only refuses when the connection is
    #    dispatched, so the requirement is that it fails closed there: the
    #    destination must not silently fall through to the default outbound.
    bad_cfg = base_cfg(BLOCK, rules=[
        {"type": "field", "port": str(FORBID), "outboundTag": "ghost"},
        {"type": "field", "network": "tcp,udp", "outboundTag": "direct"}])
    proc, logf = start(bad_cfg, "invalid-route")
    if proc is not None:
        before_i = forbid.n
        got_i, det_i = socks_get(FORBID)
        time.sleep(0.5)
        ok("invalid-route: a dangling outbound tag refuses the connection",
           not got_i, det_i)
        ok("invalid-route: nothing reached the destination behind it",
           forbid.n - before_i == 0, forbid.n - before_i)
        itxt = stop(proc, logf)
        ok("invalid-route: the core says the outbound does not exist",
           "non existing outTag" in itxt)

    # 4. a balancer with no usable member. Xray's dispatcher falls back to
    #    the default outbound when a balancer has nothing to give, so a
    #    balancer without a fallbackTag is a fail-open by construction - this
    #    control proves it, which is the reason zgz-mkconfig writes
    #    fallbackTag on every balancer it generates.
    OBS = {"subjectSelector": ["primary"], "probeUrl": "http://127.0.0.1:1/",
           "probeInterval": "30s"}

    def balancer_cfg(fallback, member="no-such-member"):
        c = base_cfg(BLOCK, outbounds=[
            {"tag": "direct", "protocol": "freedom"}, BLOCK,
            {"tag": member, "protocol": "freedom",
             "settings": {"redirect": "127.0.0.1:1"}}],
            rules=[{"type": "field", "port": str(FORBID), "balancerTag": "zgz-b"},
                   {"type": "field", "network": "tcp,udp", "outboundTag": "direct"}])
        b = {"tag": "zgz-b", "selector": [member], "strategy": {"type": "leastPing"}}
        if fallback:
            b["fallbackTag"] = fallback
        c["routing"]["balancers"] = [b]
        c["observatory"] = OBS
        return c

    drive("balancer-no-fallback", balancer_cfg(None),
          blocked=False, detour="direct")
    drive("balancer-block-fallback", balancer_cfg(BTAG),
          blocked=True, detour=BTAG)

    # 5. a failed primary must fall back to the block outbound, not to direct
    drive("fallback", balancer_cfg(BTAG, member="primary"),
          blocked=True, detour=BTAG)

    # 6. a DNS query while no permitted route exists must not be answered
    dcfg = base_cfg(BLOCK, rules=[
        {"type": "field", "inboundTag": ["dok"], "outboundTag": BTAG},
        {"type": "field", "port": str(FORBID), "outboundTag": BTAG},
        {"type": "field", "network": "tcp,udp", "outboundTag": "direct"}])
    dcfg["inbounds"].append({"tag": "dok", "listen": HOST, "port": DNSQ,
                             "protocol": "dokodemo-door",
                             "settings": {"network": "udp, tcp", "address": HOST,
                                          "port": DNSLISTEN}})
    txt = drive("dns", dcfg, blocked=True, detour=BTAG)
    # ask the gated path directly and require silence
    proc, logf = start(dcfg, "dns-query")
    if proc is not None:
        before_d = dnssrv.n
        q = bytes.fromhex("000101000001000000000000076578616d706c6503636f6d00010001")
        u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.settimeout(2.5)
        try:
            u.sendto(q, (HOST, DNSQ))
            try:
                u.recvfrom(4096); answered = True
            except Exception:
                answered = False
        finally:
            u.close()
        time.sleep(0.4)
        ok("dns: a query on the gated path is not answered", not answered)
        ok("dns: the blocked resolver never saw the query",
           dnssrv.n - before_d == 0, dnssrv.n - before_d)
        stop(proc, logf)

    # 7. UDP to a blocked port never reaches its endpoint
    ucfg = base_cfg(BLOCK, rules=[
        {"type": "field", "port": str(UDPPORT), "outboundTag": BTAG},
        {"type": "field", "port": str(FORBID), "outboundTag": BTAG},
        {"type": "field", "network": "tcp,udp", "outboundTag": "direct"}])
    proc, logf = start(ucfg, "udp")
    if proc is not None:
        def udp_probe(port, srv):
            before = srv.n
            s = socket.create_connection((HOST, SOCKS), 5); s.settimeout(5)
            s.sendall(b"\x05\x01\x00"); s.recv(2)
            s.sendall(b"\x05\x03\x00\x01" + socket.inet_aton(HOST) + b"\x00\x00")
            r = s.recv(10)
            out = (False, "no relay")
            if len(r) >= 10 and r[1] == 0:
                relay = (HOST, int.from_bytes(r[8:10], "big"))
                u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.settimeout(3)
                try:
                    u.sendto(b"\x00\x00\x00\x01" + socket.inet_aton(HOST)
                             + port.to_bytes(2, "big") + b"ping", relay)
                    try:
                        u.recvfrom(4096); out = (True, "echoed")
                    except Exception as e:
                        out = (False, type(e).__name__)
                finally:
                    u.close()
            else:
                out = (False, r.hex() if r else "none")
            time.sleep(0.5)
            s.close()
            return out, srv.n - before
        try:
            (got_ok, d_ok), saw_ok = udp_probe(UDPPORT_OK, udpok)
            ok("udp: a permitted UDP port still echoes", got_ok, d_ok)
            ok("udp: the permitted UDP endpoint saw the datagram", saw_ok >= 1, saw_ok)
            (got_no, d_no), saw_no = udp_probe(UDPPORT, udpsrv)
            ok("udp: a blocked UDP port gets no reply", not got_no, d_no)
            ok("udp: the blocked UDP endpoint never saw the datagram",
               saw_no == 0, saw_no)
        except Exception as e:
            ok("udp: scenario ran", False, f"{type(e).__name__}: {e}")
        stop(proc, logf)

    # 8. IPv6, where the host has it: one permitted v6 destination and one
    #    blocked v6 destination, so a positive and a negative control exist on
    #    the same address family.
    if ipv6_ok():
        v6ok = Srv("::1", 18477); v6ok.start()
        v6no = Srv("::1", 18478); v6no.start()
        v6cfg = base_cfg(BLOCK, rules=[
            {"type": "field", "port": "18478", "outboundTag": BTAG},
            {"type": "field", "network": "tcp,udp", "outboundTag": "direct"}])
        v6cfg["inbounds"][0]["listen"] = "::1"
        proc, logf = start(v6cfg, "ipv6", listen_host="::1")
        if proc is not None:
            before_ok = v6ok.n
            good6, det6 = socks_get(18477, host="::1", socks_host="::1")
            ok("ipv6: positive control - permitted IPv6 traffic transfers",
               good6 and v6ok.n - before_ok >= 1, f"{det6} server={v6ok.n - before_ok}")
            before_no = v6no.n
            got6, det6b = socks_get(18478, host="::1", socks_host="::1")
            time.sleep(0.5)
            ok("ipv6: negative control - blocked IPv6 destination fails",
               not got6, det6b)
            ok("ipv6: no unintended egress on IPv6",
               v6no.n - before_no == 0, v6no.n - before_no)
            stop(proc, logf)
        v6ok.close(); v6no.close()
    else:
        print("skip - this host has no usable IPv6 loopback")

    # 9. restarting the core must not change any of it
    drive("restart-a", base_cfg(BLOCK), blocked=True, detour=BTAG)
    drive("restart-b", base_cfg(BLOCK), blocked=True, detour=BTAG)

finally:
    allow.close(); forbid.close(); udpsrv.close(); udpok.close(); dnssrv.close()

print(f"\n{fails} failed")
sys.exit(1 if fails else 0)
PY
MATRIX_RC=$?

while IFS= read -r line; do
	case "$line" in
	"ok   - "*) ok "${line#ok   - }" ;;
	"FAIL - "*) bad "${line#FAIL - }" ;;
	"skip - "*) printf '  skip - %s\n' "${line#skip - }" ;;
	*) printf '%s\n' "$line" ;;
	esac
done < "$RIG/matrix.out"

if [ "$MATRIX_RC" -ne 0 ] && [ "$(grep -c '^FAIL - ' "$RIG/matrix.out")" -eq 0 ]; then
	bad "the enforcement harness itself failed (rc=$MATRIX_RC)"
fi
rig_report
