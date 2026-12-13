#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Exercise publisher trust-anchor installation without touching /etc on the test host.
set -eu
ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
STATE="$TMP/state"
RUN="$TMP/run"
BIN="$TMP/zgz-gt"
mkdir -p "$STATE" "$RUN"
WRAPPER="$TMP/zgz-gt-session"
sed \
  -e "s|^BIN=.*|BIN=$BIN|" \
  -e "s|^STATE=.*|STATE=$STATE|" \
  -e "s|^RUN=.*|RUN=$RUN|" \
  "$ROOT/package/zirgozar/files/zgz-gt-session" > "$WRAPPER"
chmod 700 "$WRAPPER"
sh -n "$WRAPPER"

key="$(printf '%043d' 0 | tr '0' 'A')"
other_key="$(printf '%043d' 0 | tr '0' 'B')"
if [ "${#key}" -ne 43 ]; then
  echo "test setup produced an invalid public-key length" >&2
  exit 1
fi

sh "$WRAPPER" trust-publisher "$key" >/dev/null
[ -f "$STATE/publisher.pub" ]
[ "$(cat "$STATE/publisher.pub")" = "$key" ]
[ "$(wc -l < "$STATE/publisher.pub" | tr -d ' ')" = 1 ]

# Repeating the same pin is safe and idempotent.
sh "$WRAPPER" trust-publisher "$key" >/dev/null

# A different key must never silently replace the existing trust anchor.
if sh "$WRAPPER" trust-publisher "$other_key" >/dev/null 2>&1; then
  echo "trust-publisher replaced an existing key without explicit rotation" >&2
  exit 1
fi
[ "$(cat "$STATE/publisher.pub")" = "$key" ]

# Invalid length is rejected before any key file is created or modified.
if sh "$WRAPPER" trust-publisher "${key%?}" >/dev/null 2>&1; then
  echo "trust-publisher accepted a 42-character key" >&2
  exit 1
fi

[ "$(find "$STATE" -type f | wc -l | tr -d ' ')" = 1 ]
echo "PASS: publisher key pinning is atomic-path safe, newline-correct, idempotent and replacement-resistant"
