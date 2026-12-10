#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
#
# FinalMask type "merge" is published by public free-config lists (fm= in the
# link) and exists only in Xray-patterniha (>= 26.10.27). The official core,
# 26.11.9 included, answers "unknown config id: merge". This pins how
# find_xray treats such a configuration: it must be steered to a patterniha
# core that has the feature, never to a core that cannot run it, and must say
# what is missing instead of failing generically. Cores here are stand-ins
# that behave as the real published binaries were measured to behave.
. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"
mkdir -p "$RIG/geo"

# Official-like core: refuses a merge mask exactly as 26.11.9 does.
cat > "$RIG/core/xray" <<'SH'
#!/bin/sh
if grep -q '"merge"' "$4" 2>/dev/null; then
	echo 'infra/conf: failed to build mask with type merge > infra/conf: unknown config id: merge' >&2
	exit 1
fi
exit 0
SH
# Patterniha-like core: accepts it.
cat > "$RIG/core/xray-patterniha" <<'SH'
#!/bin/sh
exit 0
SH
chmod +x "$RIG/core/xray" "$RIG/core/xray-patterniha"

rig_set core_dir "$RIG/core"
xray_preferred() { echo "$RIG/core/xray"; }
xray_by_version() { echo "$RIG/core/xray"; }
geo_dir() { echo "$RIG/geo"; }
PATTERNIHA_VERSION=26.11.20
core_version_cached() {
	case "$1" in *xray-patterniha) echo "$PATTERNIHA_VERSION" ;; *) echo 26.11.9 ;; esac
}
WARNED=''
warn() { WARNED="$*"; }
say_message() { :; }

cfg="$ZGZ_RUN/merge.json"
merge='{"outbounds":[{"protocol":"vless","streamSettings":{"network":"ws","security":"tls","finalmask":{"tcp":[{"type":"merge","settings":{"times":100,"delayMs":30,"maxBytes":16384}}]}}}]}'
plain='{"outbounds":[{"protocol":"freedom","streamSettings":{"network":"raw"}}]}'

printf '%s' "$plain" > "$cfg"
check "$(find_xray "$cfg")" "$RIG/core/xray" 'a configuration without a merge mask still uses the official core'

printf '%s' "$merge" > "$cfg"
check "$(find_xray "$cfg")" "$RIG/core/xray-patterniha" 'a merge mask selects the patterniha core that supports it'

# The official core really does refuse it, so the selection above is not a
# coincidence of the pool order: with patterniha absent nothing may claim it.
rm -f "$RIG/core/xray-patterniha"
WARNED=''
if find_xray "$cfg" >/dev/null 2>&1; then bad 'merge mask accepted with no patterniha core installed'; else ok 'merge mask is refused when no patterniha core is installed'; fi
case "$WARNED" in *'Xray-patterniha 26.10.27'*) ok 'the refusal names the core and minimum version needed' ;; *) bad "refusal did not name the requirement (got [$WARNED])" ;; esac

# 26.10.22 is the newest published patterniha build that predates merge.
printf '#!/bin/sh\nexit 0\n' > "$RIG/core/xray-patterniha"; chmod +x "$RIG/core/xray-patterniha"
PATTERNIHA_VERSION=26.10.22
WARNED=''
if find_xray "$cfg" >/dev/null 2>&1; then bad 'patterniha 26.10.22 accepted for a merge mask'; else ok 'patterniha older than 26.10.27 is not used for a merge mask'; fi
PATTERNIHA_VERSION=26.10.27
check "$(find_xray "$cfg")" "$RIG/core/xray-patterniha" 'patterniha 26.10.27 is the first accepted version'

# The merge floor is the lowest in the chain: a later, higher requirement
# in the same configuration must still win.
raised='{"outbounds":[{"protocol":"vless","streamSettings":{"network":"raw","finalmask":{"tcp":[{"type":"merge","settings":{}}]},"sockopt":{"dialMode":"ttl4.1,10"}}}]}'
printf '%s' "$raised" > "$cfg"
PATTERNIHA_VERSION=26.10.27
if find_xray "$cfg" >/dev/null 2>&1; then bad 'merge + ttl dial mode ran on a core older than 26.11.30'; else ok 'a higher requirement in the same configuration still raises the floor'; fi
PATTERNIHA_VERSION=26.11.30
check "$(find_xray "$cfg")" "$RIG/core/xray-patterniha" 'the raised floor is satisfied by 26.11.30'
rig_report
