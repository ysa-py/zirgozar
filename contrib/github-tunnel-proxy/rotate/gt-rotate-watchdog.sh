#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# gt-rotate-watchdog.sh - reachability watchdog and fast account switch.
#
# Supervised by the same procd service as the agent (second instance) and it
# deliberately does NOT trust "the process is alive" as a health signal:
#   1. the agent must refresh <state_dir>/heartbeat, otherwise the service is
#      restarted, with a budget of 6 restarts per 10 minutes so a broken uplink
#      can never turn into a restart storm;
#   2. the tunnel is probed with health_cmd (through the local proxy port) and
#      after fail_limit consecutive failures a fast account switch is requested
#      from the agent (SIGUSR1);
#   3. if that switch does not restore reachability within grace seconds the
#      whole service is hard-restarted.
# BusyBox ash compatible.
set -u

PROG=gt-rotate-watchdog
AGENT=/usr/libexec/zirgozar/gt-rotate-agent.sh

log() {
	_msg="$(date '+%Y-%m-%d %H:%M:%S') ${PROG}: $*"
	if command -v logger >/dev/null 2>&1; then
		logger -t "$PROG" -- "$*" 2>/dev/null
		return 0
	fi
	printf '%s\n' "$_msg" >&2
}

# cfg <uci-option under watchdog> <env-override> <default>
cfg() {
	_val="$2"
	if [ -z "$_val" ] && command -v uci >/dev/null 2>&1; then
		_val="$(uci -q get "zirgozar_gt_rotate.watchdog.$1" 2>/dev/null)"
	fi
	if [ -z "$_val" ]; then
		_val="$3"
	fi
	printf '%s' "$_val"
}

state_dir() {
	_val="${GT_STATE_DIR:-}"
	if [ -z "$_val" ] && command -v uci >/dev/null 2>&1; then
		_val="$(uci -q get zirgozar_gt_rotate.rotation.state_dir 2>/dev/null)"
	fi
	if [ -z "$_val" ]; then
		_val=/var/run/zirgozar-gt
	fi
	printf '%s' "$_val"
}

load_config() {
	WD_INTERVAL="$(cfg interval "${WD_INTERVAL:-}" '20')"
	WD_STALE_AFTER="$(cfg stale_after "${WD_STALE_AFTER:-}" '90')"
	WD_FAIL_LIMIT="$(cfg fail_limit "${WD_FAIL_LIMIT:-}" '2')"
	WD_GRACE="$(cfg grace "${WD_GRACE:-}" '8')"
	WD_SERVICE="$(cfg service "${WD_SERVICE:-}" 'zirgozar-gt-rotate')"
	WD_STATE_DIR="$(state_dir)"
	HEARTBEAT_FILE="$WD_STATE_DIR/heartbeat"
	RESTART_FILE="$WD_STATE_DIR/watchdog.restarts"
	CONSEC_FAILS=0
}

# Restart budget: the state file holds "<window-start-epoch> <count>".
restart_service() {
	_now="$(now)"
	_start=0
	_count=0
	if [ -r "$RESTART_FILE" ]; then
		read -r _start _count <"$RESTART_FILE" 2>/dev/null || true
	fi
	case "${_start:-}" in ''|*[!0-9]*) _start=0 ;; esac
	case "${_count:-}" in ''|*[!0-9]*) _count=0 ;; esac
	if [ "$_start" -eq 0 ] || [ "$((_now - _start))" -gt 600 ]; then
		_start="$_now"
		_count=0
	fi
	if [ "$_count" -ge 6 ]; then
		log "restart budget exhausted (${_count}/6 within 10 minutes); not restarting now"
		return 1
	fi
	_count=$((_count + 1))
	printf '%s %s\n' "$_start" "$_count" >"$RESTART_FILE" 2>/dev/null
	log "restarting ${WD_SERVICE} (${_count}/6 in this window)"
	if [ -x "/etc/init.d/${WD_SERVICE}" ]; then
		"/etc/init.d/${WD_SERVICE}" restart >/dev/null 2>&1 || log "restart of ${WD_SERVICE} failed"
	else
		log "init script /etc/init.d/${WD_SERVICE} is missing"
		return 1
	fi
	return 0
}

now() { date +%s; }

agent_health() {
	[ -r "$AGENT" ] || return 1
	sh "$AGENT" health >/dev/null 2>&1
}

cmd_loop() {
	load_config
	mkdir -p "$WD_STATE_DIR" 2>/dev/null
	log "watchdog started (interval=${WD_INTERVAL}s, stale_after=${WD_STALE_AFTER}s, fail_limit=${WD_FAIL_LIMIT})"

	while :; do
		_now="$(now)"
		_hb=0
		if [ -r "$HEARTBEAT_FILE" ]; then
			_hb="$(cat "$HEARTBEAT_FILE" 2>/dev/null)"
		fi
		case "$_hb" in ''|*[!0-9]*) _hb=0 ;; esac

		if [ "$_hb" -eq 0 ] || [ "$((_now - _hb))" -gt "$WD_STALE_AFTER" ]; then
			log "agent heartbeat is stale ($((_now - _hb))s > ${WD_STALE_AFTER}s): hard restart"
			if restart_service; then
				CONSEC_FAILS=0
			fi
			sleep "$WD_INTERVAL"
			continue
		fi

		if agent_health; then
			CONSEC_FAILS=0
		else
			CONSEC_FAILS=$((CONSEC_FAILS + 1))
			log "tunnel health check failed (${CONSEC_FAILS}/${WD_FAIL_LIMIT})"
			if [ "$CONSEC_FAILS" -ge "$WD_FAIL_LIMIT" ]; then
				log 'requesting a fast account switch from the agent'
				sh "$AGENT" request-switch >/dev/null 2>&1
				sleep "$WD_GRACE"
				if agent_health; then
					log 'fast switch restored the tunnel'
				else
					log 'fast switch did not restore the tunnel: hard restart'
					restart_service || true
				fi
				CONSEC_FAILS=0
			fi
		fi

		sleep "$WD_INTERVAL"
	done
}

cmd_once() {
	load_config
	if agent_health; then
		printf 'health=ok\n'
		return 0
	fi
	printf 'health=fail\n'
	return 1
}

case "${1:-loop}" in
	loop) cmd_loop ;;
	once) cmd_once ;;
	*)
		printf 'usage: %s [loop|once]\n' "$PROG" >&2
		exit 2
		;;
esac
