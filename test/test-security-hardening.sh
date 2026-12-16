#!/bin/sh
#
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# Regression tests for the 2026-12-16 hardening pass (AUDIT-REPORT.md
# ZGZ-001..ZGZ-005). Static assertions guard security-sensitive flags and
# paths; shim-based cases exercise URL parsing, redirect handling, UCI option
# loading and temporary-file behavior without requiring a router.
#
#   sh test/test-security-hardening.sh

. "$(dirname "$0")/rig.sh"

rig_setup

NODES="$RIG/lib/zgz-nodes"
# rig_setup copies zgz-* only; the RPC backends live beside them.
CLIENTS="$RIG_SRC/package/zirgozar/files/luci.zirgozar_clients"

# --- ZGZ-001: subscription fetch is HTTP(S) only -------------------------
# sub_curl must carry --proto '=http,https' and --proto-redir so a
# subscription URL cannot become a file:// read or redirect elsewhere.
if grep -q -- "--proto '=http,https'" "$NODES" && grep -q -- "--proto-redir '=http,https'" "$NODES"; then
	ok "subscription fetch restricts curl to http,https (no file:// or other protocols)"
else
	bad "subscription fetch restricts curl to http,https (no file:// or other protocols)"
fi

# The restriction must be inside sub_curl, not somewhere unrelated.
if awk '/^sub_curl\(\)/,/^}/' "$NODES" | grep -q -- "--proto '=http,https'"; then
	ok "the protocol restriction is inside sub_curl"
else
	bad "the protocol restriction is inside sub_curl"
fi

# --- ZGZ-002: subscription URL is redacted before it reaches the log -----
# The fetch log line must use sub_url_for_log, and that helper must
# strip path, query and fragment, keeping only scheme and host.
if grep -q 'sub_url_for_log "$url"' "$NODES"; then
	ok "the subscription fetch log line redacts the URL"
else
	bad "the subscription fetch log line redacts the URL"
fi

if awk '/^sub_url_for_log\(\)/,/^}/' "$NODES" | grep -q '\[redacted\]'; then
	ok "the redaction helper replaces the complete URL, including host and fragment"
else
	bad "the redaction helper replaces the complete URL, including host and fragment"
fi

# No remaining full-URL subscription log line, including the fallback mirror.
if grep -q "reading \$url" "$NODES" || grep -q 'read from \$_try' "$NODES"; then
	bad "no subscription log line prints the full URL"
else
	ok "no subscription log line prints the full URL"
fi

# Behaviour of the helper itself. zgz-nodes sources /lib/functions.sh,
# which only exists on a router, so the helper is extracted verbatim
# from the shipped file and run on its own.
_helper="$(awk '/^sub_url_for_log\(\)/,/^}/' "$NODES")"
_redacted="$(sh -c "$_helper; sub_url_for_log 'https://user:pass@example.com:8443/sub/abc?token=SECRET#label'")"
check "$_redacted" "https://[redacted]" "redaction hides credentials, host, path, query and fragment"

_redacted2="$(sh -c "$_helper; sub_url_for_log 'http://example.com/list.txt'")"
check "$_redacted2" "http://[redacted]" "redaction of a plain URL hides its host and path"
_redacted3="$(sh -c "$_helper; sub_url_for_log 'file:///etc/passwd?secret=value'")"
check "$_redacted3" "[redacted non-HTTP URL]" "redaction never prints a non-HTTP URL payload"

# --- ZGZ-003: private-destination policy ---------------------------------
# Extract the production functions verbatim. The resolver stub models
# several DNS outcomes without network access; the production helper still
# performs the parsing and range checks under test.
_url_helpers="$(awk '/^sub_public_ipv4\(\)/ {capture=1} capture && /^sub_url_for_log\(\)/ {exit} capture {print}' "$NODES")"
if [ -n "$_url_helpers" ]; then
	printf '%s\n' "$_url_helpers" > "$RIG/url-helpers.sh"
	. "$RIG/url-helpers.sh"
	resolve_direct_all() {
		case "$1" in
			public.example) printf '%s\n' '93.184.216.34' '2606:2800:220:1:248:1893:25c8:1946' ;;
			other.example) printf '%s\n' '1.1.1.1' ;;
			private.example) printf '%s\n' '192.168.1.9' ;;
			mixed.example) printf '%s\n' '93.184.216.34' '169.254.169.254' ;;
			localhost.example) printf '%s\n' '127.0.0.1' ;;
			unresolved.example) return 1 ;;
			*) return 1 ;;
		esac
	}
	if sub_url_is_public 'https://public.example:8443/path?token=secret'; then ok 'public HTTP(S) host resolves to public IPv4 and IPv6'; else bad 'public HTTP(S) host resolves to public IPv4 and IPv6'; fi
	if sub_url_is_public 'https://93.184.216.34/sub'; then ok 'public IPv4 literal is accepted'; else bad 'public IPv4 literal is accepted'; fi
	if sub_url_is_public 'https://[2606:2800:220:1:248:1893:25c8:1946]/sub'; then ok 'public IPv6 literal is accepted'; else bad 'public IPv6 literal is accepted'; fi
	if sub_url_is_public 'http://127.0.0.1/config'; then bad 'loopback IPv4 literal is rejected'; else ok 'loopback IPv4 literal is rejected'; fi
	if sub_url_is_public 'http://10.0.0.1/config'; then bad 'RFC1918 IPv4 literal is rejected'; else ok 'RFC1918 IPv4 literal is rejected'; fi
	if sub_url_is_public 'http://169.254.169.254/latest/meta-data'; then bad 'link-local metadata IPv4 literal is rejected'; else ok 'link-local metadata IPv4 literal is rejected'; fi
	if sub_url_is_public 'http://0177.0.0.1/'; then bad 'octal-looking IPv4 is rejected'; else ok 'octal-looking IPv4 is rejected'; fi
	if sub_url_is_public 'http://2130706433/'; then bad 'integer-encoded IPv4 is rejected'; else ok 'integer-encoded IPv4 is rejected'; fi
	if sub_url_is_public 'http://[::1]/'; then bad 'IPv6 loopback is rejected'; else ok 'IPv6 loopback is rejected'; fi
	if sub_url_is_public 'http://[fc00::1]/'; then bad 'IPv6 unique-local is rejected'; else ok 'IPv6 unique-local is rejected'; fi
	if sub_url_is_public 'http://[fe80::1]/'; then bad 'IPv6 link-local is rejected'; else ok 'IPv6 link-local is rejected'; fi
	if sub_url_is_public 'http://[2001:db8::1]/'; then bad 'IPv6 documentation range is rejected'; else ok 'IPv6 documentation range is rejected'; fi
	if sub_url_is_public 'https://mixed.example/sub'; then bad 'a hostname with any private answer is rejected'; else ok 'a hostname with any private answer is rejected'; fi
	if sub_url_is_public 'https://localhost.example/sub'; then bad 'a hostname resolving to loopback is rejected'; else ok 'a hostname resolving to loopback is rejected'; fi
	if sub_url_is_public 'https://unresolved.example/sub'; then bad 'an unresolved hostname is rejected by default'; else ok 'an unresolved hostname is rejected by default'; fi
	if sub_url_is_public 'https://service.local/sub'; then bad 'mDNS/local names are rejected'; else ok 'mDNS/local names are rejected'; fi
	if sub_url_is_public 'file:///etc/passwd'; then bad 'non-HTTP protocols are rejected by URL policy'; else ok 'non-HTTP protocols are rejected by URL policy'; fi
	if sub_url_is_public 'https://user:pass@public.example/sub'; then ok 'userinfo does not change destination validation'; else bad 'userinfo does not change destination validation'; fi
else
	bad 'subscription URL public-destination validator exists'
fi

# The fetch path calls the validator, loads URLs from a private curl
# config file rather than argv, manually validates redirects and pins the
# validated DNS result on direct/plain and ordinary SOCKS5 paths. SOCKS-side
# DNS is reserved for an explicitly opted-in private or unresolved origin.
if awk '/^sub_curl\(\)/,/^}/' "$NODES" | grep -q 'sub_url_is_public'; then ok 'sub_curl calls the destination validator'; else bad 'sub_curl calls the destination validator'; fi
if awk '/^sub_curl\(\)/,/^}/' "$NODES" | grep -q -- '--config "\$_sc_config_file"'; then ok 'curl receives the secret URL only through a private config file'; else bad 'curl receives the secret URL only through a private config file'; fi
if awk '/^sub_curl\(\)/,/^}/' "$NODES" | grep -q 'sub_url_resolve_redirect'; then ok 'redirects are followed manually through the validator'; else bad 'redirects are followed manually through the validator'; fi
if awk '/^sub_curl\(\)/,/^}/' "$NODES" | grep -q -- '--resolve "\$SUB_URL_HOST'; then ok 'validated DNS answers are pinned with curl --resolve'; else bad 'validated DNS answers are pinned with curl --resolve'; fi
if awk '/^sub_curl\(\)/,/^}/' "$NODES" | grep -q 'socks5://127.0.0.1:' &&
   awk '/^sub_curl\(\)/,/^}/' "$NODES" | grep -q 'socks5h://127.0.0.1:' &&
   awk '/^sub_curl\(\)/,/^}/' "$NODES" | grep -q '_sc_proxy_remote_dns'; then
	ok 'proxy-side DNS is limited to the explicitly opted-in private/unresolved path'
else
	bad 'proxy-side DNS is limited to the explicitly opted-in private/unresolved path'
fi
if grep -q "option subscription_allow_private_url '0'" "$RIG_SRC/package/zirgozar/files/zirgozar.config"; then ok 'private feed compatibility has an explicit opt-in defaulting off'; else bad 'private feed compatibility has an explicit opt-in defaulting off'; fi

# Exercise the real fetch_sources/fetch_one callbacks with the OpenWrt config
# helper shim: this verifies the global UCI section is loaded before each
# subscription reads its per-section and global private-feed flags.
{
	sed -n '/^fetch_one() {/,/^}/p' "$NODES"
	sed -n '/^fetch_sources() {/,/^}/p' "$NODES"
} > "$RIG/subscription-fetch-functions.sh"
. "$RIG_SRC/test/functions-stub.sh"
. "$RIG/subscription-fetch-functions.sh"
ZGZ_TEST_SECTIONS="$RIG/subscription-sections"
SUBS_DIR="$RIG/subs"
export ZGZ_TEST_SECTIONS SUBS_DIR
CONFIG_LOADS=''
config_load() { CONFIG_LOADS="${CONFIG_LOADS}${CONFIG_LOADS:+,}$1"; }
cfg() { [ "$1" = sources ] && printf 'both\n'; }
status_all() { return 0; }
subscription_opt_case() {
	_global="$1"; _per="$2"; _expected="$3"; _label="$4"
	printf 'config\tconfig\nconfig\t.subscription_allow_private_url\t%s\nsource1\tsubscription\nsource1\t.allow_private_url\t%s\n' \
		"$_global" "$_per" > "$ZGZ_TEST_SECTIONS"
	CONFIG_LOADS=''
	SUB_ALLOW_PRIVATE=''
	fetch_sources all || { bad "$_label (fetch_sources failed)"; return; }
	check "$CONFIG_LOADS" zirgozar 'fetch_sources loads the subscription UCI package before callbacks'
	check "$SUB_ALLOW_PRIVATE" "$_expected" "$_label"
}
subscription_opt_case 1 0 1 'global UCI opt-in reaches fetch_one'
subscription_opt_case 0 1 1 'per-subscription UCI opt-in reaches fetch_one'
subscription_opt_case 0 0 0 'private feeds remain disabled when both UCI flags are off'

# Exercise the actual fetch function with a deterministic curl stub. This
# verifies redirect handling and that neither the private URL nor cookie is
# present in curl's process arguments. The stub reads config files exactly
# where curl would; it never opens a network connection.
if [ -n "$_url_helpers" ]; then
	cfg() { [ "$1" = node_socks_port ] && printf '1080\n'; }
	log() { printf '%s\n' "$*" >> "$RIG/test-log"; }
	CURL_ARGV="$RIG/curl-argv"
	CURL_CONFIGS="$RIG/curl-configs"
	CURL_CALLS="$RIG/curl-calls"
	export CURL_ARGV CURL_CONFIGS CURL_CALLS
	cat > "$RIG/bin/curl" <<'CURL'
#!/bin/sh
{
	printf '%s\n' '---'
	printf '<%s>\n' "$@"
} >> "$CURL_ARGV"
_hdr=''; _out=''; _cfg=''
while [ "$#" -gt 0 ]; do
	case "$1" in
		-D) _hdr="$2"; shift 2 ;;
		-o) _out="$2"; shift 2 ;;
		--config) _cfg="$2"; shift 2 ;;
		*) shift ;;
	esac
done
[ -n "$_cfg" ] && cat "$_cfg" >> "$CURL_CONFIGS"
printf '\n---CONFIG-END---\n' >> "$CURL_CONFIGS"
_url="$(sed -n 's/^url = "\(.*\)"$/\1/p' "$_cfg")"
_calls=0; [ ! -f "$CURL_CALLS" ] || _calls="$(cat "$CURL_CALLS")"
_calls=$((_calls + 1)); printf '%s\n' "$_calls" > "$CURL_CALLS"
case "$CURL_SCENARIO:$_url" in
	same-origin:*\/start*|cross-public:*\/start*|cross-private:*\/start*)
		case "$CURL_SCENARIO" in
			same-origin) _location='/final' ;;
			cross-public) _location='https://other.example/final' ;;
			cross-private) _location='http://169.254.169.254/latest/meta-data' ;;
		esac
		printf 'HTTP/1.1 302 Found\r\nLocation: %s\r\n\r\n' "$_location" > "$_hdr"
		: > "$_out"
		;;
	*)
		printf 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n' > "$_hdr"
		printf 'ok' > "$_out"
		;;
esac
CURL
	chmod +x "$RIG/bin/curl"
	mkdir -p "$RIG/subs"
	SUBS_DIR="$RIG/subs"
	SUB_HDR="$RIG/subs/final.hdr"
	# These globals are consumed by the sourced production sub_curl function.
	# shellcheck disable=SC2034
	SUB_UA='test-agent'
	# shellcheck disable=SC2034
	SUB_COOKIE='sid=COOKIESECRET'
	# shellcheck disable=SC2034
	SUB_HWID=0
	SUB_ALLOW_PRIVATE=0
	: > "$CURL_ARGV"; : > "$CURL_CONFIGS"; : > "$CURL_CALLS"
	CURL_SCENARIO=same-origin; export CURL_SCENARIO
	if sub_curl 'https://user:pass@public.example/start?token=TOPSECRET' "$RIG/subs/body" 3 12 0 plain; then
		ok 'a same-origin relative redirect completes successfully'
	else bad 'a same-origin relative redirect completes successfully'; fi
	check "$(cat "$CURL_CALLS")" 2 'same-origin redirect is followed within the bounded manual loop'
	if grep -q 'Cookie: sid=COOKIESECRET' "$CURL_CONFIGS" && ! grep -q 'COOKIESECRET\|TOPSECRET\|user:pass' "$CURL_ARGV"; then
		ok 'URL credentials and cookie stay out of curl argv while cookie remains in protected config'
	else bad 'URL credentials and cookie stay out of curl argv while cookie remains in protected config'; fi
	check "$(cat "$RIG/subs/body")" ok 'the final response body is saved'
	check "$(awk '$1 == "HTTP/1.1" { code=$2 } END { print code }' "$SUB_HDR")" 200 'final response headers replace redirect headers'

	# Public names through the tunnel must use local SOCKS5 resolution with
	# the exact address set that passed validation, not SOCKS5H re-resolution.
	: > "$CURL_CONFIGS"; : > "$CURL_CALLS"; : > "$CURL_ARGV"
	CURL_SCENARIO=proxy-public; export CURL_SCENARIO
	# A global private-feed opt-in must not disable public-host pinning.
	SUB_ALLOW_PRIVATE=1
	if sub_curl 'https://public.example/proxy' "$RIG/subs/body" 3 12 0 proxy; then ok 'a public feed works through the SOCKS proxy'; else bad 'a public feed works through the SOCKS proxy'; fi
	if grep -Fq '<socks5://127.0.0.1:1080>' "$CURL_ARGV" &&
	   grep -Fq '<--resolve>' "$CURL_ARGV" &&
	   grep -Fq '<public.example:443:93.184.216.34,[2606:2800:220:1:248:1893:25c8:1946]>' "$CURL_ARGV" &&
	   ! grep -Fq '<socks5h://' "$CURL_ARGV"; then
		ok 'SOCKS5 proxy connects to the validated public IPs without proxy-side DNS'
	else
		bad 'SOCKS5 proxy connects to the validated public IPs without proxy-side DNS'
	fi

	# IPv6 literals are already their own destination, so they must not be
	# passed to --resolve using its host:port:address syntax.
	: > "$CURL_CONFIGS"; : > "$CURL_CALLS"; : > "$CURL_ARGV"
	CURL_SCENARIO=ipv6-literal; export CURL_SCENARIO
	if sub_curl 'https://[2606:2800:220:1:248:1893:25c8:1946]/literal' "$RIG/subs/body" 3 12 0 plain; then
		ok 'public IPv6 literal fetches without --resolve'
	else bad 'public IPv6 literal fetches without --resolve'; fi
	if ! grep -Fq '<--resolve>' "$CURL_ARGV"; then
		ok 'literal IPv6 is not misparsed as a DNS --resolve entry'
	else bad 'literal IPv6 is not misparsed as a DNS --resolve entry'; fi

	# SOCKS-side resolution remains available only for a private/unresolved
	# feed whose operator explicitly enabled the private-feed exception.
	: > "$CURL_CONFIGS"; : > "$CURL_CALLS"; : > "$CURL_ARGV"
	SUB_ALLOW_PRIVATE=1
	if sub_curl 'https://private.example/proxy' "$RIG/subs/body" 3 12 0 proxy; then ok 'an explicitly opted-in private feed works through the proxy'; else bad 'an explicitly opted-in private feed works through the proxy'; fi
	if grep -Fq '<socks5h://127.0.0.1:1080>' "$CURL_ARGV" && ! grep -Fq '<--resolve>' "$CURL_ARGV"; then
		ok 'remote proxy DNS is retained only for the explicitly allowed private feed'
	else
		bad 'remote proxy DNS is retained only for the explicitly allowed private feed'
	fi
	: > "$CURL_CONFIGS"; : > "$CURL_CALLS"; : > "$CURL_ARGV"
	if sub_curl 'https://unresolved.example/proxy' "$RIG/subs/body" 3 12 0 proxy; then ok 'an explicitly opted-in unresolved feed can use the tunnel resolver'; else bad 'an explicitly opted-in unresolved feed can use the tunnel resolver'; fi
	if grep -Fq '<socks5h://127.0.0.1:1080>' "$CURL_ARGV"; then
		ok 'unresolved hostnames use proxy DNS only after the explicit private-feed opt-in'
	else
		bad 'unresolved hostnames use proxy DNS only after the explicit private-feed opt-in'
	fi
	SUB_ALLOW_PRIVATE=0

	: > "$CURL_CONFIGS"; : > "$CURL_CALLS"; : > "$CURL_ARGV"
	CURL_SCENARIO=cross-public; export CURL_SCENARIO
	if sub_curl 'https://public.example/start' "$RIG/subs/body" 3 12 0 plain; then ok 'a public cross-origin redirect is followed'; else bad 'a public cross-origin redirect is followed'; fi
	_second_cfg="$(awk 'BEGIN { n=0 } /---CONFIG-END---/ { n++; next } n == 1 { print }' "$CURL_CONFIGS")"
	if [ "$(cat "$CURL_CALLS")" = 2 ] && ! printf '%s\n' "$_second_cfg" | grep -q 'Cookie: sid=COOKIESECRET'; then
		ok 'subscription cookie is not forwarded to a different origin'
	else bad 'subscription cookie is not forwarded to a different origin'; fi

	: > "$CURL_CONFIGS"; : > "$CURL_CALLS"; : > "$CURL_ARGV"
	CURL_SCENARIO=cross-private; export CURL_SCENARIO
	if sub_curl 'https://public.example/start' "$RIG/subs/body" 3 12 0 plain; then bad 'a public feed cannot redirect to a private metadata address'; else ok 'a public feed cannot redirect to a private metadata address'; fi
	check "$(cat "$CURL_CALLS")" 1 'private redirect is blocked before a second network request'

	# The explicit compatibility escape hatch allows the configured private
	# feed itself, but not its redirect to a different private authority.
	: > "$CURL_CONFIGS"; : > "$CURL_CALLS"; : > "$CURL_ARGV"
	CURL_SCENARIO=cross-private; export CURL_SCENARIO
	SUB_ALLOW_PRIVATE=1
	if sub_curl 'http://127.0.0.1/start' "$RIG/subs/body" 3 12 0 plain; then bad 'private-feed override does not permit redirecting to another private host'; else ok 'private-feed override does not permit redirecting to another private host'; fi
	check "$(cat "$CURL_CALLS")" 1 'private cross-origin redirect is blocked even when initial private feed is allowed'
	SUB_ALLOW_PRIVATE=0
else
	bad 'fetch path regression tests have the production URL helper functions'
fi

# --- ZGZ-004: no predictable /tmp file in the clients RPC ---------------
# TMP_IP6 must stay inside the mktemp directory ($TMP/ip6); the old
# /tmp/cm_ip6_<pid>.txt assignment must not come back.
if grep -q '/tmp/cm_ip6_' "$CLIENTS"; then
	bad "the clients RPC has no predictable /tmp/cm_ip6_<pid> path"
else
	ok "the clients RPC has no predictable /tmp/cm_ip6_<pid> path"
fi

if grep -q 'TMP_IP6="$TMP/ip6"' "$CLIENTS"; then
	ok "TMP_IP6 lives inside the mktemp directory"
else
	bad "TMP_IP6 lives inside the mktemp directory"
fi

# --- ZGZ-005: backup restore member names and types ----------------------
# The restore path checks the single-name listing plus captured diagnostics,
# so whitespace cannot hide a bad path and a tar-normalized traversal cannot
# turn into an allowlisted path; non-file types are rejected before extraction.
if grep -q 'tar -t${_z}f' "$RIG/lib/zgz-router" &&
   grep -q 'tar -tv${_z}f' "$RIG/lib/zgz-router" &&
   grep -q '2>&1)' "$RIG/lib/zgz-router" &&
   grep -q 'Listing diagnostics were captured' "$RIG/lib/zgz-router" &&
   grep -q '_bad_types' "$RIG/lib/zgz-router"; then
	ok "backup restore validates member paths, tar diagnostics, and entry types before extraction"
else
	bad "backup restore validates member paths, tar diagnostics, and entry types before extraction"
fi

rig_report
