#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# The diagnostics bundle must be structured (every line parses), bounded,
# honest about missing sources, scrubbed of token-shaped runs, and blind to
# configuration secrets: it reads runtime state only.
. "$(dirname "$0")/rig.sh"
rig_setup
command -v python3 >/dev/null 2>&1 || { echo '  skip - the diagnostics bundle test needs python3'; rig_report; exit $?; }

mkdir -p "$ZGZ_RUN" "$ZGZ_ETC"
# A timeline with two identical error codes, one normal event and one
# planted token that must never reach the output.
printf '%s\n' \
	'2026-12-24 10:00:00 route_down p-main: exit check failed' \
	'2026-12-24 10:00:01 route_down p-main: exit check failed again' \
	'2026-12-24 10:00:02 route_enter p-main: verified, back in the balancer' \
	'2026-12-24 10:00:03 note p-main: bearer ghs_PLANTEDSECRET0123456789abcd used' \
	> "$ZGZ_RUN/events.log"
# A stage trail as zgz-aether writes it, plus secrets in the files the
# bundle must never open.
printf '%s\n' '{"stage":"launch","result":"ok","mode":"run","detail":"bind=10808"}' > "$ZGZ_RUN/aether-diag.ndjson"
printf '%s\n' '{"token":"MARKER_BRIDGE_SECRET_987654321"}' > "$ZGZ_ETC/bridge.json"
printf '%s\n' '{"password":"MARKER_BEST_SECRET_1234567890"}' > "$ZGZ_ETC/best.json"

BUNDLE="$RIG/bundle.ndjson"
if "$ZGZ_LIB/zgz-diag-bundle" > "$BUNDLE"; then
	ok 'the diagnostics bundle runs offline and exits 0'
else
	bad 'the diagnostics bundle failed'
fi

if python3 - "$BUNDLE" <<'PY'
import json, sys
lines = [l for l in open(sys.argv[1]) if l.strip()]
assert lines, "empty bundle"
for line in lines:
    json.loads(line)
assert lines[0].startswith('{"section":"meta"'), lines[0]
assert lines[-1].startswith('{"section":"end"}'), lines[-1]
assert 5 <= len(lines) <= 800, len(lines)
sections = {json.loads(l)["section"] for l in lines}
for want in ("meta", "routing", "marks", "listener", "stage", "timeline", "counts", "end"):
    assert want in sections, (want, sections)
PY
then ok 'every line parses, the bundle is bounded and all sections are present'
else bad 'the bundle is malformed, unbounded or missing a section'
fi

if grep -q '"family":"rule"' "$BUNDLE"; then
	ok 'the policy-rule snapshot is in the bundle'
else
	bad 'no policy-rule snapshot in the bundle'
fi

if grep -q '"section":"listener"' "$BUNDLE"; then
	ok 'the listening-socket snapshot is in the bundle'
else
	bad 'no listening-socket snapshot in the bundle'
fi

if grep -q '"route_down":2' "$BUNDLE"; then
	ok 'the timeline word counts tally the repeated error code'
else
	bad 'the word counts do not include route_down:2'
fi

if grep -q 'route_enter p-main: verified' "$BUNDLE"; then
	ok 'the event timeline carries the recorded events'
else
	bad 'the event timeline is missing'
fi

if grep -q 'PLANTEDSECRET' "$BUNDLE"; then
	bad 'a token-shaped run leaked into the bundle'
elif grep -q '<redacted>' "$BUNDLE"; then
	ok 'token-shaped runs are redacted before printing'
else
	bad 'no redaction pass is visible in a bundle that had a planted token'
fi

if grep -q 'MARKER_BRIDGE_SECRET\|MARKER_BEST_SECRET' "$BUNDLE"; then
	bad 'the bundle read a configuration secret'
else
	ok 'the bundle never opens bridge.json or best.json'
fi

if grep -q '"section":"stage"' "$BUNDLE" && grep -q '"record":{"stage":"launch"' "$BUNDLE"; then
	ok 'the Aether launch-stage trail is embedded as records'
else
	bad 'the launch-stage trail is missing from the bundle'
fi

if "$ZGZ_LIB/zgz-diag-bundle" > "$RIG/bundle2.ndjson" && [ -s "$RIG/bundle2.ndjson" ]; then
	ok 'a second run produces a bundle again (idempotent)'
else
	bad 'the second run of the bundle failed'
fi

rig_report
