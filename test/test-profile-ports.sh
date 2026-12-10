#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# The listener allocator (`zgz-profile ports`), against the shipped script.
#
# Regression: every profile switch used to leave the ports of the workers it
# replaced behind for good - nothing ever released them - so a bounded
# profile_port_min/profile_port_max filled up with listeners that no longer
# existed and the next worker could not start at all:
#
#   No free port left in 10840-10845 for PROFILE_B_TOR_CHAIN
#
# What must now hold: a reservation is released once its worker has left the
# configuration AND its process is gone AND nothing is listening on the port; a
# port a live process still holds is never handed to anybody else, not even
# when its worker is no longer enabled; the numbering of a configuration that
# has not changed stays stable; two allocators running at once never hand out
# the same port; and a genuinely full range is still a clear error.

. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"
P="$ZGZ_LIB/zgz-profile"

printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
printf '{"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":10808}]}}\n' > "$ZGZ_ETC/best.json"
rig_set enabled 1
MAN="$ZGZ_RUN/workers/port-manifest.tsv"

# ---------------------------------------------------------------- stability
rig_set aether_profile c
rig_set profile_c_mode dual-reverse
rm -f "$MAN"
"$P" routes > "$RIG/a1.tsv"
check "$(cut -f3 "$RIG/a1.tsv" | grep -c '[0-9]')" 2 'both routes were allocated a port'
check "$(cut -f3 "$RIG/a1.tsv" | grep -vc '^[0-9]\{4,5\}$')" 0 'every allocated port is a number' 
"$P" routes > "$RIG/a2.tsv"
check "$(cat "$RIG/a1.tsv")" "$(cat "$RIG/a2.tsv")" 'the numbering of an unchanged configuration is stable'

# ------------------------------------- released when the worker has gone
# The exact shape that used to fail: prepare a worker of profile A inside a
# six-port range, then switch to profile B - which needs four ports of its own.
rig_set profile_port_min 10840
rig_set profile_port_max 10845
rm -f "$MAN"
rig_set aether_profile a
"$P" prepare "$("$P" workers | head -1)" >/dev/null 2>"$RIG/e1"
check "$?" 0 'profile A prepares inside a six-port range'
check "$(grep -c '^1084[0-9]' "$MAN")" 4 'profile A holds four listeners'
rig_set aether_profile b
if "$P" prepare "$("$P" workers | head -1)" >/dev/null 2>"$RIG/e2"; then
	ok 'profile B prepares in the same range after A is switched off'
else
	bad "profile B could not start after the switch: $(cat "$RIG/e2")"
fi
check "$(awk -F'\t' '$4 == "a"' "$MAN" | wc -l | tr -d ' ')" 0 'the ports of the replaced worker are released'
check "$(awk -F'\t' '$4 == "b"' "$MAN" | wc -l | tr -d ' ')" 4 'profile B holds its own four listeners'
check "$(awk -F'\t' '$4 == "b" && $1 >= 10840 && $1 <= 10845' "$MAN" | wc -l | tr -d ' ')" 4 'and they are inside the range'

# A second switch back must work too - the release is not a one-off.
rig_set aether_profile a
if "$P" prepare "$("$P" workers | head -1)" >/dev/null 2>"$RIG/e3"; then
	ok 'switching back to profile A works as well'
else
	bad "switching back failed: $(cat "$RIG/e3")"
fi
check "$(awk -F'\t' '$4 == "b"' "$MAN" | wc -l | tr -d ' ')" 0 'the ports of B are released in their turn'

# ------------------------------------------------- a live owner keeps its port
# A worker that is on its way out still owns its socket. Its row must survive
# and its port must not be handed out while the process is alive.
rm -f "$MAN"
rig_set aether_profile c
rig_set profile_c_mode dual-reverse
sleep 300 & LIVE=$!
mkdir -p "$ZGZ_RUN/workers"
{
	printf '10850\t127.0.0.1\t%s\tghost-live\tz\t%s\t%s\t1\trunning\n' \
		PROFILE_GHOST "$LIVE" "$(proc_start_id "$LIVE")"
} > "$MAN"
ALLP="$("$P" routes | cut -f3)"
check "$(printf '%s\n' "$ALLP" | grep -cx 10850)" 0 'a port a live process still holds is not handed out'
check "$(awk -F'\t' '$4 == "ghost-live"' "$MAN" | wc -l | tr -d ' ')" 1 'and its reservation is kept, not pruned under the running process'
kill "$LIVE" 2>/dev/null
wait "$LIVE" 2>/dev/null
sleep 1
"$P" routes >/dev/null 2>&1
check "$(awk -F'\t' '$4 == "ghost-live"' "$MAN" | wc -l | tr -d ' ')" 0 'once that process is gone its port is released'

# A row whose port is still bound is kept even though its owner is unknown.
rm -f "$MAN"
python3 -c 'import socket,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(("127.0.0.1",10850)); s.listen(4)
time.sleep(20)' 2>/dev/null & BIND=$!
sleep 0.7
printf '10850\t127.0.0.1\t%s\tghost-bound\tz\t-\t-\t1\treserved\n' PROFILE_GHOST > "$MAN"
check "$("$P" routes | cut -f3 | grep -cx 10850)" 0 'a port something is listening on is never handed out, reservation or not'
kill "$BIND" 2>/dev/null; wait "$BIND" 2>/dev/null

# ---------------------------------------------------------------- concurrent
# Eight allocators at once, from an empty manifest: the lock must hold, and no
# port may be handed to two workers.
rm -f "$MAN"
i=0
while [ "$i" -lt 8 ]; do
	"$P" routes > "$RIG/c$i.tsv" 2>"$RIG/c$i.err" &
	i=$((i + 1))
done
wait
check "$(cat "$RIG"/c*.err | grep -c .)" 0 'no allocator failed while eight ran at once'
# A failure here is rare - one occurrence in a loaded full-suite run, never in
# isolation - so the reason has to be printed when it happens rather than
# counted and thrown away.
if [ "$(cat "$RIG"/c*.err | grep -c .)" != 0 ]; then
	echo "  --- what the allocators said ---"
	cat "$RIG"/c*.err
fi
check "$(for f in "$RIG"/c*.tsv; do cut -f3 "$f" | sort | uniq -d; done | wc -l | tr -d ' ')" 0 'no allocator handed the same port to two listeners'
check "$(for f in "$RIG"/c*.tsv; do cut -f3 "$f" | sort | tr '\n' ' '; echo; done | sort -u | wc -l | tr -d ' ')" 1 'all eight allocators returned the same two numbers'
check "$(cat "$RIG"/c*.tsv | cut -f3 | sort -u | wc -l | tr -d ' ')" 2 'and every allocator produced both routes'
check "$(cat "$RIG"/c*.tsv | cut -f1 | sort | uniq -c | awk '$1 != 8' | wc -l | tr -d ' ')" 0 'every allocator saw the same two routes'

# -------------------------------------------------------------- releasing
"$P" release c-tor >/dev/null 2>&1
check "$(awk -F'\t' '$4 == "c-tor"' "$MAN" | wc -l | tr -d ' ')" 0 'release drops a worker by hand'

# --------------------------------------------------------------- exhausted
# Nothing left to release, and the range is full: still a clear error, never a
# silent duplicate.
rm -f "$MAN"
rig_set profile_port_min 10860
rig_set profile_port_max 10861
mkdir -p "$RIG/net"
printf '  sl  local_address rem_address   st\n   0: 0100007F:2A6C 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 11111 1\n' > "$RIG/net/tcp"
: > "$RIG/net/tcp6"
if ZGZ_PROC_NET="$RIG/net" "$P" routes >/dev/null 2>"$RIG/exhaust"; then
	bad 'a full range reported success'
else
	ok 'a full range is a clear error'
fi
grep -q 'No free port left' "$RIG/exhaust" && ok 'the error says what happened' || bad "unexpected error: $(cat "$RIG/exhaust")"
grep -q 'release WORKER' "$RIG/exhaust" && ok 'the error says how to hand ports back' || bad 'the error does not mention releasing a worker'

rig_report
