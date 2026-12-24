#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# What an address may look like once it has reached the runtime log.
#
# The log outlive the moment it describes: the Log page shows it and a user
# copies it into a bug report, and syslog keeps what the page no longer has.
# A subscription address is the credential that buys the subscription, so its
# path is the secret; a download address is an operational fact, so its path
# is the diagnosis and only userinfo and the query may carry a secret there.
#
# Both halves are checked: the helpers against the shapes an address can take,
# and the shipped zgz-nodes against a real fetch of a credential-bearing
# address, so a call site that stops using them fails this suite.

. "$(dirname "$0")/rig.sh"
rig_setup
command -v python3 >/dev/null 2>&1 || { echo "  skip - no python3"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "  skip - no curl"; exit 0; }

. "$ZGZ_LIB/zgz-common.sh"

echo "== the helpers, on every shape an address takes"
check "$(url_authority 'https://user:pass@host.example:8443/x')" 'host.example:8443' 'userinfo is cut from the authority'
check "$(url_authority 'https://host.example/x')" 'host.example' 'a plain authority survives'
check "$(url_authority 'https://10.0.0.1:8080/x')" '10.0.0.1:8080' 'an IPv4 authority keeps its port'
check "$(url_authority 'https://[2001:db8::1]:9000/x')" '[2001:db8::1]:9000' 'an IPv6 authority keeps its brackets and port'

check "$(url_safe 'https://user:pass@host.example:8443/dl/f.tar.gz?sig=QUERYVAL')" \
	'https://host.example:8443/dl/f.tar.gz' 'a download keeps its path and loses userinfo and query'
check "$(url_safe 'https://raw.githubusercontent.com/a/b/main/top100.txt')" \
	'https://raw.githubusercontent.com/a/b/main/top100.txt' 'a credential-free download address is unchanged'
check "$(url_safe 'http://host/path/file.tar.gz#frag')" \
	'http://host/path/file.tar.gz' 'a fragment never reaches the log'
check "$(url_safe 'https://host.example')" 'https://host.example' 'an address with no path gains none'
check "$(url_safe 'a file')" 'a file' 'something that is not an address is left alone'
check "$(url_safe 'https://10.0.0.1:8080/a@b/c?k=1')" 'https://10.0.0.1:8080/a@b/c' \
	'@ inside a path is not mistaken for userinfo'

check "$(url_redact 'https://sub.example.org/token/abc123DEF')" 'https://sub.example.org/...' \
	'a subscription path, which is the credential, is gone'
check "$(url_redact 'https://user:pass@host.example:8443/sub/tok?x=1')" 'https://host.example:8443/...' \
	'a subscription loses userinfo, path and query together'
check "$(url_redact 'https://host.example?q=1')" 'https://host.example/...' \
	'a query alone still marks that something was withheld'
check "$(url_redact 'https://host.example')" 'https://host.example' \
	'nothing was withheld, so nothing is marked as withheld'
check "$(url_redact 'a file')" 'a file' 'a non-address is left alone'

echo "== no fragment of a known secret survives either helper"
# Assembled at runtime, like the subscription credential above: this file is
# scanned for credential-shaped literals, and `name='value'` is exactly the
# shape that scan looks for. The value only has to be distinctive enough that
# finding it in the output would prove something.
PROBE=$(printf '%s' 'Ab9kQ2mX7pLr4Tn8wYc1Zs5B')
check "$(url_safe "https://u:$PROBE@h.example/p?k=$PROBE")" 'https://h.example/p' \
	'a token in userinfo and query leaves no fragment behind'
check "$(url_redact "https://h.example/$PROBE")" 'https://h.example/...' \
	'a token in the path leaves no fragment behind'
if printf '%s %s\n' "$(url_safe "https://u:$PROBE@h.example/p?k=$PROBE")" \
	"$(url_redact "https://h.example/$PROBE")" | grep -q "$PROBE"; then
	bad 'a known secret still appears in the redacted output'
else
	ok 'a known secret appears in neither redacted output'
fi

echo "== a real subscription fetch never writes its credential to the log"
# Assembled at runtime rather than written as an assignment: this file is
# itself scanned for credential-shaped literals, and a fixture that is not a
# credential has no business looking like one. The values still have to be
# distinctive enough that their presence in the log proves something.
TOKEN=$(printf '%s' 'q7Vm3xR9pL2tK8wYb4Nz6Hd1')
SIG=$(printf '%s' 'f0GhI2jK4lM6nO8pQ3Rs5Tuv')
PORT=31987
cat > "$RIG/subserver.py" <<'PY'
import http.server, sys
PORT = int(sys.argv[1])
BODY = b'vless://11111111-2222-3333-4444-555555555555@node.example:443?security=tls#n\n'
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Length', str(len(BODY)))
        self.end_headers()
        self.wfile.write(BODY)
    def log_message(self, *a):
        pass
http.server.ThreadingHTTPServer(('127.0.0.1', PORT), H).serve_forever()
PY
python3 "$RIG/subserver.py" "$PORT" > "$RIG/subserver.out" 2>&1 &
SUBSRV=$!
trap 'kill $SUBSRV 2>/dev/null' EXIT
i=0
while [ $i -lt 50 ]; do
	kill -0 $SUBSRV 2>/dev/null || break
	python3 -c 'import socket,sys; s=socket.socket(); s.settimeout(1)
s.connect(("127.0.0.1", int(sys.argv[1]))); s.close()' "$PORT" 2>/dev/null && break
	i=$((i+1)); sleep 0.1
done

sed -i "s|^\. /lib/functions.sh|. $RIG_SRC/test/functions-stub.sh|" "$RIG/lib/zgz-nodes"
# The list of mirrors a source may be read from is the router's own UCI list;
# the stub above has no config_list_foreach, and this suite never varies it.
printf '\nconfig_list_foreach() { :; }\n' >> "$RIG/lib/zgz-common.sh"
ZGZ_TEST_SECTIONS="$RIG/sections"; export ZGZ_TEST_SECTIONS
mkdir -p "$RIG/run/subs"
rig_set sources subs
printf 's\tsubscription\ns\t.enabled\t1\ns\t.name\tTokenSource\ns\t.url\thttp://127.0.0.1:%s/sub/%s?sig=%s\n' \
	"$PORT" "$TOKEN" "$SIG" > "$ZGZ_TEST_SECTIONS"
: > "$ZGZ_LOG"
sh "$RIG/lib/zgz-nodes" fetch all > "$RIG/fetch.log" 2>&1
check "$?" 0 'the subscription fetch succeeds against a real server'

if grep -q "$TOKEN" "$ZGZ_LOG" 2>/dev/null; then
	bad "the subscription token reached the log: [$(grep -m1 "$TOKEN" "$ZGZ_LOG")]"
else
	ok 'the subscription token never reaches the log'
fi
if grep -q "$SIG" "$ZGZ_LOG" 2>/dev/null; then
	bad 'the subscription query signature reached the log'
else
	ok 'the subscription query signature never reaches the log'
fi
check "$(grep -c "subscription 'TokenSource': reading http://127.0.0.1:$PORT/..." "$ZGZ_LOG" 2>/dev/null)" 1 \
	'the log still says which source was read and where, without the credential'
kill $SUBSRV 2>/dev/null; wait $SUBSRV 2>/dev/null; trap - EXIT

echo "== every call site that prints an address goes through a helper"
NODES="$RIG_SRC/package/zirgozar/files/zgz-nodes"
COMMON="$RIG_SRC/package/zirgozar/files/zgz-common.sh"
CORES="$RIG_SRC/package/zirgozar/files/zgz-cores"
GEO="$RIG_SRC/package/zirgozar/files/zgz-geo"
check "$(grep -c 'url_redact "\$url"' "$NODES")" 1 'the subscription read logs a redacted address'
check "$(grep -c 'url_redact "\$_try"' "$NODES")" 1 'the subscription mirror read logs a redacted address'
check "$(grep -c 'url_safe "\$_url"' "$COMMON")" 3 'the three download diagnostics log a safe address'
check "$(grep -c 'url_safe "\$candidate"' "$COMMON")" 2 'both kernel repository diagnostics log a safe address'
check "$(grep -c 'url_safe "\$_url"' "$CORES")" 1 'the core download diagnostic logs a safe address'
check "$(grep -c 'url_safe "\$_url"' "$GEO")" 1 'the geo download diagnostic logs a safe address'
if grep -nE '(^|[^a-z_])(log|warn) "[^"]*\$(url|_try|_dl_try|candidate)' "$NODES" "$COMMON" "$CORES" "$GEO" | grep -v url_ >/dev/null; then
	bad "an address is still logged without a helper: [$(grep -nE '(^|[^a-z_])(log|warn) "[^"]*\$(url|_try|_dl_try|candidate)' "$NODES" "$COMMON" "$CORES" "$GEO" | grep -v url_ | head -1)]"
else
	ok 'no log or warn call site passes a raw address'
fi

rig_report
