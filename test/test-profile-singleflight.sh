#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# One tick at a time (RACE-001).
#
# `zgz-profile tick` used to truncate routes.tsv in place, build the registry
# in one shared `.new` file and rename it into place, while a second tick
# could be doing the same thing at the same time. Two passes in flight both
# truncated routes.tsv, both wrote the same `.new` file and both rewrote the
# same per-route state files, so the registry recorded a mixture of two
# passes - neither of which had actually run to completion. The tick now
# takes a kernel lock on a descriptor of its own (8, not the allocator's 9,
# because cmd_routes -> port_of takes the allocator lock from inside the
# tick), and a second tick does no work at all: it says why and returns.
#
# flock is a declared package dependency of zirgozar (DEPENDS:=...+flock),
# so a machine without it is a broken installation, not a skip: these checks
# fail there.
unset RIG_XRAY RIG_SINGBOX RIG_DNSMASQ
. "$(dirname "$0")/rig.sh"
rig_setup
P="$ZGZ_LIB/zgz-profile"
W="$ZGZ_RUN/workers"
REG="$W/route-registry.tsv"
mkdir -p "$W"
rig_set enabled 1

# --- 1. with nothing holding the lock, a tick runs and publishes its output
rc=0; sh "$P" tick > "$RIG/t1.out" 2> "$RIG/t1.err" || rc=$?
check "$rc" 0 'a tick runs when no other tick holds the lock'
if [ -f "$W/routes.tsv" ]; then ok "the tick publishes routes.tsv"
else bad "routes.tsv was not written: $(cat "$RIG/t1.err" 2>/dev/null)"; fi
if [ -f "$REG" ]; then ok "the tick publishes the route registry"
else bad "route-registry.tsv was not written: $(cat "$RIG/t1.err" 2>/dev/null)"; fi

# --- 2. with the lock held by a live process, the second tick does nothing
printf 'SENTINEL-ROUTES\n' > "$W/routes.tsv"
printf 'SENTINEL-REGISTRY\n' > "$REG"
( exec 8>"$ZGZ_RUN/tick.flock"; flock -x 8; : > "$RIG/holder.up"; sleep 15 ) &
holder=$!
n=0
while [ ! -f "$RIG/holder.up" ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
if [ -f "$RIG/holder.up" ]; then ok "the test holds the tick lock"
else bad "could not take the tick lock from outside"; fi
rc=0; sh "$P" tick > "$RIG/t2.out" 2> "$RIG/t2.err" || rc=$?
check "$rc" 0 'a tick that cannot take the lock is not an error - another one is doing the work'
if grep -q 'already running' "$RIG/t2.err"; then ok "the skipped tick says why on stderr"
else bad "the skipped tick gave no reason: $(cat "$RIG/t2.err" 2>/dev/null)"; fi
if grep -q 'SENTINEL-ROUTES' "$W/routes.tsv"; then
	ok "a skipped tick does not truncate routes.tsv"
else bad "a skipped tick rewrote routes.tsv"; fi
if grep -q 'SENTINEL-REGISTRY' "$REG"; then
	ok "a skipped tick does not replace the registry"
else bad "a skipped tick replaced the registry"; fi
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null || true
rm -f "$RIG/holder.up"

# --- 3. once the holder is gone the lock is free: the kernel releases it
# with the process, so a tick that dies mid-pass cannot wedge the next one
# the way a stale lock directory would.
rc=0; sh "$P" tick > "$RIG/t3.out" 2> "$RIG/t3.err" || rc=$?
check "$rc" 0 'a tick runs again once the other holder is gone'
if grep -q 'already running' "$RIG/t3.err"; then
	bad "a dead holder left the lock behind: $(cat "$RIG/t3.err")"
else ok "a dead holder leaves no lock behind"; fi
if grep -q 'SENTINEL-ROUTES' "$W/routes.tsv"; then
	bad "the follow-up tick did not rewrite routes.tsv"
else ok "the follow-up tick does the work the first one skipped"; fi

# --- 4. a tick that has finished does not hold anything
if ( exec 8>"$ZGZ_RUN/tick.flock"; flock -n 8 ) 2>/dev/null; then
	ok "a finished tick releases its lock"
else bad "a finished tick still holds its lock"; fi

# --- 5. the message is on stderr, not in the event log: it is about this
# invocation, not about the state of the system.
if grep -q 'already running' "$RIG/t2.out"; then
	bad "the skip reason leaked into stdout"
else ok "the skip reason stays on stderr"; fi

rig_report
