#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# JSON-001: a route's tags come from parsing a document, never from matching
# text inside one.
#
# `route_tags()` and `lso_tag_list()` used to run `grep -o '"tag": ..."'` over
# the stored outbound and over every `api lso` answer. A grep cannot tell a
# document from a fragment of one, so a truncated answer - a connection cut
# mid-response, a half-written file after a power cut - produced a confident,
# complete-looking list of tags out of half a JSON object, and that list is
# what decides whether a route is in the balancer and whether the DNS gate
# lets a client's query through.
#
# The reader now parses. Two answers stay distinct on purpose:
#
#   the document parsed and names no tags   an empty, valid list
#   the document could not be parsed        not a list at all, and never
#                                           rendered as an empty success
#
# The stand-in core here answers `api lso` with a real document for the same
# reason the product parses one: a test whose core only looked grep-able would
# pass while the shape the real core sends went untested.
#
# These are stand-ins. They prove what the monitor does with a document; they
# do not prove that a real core sends one - that is covered by
# test-profile-routes.sh against the real binary.

unset RIG_XRAY
. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"
P="$ZGZ_LIB/zgz-profile"
R="$ZGZ_RUN/workers/routes"
mkdir -p "$R"

# --- the stand-in core: `api lso` reads its answer from one file -------------
CMODE="$RIG/fake-mode"
TAGS="$RIG/fake-tags"
FAKE_LSO="$RIG/fake-lso.json"
export ZGZ_FAKE_XRAY_TAGS="$TAGS"
export ZGZ_FAKE_XRAY_MODE="$CMODE"
export ZGZ_FAKE_XRAY_LSO="$FAKE_LSO"
cat > "$RIG/core/xray" <<'FAKE'
#!/bin/sh
[ "$1" = api ] || exit 2
state="$ZGZ_FAKE_XRAY_TAGS"; modefile="$ZGZ_FAKE_XRAY_MODE"
lsofile="$ZGZ_FAKE_XRAY_LSO"
[ -f "$state" ] || : > "$state"
mode() { cat "$modefile" 2>/dev/null || echo accept; }
case "$2" in
	lso)
		# Exactly one document, whatever the test wrote there: an empty
		# body, a truncated object and a malformed one are all answers.
		cat "$lsofile" 2>/dev/null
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
		grep -Fxv "$5" "$state" > "$state.new" 2>/dev/null || true
		mv -f "$state.new" "$state"
		;;
	*) exit 2 ;;
esac
exit 0
FAKE
chmod +x "$RIG/core/xray"
echo accept > "$CMODE"
: > "$TAGS"

tags() { # route tag -> its stored tags, one per line
	sh "$P" route-tags "$1" 2>/dev/null
}
tagrc() { # route tag -> the exit status of the same call
	sh "$P" route-tags "$1" >/dev/null 2>&1
	printf '%s\n' "$?"
}
enter() { # route tag -> the exit status of an admission attempt
	sh "$P" route-enter "$1" >/dev/null 2>&1
	printf '%s\n' "$?"
}

# The stored outbound of a weighted route, the way zgz-mkconfig leaves it.
STORE="$R/C_TOR_REVERSE_OUT.outbound.json"
printf '{"outbounds":[{"tag":"C_TOR_REVERSE_OUT"},{"tag":"C_TOR_REVERSE_OUT_W2"}]}\n' > "$STORE"
mkdir -p "$RIG/core"

echo "== the stored outbound is read as a document"
check "$(tags C_TOR_REVERSE_OUT | tr '\n' ' ')" 'C_TOR_REVERSE_OUT C_TOR_REVERSE_OUT_W2 ' \
	'both the primary and its replica are named'
check "$(tagrc C_TOR_REVERSE_OUT)" 0 'and reading it is a success'

printf '{"outbounds":[]}\n' > "$STORE"
check "$(tags C_TOR_REVERSE_OUT)" '' 'a document that parses and names nothing is empty, not an error'
check "$(tagrc C_TOR_REVERSE_OUT)" 0 'and that empty answer is a success'

echo "== a fragment of a document is never a list of tags"
# The regression this suite exists for: the old grep found `"tag": "..."` in
# half of a JSON object and reported it as the route's tags.
printf '{"outbounds":[{"tag":"C_TOR_REVERSE_OUT"}]' > "$STORE"
check "$(tags C_TOR_REVERSE_OUT)" '' 'a truncated outbound names no tags at all'
check "$(tagrc C_TOR_REVERSE_OUT)" 1 'and reading it fails, instead of succeeding with half a list'

printf '{"outbounds": [{"tag": \n' > "$STORE"
check "$(tags C_TOR_REVERSE_OUT)" '' 'a malformed outbound names no tags'
check "$(tagrc C_TOR_REVERSE_OUT)" 1 'and reading it fails'

printf '{"error":"the core is unhappy"}\n' > "$STORE"
check "$(tags C_TOR_REVERSE_OUT)" '' 'an error object is not an outbound list'
check "$(tagrc C_TOR_REVERSE_OUT)" 1 'and reading it fails'

printf 'not json at all\n' > "$STORE"
check "$(tags C_TOR_REVERSE_OUT)" '' 'text that is not JSON names no tags'
check "$(tagrc C_TOR_REVERSE_OUT)" 1 'and reading it fails'

printf '{"outbounds":[{"tag":123}]}\n' > "$STORE"
check "$(tags C_TOR_REVERSE_OUT)" '' 'a tag that is not a string is not a tag'
check "$(tagrc C_TOR_REVERSE_OUT)" 1 'and reading it fails'

rm -f "$STORE"
check "$(tags C_TOR_REVERSE_OUT)" 'C_TOR_REVERSE_OUT' 'with no stored outbound the route is its own tag'
check "$(tagrc C_TOR_REVERSE_OUT)" 0 'which is a success: nothing needed parsing'

echo "== reading a document does not need ucode, and needs nothing else"
printf '{"outbounds":[{"tag":"C_TOR_REVERSE_OUT"}]}\n' > "$STORE"
PATH=/usr/bin:/bin sh "$P" route-tags C_TOR_REVERSE_OUT > "$RIG/noucode.out" 2>/dev/null
check "$?" 1 'without a parser on the system the tags are unknown, not guessed'
check "$(cat "$RIG/noucode.out")" '' 'and nothing is printed in their place'

echo "== an unreadable listing never admits a route"
printf '{"outbounds":[{"tag":"C_TOR_REVERSE_OUT"},{"tag":"C_TOR_REVERSE_OUT_W2"}]}\n' > "$STORE"
: > "$TAGS"
printf '{"outbounds":[{"tag":"C_TOR_REVERSE_OUT"},{"tag":"C_TOR_REVERSE_OUT_W2"}]}\n' > "$FAKE_LSO"
check "$(enter C_TOR_REVERSE_OUT)" 0 'a document that names the whole set admits the route'

: > "$TAGS"
printf '{"outbounds":[{"tag":"C_TOR_REVERSE_OUT"}]' > "$FAKE_LSO"
check "$(enter C_TOR_REVERSE_OUT)" 3 'a truncated listing is reported as unreadable, and never admits the route'

: > "$TAGS"
printf '{"outbounds": [{"tag": ' > "$FAKE_LSO"
check "$(enter C_TOR_REVERSE_OUT)" 3 'a malformed listing is unreadable, and never admits the route'

: > "$TAGS"
printf '' > "$FAKE_LSO"
check "$(enter C_TOR_REVERSE_OUT)" 3 'an empty answer is unreadable, not an empty admission'

: > "$TAGS"
printf '{"error":"nope"}\n' > "$FAKE_LSO"
check "$(enter C_TOR_REVERSE_OUT)" 3 'an error object is unreadable, and never admits a route'

: > "$TAGS"
printf '{"outbounds":[{"tag":"C_TOR_REVERSE_OUT"},{"tag":"C_TOR_REVERSE_OUT_W2"}]}\n' > "$FAKE_LSO"
check "$(enter C_TOR_REVERSE_OUT)" 0 'and the readable document admits it again'

rig_report
