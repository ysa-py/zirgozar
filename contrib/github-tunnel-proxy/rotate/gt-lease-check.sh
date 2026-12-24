#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# Validate a rotation state handoff as a lease/heartbeat bundle: the state
# must parse with one known rotation identity behind the cursor, and the
# heartbeat written by the rotate job must be inside its TTL. Prints exactly
# one JSON line - {"ok":true,...} or {"ok":false,"stage":"..."} - and exits
# non-zero on the first violated invariant. CI-side verification only; it
# never contacts the network and never holds a credential.
set -eu

DIR="${1:-}"
TTL="${2:-900}"
case "$DIR" in
	''|*[!A-Za-z0-9_./-]*)
		printf '%s\n' 'usage: gt-lease-check.sh <state-dir> [heartbeat-ttl-seconds]' >&2
		exit 2 ;;
esac
case "$TTL" in
	''|*[!0-9]*)
		printf '{"ok":false,"stage":"bad_ttl"}\n'
		exit 2 ;;
esac
if [ ! -d "$DIR" ] || [ ! -f "$DIR/state.json" ]; then
	printf '{"ok":false,"stage":"state_missing"}\n'
	exit 1
fi
if [ ! -f "$DIR/heartbeat" ]; then
	printf '{"ok":false,"stage":"heartbeat_missing"}\n'
	exit 1
fi
HB="$(cat "$DIR/heartbeat" 2>/dev/null || true)"
case "$HB" in
	''|*[!0-9]*)
		printf '{"ok":false,"stage":"heartbeat_malformed"}\n'
		exit 1 ;;
esac
NOW="$(date +%s)"
AGE=$((NOW - HB))
if [ "$AGE" -lt 0 ]; then
	printf '{"ok":false,"stage":"heartbeat_from_future","age":%s,"ttl":%s}\n' "$AGE" "$TTL"
	exit 1
fi
if [ "$AGE" -gt "$TTL" ]; then
	printf '{"ok":false,"stage":"heartbeat_stale","age":%s,"ttl":%s}\n' "$AGE" "$TTL"
	exit 1
fi
if ! python3 - "$DIR/state.json" <<'PY'
import json, sys

def fail(stage):
    print('{"ok":false,"stage":"%s"}' % stage)
    sys.exit(1)

try:
    state = json.load(open(sys.argv[1]))
except Exception:
    fail("state_malformed")
if not isinstance(state, dict) or "version" not in state:
    fail("state_malformed")
accounts = state.get("accounts")
if not isinstance(accounts, list) or any(not isinstance(a, dict) for a in accounts):
    fail("state_malformed")
labels = [a.get("label") for a in accounts]
if any(not isinstance(label, str) or not label for label in labels):
    fail("state_malformed")
if len(set(labels)) != len(labels):
    fail("duplicate_identity")
cursor = state.get("cursor")
if cursor is not None and cursor not in labels:
    fail("cursor_not_in_pool")
for field in ("uses", "cooldowns", "failureStreak", "lastError"):
    if field in state and state[field] is not None and not isinstance(state[field], dict):
        fail("state_malformed")
sys.exit(0)
PY
then
	exit 1
fi
printf '{"ok":true,"stage":"verified","age":%s,"ttl":%s}\n' "$AGE" "$TTL"
