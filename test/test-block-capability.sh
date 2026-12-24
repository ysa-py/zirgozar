#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# BLK-002: a block outbound is chosen on evidence that a packet is dropped,
# and on nothing less.
#
# The choice used to be one `grep` over the binary for `json:"firewall"`. That
# string says which schema the binary parses - without the field a firewall
# rule is dropped on the floor and the traffic goes through - but it does not
# say the rule acts on a packet. A core can carry the tag and not enforce it,
# a fork can enforce under another name, and `xray run -test` prints
# "Configuration OK." for a rule that lets everything straight past, so it is
# never consulted here at all.
#
# What is left is layered, and the last layer decides: the schema has to be
# there, and the version has to be one that has been measured against a
# server-side connection counter (test/test-block-enforcement.sh, and the
# matrix in zgz-common.sh). Anything missing answers `unknown`, and `unknown`
# selects `blackhole`, which blocks on every generation ever released. The
# failure mode of this function is a deprecation notice, never an open pipe.
#
# The cores here are shell scripts carrying the struct tag as a comment and
# answering `version` the way Xray does. They prove the decision; they are
# not evidence about any real binary - that is test-block-enforcement.sh,
# which needs one.

unset RIG_XRAY
. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"

CALLS="$RIG/core-calls.log"
export ZGZ_CALLS="$CALLS"

mkcore() { # name, version text (empty = will not answer), tag yes/no, mode
	{
		printf '#!/bin/sh\n'
		printf 'printf "%%s\\n" "$*" >> "%s"\n' "$CALLS"
		printf 'case "$1" in\n'
		printf '\tversion) printf "Xray %%s (Xray, Penetrates Everything.) Custom (go1.22.0)\\n" "%s" ;;\n' "$2"
		printf '\trun) exit 0 ;;\n'
		printf 'esac\n'
		printf 'exit 0\n'
		[ "$3" = tag ] && printf '# json:"firewall"\n'
	} > "$RIG/core/$1"
	chmod "$4" "$RIG/core/$1"
}

mkdir -p "$RIG/core"
: > "$CALLS"
mkcore xray-verified 26.12.22 tag 755
mkcore xray-unmeasured 26.9.9 tag 755
mkcore xray-notag 26.12.22 notag 755
mkcore xray-noexec 26.12.22 tag 644
# Same bytes as the verified one, but it will not say what version it is.
{
	printf '#!/bin/sh\n'
	printf 'printf "%%s\\n" "$*" >> "%s"\n' "$CALLS"
	printf 'case "$1" in\n'
	printf '\tversion) exit 1 ;;\n'
	printf '\trun) exit 0 ;;\n'
	printf 'esac\n'
	printf 'exit 0\n'
	printf '# json:"firewall"\n'
} > "$RIG/core/xray-silent"
chmod 755 "$RIG/core/xray-silent"

cap() { xray_block_capability "$1"; }
parses() {
	xray_parses_block "$1" >/dev/null 2>&1
	printf '%s\n' "$?"
}
out() {
	ZGZ_XRAY_BIN="$1"
	xray_block_outbound
}

echo "== the schema alone is not evidence that a packet is dropped"
check "$(cap "$RIG/core/xray-unmeasured")" unknown 'a core whose version has never been measured is unknown'
check "$(cap "$RIG/core/xray-notag")" unknown 'a core that cannot parse the rule is unknown'
check "$(cap "$RIG/core/xray-noexec")" unknown 'a core whose version cannot be read is unknown'
check "$(cap "$RIG/core/xray-silent")" unknown 'a core that will not say what it is, is unknown'
check "$(cap '')" unknown 'and so is no core at all'

echo "== only a measured version is evidence"
check "$(cap "$RIG/core/xray-verified")" enforces 'the schema and a measured version together are evidence'
check "$(parses "$RIG/core/xray-notag")" 1 'the parse check itself says no for the core without the tag'
check "$(parses "$RIG/core/xray-verified")" 0 'and yes for the one that has it'

echo "== an unknown core gets the outbound that blocks everywhere"
check "$(out "$RIG/core/xray-verified")" \
	'{ "tag": "block", "protocol": "freedom", "settings": { "firewall": [ { "action": "block" } ] } }' \
	'the measured core is given the rule that was measured to block'
check "$(out "$RIG/core/xray-unmeasured")" '{ "tag": "block", "protocol": "blackhole" }' \
	'an unmeasured core is given blackhole, never freedom'
check "$(out "$RIG/core/xray-notag")" '{ "tag": "block", "protocol": "blackhole" }' \
	'a core that cannot parse the rule is given blackhole'
check "$(out "$RIG/core/xray-noexec")" '{ "tag": "block", "protocol": "blackhole" }' \
	'a core whose version cannot be read is given blackhole'
out "$RIG/core/absent" >/dev/null
check "$?" 0 'asking with no core at all is not an error'
check "$(printf '%s' "$ZGZ_XRAY_BIN" >/dev/null; xray_block_outbound)" '{ "tag": "block", "protocol": "blackhole" }' \
	'and the outbound still blocks'

echo "== the core is never run to ask whether the rule works"
: > "$CALLS"
out "$RIG/core/xray-verified" >/dev/null
out "$RIG/core/xray-unmeasured" >/dev/null
check "$(grep -c '^run' "$CALLS" 2>/dev/null)" 0 'the emitter never runs the core'
check "$(grep -c -- '-test' "$CALLS" 2>/dev/null)" 0 'and never with -test, which says Configuration OK. for a rule that does not block'

echo "== a core we cannot run is not the core we trust"
# `xray-noexec` carries the tag and would answer26.12.22 if anything could
# ask it, but nothing can: it is not executable. The old loop took the first
# readable file, so this one won, the version came back empty, and the
# capability fell to unknown - blackhole - while a runnable, measured core
# sat on PATH. The candidate has to be runnable before it can be believed.
cp "$RIG/core/xray-verified" "$RIG/bin/xray" || exit 1
chmod 755 "$RIG/bin/xray"
PATH="$RIG/bin:$PATH"
: > "$CALLS"
got="$(ZGZ_XRAY_BIN="$RIG/core/xray-noexec" xray_block_outbound)"
check "$got" \
	'{ "tag": "block", "protocol": "freedom", "settings": { "firewall": [ { "action": "block" } ] } }' \
	'the runnable measured core is used, not the tagged file that cannot run'
check "$(grep -c '^version' "$CALLS" 2>/dev/null)" 1 \
	'and it is the chosen core that gets asked its version'

echo "== the core that can hold the rule is the one that gets it"
# `xray-notag` is runnable and would be picked by "first candidate wins", but
# it cannot parse a firewall rule at all, so whatever it does with one is
# beside the point. The measured core behind it on PATH is the one that can.
: > "$CALLS"
# A fresh version cache, so the count below is the count for this decision
# and not a repeat of the one two sections back.
rm -f "$ZGZ_RUN/core.versions"
got="$(ZGZ_XRAY_BIN="$RIG/core/xray-notag" xray_block_outbound)"
check "$got" \
	'{ "tag": "block", "protocol": "freedom", "settings": { "firewall": [ { "action": "block" } ] } }' \
	'the core that parses the rule is chosen over an earlier one that cannot'
check "$(grep -c '^version' "$CALLS" 2>/dev/null)" 1 \
	'and only the core that could hold the rule is asked what version it is'

echo "== a first answer that is not an answer is not the last word"
# The digest `core_version` hands everyone is one line and one field. When
# the very first run of a cold binary puts something else on that line -
# a blank, a first-run message - the digest is empty, and treating that as
# "the core will not say" wrote `blackhole` for a core that enforces on
# every later call. The banner is read again before that conclusion is
# drawn.
{
	printf '#!/bin/sh\n'
	printf 'n=0; [ -f "%s" ] && n=$(cat "%s")\n' "$RIG/core/runs" "$RIG/core/runs"
	printf 'n=$((n+1)); printf "%%s\\n" "$n" > "%s"\n' "$RIG/core/runs"
	printf 'case "$1" in\n'
	printf '\tversion) if [ "$n" -eq 1 ]; then printf "\\n"; else printf "Xray 26.12.22 (Xray, Penetrates Everything.) Custom (go1.24.5 linux/amd64)\\n"; fi ;;\n'
	printf 'esac\nexit 0\n'
	printf '# json:"firewall"\n'
} > "$RIG/core/xray-coldstart"
chmod 755 "$RIG/core/xray-coldstart"
rm -f "$RIG/core/runs" "$ZGZ_RUN/core.versions"
check "$(xray_block_capability "$RIG/core/xray-coldstart")" enforces \
	'a blank first run does not make the core unknown when the second run says'
: > "$CALLS"
got="$(ZGZ_XRAY_BIN="$RIG/core/xray-coldstart" xray_block_outbound)"
check "$got" \
	'{ "tag": "block", "protocol": "freedom", "settings": { "firewall": [ { "action": "block" } ] } }' \
	'so the outbound is the one that was measured to block'

rig_report
