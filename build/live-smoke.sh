#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Xray live smoke test. It runs in the dedicated `live-smoke` CI job, exactly
# once per workflow execution, on an x86_64 runner (the only place where the
# downloaded x86_64 executable can run). It is also runnable by hand:
#
#     sh build/live-smoke.sh
#
# Accepting a configuration and being able to serve it are different things:
# on a real router the core once read the file, said nothing, stayed alive and
# never listened. So this starts the real core and looks for the sockets, then
# asks the statistics interface the same question the traffic page asks.
#
# Steps (each prints "== step N: ..." and the script exits non-zero on the
# first failure; diagnostics are always left in $SMOKE_DIAG):
#   1 resolve the official Xray version        5 validate the configuration
#   2 download the executable                  6 start the real process
#   3 verify architecture + executable bit     7 listening ports + statistics API
#   4 generate the test configuration          8 terminate cleanly
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCH=x86_64
DIAG="${SMOKE_DIAG:-$ROOT/live-smoke-diag}"
WORK="${SMOKE_WORK:-$ROOT/.live-smoke}"
PORTS_RE='[:.](1082|1053|10853)[[:space:]]'
XPID=''

mkdir -p "$DIAG" "$WORK"
: > "$DIAG/steps.log"

say()  { printf '%s\n' "$*" | tee -a "$DIAG/steps.log"; }

if [ "$(id -u)" -eq 0 ]; then SUDO=''; else SUDO='sudo'; fi

collect() {
	ss -lntup > "$DIAG/ss.txt" 2>&1 || true
	[ ! -f "$WORK/cfg.json" ] || cp "$WORK/cfg.json" "$DIAG/cfg.json"
	[ ! -f "$WORK/xray.log" ] || cp "$WORK/xray.log" "$DIAG/xray.log"
	[ ! -f "$WORK/test.log" ] || cp "$WORK/test.log" "$DIAG/config-test.log"
}

# SIGTERM, wait up to 10 s, and only then SIGKILL (which is reported as a failure).
stop_core() {
	[ -n "$XPID" ] || return 0
	if ! $SUDO kill -0 "$XPID" 2>/dev/null; then XPID=''; return 0; fi
	$SUDO kill -TERM "$XPID" 2>/dev/null || true
	i=0
	while [ "$i" -lt 10 ]; do
		$SUDO kill -0 "$XPID" 2>/dev/null || { XPID=''; return 0; }
		i=$((i + 1)); sleep 1
	done
	$SUDO kill -KILL "$XPID" 2>/dev/null || true
	XPID=''
	return 1
}
trap 'stop_core || true' EXIT

fail() { say "::error::live smoke test FAILED: $*"; collect; stop_core || true; exit 1; }

# ---- 1. which official release
say "== step 1: resolve the official Xray version"
want="${XRAY_VERSION:-}"
[ -n "$want" ] || want="$(sh "$ROOT/build/xray-version.sh")" || fail "cannot resolve the Xray version"
case "$want" in v[0-9]*) : ;; *) fail "unexpected Xray version '$want'" ;; esac
say "   official release: $want"

# ---- 2. fetch it (ensure_xray re-downloads when the cached version differs)
say "== step 2: download the executable"
# shellcheck disable=SC1091
. "$ROOT/build/packages.inc.sh"
XRAY_VERSION="$want" ensure_xray "$ROOT" "$ARCH" || fail "download failed"
BIN="$ROOT/prebuilt/$ARCH/xray"
ls -l "$BIN" | tee -a "$DIAG/steps.log"

# ---- 3. it must be what it claims to be, and runnable here
say "== step 3: verify architecture and permissions"
[ -s "$BIN" ] || fail "$BIN is missing or empty"
chmod +x "$BIN"
[ -x "$BIN" ] || fail "$BIN is not executable"
# ELF magic and e_machine 0x3e (x86-64), read without needing file(1)
magic="$(od -An -tx1 -N4 "$BIN" | tr -d ' \n')"
[ "$magic" = 7f454c46 ] || fail "not an ELF executable (magic $magic)"
machine="$(od -An -tx1 -j18 -N2 "$BIN" | tr -d ' \n')"
[ "$machine" = 3e00 ] || fail "not an x86-64 ELF (e_machine $machine)"
[ "$(uname -m)" = x86_64 ] || fail "runner is $(uname -m); this test needs an x86_64 runner"
"$BIN" version > "$WORK/version.txt" 2>&1 || fail "the executable does not run: $(cat "$WORK/version.txt")"
cp "$WORK/version.txt" "$DIAG/version.txt"
sed -n 1p "$WORK/version.txt" | tee -a "$DIAG/steps.log"
grep -q "${want#v}" "$WORK/version.txt" || fail "binary reports a different version than $want"

# ---- 4. the configuration the service would really generate
say "== step 4: generate the test configuration"
cat > "$WORK/best.json" <<'EOF'
{"protocol":"freedom"}
EOF
ZGZ_LIB="$ROOT/package/zirgozar/files" ZGZ_ETC="$WORK" ZGZ_RUN="$WORK" \
	sh "$ROOT/package/zirgozar/files/zgz-mkconfig" > "$WORK/cfg.json" || fail "zgz-mkconfig failed"
[ -s "$WORK/cfg.json" ] || fail "zgz-mkconfig produced an empty configuration"

# ---- 5. does the core accept it
say "== step 5: validate configuration compatibility"
"$BIN" run -test -config "$WORK/cfg.json" > "$WORK/test.log" 2>&1 || fail "the core rejected the configuration: $(tail -n 5 "$WORK/test.log")"
tail -n 2 "$WORK/test.log" | tee -a "$DIAG/steps.log"

# ---- 6. start it for real
say "== step 6: start the real process"
# Refuse to pass because something else already listens on our ports.
if ss -lntu 2>/dev/null | grep -qE "$PORTS_RE"; then fail "a required port is already in use before the start"; fi
$SUDO "$BIN" run -config "$WORK/cfg.json" > "$WORK/xray.log" 2>&1 &
XPID=$!

# ---- 7. it has to listen, and the statistics interface has to answer
say "== step 7: listening ports and statistics API"
i=0
while [ "$i" -lt 15 ]; do
	$SUDO kill -0 "$XPID" 2>/dev/null || fail "the core exited during start-up: $(tail -n 5 "$WORK/xray.log")"
	n="$(ss -lntu 2>/dev/null | grep -cE "$PORTS_RE" || true)"
	[ "$n" -gt 0 ] && break
	i=$((i + 1)); sleep 1
done
ss -lntu 2>/dev/null | grep -E "$PORTS_RE" | tee -a "$DIAG/steps.log" || fail "the core started but never listened"
for p in 1082 1053 10853; do
	ss -lntu 2>/dev/null | grep -qE "[:.]${p}[[:space:]]" || fail "required port $p is not listening"
done
say "   listening on the transparent proxy, DNS and statistics ports"

"$BIN" api statsquery --server=127.0.0.1:10853 > "$WORK/stats.txt" 2>&1 || fail "the statistics interface did not answer: $(tail -n 3 "$WORK/stats.txt")"
cp "$WORK/stats.txt" "$DIAG/stats.txt"
grep -q 'outbound>>>proxy>>>traffic' "$WORK/stats.txt" || fail "the statistics answer lacks outbound>>>proxy>>>traffic"
say "   the statistics interface answers with outbound>>>proxy>>>traffic"

# ---- 8. leave nothing behind
say "== step 8: terminate cleanly"
stop_core || fail "the core ignored SIGTERM for 10 s and had to be killed"
# $XPID was sudo's PID: sudo leaves as soon as it has forwarded the signal,
# while the core is still closing its sockets. So the proof of a clean stop is
# that the real process is gone and the ports are free, within a bounded wait.
i=0
while [ "$i" -lt 15 ]; do
	if ! pgrep -f "$BIN run -config $WORK/cfg.json" >/dev/null 2>&1 &&
	   ! ss -lntu 2>/dev/null | grep -qE "$PORTS_RE"; then break; fi
	i=$((i + 1)); sleep 1
done
if pgrep -f "$BIN run -config $WORK/cfg.json" >/dev/null 2>&1; then
	$SUDO pkill -KILL -f "$BIN run -config $WORK/cfg.json" 2>/dev/null || true
	fail "the core process was still running 15 s after SIGTERM"
fi
if ss -lntu 2>/dev/null | grep -qE "$PORTS_RE"; then fail "ports are still bound after termination"; fi
say "   the process exited and every port was released"
collect
say "LIVE SMOKE TEST PASSED ($want, $ARCH)"
