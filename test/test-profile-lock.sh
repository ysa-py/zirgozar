#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
. "$(dirname "$0")/rig.sh"
rig_setup
mkdir -p "$ZGZ_RUN/workers"
# Drive the shipped lock functions and make the old PID/start publication
# window deterministic. No VPN service or global firewall is involved.
{
 printf '. "%s/zgz-common.sh"\n' "$ZGZ_LIB"
 sed -n '/^lock_take() {/,/^# The manifest/p' "$ZGZ_LIB/zgz-profile"
 cat <<'HELPER'
WROOT="$ZGZ_RUN/workers"; PLOCK="$WROOT/lock"
die() { echo "$*" >&2; exit 1; }
# Delay the identity publication only, not allocation or CPU scheduling.
eval "$(sed -n '/^proc_start_id() {/,/^}/p' "$ZGZ_LIB/zgz-common.sh" | sed 's/^proc_start_id()/_original_start()/')"
proc_start_id() { sleep 0.2; _original_start "$@"; }
lock_take
if ! mkdir "$ZGZ_RUN/critical" 2>/dev/null; then echo overlap >&2; exit 2; fi
if [ "${1:-}" = hold ]; then
 echo entered > "$ZGZ_RUN/held"
 rmdir "$ZGZ_RUN/critical"
 exec sleep 30
fi
sleep 0.1
rmdir "$ZGZ_RUN/critical" || exit 3
lock_drop
HELPER
} > "$RIG/lock-helper"
rc=0
pids=''
for i in 1 2 3 4 5 6 7 8; do
 sh "$RIG/lock-helper" > "$RIG/lock.$i.out" 2> "$RIG/lock.$i.err" & pids="$pids $!"
done
for p in $pids; do wait "$p" || rc=$((rc + 1)); done
check "$rc" 0 'eight contenders all complete despite delayed identity publication'
check "$(cat "$RIG"/lock.*.err)" '' 'no overlapping critical sections or disappearing metadata'
# Kill the actual lock holder: the kernel, not a PID file reaper, releases it.
sh "$RIG/lock-helper" hold > "$RIG/holder.out" 2> "$RIG/holder.err" & holder=$!
i=0
while [ ! -s "$ZGZ_RUN/held" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
check "$(cat "$ZGZ_RUN/held" 2>/dev/null)" entered 'a real process holds the allocator lock'
kill -KILL "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true
rc=0
timeout 5 sh "$RIG/lock-helper" > "$RIG/after.out" 2> "$RIG/after.err" || rc=$?
check "$rc" 0 'SIGKILL releases the lock without stale-file recovery'
check "$(cat "$RIG/after.err")" '' 'recovery emits no false contention error'
# A command already running the old directory protocol must finish first.
sleep 30 & legacy=$!
mkdir -p "$ZGZ_RUN/workers/lock"
echo "$legacy" > "$ZGZ_RUN/workers/lock/pid"
. "$ZGZ_LIB/zgz-common.sh"
proc_start_id "$legacy" > "$ZGZ_RUN/workers/lock/start"
rc=0
timeout 1 sh "$RIG/lock-helper" > "$RIG/legacy.out" 2> "$RIG/legacy.err" || rc=$?
# GNU timeout reports 124; BusyBox ash's timeout applet reports 128+SIGTERM.
case "$rc" in
	124|143) ok 'upgrade waits for a live legacy allocator instead of bypassing it' ;;
	*) bad "live legacy allocator was bypassed (deadline exit $rc)" ;;
esac
check "$(cat "$ZGZ_RUN/workers/lock/pid")" "$legacy" 'legacy ownership metadata is not deleted or replaced'
kill "$legacy" 2>/dev/null; wait "$legacy" 2>/dev/null || true
rc=0
timeout 5 sh "$RIG/lock-helper" > "$RIG/legacy-gone.out" 2> "$RIG/legacy-gone.err" || rc=$?
check "$rc" 0 'a dead legacy allocator does not block the new kernel lock'
rig_report
