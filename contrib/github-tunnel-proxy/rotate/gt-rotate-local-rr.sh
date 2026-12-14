#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# gt-rotate-local-rr.sh - offline, persisted round-robin fallback.
#
# Used by gt-rotate-agent.sh when the control plane cannot be reached. The
# router keeps rotating accounts locally with the same anti-ban rules: one
# account at a time, strict round-robin that restarts from the first account
# after the last one, minimum gap plus deterministic jitter, hourly and daily
# caps and a cooldown after a failure.
#
# Files:
#   accounts.list   "<label> <min_gap_s> <cooldown_s> <max_per_hour> <max_per_day> <jitter_s>"
#   rotation.state  append-only journal: "u <label> <epoch>", "c <label>",
#                   "f <label> <until-epoch>"
# The journal is appended with single small writes and compacted when it grows,
# so a power cut cannot corrupt the cursor (worst case one use is re-counted).
#
# Usage: gt-rotate-local-rr.sh next | report <label> <success|failure> | status
# BusyBox ash compatible, POSIX awk only.
set -u

PROG=gt-rotate-local-rr
ACCOUNTS_FILE="${GT_ACCOUNTS_FILE:-/etc/zirgozar/gt/accounts.list}"
STATE_FILE="${GT_STATE_FILE:-/etc/zirgozar/gt/rotation.state}"
LOCK_DIR="${STATE_FILE}.lock"

log() {
	if command -v logger >/dev/null 2>&1; then
		logger -t "$PROG" -- "$*" 2>/dev/null
		return 0
	fi
	printf '%s: %s\n' "$PROG" "$*" >&2
}

lock() { mkdir "$LOCK_DIR" 2>/dev/null; }
unlock() { rmdir "$LOCK_DIR" 2>/dev/null; }

prune_state() {
	[ -f "$STATE_FILE" ] || return 0
	_lines="$(wc -l <"$STATE_FILE" 2>/dev/null)"
	case "$_lines" in ''|*[!0-9]*) return 0 ;; esac
	[ "$_lines" -gt 1500 ] || return 0
	_tmp="$STATE_FILE.$$"
	{
		grep '^c ' "$STATE_FILE" 2>/dev/null | tail -n 1
		grep '^f ' "$STATE_FILE" 2>/dev/null | tail -n 40
		grep '^u ' "$STATE_FILE" 2>/dev/null | tail -n 400
	} >"$_tmp" && mv -f "$_tmp" "$STATE_FILE"
}

# Print the next eligible label; exit 3 when every account is capped or cooling.
pick_next() {
	LC_ALL=C awk -v now="$1" -v state="$STATE_FILE" '
	function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
	BEGIN { n = 0; cnt = 0; cursor = "" }
	FILENAME == ARGV[1] {
		line = trim($0)
		if (line == "" || substr(line, 1, 1) == "#") next
		split(line, f, /[ \t]+/)
		if (f[1] == "") next
		n++
		name[n] = f[1]
		gap[n] = (f[2] == "" ? 300 : f[2] + 0)
		cool[n] = (f[3] == "" ? 900 : f[3] + 0)
		maxh[n] = (f[4] == "" ? 8 : f[4] + 0)
		maxd[n] = (f[5] == "" ? 60 : f[5] + 0)
		jit[n] = (f[6] == "" ? 90 : f[6] + 0)
		idx[f[1]] = n
		next
	}
	{
		split($0, sf, /[ \t]+/)
		if (sf[1] == "u") { cnt++; use_label[cnt] = sf[2]; use_at[cnt] = sf[3] + 0 }
		else if (sf[1] == "c") { cursor = sf[2] }
		else if (sf[1] == "f") { until[sf[2]] = sf[3] + 0 }
	}
	END {
		if (n == 0) exit 3
		start = (cursor in idx) ? idx[cursor] : 0
		for (step = 1; step <= n; step++) {
			i = ((start + step - 1) % n) + 1
			nm = name[i]
			ok = 1
			if ((nm in until) && until[nm] > now) ok = 0
			last = 0
			ch = 0
			cd = 0
			hist = 0
			for (j = 1; j <= cnt; j++) {
				if (use_label[j] != nm) continue
				t = use_at[j]
				if (t > last) last = t
				if (t > now - 3600) ch++
				if (t > now - 86400) cd++
				hist++
			}
			if (last > 0) {
				jv = 0
				if (jit[i] > 0) jv = (i * 31 + hist * 7) % jit[i]
				if (now < last + gap[i] + jv) ok = 0
			}
			if (maxh[i] > 0 && ch >= maxh[i]) ok = 0
			if (maxd[i] > 0 && cd >= maxd[i]) ok = 0
			if (ok) { print nm; exit 0 }
		}
		exit 3
	}' "$ACCOUNTS_FILE" "$STATE_FILE"
}

cooldown_for() { # cooldown_for <label>
	LC_ALL=C awk -v want="$1" '
	{
		line = $0
		gsub(/^[ \t\r]+|[ \t\r]+$/, "", line)
		if (line == "" || substr(line, 1, 1) == "#") next
		split(line, f, /[ \t]+/)
		if (f[1] == want) { print (f[3] == "" ? 900 : f[3] + 0); exit 0 }
	}' "$ACCOUNTS_FILE"
}

cmd_next() {
	if [ ! -r "$ACCOUNTS_FILE" ]; then
		log "accounts file is missing: ${ACCOUNTS_FILE}"
		return 1
	fi
	if ! lock; then
		log 'state is locked by another rotation step'
		return 1
	fi
	# awk opens the journal as an input file, so it must exist even before the
	# first use (a missing file would make the very first rotation fail).
	if [ ! -f "$STATE_FILE" ]; then
		: >"$STATE_FILE" 2>/dev/null || log "cannot create ${STATE_FILE}"
	fi
	_now="$(date +%s)"
	_label="$(pick_next "$_now")"
	_rc=$?
	if [ "$_rc" -ne 0 ] || [ -z "$_label" ]; then
		unlock
		return 3
	fi
	if ! printf 'u %s %s\nc %s\n' "$_label" "$_now" "$_label" >>"$STATE_FILE" 2>/dev/null; then
		log "cannot write state file ${STATE_FILE}"
		unlock
		return 1
	fi
	prune_state
	unlock
	log "local rotation selected ${_label}"
	printf '%s\n' "$_label"
	return 0
}

cmd_report() {
	_label="${1:-}"
	_outcome="${2:-}"
	[ -n "$_label" ] || return 1
	[ "$_outcome" = "failure" ] || return 0
	_cool="$(cooldown_for "$_label")"
	if [ -z "$_cool" ]; then
		_cool=900
	fi
	_now="$(date +%s)"
	if ! lock; then
		return 1
	fi
	printf 'f %s %s\n' "$_label" "$((_now + _cool))" >>"$STATE_FILE" 2>/dev/null
	unlock
	log "local rotation put ${_label} on cooldown for ${_cool}s"
	return 0
}

cmd_status() {
	printf 'accounts_file=%s\n' "$ACCOUNTS_FILE"
	printf 'state_file=%s\n' "$STATE_FILE"
	if [ -r "$ACCOUNTS_FILE" ]; then
		printf 'accounts=%s\n' "$(grep -c -v '^[[:space:]]*#' "$ACCOUNTS_FILE" 2>/dev/null)"
	fi
	if [ -r "$STATE_FILE" ]; then
		_now="$(date +%s)"
		printf 'cursor=%s\n' "$(grep '^c ' "$STATE_FILE" | tail -n 1 | cut -d' ' -f2)"
		printf 'uses_last_24h=%s\n' \
			"$(awk -v now="$_now" '$1 == "u" && $3 + 0 > now - 86400 { c++ } END { print c + 0 }' "$STATE_FILE")"
		printf 'cooldowns=%s\n' \
			"$(awk -v now="$_now" '$1 == "f" && $3 + 0 > now { c++ } END { print c + 0 }' "$STATE_FILE")"
	fi
}

case "${1:-next}" in
	next) cmd_next ;;
	report)
		shift
		cmd_report "$@"
		;;
	status) cmd_status ;;
	*)
		printf 'usage: %s [next|report <label> <success|failure>|status]\n' "$PROG" >&2
		exit 2
		;;
esac
