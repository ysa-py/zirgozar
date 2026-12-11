#!/bin/sh
#
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# A router with no core has no opinion about a server.
#
# The defect: when a batch configuration was refused, `prune_batch` offered each
# server on its own and wrote down every one that failed as a server "no core on
# this router can use it". Nothing distinguished "this core refuses this
# configuration" from "there is no core here at all" - and the second is a
# router where the user has simply not installed Xray yet, which this package
# never bundles. The rejected list survives for the life of a boot and is
# subtracted from every later ordering, so a missing dependency quietly deleted
# the user's servers.
#
# What must hold now: a refused configuration is still dropped and logged; a
# router with no core drops nothing, keeps every server, and says why.
#
# Run as: sh test/test-probe-coreless.sh

. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"

# The shipped functions, by name.
eval "$(sed -n '/^prune_batch() {/,/^}/p' "$RIG_SRC/package/zirgozar/files/zgz-probe")"
eval "$(sed -n '/^core_present() {/,/^}/p' "$ZGZ_LIB/zgz-common.sh")"

REJECTED="$ZGZ_RUN/rejected"
WAYS="$ZGZ_RUN/log"
log() { printf '%s\n' "$*" >> "$WAYS"; }
decorated() { cut -f1- "$1"; }
chain_outbounds() { echo ""; }
# The core is asked "can you run this": the answer is what the test varies.
CORE_ANSWER=1
test_core() { [ "$CORE_ANSWER" = 0 ] && { echo "xray /bin/xray"; return 0; }; return 1; }
find_xray() { [ "$INSTALLED" = 1 ] || return 1; echo /bin/xray; }
engine_singbox_path() { return 1; }
measure_dns() { :; }
INSTALLED=1

LIST="$ZGZ_RUN/batch.tsv"
reset() {
	printf 'n1\tOne\tvless\t192.0.2.1\t443\t{"protocol":"vless"}\n' > "$LIST"
	printf 'n2\tTwo\tvless\t192.0.2.2\t443\t{"protocol":"vless"}\n' >> "$LIST"
	: > "$WAYS"
	: > "$LIST.kept"
	rm -f "$REJECTED"
}

echo "== a core is installed and refuses these configurations"
INSTALLED=1; CORE_ANSWER=1
reset
prune_batch "$LIST"
check "$(wc -l < "$REJECTED" | tr -d ' ')" 2 'both servers are written down as unusable'
check "$(grep -c 'no core on this router can use it' "$WAYS")" 2 'and the log says why, per server'
check "$(wc -l < "$LIST" | tr -d ' ')" 0 'the batch is emptied'

echo "== a core is installed and accepts them"
CORE_ANSWER=0
reset
prune_batch "$LIST"
check "$([ -s "$REJECTED" ] && wc -l < "$REJECTED" || echo 0)" 0 'nothing is rejected'
check "$(wc -l < "$LIST" | tr -d ' ')" 2 'both servers are kept'

echo "== no core is installed at all"
INSTALLED=0; CORE_ANSWER=1
reset
prune_batch "$LIST"
check "$([ -s "$REJECTED" ] && wc -l < "$REJECTED" || echo 0)" 0 'nothing may be rejected on a router with no core'
check "$(wc -l < "$LIST" | tr -d ' ')" 2 'every server is kept'
check "$(grep -c 'no core is installed to test it with' "$WAYS")" 2 'and the log says the router is the reason'
if grep -q 'no core on this router can use it' "$WAYS"; then bad 'the old, wrong reason is still given'; else ok 'the servers are not blamed for a missing core'; fi
check "$(cut -f1 "$LIST" | tr '\n' ' ')" 'n1 n2 ' 'and they are kept in order, unchanged'

echo "== core_present answers about the router"
INSTALLED=0
if core_present; then bad 'core_present claims a core on a router with none'; else ok 'core_present says a router with no core has none'; fi
INSTALLED=1
if core_present; then ok 'and finds one when a core is installed'; else bad 'core_present misses an installed core'; fi

rig_report
