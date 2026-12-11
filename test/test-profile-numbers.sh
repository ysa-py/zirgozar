#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Numeric persistence must be safe in shell arithmetic, not just digit-shaped.
. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"
# Exercise the shipped configuration reader without launching a monitor.
eval "$(sed -n '/^cfg_num() {/,/^}/p' "$ZGZ_LIB/zgz-profile")"
cfg_num_ignored() { printf '%s\n' "$1" >> "$RIG/ignored"; }
check "$(num_or 0008 fallback)" 8 'leading zeros are decimal, not octal'
check "$(num_or 0000 fallback)" 0 'all-zero input is canonical zero'
check "$(num_or 999999999999999999999999 fallback)" fallback 'oversized persisted integers use the fallback'
check "$(num_or 4294967296 fallback)" 4294967296 'byte counters above 32 bits are retained'
check "$(num_or 999999999999999999 fallback)" 999999999999999999 '18-digit counters are retained'
check "$(num_or 9223372036854775807 fallback)" 9223372036854775807 'signed 64-bit maximum is retained'
check "$(num_or 9223372036854775808 fallback)" fallback 'signed 64-bit overflow uses the fallback'
check "$(num_or 9999999999999999999 fallback)" fallback '19-digit overflow uses the fallback'
check "$(num_or 1000000000000000000 fallback)" 1000000000000000000 'valid 19-digit counters are retained'
check "$(num_or '' fallback)" fallback 'empty state uses the fallback'
check "$(num_or -1 fallback)" fallback 'negative state uses the fallback'
check "$(num_or 12ms fallback)" fallback 'units are not an integer'
rig_set route_fail_threshold 0008
check "$(cfg_num route_fail_threshold 3)" 8 'UCI numbers are decimal too'
rig_set route_fail_threshold 999999999999999999999999
check "$(cfg_num route_fail_threshold 3)" 3 'oversized UCI falls back before arithmetic'
check "$(cat "$RIG/ignored")" route_fail_threshold 'oversized UCI is reported as ignored'
rig_set route_fail_threshold 2147483648
check "$(cfg_num route_fail_threshold 3)" 3 'settings beyond signed 32-bit range are rejected'
rig_set route_fail_threshold 2147483647
check "$(cfg_num route_fail_threshold 3)" 2147483647 'signed 32-bit maximum setting is retained'
rig_set route_fail_threshold 000000000000000000000000000000000008
check "$(cfg_num route_fail_threshold 3)" 8 'padding does not turn a usable setting into overflow'
# A separate shell must survive evaluating the returned value.
_v="$(num_or 0008 0)"
check "$(sh -c 'echo $(( $1 + 1 ))' sh "$_v" 2> "$RIG/arithmetic.err")" 9 'normalized state survives shell arithmetic'
check "$(cat "$RIG/arithmetic.err")" '' 'arithmetic has no diagnostic'
rig_report
