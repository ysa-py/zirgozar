#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# gt-rotate-agent.sh - OpenWrt side of the multi-account GitHub Tunnel rotation.
#
# Design (anti-ban + zero-downtime):
#   * The control plane only returns a decision (lease id, account label, the NAME
#     of the token variable). The GitHub token never crosses the network: it is
#     read locally from <token_dir>/<label> (mode 0600) or from that env var.
#   * Exactly one lease is active at a time and it is persisted in
#     <state_dir>/lease, so a procd respawn does not burn a new account.
#   * Rotation never drops the current tunnel: the next account is staged under
#     <session_dir>/sessions/<label>-<lease>, the "current" symlink is replaced
#     atomically, the switch hook reloads the tunnel while the previous session
#     is still alive, and the new session must pass warm-up health checks before
#     the previous lease is released as success. A failed warm-up or switch hook
#     restores the previous link (rollback), verifies it, and reports the new
#     lease as failed.
#   * Failures and expired leases are reported so the control plane applies its
#     exponential cooldown. A failed previous-lease release is queued durably
#     and retried, so an old lease cannot silently stay active beside the new one.
#   * When the control plane is unreachable a local, persisted round-robin
#     (gt-rotate-local-rr.sh) keeps the tunnel online.
#   * BusyBox ash compatible: no bashisms, no arrays, no pipefail, no flock.
set -u

PROG=gt-rotate-agent
RUN_ID="${GT_RUN_ID:-$$-$(date +%s)}"
LOCKED=0
SIGNAL_BUSY=0
CLAIM_SEQ=0
LOCAL_LEASE_SEQ=0
PENDING_CLAIM_ID=""
PENDING_CLAIM_AT=0
LEASE_HEALTHY_ONCE=0
LAST_ERROR=""
CLAIM_KIND="none"
CLAIM_REASON=""

log() {
	_msg="$(date '+%Y-%m-%d %H:%M:%S') ${PROG}[${RUN_ID}]: $*"
	if [ -n "${GT_LOG_FILE:-}" ]; then
		printf '%s\n' "$_msg" >>"$GT_LOG_FILE" 2>/dev/null
	fi
	if command -v logger >/dev/null 2>&1; then
		logger -t "$PROG" -- "[${RUN_ID}] $*" 2>/dev/null
		return 0
	fi
	printf '%s\n' "$_msg" >&2
}

now() { date +%s; }

# num_or <value> <default> [min] [max] - UCI is administrator input but must
# never be able to turn an arithmetic expression or a sleep into a crash.
num_or() {
	_nv="$1"
	case "$_nv" in ''|*[!0-9]*) _nv="$2" ;; esac
	_nmin="${3:-0}"
	_nmax="${4:-2147483647}"
	[ "$_nv" -lt "$_nmin" ] && _nv="$_nmin"
	[ "$_nv" -gt "$_nmax" ] && _nv="$_nmax"
	printf '%s' "$_nv"
}

# sleep_ms <milliseconds> - usleep first (BusyBox), then a fractional sleep if
# the platform supports it, and only as the last resort a rounded-up whole
# second. The old version silently rounded 500 ms to one second and ignored a
# failing usleep inside a command substitution.
sleep_ms() {
	_ms="$(num_or "${1:-0}" 0 0 3600000)"
	[ "$_ms" -gt 0 ] || return 0
	if command -v usleep >/dev/null 2>&1; then
		if usleep "$((_ms * 1000))" 2>/dev/null; then
			return 0
		fi
	fi
	_sec=$((_ms / 1000))
	_rem=$((_ms % 1000))
	if [ "$_rem" -gt 0 ]; then
		_frac="$(printf '%03d' "$_rem")"
		if sleep "${_sec}.${_frac}" 2>/dev/null; then
			return 0
		fi
		_sec=$((_sec + 1))
	fi
	[ "$_sec" -gt 0 ] && sleep "$_sec"
	return 0
}

# cred_shaped <text> - true when the text carries a GitHub or GitLab
# credential shape, the same shapes CREDENTIAL_RE matches in
# gh-account-rotator.mjs. A credential is never an account label: labels are
# printed in status lines and logs, so a token pasted into a label field is
# refused instead of being echoed. Labels may only use [A-Za-z0-9_.-], and
# "-" and "." are the only non-word characters in that set, so a credential
# can only start at the beginning or right after one of them; the scan walks
# exactly those positions. The greedy alphabet run of at least sixteen
# characters must end at a word boundary, which is the \b semantics of the
# dispatcher's regular expression.
cred_shaped() {
	_crd="${1:-}"
	while :; do
		_crpre=''
		case "$_crd" in
			gh[pousr]_?*) _crpre=a ;;
			github_pat_?*) _crpre=b ;;
			glpat-?*) _crpre=c ;;
		esac
		if [ -n "$_crpre" ]; then
			case "$_crpre" in
				a) _crt="${_crd#gh[pousr]_}"; _crrun="${_crt%%[!A-Za-z0-9]*}" ;;
				b) _crt="${_crd#github_pat_}"; _crrun="${_crt%%[!A-Za-z0-9_]*}" ;;
				c) _crt="${_crd#glpat-}"; _crrun="${_crt%%[!A-Za-z0-9_-]*}" ;;
			esac
			_crafter="${_crt#*"$_crrun"}"
			if [ "${#_crrun}" -ge 16 ]; then
				case "${_crafter}" in ''|[!A-Za-z0-9_]*) return 0 ;; esac
			fi
		fi
		case "$_crd" in
			*[-.]*) _crd="${_crd#*[-.]}" ;;
			*) return 1 ;;
		esac
	done
}

# Account label contract, shared with LABEL_RE in gh-account-rotator.mjs and
# valid_label in zgz-brain and luci.zirgozar: one to 64 characters, a letter
# or digit first, then letters, digits, dots, - and _, never credential-shaped.
valid_label() {
	case "${1:-}" in
		''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) return 1 ;;
	esac
	cred_shaped "${1}" && return 1
	[ "${#1}" -le 64 ]
}

# Lease ids are opaque, printable, single-line strings. They are never used as
# a path component without safe_component; spaces, quotes and backslashes are
# allowed and escaped as JSON strings when sent back.
valid_lease() {
	[ "${#1}" -ge 1 ] && [ "${#1}" -le 128 ] || return 1
	# `status` prints one space-separated "lease=<id> account=..." record and
	# LuCI parses it field by field. A lease id containing a space would make
	# that record ambiguous, so whitespace is rejected even though it prints.
	case "$1" in *' '*) return 1 ;; esac
	# A lease id is a claim handle, never a credential: a token-shaped id is
	# refused here so no log line can ever echo one.
	cred_shaped "${1}" && return 1
	_bad="$(printf '%s' "$1" | LC_ALL=C tr -d '\040-\176')"
	[ -z "$_bad" ]
}

safe_component() {
	_safe="$(printf '%s' "$1" | sed 's/[^A-Za-z0-9._-]/_/g')"
	if [ "$_safe" != "$1" ]; then
		_safe="${_safe}-${#1}"
	fi
	printf '%s' "$_safe"
}

_json_escape() {
	printf '%s' "$1" | tr '\n\r\t' '   ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

json_string() {
	printf '"%s"' "$(_json_escape "$1")"
}

# bounded_run <seconds> <command...> - POSIX timeout without assuming that
# BusyBox was built with the optional timeout applet. Output is discarded.
bounded_run() {
	_br_secs="$(num_or "${1:-0}" 0 0 3600)"
	[ "$_br_secs" -gt 0 ] || {
		shift
		"$@" >/dev/null 2>&1
		return $?
	}
	shift
	"$@" >/dev/null 2>&1 &
	_br_pid=$!
	( sleep "$_br_secs"; kill -TERM "$_br_pid" 2>/dev/null ) >/dev/null 2>&1 &
	_br_watch=$!
	wait "$_br_pid" 2>/dev/null
	_br_rc=$?
	kill "$_br_watch" 2>/dev/null
	wait "$_br_watch" 2>/dev/null
	return "$_br_rc"
}

# Atomic mkdir lock with stale-lock recovery. A dead owner pid is detected via
# kill -0; otherwise a lock older than two minutes is considered orphaned.
lock_acquire() {
	_ld="$1"
	_waited=0
	while ! mkdir "$_ld" 2>/dev/null; do
		_stale=0
		_owner=""
		[ -r "$_ld/owner" ] && _owner="$(cat "$_ld/owner" 2>/dev/null || true)"
		_opid="${_owner%% *}"
		case "$_opid" in
			''|*[!0-9]*) ;;
			*) kill -0 "$_opid" 2>/dev/null || _stale=1 ;;
		esac
		if [ "$_stale" = 0 ] && [ -n "$(find "$_ld" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
			_stale=1
		fi
		if [ "$_stale" = 1 ]; then
			_grave="${_ld}.stale.$$.$_waited"
			if mv "$_ld" "$_grave" 2>/dev/null; then
				rm -rf "$_grave" 2>/dev/null
				continue
			fi
		fi
		_waited=$((_waited + 1))
		if [ "$_waited" -ge 24 ]; then
			log "lock ${_ld} is held by another live process"
			return 1
		fi
		sleep_ms 250
	done
	if ! printf '%s %s\n' "$$" "$(now)" >"$_ld/owner" 2>/dev/null; then
		rmdir "$_ld" 2>/dev/null
		return 1
	fi
	return 0
}

lock_release() {
	_ld="${1:-}"
	[ -n "$_ld" ] || return 0
	_owner="$(cat "$_ld/owner" 2>/dev/null || true)"
	_opid="${_owner%% *}"
	[ "$_opid" = "$$" ] && rm -rf "$_ld" 2>/dev/null
	return 0
}

# beat - refresh <state_dir>/heartbeat atomically (temp file in the same
# directory, then rename into place). The watchdog treats a missing or stale
# (<stale_after> seconds) timestamp as a hung agent and hard-restarts it.
beat() {
	_btmp="$HEARTBEAT_FILE.$$"
	if ( umask 077; printf '%s\n' "$(now)" >"$_btmp" ) 2>/dev/null; then
		mv -f "$_btmp" "$HEARTBEAT_FILE" 2>/dev/null || rm -f "$_btmp"
	else
		rm -f "$_btmp" 2>/dev/null
	fi
}

# cfg <uci-option> <env-override> <default>
cfg() {
	_val="$2"
	if [ -z "$_val" ] && command -v uci >/dev/null 2>&1; then
		_val="$(uci -q get "zirgozar_gt_rotate.rotation.$1" 2>/dev/null)"
	fi
	if [ -z "$_val" ]; then
		_val="$3"
	fi
	printf '%s' "$_val"
}

load_config() {
	GT_CONTROL_URL="$(cfg control_url "${GT_CONTROL_URL:-}" 'http://127.0.0.1:3000')"
	# A key inherited from procd or a caller must not be inherited by curl.
	unset _GT_AGENT_KEY_INTERNAL
	_GT_AGENT_KEY_INTERNAL="$(cfg agent_key "${GT_AGENT_KEY:-}" '')"
	unset GT_AGENT_KEY
	GT_AGENT_KEY="$_GT_AGENT_KEY_INTERNAL"
	unset _GT_AGENT_KEY_INTERNAL
	GT_LABEL="$(cfg label "${GT_LABEL:-}" 'openwrt-router')"
	GT_LEASE_TTL="$(num_or "$(cfg lease_ttl "${GT_LEASE_TTL:-}" '300')" 300 30 86400)"
	GT_ROTATE_AFTER="$(num_or "$(cfg rotate_after "${GT_ROTATE_AFTER:-}" '600')" 600 1 2592000)"
	GT_OVERLAP_MS="$(num_or "$(cfg overlap_ms "${GT_OVERLAP_MS:-}" '500')" 500 0 60000)"
	GT_WARM_CHECKS="$(num_or "$(cfg warm_checks "${GT_WARM_CHECKS:-}" '2')" 2 1 20)"
	GT_HEALTH_INTERVAL="$(num_or "$(cfg health_interval "${GT_HEALTH_INTERVAL:-}" '20')" 20 1 3600)"
	GT_HEALTH_FAIL_LIMIT="$(num_or "$(cfg health_fail_limit "${GT_HEALTH_FAIL_LIMIT:-}" '2')" 2 1 20)"
	GT_HEALTH_CMD="$(cfg health_cmd "${GT_HEALTH_CMD:-}" '')"
	GT_SWITCH_CMD="$(cfg switch_cmd "${GT_SWITCH_CMD:-}" '/etc/init.d/zirgozar reload')"
	GT_LOCAL_FALLBACK="$(num_or "$(cfg local_fallback "${GT_LOCAL_FALLBACK:-}" '1')" 1 0 1)"
	GT_TOKEN_DIR="$(cfg token_dir "${GT_TOKEN_DIR:-}" '/etc/zirgozar/gt-tokens')"
	GT_LOCAL_PORT="$(num_or "$(cfg local_port "${GT_LOCAL_PORT:-}" '1080')" 1080 1 65535)"
	GT_TUNNEL_MATCH="$(cfg tunnel_match "${GT_TUNNEL_MATCH:-}" 'xray')"
	GT_STATE_DIR="$(cfg state_dir "${GT_STATE_DIR:-}" '/var/run/zirgozar-gt')"
	GT_SESSION_DIR="$(cfg session_dir "${GT_SESSION_DIR:-}" '/etc/zirgozar/gt')"
	GT_LOG_FILE="$(cfg log_file "${GT_LOG_FILE:-}" '')"
	LOCAL_RR="$(cfg local_rr "${GT_LOCAL_RR:-}" '/usr/libexec/zirgozar/gt-rotate-local-rr.sh')"
	GT_HEALTH_TIMEOUT="$(num_or "${GT_HEALTH_TIMEOUT:-8}" 8 1 120)"
	GT_SWITCH_TIMEOUT="$(num_or "${GT_SWITCH_TIMEOUT:-30}" 30 1 600)"

	if ! valid_label "$GT_LABEL"; then
		# Never place the invalid value in the message: the control label is
		# user input and a label-shaped paste could be a credential.
		log 'invalid router label (not echoed), falling back to openwrt-router'
		GT_LABEL=openwrt-router
	fi

	LEASE_FILE="$GT_STATE_DIR/lease"
	SWITCH_REQUEST="$GT_STATE_DIR/switch-request"
	PID_FILE="$GT_STATE_DIR/agent.pid"
	HEARTBEAT_FILE="$GT_STATE_DIR/heartbeat"
	APPLIED_FILE="$GT_STATE_DIR/applied"
	HEALTH_FILE="$GT_STATE_DIR/health.state"
	RESULT_FILE="$GT_STATE_DIR/last-result"
	AGENT_LOCK="$GT_STATE_DIR/agent.lock"
	PENDING_REPORT_DIR="$GT_SESSION_DIR/pending-reports"
	CURRENT_LINK="$GT_SESSION_DIR/current"
	GT_ACCOUNTS_FILE="${GT_ACCOUNTS_FILE:-$GT_SESSION_DIR/accounts.list}"
	GT_STATE_FILE="${GT_STATE_FILE:-$GT_SESSION_DIR/rotation.state}"
	export GT_STATE_DIR GT_SESSION_DIR GT_TOKEN_DIR GT_CONTROL_URL
	export GT_ACCOUNTS_FILE GT_STATE_FILE
}

# ---------------------------------------------------------------- utilities

# json_get <dotted.path> - reads $JSON. Prefers jsonfilter (OpenWrt), falls back
# to a flat-object sed split so no extra package is required.
json_get() {
	_path="$1"
	if command -v jsonfilter >/dev/null 2>&1; then
		jsonfilter -s "$JSON" -e "@.${_path}" 2>/dev/null | head -n 1
		return 0
	fi
	_key="${_path##*.}"
	# Flat-object fallback for systems without jsonfilter. String values are
	# unquoted and unescaped (\" and \\); object/array values are not used by
	# this agent. Lease ids are opaque strings, so quoting the JSON string alone
	# would corrupt an id containing a quote or a backslash.
	printf '%s' "$JSON" | tr ',' '\n' |
		sed -n "s/^.*\"${_key}\"[[:space:]]*:[[:space:]]*//p" |
		head -n 1 |
		sed -e 's/^"//' -e 's/"[[:space:]]*[}]*[[:space:]]*$//' -e 's/\\\\/\\/g' -e 's/\\"/"/g'
}

# Clear-text transport is permitted only for an explicitly local control plane.
# Remote control-plane traffic must use HTTPS with curl's normal CA/hostname checks.
control_url_is_safe() {
	_cu="$1"
	case "$_cu" in
		*'@'*|*'#'*|*'?'*|*[[:space:]]*) return 1 ;;
	esac
	case "$_cu" in
		https://?*) return 0 ;;
		http://localhost|http://localhost/*|http://localhost:[0-9]*|http://127.0.0.1|http://127.0.0.1/*|http://127.0.0.1:[0-9]*) return 0 ;;
	esac
	return 1
}

http_post() { # http_post <path> <json-body>
	_ppath="$1"
	_pbody="$2"
	if ! control_url_is_safe "$GT_CONTROL_URL"; then
		log 'refusing insecure or malformed control_url; use HTTPS except for localhost/127.0.0.1'
		return 2
	fi
	if [ -z "$GT_AGENT_KEY" ]; then
		log 'control-plane agent_key is not configured; refusing unauthenticated request'
		return 2
	fi
	case "$GT_AGENT_KEY" in
		*[![:graph:]]*)
			log 'control-plane agent_key contains whitespace or control characters'
			return 2
			;;
	esac
	if ! command -v curl >/dev/null 2>&1; then
		log 'curl is required for authenticated control-plane calls; refusing argv-based wget/uclient-fetch header fallback'
		return 127
	fi
	# -H @- reads the secret header from stdin (curl >= 7.55); the key never
	# appears in argv/process listings. No -L is used, so an endpoint redirect
	# cannot forward the credential to another host or downgrade HTTPS.
	printf 'x-gt-key: %s\n' "$GT_AGENT_KEY" |
		curl -q -fsS --connect-timeout 3 --max-time 8 -H 'Content-Type: application/json' \
			-H @- -X POST -d "$_pbody" "${GT_CONTROL_URL}${_ppath}"
}

# ------------------------------------------------------------- lease state

save_lease() {
	_tmp="${LEASE_FILE}.tmp.$$"
	if ( umask 077; {
		printf 'LEASE_ID=%s\n' "${LEASE_ID:-}"
		printf 'LEASE_ACCOUNT=%s\n' "${LEASE_ACCOUNT:-}"
		printf 'LEASE_TOKEN_ENV=%s\n' "${LEASE_TOKEN_ENV:-}"
		printf 'LEASE_MODE=%s\n' "${LEASE_MODE:-control}"
		printf 'LEASE_CLAIMED=%s\n' "${LEASE_CLAIMED:-0}"
	} >"$_tmp" ) 2>/dev/null && mv -f "$_tmp" "$LEASE_FILE" 2>/dev/null; then
		return 0
	fi
	rm -f "$_tmp" 2>/dev/null
	log "cannot persist lease ${LEASE_ID:-none} to ${LEASE_FILE}"
	return 1
}

# Parsed line by line instead of sourced: a lease file is data, not code.
load_lease() {
	LEASE_ID=""
	LEASE_ACCOUNT=""
	LEASE_TOKEN_ENV=""
	LEASE_MODE=""
	LEASE_CLAIMED="0"
	[ -r "$LEASE_FILE" ] || return 1
	while IFS= read -r _l; do
		case "$_l" in
			LEASE_ID=*) LEASE_ID="${_l#LEASE_ID=}" ;;
			LEASE_ACCOUNT=*) LEASE_ACCOUNT="${_l#LEASE_ACCOUNT=}" ;;
			LEASE_TOKEN_ENV=*) LEASE_TOKEN_ENV="${_l#LEASE_TOKEN_ENV=}" ;;
			LEASE_MODE=*) LEASE_MODE="${_l#LEASE_MODE=}" ;;
			LEASE_CLAIMED=*) LEASE_CLAIMED="${_l#LEASE_CLAIMED=}" ;;
		esac
	done <"$LEASE_FILE"
	if [ -z "${LEASE_ID:-}" ] || ! valid_lease "$LEASE_ID" || ! valid_label "${LEASE_ACCOUNT:-}"; then
		log "ignoring malformed lease file ${LEASE_FILE}"
		LEASE_ID=""
		LEASE_ACCOUNT=""
		LEASE_TOKEN_ENV=""
		LEASE_MODE=""
		LEASE_CLAIMED="0"
		rm -f "$LEASE_FILE" 2>/dev/null
		return 1
	fi
	case "${LEASE_CLAIMED:-0}" in ''|*[!0-9]*) LEASE_CLAIMED=0 ;; esac
	return 0
}

clear_lease() {
	LEASE_ID=""
	LEASE_ACCOUNT=""
	LEASE_TOKEN_ENV=""
	LEASE_MODE=""
	LEASE_CLAIMED="0"
	LEASE_HEALTHY_ONCE=0
	rm -f "$LEASE_FILE" 2>/dev/null
}

applied_lease() {
	if [ -r "$APPLIED_FILE" ]; then
		cat "$APPLIED_FILE" 2>/dev/null
	fi
}

mark_applied() {
	_tmp="${APPLIED_FILE}.tmp.$$"
	if printf '%s\n' "$1" >"$_tmp" 2>/dev/null && mv -f "$_tmp" "$APPLIED_FILE" 2>/dev/null; then
		return 0
	fi
	rm -f "$_tmp" 2>/dev/null
	return 1
}

lease_age() {
	case "${LEASE_CLAIMED:-}" in
		''|*[!0-9]*) printf '0'; return 0 ;;
	esac
	_age=$(( $(now) - LEASE_CLAIMED ))
	[ "$_age" -lt 0 ] && _age=0
	printf '%s' "$_age"
}

# ------------------------------------------------------------ tunnel control

# record_health <0-ok|1-fail> - remember the last real probe result in
# <state_dir>/health.state ("ok|fail <epoch>"). cmd_status reads that instead of
# running a probe: a health command with a timeout must never block the LuCI
# page on every poll. cmd_health (the watchdog's probe) still runs for real.
record_health() {
	[ -n "${HEALTH_FILE:-}" ] || return 0
	_rh_state="fail"
	[ "${1:-1}" = 0 ] && _rh_state="ok"
	_rh_tmp="${HEALTH_FILE}.tmp.$$"
	if ( umask 077; printf '%s %s\n' "$_rh_state" "$(now)" >"$_rh_tmp" ) 2>/dev/null && mv -f "$_rh_tmp" "$HEALTH_FILE" 2>/dev/null; then
		return 0
	fi
	rm -f "$_rh_tmp" 2>/dev/null
	return 0
}

# health_check - is the local tunnel reachable?
#   1. a configured health_cmd decides on its own (bounded);
#   2. otherwise a TCP probe of 127.0.0.1:<local_port> is tried with nc -z;
#   3. when that fails or the installed nc has no -z, a running tunnel process
#      (pidof <tunnel_match>) still counts as reachable. A single failed port
#      probe is not proof that the tunnel is down: BusyBox nc builds without
#      -z, proxies listening on another port and a tunnel that is still
#      starting must not turn into a misleading "unreachable".
# Only when the port is refused and no tunnel process runs is it down; a box
# with neither nc nor pidof cannot disprove health and is treated as reachable.

# record_attempt <mode> <result> <error> - persist the last claim/adoption
# outcome in <state_dir>/last-result so cmd_status (a different process) can
# explain why a running agent holds no lease. Atomic write, one sanitized line
# per field; no token material ever passes through this function.
record_attempt() {
	[ -n "${RESULT_FILE:-}" ] || return 0
	_ra_tmp="${RESULT_FILE}.tmp.$$"
	if ( umask 077; {
		printf 'mode=%s\n' "${1:-none}"
		printf 'result=%s\n' "${2:-}"
		printf 'error=%s\n' "$(printf '%s' "${3:-}" | tr '\n\r\t' '   ')"
		printf 'epoch=%s\n' "$(now)"
	} >"$_ra_tmp" ) 2>/dev/null; then
		mv -f "$_ra_tmp" "$RESULT_FILE" 2>/dev/null || rm -f "$_ra_tmp" 2>/dev/null
	else
		rm -f "$_ra_tmp" 2>/dev/null
	fi
	return 0
}

health_check() {
	if [ -n "${GT_HEALTH_CMD}" ]; then
		bounded_run "$GT_HEALTH_TIMEOUT" sh -c "$GT_HEALTH_CMD"
		return $?
	fi
	_hc_port_down=0
	if command -v nc >/dev/null 2>&1; then
		_hc_err="$(nc -z -w 1 127.0.0.1 "$GT_LOCAL_PORT" 2>&1 >/dev/null)"
		_hc_rc=$?
		if [ "$_hc_rc" = 0 ]; then
			return 0
		fi
		case "$_hc_err" in
			*"nvalid option"*|*"nrecognized option"*|*"bad option"*|*"illegal option"*|*"nknown option"*|*"Usage"*|*"usage"*)
				: ;;
			*)
				_hc_port_down=1
				;;
		esac
	fi
	if command -v pidof >/dev/null 2>&1 && [ -n "${GT_TUNNEL_MATCH:-}" ]; then
		if pidof "$GT_TUNNEL_MATCH" >/dev/null 2>&1; then
			return 0
		fi
		return 1
	fi
	if [ "$_hc_port_down" = 1 ]; then
		return 1
	fi
	return 0
}

run_switch_hook() {
	if [ -z "${GT_SWITCH_CMD}" ]; then
		return 0
	fi
	bounded_run "$GT_SWITCH_TIMEOUT" sh -c "$GT_SWITCH_CMD"
	return $?
}

# resolve_token <label> <token-env-name> - the token never leaves the router.
resolve_token() {
	_rlabel="$1"
	_renv="${2:-}"
	valid_label "$_rlabel" || return 1
	case "$_renv" in ''|*[!A-Za-z0-9_]*) _renv="" ;; esac
	if [ -r "$GT_TOKEN_DIR/$_rlabel" ]; then
		_rv="$(tr -d '\r\n' <"$GT_TOKEN_DIR/$_rlabel" 2>/dev/null)" || return 1
		printf '%s' "$_rv"
		return 0
	fi
	[ -n "$_renv" ] || return 1
	if command -v printenv >/dev/null 2>&1; then
		printenv "$_renv"
		return $?
	fi
	return 1
}

# current_target - resolve the current symlink to an absolute path for
# comparisons. Our own swaps always use absolute stage paths.
current_target() {
	[ -L "$CURRENT_LINK" ] || return 0
	_ct="$(readlink "$CURRENT_LINK" 2>/dev/null)" || return 0
	case "$_ct" in
		/*) printf '%s' "$_ct" ;;
		*) printf '%s/%s' "$(dirname "$CURRENT_LINK")" "$_ct" ;;
	esac
}

# swap_link <target-dir>; rename(2) is used whenever mv -T exists. Older BusyBox
# has no -T and plain mv would move a symlink *inside* the old target, so the
# fallback is `ln -sfn`, the standard OpenWrt pattern. The previous session
# keeps serving traffic until the switch hook runs.
swap_link() {
	_target="$1"
	[ -n "$_target" ] || return 1
	if ln -sfn "$_target" "${CURRENT_LINK}.new" 2>/dev/null; then
		if mv -Tf "${CURRENT_LINK}.new" "$CURRENT_LINK" 2>/dev/null; then
			return 0
		fi
		rm -f "${CURRENT_LINK}.new" 2>/dev/null
		if ln -sfn "$_target" "$CURRENT_LINK" 2>/dev/null; then
			return 0
		fi
	fi
	log "failed to swap ${CURRENT_LINK} -> ${_target}"
	return 1
}

wait_healthy() {
	_tries="$(num_or "${GT_WARM_CHECKS:-2}" 2 1 20)"
	_i=1
	while [ "$_i" -le "$_tries" ]; do
		sleep_ms "${GT_OVERLAP_MS:-500}"
		if health_check; then
			record_health 0
			return 0
		fi
		_i=$((_i + 1))
	done
	record_health 1
	return 1
}

# Roll back to the previous target (or to no link if this was the first lease),
# run the hook again and verify that the old session is actually healthy.
restore_link() {
	_prev="$1"
	if [ -n "$_prev" ]; then
		if [ ! -d "$_prev" ]; then
			log "rollback target ${_prev} is missing"
			return 1
		fi
		swap_link "$_prev" || return 1
	else
		rm -f "$CURRENT_LINK" 2>/dev/null || return 1
	fi
	if ! run_switch_hook; then
		log "rollback switch hook failed"
		return 1
	fi
	if ! wait_healthy; then
		log "rollback session did not pass the health check"
		return 1
	fi
	return 0
}

# stage_session <label> <token-env> <lease-id> - build the token directory and
# point "current" at it, then run the hook. Returns non-zero if the token is
# missing, a file cannot be written, the atomic swap fails or the hook fails.
stage_session() {
	_slabel="$1"
	_senv="${2:-}"
	_slease="$3"
	if ! valid_label "$_slabel"; then
		log "refusing unsafe account label from the control plane"
		return 1
	fi
	if ! valid_lease "$_slease"; then
		log "refusing unsafe lease id from the control plane"
		return 1
	fi
	case "$_senv" in
		''|*[!A-Za-z0-9_]*) log "ignoring invalid tokenEnv name from the control plane"; _senv="" ;;
	esac
	_stoken="$(resolve_token "$_slabel" "$_senv")" || {
		log "no token available for account ${_slabel} (expected ${GT_TOKEN_DIR}/${_slabel})"
		return 1
	}
	if [ -z "$_stoken" ]; then
		log "token for account ${_slabel} is empty"
		return 1
	fi
	_safelease="$(safe_component "$_slease")"
	_stage="$GT_SESSION_DIR/sessions/${_slabel}-${_safelease}"
	_cur="$(current_target)"
	_in_place=0
	if [ "$_cur" = "$_stage" ]; then
		_in_place=1
	fi
	if [ "$_in_place" = 0 ]; then
		if [ -L "$_stage" ]; then
			log "refusing to replace symlink ${_stage}"
			return 1
		fi
		rm -rf "$_stage" 2>/dev/null
		mkdir -p "$_stage" 2>/dev/null || {
			log "cannot create session directory ${_stage}"
			return 1
		}
	fi
	chmod 700 "$_stage" 2>/dev/null
	if ! (
		umask 077
		printf '%s\n' "$_stoken" >"$_stage/.token.tmp.$$" &&
		printf '%s\n' "$_slabel" >"$_stage/.label.tmp.$$" &&
		printf '%s\n' "$_senv" >"$_stage/.token_env.tmp.$$" &&
		printf '%s\n' "$(now)" >"$_stage/.staged_at.tmp.$$" &&
		mv -f "$_stage/.token.tmp.$$" "$_stage/token" &&
		mv -f "$_stage/.label.tmp.$$" "$_stage/label" &&
		mv -f "$_stage/.token_env.tmp.$$" "$_stage/token_env" &&
		mv -f "$_stage/.staged_at.tmp.$$" "$_stage/staged_at"
	); then
		rm -f "$_stage/.token.tmp.$$" "$_stage/.label.tmp.$$" "$_stage/.token_env.tmp.$$" "$_stage/.staged_at.tmp.$$" 2>/dev/null
		[ "$_in_place" = 0 ] && rm -rf "$_stage" 2>/dev/null
		log "cannot write staged session for ${_slabel}"
		return 1
	fi
	if [ "$_in_place" = 0 ]; then
		if ! swap_link "$_stage"; then
			rm -rf "$_stage" 2>/dev/null
			return 1
		fi
	fi
	if ! run_switch_hook; then
		log "switch hook failed while staging ${_slabel} (lease ${_slease})"
		return 1
	fi
	return 0
}

# Only the session that is currently applied is kept. Rollback happens before
# this runs, so older staged directories are dead weight (and hold old tokens).
cleanup_sessions() {
	_cur_name=""
	_cur="$(current_target)"
	[ -n "$_cur" ] && _cur_name="${_cur##*/}"
	for _dir in "$GT_SESSION_DIR"/sessions/*; do
		[ -d "$_dir" ] || continue
		_name="${_dir##*/}"
		if [ "$_name" != "$_cur_name" ]; then
			rm -rf "$_dir" 2>/dev/null
		fi
	done
}

# ------------------------------------------------------------- control plane

NEXT_LEASE_ID=""
NEXT_ACCOUNT=""
NEXT_TOKEN_ENV=""
NEXT_MODE=""

# A claim may time out after the server has already created the lease. Reusing
# the same idempotency key for the lease TTL lets the server return that same
# lease instead of burning a second account. Local fallback clears the key.
# claim_next [allow-local-fallback]
#
# Tries the control plane first, then the persisted offline ring when allowed.
# On success NEXT_* describes the lease; on failure CLAIM_KIND / CLAIM_REASON
# describe what was tried and why it produced nothing (these end up in the
# status reply so the LuCI page can tell a running agent's operator why there
# is no lease).
claim_next() { # claim_next <allow-local-fallback 0|1>
	_allow_local="${1:-0}"
	NEXT_LEASE_ID=""
	NEXT_ACCOUNT=""
	NEXT_TOKEN_ENV=""
	NEXT_MODE=""
	CLAIM_KIND="none"
	CLAIM_REASON=""
	JSON=""
	_claim_now="$(now)"
	if [ -z "$PENDING_CLAIM_ID" ] || [ $((_claim_now - PENDING_CLAIM_AT)) -ge "$GT_LEASE_TTL" ]; then
		CLAIM_SEQ=$((CLAIM_SEQ + 1))
		PENDING_CLAIM_ID="${GT_LABEL}-${_claim_now}-$$-${CLAIM_SEQ}"
		PENDING_CLAIM_AT="$_claim_now"
	fi
	_body="{\"owner\":$(json_string "$GT_LABEL"),\"ttlSeconds\":${GT_LEASE_TTL},\"idempotencyKey\":$(json_string "$PENDING_CLAIM_ID"),\"runId\":$(json_string "$RUN_ID")}"
	_ctl_err=""
	JSON="$(http_post /api/rotation/claim "$_body" 2>/dev/null)"
	_hprc=$?
	if [ "$_hprc" = 0 ]; then
		if [ -n "$JSON" ]; then
			_c_lease="$(json_get leaseId)"
			_c_account="$(json_get account.label)"
			_c_env="$(json_get account.tokenEnv)"
			if valid_lease "$_c_lease" && valid_label "$_c_account"; then
				NEXT_LEASE_ID="$_c_lease"
				NEXT_ACCOUNT="$_c_account"
				NEXT_TOKEN_ENV="$_c_env"
				NEXT_MODE="control"
				CLAIM_KIND="control"
				PENDING_CLAIM_ID=""
				PENDING_CLAIM_AT=0
				return 0
			fi
			_ctl_err='control plane returned an invalid claim response'
		else
			_ctl_err='control plane returned an empty response'
		fi
	else
		case "$_hprc" in
			127) _ctl_err='no HTTP client on the router (install curl or uclient-fetch)' ;;
			7|28) _ctl_err="control plane unreachable at ${GT_CONTROL_URL:-<unset>}" ;;
			22) _ctl_err='control plane rejected the claim (HTTP error)' ;;
			*) _ctl_err="control plane claim failed (HTTP client status ${_hprc})" ;;
		esac
	fi
	log "$_ctl_err"

	if [ "$_allow_local" != "1" ]; then
		CLAIM_REASON="${_ctl_err}; local fallback was not requested"
		return 1
	fi
	if [ "$GT_LOCAL_FALLBACK" != "1" ]; then
		CLAIM_REASON="${_ctl_err}; local fallback is disabled in the configuration"
		return 1
	fi
	if [ ! -x "$LOCAL_RR" ]; then
		CLAIM_REASON="${_ctl_err}; local round-robin helper is missing at ${LOCAL_RR}"
		return 1
	fi
	_local="$(sh "$LOCAL_RR" next 2>/dev/null)"
	_lrc=$?
	if [ "$_lrc" = 0 ] && valid_label "$_local"; then
		LOCAL_LEASE_SEQ=$((LOCAL_LEASE_SEQ + 1))
		NEXT_LEASE_ID="local-${_claim_now}-$$-${LOCAL_LEASE_SEQ}"
		NEXT_ACCOUNT="$_local"
		NEXT_TOKEN_ENV=""
		NEXT_MODE="local"
		CLAIM_KIND="local"
		PENDING_CLAIM_ID=""
		PENDING_CLAIM_AT=0
		log "control plane unavailable; offline round-robin selected ${NEXT_ACCOUNT}"
		return 0
	fi
	CLAIM_KIND="local"
	case "$_lrc" in
		3) CLAIM_REASON="${_ctl_err}; offline ring: no eligible token account (cooldown, gap or cap)" ;;
		*) CLAIM_REASON="${_ctl_err}; offline ring: no usable token account in ${GT_TOKEN_DIR:-the token directory}" ;;
	esac
	log "local round-robin fallback: ${CLAIM_REASON}"
	return 1
}

# build_report_json <lease-id> <outcome> <owner> [error]
build_report_json() {
	printf '{"leaseId":%s,"outcome":%s,"owner":%s,"error":%s}' \
		"$(json_string "$1")" "$(json_string "$2")" "$(json_string "$3")" "$(json_string "${4:-}")"
}

# Build and POST one report. No queueing here.
post_report() {
	_rp_lease="$1"
	_rp_outcome="$2"
	_rp_owner="$3"
	_rp_error="${4:-}"
	case "$_rp_outcome" in
		success|failure|aborted) ;;
		*) _rp_outcome=failure ;;
	esac
	_rp_body="$(build_report_json "$_rp_lease" "$_rp_outcome" "$_rp_owner" "$_rp_error")"
	http_post /api/rotation/report "$_rp_body" >/dev/null 2>&1
	return $?
}

queue_report() { # <lease> <outcome> <owner> <error>
	if ! valid_lease "${1:-}"; then
		log 'cannot queue report for an unusable lease id (not echoed)'
		return 1
	fi
	if mkdir -p "$PENDING_REPORT_DIR" 2>/dev/null; then
		chmod 700 "$PENDING_REPORT_DIR" 2>/dev/null
	fi
	_qi=0
	while [ "$_qi" -lt 100 ]; do
		_qf="$PENDING_REPORT_DIR/report.$(now).$$.$_qi"
		if ( umask 077; {
			printf 'LEASE_ID=%s\n' "$(printf '%s' "$1" | tr '\n\r' '  ')"
			printf 'OUTCOME=%s\n' "$2"
			printf 'OWNER=%s\n' "$3"
			printf 'ERROR=%s\n' "$(printf '%s' "${4:-}" | tr '\n\r\t' '   ')"
		} >"$_qf" ) 2>/dev/null; then
			return 0
		fi
		_qi=$((_qi + 1))
	done
	log "cannot queue report for lease ${1:-none}"
	return 1
}

flush_pending_reports() {
	[ -d "$PENDING_REPORT_DIR" ] || return 0
	_tried=0
	for _pf in "$PENDING_REPORT_DIR"/report.*; do
		[ -f "$_pf" ] || continue
		_qlease=""
		_qoutcome=""
		_qowner=""
		_qerror=""
		while IFS= read -r _ql; do
			case "$_ql" in
				LEASE_ID=*) _qlease="${_ql#LEASE_ID=}" ;;
				OUTCOME=*) _qoutcome="${_ql#OUTCOME=}" ;;
				OWNER=*) _qowner="${_ql#OWNER=}" ;;
				ERROR=*) _qerror="${_ql#ERROR=}" ;;
			esac
		done <"$_pf"
		if [ -z "$_qlease" ] || [ -z "$_qoutcome" ]; then
			rm -f "$_pf" 2>/dev/null
			continue
		fi
		if ! valid_lease "$_qlease"; then
			log 'dropped queued report with an unusable lease id (not echoed)'
			rm -f "$_pf" 2>/dev/null
			continue
		fi
		if post_report "$_qlease" "$_qoutcome" "$_qowner" "$_qerror"; then
			rm -f "$_pf" 2>/dev/null
			log "flushed queued report for lease ${_qlease} (${_qoutcome})"
		else
			_tried=$((_tried + 1))
			[ "$_tried" -ge 2 ] && break
		fi
	done
	return 0
}

# report_lease <lease-id> <account-label> <mode> <outcome> <error>
# Local leases are reported to the local journal. Control-plane failures are
# queued instead of being lost, so a previous lease is never silently left
# active while a new account starts.
report_lease() {
	_rlease="$1"
	_raccount="${2:-}"
	_rmode="${3:-}"
	_routcome="$4"
	_rerror="${5:-}"
	case "$_rlease" in
		''|local-*)
			if [ "$_rmode" = "local" ] && [ -x "$LOCAL_RR" ] && valid_label "$_raccount"; then
				sh "$LOCAL_RR" report "$_raccount" "$_routcome" >/dev/null 2>&1 ||
					log "local round-robin could not record ${_routcome} for ${_raccount}"
			fi
			return 0
			;;
	esac
	if post_report "$_rlease" "$_routcome" "$GT_LABEL" "$_rerror"; then
		return 0
	fi
	queue_report "$_rlease" "$_routcome" "$GT_LABEL" "$_rerror" || true
	log "failed to report lease ${_rlease} (${_routcome}); queued for retry"
	return 1
}

heartbeat_lease() {
	case "${LEASE_ID:-}" in
		''|local-*) return 0 ;;
	esac
	_hb_body="{\"leaseId\":$(json_string "$LEASE_ID"),\"ttlSeconds\":${GT_LEASE_TTL}}"
	http_post /api/rotation/heartbeat "$_hb_body" >/dev/null 2>&1 || true
}

# --------------------------------------------------------------- lifecycle

# Adopt NEXT_*. The new session has to be staged, its hook must succeed and it
# must pass warm-up before the previous lease is released as success. On any
# failure the previous link is restored and re-verified, and the new lease is
# reported as failed. A failure to persist state rolls back before the previous
# lease is released.
# apply_next_lease - adopt NEXT_*. Clears NEXT_* on every return path and sets
# LAST_ERROR on failure. A first adoption (no live lease before it) is adopted
# tentatively when the tunnel has not answered yet, so a cold start that takes
# longer than the short overlap window is not mistaken for a failed account.
apply_next_lease() {
	_new_lease="$NEXT_LEASE_ID"
	_new_account="$NEXT_ACCOUNT"
	_new_env="$NEXT_TOKEN_ENV"
	_new_mode="$NEXT_MODE"
	LAST_ERROR=""
	_prev_link="$(current_target)"
	_had_session=0
	[ -n "${LEASE_ID:-}" ] && _had_session=1

	if ! stage_session "$_new_account" "$_new_env" "$_new_lease"; then
		_cur="$(current_target)"
		if [ "$_cur" != "$_prev_link" ]; then
			restore_link "$_prev_link" || log "rollback after staging failure failed; previous lease retained"
		fi
		LAST_ERROR='staging failed: token unavailable, unsafe lease, or switch hook failed on the router'
		log "$LAST_ERROR"
		report_lease "$_new_lease" "$_new_account" "$_new_mode" failure "$LAST_ERROR" || true
		record_attempt "${_new_mode:-none}" "not_adopted" "$LAST_ERROR"
		NEXT_LEASE_ID=""; NEXT_ACCOUNT=""; NEXT_TOKEN_ENV=""; NEXT_MODE=""
		return 1
	fi

	_new_healthy=1
	if ! wait_healthy; then
		if [ "$_had_session" = 1 ]; then
			log "warm-up of ${_new_account} failed; rolling back to the previous session"
			if ! restore_link "$_prev_link"; then
				LAST_ERROR='warm-up health check failed and rollback failed'
				log "warm-up failed and rollback failed; previous lease ${LEASE_ID:-none} is retained"
				report_lease "$_new_lease" "$_new_account" "$_new_mode" failure "$LAST_ERROR" || true
				record_attempt "${_new_mode:-none}" "not_adopted" "$LAST_ERROR"
				NEXT_LEASE_ID=""; NEXT_ACCOUNT=""; NEXT_TOKEN_ENV=""; NEXT_MODE=""
				return 1
			fi
			LAST_ERROR='warm-up health check failed'
			log "warm-up of ${_new_account} failed: ${LAST_ERROR}"
			report_lease "$_new_lease" "$_new_account" "$_new_mode" failure "$LAST_ERROR" || true
			record_attempt "${_new_mode:-none}" "not_adopted" "$LAST_ERROR"
			NEXT_LEASE_ID=""; NEXT_ACCOUNT=""; NEXT_TOKEN_ENV=""; NEXT_MODE=""
			return 1
		fi
		_new_healthy=0
		log "first adoption of ${_new_account}: tunnel is still warming up; adopting the lease under health watch"
	fi

	# The new session is live (or tentatively adopted as the first one). Persist
	# it before releasing the old lease, so a crash here can never leave the
	# control plane thinking the old account is still the owner of this router
	# while LEASE_FILE already names the new one.
	_old_lease="${LEASE_ID:-}"
	_old_account="${LEASE_ACCOUNT:-}"
	_old_mode="${LEASE_MODE:-}"
	_old_claimed="${LEASE_CLAIMED:-0}"
	_old_token_env="${LEASE_TOKEN_ENV:-}"
	_old_healthy="${LEASE_HEALTHY_ONCE:-0}"
	LEASE_ID="$_new_lease"
	LEASE_ACCOUNT="$_new_account"
	LEASE_TOKEN_ENV="$_new_env"
	LEASE_MODE="$_new_mode"
	LEASE_CLAIMED="$(now)"
	if ! save_lease; then
		log "cannot persist the new lease; rolling back"
		LEASE_ID="$_old_lease"
		LEASE_ACCOUNT="$_old_account"
		LEASE_MODE="$_old_mode"
		LEASE_CLAIMED="$_old_claimed"
		LEASE_TOKEN_ENV="$_old_token_env"
		restore_link "$_prev_link" || log "rollback after lease-persist failure failed"
		LAST_ERROR='could not persist lease state'
		report_lease "$_new_lease" "$_new_account" "$_new_mode" failure "$LAST_ERROR" || true
		record_attempt "${_new_mode:-none}" "not_adopted" "$LAST_ERROR"
		NEXT_LEASE_ID=""; NEXT_ACCOUNT=""; NEXT_TOKEN_ENV=""; NEXT_MODE=""
		return 1
	fi
	LEASE_HEALTHY_ONCE="$_new_healthy"
	mark_applied "$_new_lease" || log "could not record the applied lease id"

	if [ -n "$_old_lease" ] && [ "$_old_lease" != "$_new_lease" ]; then
		if [ "$_old_healthy" != 1 ]; then
			report_lease "$_old_lease" "$_old_account" "$_old_mode" aborted 'replaced before the tunnel became healthy' || true
		elif ! report_lease "$_old_lease" "$_old_account" "$_old_mode" success ''; then
			log "previous lease ${_old_lease} release is queued; it will be retried"
		fi
	fi
	cleanup_sessions
	record_attempt "${_new_mode:-none}" "adopted" ""
	log "active account is now ${LEASE_ACCOUNT} (lease ${LEASE_ID}, mode ${LEASE_MODE}, health ${_new_healthy})"
	NEXT_LEASE_ID=""; NEXT_ACCOUNT=""; NEXT_TOKEN_ENV=""; NEXT_MODE=""
	return 0
}

on_signal() {
	if [ "$SIGNAL_BUSY" = 1 ]; then
		return 0
	fi
	SIGNAL_BUSY=1
	_sig="${1:-TERM}"
	# The idle sleep runs in the background so SIGUSR1 can interrupt wait(1);
	# stop it now so no helper outlives the agent.
	if [ -n "${_idle_sleep_pid:-}" ]; then
		kill "$_idle_sleep_pid" 2>/dev/null
		_idle_sleep_pid=""
	fi
	log "signal ${_sig}: returning lease without penalty"
	if [ -n "${LEASE_ID:-}" ]; then
		report_lease "$LEASE_ID" "$LEASE_ACCOUNT" "$LEASE_MODE" aborted 'agent stopped' || true
	fi
	# A signal can land in the middle of a hand-off: the freshly claimed lease
	# has not been adopted yet, so release it too instead of leaving it active
	# until its TTL expires.
	if [ -n "${NEXT_LEASE_ID:-}" ] && [ "$NEXT_LEASE_ID" != "${LEASE_ID:-}" ]; then
		report_lease "$NEXT_LEASE_ID" "$NEXT_ACCOUNT" "$NEXT_MODE" aborted 'agent stopped during hand-off' || true
	fi
	rm -f "$PID_FILE" "$SWITCH_REQUEST" 2>/dev/null
	if [ "$LOCKED" = 1 ]; then
		lock_release "$AGENT_LOCK"
		LOCKED=0
	fi
	exit 0
}

cmd_run() {
	load_config
	mkdir -p "$GT_STATE_DIR" "$GT_SESSION_DIR/sessions" "$GT_TOKEN_DIR" "$PENDING_REPORT_DIR" 2>/dev/null
	chmod 700 "$GT_STATE_DIR" "$GT_SESSION_DIR" "$GT_TOKEN_DIR" "$PENDING_REPORT_DIR" 2>/dev/null

	# Exactly one agent may own the lease. A procd respawn can overlap with a
	# dying predecessor; a stale lock from SIGKILL is recovered by lock_acquire.
	if ! lock_acquire "$AGENT_LOCK"; then
		log "another rotation agent already owns ${GT_STATE_DIR}; exiting"
		exit 1
	fi
	LOCKED=1
	LEASE_ID=""
	LEASE_ACCOUNT=""
	LEASE_TOKEN_ENV=""
	LEASE_MODE=""
	LEASE_CLAIMED="0"
	LEASE_HEALTHY_ONCE=0
	LAST_ERROR=""
	CLAIM_KIND="none"
	CLAIM_REASON=""
	NEXT_LEASE_ID=""
	NEXT_ACCOUNT=""
	NEXT_TOKEN_ENV=""
	NEXT_MODE=""
	FORCE_SWITCH=0
	FAILS=0
	OFFLINE=0
	ROTATE_FAILS=0
	ROTATE_RETRY_AT=0
	_idle_sleep_pid=""

	# Install the signal traps BEFORE the pid file becomes visible. LuCI and the
	# watchdog send SIGUSR1 to that pid; a signal arriving between the pid write
	# and the trap setup would hit the default action (terminate) and drop the
	# agent instead of asking it for a fast switch. Before this point the pid
	# file does not exist, so a signal can at worst leave a stale lock that the
	# next start reclaims, never an orphaned pid file.
	trap 'on_signal TERM' TERM
	trap 'on_signal INT' INT
	trap 'on_signal HUP' HUP
	trap 'FORCE_SWITCH=1' USR1

	_tmp="$PID_FILE.$$"
	if ( umask 077; printf '%s\n' "$$" >"$_tmp" ) 2>/dev/null && mv -f "$_tmp" "$PID_FILE" 2>/dev/null; then
		:
	else
		rm -f "$_tmp" 2>/dev/null
		log "cannot write pid file ${PID_FILE}"
		lock_release "$AGENT_LOCK"
		LOCKED=0
		exit 1
	fi
	# Startup beat: the watchdog must not see a stale file while the first claim
	# and the lease restore below are still in flight.
	beat


	# Restore a lease that survived a procd respawn: a restart must not burn a
	# new account, and a lease that cannot be staged any more is released.
	if load_lease; then
		log "restored lease ${LEASE_ID} for ${LEASE_ACCOUNT}"
		if [ "$(applied_lease)" != "$LEASE_ID" ]; then
			_prev_link="$(current_target)"
			if stage_session "$LEASE_ACCOUNT" "$LEASE_TOKEN_ENV" "$LEASE_ID" && wait_healthy; then
				mark_applied "$LEASE_ID" || log "could not record restored lease as applied"
			else
				log "restored lease ${LEASE_ID} could not be staged; releasing it"
				_cur="$(current_target)"
				if [ "$_cur" != "$_prev_link" ]; then
					restore_link "$_prev_link" || log "rollback after restore failure failed"
				fi
				report_lease "$LEASE_ID" "$LEASE_ACCOUNT" "$LEASE_MODE" aborted 'respawn staging failed' || true
				clear_lease
			fi
		fi
		if [ -n "${LEASE_ID:-}" ]; then
			case "${LEASE_ID:-}" in
				local-*) LEASE_MODE=local ;;
				*) LEASE_MODE="${LEASE_MODE:-control}" ;;
			esac
		fi
	fi

	while :; do
		# Refresh the watchdog heartbeat before any blocking work (claim,
		# warm-up, health probes, sleep). A stale file means "restart me".
		beat
		if [ -d "$PENDING_REPORT_DIR" ]; then
			flush_pending_reports
		fi
		if [ -f "$SWITCH_REQUEST" ]; then
			rm -f "$SWITCH_REQUEST"
			FORCE_SWITCH=1
		fi


		if [ -z "${LEASE_ID:-}" ]; then
			if claim_next 1; then
				if apply_next_lease; then
					OFFLINE=0
					FAILS=0
				else
					OFFLINE=$((OFFLINE + 1))
					log "lease hand-off failed on this router (attempt ${OFFLINE}): ${LAST_ERROR:-unknown}"
					_sleep=$((OFFLINE * 2000))
					[ "$_sleep" -gt 10000 ] && _sleep=10000
					sleep_ms "$_sleep"
					continue
				fi
			else
				OFFLINE=$((OFFLINE + 1))
				record_attempt "${CLAIM_KIND:-none}" "no_lease" "${CLAIM_REASON:-no eligible account}"
				log "no account available right now (attempt ${OFFLINE}): ${CLAIM_REASON:-pool is empty}"
				_sleep=$((OFFLINE * 2000))
				[ "$_sleep" -gt 10000 ] && _sleep=10000
				sleep_ms "$_sleep"
				continue
			fi
		fi

		health_check
		_hc=$?
		record_health "$_hc"
		if [ "$_hc" = 0 ]; then
			FAILS=0
			if [ "${LEASE_HEALTHY_ONCE:-0}" != 1 ]; then
				LEASE_HEALTHY_ONCE=1
				log "tunnel is healthy on ${LEASE_ACCOUNT} (lease ${LEASE_ID})"
			fi
		else
			FAILS=$((FAILS + 1))
			log "health check failed (${FAILS}/${GT_HEALTH_FAIL_LIMIT}) on ${LEASE_ACCOUNT}"
			if [ "${LEASE_HEALTHY_ONCE:-0}" != 1 ]; then
				# The tunnel has not been healthy once since this lease was adopted:
				# a cold start may still be in flight or the local tunnel is down. That
				# is not this account's fault, so the lease is kept, nothing is
				# reported as an account failure and no rotation is attempted for it.
				if [ "$FORCE_SWITCH" = "1" ]; then
					log 'switch request held back: the tunnel has not been healthy on this lease yet'
				fi
				FORCE_SWITCH=0
				heartbeat_lease
				sleep_ms "$((GT_HEALTH_INTERVAL * 1000))"
				continue
			fi
			if [ "$FAILS" -ge "$GT_HEALTH_FAIL_LIMIT" ] || [ "$FORCE_SWITCH" = "1" ]; then
				# A tunnel that was healthy on this lease and stopped answering is
				# charged to the account so the next claim moves to another one.
				_hfail="health check failed ${FAILS} times"
				LAST_ERROR="$_hfail"
				log "releasing ${LEASE_ID} on ${LEASE_ACCOUNT}: ${_hfail}"
				report_lease "$LEASE_ID" "$LEASE_ACCOUNT" "$LEASE_MODE" failure "$_hfail" || true
				record_attempt "${LEASE_MODE:-none}" "released" "$_hfail"
				clear_lease
				FORCE_SWITCH=0
				FAILS=0
				continue
			fi
		fi
		if [ "$FORCE_SWITCH" = "1" ] || { [ "$(lease_age)" -ge "$GT_ROTATE_AFTER" ] && [ "$(now)" -ge "$ROTATE_RETRY_AT" ]; }; then
			if claim_next 1 && apply_next_lease; then
				ROTATE_FAILS=0
				ROTATE_RETRY_AT=0
			else
				# Both "no eligible account" and a failed hand-over must back off.
				# Continuing immediately with lease_age still above rotate_after
				# would hammer the control plane in a tight loop.
				ROTATE_FAILS=$((ROTATE_FAILS + 1))
				_ro_wait=$((ROTATE_FAILS * GT_HEALTH_INTERVAL))
				[ "$_ro_wait" -lt 5 ] && _ro_wait=5
				[ "$_ro_wait" -gt "$GT_ROTATE_AFTER" ] && _ro_wait="$GT_ROTATE_AFTER"
				ROTATE_RETRY_AT=$(( $(now) + _ro_wait ))
				log "rotation hand-off did not complete; retrying in ${_ro_wait}s (the previous session remains in place)"
			fi
			FORCE_SWITCH=0
			FAILS=0
			continue
		fi

		heartbeat_lease
		# Run the idle sleep in the background and wait for it. A trap for SIGUSR1
		# only runs after a foreground child exits, so a plain "sleep 20" would
		# delay "Switch account now" and the watchdog's fast switch by the rest of
		# the interval. wait(1) returns early when a trapped signal arrives, so the
		# next loop iteration acts on FORCE_SWITCH at once.
		sleep_ms "$((GT_HEALTH_INTERVAL * 1000))" &
		_idle_sleep_pid=$!
		wait "$_idle_sleep_pid" 2>/dev/null
		kill "$_idle_sleep_pid" 2>/dev/null
		wait "$_idle_sleep_pid" 2>/dev/null
	done
}

cmd_claim() {
	load_config
	if claim_next 1; then
		printf 'lease=%s account=%s token_env=%s mode=%s\n' \
			"$NEXT_LEASE_ID" "$NEXT_ACCOUNT" "$NEXT_TOKEN_ENV" "$NEXT_MODE"
		# One-shot diagnostic claim: hand the lease straight back without a
		# penalty, otherwise a debug call would hold an account until its TTL.
		report_lease "$NEXT_LEASE_ID" "$NEXT_ACCOUNT" "$NEXT_MODE" aborted 'one-shot claim released' || true
		return 0
	fi
	printf 'no account available: %s\n' "${CLAIM_REASON:-pool is empty}" >&2
	return 1
}

cmd_health() {
	load_config
	if health_check; then
		record_health 0
		return 0
	fi
	record_health 1
	return 1
}

cmd_status() {
	load_config
	printf 'control_url=%s\n' "$GT_CONTROL_URL"
	printf 'lease_file=%s\n' "$LEASE_FILE"
	if [ -L "$CURRENT_LINK" ]; then
		printf 'active_link=%s\n' "$(readlink "$CURRENT_LINK")"
	else
		printf 'active_link=none\n'
	fi
	if load_lease; then
		printf 'lease=%s account=%s mode=%s age=%ss\n' \
			"$LEASE_ID" "$LEASE_ACCOUNT" "${LEASE_MODE:-control}" "$(lease_age)"
	else
		printf 'lease=none\n'
	fi
	# Cheap by design: the last real probe (run loop, warm-up, restore or the
	# watchdog) is cached in health.state. A cached result older than
	# three probe intervals plus a grace margin is reported as "unknown"
	# rather than reused. GT_STATUS_PROBE=1 forces a fresh probe.
	if [ "${GT_STATUS_PROBE:-0}" = 1 ]; then
		if health_check; then record_health 0; else record_health 1; fi
	fi
	_hs=""
	[ -r "$HEALTH_FILE" ] && _hs="$(cat "$HEALTH_FILE" 2>/dev/null)"
	_hstate="${_hs%% *}"
	_hat="${_hs##* }"
	case "$_hstate" in ok|fail) ;; *) _hstate="unknown" ;; esac
	case "$_hat" in ''|*[!0-9]*) _hstate="unknown"; _hat=0 ;; esac
	_hmax=$(( GT_HEALTH_INTERVAL * 3 + 15 ))
	if [ "$_hstate" != unknown ] && [ $(( $(now) - _hat )) -gt "$_hmax" ]; then
		_hstate="unknown"
	fi
	printf 'health=%s\n' "$_hstate"
	# Last claim/adoption outcome recorded by the running agent: lets the LuCI
	# page explain a missing lease without guessing. Diagnostic only; the token
	# never passes through this file.
	_la_mode=""
	_la_result=""
	_la_error=""
	_la_epoch=0
	if [ -r "$RESULT_FILE" ]; then
		while IFS= read -r _la_line; do
			case "$_la_line" in
				mode=*) _la_mode="${_la_line#mode=}" ;;
				result=*) _la_result="${_la_line#result=}" ;;
				error=*) _la_error="${_la_line#error=}" ;;
				epoch=*) _la_epoch="${_la_line#epoch=}" ;;
			esac
		done <"$RESULT_FILE"
	fi
	case "$_la_epoch" in ''|*[!0-9]*) _la_epoch=0 ;; esac
	if [ -n "$_la_mode" ] || [ -n "$_la_result" ]; then
		_la_age=$(( $(now) - _la_epoch ))
		[ "$_la_age" -lt 0 ] && _la_age=0
		printf 'last_mode=%s\n' "$_la_mode"
		printf 'last_result=%s\n' "$_la_result"
		printf 'last_error=%s\n' "$_la_error"
		printf 'last_age=%s\n' "$_la_age"
	fi
	if [ -d "$PENDING_REPORT_DIR" ]; then
		_pc=0
		for _pf in "$PENDING_REPORT_DIR"/report.*; do
			[ -f "$_pf" ] && _pc=$((_pc + 1))
		done
		printf 'pending_reports=%s\n' "$_pc"
	fi
}

cmd_request_switch() {
	load_config
	mkdir -p "$GT_STATE_DIR" 2>/dev/null
	_tmp="$SWITCH_REQUEST.$$"
	if ! ( umask 077; now >"$_tmp" ) 2>/dev/null || ! mv -f "$_tmp" "$SWITCH_REQUEST" 2>/dev/null; then
		rm -f "$_tmp" 2>/dev/null
		log "cannot write switch request ${SWITCH_REQUEST}"
		return 1
	fi
	_pid=""
	if [ -r "$PID_FILE" ]; then
		_pid="$(cat "$PID_FILE" 2>/dev/null)"
	fi
	case "$_pid" in
		''|*[!0-9]*)
			rm -f "$SWITCH_REQUEST" 2>/dev/null
			log 'switch requested but no agent pid is known'
			return 1
			;;
	esac
	if ! kill -0 "$_pid" 2>/dev/null; then
		rm -f "$SWITCH_REQUEST" 2>/dev/null
		log "switch requested but agent pid ${_pid} is not running"
		return 1
	fi
	kill -USR1 "$_pid" 2>/dev/null || true
	return 0
}

case "${1:-run}" in
	run) cmd_run ;;
	claim) cmd_claim ;;
	health) cmd_health ;;
	status) cmd_status ;;
	request-switch) cmd_request_switch ;;
	*)
		printf 'usage: %s [run|claim|health|status|request-switch]\n' "$PROG" >&2
		exit 2
		;;
esac
