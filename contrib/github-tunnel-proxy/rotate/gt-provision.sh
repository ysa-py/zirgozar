#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# gt-provision.sh - bounded background worker for automatic GitHub Tunnel
# account provisioning on OpenWrt. The LuCI backend queues work with this
# script; it never does slow GitHub calls inside an rpcd request.
#
#   gt-provision.sh worker <label>         provision the stored token
#   gt-provision.sh device-worker <label>  run the OAuth device flow, then provision
#   gt-provision.sh refresh-worker <label> refresh an expiring token and update the secret
#   gt-provision.sh refresh-loop           periodically refresh expiring tokens while online
#   gt-provision.sh resume                 resume queued/pending jobs and refresh due tokens after boot
#
# BusyBox ash compatible. Tokens are read by the helper from the mode-0600
# token file; they are never passed on argv, written to a log or stored in the
# public state files.
set -u

CONFIG=zirgozar_gt_rotate
STATE_DIR_DEFAULT=/var/run/zirgozar-gt
# Persistent provision state (queued/running jobs and OAuth device files) must
# survive a reboot. /var/run is tmpfs on OpenWrt, so the default lives on
# writable flash; runtime locks stay under runtime_dir() in /var/run.
PROV_STATE_DIR_DEFAULT=/etc/zirgozar/gt-provision
TOKEN_DIR_DEFAULT=/etc/zirgozar/gt-tokens
BIN_DEFAULT=/usr/libexec/zirgozar/zgz-gt-provision
SRC_DEFAULT=/usr/share/zirgozar/gt-provision
API_BASE="${GT_GITHUB_API_BASE:-https://api.github.com}"
GITHUB_BASE="${GT_GITHUB_BASE:-https://github.com}"


log() {
	if command -v logger >/dev/null 2>&1; then
		logger -t gt-provision -- "$*" 2>/dev/null || true
	fi
}

opt() { # opt <option> <default>
	_v="$(uci -q get "$CONFIG.rotation.$1" 2>/dev/null)"
	[ -n "$_v" ] || _v="$2"
	printf '%s' "$_v"
}

valid_label() {
	case "${1:-}" in
		''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) return 1 ;;
	esac
	[ "${#1}" -le 63 ]
}

state_dir() { opt state_dir "$STATE_DIR_DEFAULT"; }
# provision_state_dir: explicit provision_state_dir wins; an explicitly
# customised state_dir is honoured for backward compatibility; the shipped
# runtime default (/var/run) maps to the persistent default instead.
provision_state_dir() {
	_pd="$(opt provision_state_dir '')"
	if [ -n "$_pd" ]; then printf '%s' "$_pd"; return 0; fi
	_sd="$(state_dir)"
	if [ "$_sd" = "$STATE_DIR_DEFAULT" ]; then printf '%s' "$PROV_STATE_DIR_DEFAULT"; else printf '%s' "$_sd"; fi
}
# runtime_dir holds locks and pid files only; it can be recreated after boot.
runtime_dir() { state_dir; }
token_dir() { opt token_dir "$TOKEN_DIR_DEFAULT"; }
prov_bin() { printf '%s' "${GT_PROVISION_BIN:-$BIN_DEFAULT}"; }
prov_src() { printf '%s' "${GT_PROVISION_SRC:-$SRC_DEFAULT}"; }
# Explicit, trusted GitHub connectivity paths configured in UCI. Empty keeps
# direct HTTPS only; no public proxy is ever auto-inserted.
configure_paths() {
	_gt_paths="$(opt github_paths_json '')"
	if [ -n "$_gt_paths" ]; then export GT_PATHS_JSON="$_gt_paths"; fi
}

# lock_pid_recycled <pid> <lockdir>: true when the live pid started AFTER the
# lock directory was created. That cannot happen for a real lock owner, but it
# is exactly what a recycled pid looks like after a reboot, so a stale lock
# with a reused pid does not block recovery forever.
lock_pid_recycled() {
	[ -r "/proc/$1/stat" ] || return 1
	_now="$(date +%s 2>/dev/null)" || return 1
	_ticks=$(sed -n 's/.*) [A-Za-z] \([0-9]*\) .*/\1/p' "/proc/$1/stat" 2>/dev/null | head -1)
	_btime=$(awk '{print int($1)}' /proc/uptime 2>/dev/null)
	case "$_now" in ''|*[!0-9]*) return 1 ;; esac
	case "$_ticks" in ''|*[!0-9]*) return 1 ;; esac
	case "$_btime" in ''|*[!0-9]*) return 1 ;; esac
	_lock_epoch="$(stat -c %Y "$2" 2>/dev/null || echo 0)"
	case "$_lock_epoch" in ''|*[!0-9]*) return 1 ;; esac
	[ "$_lock_epoch" -gt 0 ] || return 1
	_boot_epoch=$((_now - _btime))
	# Linux USER_HZ is 100 on these targets; a few seconds of tolerance keeps
	# the comparison safe against clock granularity.
	_proc_epoch=$((_boot_epoch + _ticks / 100))
	[ "$_proc_epoch" -gt $((_lock_epoch + 3)) ]
}

lock_busy() { # lock_busy <lockdir>
	[ -d "$1" ] || return 1
	_pid="$(cat "$1/pid" 2>/dev/null || true)"
	case "$_pid" in
		''|*[!0-9]*)
			# The owner writes its pid right after mkdir. A fresh lock without a
			# pid belongs to that window and is busy; an old one is stale.
			[ -n "$(find "$1" -maxdepth 0 -mmin +1 2>/dev/null)" ] && return 1
			return 0
			;;
	esac
	kill -0 "$_pid" 2>/dev/null || return 1
	! lock_pid_recycled "$_pid" "$1"
}

lock_acquire() { # lock_acquire <lockdir>
	if mkdir "$1" 2>/dev/null; then
		printf '%s\n' "$$" >"$1/pid"
		return 0
	fi
	if lock_busy "$1"; then
		return 1
	fi
	# Stale lock (owner is gone or the pid was recycled): rename it to a unique
	# path first so a lock another worker just acquired is never deleted. If
	# the rename loses a race, fail closed instead of deleting the winner.
	if mv "$1" "$1.stale.$$" 2>/dev/null; then
		rm -rf "$1.stale.$$" 2>/dev/null || true
	else
		return 1
	fi
	if mkdir "$1" 2>/dev/null; then
		printf '%s\n' "$$" >"$1/pid"
		return 0
	fi
	return 1
}

lock_release() {
	[ -d "$1" ] || return 0
	_pid="$(cat "$1/pid" 2>/dev/null || true)"
	[ "$_pid" = "$$" ] && rm -rf "$1" 2>/dev/null || true
}

state_dir_safe() { # state_dir_safe <dir> <statefile>: reject symlink dir/file
	_dir_safe="$1"; _file_safe="$2"
	[ -d "$_dir_safe" ] && [ ! -L "$_dir_safe" ] || return 1
	if [ -e "$_file_safe" ] || [ -L "$_file_safe" ]; then
		[ -f "$_file_safe" ] && [ ! -L "$_file_safe" ] || return 1
	fi
	return 0
}

write_atomic_shell_state() { # write_atomic_shell_state <dir> <file> <content>
	_dir_w="$1"; _out_w="$2"; _body_w="$3"
	state_dir_safe "$_dir_w" "$_out_w" || return 1
	_tmp="$_dir_w/.state-${_out_w##*/}.tmp.$$"
	if [ -e "$_tmp" ] || [ -L "$_tmp" ]; then return 1; fi
	( umask 077; set -C; printf '%s\n' "$_body_w" >"$_tmp" 2>/dev/null ) || return 1
	chmod 600 "$_tmp" 2>/dev/null || { rm -f "$_tmp"; return 1; }
	sync 2>/dev/null || true
	mv -f "$_tmp" "$_out_w" 2>/dev/null || { rm -f "$_tmp" 2>/dev/null; return 1; }
	sync 2>/dev/null || true
	return 0
}

write_failed_state() { # write_failed_state <state_dir> <label> <step> <code> <message>
	_dir="$1"; _label="$2"; _step="$3"; _code="$4"; _msg="$5"
	case "$_label" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) return 1 ;; esac
	# Labels are restricted to [A-Za-z0-9_.-] and messages are fixed strings, so
	# this hand-built JSON needs no escaping. No credential ever passes here.
	_json="$(printf '{"version":1,"label":"%s","status":"failed","step":"%s","error_code":"%s","error":"%s","updated_at":%s}' \
		"$_label" "$_step" "$_code" "$_msg" "$(date +%s)")"
	write_atomic_shell_state "$_dir" "$_dir/provision-$_label.json" "$_json"
}

write_failed_oauth() { # write_failed_oauth <state_dir> <label> <code> <message>
	_dir="$1"; _label="$2"; _code="$3"; _msg="$4"
	case "$_label" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) return 1 ;; esac
	_json="$(printf '{"version":1,"label":"%s","status":"failed","error_code":"%s","error":"%s","updated_at":%s}' \
		"$_label" "$_code" "$_msg" "$(date +%s)")"
	write_atomic_shell_state "$_dir" "$_dir/oauth-$_label.json" "$_json"
}

provision_flags() { # provision_flags: prints the shared helper flags, one per line
	printf '%s\n' "-repo" "$(opt provision_repo gh-tunnel)"
	printf '%s\n' "-branch" "$(opt provision_branch '')"
	printf '%s\n' "-visibility" "$(opt provision_visibility private)"
	printf '%s\n' "-workflow" "$(prov_src)/gt-rotate-dispatch.yml"
	printf '%s\n' "-rotator" "$(prov_src)/gh-account-rotator.mjs"
	printf '%s\n' "-state-dir" "$(provision_state_dir)"
	printf '%s\n' "-api-base" "$API_BASE"
	printf '%s\n' "-enable-rotation=$(opt provision_enable_rotation 1)"
	printf '%s\n' "-verify-run=$(opt provision_verify_run 1)"
}

run_worker() {
	_label="$1"
	valid_label "$_label" || { log "refused invalid label"; exit 2; }
	configure_paths
	_dir="$(provision_state_dir)"
	_tok="$(token_dir)"
	_lock_dir="$(runtime_dir)"
	mkdir -p "$_dir" "$_lock_dir" 2>/dev/null || true
	chmod 700 "$_dir" "$_lock_dir" 2>/dev/null || true
	_lock="$_lock_dir/provision-$_label.lock"
	lock_acquire "$_lock" || { log "provisioning already running for a label"; exit 0; }
	trap 'lock_release "$_lock"' EXIT INT TERM
	_bin="$(prov_bin)"
	if [ ! -x "$_bin" ]; then
		write_failed_state "$_dir" "$_label" "start" "provision_helper_missing" \
			"the provisioning helper zgz-gt-provision is not installed; reinstall the zirgozar package" || true
		log "provisioning helper missing"
		exit 1
	fi
	# Build the argument list without eval and without any token material.
	# shellcheck disable=SC2046
	set -- $(provision_flags)
	# shellcheck disable=SC2086
	"$_bin" provision -label "$_label" -token-file "$_tok/$_label" "$@" >/dev/null 2>&1
	_rc=$?
	if [ "$_rc" -ne 0 ]; then
		log "provisioning finished with exit $_rc for label $_label"
	fi
	exit "$_rc"
}

run_refresh_worker() {
	_label="$1"
	valid_label "$_label" || { log "refused invalid label"; exit 2; }
	configure_paths
	_dir="$(provision_state_dir)"
	_tok="$(token_dir)"
	_lock_dir="$(runtime_dir)"
	mkdir -p "$_dir" "$_lock_dir" 2>/dev/null || true
	chmod 700 "$_dir" "$_lock_dir" 2>/dev/null || true
	_lock="$_lock_dir/refresh-$_label.lock"
	lock_acquire "$_lock" || { log "token refresh already running for a label"; exit 0; }
	trap 'lock_release "$_lock"' EXIT INT TERM
	_bin="$(prov_bin)"
	if [ ! -x "$_bin" ]; then
		log "provisioning helper missing for refresh"
		exit 1
	fi
	"$_bin" refresh -label "$_label" -state-dir "$_dir" -token-dir "$_tok" \
		-api-base "$API_BASE" -update-secret >/dev/null 2>&1
	exit $?
}

refresh_loop() {
	_interval="${GT_REFRESH_INTERVAL:-900}"
	case "$_interval" in ''|*[!0-9]*) _interval=900 ;; esac
	[ "$_interval" -ge 300 ] || _interval=300
	while :; do
		_tok="$(token_dir)"
		for _f in "$_tok"/*.pair; do
			[ -f "$_f" ] && [ ! -L "$_f" ] || continue
			_base="${_f##*/}"
			_label="${_base%.pair}"
			valid_label "$_label" || continue
			/bin/sh "$0" refresh-worker "$_label" >/dev/null 2>&1 </dev/null || true
		done
		sleep "$_interval"
	done
}

run_device_worker() {
	_label="$1"
	valid_label "$_label" || exit 2
	configure_paths
	_dir="$(provision_state_dir)"
	_tok="$(token_dir)"
	_lock_dir="$(runtime_dir)"
	mkdir -p "$_dir" "$_lock_dir" 2>/dev/null || true
	chmod 700 "$_dir" "$_lock_dir" 2>/dev/null || true
	_lock="$_lock_dir/device-$_label.lock"
	lock_acquire "$_lock" || { log "authorization already running for a label"; exit 0; }
	trap 'lock_release "$_lock"' EXIT INT TERM
	_bin="$(prov_bin)"
	_provider="$(opt oauth_provider github_app_device_flow)"
	case "$_provider" in
		github_app_device_flow)
			_client_id="$(opt github_app_client_id '')"
			if [ -z "$_client_id" ]; then
				write_failed_oauth "$_dir" "$_label" "github_app_not_configured" \
					"the GitHub App client ID is not configured; register a GitHub App with Device Flow and save its public client ID first" || true
				exit 1
			fi
			;;
		legacy_oauth_app)
			_client_id="$(opt oauth_client_id '')"
			if [ -z "$_client_id" ]; then
				write_failed_oauth "$_dir" "$_label" "oauth_client_not_configured" \
					"the OAuth App client ID is not configured; save it in the GitHub Tunnel page first" || true
				exit 1
			fi
			;;
		*)
			write_failed_oauth "$_dir" "$_label" "invalid_auth_provider" \
				"oauth_provider must be github_app_device_flow or legacy_oauth_app" || true
			exit 1
			;;
	esac
	if [ ! -x "$_bin" ]; then
		write_failed_oauth "$_dir" "$_label" "provision_helper_missing" \
			"the provisioning helper zgz-gt-provision is not installed; reinstall the zirgozar package" || true
		exit 1
	fi
	# shellcheck disable=SC2046
	set -- $(provision_flags)
	# Resume a pending device authorization whose code has not expired instead
	# of minting a new code on every service restart or reboot.
	_sec="$_dir/oauth-$_label.secret.json"
	_now="$(date +%s 2>/dev/null || echo 0)"
	_exp=""
	if [ -f "$_sec" ] && [ ! -L "$_sec" ]; then
		_exp="$(sed -n 's/.*"expires_at":\([0-9][0-9]*\).*/\1/p' "$_sec" 2>/dev/null | head -1)"
	fi
	if [ -z "$_exp" ] || [ "$_exp" -le "$_now" ]; then
		# shellcheck disable=SC2086
		"$_bin" device-start -provider "$_provider" -label "$_label" -client-id "$_client_id" \
			-state-dir "$_dir" -token-dir "$_tok" \
			-github-base "$GITHUB_BASE" -api-base "$API_BASE" "$@" >/dev/null 2>&1 || exit 1
	fi
	"$_bin" device-poll -label "$_label" -state-dir "$_dir" >/dev/null 2>&1
	exit $?
}

detach_worker() {
	if command -v setsid >/dev/null 2>&1; then
		setsid /bin/sh "$0" "$@" </dev/null >/dev/null 2>&1 &
	else
		( /bin/sh "$0" "$@" </dev/null >/dev/null 2>&1 & ) &
	fi
}

resume_jobs() {
	_dir="$(provision_state_dir)"
	_lock_dir="$(runtime_dir)"
	mkdir -p "$_dir" "$_lock_dir" 2>/dev/null || true
	for _f in "$_dir"/provision-*.json; do
		[ -f "$_f" ] || continue
		_base="${_f##*/}"
		_label="${_base#provision-}"
		_label="${_label%.json}"
		valid_label "$_label" || continue
		case "$_label" in *.lock) continue ;; esac
		grep -q '"status":"\(queued\|running\)"' "$_f" 2>/dev/null || continue
		lock_busy "$_lock_dir/provision-$_label.lock" && continue
		detach_worker worker "$_label"
	done
	for _f in "$_dir"/oauth-*.secret.json; do
		[ -f "$_f" ] || continue
		_base="${_f##*/}"
		_label="${_base#oauth-}"
		_label="${_label%.secret.json}"
		valid_label "$_label" || continue
		lock_busy "$_lock_dir/device-$_label.lock" && continue
		detach_worker device-worker "$_label"
	done
	# Refresh expiring access tokens after boot (offline recovery) and update
	# GT_TOKENS_JSON so scheduled runs never depend on an expired secret.
	_tok="$(token_dir)"
	for _f in "$_dir"/provision-*.json; do
		[ -f "$_f" ] || continue
		_base="${_f##*/}"
		_label="${_base#provision-}"
		_label="${_label%.json}"
		valid_label "$_label" || continue
		[ -f "$_tok/$_label.pair" ] || continue
		lock_busy "$_lock_dir/refresh-$_label.lock" && continue
		detach_worker refresh-worker "$_label"
	done
	exit 0
}

case "${1:-}" in
	worker)
		[ "$#" -ge 2 ] || exit 2
		run_worker "$2"
		;;
	device-worker)
		[ "$#" -ge 2 ] || exit 2
		run_device_worker "$2"
		;;
	refresh-worker)
		[ "$#" -ge 2 ] || exit 2
		run_refresh_worker "$2"
		;;
	refresh-loop)
		refresh_loop
		;;
	resume)
		resume_jobs
		;;
	*)
		printf 'usage: gt-provision.sh worker|device-worker|refresh-worker <label> | refresh-loop | resume\n' >&2
		exit 2
		;;
esac
