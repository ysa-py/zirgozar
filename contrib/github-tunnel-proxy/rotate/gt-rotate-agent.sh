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
#     the previous lease is released as success. A failed warm-up restores the
#     previous link (rollback) and reports the new lease as failed.
#   * Failures and expired leases are reported so the control plane applies its
#     exponential cooldown. When the control plane is unreachable a local,
#     persisted round-robin (gt-rotate-local-rr.sh) keeps the tunnel online.
#   * BusyBox ash compatible: no bashisms, no arrays, no pipefail, no flock.
set -u

PROG=gt-rotate-agent

log() {
	_msg="$(date '+%Y-%m-%d %H:%M:%S') ${PROG}: $*"
	if [ -n "${GT_LOG_FILE:-}" ]; then
		printf '%s\n' "$_msg" >>"$GT_LOG_FILE" 2>/dev/null
	fi
	if command -v logger >/dev/null 2>&1; then
		logger -t "$PROG" -- "$*" 2>/dev/null
		return 0
	fi
	printf '%s\n' "$_msg" >&2
}

now() { date +%s; }

# beat - refresh <state_dir>/heartbeat atomically (write to a temporary file in
# the same directory, then rename it into place).
#
# gt-rotate-watchdog.sh treats a missing or stale (<stale_after> seconds)
# timestamp as a hung agent and hard-restarts the service, so this file has to
# be refreshed on startup and on every loop iteration. The HTTP heartbeat
# (heartbeat_lease) is not a substitute: it is skipped for local/offline leases
# and is only sent after a successful health check, so a healthy but offline
# agent would look dead to the watchdog.
beat() {
	_btmp="$HEARTBEAT_FILE.$$"
	if printf '%s\n' "$(now)" >"$_btmp" 2>/dev/null; then
		mv -f "$_btmp" "$HEARTBEAT_FILE" 2>/dev/null || rm -f "$_btmp"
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
	GT_AGENT_KEY="$(cfg agent_key "${GT_AGENT_KEY:-}" '')"
	GT_LABEL="$(cfg label "${GT_LABEL:-}" 'openwrt-router')"
	GT_LEASE_TTL="$(cfg lease_ttl "${GT_LEASE_TTL:-}" '300')"
	GT_ROTATE_AFTER="$(cfg rotate_after "${GT_ROTATE_AFTER:-}" '600')"
	GT_OVERLAP_MS="$(cfg overlap_ms "${GT_OVERLAP_MS:-}" '500')"
	GT_WARM_CHECKS="$(cfg warm_checks "${GT_WARM_CHECKS:-}" '2')"
	GT_HEALTH_INTERVAL="$(cfg health_interval "${GT_HEALTH_INTERVAL:-}" '20')"
	GT_HEALTH_FAIL_LIMIT="$(cfg health_fail_limit "${GT_HEALTH_FAIL_LIMIT:-}" '2')"
	GT_HEALTH_CMD="$(cfg health_cmd "${GT_HEALTH_CMD:-}" '')"
	GT_SWITCH_CMD="$(cfg switch_cmd "${GT_SWITCH_CMD:-}" '/etc/init.d/zirgozar reload')"
	GT_LOCAL_FALLBACK="$(cfg local_fallback "${GT_LOCAL_FALLBACK:-}" '1')"
	GT_TOKEN_DIR="$(cfg token_dir "${GT_TOKEN_DIR:-}" '/etc/zirgozar/gt-tokens')"
	GT_LOCAL_PORT="$(cfg local_port "${GT_LOCAL_PORT:-}" '1080')"
	GT_TUNNEL_MATCH="$(cfg tunnel_match "${GT_TUNNEL_MATCH:-}" 'xray')"
	GT_STATE_DIR="$(cfg state_dir "${GT_STATE_DIR:-}" '/var/run/zirgozar-gt')"
	GT_SESSION_DIR="$(cfg session_dir "${GT_SESSION_DIR:-}" '/etc/zirgozar/gt')"
	GT_LOG_FILE="$(cfg log_file "${GT_LOG_FILE:-}" '')"
	LOCAL_RR="$(cfg local_rr "${GT_LOCAL_RR:-}" '/usr/libexec/zirgozar/gt-rotate-local-rr.sh')"

	LEASE_FILE="$GT_STATE_DIR/lease"
	SWITCH_REQUEST="$GT_STATE_DIR/switch-request"
	PID_FILE="$GT_STATE_DIR/agent.pid"
	HEARTBEAT_FILE="$GT_STATE_DIR/heartbeat"
	APPLIED_FILE="$GT_STATE_DIR/applied"
	CURRENT_LINK="$GT_SESSION_DIR/current"
	export GT_STATE_DIR GT_SESSION_DIR GT_TOKEN_DIR GT_CONTROL_URL
}

# ---------------------------------------------------------------- utilities

sleep_ms() {
	_ms="$1"
	if command -v usleep >/dev/null 2>&1; then
		if usleep "$((_ms * 1000))" 2>/dev/null; then
			return 0
		fi
	fi
	_sec=$((_ms / 1000))
	if [ "$_sec" -ge 1 ]; then
		sleep "$_sec"
		return 0
	fi
	sleep 1
}

# json_get <dotted.path> - reads $JSON. Prefers jsonfilter (OpenWrt), falls back
# to a portable sed split so no extra package is required.
json_get() {
	_path="$1"
	if command -v jsonfilter >/dev/null 2>&1; then
		jsonfilter -s "$JSON" -e "@.${_path}" 2>/dev/null | head -n 1
		return 0
	fi
	# Split the flat object on commas so every key/value pair is on its own line,
	# then take the FIRST match: a greedy ".*" regex would return the last match
	# (the standby account) instead of the leased one.
	_key="${_path##*.}"
	printf '%s' "$JSON" | tr ',' '\n' |
		sed -n "s/^[[:space:]]*\"${_key}\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}[[:space:]]*\}\{0,1\}[[:space:]]*$/\1/p" |
		head -n 1
}

http_post() { # http_post <path> <json-body>
	_ppath="$1"
	_pbody="$2"
	if command -v curl >/dev/null 2>&1; then
		curl -fsS --max-time 8 -H 'Content-Type: application/json' \
			-H "x-gt-key: ${GT_AGENT_KEY}" -X POST -d "$_pbody" \
			"${GT_CONTROL_URL}${_ppath}"
		return $?
	fi
	if command -v uclient-fetch >/dev/null 2>&1; then
		uclient-fetch -q -O - --timeout=8 -H 'Content-Type: application/json' \
			-H "x-gt-key: ${GT_AGENT_KEY}" --post-data="$_pbody" \
			"${GT_CONTROL_URL}${_ppath}"
		return $?
	fi
	if command -v wget >/dev/null 2>&1; then
		wget -q -O - --timeout=8 --header='Content-Type: application/json' \
			--header="x-gt-key: ${GT_AGENT_KEY}" --post-data="$_pbody" \
			"${GT_CONTROL_URL}${_ppath}"
		return $?
	fi
	log 'no HTTP client found (install curl or uclient-fetch)'
	return 127
}

# ------------------------------------------------------------- lease state

save_lease() {
	_tmp="$LEASE_FILE.$$"
	{
		printf 'LEASE_ID=%s\n' "${LEASE_ID:-}"
		printf 'LEASE_ACCOUNT=%s\n' "${LEASE_ACCOUNT:-}"
		printf 'LEASE_TOKEN_ENV=%s\n' "${LEASE_TOKEN_ENV:-}"
		printf 'LEASE_MODE=%s\n' "${LEASE_MODE:-control}"
		printf 'LEASE_CLAIMED=%s\n' "${LEASE_CLAIMED:-0}"
	} >"$_tmp" && chmod 600 "$_tmp" && mv -f "$_tmp" "$LEASE_FILE"
}

# Parsed line by line instead of sourced: a lease file is data, not code.
load_lease() {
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
	[ -n "${LEASE_ID:-}" ] || return 1
	return 0
}

clear_lease() {
	LEASE_ID=""
	LEASE_ACCOUNT=""
	LEASE_TOKEN_ENV=""
	LEASE_MODE=""
	LEASE_CLAIMED="0"
	rm -f "$LEASE_FILE"
}

applied_lease() {
	if [ -r "$APPLIED_FILE" ]; then
		cat "$APPLIED_FILE" 2>/dev/null
	fi
}

mark_applied() {
	_tmp="$APPLIED_FILE.$$"
	printf '%s\n' "$1" >"$_tmp" && mv -f "$_tmp" "$APPLIED_FILE"
}

lease_age() {
	if [ -z "${LEASE_CLAIMED:-}" ]; then
		printf '0'
		return 0
	fi
	_age=$(( $(now) - LEASE_CLAIMED ))
	if [ "$_age" -lt 0 ]; then
		_age=0
	fi
	printf '%s' "$_age"
}

# ------------------------------------------------------------ tunnel control

health_check() {
	if [ -n "${GT_HEALTH_CMD}" ]; then
		sh -c "$GT_HEALTH_CMD" >/dev/null 2>&1
		return $?
	fi
	if command -v nc >/dev/null 2>&1; then
		nc -z 127.0.0.1 "$GT_LOCAL_PORT" >/dev/null 2>&1
		return $?
	fi
	if command -v pidof >/dev/null 2>&1; then
		pidof "$GT_TUNNEL_MATCH" >/dev/null 2>&1
		return $?
	fi
	return 0
}

run_switch_hook() {
	if [ -z "${GT_SWITCH_CMD}" ]; then
		return 0
	fi
	sh -c "$GT_SWITCH_CMD" >/dev/null 2>&1
	return $?
}

# resolve_token <label> <token-env-name> - the token never leaves the router.
resolve_token() {
	_rlabel="$1"
	_renv="${2:-}"
	if [ -r "$GT_TOKEN_DIR/$_rlabel" ]; then
		tr -d '\r\n' <"$GT_TOKEN_DIR/$_rlabel"
		return 0
	fi
	case "$_renv" in
		''|*[!A-Za-z0-9_]*)
			return 1
			;;
	esac
	if command -v printenv >/dev/null 2>&1; then
		printenv "$_renv"
		return $?
	fi
	return 1
}

# swap_link <target-dir>
#
# Points $CURRENT_LINK at <target-dir> with rename(2) whenever the platform has
# `mv -T` (GNU coreutils / newer BusyBox), which is atomic. Older BusyBox has no
# -T, and plain `mv` would move the new link *inside* the old directory target
# (POSIX follows a symlink-to-directory destination), so the fallback uses
# `ln -sfn`, the standard OpenWrt pattern. The previous session keeps serving
# traffic until the switch hook runs.
swap_link() {
	_target="$1"
	[ -n "$_target" ] || return 1
	ln -sfn "$_target" "${CURRENT_LINK}.new" || return 1
	if mv -Tf "${CURRENT_LINK}.new" "$CURRENT_LINK" 2>/dev/null; then
		return 0
	fi
	rm -f "${CURRENT_LINK}.new" 2>/dev/null
	if ln -sfn "$_target" "$CURRENT_LINK"; then
		return 0
	fi
	log "failed to swap ${CURRENT_LINK} -> ${_target}"
	return 1
}

restore_link() { # restore_link <previous-target>
	_prev="$1"
	if [ -n "$_prev" ] && [ -d "$_prev" ]; then
		swap_link "$_prev" || return 1
		run_switch_hook
		return 0
	fi
	return 1
}

stage_session() { # stage_session <label> <token-env> <lease-id>
	_slabel="$1"
	_senv="${2:-}"
	_slease="$3"
	_stoken="$(resolve_token "$_slabel" "$_senv")" || {
		log "no token available for account ${_slabel} (expected ${GT_TOKEN_DIR}/${_slabel} or env ${_senv})"
		return 1
	}
	if [ -z "$_stoken" ]; then
		log "token for account ${_slabel} is empty"
		return 1
	fi
	_stage="$GT_SESSION_DIR/sessions/${_slabel}-${_slease}"
	rm -rf "$_stage"
	mkdir -p "$_stage" || return 1
	chmod 700 "$_stage" 2>/dev/null
	(
		umask 077
		printf '%s\n' "$_stoken" >"$_stage/token"
		printf '%s\n' "$_slabel" >"$_stage/label"
		printf '%s\n' "$_senv" >"$_stage/token_env"
		printf '%s\n' "$(now)" >"$_stage/staged_at"
	)
	swap_link "$_stage" || return 1
	run_switch_hook
	return 0
}

wait_healthy() {
	_tries="${GT_WARM_CHECKS:-2}"
	if [ "$_tries" -lt 1 ]; then
		_tries=1
	fi
	_i=1
	while [ "$_i" -le "$_tries" ]; do
		sleep_ms "${GT_OVERLAP_MS:-500}"
		if health_check; then
			return 0
		fi
		_i=$((_i + 1))
	done
	return 1
}

# Only the session that is currently applied is kept: rollback happens before
# this runs, so older staged directories are dead weight (and hold old tokens).
cleanup_sessions() {
	_cur=""
	if [ -L "$CURRENT_LINK" ]; then
		_cur="$(readlink "$CURRENT_LINK")"
	fi
	for _dir in "$GT_SESSION_DIR"/sessions/*; do
		[ -d "$_dir" ] || continue
		if [ "$_dir" != "$_cur" ]; then
			rm -rf "$_dir"
		fi
	done
}

# ------------------------------------------------------------- control plane

NEXT_LEASE_ID=""
NEXT_ACCOUNT=""
NEXT_TOKEN_ENV=""
NEXT_MODE=""

claim_next() { # claim_next <allow-local-fallback 0|1>
	_allow_local="${1:-0}"
	NEXT_LEASE_ID=""
	NEXT_ACCOUNT=""
	NEXT_TOKEN_ENV=""
	NEXT_MODE=""
	JSON=""
	_body="{\"owner\":\"${GT_LABEL}\",\"ttlSeconds\":${GT_LEASE_TTL},\"idempotencyKey\":\"${GT_LABEL}-$(now)-$$\",\"runId\":\"$$-$(now)\"}"
	if JSON="$(http_post /api/rotation/claim "$_body" 2>/dev/null)"; then
		if [ -n "$JSON" ]; then
			NEXT_LEASE_ID="$(json_get leaseId)"
			NEXT_ACCOUNT="$(json_get account.label)"
			NEXT_TOKEN_ENV="$(json_get account.tokenEnv)"
			NEXT_MODE="control"
			if [ -n "$NEXT_LEASE_ID" ] && [ -n "$NEXT_ACCOUNT" ]; then
				return 0
			fi
		fi
	fi
	if [ "$_allow_local" = "1" ] && [ "$GT_LOCAL_FALLBACK" = "1" ] && [ -x "$LOCAL_RR" ]; then
		if _local="$(sh "$LOCAL_RR" next 2>/dev/null)" && [ -n "$_local" ]; then
			NEXT_LEASE_ID="local-$(now)"
			NEXT_ACCOUNT="$_local"
			NEXT_TOKEN_ENV=""
			NEXT_MODE="local"
			log "control plane unreachable: local round-robin selected ${NEXT_ACCOUNT}"
			return 0
		fi
	fi
	return 1
}

report_lease_by_id() { # report_lease_by_id <lease-id> <outcome> <error>
	_rlease="$1"
	_routcome="$2"
	_rerror="${3:-}"
	case "$_rlease" in
		''|local-*)
			if [ "${NEXT_MODE:-}" = "local" ] || [ "${LEASE_MODE:-}" = "local" ]; then
				if [ -x "$LOCAL_RR" ] && [ -n "${LEASE_ACCOUNT:-}" ]; then
					sh "$LOCAL_RR" report "$LEASE_ACCOUNT" "$_routcome" >/dev/null 2>&1
				fi
			fi
			return 0
			;;
	esac
	_json_err="$(printf '%s' "$_rerror" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n')"
	_body="{\"leaseId\":${_rlease},\"outcome\":\"${_routcome}\",\"error\":\"${_json_err}\",\"owner\":\"${GT_LABEL}\"}"
	if http_post /api/rotation/report "$_body" >/dev/null 2>&1; then
		return 0
	fi
	log "failed to report lease ${_rlease} (${_routcome}) to the control plane"
	return 1
}

heartbeat_lease() {
	case "${LEASE_ID:-}" in
		''|local-*) return 0 ;;
	esac
	_body="{\"leaseId\":${LEASE_ID},\"ttlSeconds\":${GT_LEASE_TTL}}"
	http_post /api/rotation/heartbeat "$_body" >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------- lifecycle

apply_next_lease() { # adopt the NEXT_* lease
	_prev_link=""
	if [ -L "$CURRENT_LINK" ]; then
		_prev_link="$(readlink "$CURRENT_LINK")"
	fi

	if ! stage_session "$NEXT_ACCOUNT" "$NEXT_TOKEN_ENV" "$NEXT_LEASE_ID"; then
		report_lease_by_id "$NEXT_LEASE_ID" failure 'token unavailable on router'
		return 1
	fi
	if ! wait_healthy; then
		log "warm-up of ${NEXT_ACCOUNT} failed; rolling back to the previous session"
		restore_link "$_prev_link"
		report_lease_by_id "$NEXT_LEASE_ID" failure 'warm-up health check failed'
		return 1
	fi

	# The new session is proven healthy: release the previous lease as success
	# and adopt the new one, so there is no window without a working tunnel.
	if [ -n "${LEASE_ID:-}" ] && [ "${LEASE_ID}" != "$NEXT_LEASE_ID" ]; then
		report_lease_by_id "$LEASE_ID" success ''
	fi

	LEASE_ID="$NEXT_LEASE_ID"
	LEASE_ACCOUNT="$NEXT_ACCOUNT"
	LEASE_TOKEN_ENV="$NEXT_TOKEN_ENV"
	LEASE_MODE="$NEXT_MODE"
	LEASE_CLAIMED="$(now)"
	save_lease
	mark_applied "$LEASE_ID"
	cleanup_sessions
	log "active account is now ${LEASE_ACCOUNT} (lease ${LEASE_ID}, mode ${LEASE_MODE})"
	return 0
}

on_signal() {
	log "signal ${1}: returning lease ${LEASE_ID:-none} without penalty"
	if [ -n "${LEASE_ID:-}" ]; then
		report_lease_by_id "$LEASE_ID" aborted 'agent stopped'
	fi
	# A signal can land in the middle of a hand-off: the freshly claimed lease
	# has not been adopted yet, so release it too instead of leaving it active
	# until its TTL expires.
	if [ -n "${NEXT_LEASE_ID:-}" ] && [ "${NEXT_LEASE_ID}" != "${LEASE_ID:-}" ]; then
		case "$NEXT_LEASE_ID" in
			local-*) ;;
			*) report_lease_by_id "$NEXT_LEASE_ID" aborted 'agent stopped during hand-off' ;;
		esac
	fi
	rm -f "$PID_FILE" "$SWITCH_REQUEST"
	exit 0
}

cmd_run() {
	load_config
	mkdir -p "$GT_STATE_DIR" "$GT_SESSION_DIR/sessions" "$GT_TOKEN_DIR" 2>/dev/null
	chmod 700 "$GT_SESSION_DIR" "$GT_TOKEN_DIR" "$GT_STATE_DIR" 2>/dev/null
	printf '%s\n' "$$" >"$PID_FILE"
	# Startup beat: the watchdog must not see a stale file while the first claim
	# and the lease restore below are still in flight.
	beat

	LEASE_ID=""
	LEASE_ACCOUNT=""
	LEASE_TOKEN_ENV=""
	LEASE_MODE=""
	LEASE_CLAIMED="0"
	FORCE_SWITCH=0
	FAILS=0
	OFFLINE=0

	trap 'on_signal TERM' TERM
	trap 'on_signal INT' INT
	trap 'FORCE_SWITCH=1' USR1

	# Restore a lease that survived a procd respawn: a restart must not burn a
	# new account, and a lease that cannot be staged any more is released.
	if load_lease; then
		log "restored lease ${LEASE_ID} for ${LEASE_ACCOUNT}"
		if [ "$(applied_lease)" != "$LEASE_ID" ]; then
			if stage_session "$LEASE_ACCOUNT" "$LEASE_TOKEN_ENV" "$LEASE_ID" && wait_healthy; then
				mark_applied "$LEASE_ID"
			else
				log "restored lease ${LEASE_ID} could not be staged; releasing it"
				report_lease_by_id "$LEASE_ID" aborted 'respawn staging failed'
				clear_lease
			fi
		fi
		case "${LEASE_ID:-}" in
			local-*) LEASE_MODE=local ;;
			*) LEASE_MODE="${LEASE_MODE:-control}" ;;
		esac
	fi

	while :; do
		# Refresh the watchdog heartbeat before any blocking work (claim,
		# warm-up, health probes, sleep). A stale file means "restart me".
		beat
		if [ -f "$SWITCH_REQUEST" ]; then
			rm -f "$SWITCH_REQUEST"
			FORCE_SWITCH=1
		fi

		if [ -z "${LEASE_ID:-}" ]; then
			if claim_next 1 && apply_next_lease; then
				OFFLINE=0
				FAILS=0
			else
				OFFLINE=$((OFFLINE + 1))
				log "no account available right now (attempt ${OFFLINE}); the previous session keeps serving"
				sleep_ms 3000
				continue
			fi
		fi

		if health_check; then
			FAILS=0
		else
			FAILS=$((FAILS + 1))
			log "health check failed (${FAILS}/${GT_HEALTH_FAIL_LIMIT}) on ${LEASE_ACCOUNT}"
			if [ "$FAILS" -ge "$GT_HEALTH_FAIL_LIMIT" ] || [ "$FORCE_SWITCH" = "1" ]; then
				# The control plane puts this account on an exponential cooldown,
				# so the next claim immediately moves to a different account.
				report_lease_by_id "$LEASE_ID" failure "health check failed ${FAILS} times"
				clear_lease
				FORCE_SWITCH=0
				FAILS=0
				continue
			fi
		fi

		if [ "$FORCE_SWITCH" = "1" ] || [ "$(lease_age)" -ge "$GT_ROTATE_AFTER" ]; then
			if claim_next 1; then
				apply_next_lease || true
			else
				log 'scheduled rotation postponed: no eligible account'
			fi
			FORCE_SWITCH=0
			FAILS=0
			continue
		fi

		heartbeat_lease
		sleep_ms "$((GT_HEALTH_INTERVAL * 1000))"
	done
}

cmd_claim() {
	load_config
	if claim_next 1; then
		printf 'lease=%s account=%s token_env=%s mode=%s\n' \
			"$NEXT_LEASE_ID" "$NEXT_ACCOUNT" "$NEXT_TOKEN_ENV" "$NEXT_MODE"
		# One-shot diagnostic claim: hand the lease straight back without a
		# penalty, otherwise a debug call would hold an account and later get a
		# soft penalty when the lease expires unreported.
		LEASE_ID="$NEXT_LEASE_ID"
		LEASE_ACCOUNT="$NEXT_ACCOUNT"
		LEASE_TOKEN_ENV="$NEXT_TOKEN_ENV"
		LEASE_MODE="$NEXT_MODE"
		report_lease_by_id "$NEXT_LEASE_ID" aborted 'one-shot claim released'
		return 0
	fi
	printf 'no account available\n' >&2
	return 1
}

cmd_health() {
	load_config
	health_check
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
	if health_check; then
		printf 'health=ok\n'
	else
		printf 'health=fail\n'
	fi
}

cmd_request_switch() {
	load_config
	mkdir -p "$GT_STATE_DIR" 2>/dev/null
	now >"$SWITCH_REQUEST"
	if [ -r "$PID_FILE" ]; then
		_pid="$(cat "$PID_FILE" 2>/dev/null)"
		if [ -n "$_pid" ]; then
			kill -USR1 "$_pid" 2>/dev/null && return 0
		fi
	fi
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
