#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# gt-rotate-watchdog.sh - reachability watchdog, adaptive probe engine and fast
# account switch for the multi-account GitHub Tunnel rotation.
#
# Supervised by the same procd service as the agent (second instance) and it
# deliberately does NOT trust "the process is alive" as a health signal:
#   1. the agent must refresh <state_dir>/heartbeat, otherwise the service is
#      restarted, with a budget of 6 restarts per 10 minutes so a broken uplink
#      can never turn into a restart storm;
#   2. the tunnel is probed with `gt-rotate-agent.sh health`; the measured
#      latency feeds the adaptive engine (GT-105), which re-tunes the probe
#      interval and the fail threshold between interval_min and interval_max:
#      a fast stable link is probed rarely, a degrading one closely;
#   3. after the (adaptive) fail threshold the agent is asked for a fast
#      account switch (SIGUSR1); when reachability does not come back within
#      grace seconds the whole service is hard-restarted.
#
# The adaptive state (EWMA latency in centiseconds + consecutive failures) is
# persisted in <state_dir>/adaptive.state, so a watchdog respawn does not reset
# what it learned. `selftest` drives the engine with fixed inputs; the
# "GitHub Tunnel runner tests" workflow runs it.
#
# BusyBox ash compatible: no bashisms, no arrays, no pipefail, no flock.
set -u

PROG=gt-rotate-watchdog
AGENT=/usr/libexec/zirgozar/gt-rotate-agent.sh
RESTART_BUDGET=6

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

now() { date +%s; }

# uptime_cs - centiseconds since boot, wrapped at one hour. Centiseconds because
# /proc/uptime has that precision on every kernel this runs on and a whole
# second is far too coarse to average. Wrapped because a 32-bit shell would
# overflow the raw value after 248 days of uptime; a probe never takes an hour.
uptime_cs() {
	_up="$(cut -d' ' -f1 /proc/uptime 2>/dev/null)"
	[ -n "$_up" ] || _up='0.00'
	_int="${_up%%.*}"
	_frac="${_up#*.}"
	[ "$_frac" = "$_up" ] && _frac='00'
	_frac="${_frac}00"
	_frac="${_frac%"${_frac#??}"}"
	case "$_int" in ''|*[!0-9]*) _int=0 ;; esac
	case "$_frac" in ''|*[!0-9]*) _frac=00 ;; esac
	printf '%s' "$(((_int % 3600) * 100 + _frac))"
}

# adaptive_decide <base> <min> <max> <high_latency_cs> <fail_limit>
# stdin:  "<ewma_cs> <consecutive_failures> <sample_cs> <ok 0|1>"
# stdout: "<ewma_cs> <consecutive_failures> <interval_s> <fail_limit>"
#
# EWMA over successful probes (alpha = 0.3), so one slow answer does not move
# the baseline but a sustained drift does. A failure raises the failure counter
# and leaves the latency baseline alone. The interval shrinks by 5s per
# consecutive failure (at most base-min), otherwise by 5s when the link is
# slower than high_latency_cs, otherwise grows by 5s. A sub-500ms link lets one
# missed probe count, because a miss there is a break and not congestion.
adaptive_decide() {
	awk -v base="$1" -v lo="$2" -v hi="$3" -v high="$4" -v limit="$5" '
	function clamp(v, a, b) { return v < a ? a : (v > b ? b : v) }
	{
		ewma = $1 + 0; fails = $2 + 0; sample = $3 + 0; ok = $4 + 0
		if (ok == 1) {
			if (sample < 0) sample = 0
			ewma = (ewma <= 0) ? sample : int((7 * ewma + 3 * sample + 5) / 10)
			fails = 0
		} else {
			fails = fails + 1
		}
		interval = base
		if (fails > 0) {
			step = fails * 5
			if (step > base - lo) step = base - lo
			if (step < 0) step = 0
			interval = base - step
		} else if (ewma > high) {
			interval = base - 5
		} else if (ok == 1) {
			interval = base + 5
		}
		interval = clamp(interval, lo, hi)
		eff = limit
		if (ewma > 0 && ewma < 50 && eff > 1) eff = eff - 1
		printf "%d %d %d %d\n", ewma, fails, interval, eff
	}'
}

load_config() {
	WD_INTERVAL="$(cfg interval "${WD_INTERVAL:-}" '20')"
	WD_INTERVAL_MIN="$(cfg interval_min "${WD_INTERVAL_MIN:-}" '10')"
	WD_INTERVAL_MAX="$(cfg interval_max "${WD_INTERVAL_MAX:-}" '60')"
	WD_HIGH_LATENCY="$(cfg high_latency_cs "${WD_HIGH_LATENCY:-}" '150')"
	WD_ADAPTIVE="$(cfg adaptive "${WD_ADAPTIVE:-}" '1')"
	WD_STALE_AFTER="$(cfg stale_after "${WD_STALE_AFTER:-}" '90')"
	WD_FAIL_LIMIT="$(cfg fail_limit "${WD_FAIL_LIMIT:-}" '2')"
	WD_GRACE="$(cfg grace "${WD_GRACE:-}" '8')"
	WD_SERVICE="$(cfg service "${WD_SERVICE:-}" 'zirgozar-gt-rotate')"
	WD_PROBE_TIMEOUT="${WD_PROBE_TIMEOUT:-10}"
	case "$WD_PROBE_TIMEOUT" in ''|*[!0-9]*) WD_PROBE_TIMEOUT=10 ;; esac
	[ "$WD_PROBE_TIMEOUT" -lt 1 ] && WD_PROBE_TIMEOUT=1
	WD_STATE_DIR="$(state_dir)"
	HEARTBEAT_FILE="$WD_STATE_DIR/heartbeat"
	RESTART_FILE="$WD_STATE_DIR/watchdog.restarts"
	ADAPTIVE_FILE="$WD_STATE_DIR/adaptive.state"
	# A nonsense range must not turn into a busy loop: min is at least 1s and
	# max never falls below min.
	case "$WD_INTERVAL_MIN" in ''|*[!0-9]*) WD_INTERVAL_MIN=10 ;; esac
	case "$WD_INTERVAL_MAX" in ''|*[!0-9]*) WD_INTERVAL_MAX=60 ;; esac
	case "$WD_INTERVAL" in ''|*[!0-9]*) WD_INTERVAL=20 ;; esac
	[ "$WD_INTERVAL_MIN" -lt 1 ] && WD_INTERVAL_MIN=1
	[ "$WD_INTERVAL_MAX" -lt "$WD_INTERVAL_MIN" ] && WD_INTERVAL_MAX="$WD_INTERVAL_MIN"
	[ "$WD_INTERVAL" -lt "$WD_INTERVAL_MIN" ] && WD_INTERVAL="$WD_INTERVAL_MIN"
	[ "$WD_INTERVAL" -gt "$WD_INTERVAL_MAX" ] && WD_INTERVAL="$WD_INTERVAL_MAX"
	case "$WD_HIGH_LATENCY" in ''|*[!0-9]*) WD_HIGH_LATENCY=150 ;; esac
	case "$WD_FAIL_LIMIT" in ''|*[!0-9]*) WD_FAIL_LIMIT=2 ;; esac
	[ "$WD_FAIL_LIMIT" -lt 1 ] && WD_FAIL_LIMIT=1
	case "$WD_GRACE" in ''|*[!0-9]*) WD_GRACE=8 ;; esac
	case "$WD_STALE_AFTER" in ''|*[!0-9]*) WD_STALE_AFTER=90 ;; esac
	ADAPTIVE_EWMA=0
	ADAPTIVE_FAILS=0
	ADAPTIVE_INTERVAL="$WD_INTERVAL"
	ADAPTIVE_FAIL_LIMIT="$WD_FAIL_LIMIT"
	LAST_INTERVAL="$WD_INTERVAL"
	LAST_LIMIT="$WD_FAIL_LIMIT"
}

load_adaptive() {
	if [ -r "$ADAPTIVE_FILE" ]; then
		read -r ADAPTIVE_EWMA ADAPTIVE_FAILS <"$ADAPTIVE_FILE" 2>/dev/null || true
	fi
	case "$ADAPTIVE_EWMA" in ''|*[!0-9]*) ADAPTIVE_EWMA=0 ;; esac
	case "$ADAPTIVE_FAILS" in ''|*[!0-9]*) ADAPTIVE_FAILS=0 ;; esac
}

save_adaptive() {
	_tmp="$ADAPTIVE_FILE.$$"
	if printf '%s %s\n' "$ADAPTIVE_EWMA" "$ADAPTIVE_FAILS" >"$_tmp" 2>/dev/null; then
		mv -f "$_tmp" "$ADAPTIVE_FILE" 2>/dev/null || rm -f "$_tmp" 2>/dev/null
	else
		rm -f "$_tmp" 2>/dev/null
	fi
	return 0
}

# apply_adaptive <sample_cs> <ok 0|1> - one step of the engine. The observed
# values are always stored; the interval and the threshold are only adopted
# when the operator left the adaptive switch on.
apply_adaptive() {
	_out="$(printf '%s %s %s %s\n' "$ADAPTIVE_EWMA" "$ADAPTIVE_FAILS" "$1" "$2" |
		adaptive_decide "$WD_INTERVAL" "$WD_INTERVAL_MIN" "$WD_INTERVAL_MAX" \
			"$WD_HIGH_LATENCY" "$WD_FAIL_LIMIT")"
	read -r _ewma _fails _interval _limit <<EOF
$_out
EOF
	case "${_ewma:-}" in ''|*[!0-9]*) _ewma="$ADAPTIVE_EWMA" ;; esac
	case "${_fails:-}" in ''|*[!0-9]*) _fails="$ADAPTIVE_FAILS" ;; esac
	case "${_interval:-}" in ''|*[!0-9]*) _interval="$WD_INTERVAL" ;; esac
	case "${_limit:-}" in ''|*[!0-9]*) _limit="$WD_FAIL_LIMIT" ;; esac
	ADAPTIVE_EWMA="$_ewma"
	ADAPTIVE_FAILS="$_fails"
	if [ "$WD_ADAPTIVE" = 1 ]; then
		ADAPTIVE_INTERVAL="$_interval"
		ADAPTIVE_FAIL_LIMIT="$_limit"
	else
		ADAPTIVE_INTERVAL="$WD_INTERVAL"
		ADAPTIVE_FAIL_LIMIT="$WD_FAIL_LIMIT"
	fi
	if [ "$ADAPTIVE_INTERVAL" != "$LAST_INTERVAL" ] || [ "$ADAPTIVE_FAIL_LIMIT" != "$LAST_LIMIT" ]; then
		log "adaptive: interval ${LAST_INTERVAL}s -> ${ADAPTIVE_INTERVAL}s, fail limit ${LAST_LIMIT} -> ${ADAPTIVE_FAIL_LIMIT} (ewma ${ADAPTIVE_EWMA}cs, fails ${ADAPTIVE_FAILS})"
		LAST_INTERVAL="$ADAPTIVE_INTERVAL"
		LAST_LIMIT="$ADAPTIVE_FAIL_LIMIT"
	fi
	return 0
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
	if [ ! -x "/etc/init.d/${WD_SERVICE}" ]; then
		log "init script /etc/init.d/${WD_SERVICE} is missing"
		return 1
	fi
	if [ "$_start" -eq 0 ] || [ "$((_now - _start))" -gt 600 ]; then
		_start="$_now"
		_count=0
	fi
	if [ "$_count" -ge "$RESTART_BUDGET" ]; then
		log "restart budget exhausted (${_count}/${RESTART_BUDGET} within 10 minutes); not restarting now"
		return 1
	fi
	_count=$((_count + 1))
	_btmp="${RESTART_FILE}.tmp.$$"
	if printf '%s %s\n' "$_start" "$_count" >"$_btmp" 2>/dev/null; then
		mv -f "$_btmp" "$RESTART_FILE" 2>/dev/null || rm -f "$_btmp" 2>/dev/null
	else
		rm -f "$_btmp" 2>/dev/null
	fi
	log "restarting ${WD_SERVICE} (${_count}/${RESTART_BUDGET} in this window)"
	"/etc/init.d/${WD_SERVICE}" restart >/dev/null 2>&1 || log "restart of ${WD_SERVICE} failed"
	return 0
}

agent_health() {
	[ -r "$AGENT" ] || return 1
	# The agent normally answers from a local probe, but a user-supplied
	# health_cmd (or a stuck nc) must not hang the watchdog forever. Run it in
	# the background and kill it after WD_PROBE_TIMEOUT seconds.
	sh "$AGENT" health >/dev/null 2>&1 &
	_ah_pid=$!
	( sleep "${WD_PROBE_TIMEOUT:-10}"; kill -TERM "$_ah_pid" 2>/dev/null ) >/dev/null 2>&1 &
	_ah_watch=$!
	wait "$_ah_pid" 2>/dev/null
	_ah_rc=$?
	kill "$_ah_watch" 2>/dev/null
	wait "$_ah_watch" 2>/dev/null
	return "$_ah_rc"
}

# probe - one health check and the time it took, in centiseconds.
probe() {
	_t0="$(uptime_cs)"
	if agent_health; then
		_rc=0
	else
		_rc=1
	fi
	_t1="$(uptime_cs)"
	PROBE_CS=$((_t1 - _t0))
	if [ "$PROBE_CS" -lt 0 ]; then
		PROBE_CS=$((PROBE_CS + 360000))
	fi
	return "$_rc"
}

cmd_loop() {
	load_config
	mkdir -p "$WD_STATE_DIR" 2>/dev/null
	load_adaptive
	log "watchdog started (base=${WD_INTERVAL}s range=${WD_INTERVAL_MIN}-${WD_INTERVAL_MAX}s stale_after=${WD_STALE_AFTER}s fail_limit=${WD_FAIL_LIMIT} adaptive=${WD_ADAPTIVE})"

	while :; do
		_now="$(now)"
		_hb=0
		if [ -r "$HEARTBEAT_FILE" ]; then
			_hb="$(cat "$HEARTBEAT_FILE" 2>/dev/null)"
		fi
		case "$_hb" in ''|*[!0-9]*) _hb=0 ;; esac

		if [ "$_hb" -eq 0 ]; then
			log "agent heartbeat is missing: hard restart"
			if restart_service; then
				ADAPTIVE_FAILS=0
				save_adaptive
			fi
			sleep "$WD_INTERVAL"
			continue
		fi
		if [ "$((_now - _hb))" -gt "$WD_STALE_AFTER" ]; then
			log "agent heartbeat is stale ($((_now - _hb))s > ${WD_STALE_AFTER}s): hard restart"
			if restart_service; then
				ADAPTIVE_FAILS=0
				save_adaptive
			fi
			sleep "$WD_INTERVAL"
			continue
		fi

		if probe; then
			_ok=1
		else
			_ok=0
		fi
		apply_adaptive "$PROBE_CS" "$_ok"
		save_adaptive

		if [ "$_ok" != 1 ]; then
			log "tunnel health check failed (${ADAPTIVE_FAILS}/${ADAPTIVE_FAIL_LIMIT}, probe ${PROBE_CS}cs, ewma ${ADAPTIVE_EWMA}cs)"
			if [ "$ADAPTIVE_FAILS" -ge "$ADAPTIVE_FAIL_LIMIT" ]; then
				log 'requesting a fast account switch from the agent'
				sh "$AGENT" request-switch >/dev/null 2>&1
				sleep "$WD_GRACE"
				if probe; then
					log 'fast switch restored the tunnel'
					apply_adaptive "$PROBE_CS" 1
				else
					log 'fast switch did not restore the tunnel: hard restart'
					restart_service || true
					ADAPTIVE_FAILS=0
				fi
				save_adaptive
			fi
		fi

		sleep "$ADAPTIVE_INTERVAL"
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

# selftest - the engine against fixed inputs, no tunnel needed. Exits non-zero
# when a rule changed without the expectations below being updated.
cmd_selftest() {
	_failed=0
	_case() { # <name> <engine input> <base> <min> <max> <high> <fail_limit> <expected>
		_got="$(printf '%s\n' "$2" | adaptive_decide "$3" "$4" "$5" "$6" "$7")"
		if [ "$_got" = "$8" ]; then
			printf 'ok - %s\n' "$1"
		else
			printf 'not ok - %s: want [%s] got [%s]\n' "$1" "$8" "$_got"
			_failed=1
		fi
	}
	# A sub-500ms link: one missed probe already counts (fail limit 2 -> 1) and
	# a stable success stretches the interval.
	_case 'first success seeds the latency' '0 0 30 1' 20 10 60 150 2 '30 0 25 1'
	# EWMA(100,200) = (700+600+5)/10 = 130 centiseconds.
	_case 'ewma smooths one slow sample' '100 0 200 1' 20 10 60 150 2 '130 0 25 2'
	# A failure over a slow-but-working link keeps the latency baseline and
	# probes 5s sooner.
	_case 'a failure shortens the interval' '130 0 0 0' 20 10 60 150 2 '130 1 15 2'
	# The shortening is bounded by base-min, so the probe never stops.
	_case 'failures are bounded by interval_min' '130 2 0 0' 20 10 60 150 2 '130 3 10 2'
	# Slower than high_latency_cs (150cs): probe sooner while still healthy.
	_case 'a slow link is watched closely' '160 0 160 1' 20 10 60 150 2 '160 0 15 2'
	# Recovery: failures reset, latency converges down, interval stretches.
	_case 'recovery resets the failure counter' '130 3 40 1' 20 10 60 150 2 '103 0 25 2'
	# The interval never leaves [min,max] even when the base is outside it.
	_case 'the interval is clamped to the range' '0 6 0 0' 20 10 60 150 2 '0 7 10 2'
	_case 'a high base is clamped to interval_max' '30 0 30 1' 80 10 60 150 2 '30 0 60 1'
	printf 'selftest: %s\n' "$([ "$_failed" = 0 ] && echo passed || echo failed)"
	return "$_failed"
}

case "${1:-loop}" in
	loop) cmd_loop ;;
	once) cmd_once ;;
	selftest) cmd_selftest ;;
	*)
		printf 'usage: %s [loop|once|selftest]\n' "$PROG" >&2
		exit 2
		;;
esac
