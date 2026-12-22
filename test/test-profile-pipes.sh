#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# Regression: "zgz-profile: NN: printf: printf: I/O error".
#
# Cause. plan() and route_defs() are producers; several callers read them with
# a consumer that stops early - `awk '... { print $2; exit }'` in port_of(),
# `grep -q` in route_tag_known(). When the consumer is gone the producer's next
# printf gets EPIPE. Where SIGPIPE is the default the producer is killed
# silently (which also hid that it was cut short); where SIGPIPE is ignored -
# a CI runner, a service started by procd/rpcd - the shell prints the error on
# stderr instead. busybox awk, which is what OpenWrt ships, quits at `exit`
# immediately; mawk and gawk drain their input first, which is why the error
# did not appear on every machine.
#
# The cure is not to filter the message: no consumer of a producer stops
# early. This suite runs the real script with SIGPIPE ignored and busybox awk,
# and requires empty stderr as well as the right exit status.

trap '' PIPE
. "$(dirname "$0")/rig.sh"
rig_setup
printf '%s\n' '{"type":"aether","id":"a1","protocol":"masque","transport":"h2","scan":"balanced","ip":"v4"}' > "$ZGZ_ETC/bridge.json"
P="$ZGZ_LIB/zgz-profile"
SRC="$RIG_SRC/package/zirgozar/files/zgz-profile"

# --- structure: nothing in the profile script may stop reading early ---------
if grep -E "(plan|route_defs|_cur\"?) *\|.*awk.*\bexit\b *\}" "$SRC" >/dev/null; then
	bad "an awk consumer of plan/route_defs/manifest still exits before end of input"
else ok "no awk consumer of plan/route_defs/manifest exits before end of input"; fi
if grep -E "[^|]\| *grep -[a-zA-Z]*q" "$SRC" >/dev/null; then
	bad "a pipeline in zgz-profile still ends in grep -q: $(grep -nE '[^|]\| *grep -[a-zA-Z]*q' "$SRC" | head -2)"
else ok "no pipeline in zgz-profile ends in grep -q (it stops reading at the first match)"; fi

# --- behaviour: busybox awk is what a router has -----------------------------
BB="$(command -v busybox 2>/dev/null)"
if [ -n "$BB" ] && "$BB" awk 'BEGIN { exit 0 }' 2>/dev/null; then
	mkdir -p "$RIG/bb"; ln -sf "$BB" "$RIG/bb/awk"; PATH="$RIG/bb:$PATH"; export PATH
	ok "busybox awk is on the path ahead of the system awk"
else
	echo "  skip - no busybox with an awk applet: the early-exit behaviour is only exercised by structure checks"
fi

# The producer has to be slower than the consumer for the race to be lost, so
# the stand-in uci (called between plan rows) pauses a little.
sed -i '2i sleep 0.03' "$RIG/bin/uci"

run() { # label expected-rc cmd...  -> stderr must be empty
	_l="$1"; _want="$2"; shift 2
	"$@" > "$RIG/o.out" 2> "$RIG/o.err"; _rc=$?
	if [ -s "$RIG/o.err" ]; then bad "$_l: unexpected stderr: $(head -2 "$RIG/o.err" | tr '\n' '|' | cut -c1-160)"
	elif [ "$_want" != any ] && [ "$_rc" != "$_want" ]; then bad "$_l: exit $_rc, wanted $_want"
	else ok "$_l: clean stderr, exit $_rc"; fi
}

for combo in "a|dual-chain" "b|dual-chain" "c|dual-chain" "c|dual-reverse" "a b c|dual-reverse" "a b c|dual-chain"; do
	prof="${combo%|*}"; cmode="${combo#*|}"
	rig_set aether_profile "$prof"; rig_set profile_c_mode "$cmode"; rig_set profile_max_workers 8
	rm -rf "$ZGZ_RUN/workers"
	run "[$prof/$cmode] plan" 0 "$P" plan
	run "[$prof/$cmode] workers" 0 "$P" workers
	run "[$prof/$cmode] routes" 0 "$P" routes
	run "[$prof/$cmode] upstreams" 0 "$P" upstreams
	run "[$prof/$cmode] ports" 0 "$P" ports
	run "[$prof/$cmode] check-settings" 0 "$P" check-settings
	for tag in $("$P" routes 2>/dev/null | cut -f1); do
		rig_set route_pin "$tag"
		run "[$prof/$cmode] route_pin $tag is known" 0 "$P" check-settings
		check "$("$P" check-settings 2>&1)" ok "[$prof/$cmode] pin $tag answers ok on stdout"
	done
	sed -i '/^route_pin=/d' "$RIG/uci.conf"
done

# Profile B is a distinct Psiphon reverse carrier + Aether + Tor chain.
# This checks the worker plan and the registered route metadata; it is not an
# end-to-end Internet-path test (that needs a real Aether/ISP test environment).
rig_set aether_profile b
rig_set profile_c_mode dual-chain
run "[profile B] plan" 0 "$P" plan
check "$("$P" plan | while IFS="$(printf '\t')" read -r _w _profile _tor _psiphon; do printf '%s|%s|' "$_tor" "$_psiphon"; done)" 'chain|reverse|' 'Profile B keeps Tor chain and Psiphon reverse roles'
run "[profile B] routes" 0 "$P" routes
check "$("$P" routes | grep '^PROFILE_B_OUT' | while IFS="$(printf '\t')" read -r _tag _worker _port _weight _kind _carrier; do printf '%s|%s|' "$_kind" "$_carrier"; done)" 'tor-chain-exit|psiphon-reverse|' 'Profile B output is the Tor chain exit carried over Psiphon reverse'
run "[profile B] validate" 0 "$P" validate
check "$("$P" validate | grep -c 'ok b tor=chain psiphon=reverse protocol=masque/h2 psiphon_mode=node')" 1 'Profile B validates against the required MASQUE/H2 reverse transport, without forcing CDN onto its carrier'
rig_set aether_profile a
run "[profile A] validate" 0 "$P" validate
check "$("$P" validate | grep -c 'ok a tor=reverse psiphon=chain protocol=masque/h2 psiphon_mode=cdn')" 1 'Profile A still defaults its Psiphon chain exit to CDN'
rig_set aether_profile b

# every route name of the full set, as primary
rig_set aether_profile 'a b c'; rig_set profile_c_mode dual-reverse
for tag in $("$P" routes 2>/dev/null | cut -f1); do
	rig_set route_primary "$tag"; run "route_primary $tag" 0 "$P" check-settings
done
sed -i '/^route_primary=/d' "$RIG/uci.conf"

# a manual pin that is not a route is still refused, with a message - and the
# message is the only thing on stderr (die writes it; nothing else may).
rig_set route_pin PROFILE_Z_OUT
"$P" check-settings > "$RIG/o.out" 2> "$RIG/o.err"; rc=$?
check "$rc" 1 'an unknown pin is still refused (validation semantics unchanged)'
check "$(grep -c . "$RIG/o.err")" 1 'the refusal is exactly one line on stderr'
grep -q 'not a route of the enabled profiles' "$RIG/o.err" && ok 'the refusal names the cause' || bad "refusal text: $(cat "$RIG/o.err")"
grep -E 'I/O error|Broken pipe|write error' "$RIG/o.err" >/dev/null && bad 'a pipe error is mixed into the refusal' || ok 'no pipe error is mixed into the refusal'
sed -i '/^route_pin=/d' "$RIG/uci.conf"
rig_set route_pin 'C_TOR_REVERSE_OUT;reboot'
"$P" check-settings >/dev/null 2>&1; check "$?" 1 'a pin with shell metacharacters is still refused'
sed -i '/^route_pin=/d' "$RIG/uci.conf"

rig_report
