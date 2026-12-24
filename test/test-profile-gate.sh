#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# DNS-001: the DNS gate is applied where a failure can be seen, and a gate
# that could not be applied says so.
#
# `cmd_monitor` opened the gate at start, at stop and with the main switch
# off behind `dns_gate_apply ... || true`, and `cmd_tick` did the same behind
# `dns_gate_follow || true`. Each of those turns "the resolver was never
# told" into a monitor that carries on as if it had been: the gate file still
# says what the last successful apply wrote, dnsmasq still serves that, and
# nothing anywhere records that this time it did not happen.
#
# dns_gate_try() applies the gate and, when it cannot, writes the failure to
# the event log and to stderr - which is where procd's log comes from - then
# lets the caller go on, because a monitor that stopped here would leave a
# closed resolver nobody can reopen. The gate file and the state file are
# left saying what is actually true, which is the last thing the resolver was
# really told.
#
# The resolver here is stand-in enough to be one: `dns_gate_pid()` only
# checks the pid file, the process name, one exact command-line argument and
# one exact line of the config, so a renamed copy of `yes` with the right
# argument answers all four. It proves the monitor's arithmetic and its
# reporting; it does not prove that a real dnsmasq reloads on SIGHUP - that
# is test-profile-dnsgate.sh, which needs one.

unset RIG_XRAY
. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"
P="$ZGZ_LIB/zgz-profile"

GATE="$ZGZ_RUN/resolver.servers"
BLOCK="$GATE.new"
EVENTS="$ZGZ_RUN/workers/events.log"

# --- the stand-in isolated resolver -----------------------------------------
mkdir -p "$ZGZ_RUN" "$ZGZ_RUN/workers"
# `yes` takes its argument after `--` and then repeats it forever, which is
# all a stand-in resolver has to do: exist, be named dnsmasq, and carry one
# exact --conf-file argument for dns_gate_pid() to match. A real dnsmasq
# reloads on SIGHUP; this one has to survive it, and a signal ignored on
# entry to a shell is inherited as ignored by what it starts.
cp "$(command -v yes)" "$RIG/bin/dnsmasq" || { echo "  skip - no yes to stand in for dnsmasq"; exit 0; }
printf 'servers-file=%s\n' "$GATE" > "$ZGZ_RUN/resolver.conf"
trap '' HUP
"$RIG/bin/dnsmasq" -- "--conf-file=$ZGZ_RUN/resolver.conf" >/dev/null 2>&1 &
RPID=$!
printf '%s\n' "$RPID" > "$ZGZ_RUN/resolver.pid"
sleep 0.2
if [ "$(cat "/proc/$RPID/comm" 2>/dev/null)" != dnsmasq ]; then
	kill "$RPID" 2>/dev/null
	echo "  skip - could not stand a resolver up in this environment"
	exit 0
fi
trap 'kill '"$RPID"' 2>/dev/null; rm -rf "$BLOCK"; exit 0' EXIT INT TERM

gate_state() { sh "$P" dns-gate status 2>/dev/null | sed -n 's/.*"state":"\([^"]*\)".*/\1/p'; }
gate_body() { cat "$GATE" 2>/dev/null; }
evc() {
	_ev_n="$(grep -c "$1" "$EVENTS" 2>/dev/null)"
	printf '%s\n' "${_ev_n:-0}"
}
OPEN_BODY='server=127.0.0.1#1053'
CLOSED_BODY='# zirgozar: no verified route - lookups are refused, not forwarded'

echo "== the gate opens and closes against a resolver that is really there"
check "$(gate_state)" unknown 'nothing has decided anything yet'
sh "$P" dns-gate open >/dev/null 2>&1
check "$?" 0 'an open is accepted'
check "$(gate_state)" open 'and the state says so'
check "$(gate_body)" "$OPEN_BODY" 'and the resolver is pointed at the core'
check "$(evc 'resolver open: opened by hand')" 1 'and the change is in the event log'
sh "$P" dns-gate close >/dev/null 2>&1
check "$?" 0 'a close is accepted'
check "$(gate_state)" closed 'and the state says so'
check "$(gate_body)" "$CLOSED_BODY" 'and the resolver is told to refuse rather than forward'

echo "== a gate that cannot be written fails where an operator can see it"
# The body is written through `<file>.new`; a directory of that name makes
# the write fail without touching anything else, so the resolver keeps
# serving the last thing it was really told. The gate is first put into the
# state opposite to the one the next apply wants, because an apply that has
# nothing to change correctly does nothing at all.
sh "$P" dns-gate open >/dev/null 2>&1
check "$?" 0 'the gate is opened again while nothing is in the way'
check "$(gate_state)" open 'and the state follows it'
mkdir -p "$BLOCK"
before="$(evc 'could not apply the gate')"
sh "$P" dns-gate close >/dev/null 2>&1
check "$?" 1 'a manual close reports the failure in its exit status'
check "$(gate_state)" open 'and the state still says what is true'
check "$(gate_body)" "$OPEN_BODY" 'and the resolver is still serving the last thing it was told'

sh "$P" dns-gate follow >/dev/null 2>&1
check "$?" 0 'following the registry survives a gate it could not write'
check "$(evc 'could not apply the gate')" "$((before + 1))" 'and records the failure instead of hiding it'
check "$(gate_state)" open 'while the state keeps telling the truth'

echo "== the monitor records the same failure at start and at the switch"
# Put the gate back into the state the monitor will not want. Under
# route_dns_failfast=1 the monitor's own lifecycle closes the gate - at
# start and with the main switch off - and only a verified pass may open
# it, so an open gate is the one the lifecycle cannot write while the
# obstruction stands.
rm -rf "$BLOCK"
sh "$P" dns-gate open >/dev/null 2>&1
check "$?" 0 'the gate is opened again while nothing is in the way'
mkdir -p "$BLOCK"
: > "$EVENTS"
rig_set enabled 0
start="$(evc 'could not apply the gate')"
sh "$P" monitor > "$RIG/mon.out" 2>&1
check "$?" 0 'a monitor with the main switch off still ends cleanly'
check "$(evc 'could not apply the gate')" "$((start + 2))" \
	'and records both gate applications it could not make (started, main switch off)'
check "$(gate_state)" open 'without claiming a state it never wrote'

echo "== the same failure is recorded when a signal stops the monitor"
rig_set enabled 1
rig_set route_health_interval 60
: > "$EVENTS"
sh "$P" monitor > "$RIG/mon2.out" 2>&1 &
MON=$!
sleep 1
kill -TERM "$MON" 2>/dev/null
( sleep 30; kill -KILL "$MON" 2>/dev/null ) & GUARD=$!
wait "$MON" 2>/dev/null
rc=$?
kill "$GUARD" 2>/dev/null
check "$rc" 0 'a monitor stopped by a signal exits cleanly'
# Three attempts, each recorded: the lifecycle at start, the first pass's
# registry-follow (the registry has no admitted route, so it wants the gate
# closed too), and the lifecycle at the signal. The old open-at-start
# monitor produced two because its first pass was a no-op against a closed
# gate; a fail-fast monitor attempts the same close three times and hides
# none of them.
check "$(evc 'could not apply the gate')" 3 \
	'and records every gate it could not apply: start, first pass, signal'

echo "== with the obstruction gone the next apply goes through"
rm -rf "$BLOCK"
rig_set enabled 0
sh "$P" dns-gate open >/dev/null 2>&1
check "$?" 0 'the gate opens again once the write can happen'
check "$(gate_state)" open 'and the state is written'
check "$(gate_body)" "$OPEN_BODY" 'with the body that goes with it'
sh "$P" dns-gate follow >/dev/null 2>&1
check "$?" 0 'and following the registry still works'

kill "$RPID" 2>/dev/null
rm -f "$ZGZ_RUN/resolver.pid"
trap - EXIT INT TERM
rig_report
