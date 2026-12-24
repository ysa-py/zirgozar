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
# The same suite pins how the tick publishes what it decided (DNS-002):
# routes.tsv and the registry are replaced by rename, so a reader opening
# either one mid-pass sees a whole list or the previous one, never a
# half-written file - and a directory sitting at the registry path is
# refused rather than swallowed by `mv x dir`.
#
# And who may be signalled (PROC-001): every signal zgz-profile sends goes
# through proc_signal, which compares the live start time against the one
# that was recorded - the worker being repaired, the isolated resolver the
# gate HUPs, and the monitor's own sleep. A recycled pid has the number and
# never the start time; with no recorded identity nothing is signalled.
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

# --- 6. routes.tsv is replaced, never truncated in place (DNS-002).
# A reader that opens it mid-pass must see one whole list or the other; a
# truncate-in-place write shows it a zero-length or half-written file.
rc=0; sh "$P" tick > "$RIG/t4.out" 2> "$RIG/t4.err" || rc=$?
check "$rc" 0 'the tick runs with the list replaced atomically'
ino1="$(ls -i "$W/routes.tsv" 2>/dev/null | awk '{print $1}')"
rc=0; sh "$P" tick > "$RIG/t5.out" 2> "$RIG/t5.err" || rc=$?
check "$rc" 0 'the next tick runs too'
ino2="$(ls -i "$W/routes.tsv" 2>/dev/null | awk '{print $1}')"
if [ -n "$ino1" ] && [ -n "$ino2" ] && [ "$ino1" != "$ino2" ]; then
	ok "routes.tsv is replaced by rename, not written in place"
else bad "routes.tsv kept inode [${ino1:-none}]->[${ino2:-none}] - it was truncated in place"; fi

# --- 7. a directory at the registry path must not swallow the new list.
# `mv x dir` moves x *into* dir, so an unguarded rename would leave every
# reader on the old list while the tick believed it had published a new one.
mv "$REG" "$REG.save"
mkdir "$REG"
rc=0; sh "$P" tick > "$RIG/t6.out" 2> "$RIG/t6.err" || rc=$?
check "$rc" 0 'the tick survives a directory sitting at the registry path'
if [ -e "$REG/route-registry.tsv.new" ]; then
	bad "the new list was moved *into* the directory at the registry path"
else ok "the new list is never moved into a directory"; fi
if [ -e "$W/route-registry.tsv.new" ]; then
	bad "the discarded list was left behind at $W/route-registry.tsv.new"
else ok "the discarded list is cleaned up"; fi
	rc=0; out="$(sh "$P" dns-gate follow 2>&1)" || rc=$?
	check "$rc" 0 'a reader refuses a registry that is not a regular file'
	case "$out" in
		*Error*|*error*|*cannot*) bad "the reader complained: $(printf '%s' "$out" | tr '\n' ' ')" ;;
		*) ok "the reader says nothing about a path it refused to read" ;;
	esac
rmdir "$REG" 2>/dev/null || bad "the directory at the registry path was written into"
mv "$REG.save" "$REG"
rc=0; sh "$P" tick > "$RIG/t7.out" 2> "$RIG/t7.err" || rc=$?
check "$rc" 0 'the tick publishes normally once the path is a file again'
if [ -f "$REG" ]; then ok "the registry is a regular file again"
else bad "the registry was not restored: $(cat "$RIG/t7.err" 2>/dev/null)"; fi

# --- 8. a signal goes only to the process that was recorded (PROC-001).
# `kill -0` proves the number is live; only the start time proves it is the
# process we started. Every signalling path in zgz-profile goes through
# proc_signal, so these three cases are the whole contract.
. "$ZGZ_LIB/zgz-common.sh"

sleep 30 & v1=$!
id1="$(proc_start_id "$v1")"
if proc_signal TERM "$v1" "$id1"; then ok "proc_signal signals a process whose start time matches"
else bad "proc_signal refused a process we recorded"; fi
wait "$v1" 2>/dev/null || true
if kill -0 "$v1" 2>/dev/null; then bad "the recorded victim is still alive"
else ok "the recorded victim was signalled"; fi

sleep 30 & v2=$!
if proc_signal TERM "$v2" "999999999"; then
	bad "proc_signal signalled a pid whose start time does not match"
else ok "proc_signal refuses a recycled pid"; fi
if kill -0 "$v2" 2>/dev/null; then ok "the unverified process is untouched"
else bad "the unverified process was killed"; fi
kill "$v2" 2>/dev/null; wait "$v2" 2>/dev/null || true

sleep 30 & v3=$!
if proc_signal TERM "$v3" ""; then
	bad "proc_signal signalled with no recorded identity at all"
else ok "proc_signal refuses to signal with no recorded identity"; fi
kill "$v3" 2>/dev/null; wait "$v3" 2>/dev/null || true

# --- 9. the isolated resolver's identity is recorded and re-checked
# (PROC-001). A stand-in /proc lets a recycled pid be produced exactly: the
# same number, the same comm, the same cmdline, a different start time.
FP="$RIG/fakeproc"
mkdir -p "$FP/4242"
printf 'dnsmasq\n' > "$FP/4242/comm"
printf 'dnsmasq\000--conf-file=%s/resolver.conf\000' "$ZGZ_RUN" > "$FP/4242/cmdline"
mkstat() { # pid start-id: pid (comm) then 19 fields, start time at $20
	{ printf '%s (dnsmasq)' "$1"
	  i=0; while [ "$i" -lt 19 ]; do printf ' 0'; i=$((i + 1)); done
	  printf ' %s\n' "$2"; } > "$FP/$1/stat"
}
mkstat 4242 999999
printf '4242\n' > "$ZGZ_RUN/resolver.pid"
printf 'servers-file=%s/resolver.servers\n' "$ZGZ_RUN" > "$ZGZ_RUN/resolver.conf"

st="$(ZGZ_PROC="$FP" sh "$P" dns-gate status 2>/dev/null)"
case "$st" in
	*'"resolver":true'*) ok "a resolver whose start time matches is recognised" ;;
	*) bad "the recorded resolver was not recognised: $st" ;;
esac
if grep -q '^4242 999999$' "$ZGZ_RUN/resolver.start" 2>/dev/null; then
	ok "the start identity is recorded alongside the pid"
else bad "resolver.start holds [$(cat "$ZGZ_RUN/resolver.start" 2>/dev/null)]"; fi

mkstat 4242 888888 # same pid, new start time: the pid was recycled
st="$(ZGZ_PROC="$FP" sh "$P" dns-gate status 2>/dev/null)"
case "$st" in
	*'"resolver":false'*) ok "a recycled pid is not treated as our resolver" ;;
	*) bad "a recycled pid was accepted: $st" ;;
esac

mkdir -p "$FP/4343"
printf 'dnsmasq\n' > "$FP/4343/comm"
printf 'dnsmasq\000--conf-file=%s/resolver.conf\000' "$ZGZ_RUN" > "$FP/4343/cmdline"
mkstat 4343 111222
printf '4343\n' > "$ZGZ_RUN/resolver.pid"
st="$(ZGZ_PROC="$FP" sh "$P" dns-gate status 2>/dev/null)"
case "$st" in
	*'"resolver":true'*) ok "a restarted resolver is adopted under its new identity" ;;
	*) bad "a legitimate restart was not adopted: $st" ;;
esac
mkstat 4343 333444 # and from then on that identity is the one enforced
st="$(ZGZ_PROC="$FP" sh "$P" dns-gate status 2>/dev/null)"
case "$st" in
	*'"resolver":false'*) ok "the adopted identity is enforced from then on" ;;
	*) bad "the adopted identity was not enforced: $st" ;;
esac
rm -f "$ZGZ_RUN/resolver.pid" "$ZGZ_RUN/resolver.start" "$ZGZ_RUN/resolver.conf"

rig_report
