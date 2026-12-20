#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# gt-rotate-local-rr.sh - offline, persisted round-robin fallback.
#
# Used by gt-rotate-agent.sh when the control plane cannot be reached. The
# router keeps rotating accounts locally with the same anti-ban rules: one
# account at a time, strict round-robin that restarts from the first account
# after the last one, never the same account twice in a row when more than one
# exists, minimum gap plus deterministic jitter, hourly and daily caps and an
# exponential cooldown after a failure (reset by a success).
#
# Files:
#   accounts.list   "<label> <min_gap_s> <cooldown_s> <max_per_hour> <max_per_day> <jitter_s>"
#                   Per-account tuning only. When a token directory is configured
#                   (GT_TOKEN_DIR, exported by the agent and passed by the LuCI
#                   backend) the ring is built from the token files in it: labels
#                   without a token file are ignored and a token label that is not
#                   listed here gets the defaults 300 900 8 60 90. This is what
#                   lets the offline fallback work on a router whose only account
#                   configuration is a stored token.
#   rotation.state  append-only journal: "u <label> <epoch>", "c <label>",
#                   "f <label> <until-epoch>", "e <label> <failure-streak>",
#                   "ok <label>" (clears an active cooldown)
# The journal is appended with single small writes and compacted when it grows.
# Compaction keeps every use that is still inside the two-day cap window, the
# cursor, the effective cooldown per label and the last failure streak.
#
# A lock directory with an owner pid protects every read-modify-write. A lock
# left behind by a killed process is recovered when its pid is gone or when it
# is older than two minutes.
#
# Usage: gt-rotate-local-rr.sh next | report <label> <success|failure|aborted> | status | reset
# BusyBox ash compatible, POSIX awk only.
set -u

PROG=gt-rotate-local-rr
ACCOUNTS_FILE="${GT_ACCOUNTS_FILE:-/etc/zirgozar/gt/accounts.list}"
STATE_FILE="${GT_STATE_FILE:-/etc/zirgozar/gt/rotation.state}"
LOCK_DIR="${STATE_FILE}.lock"
NOW="${GT_LOCAL_NOW:-}"
ACCOUNTS_FILE_ORIG="$ACCOUNTS_FILE"
ACCOUNTS_TMP=""

log() {
	if command -v logger >/dev/null 2>&1; then
		logger -t "$PROG" -- "$*" 2>/dev/null
		return 0
	fi
	printf '%s: %s\n' "$PROG" "$*" >&2
}

now() {
	if [ -n "$NOW" ]; then
		printf '%s' "$NOW"
	else
		date +%s
	fi
}

short_sleep() {
	sleep 0.2 2>/dev/null || sleep 1
}

valid_label() {
	case "${1:-}" in
		''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) return 1 ;;
	esac
	[ "${#1}" -le 63 ]
}


# use_effective_accounts - choose the list the offline ring is built from.
# With a token directory the usable accounts are exactly the non-empty token
# files in it; accounts.list only tunes their limits. Without a token directory
# (manual CLI use) the static list is used unchanged. The merged list is a
# private temporary file removed by cleanup_effective_accounts before exit.
use_effective_accounts() {
	ACCOUNTS_FILE="$ACCOUNTS_FILE_ORIG"
	ACCOUNTS_TMP=""
	if [ -z "${GT_TOKEN_DIR:-}" ] || [ ! -d "$GT_TOKEN_DIR" ]; then
		return 0
	fi
	_eff="${TMPDIR:-/tmp}/gt-rr-accounts.$$"
	rm -f "$_eff" 2>/dev/null
	if ! ( umask 077; : >"$_eff" ) 2>/dev/null; then
		return 0
	fi
	for _etf in "$GT_TOKEN_DIR"/*; do
		[ -f "$_etf" ] || continue
		_etl="${_etf##*/}"
		valid_label "$_etl" || continue
		[ -s "$_etf" ] || continue
		_etl_line="$(LC_ALL=C awk -v want="$_etl" '
			/^[ \t]*#/ { next }
			{
				line = $0
				gsub(/^[ \t\r]+|[ \t\r]+$/, "", line)
				if (line == "") next
				split(line, f, /[ \t]+/)
				if (f[1] == want) { print line; exit }
			}' "$ACCOUNTS_FILE_ORIG" 2>/dev/null)"
		if [ -n "$_etl_line" ]; then
			printf '%s\n' "$_etl_line" >>"$_eff"
		else
			printf '%s 300 900 8 60 90\n' "$_etl" >>"$_eff"
		fi
	done
	chmod 600 "$_eff" 2>/dev/null || true
	ACCOUNTS_TMP="$_eff"
	ACCOUNTS_FILE="$_eff"
	return 0
}

cleanup_effective_accounts() {
	if [ -n "${ACCOUNTS_TMP:-}" ]; then
		rm -f "$ACCOUNTS_TMP" 2>/dev/null
		ACCOUNTS_TMP=""
	fi
	return 0
}

ensure_state_file() {
	mkdir -p "$(dirname "$STATE_FILE")" 2>/dev/null || return 1
	[ -f "$STATE_FILE" ] || ( umask 077; : >"$STATE_FILE" ) 2>/dev/null || return 1
	chmod 600 "$STATE_FILE" 2>/dev/null || true
	return 0
}

# Atomic mkdir lock with stale-lock recovery. The owner file is "<pid> <epoch>".
lock() {
	_waited=0
	mkdir -p "$(dirname "$LOCK_DIR")" 2>/dev/null || return 1
	while ! mkdir "$LOCK_DIR" 2>/dev/null; do
		_stale=0
		_owner=""
		[ -r "$LOCK_DIR/owner" ] && _owner="$(cat "$LOCK_DIR/owner" 2>/dev/null || true)"
		_opid="${_owner%% *}"
		case "$_opid" in
			''|*[!0-9]*) ;;
			*) kill -0 "$_opid" 2>/dev/null || _stale=1 ;;
		esac
		if [ "$_stale" = 0 ] && [ -n "$(find "$LOCK_DIR" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
			_stale=1
		fi
		if [ "$_stale" = 1 ]; then
			_grave="${LOCK_DIR}.stale.$$.$_waited"
			if mv "$LOCK_DIR" "$_grave" 2>/dev/null; then
				rm -rf "$_grave" 2>/dev/null
				continue
			fi
		fi
		_waited=$((_waited + 1))
		if [ "$_waited" -ge 25 ]; then
			log 'state is locked by another live rotation step'
			return 1
		fi
		short_sleep
	done
	if ! printf '%s %s\n' "$$" "$(now)" >"$LOCK_DIR/owner" 2>/dev/null; then
		rmdir "$LOCK_DIR" 2>/dev/null
		return 1
	fi
	return 0
}

unlock() {
	_owner="$(cat "$LOCK_DIR/owner" 2>/dev/null || true)"
	_opid="${_owner%% *}"
	[ "$_opid" = "$$" ] && rm -rf "$LOCK_DIR" 2>/dev/null
	return 0
}

# prune_state <now> - compact the journal when it grows. Uses inside the full
# two-day window are preserved (the old tail -n 400 could silently drop valid
# daily-cap history when the pool was busy), cooldown records become one
# effective record per label, and failure streaks are kept.
prune_state() {
	[ -f "$STATE_FILE" ] || return 0
	_lines="$(wc -l <"$STATE_FILE" 2>/dev/null | tr -d ' ')"
	case "$_lines" in ''|*[!0-9]*) return 0 ;; esac
	[ "$_lines" -gt 800 ] || return 0
	_tmp="${STATE_FILE}.tmp.$$"
	if LC_ALL=C awk -v now="$1" '
		function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
		BEGIN { un = 0; cursor = "" }
		{
			line = trim($0)
			if (line == "" || substr(line, 1, 1) == "#") next
			split(line, f, /[ \t]+/)
			if (f[1] == "u") {
				if (f[3] + 0 > now - 172800) uses[++un] = "u " f[2] " " (f[3] + 0)
			} else if (f[1] == "c") {
				cursor = "c " f[2]
			} else if (f[1] == "f") {
				until[f[2]] = f[3] + 0
			} else if (f[1] == "ok") {
				delete until[f[2]]
			} else if (f[1] == "e") {
				streak[f[2]] = f[3] + 0
			}
		}
		END {
			if (cursor != "") print cursor
			for (l in until) if (until[l] > now) print "f " l " " until[l]
			for (l in streak) if (streak[l] > 0) print "e " l " " streak[l]
			for (i = 1; i <= un; i++) print uses[i]
		}
	' "$STATE_FILE" >"$_tmp" 2>/dev/null && mv -f "$_tmp" "$STATE_FILE" 2>/dev/null; then
		chmod 600 "$STATE_FILE" 2>/dev/null || true
	else
		rm -f "$_tmp" 2>/dev/null
	fi
	return 0
}

# Print the next eligible label; exit 3 when every account is capped, cooling
# or blocked by the anti-repeat rule.
pick_next() {
	LC_ALL=C awk -v now="$1" -v state="$STATE_FILE" '
		function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
		BEGIN { n = 0; cnt = 0; cursor = "" }
		FILENAME == ARGV[1] {
			line = trim($0)
			if (line == "" || substr(line, 1, 1) == "#") next
			split(line, f, /[ \t]+/)
			if (f[1] == "" || (f[1] in idx)) next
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
			line = trim($0)
			if (line == "" || substr(line, 1, 1) == "#") next
			split(line, sf, /[ \t]+/)
			if (sf[1] == "u" && sf[2] != "") { cnt++; use_label[cnt] = sf[2]; use_at[cnt] = sf[3] + 0 }
			else if (sf[1] == "c" && sf[2] != "") { cursor = sf[2] }
			else if (sf[1] == "f" && sf[2] != "") { until[sf[2]] = sf[3] + 0 }
			else if (sf[1] == "ok" && sf[2] != "") { delete until[sf[2]] }
		}
		END {
			if (n == 0) exit 3
			start = (cursor in idx) ? idx[cursor] : 0
			for (step = 1; step <= n; step++) {
				i = ((start + step - 1) % n) + 1
				nm = name[i]
				# The cursor is the account used last: never select it again
				# while another account exists (single-account pools may repeat).
				if (n > 1 && cursor != "" && nm == cursor) continue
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
		}
	' "$ACCOUNTS_FILE" "$STATE_FILE"
}

# account_field <label> <field 2..6> <default>
account_field() {
	LC_ALL=C awk -v want="$1" -v n="$2" -v dflt="$3" '
		{
			line = $0
			gsub(/^[ \t\r]+|[ \t\r]+$/, "", line)
			if (line == "" || substr(line, 1, 1) == "#") next
			split(line, f, /[ \t]+/)
			if (f[1] == want) { print (f[n] == "" ? dflt : f[n] + 0); found = 1; exit 0 }
		}
		END { if (!found) exit 1 }
	' "$ACCOUNTS_FILE"
}

last_streak() { # label -> last "e" record or 0
	LC_ALL=C awk -v want="$1" '
		{
			split($0, sf, /[ \t]+/)
			if (sf[1] == "e" && sf[2] == want) streak = sf[3] + 0
		}
		END { print streak + 0 }
	' "$STATE_FILE"
}

cmd_next() {
	if [ ! -r "$ACCOUNTS_FILE" ]; then
		log "accounts file is missing: ${ACCOUNTS_FILE_ORIG}"
		return 1
	fi
	ensure_state_file || {
		log "cannot create state file ${STATE_FILE}"
		return 1
	}
	if ! lock; then
		log 'state is locked by another rotation step'
		return 1
	fi
	_now="$(now)"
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
	prune_state "$_now"
	unlock
	log "local rotation selected ${_label}"
	printf '%s\n' "$_label"
	return 0
}

cmd_report() {
	_label="${1:-}"
	_outcome="${2:-}"
	valid_label "$_label" || { log "invalid account label: ${_label}"; return 1; }
	case "$_outcome" in
		success|failure|aborted) ;;
		*) log "usage: report <label> success|failure|aborted"; return 1 ;;
	esac
	[ -r "$ACCOUNTS_FILE" ] || { log "accounts file is missing: ${ACCOUNTS_FILE_ORIG}"; return 1; }
	_cool="$(account_field "$_label" 3 900)" || { log "unknown account label: ${_label}"; return 1; }
	[ "$_outcome" = "aborted" ] && return 0
	ensure_state_file || { log "cannot create state file ${STATE_FILE}"; return 1; }
	if ! lock; then
		return 1
	fi
	_now="$(now)"
	if [ "$_outcome" = "success" ]; then
		if ! printf 'e %s 0\nok %s\n' "$_label" "$_label" >>"$STATE_FILE" 2>/dev/null; then
			unlock
			log "cannot write state file ${STATE_FILE}"
			return 1
		fi
		unlock
		log "local rotation cleared the cooldown for ${_label}"
		return 0
	fi
	case "$_cool" in ''|*[!0-9]*) _cool=900 ;; esac
	[ "$_cool" -gt 21600 ] && _cool=21600
	_prev="$(last_streak "$_label")"
	_streak=$((_prev + 1))
	_exp=$((_streak - 1))
	[ "$_exp" -gt 4 ] && _exp=4
	_back=$((_cool * (1 << _exp)))
	[ "$_back" -gt 21600 ] && _back=21600
	if ! printf 'f %s %s\ne %s %s\n' "$_label" "$((_now + _back))" "$_label" "$_streak" >>"$STATE_FILE" 2>/dev/null; then
		unlock
		log "cannot write state file ${STATE_FILE}"
		return 1
	fi
	prune_state "$_now"
	unlock
	log "local rotation put ${_label} on cooldown for ${_back}s (streak ${_streak})"
	return 0
}

# ring_status <now> [state-file] - one line per account so the LuCI page and
# telemetry can show the anti-ban state without replaying the selection:
#   ring <label> state=<state> retry=<seconds> next=<epoch> hour=<n>/<max>
#        day=<n>/<max> cooldown=<seconds> streak=<n>
# State precedence is the same as pick_next: cooldown first, then the cursor
# (anti_repeat), then the gap, hourly cap and daily cap. `next` is the earliest
# epoch at which the time-based constraints allow a use; it does not override
# anti_repeat (which depends on another account being used first).
ring_status() {
	_rs_state="${2:-$STATE_FILE}"
	[ -r "$_rs_state" ] || _rs_state=/dev/null
	LC_ALL=C awk -v now="$1" '
		function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
		function max(a, b) { return a > b ? a : b }
		BEGIN { n = 0; cnt = 0; cursor = "" }
		FILENAME == ARGV[1] {
			line = trim($0)
			if (line == "" || substr(line, 1, 1) == "#") next
			split(line, f, /[ \t]+/)
			if (f[1] == "" || (f[1] in idx)) next
			n++
			name[n] = f[1]
			gap[n] = (f[2] == "" ? 300 : f[2] + 0)
			maxh[n] = (f[4] == "" ? 8 : f[4] + 0)
			maxd[n] = (f[5] == "" ? 60 : f[5] + 0)
			jit[n] = (f[6] == "" ? 90 : f[6] + 0)
			idx[f[1]] = n
			next
		}
		{
			line = trim($0)
			if (line == "" || substr(line, 1, 1) == "#") next
			split(line, sf, /[ \t]+/)
			if (sf[1] == "u" && sf[2] != "") { cnt++; use_label[cnt] = sf[2]; use_at[cnt] = sf[3] + 0 }
			else if (sf[1] == "c" && sf[2] != "") { cursor = sf[2] }
			else if (sf[1] == "f" && sf[2] != "") { until[sf[2]] = sf[3] + 0 }
			else if (sf[1] == "ok" && sf[2] != "") { delete until[sf[2]] }
			else if (sf[1] == "e" && sf[2] != "") { streak[sf[2]] = sf[3] + 0 }
		}
		END {
			for (i = 1; i <= n; i++) {
				nm = name[i]
				last = 0; ch = 0; cd = 0; hist = 0; hmin = 0; dmin = 0
				for (j = 1; j <= cnt; j++) {
					if (use_label[j] != nm) continue
					t = use_at[j]
					hist++
					if (t > last) last = t
					if (t > now - 3600) {
						ch++
						if (hmin == 0 || t < hmin) hmin = t
					}
					if (t > now - 86400) {
						cd++
						if (dmin == 0 || t < dmin) dmin = t
					}
				}
				cool_left = 0
				if ((nm in until) && (until[nm] > now)) cool_left = until[nm] - now
				state = "eligible"; want = 0
				if (cool_left > 0) { state = "cooldown"; want = max(want, until[nm]) }
				if (state == "eligible" && n > 1 && cursor != "" && nm == cursor) state = "anti_repeat"
				if (last > 0) {
					jv = 0
					if (jit[i] > 0) jv = (i * 31 + hist * 7) % jit[i]
					bound = last + gap[i] + jv
					if (now < bound) {
						if (state == "eligible") state = "gap"
						want = max(want, bound)
					}
				}
				if (maxh[i] > 0 && ch >= maxh[i]) {
					if (state == "eligible") state = "hourly_cap"
					if (hmin > 0) want = max(want, hmin + 3600)
				}
				if (maxd[i] > 0 && cd >= maxd[i]) {
					if (state == "eligible") state = "daily_cap"
					if (dmin > 0) want = max(want, dmin + 86400)
				}
				retry = (want > now ? want - now : 0)
				printf "ring %s state=%s retry=%d next=%d hour=%d/%d day=%d/%d cooldown=%d streak=%d\n", nm, state, retry, (state == "eligible" ? 0 : want), ch, maxh[i], cd, maxd[i], cool_left, streak[nm] + 0
			}
		}
	' "$ACCOUNTS_FILE" "$_rs_state"
}

cmd_status() {
	printf 'accounts_file=%s\n' "$ACCOUNTS_FILE_ORIG"
	printf 'state_file=%s\n' "$STATE_FILE"
	if [ -r "$ACCOUNTS_FILE" ]; then
		printf 'accounts=%s\n' "$(LC_ALL=C awk '
			{ line = $0; gsub(/^[ \t\r]+|[ \t\r]+$/, "", line) }
			line != "" && substr(line, 1, 1) != "#" { n++ }
			END { print n + 0 }' "$ACCOUNTS_FILE" 2>/dev/null)"
	fi
	if [ -r "$STATE_FILE" ]; then
		_now="$(now)"
		printf 'cursor=%s\n' "$(grep '^c ' "$STATE_FILE" 2>/dev/null | tail -n 1 | cut -d' ' -f2)"
		printf 'uses_last_24h=%s\n' \
			"$(LC_ALL=C awk -v now="$_now" '$1 == "u" && $3 + 0 > now - 86400 { c++ } END { print c + 0 }' "$STATE_FILE" 2>/dev/null)"
		printf 'cooldowns=%s\n' \
			"$(LC_ALL=C awk -v now="$_now" '$1 == "f" && $3 + 0 > now { c++ } END { print c + 0 }' "$STATE_FILE" 2>/dev/null)"
	fi
	if [ -r "$ACCOUNTS_FILE" ]; then
		ring_status "$(now)"
	fi
}

cmd_reset() {
	ensure_state_file || { log "cannot create state file ${STATE_FILE}"; return 1; }
	if ! lock; then
		return 1
	fi
	_tmp="${STATE_FILE}.tmp.$$"
	if ( umask 077; : >"$_tmp" ) 2>/dev/null && mv -f "$_tmp" "$STATE_FILE" 2>/dev/null; then
		chmod 600 "$STATE_FILE" 2>/dev/null || true
		unlock
		log 'local rotation state was reset'
		return 0
	fi
	rm -f "$_tmp" 2>/dev/null
	unlock
	log "cannot reset state file ${STATE_FILE}"
	return 1
}

use_effective_accounts
case "${1:-next}" in
	next) cmd_next ;;
	report)
		shift
		cmd_report "$@"
		;;
	status) cmd_status ;;
	reset) cmd_reset ;;
	*)
		printf 'usage: %s [next|report <label> <success|failure|aborted>|status|reset]\n' "$PROG" >&2
		cleanup_effective_accounts
		exit 2
		;;
esac
_rr_rc=$?
cleanup_effective_accounts
exit "$_rr_rc"
