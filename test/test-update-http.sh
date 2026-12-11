#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# gh_curl against a REAL curl talking to a real local HTTP server that answers
# with each failure the update path can meet. curl's `--fail` turns every HTTP
# error into exit status 22, so the stand-in tests in test-update-reach.sh can
# only say "22"; here the actual status (404, 429, 503, ...) decides what the
# updater does:
#
#   404 / 410      not retried, not sent through the proxy
#   429, 500-504   retried, bounded to three rounds, Retry-After honoured if short
#   403            retried only when the allowance is spent (x-ratelimit-remaining: 0)
#   401            not retried
#   transport      (refused, reset, body cut short) retried, bounded
#   proxy          its own failure is the one reported; credentials never logged
#
# Needs curl and python3. Without them it says so and passes nothing.

. "$(dirname "$0")/rig.sh"
rig_setup
command -v curl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "  skip - needs curl and python3"; exit 0; }
SRC="$RIG_SRC/package/zirgozar/files/zgz-cores"

warn() { echo "$1" >> "$RIG/warn.log"; }
sleep() { echo "$1" >> "$RIG/sleeps.log"; }
cfg() { _v="$(sed -n "s/^$1=//p" "$RIG/uci.conf" | tail -1)"; printf '%s' "${_v:-$2}"; }
ZGZ_RUN="$RIG/run"
eval "$(sed -n '/^gh_reason() {/,/^latest_tag() {/p' "$SRC" | sed '$d')"

# ----------------------------------------------------------------- the server
cat > "$RIG/srv.py" <<'PY'
import http.server, socketserver, sys, os, re
LOG = sys.argv[1]
state = {}
def hit(key):
    state[key] = state.get(key, 0) + 1
    return state[key]
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, body=b"", headers=()):
        self.send_response(code)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        path = self.path
        via = "PROXY " if path.startswith("http://") else ""
        if via: path = "/" + path.split("/", 3)[3]
        n = hit(path)
        open(LOG, "a").write(via + path + "\n")
        if path == "/ok": return self.reply(200, b"hello")
        if path in ("/404", "/410", "/401", "/403", "/451"): return self.reply(int(path[1:]), b"no")
        if path == "/flaky429": return self.reply(429, b"slow down", [("Retry-After", "1")]) if n <= 2 else self.reply(200, b"hello")
        if path == "/always429": return self.reply(429, b"slow down", [("Retry-After", "1")])
        if path == "/longwait": return self.reply(429, b"slow down", [("Retry-After", "3600")])
        if path == "/flaky503": return self.reply(503, b"busy") if n <= 1 else self.reply(200, b"hello")
        if path == "/always503": return self.reply(503, b"busy")
        if path == "/always500": return self.reply(500, b"oops")
        if path == "/501": return self.reply(501, b"nope")
        if path == "/ratelimit403": return self.reply(403, b"limit", [("X-RateLimit-Remaining", "0")]) if n <= 1 else self.reply(200, b"hello")
        if path == "/short":
            self.send_response(200); self.send_header("Content-Length", "1000"); self.end_headers()
            self.wfile.write(b"only ten b"); self.wfile.flush(); self.close_connection = True; return
        if path == "/reset":
            self.close_connection = True; self.connection.close(); return
        self.reply(200, b"hello")
class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True
s = S(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
PY
python3 "$RIG/srv.py" "$RIG/hits.log" > "$RIG/srv.port" 2>/dev/null &
SRVPID=$!
trap 'kill $SRVPID 2>/dev/null' EXIT INT TERM
_i=0; while [ ! -s "$RIG/srv.port" ] && [ "$_i" -lt 50 ]; do command sleep 0.1; _i=$((_i + 1)); done
PORT="$(cat "$RIG/srv.port")"
[ -n "$PORT" ] || { echo "  FAIL - the test server did not start"; exit 1; }
# a port nothing listens on
DEAD="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
U="http://127.0.0.1:$PORT"
export ZGZ_TEST_ALLOW_HTTP=1
# production default: plain http must be refused by gh_curl (no downgrade)
reset; OUT="$(ZGZ_TEST_ALLOW_HTTP=0 gh_curl "$U/x")"; RC=$?
if [ "$RC" != 0 ] && [ -z "$OUT" ]; then ok 'plain http is refused unless the test-only switch is set'; else bad "plain http was not refused (rc=$RC)"; fi

reset() { : > "$RIG/hits.log"; : > "$RIG/sleeps.log"; : > "$RIG/warn.log"; rm -f "$ZGZ_RUN/update-diag" "$ZGZ_RUN/update-status"; }
hits() { grep -c "^$1\$" "$RIG/hits.log"; }
go() { # path -> sets OUT and RC
	OUT="$(gh_curl "$U$1")"; RC=$?
}
diag() { cat "$ZGZ_RUN/update-diag" 2>/dev/null; }

reset; go /ok
check "$OUT" hello 'a 200 returns the body'; check "$RC" 0 'and succeeds'
check "$(hits /ok)" 1 'with one request'
[ ! -e "$ZGZ_RUN/update-diag" ] && ok 'no failure note is left behind by a success' || bad 'stale update-diag after success'

# --- stable answers: never retried --------------------------------------------
for code in 404 410; do
	reset; go "/$code"
	check "$RC" 22 "HTTP $code fails"
	check "$(hits "/$code")" 1 "HTTP $code is asked once, not retried"
	check "$(wc -l < "$RIG/sleeps.log" | tr -d ' ')" 0 "HTTP $code does not wait"
	diag | grep -q "HTTP $code: not found" && ok "HTTP $code is recorded as 'not found', not as an outage" || bad "HTTP $code reason: $(diag)"
	check "$(cat "$ZGZ_RUN/update-status")" "$code" "the final status $code is kept for the updater"
done
reset; go /401
check "$(hits /401)" 1 'HTTP 401 is asked once'; diag | grep -q 'HTTP 401' && ok 'HTTP 401 is named' || bad "401: $(diag)"
reset; go /403
check "$(hits /403)" 1 'a plain HTTP 403 is asked once'; diag | grep -q 'HTTP 403' && ok 'HTTP 403 is named' || bad "403: $(diag)"
reset; go /451
check "$(hits /451)" 1 'HTTP 451 is asked once'
reset; go /501
check "$(hits /501)" 1 'HTTP 501 (not a transient error) is asked once'

# --- rate limit ------------------------------------------------------------------
reset; go /flaky429
check "$OUT" hello 'HTTP 429 twice then 200 succeeds'; check "$(hits /flaky429)" 3 'in three requests'
check "$(tr '\n' ' ' < "$RIG/sleeps.log")" '1 1 ' 'and it waited what Retry-After asked (1s), not its own schedule'
reset; go /always429
check "$RC" 22 'a permanent 429 fails'; check "$(hits /always429)" 3 'after exactly three requests (bounded)'
diag | grep -q 'HTTP 429: rate limited' && ok 'the final reason is HTTP 429' || bad "429 reason: $(diag)"
check "$(cat "$ZGZ_RUN/update-status")" 429 'status 429 is kept'
reset; go /longwait
check "$(hits /longwait)" 1 'a Retry-After of an hour is not waited for: one request'
diag | grep -q 'not waiting that long' && ok 'and the reason says so' || bad "longwait: $(diag)"
reset; go /ratelimit403
check "$OUT" hello 'a 403 that says the allowance is spent is retried and succeeds'; check "$(hits /ratelimit403)" 2 'in two requests'

# --- server errors -------------------------------------------------------------------
reset; go /flaky503
check "$OUT" hello 'HTTP 503 once then 200 succeeds'; check "$(hits /flaky503)" 2 'in two requests'
check "$(tr '\n' ' ' < "$RIG/sleeps.log")" '2 ' 'after the first backoff pause'
reset; go /always503
check "$(hits /always503)" 3 'a permanent 503 is asked three times'; check "$(tr '\n' ' ' < "$RIG/sleeps.log")" '2 4 ' 'with a doubling pause'
diag | grep -q 'HTTP 503: GitHub server error' && ok 'the final reason is HTTP 503' || bad "503: $(diag)"
reset; go /always500
check "$(hits /always500)" 3 'a permanent 500 is also bounded to three'

# --- transport failures ----------------------------------------------------------------
reset; OUT="$(gh_curl "http://127.0.0.1:$DEAD/x")"; RC=$?
check "$RC" 7 'a refused connection returns curl 7'
check "$(wc -l < "$RIG/sleeps.log" | tr -d ' ')" 2 'and is retried (two pauses, three tries)'
diag | grep -q 'connection refused' && ok 'the reason is "connection refused"' || bad "refused: $(diag)"
[ ! -s "$ZGZ_RUN/update-status" ] && ok 'no HTTP status is claimed when there was no HTTP answer' || bad 'a status was recorded for a transport failure'
reset; go /short
check "$RC" 18 'a body cut short is curl 18'; check "$(hits /short)" 3 'and is retried, bounded'
diag | grep -q 'incomplete download' && ok 'the reason is "incomplete download"' || bad "short: $(diag)"
reset; go /reset
check "$(hits /reset)" 3 'a connection dropped without a reply is retried, bounded'
reset; OUT="$(gh_curl "http://nonexistent-host.invalid/x")"; RC=$?
diag | grep -q 'name lookup failed' && ok 'a DNS failure is named' || bad "dns: $(diag)"

# --- the proxy -----------------------------------------------------------------------------
rig_set update_proxy "http://127.0.0.1:$PORT"
reset; OUT="$(gh_curl "http://127.0.0.1:$DEAD/ok")"; RC=$?
check "$OUT" hello 'direct refused, the proxy answers: success'
check "$(grep -c '^PROXY /ok$' "$RIG/hits.log")" 1 'and it really went through the proxy'

reset; go /404
check "$(grep -c '^PROXY' "$RIG/hits.log")" 0 'a 404 is not sent through the proxy as well'
check "$(hits /404)" 1 'and not repeated'

rig_set update_proxy "http://127.0.0.1:$DEAD"
reset; go /always503
d="$(diag)"
case "$d" in *"direct: HTTP 503"*"via http://127.0.0.1:$DEAD: connection refused"*) ok 'both failures are recorded: the direct 503 and the proxy refusing' ;; *) bad "proxy note: $d" ;; esac
check "$(cat "$ZGZ_RUN/update-status" 2>/dev/null)" '' 'the last failure was the proxy'"'"'s, so no HTTP status is claimed'
check "$RC" 7 "the returned status is the proxy's failure (7), not the earlier direct 22"
check "$(hits /always503)" 3 'direct attempts stay bounded with a proxy configured'

rig_set update_proxy "http://alice:s3cretpw@127.0.0.1:$DEAD"
reset; go /always503
if grep -q 's3cretpw\|alice' "$RIG/warn.log" "$ZGZ_RUN/update-diag" 2>/dev/null; then bad 'proxy credentials leaked into the log or the diagnostics'; else ok 'proxy credentials are in neither the log nor the diagnostics'; fi
grep -q "via http://127.0.0.1:$DEAD" "$ZGZ_RUN/update-diag" && ok 'the proxy is still identified by host and port' || bad "redacted proxy note: $(diag)"
sed -i '/^update_proxy=/d' "$RIG/uci.conf"

# --- never success without the release ----------------------------------------------------
check "$(printf '%s' "$(sed -n '/^ver_older() {/,/^}/p' "$SRC")" | grep -c ver_older)" 1 'ver_older is defined'
old() { ver_older "$1" "$2" && echo older || echo not-older; }
check "$(old 5.8.12-r2 5.9.18-r2)" older '5.8.12-r2 is older than 5.9.18-r2'
check "$(old 5.9.18-r2 5.8.12-r2)" not-older '5.9.18-r2 is not older than 5.8.12-r2'
check "$(old 5.9.18-r1 5.9.18-r2)" older 'r1 is older than r2'
check "$(old 5.9.18-r2 5.9.18-r2)" not-older 'the same release is not older (handled as "same")'
check "$(old 5.9.18-r2 5.10.0-r1)" older '5.9.18 is older than 5.10.0 (numeric, not lexical)'
check "$(old v5.9.18-r2 5.9.18-r2)" not-older 'a leading v is ignored'
grep -q 'ver_older "\$_new" "\$_have"' "$SRC" && ok 'install_self refuses an older release over a newer installation' || bad 'install_self does not check for a downgrade'
grep -q 'update_allow_downgrade' "$SRC" && ok 'a downgrade needs the explicit update_allow_downgrade switch' || bad 'no explicit downgrade switch'
grep -q 'No published release was found in' "$SRC" && ok 'a repository with no release is reported as such (HTTP 404), not as "unreachable"' || bad 'no 404 message in install_self'
grep -q 'No published release was found in \$SELF_REPO (HTTP \$_st)' "$SRC" && ok 'the no-release message reports the real HTTP status (404 or 410), not a hard-coded 404' || bad 'no-release message does not use the real status'
grep -q 'self_fail "GitHub could not be reached."' "$SRC" && ok 'with no answer at all the update still fails' || bad 'the unreachable case no longer fails'
rig_report
