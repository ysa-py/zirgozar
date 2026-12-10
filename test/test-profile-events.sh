#!/bin/sh
#
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# Route event history: `zgz-profile events`.
#
# The monitor writes one line per thing it did - a route leaving the balancer,
# a quarantine, a restart, a re-arm - and `events` was the last fifty lines and
# nothing else. That is fine to read when everything is happening now and
# useless when the question is "what happened to that route this morning".
#
# What must hold: no argument still means exactly the last fifty lines; a
# number means the last N; a word selects the lines that mention it; `json` is
# well-formed for anything that reads it (parsed here, not eyeballed); and a
# log that is missing, empty or full of rotated history never breaks a caller.
#
# Run as: sh test/test-profile-events.sh

. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"
P="$ZGZ_LIB/zgz-profile"
EV="$ZGZ_RUN/workers/events.log"

# The monitor's own writer, so the format under test is the format that is
# produced. (date is the real one; the timestamps are the ones in the file.)
printf '{\"type\":\"aether\",\"id\":\"a1\",\"protocol\":\"masque\",\"transport\":\"h2\",\"scan\":\"balanced\",\"ip\":\"v4\"}' > "$ZGZ_ETC/bridge.json"
rig_set enabled 1
rig_set aether_profile c
rig_set profile_c_mode dual-chain

seed() { # count
	mkdir -p "$(dirname "$EV")"
	: > "$EV"
	_i=0
	while [ "$_i" -lt "$1" ]; do
		_i=$((_i + 1))
		case $((_i % 3)) in
			0) printf '2026-12-10 10:%02d:00 route_down p-main: exit check failed\n' "$((_i % 60))" >> "$EV" ;;
			1) printf '2026-12-10 10:%02d:00 quarantine p-app: three failures in a row\n' "$((_i % 60))" >> "$EV" ;;
			2) printf '2026-12-10 10:%02d:00 restart c-tor: worker respawned\n' "$((_i % 60))" >> "$EV" ;;
		esac
	done
}

echo "== no argument is what it always was"
seed 120
check "$("$P" events | wc -l | tr -d ' ')" 50 'still the last fifty lines'
check "$("$P" events | tail -1)" "$(tail -1 "$EV")" 'and the newest of them is last'

echo "== a number is how many"
check "$("$P" events 5 | wc -l | tr -d ' ')" 5 'events 5 is five lines'
check "$("$P" events 5)" "$(tail -5 "$EV")" 'the newest five, in order'
check "$("$P" events 500 | wc -l | tr -d ' ')" "120" 'more than the file holds is the whole file'
check "$("$P" events 0 | wc -l | tr -d ' ')" 50 'zero is not a count, so the default stands'

echo "== a word selects"
check "$("$P" events quarantine | wc -l | tr -d ' ')" 40 'only the quarantine lines'
check "$("$P" events quarantine | grep -vc 'quarantine')" 0 'nothing else comes with them'
check "$("$P" events quarantine 3 | wc -l | tr -d ' ')" 3 'a word and a number combine'
check "$("$P" events p-app | wc -l | tr -d ' ')" 40 'a route tag works the same way'
check "$("$P" events nosuchroute | wc -l | tr -d ' ')" 0 'a word nobody wrote selects nothing'

echo "== json"
out="$("$P" events 3 json)"
case "$out" in \[*\]) ok 'the answer is an array' ;; *) bad "not an array: $out" ;; esac
if command -v python3 >/dev/null 2>&1; then
	printf '%s' "$out" | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert len(d) == 3, len(d)
for e in d:
    assert set(e) == {"time", "kind", "message"}, e
    assert len(e["time"]) == 19 and e["time"][4] == "-", e
    assert e["kind"] in ("route_down", "quarantine", "restart"), e
    assert e["message"].strip(), e
' >/dev/null 2>&1 && ok 'three well-formed events with time, kind and message' || bad "not parseable: $out"
	printf '%s' "$("$P" events quarantine json)" | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d and all(e["kind"] == "quarantine" for e in d), d[:1]
' >/dev/null 2>&1 && ok 'the pattern applies to the JSON form too' || bad 'the pattern was ignored in the JSON form'
else
	echo "  skip - no python3 to parse with"
fi
# Through a file, not a pipe into head: head closes the pipe after one byte and
# the writer is left reporting a broken pipe.
"$P" events json > "$RIG/e.json" 2>"$RIG/e.err"
check "$(cut -c1 "$RIG/e.json")" '[' 'an empty selection is still valid JSON'
check "$(cat "$RIG/e.err")" '' 'and the writer was not left with a broken pipe'
: > "$EV"
check "$("$P" events json)" '[]' 'an empty log is an empty array'
check "$("$P" events | wc -l | tr -d ' ')" 0 'and an empty text answer, not an error'

echo "== a log that is not there"
rm -f "$EV"
check "$("$P" events json)" '[]' 'a missing log is an empty array'
out="$("$P" events 2>&1)"; rc=$?
check "$rc" 0 'and the text form exits cleanly'
check "$out" '' 'with nothing on stdout or stderr'

echo "== what the monitor writes is what events reads"
printf '2026-12-10 11:00:00 route_enter p-main: verified, back in the balancer\n' >> "$EV"
"$P" events 1 json | python3 -c '
import json, sys
e = json.load(sys.stdin)[0]
assert e["kind"] == "route_enter", e
assert e["message"].startswith("p-main:"), e
' >/dev/null 2>&1 && ok 'a real monitor line splits into time, kind and message' || bad 'a real monitor line did not split'

rig_report
