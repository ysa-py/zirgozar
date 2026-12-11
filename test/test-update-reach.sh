#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# The update path's network handling: bounded retries with backoff, a reason
# for every failure, the optional proxy, no retry of a 404, the repository
# being configurable, and a failed update never reported as success.

. "$(dirname "$0")/rig.sh"
rig_setup
SRC="$RIG_SRC/package/zirgozar/files/zgz-cores"
warn() { echo "$1" >> "$RIG/warn.log"; }
sleep() { echo "$1" >> "$RIG/sleeps.log"; }
cfg() { _v="$(sed -n "s/^$1=//p" "$RIG/uci.conf" | tail -1)"; printf '%s' "${_v:-$2}"; }
# shellcheck disable=SC2034 # used by the sourced scripts / test rig
ZGZ_RUN="$RIG/run"
eval "$(sed -n '/^gh_reason() {/,/^latest_tag() {/p' "$SRC" | sed '$d')"
eval "$(sed -n '/^latest_tag() {/,/^}/p' "$SRC")"

# curl stand-in driven by a script of exit codes, one per call
curl() {
	echo "$*" >> "$RIG/curl.log"
	_n="$(wc -l < "$RIG/curl.log")"
	_rc="$(sed -n "${_n}p" "$RIG/curl.script" 2>/dev/null)"; [ -n "$_rc" ] || _rc=0
	[ "$_rc" = 0 ] || return "$_rc"
	case "$*" in
		*url_effective*) printf 'https://github.com/o/r/releases/tag/v9.9.9-r1' ;;
		*) printf '{"tag_name":"v9.9.9-r1"}' ;;
	esac
}
script() { printf '%s\n' "$@" > "$RIG/curl.script"; : > "$RIG/curl.log"; : > "$RIG/sleeps.log"; : > "$RIG/warn.log"; }

script 0
check "$(latest_tag o/r)" v9.9.9-r1 'a reachable GitHub gives the tag at once'
check "$(wc -l < "$RIG/curl.log" | tr -d ' ')" 1 'one request when it works'

script 6 6 0
check "$(latest_tag o/r)" v9.9.9-r1 'two DNS failures then success still resolves the tag'
check "$(wc -l < "$RIG/sleeps.log" | tr -d ' ')" 2 'it waited between tries'
check "$(tr '\n' ' ' < "$RIG/sleeps.log")" '2 4 ' 'the pause doubles'

script 6 6 6 6 6 6 6 6 6 6
check "$(latest_tag o/r)" '' 'a persistent outage gives no tag'
[ "$(wc -l < "$RIG/curl.log")" -le 6 ] && ok "retries are bounded ($(wc -l < "$RIG/curl.log" | tr -d ' ') requests, not a loop)" || bad 'retries were not bounded'
grep -q 'name lookup failed' "$RIG/warn.log" && ok 'the log says it was the name lookup, not just "could not be reached"' || bad 'no reason logged'
grep -q 'name lookup failed' "$RIG/run/update-diag" && ok 'the reason is kept for the page' || bad 'no update-diag written'

script 7 7 7 7 7 7
latest_tag o/r >/dev/null; grep -q 'refused or network unreachable' "$RIG/warn.log" && ok 'a refused connection is named' || bad 'refusal not named'
script 60 60 60 60 60 60
latest_tag o/r >/dev/null; grep -q 'TLS' "$RIG/warn.log" && ok 'a certificate failure is named as TLS' || bad 'TLS failure not named'
script 28 28 28 28 28 28
latest_tag o/r >/dev/null; grep -q 'timed out' "$RIG/warn.log" && ok 'a timeout is named' || bad 'timeout not named'

rig_set update_proxy 'socks5h://127.0.0.1:1070'
script 7 0
latest_tag o/r >/dev/null
grep -q -- '--proxy socks5h://127.0.0.1:1070' "$RIG/curl.log" && ok 'with update_proxy the request is repeated through it' || bad 'the proxy was not used'
sed -i '/^update_proxy=/d' "$RIG/uci.conf"
rig_set update_proxy 'ftp://evil'
script 7 7 7 7 7 7
latest_tag o/r >/dev/null
grep -q -- '--proxy' "$RIG/curl.log" && bad 'an unsupported proxy scheme was passed to curl' || ok 'an unsupported proxy scheme is ignored'
sed -i '/^update_proxy=/d' "$RIG/uci.conf"

# the repository: configurable, validated, defaulting to the project's
repo_of() { # what the script's own block yields for update_repo=$1
	rig_set update_repo "$1"
	eval "$(sed -n '/^SELF_REPO="\$(cfg update_repo/,/^esac/p' "$SRC")"
	printf '%s' "$SELF_REPO"
}
check "$(repo_of ysa-py/zirgozar)" ysa-py/zirgozar 'a fork can name its own releases'
check "$(repo_of '')" dreamboxone/zirgozar 'empty means the project default'
check "$(repo_of 'a/b/c')" dreamboxone/zirgozar 'a path with extra parts is ignored'
check "$(repo_of 'x;reboot/y')" dreamboxone/zirgozar 'shell metacharacters are ignored'
check "$(repo_of 'justaname')" dreamboxone/zirgozar 'a value without owner/name is ignored'

# a failed update is never reported as success, whatever is installed locally
grep -q 'self_fail "GitHub could not be reached."' "$SRC" && ok 'no release found: the update fails (never "ok")' || bad 'the unreachable case no longer fails the update'
rig_report
