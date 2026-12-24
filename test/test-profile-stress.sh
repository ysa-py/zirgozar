#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Stress for the profile (FOLLOWUP-AUDIT.md §8.6): one hundred
# admission/removal cycles, concurrent reconciliation, a gate-transition
# race, corrupted state, and a memory ceiling. The other suites prove the
# behaviour of one operation; this one proves that repeating them, running
# them together, and feeding them damaged files does not drift.
#
# Every check reports a count. The suite passes when nothing fails.

. "$(dirname "$0")/rig.sh"
rig_setup
P="$ZGZ_LIB/zgz-profile"
W="$ZGZ_RUN/workers"

# --- the stand-in core: `api lso|ado|rmo` over one tag file, with a mode
# file deciding whether AddOutbound and RemoveOutbound are accepted. It is
# the same shape as the admission suite's: the product reads the JSON
# document, so the answer has to be the document.
TAGS="$RIG/core/tags"
CMODE="$RIG/core/mode"
: > "$TAGS"
echo accept > "$CMODE"
export ZGZ_FAKE_XRAY_TAGS="$TAGS" ZGZ_FAKE_XRAY_MODE="$CMODE"
export ZGZ_FAKE_XRAY_STICKY="$RIG/fake-sticky"
cat > "$RIG/core/xray" <<'FAKE'
#!/bin/sh
[ "$1" = api ] || exit 2
state="$ZGZ_FAKE_XRAY_TAGS"; modefile="$ZGZ_FAKE_XRAY_MODE"
[ -f "$state" ] || : > "$state"
mode() { cat "$modefile" 2>/dev/null || echo accept; }
case "$2" in
	lso)
		printf '{\n  "outbounds": [\n'
		_first=1
		while IFS= read -r t; do
			[ -n "$t" ] || continue
			[ "$_first" = 1 ] || printf ',\n'
			printf '    {"tag": "%s"}' "$t"
			_first=0
		done < "$state"
		printf '\n  ]\n}\n'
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
		grep -Fxq "$5" "$ZGZ_FAKE_XRAY_STICKY" 2>/dev/null && exit 0
		grep -Fxv "$5" "$state" > "$state.new" 2>/dev/null || true
		mv -f "$state.new" "$state"
		;;
	*) exit 2 ;;
esac
exit 0
FAKE
chmod +x "$RIG/core/xray"

# --- the profile the ticks work against: two routes behind a bridge.
rig_set enabled 1
rig_set profile c tor
rig_set profile d psiphon
rig_set route c_tor_reverse_out c tor on on
rig_set route c_psiphon_reverse_out d psiphon on on
printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
printf '{"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":10808}]}}\n' > "$ZGZ_ETC/best.json"
printf 'protocol=aether\nhost=auto\nport=443\n' > "$ZGZ_ETC/best.meta"
rig_set aether_profile c
rig_set profile_c_mode dual-reverse
rig_set profile_port_min 32220
rig_set profile_port_max 32299
rig_set route_probe_timeout 4
rig_set route_fail_threshold 1
rig_set route_recover_threshold 1
rig_set route_quarantine_secs 4
rig_set route_dns_failfast 1
if ! "$ZGZ_LIB/zgz-mkconfig" nogeo > "$RIG/gen.json" 2> "$RIG/gen.err"; then
	bad "zgz-mkconfig failed: $(tail -2 "$RIG/gen.err" | tr '\n' ' ')"
fi
mkdir -p "$W/routes"
# A tag of its own for the cycle loop. Its outbound file is a test fixture,
# exactly as the admission suite fixtures REPLICA_A's.
printf '{"outbounds":[{"tag":"STRESS_A"}]}\n' > "$W/routes/STRESS_A.outbound.json"

# --- the isolated resolver the DNS gate fronts.
cat > "$RIG/bin/dnsmasq" <<'RES'
#!/bin/sh
trap '' HUP
while :; do sleep 5; done
RES
chmod +x "$RIG/bin/dnsmasq"
printf 'servers-file=%s\n' "$ZGZ_RUN/resolver.servers" > "$ZGZ_RUN/resolver.conf"
"$RIG/bin/dnsmasq" --conf-file="$ZGZ_RUN/resolver.conf" &
DNSP=$!
echo "$DNSP" > "$ZGZ_RUN/resolver.pid"
trap 'kill $DNSP 2>/dev/null' EXIT
sleep 0.3

REG="$W/route-registry.tsv"
EVENTS="$W/events.log"
RTS="$W/routes.tsv"

# --- one hundred admission/removal cycles -------------------------------
# Each cycle must be admitted (a core that still holds the tag is refused,
# so an rc 0 without a listing change would not be possible) and then
# released; the log proves the enters happened rather than being skipped.
fails=0
i=0
while [ "$i" -lt 100 ]; do
	"$P" route-enter STRESS_A >/dev/null 2>&1 || fails=$((fails + 1))
	"$P" route-leave STRESS_A >/dev/null 2>&1 || fails=$((fails + 1))
	i=$((i + 1))
done
check "$fails" 0 'one hundred admission/removal cycles all report success'
entered="$(grep -c 're-entered balancing' "$EVENTS" 2>/dev/null || :)"
check "${entered:-0}" 100 'every cycle actually went through admission'
held="$(wc -l < "$TAGS" | tr -d ' ')"
check "${held:-x}" 0 'no tag is left held after the last removal'
leftovers="$(find "$W" -name '*.new' 2>/dev/null | wc -l | tr -d ' ')"
check "${leftovers:-x}" 0 'two hundred operations leave no intermediate file'
log_lines="$(wc -l < "$EVENTS" 2>/dev/null | tr -d ' ')"
if [ "${log_lines:-0}" -gt 500 ]; then
	bad "the event log grew to $log_lines lines in 200 operations"
else
	ok "the event log stayed bounded at $log_lines lines"
fi

# --- concurrent reconciliation -----------------------------------------
# Eight ticks at once: the single-flight lock lets them all exit 0, one of
# them does the work, and no reader can find a half-written row.
rc=0
pids=""
k=0
while [ "$k" -lt 8 ]; do
	("$P" tick > "$RIG/tick.$k.out" 2> "$RIG/tick.$k.err") &
	pids="$pids $!"
	k=$((k + 1))
done
for p in $pids; do
	wait "$p" || rc=$((rc + 1))
done
check "$rc" 0 'eight concurrent ticks all exit 0'
skipped="$(grep -l 'already running' "$RIG"/tick.*.err 2>/dev/null | wc -l | tr -d ' ')"
badrows="$(awk -F'\t' 'NF && NF != 14 {n++} END {print n+0}' "$REG" 2>/dev/null)"
check "${badrows:-x}" 0 'no partially written registry row after concurrent ticks'
if [ "${skipped:-8}" -lt 8 ]; then
	ok "at least one of eight concurrent ticks did the work ($skipped skipped)"
else
	bad "all eight concurrent ticks skipped; the lock never let one through"
fi
newleft="$(find "$W" -name '*.new' 2>/dev/null | wc -l | tr -d ' ')"
check "${newleft:-x}" 0 'concurrent ticks leave no intermediate file'

# --- gate-transition race ----------------------------------------------
# The gate is opened while readers sample its state and more follows run
# than the resolver can answer one at a time; then it is closed and the
# state file must have been replaced, not overwritten.
printf 'STRESS_A\tworker\t18081\tlive\t1\t20\t1\t0\t1%%\tbrowser\t127.0.0.1\t50\ta\tverified\n' > "$REG"
printf 'STRESS_A\n' >> "$TAGS"
: > "$RIG/samples.bad"
(
	n=0
	while [ "$n" -lt 300 ]; do
		s="$(sed -n 's/^state=//p' "$W/dns-gate" 2>/dev/null | tail -1)"
		r="$(sed -n 's/^reason=//p' "$W/dns-gate" 2>/dev/null | tail -1)"
		case "$s:$r" in
			:|open:*|closed:*|unavailable:*) ;;
			*) printf 'sample %s: state=[%s] reason=[%s]\n' "$n" "$s" "$r" >> "$RIG/samples.bad" ;;
		esac
		n=$((n + 1))
	done
) &
READER=$!
grc=0
g=0
while [ "$g" -lt 8 ]; do
	"$P" dns-gate follow >/dev/null 2>&1 || grc=$((grc + 1))
	g=$((g + 1))
done
wait "$READER" 2>/dev/null || :
check "$grc" 0 'eight gate follows all succeed under contention'
samples="$(wc -l < "$RIG/samples.bad" 2>/dev/null | tr -d ' ')"
check "${samples:-x}" 0 'every sampled gate state was a whole record'
state="$(sed -n 's/^state=//p' "$W/dns-gate" 2>/dev/null | tail -1)"
check "${state:-none}" open 'the gate opened for an eligible, admitted route'
gate_body="$(cat "$ZGZ_RUN/resolver.servers" 2>/dev/null || :)"
case "$gate_body" in
	*server=127.0.0.1#*) ok "the gate file carries the forwarder line" ;;
	*) bad "the gate file is not the open body: [$gate_body]" ;;
esac

ino_before="$(ls -i "$W/dns-gate" 2>/dev/null | cut -d' ' -f1)"
printf 'STRESS_A\tworker\t18081\tlive\t0\t20\t1\t0\t1%%\tbrowser\t127.0.0.1\t50\ta\tverified\n' > "$REG"
"$P" dns-gate follow >/dev/null 2>&1 || grc=$((grc + 1))
ino_after="$(ls -i "$W/dns-gate" 2>/dev/null | cut -d' ' -f1)"
check "$grc" 0 'closing the gate also succeeds'
if [ -n "$ino_before" ] && [ "$ino_before" != "$ino_after" ]; then
	ok "the gate state is replaced, not overwritten (inode $ino_before -> $ino_after)"
else
	bad "the gate state was overwritten in place (inode $ino_before)"
fi

# --- corrupted state ----------------------------------------------------
# A registry of garbage, a routes row cut in half, and a non-numeric
# counter: the tick has to repair what it owns and still exit 0.
printf 'not a registry\x00line\nshort\n' > "$REG"
printf 'STRESS_A\tworker\t18081\tlive\t1\t20\t1\t0\t1%%\tbrowser\t127.0.0.1\t50\ta\tver' > "$RTS"
crc=0
"$P" tick > /dev/null 2> "$RIG/corr.err" || crc=$?
check "$crc" 0 'the tick survives a corrupted registry and a truncated row'
badrows="$(awk -F'\t' 'NF && NF != 14 {n++} END {print n+0}' "$REG" 2>/dev/null)"
check "${badrows:-x}" 0 'the registry is rewritten with well-formed rows'
# routes.tsv carries six columns (tag, worker, port, weight, kind, carrier);
# the registry beside it carries fourteen. Both are rewritten whole.
badrows="$(awk -F'\t' 'NF && NF != 6 {n++} END {print n+0}' "$RTS" 2>/dev/null)"
check "${badrows:-x}" 0 'the routes table is rewritten with well-formed rows'

# --- memory ceiling -----------------------------------------------------
# The shell and its text tools must fit in a budget a small router has to
# spare. This is the script layer only: BUDGET.md's peak figure is a
# separate, hardware-measured claim and is not made here.
# POSIX leaves `ulimit -v` undefined; bash and BusyBox ash both implement it,
# the limit is applied inside a subshell, and a shell without it fails the
# ceiling with its own status instead of quietly not applying it.
mrc=0
# shellcheck disable=SC3045 # address-space ceiling, see the note above
( ulimit -v 131072 2>/dev/null && exec "$P" tick ) > "$RIG/mem.out" 2>&1 || mrc=$?
if [ "$mrc" -eq 0 ]; then
	ok "a full tick completes under a 128 MB address-space ceiling"
else
	bad "a tick under a 128 MB ceiling failed (rc=$mrc): $(tail -2 "$RIG/mem.out" | tr '\n' ' ')"
fi

rig_report
