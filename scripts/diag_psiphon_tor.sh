#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# diag_psiphon_tor.sh - read-only differential diagnosis for the Tor and
# Psiphon profile topologies:
#
#   Profile A:  Tor reverse (carrier) + Psiphon chain (exit)
#   Profile B:  Psiphon reverse (carrier) + Tor chain (exit)
#   Profile C:  dual chain, or dual reverse (Aether output via a carrier)
#
# For every route it reports, per stage, what `zgz-profile doctor` measured
# with a real request through that stage's own listener - worker, bind,
# core-outbound mark, carrier, tunnel, chain exit, DNS, TLS ALPN, stall -
# each with a stable error code (E_WORKER_DEAD, E_BIND, E_MARK_ROUTE,
# E_CARRIER_DOWN, E_TUNNEL_DOWN, E_CHAIN_HANDSHAKE, E_DNS_LOOP, E_TLS_ALPN,
# E_LATENCY_LIMIT, E_BACKPRESSURE_DEADLOCK, E_TEARDOWN_LEAK). On top of
# doctor it adds two independent audits (the listener really is bound on
# the manifest port; the outbound the core was given dials that port with
# the bypass mark) and a TTFB differential: repeated real requests through
# each route listener, reported as a median, so two topologies can be
# compared like for like.
#
# The script never changes configuration and never starts or stops a
# worker. Like every `zgz-profile routes` consumer it may let the port
# allocator record a reservation for a route that has none yet; it does
# not allocate anything new on a running system.
#
#   diag_psiphon_tor.sh [--json FILE] [--bench N] [--quick]
#
#     --json FILE   also write the machine-readable report to FILE
#     --bench N     TTFB samples per route (default 3)
#     --quick       one bench sample (doctor's own probe still runs)
#
# Exit status is 1 when any stage failed, any route listener is missing,
# any core outbound disagrees with the manifest, or a released port is
# still bound; 0 otherwise (including "no profile selected").
#
# Configuration is read from UCI where available (route_probe_url,
# route_probe_timeout); the environment ZGZ_LIB / ZGZ_RUN / ZGZ_ETC point
# at a non-router tree, as in test/rig.sh. ZGZ_PROC_NET may override the
# /proc/net directory used for the bind audit.

set -u

BENCH=3
JSON=""
while [ $# -gt 0 ]; do
	case "$1" in
		--json) JSON="${2:-}"; [ -n "$JSON" ] || { echo "diag: --json needs a file" >&2; exit 2; }; shift 2 ;;
		--bench) BENCH="${2:-3}"; shift 2 ;;
		--quick) BENCH=1; shift ;;
		-h|--help)
			sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'
			exit 0 ;;
		*) echo "diag: unknown argument $1" >&2; exit 2 ;;
	esac
done
case "$BENCH" in ''|*[!0-9]*) BENCH=3 ;; esac
[ "$BENCH" -ge 1 ] && [ "$BENCH" -le 20 ] || BENCH=3

HERE="$(cd "$(dirname "$0")" && pwd)"
LIB="${ZGZ_LIB:-}"
if [ -z "$LIB" ]; then
	for _d in "$HERE/../package/zirgozar/files" /usr/libexec /usr/lib/zirgozar; do
		if [ -x "$_d/zgz-profile" ]; then LIB="$_d"; break; fi
	done
fi
[ -n "$LIB" ] && [ -x "$LIB/zgz-profile" ] || { echo "diag: zgz-profile not found (set ZGZ_LIB)" >&2; exit 2; }
PROFILE="$LIB/zgz-profile"
RUN_DIR="${ZGZ_RUN:-/var/run/zirgozar}"
ROUTES_DIR="$RUN_DIR/workers/routes"
PROC_NET="${ZGZ_PROC_NET:-/proc/net}"

cfg_get() { # option default -> value (UCI when present, else the default)
	_v="$(uci -q get "zirgozar.config.$1" 2>/dev/null)" || _v=""
	[ -n "$_v" ] || _v="$2"
	printf '%s' "$_v"
}
PROBE_URL="$(cfg_get route_probe_url 'https://www.gstatic.com/generate_204')"
PROBE_TMO="$(cfg_get route_probe_timeout 8)"
case "$PROBE_TMO" in ''|*[!0-9]*) PROBE_TMO=8 ;; esac
[ "$PROBE_TMO" -ge 1 ] || PROBE_TMO=8

TMP="$(mktemp -d "${TMPDIR:-/tmp}/zgz-diag.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT INT TERM

"$PROFILE" plan > "$TMP/plan.tsv" 2>/dev/null || : > "$TMP/plan.tsv"
"$PROFILE" validate > "$TMP/validate.txt" 2>/dev/null || true
"$PROFILE" routes > "$TMP/routes.tsv" 2>/dev/null || : > "$TMP/routes.tsv"
DOCTOR_RC=0
"$PROFILE" doctor json > "$TMP/doctor.json" 2>/dev/null || DOCTOR_RC=$?

TAB="$(printf '\t')"
field() { # file needle overall|leaks
	awk -v k="\"$2\":" '
		{ p = index($0, k); if (!p) exit }
		{ r = substr($0, p + length(k)); sub(/^"/, "", r); sub(/".*/, "", r); print r }' "$1"
}
OVERALL="$(field "$TMP/doctor.json" overall)"
[ -n "$OVERALL" ] || OVERALL=unknown
LEAKS="$(field "$TMP/doctor.json" leaks)"

# doctor's JSON, flattened to tag/verdict/port/latency/stage/status/code
# rows with awk only (no python or node exists on a router).
awk '
{
	n = split($0, chunk, "\"route\":\"")
	for (i = 2; i <= n; i++) {
		c = chunk[i]
		tag = c; sub(/".*/, "", tag)
		port = ""; if (match(c, /"port":[0-9]+/)) port = substr(c, RSTART + 7, RLENGTH - 7)
		verdict = ""; if (match(c, /"verdict":"[^"]*"/)) { v = substr(c, RSTART, RLENGTH); sub(/"verdict":"/, "", v); sub(/"$/, "", v); verdict = v }
		lat = "null"; if (match(c, /"latency_ms":[0-9]+/)) lat = substr(c, RSTART + 13, RLENGTH - 13)
		m = split("worker bind mark carrier tunnel exit dns tls stall", st, " ")
		for (j = 1; j <= m; j++) {
			key = "\"stage\":\"" st[j] "\""
			pos = index(c, key)
			if (!pos) { printf "%s\t%s\t%s\t%s\t%s\tunknown\t\n", tag, verdict, port, lat, st[j]; continue }
			rest = substr(c, pos + length(key))
			status = ""; if (match(rest, /"status":"[^"]*"/)) { s = substr(rest, RSTART, RLENGTH); sub(/"status":"/, "", s); sub(/"$/, "", s); status = s }
			code = ""; if (match(rest, /"code":"[^"]*"/)) { s = substr(rest, RSTART, RLENGTH); sub(/"code":"/, "", s); sub(/"$/, "", s); code = s }
			printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", tag, verdict, port, lat, st[j], status, code
		}
	}
}' "$TMP/doctor.json" > "$TMP/stages.tsv"

port_bound() { # port -> 0 when something listens on it (any local address)
	_hex="$(printf '%04X' "$1" 2>/dev/null)" || return 1
	awk -v p=":$_hex" '$4 == "0A" && substr($2, length($2) - 4) == p { f = 1 } END { exit !f }' \
		"$PROC_NET/tcp" "$PROC_NET/tcp6" 2>/dev/null
}

# ---- audits and TTFB per route -------------------------------------------
: > "$TMP/bind.tsv"; : > "$TMP/bench.tsv"; : > "$TMP/mark.tsv"
while IFS="$TAB" read -r _tag _w _port _wt _kind _car; do
	[ -n "${_tag:-}" ] || continue
	if port_bound "$_port"; then _bind=listening; else _bind=missing; fi
	printf '%s\t%s\t%s\n' "$_tag" "$_port" "$_bind" >> "$TMP/bind.tsv"

	_ofile="$ROUTES_DIR/$_tag.outbound.json"
	_mark=missing
	if [ -s "$_ofile" ]; then
		if grep -Eq "\"port\"[[:space:]]*:[[:space:]]*${_port}([^0-9]|$)" "$_ofile" &&
			grep -Eq '"mark"[[:space:]]*:[[:space:]]*255([^0-9]|$)' "$_ofile"; then
			_mark=ok
		else
			_mark=failed
		fi
	fi
	printf '%s\t%s\n' "$_tag" "$_mark" >> "$TMP/mark.tsv"

	: > "$TMP/bench.$_tag"
	_b=0
	while [ "$_b" -lt "$BENCH" ]; do
		_out="$(curl -s -o /dev/null --socks5-hostname "127.0.0.1:$_port" --connect-timeout 5 \
			--max-time "$PROBE_TMO" -w '%{http_code} %{time_total}' "$PROBE_URL" 2>/dev/null)" || _out=""
		case "${_out%% *}" in
			200|204)
				awk -v t="${_out#* }" 'BEGIN { m = int(t * 1000 + 0.5); if (m > 0) print m }' >> "$TMP/bench.$_tag" ;;
		esac
		_b=$((_b + 1))
	done
	_ms="$(sort -n "$TMP/bench.$_tag" 2>/dev/null | awk '{ a[NR] = $1 } END { if (NR) print a[int((NR + 1) / 2)]; else print "null" }')"
	printf '%s\t%s\n' "$_tag" "${_ms:-null}" >> "$TMP/bench.tsv"
done < "$TMP/routes.tsv"

stage_of() { # tag stage -> status|code (field 3)
	awk -F'\t' -v t="$1" -v s="$2" -v f="$3" '$1 == t && $5 == s { print $f; exit }' "$TMP/stages.tsv"
}
lookup2() { # file tag field
	awk -F'\t' -v t="$2" -v f="$3" '$1 == t { print $f; exit }' "$1"
}

# ---- human summary ---------------------------------------------------------
echo "diag: overall $OVERALL"
if [ -s "$TMP/plan.tsv" ]; then
	while IFS="$TAB" read -r _w _pf _t _s; do
		[ -n "${_w:-}" ] || continue
		echo "  worker $_w (profile $_pf): tor=$_t psiphon=$_s"
	done < "$TMP/plan.tsv"
else
	echo "  no profile selected (legacy single-instance mode)"
fi
ERRORS=""
_seen=""
add_error() { # code
	case ",${_seen}," in *",$1,"*) ;; *) _seen="${_seen:+$_seen,}$1"; ERRORS="${ERRORS:+$ERRORS }$1" ;; esac
}
while IFS="$TAB" read -r _tag _w _port _wt _kind _car; do
	[ -n "${_tag:-}" ] || continue
	_verdict="$(awk -F'\t' -v t="$_tag" '$1 == t { print $2; exit }' "$TMP/stages.tsv")"
	_bind="$(lookup2 "$TMP/bind.tsv" "$_tag" 3)"; [ -n "$_bind" ] || _bind=unknown
	_mark="$(lookup2 "$TMP/mark.tsv" "$_tag" 2)"; [ -n "$_mark" ] || _mark=unknown
	_bench="$(lookup2 "$TMP/bench.tsv" "$_tag" 2)"; [ -n "$_bench" ] || _bench=null
	_detail=""
	for _st in worker bind mark carrier tunnel exit dns tls stall; do
		_status="$(stage_of "$_tag" "$_st" 6)"; [ -n "$_status" ] || _status=unknown
		_code="$(stage_of "$_tag" "$_st" 7)"
		_detail="$_detail $_st=$_status${_code:+[$_code]}"
		if [ "$_status" = failed ] && [ -n "$_code" ]; then add_error "$_code"; fi
	done
	[ "$_bind" = missing ] && add_error E_BIND
	[ "$_mark" = failed ] && add_error E_MARK_ROUTE
	echo "  $_tag ($_kind via $_car, port $_port): $_verdict, bind=$_bind, mark=$_mark, bench=${_bench}ms"
	echo "    stages:$_detail"
done < "$TMP/routes.tsv"
if [ -n "$LEAKS" ]; then
	add_error E_TEARDOWN_LEAK
	echo "  leaked listeners (released port still bound): $LEAKS [E_TEARDOWN_LEAK]"
fi
[ -n "$ERRORS" ] && echo "errors: $ERRORS"

# ---- JSON report -----------------------------------------------------------
if [ -n "$JSON" ]; then
	{
		printf '{"generated":%s,"overall":"%s","doctor_rc":%s,"leaks":"%s","workers":[' \
			"$(date +%s 2>/dev/null || echo 0)" "$OVERALL" "$DOCTOR_RC" "$LEAKS"
		_f=1
		while IFS="$TAB" read -r _w _pf _t _s; do
			[ -n "${_w:-}" ] || continue
			[ "$_f" = 1 ] || printf ','; _f=0
			printf '{"worker":"%s","profile":"%s","tor":"%s","psiphon":"%s"}' "$_w" "$_pf" "$_t" "$_s"
		done < "$TMP/plan.tsv"
		printf '],"routes":['
		_f=1
		while IFS="$TAB" read -r _tag _w _port _wt _kind _car; do
			[ -n "${_tag:-}" ] || continue
			[ "$_f" = 1 ] || printf ','; _f=0
			_verdict="$(awk -F'\t' -v t="$_tag" '$1 == t { print $2; exit }' "$TMP/stages.tsv")"
			_lat="$(awk -F'\t' -v t="$_tag" '$1 == t { print $4; exit }' "$TMP/stages.tsv")"
			case "$_lat" in ''|*[!0-9]*) _lat=null ;; esac
			_bind="$(lookup2 "$TMP/bind.tsv" "$_tag" 3)"; [ -n "$_bind" ] || _bind=unknown
			_mark="$(lookup2 "$TMP/mark.tsv" "$_tag" 2)"; [ -n "$_mark" ] || _mark=unknown
			_bench="$(lookup2 "$TMP/bench.tsv" "$_tag" 2)"; [ -n "$_bench" ] || _bench=null
			printf '{"route":"%s","worker":"%s","port":%s,"exit_kind":"%s","carrier":"%s","verdict":"%s","latency_ms":%s,"bench_ms":%s,"bind":"%s","mark":"%s","stages":[' \
				"$_tag" "$_w" "$_port" "$_kind" "$_car" "${_verdict:-unknown}" "$_lat" "$_bench" "$_bind" "$_mark"
			_g=1
			for _st in worker bind mark carrier tunnel exit dns tls stall; do
				_status="$(stage_of "$_tag" "$_st" 6)"; [ -n "$_status" ] || _status=unknown
				_code="$(stage_of "$_tag" "$_st" 7)"
				[ "$_g" = 1 ] || printf ','; _g=0
				printf '{"stage":"%s","status":"%s","code":"%s"}' "$_st" "$_status" "$_code"
			done
			printf ']}'
		done < "$TMP/routes.tsv"
		_errjson=""
		[ -n "$_seen" ] && _errjson="$(printf '%s' "$_seen" | sed 's/[^,]*/"&"/g')"
		printf '],"errors":[%s]}\n' "$_errjson"
	} > "$JSON"
fi

# ---- exit status -------------------------------------------------------------
RC=0
[ "$DOCTOR_RC" = 0 ] || RC=1
[ -n "$LEAKS" ] && RC=1
grep -q 'missing$' "$TMP/bind.tsv" 2>/dev/null && RC=1
grep -q 'failed$' "$TMP/mark.tsv" 2>/dev/null && RC=1
exit "$RC"
