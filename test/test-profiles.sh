#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# The three profiles, the Aether mode matrix, the port allocator, worker
# isolation and the route health rules - against the real scripts.

. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"

# ---------------------------------------------------------- mode matrix
# Mirrors what Aether 2.4.0 does (lib.rs): see aether_modes_validate.
m() { # tor psiphon proto transport expect label
	if aether_modes_validate "$1" "$2" "$3" "$4"; then _got=accept; else _got=reject; fi
	check "$_got" "$5" "$6"
}
m reverse reverse masque h2   reject 'one process: Tor reverse + Psiphon reverse is rejected before launch'
m chain   chain   masque h3   accept 'one process: Tor chain + Psiphon chain is accepted'
m reverse chain   masque h2   accept 'Profile A: Tor reverse + Psiphon chain'
m chain   reverse masque h2   accept 'Profile B: Psiphon reverse + Tor chain'
m reverse off     masque h2   accept 'C-TOR worker: Tor reverse alone'
m off     reverse masque h2   accept 'C-PSIPHON worker: Psiphon reverse alone'
m only    off     masque h2   accept 'Tor-only alone'
m off     only    masque h2   accept 'Psiphon-only alone'
m off     off     masque h2   accept 'normal Aether'
m only    chain   masque h2   reject 'Tor-only + Psiphon chain is rejected (Aether would silently drop Psiphon)'
m only    reverse masque h2   reject 'Tor-only + Psiphon reverse is rejected'
m chain   only    masque h2   reject 'Tor chain + Psiphon-only is rejected'
m reverse only    masque h2   reject 'Tor reverse + Psiphon-only is rejected'
m only    only    masque h2   reject 'Tor-only + Psiphon-only is rejected'
m banana  off     masque h2   reject 'an unknown Tor mode is rejected, not read as chain the way Aether would'
m reverse chain   masque h3   reject 'a reverse carrier is refused over HTTP/3'
m reverse off     wg     h2   reject 'a reverse carrier is refused for plain WireGuard (UDP only)'
m reverse off     gool   h2   reject 'a reverse carrier is refused for classic gool'
m off     reverse wg-over-masque h2 accept 'a reverse carrier accepts WireGuard-over-MASQUE on HTTP/2'
check "$(psiphon_mode_valid cdn && echo y)" y 'Psiphon mode cdn is valid'
check "$(psiphon_mode_valid fronted && echo y)" '' 'an unknown Psiphon mode is invalid'

# ------------------------------------------------------ health classification
check "$(route_classify 1 1 ok 0 3 0 0)" TRAFFIC_VERIFIED 'a route whose probe passed is verified'
check "$(route_classify 1 1 ok 0 3 0 0)" TRAFFIC_VERIFIED 'idle but probing fine is verified, not failed'
check "$(route_action "$(route_classify 1 1 ok 0 3 0 0)")" NONE 'an idle, healthy route is never restarted'
check "$(route_classify 1 1 none 0 3 0 0)" PROBE_PENDING 'no probe yet is pending, not failed'
check "$(route_action PROBE_PENDING)" NONE 'a pending route is left alone'
check "$(route_classify 1 1 fail 1 3 0 0)" DEGRADED 'one failed probe is degraded'
check "$(route_action DEGRADED)" NONE 'a degraded route is not restarted'
check "$(route_classify 1 1 fail 3 3 0 0)" FAILED 'failures past the threshold are failed'
check "$(route_action FAILED)" RESTART 'only failure restarts'
check "$(route_classify 1 1 fail 1 3 0 1)" ACTIVE_WITHOUT_EXPECTED_PROGRESS 'open connections, no bytes and a failing probe is a stall'
check "$(route_classify 1 1 ok 0 3 0 1)" TRAFFIC_VERIFIED 'open connections with no bytes but a passing probe is not a stall'
check "$(route_classify 0 1 ok 0 3 0 0)" FAILED 'a dead process is failed whatever the probe says'
check "$(route_classify 1 0 ok 0 3 0 0)" FAILED 'a missing listener is failed'
check "$(route_action ACTIVE_WITHOUT_EXPECTED_PROGRESS)" QUARANTINE_ONLY 'a stall quarantines and does not restart'

# ----------------------------------------------------------- plan
bridge='{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}'
printf '%s\n' "$bridge" > "$ZGZ_ETC/bridge.json"
P="$ZGZ_LIB/zgz-profile"
check "$("$P" plan)" '' 'no profile selected: no workers, legacy behaviour untouched'
rig_set aether_profile a
check "$("$P" plan | tr '\t' ' ')" 'a a reverse chain' 'Profile A = Tor reverse + Psiphon chain, one worker'
rig_set aether_profile b
check "$("$P" plan | tr '\t' ' ')" 'b b chain reverse' 'Profile B = Psiphon reverse + Tor chain, one worker'
rig_set aether_profile c
check "$("$P" plan | tr '\t' ' ')" 'c-chain c chain chain' 'Profile C defaults to dual-chain: one worker, two chains'
check "$("$P" routes | cut -f1 | tr '\n' ' ')" 'C_CHAIN_TOR_OUT C_CHAIN_PSIPHON_OUT ' 'dual-chain has two distinct Xray outbounds'
rig_set profile_c_mode dual-reverse
check "$("$P" plan | tr '\t' ' ' | tr '\n' '|')" 'c-tor c reverse off|c-psiphon c off reverse|' 'dual-reverse = two workers, one reverse each'
check "$("$P" routes | cut -f1 | tr '\n' ' ')" 'C_TOR_REVERSE_OUT C_PSIPHON_REVERSE_OUT ' 'dual-reverse has two distinct Xray outbounds'
check "$("$P" routes | cut -f5 | tr '\n' ' ')" 'aether-output-via-tor-reverse-carrier aether-output-via-psiphon-reverse-carrier ' 'a reverse output is never labelled a Tor or Psiphon exit'
rig_set profile_c_mode sideways
if "$P" plan >/dev/null 2>&1; then bad 'an invalid Profile C mode was accepted'; else ok 'an invalid Profile C mode is refused, not defaulted'; fi
rig_set profile_c_mode dual-reverse
rig_set aether_profile d
if "$P" plan >/dev/null 2>&1; then bad 'a fourth profile was accepted'; else ok 'exactly three profiles exist: a fourth is refused'; fi
rig_set aether_profile 'a b c'
check "$("$P" workers | tr '\n' ' ')" 'a b c-tor c-psiphon ' 'every enabled profile gets its own worker(s)'
rig_set profile_max_workers 3
if "$P" validate >/dev/null 2>&1; then bad 'four workers passed with a limit of three'; else ok 'the worker limit is enforced loudly, nothing dropped silently'; fi
rig_set profile_max_workers 4
if "$P" validate >/dev/null 2>&1; then ok 'validation passes within the worker limit'; else bad 'validation failed within the worker limit'; fi

# ------------------------------------------------------ ports
rig_set aether_profile c
rig_set profile_c_mode dual-reverse
rm -f "$ZGZ_RUN/workers/port-manifest.tsv"
"$P" routes > "$RIG/r1.tsv"
"$P" routes > "$RIG/r2.tsv"
check "$(cat "$RIG/r1.tsv")" "$(cat "$RIG/r2.tsv")" 'ports are stable across invocations'
check "$("$P" upstreams | cut -f2 | sort | uniq -d | wc -l | tr -d ' ')" 0 'upstream ports do not repeat'
ALLP="$( { cut -f3 "$RIG/r1.tsv"; "$P" upstreams | cut -f2; } )"
check "$(printf '%s\n' "$ALLP" | sort | uniq -d | wc -l | tr -d ' ')" 0 'no two listeners share a port'
check "$(printf '%s\n' "$ALLP" | awk '$1 < 10820 || $1 > 10899' | wc -l | tr -d ' ')" 0 'ports stay inside the configured range'
# an occupied port is skipped
mkdir -p "$RIG/net"
printf '  sl  local_address rem_address   st\n   0: 0100007F:2A44 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 11111 1\n   1: 0100007F:2A45 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 11112 1\n' > "$RIG/net/tcp"
: > "$RIG/net/tcp6"
rm -f "$ZGZ_RUN/workers/port-manifest.tsv"
ZGZ_PROC_NET="$RIG/net" "$P" routes > "$RIG/r3.tsv"
check "$(cut -f3 "$RIG/r3.tsv" | awk '$1 == 10820 || $1 == 10821' | wc -l | tr -d ' ')" 0 'ports somebody is already listening on are never handed out'
rig_set bridge_port 10822
rm -f "$ZGZ_RUN/workers/port-manifest.tsv"
ZGZ_PROC_NET="$RIG/net" "$P" routes > "$RIG/r4.tsv"
check "$(cut -f3 "$RIG/r4.tsv" | awk '$1 == 10822' | wc -l | tr -d ' ')" 0 'legacy bridge_port is reserved'
rig_set bridge_port 10808
rig_set profile_port_min 10820; rig_set profile_port_max 10822
rm -f "$ZGZ_RUN/workers/port-manifest.tsv"
if ZGZ_PROC_NET="$RIG/net" "$P" routes >/dev/null 2>&1; then bad 'ports exhausted but allocation reported success'; else ok 'port exhaustion is a clear error'; fi
rig_set profile_port_max 10899
# a stale lock from a dead owner does not wedge allocation
mkdir -p "$ZGZ_RUN/workers/lock"; echo 99999999 > "$ZGZ_RUN/workers/lock/pid"; echo 1 > "$ZGZ_RUN/workers/lock/start"
rm -f "$ZGZ_RUN/workers/port-manifest.tsv"
if "$P" routes >/dev/null 2>&1; then ok 'a stale lock left by a dead process is recovered'; else bad 'a stale lock wedged the allocator'; fi
# a manifest row whose owner is not this process's is released, not trusted
printf '10850\t127.0.0.1\tX\tghost\tc\t99999999\t1\t1\trunning\n' > "$ZGZ_RUN/workers/port-manifest.tsv"
check "$("$P" ports | awk -F'\t' '$4 == "ghost" { print $9 }')" released 'a manifest row whose owner died is marked released'
rm -f "$ZGZ_RUN/workers/port-manifest.tsv"

# ---------------------------------------------- the wrapper, per profile
WORK="$RIG/prof"
mkdir -p "$WORK"
cat > "$WORK/aether" <<'CORE'
#!/bin/sh
case "$1" in
 --help) printf '%s\n' '--gool-peer --upstream --h2 --tor-only --psiphon-only --psiphon-mode --masque-sni --api-address'; exit 0 ;;
 --version) echo 'aether 2.4.0'; exit 0 ;;
esac
n="${ZGZ_WORKER_DIR##*/}"; [ -n "$n" ] || n=single
printf '%s\n' "$@" > "$ZGZ_RUN/argv.$n"
env | grep '^AETHER_' | sort > "$ZGZ_RUN/env.$n"
CORE
chmod +x "$WORK/aether"
rig_set core_aether "$WORK/aether"
rig_set enabled 1
printf '%s\n' "$bridge" > "$ZGZ_ETC/bridge.json"
# The value Aether ends up with: it reads its flags in order, the last one wins.
opt() { awk -v k="$2" 'prev == k { v = $0 } { prev = $0 } END { print v }' "$ZGZ_RUN/argv.$1"; }
has() { grep -qx -- "$2" "$ZGZ_RUN/argv.$1"; }

# Profile A
rig_clear; rig_set core_aether "$WORK/aether"; rig_set enabled 1; rig_set aether_profile a
rm -rf "$ZGZ_RUN/workers"
"$P" run a >/dev/null 2>&1
if has a --tor-reverse && has a --psiphon && ! has a --psiphon-reverse && ! has a --tor; then ok 'Profile A: Tor reverse carries the tunnel, Psiphon runs inside it'; else bad 'Profile A flags are wrong'; fi
check "$(opt a --psiphon-mode)" cdn 'Profile A asks Psiphon for CDN'
TBP="$(opt a --tor-bind)"; PBP="$(opt a --psiphon-bind)"; MBP="$(opt a --bind)"
check "$(printf '%s\n' "$TBP" "$PBP" "$MBP" | sort | uniq -d | wc -l | tr -d ' ')" 0 'Profile A: carrier, Psiphon exit and Aether output are three different listeners'
PA="$("$P" routes | cut -f3)"
check "127.0.0.1:$PA" "$PBP" 'Profile A: Xray dials the Psiphon chain listener, not the Tor carrier'
check "$(opt a --upstream)" "socks5://127.0.0.1:$("$P" upstreams | cut -f2)" 'Profile A: the initial (standalone WARP) upstream is its own inbound'

# Profile B
rig_set aether_profile b
rm -rf "$ZGZ_RUN/workers"
"$P" run b >/dev/null 2>&1
if has b --psiphon-reverse && has b --tor && ! has b --tor-reverse && ! has b --psiphon; then ok 'Profile B: Psiphon reverse carries the tunnel, Tor runs inside it'; else bad 'Profile B flags are wrong'; fi
check "127.0.0.1:$("$P" routes | cut -f3)" "$(opt b --tor-bind)" 'Profile B: Xray dials the Tor chain listener, not the Psiphon carrier'

# Profile C dual-chain: one process, two chains, two listeners
rig_set aether_profile c; rig_set profile_c_mode dual-chain
rm -rf "$ZGZ_RUN/workers"
"$P" run c-chain >/dev/null 2>&1
if has c-chain --tor && has c-chain --psiphon && ! has c-chain --tor-reverse && ! has c-chain --psiphon-reverse; then ok 'Profile C dual-chain: Tor chain and Psiphon chain in one process'; else bad 'dual-chain flags are wrong'; fi
check "$(printf '%s\n' "$(opt c-chain --tor-bind)" "$(opt c-chain --psiphon-bind)" "$(opt c-chain --bind)" | sort -u | wc -l | tr -d ' ')" 3 'dual-chain: Tor, Psiphon and Aether listeners are all different'
RT="$("$P" routes)"
check "$(printf '%s\n' "$RT" | awk -F'\t' '$1 == "C_CHAIN_TOR_OUT" { print "127.0.0.1:" $3 }')" "$(opt c-chain --tor-bind)" 'dual-chain: C_CHAIN_TOR_OUT dials the Tor listener'
check "$(printf '%s\n' "$RT" | awk -F'\t' '$1 == "C_CHAIN_PSIPHON_OUT" { print "127.0.0.1:" $3 }')" "$(opt c-chain --psiphon-bind)" 'dual-chain: C_CHAIN_PSIPHON_OUT dials the Psiphon listener'

# Profile C dual-reverse: two processes, one reverse each, isolated
rig_set profile_c_mode dual-reverse
rm -rf "$ZGZ_RUN/workers"
"$P" run c-tor >/dev/null 2>&1
"$P" run c-psiphon >/dev/null 2>&1
if has c-tor --tor-reverse && ! has c-tor --psiphon-reverse && ! has c-tor --psiphon; then ok 'C-TOR: Tor reverse only'; else bad 'C-TOR flags are wrong'; fi
if has c-psiphon --psiphon-reverse && ! has c-psiphon --tor-reverse && ! has c-psiphon --tor; then ok 'C-PSIPHON: Psiphon reverse only'; else bad 'C-PSIPHON flags are wrong'; fi
if { has c-tor --tor-reverse && has c-tor --psiphon-reverse; } || { has c-psiphon --tor-reverse && has c-psiphon --psiphon-reverse; }; then bad 'two reverse modes reached one process'; else ok 'no process was ever given both reverse modes'; fi
check "$(printf '%s\n' "$(opt c-tor --bind)" "$(opt c-tor --tor-bind)" "$(opt c-tor --upstream)" "$(opt c-psiphon --bind)" "$(opt c-psiphon --psiphon-bind)" "$(opt c-psiphon --upstream)" | sort | uniq -d | wc -l | tr -d ' ')" 0 'the two workers share no listener'
check "$(readlink -f "$(dirname "$(opt c-tor --config)")")" "$(readlink -f "$ZGZ_ETC/workers/c-tor/state")" 'C-TOR keeps its identity in its own persistent directory'
check "$(readlink -f "$(dirname "$(opt c-psiphon --config)")")" "$(readlink -f "$ZGZ_ETC/workers/c-psiphon/state")" 'C-PSIPHON keeps its identity in its own persistent directory'
RT="$("$P" routes)"
check "$(printf '%s\n' "$RT" | awk -F'\t' '$1 == "C_TOR_REVERSE_OUT" { print "127.0.0.1:" $3 }')" "$(opt c-tor --bind)" 'C_TOR_REVERSE_OUT dials the C-TOR Aether output'
check "$(printf '%s\n' "$RT" | awk -F'\t' '$1 == "C_PSIPHON_REVERSE_OUT" { print "127.0.0.1:" $3 }')" "$(opt c-psiphon --bind)" 'C_PSIPHON_REVERSE_OUT dials the C-PSIPHON Aether output'
check "$(cat "$ZGZ_RUN/env.c-tor" "$ZGZ_RUN/env.c-psiphon" 2>/dev/null | grep -c 'AETHER_TOR=\|AETHER_PSIPHON=')" 0 'no stray AETHER_TOR / AETHER_PSIPHON environment crosses into either worker'
# A worker that stays alive is recorded with its owner and start identity.
sed -i 's/^n="${ZGZ_WORKER_DIR##\*\/}".*$/&\n[ -z "$ZGZ_FAKE_HOLD" ] || { printf "%s\\n" "$@" > "$ZGZ_RUN\/argv.$n"; sleep 20; }/' "$WORK/aether"
rm -rf "$ZGZ_RUN/workers"
ZGZ_FAKE_HOLD=1 "$P" run c-tor >/dev/null 2>&1 &
HOLD=$!
sleep 2
check "$(awk -F'\t' '$4 == "c-tor" { print $9 }' "$ZGZ_RUN/workers/port-manifest.tsv" | sort -u)" running 'the port manifest records a live worker as running'
check "$(awk -F'\t' '$4 == "c-tor" && $6 != "-" && $7 != "-" { n++ } END { print (n > 0) }' "$ZGZ_RUN/workers/port-manifest.tsv")" 1 'the manifest records owner pid and process start identity'
check "$(awk -F'\t' '$4 == "c-psiphon" { print $9 }' "$ZGZ_RUN/workers/port-manifest.tsv" | sort -u)" '' 'a worker that was never started has no manifest rows claiming otherwise'
kill "$HOLD" 2>/dev/null; wait "$HOLD" 2>/dev/null
sleep 1
check "$("$P" ports | awk -F'\t' '$4 == "c-tor" { print $9 }' | sort -u)" released 'after the worker dies its ports are reported released'
# AETHER_* in the caller's environment must not reach a worker
AETHER_TOR=reverse AETHER_PSIPHON=reverse "$P" run c-tor >/dev/null 2>&1
check "$(grep -c 'AETHER_PSIPHON=reverse' "$ZGZ_RUN/env.c-tor")" 0 'AETHER_* from the caller is scrubbed before a worker starts'

# Identity seeding: the first worker inherits, the second never shares
mkdir -p "$ZGZ_ETC/aether/a1"; echo "legacy-key" > "$ZGZ_ETC/aether/a1/identity-masque.toml"
rm -rf "$ZGZ_ETC/workers" "$ZGZ_RUN/workers"
"$P" prepare c-tor >/dev/null; "$P" prepare c-psiphon >/dev/null
check "$(cat "$ZGZ_ETC/workers/c-tor/state/identity-masque.toml" 2>/dev/null)" legacy-key 'the first worker inherits the existing identity by copy'
check "$(ls "$ZGZ_ETC/workers/c-psiphon/state/identity-masque.toml" 2>/dev/null | wc -l | tr -d ' ')" 0 'the second worker does not share that key and will register its own'
check "$(cat "$ZGZ_ETC/aether/a1/identity-masque.toml")" legacy-key 'the original identity file is untouched'

# --------------------------------------- wrapper rejections, before launch
rig_clear; rig_set core_aether "$WORK/aether"; rig_set enabled 1
printf '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4","tor":"reverse","psiphon":"reverse"}\n' > "$ZGZ_ETC/bridge.json"
rm -f "$ZGZ_RUN/argv.single"
if "$ZGZ_LIB/zgz-aether" run >/dev/null 2>&1; then bad 'two reverse modes were launched'; else ok 'wrapper refuses Tor reverse + Psiphon reverse'; fi
[ ! -e "$ZGZ_RUN/argv.single" ] && ok 'the refusal happens before Aether is started' || bad 'Aether was started with an invalid combination'
printf '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4","tor":"only","psiphon":"chain"}\n' > "$ZGZ_ETC/bridge.json"
if "$ZGZ_LIB/zgz-aether" run >/dev/null 2>&1; then bad 'Tor-only + Psiphon chain was launched'; else ok 'wrapper refuses Tor-only + Psiphon chain'; fi
printf '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4","tor":"chain","psiphon":"chain","psiphon_mode":"fronted"}\n' > "$ZGZ_ETC/bridge.json"
if "$ZGZ_LIB/zgz-aether" run >/dev/null 2>&1; then bad 'an unknown Psiphon mode was launched'; else ok 'wrapper refuses an unknown Psiphon connection mode'; fi
printf '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4","tor":"chain","psiphon":"chain"}\n' > "$ZGZ_ETC/bridge.json"
rm -f "$ZGZ_RUN/argv.single"
if "$ZGZ_LIB/zgz-aether" run >/dev/null 2>&1; then ok 'legacy (no profile) dual-chain now launches'; else bad 'legacy dual-chain was refused'; fi
check "$(printf '%s\n' "$(opt single --tor-bind)" "$(opt single --psiphon-bind)" "$(opt single --bind)" | sort -u | wc -l | tr -d ' ')" 3 'legacy dual-chain uses three different listeners'
printf '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4","tor":"chain"}\n' > "$ZGZ_ETC/bridge.json"
"$ZGZ_LIB/zgz-aether" run >/dev/null 2>&1
check "$(opt single --tor-bind)" 127.0.0.1:10808 'legacy single Tor chain keeps its long-standing listener (bridge_port)'
check "$(opt single --bind)" 127.0.0.1:10810 'legacy single Tor chain keeps its auxiliary Aether listener'

# Main switch is authoritative
rig_set enabled 0; rig_set aether_profile a
if "$P" run a >/dev/null 2>&1; then bad 'a worker started with the main switch off'; else ok 'a worker never starts while the main switch is off'; fi
check "$("$P" tick 2>&1)" 'Main switch is off - not monitoring' 'the monitor does nothing while the main switch is off'

# ---------------------------------- Aether nodes are tested as Aether nodes
# The reported chain: an Aether node was put in a native Xray batch, refused,
# written to the rejected list ("dropping auto:443 - no core on this router can
# use it") and then reported as a server that "answered a handshake".
cat > "$RIG/lib/zgz-aether" <<'STUB'
#!/bin/sh
[ "$1" = test ] || exit 0
cat > "$ZGZ_RUN/aether-test-payload"
echo "$ZGZ_FAKE_AETHER_MS"
STUB
chmod +x "$RIG/lib/zgz-aether"
printf 'a1\tauto:443\taether\tauto\t443\t{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}\n' > "$ZGZ_CANDIDATES"
rm -f "$ZGZ_RUN/rejected" "$RIG/probe.log" "$RIG/probe2.log" "$RIG/probe3.log"
ZGZ_FAKE_AETHER_MS=137 ZGZ_LOG="$RIG/probe.log" sh "$RIG/lib/zgz-probe" select >/dev/null 2>&1
if [ -s "$ZGZ_RANKED" ] && [ "$(cut -f1,2 "$ZGZ_RANKED" | tr '\t' ' ')" = "137 a1" ]; then ok 'an Aether node is measured by a real request through its own tunnel test'; else bad "Aether node was not measured: $(tail -3 "$RIG/probe.log")"; fi
grep -q '"id":"a1"' "$ZGZ_RUN/aether-test-payload" 2>/dev/null && ok 'the Aether test receives the node, not an Xray outbound' || bad 'the Aether test never received the node'
if grep -q 'no core on this router' "$RIG/probe.log"; then bad 'an Aether node was dropped as "no core can use it"'; else ok 'an Aether node is never dropped as "no core can use it"'; fi
check "$(cat "$ZGZ_RUN/rejected" 2>/dev/null | wc -l | tr -d " ")" 0 'an Aether node never reaches the rejected list'
if grep -q ' 1 of 1 servers answered a handshake' "$RIG/probe.log"; then bad 'an unprobed Aether node was reported as having answered a handshake'; else ok 'an unprobed Aether node is not reported as a handshake success'; fi
rm -f "$ZGZ_RUN/rejected"
ZGZ_FAKE_AETHER_MS=0 ZGZ_LOG="$RIG/probe2.log" sh "$RIG/lib/zgz-probe" select >/dev/null 2>&1 && bad 'a failed Aether request was reported as success' || ok 'a failed Aether request is not reported as success'
check "$(cat "$ZGZ_RUN/rejected" 2>/dev/null | wc -l | tr -d " ")" 0 'a failed Aether test does not condemn the node'
ZGZ_FAKE_AETHER_MS=-2 ZGZ_LOG="$RIG/probe3.log" sh "$RIG/lib/zgz-probe" select >/dev/null 2>&1 || true
grep -q 'not tested' "$RIG/probe3.log" && ok 'an untestable Aether node is reported as not tested, with the reason' || bad 'untestable Aether node had no explanation'

# ---------------------------------- remote DNS transport follows the effective exit
# Tor's SOCKS5 has no UDP associate, so a UDP dns-remote sent through a Tor
# chain exit (Profile B) is refused and name resolution dies while socks5h
# probes still pass. The node's own record normally says nothing about
# Tor/Psiphon - the effective modes come from the profile plan - so the
# generated config has to switch dns-remote to TCP for chain-exit routes
# and leave it alone for reverse (Aether-output) routes.
printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
printf '{"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":10808}]}}\n' > "$ZGZ_ETC/best.json"
rig_set enabled 1
rig_set remote_dns 1.1.1.1; rig_set remote_dns_protocol udp; rig_set remote_dns_detour remote
dns_remote() { node -e 'const c=require(process.argv[1]); const s=c.dns.servers.find(s=>s.tag==="dns-remote"); process.stdout.write(s ? s.address : "")' "$1"; }
rig_set aether_profile a
"$ZGZ_LIB/zgz-mkconfig" nogeo > "$RIG/dns-a.json"
check "$(dns_remote "$RIG/dns-a.json")" 'tcp://1.1.1.1:53' 'Profile A (Psiphon chain exit) sends remote DNS over TCP, not UDP'
rig_set aether_profile b
"$ZGZ_LIB/zgz-mkconfig" nogeo > "$RIG/dns-b.json"
check "$(dns_remote "$RIG/dns-b.json")" 'tcp://1.1.1.1:53' 'Profile B (Tor chain exit) sends remote DNS over TCP, not UDP (Tor has no UDP associate)'
rig_set aether_profile c; rig_set profile_c_mode dual-reverse
"$ZGZ_LIB/zgz-mkconfig" nogeo > "$RIG/dns-c.json"
check "$(dns_remote "$RIG/dns-c.json")" '1.1.1.1' 'dual-reverse routes keep the configured UDP remote DNS (Aether output, not a Tor/Psiphon exit)'

rig_report
