#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# install-gt-rotate.sh - install or upgrade the multi-account rotation service
# on OpenWrt. Run as root on the router:
#
#   sh install-gt-rotate.sh [source-dir] [control-plane-url]
#
# Installed layout:
#   /etc/init.d/zirgozar-gt-rotate          procd service (agent + watchdog)
#   /usr/libexec/zirgozar/gt-rotate-agent.sh
#   /usr/libexec/zirgozar/gt-rotate-watchdog.sh
#   /usr/libexec/zirgozar/gt-rotate-local-rr.sh
#   /etc/config/zirgozar_gt_rotate          UCI config (existing values kept)
#   /etc/zirgozar/gt-tokens/<label>         per-account token, mode 0600
#   /etc/zirgozar/gt/                       session symlink + local RR journal
#
# Idempotent, BusyBox ash compatible.
set -eu

SRC_DIR="${1:-$(dirname "$0")}"
CONTROL_URL="${2:-${GT_CONTROL_URL:-}}"

BIN_DIR=/usr/libexec/zirgozar
INIT=/etc/init.d/zirgozar-gt-rotate
TOKEN_DIR=/etc/zirgozar/gt-tokens
STATE_DIR=/etc/zirgozar/gt

log() { printf '%s: %s\n' 'gt-rotate-install' "$*" >&2; }
die() {
	log "ERROR: $*"
	exit 1
}

[ "$(id -u)" = '0' ] || die 'must be run as root'

for f in gt-rotate-agent.sh gt-rotate-watchdog.sh gt-rotate-local-rr.sh zirgozar-gt-rotate.init; do
	[ -r "$SRC_DIR/$f" ] || die "missing $SRC_DIR/$f"
done
[ -x /sbin/procd ] || die 'procd not found: this service is for OpenWrt'

# --- Automatic OpenWrt dependencies -----------------------------------------
# Run as root on the router, this installer used to copy files and hope the
# packages were already there. It now installs what is missing itself (opkg
# or apk), one package at a time so one unavailable feed entry cannot take
# the rest down, and refuses to claim success when a *required* package is
# still missing. Set GT_SKIP_DEPS=1 to only copy files (offline installs
# where the package set is provisioned by the image).
#
# The split is the canonical contract shared with zgz-deps
# (gt_required()/gt_wanted()) and luci.zirgozar (GT_DEPS_REQUIRED /
# GT_DEPS_RECOMMENDED): required ∪ recommended is the full set every
# tool tries to install, required members are hard prerequisites, and
# recommended failures only warn. A drift test in
# rotate-hardening.test.mjs keeps the copies equal.
GT_REQUIRED_DEPS="curl ca-bundle jshn"
GT_RECOMMENDED_DEPS="ucode ucode-mod-digest flock"

gt_pkg_manager() {
	if command -v apk >/dev/null 2>&1 && [ -d /lib/apk ]; then
		echo apk
	elif command -v opkg >/dev/null 2>&1; then
		echo opkg
	else
		echo none
	fi
	return 0
}

gt_pkg_installed() {
	case "$(gt_pkg_manager)" in
		apk) apk info -e "$1" 2>/dev/null | grep -q . ;;
		opkg) opkg list-installed "$1" 2>/dev/null | grep -q . ;;
		*) return 1 ;;
	esac
	return $?
}

ensure_gt_deps() {
	if [ "${GT_SKIP_DEPS:-0}" = '1' ]; then
		log 'GT_SKIP_DEPS=1: skipping automatic dependency installation'
		return 0
	fi
	_mgr="$(gt_pkg_manager)"
	_missing=""
	for _p in $GT_REQUIRED_DEPS $GT_RECOMMENDED_DEPS; do
		gt_pkg_installed "$_p" || _missing="$_missing $_p"
	done
	if [ -z "$_missing" ]; then
		log 'all GitHub Tunnel dependencies are already installed'
		return 0
	fi
	[ "$_mgr" != 'none' ] || die "missing packages:$_missing and this router has neither opkg nor apk"
	log "installing missing GitHub Tunnel dependencies:$_missing"
	# Unlike zgz-deps this installer keeps going after a failed refresh: the
	# per-package installs below and the required recheck at the end decide,
	# so a stale or partial index that still serves the required packages is
	# enough, and a dead one is reported by name instead of here.
	case "$_mgr" in
		apk) apk update >/dev/null 2>&1 || log 'warning: package index refresh failed; trying the existing index' ;;
		opkg) opkg update >/dev/null 2>&1 || log 'warning: package index refresh failed; trying the existing index' ;;
	esac
	_failed=""
	for _p in $_missing; do
		case "$_mgr" in
			apk) apk add "$_p" >/dev/null 2>&1 || _failed="$_failed $_p" ;;
			opkg) opkg install "$_p" >/dev/null 2>&1 || _failed="$_failed $_p" ;;
		esac
	done
	_still=""
	for _p in $GT_REQUIRED_DEPS; do
		gt_pkg_installed "$_p" || _still="$_still $_p"
	done
	[ -z "$_still" ] || die "required GitHub Tunnel dependencies could not be installed:$_still (check the network and feeds, then rerun this installer; GT_SKIP_DEPS=1 installs files only)"
	# Name only what is still missing: $_failed can hold a required package
	# whose install command flaked but which is in fact installed now.
	_still_rec=""
	for _p in $GT_RECOMMENDED_DEPS; do
		gt_pkg_installed "$_p" || _still_rec="$_still_rec $_p"
	done
	[ -z "$_still_rec" ] || log "warning: recommended dependencies could not be installed:$_still_rec"
	log 'GitHub Tunnel dependencies ready'
	return 0
}

ensure_gt_deps

copy_file() { # copy_file <mode> <source> <destination>
	_mode="$1"
	_src="$2"
	_dst="$3"
	mkdir -p "$(dirname "$_dst")" || die "cannot create the directory for $_dst"
	_tmp="$(mktemp "${_dst}.XXXXXX")" || die "cannot prepare $_dst"
	if ! cp "$_src" "$_tmp" 2>/dev/null; then
		rm -f "$_tmp" 2>/dev/null
		die "cannot copy $_src"
	fi
	chmod "$_mode" "$_tmp" || { rm -f "$_tmp"; die "cannot set the mode of $_dst"; }
	if ! mv -f "$_tmp" "$_dst" 2>/dev/null; then
		rm -f "$_tmp" 2>/dev/null
		die "cannot install $_dst"
	fi
}

log "installing scripts into $BIN_DIR"
copy_file 0755 "$SRC_DIR/gt-rotate-agent.sh" "$BIN_DIR/gt-rotate-agent.sh"
copy_file 0755 "$SRC_DIR/gt-rotate-watchdog.sh" "$BIN_DIR/gt-rotate-watchdog.sh"
copy_file 0755 "$SRC_DIR/gt-rotate-local-rr.sh" "$BIN_DIR/gt-rotate-local-rr.sh"
copy_file 0755 "$SRC_DIR/zirgozar-gt-rotate.init" "$INIT"
if [ -r "$SRC_DIR/zirgozar-gt-provision.init" ]; then
	copy_file 0755 "$SRC_DIR/zirgozar-gt-provision.init" /etc/init.d/zirgozar-gt-provision
fi
if [ -n "${GT_CRYPTO_BIN:-}" ] && [ -x "$GT_CRYPTO_BIN" ]; then
	copy_file 0755 "$GT_CRYPTO_BIN" "$BIN_DIR/zgz-gt-crypto"
else
	[ -x "$BIN_DIR/zgz-gt-crypto" ] || log 'GitHub App helper is not installed; install the main Zirgozar package or provide GT_CRYPTO_BIN'
fi
if [ -n "${GT_BRAIN_BIN:-}" ] && [ -x "$GT_BRAIN_BIN" ]; then
	copy_file 0755 "$GT_BRAIN_BIN" "$BIN_DIR/zgz-brain"
	log 'local Rust brain installed (optional; the shell fallback plan is used without it)'
else
	[ -x "$BIN_DIR/zgz-brain" ] || log 'optional Rust brain (zgz-brain) is not installed; the shell fallback plan will be used'
fi
if [ -r "$SRC_DIR/gh-account-rotator.mjs" ]; then
	copy_file 0644 "$SRC_DIR/gh-account-rotator.mjs" /usr/share/zirgozar/github-tunnel/gh-account-rotator.mjs
fi
_workflow="${GT_WORKFLOW_SOURCE:-$SRC_DIR/../../../.github/workflows/gt-rotate-dispatch.yml}"
if [ -r "$_workflow" ]; then
	copy_file 0644 "$_workflow" /usr/share/zirgozar/github-tunnel/gt-rotate-dispatch.yml
else
	log 'managed workflow not found; provide GT_WORKFLOW_SOURCE for standalone GitHub App provisioning'
fi

private_dir() {
	_pd_path="$1"; _pd_rest="${_pd_path#/}"; _pd_current=''
	while [ -n "$_pd_rest" ]; do
		case "$_pd_rest" in */*) _pd_part="${_pd_rest%%/*}"; _pd_rest="${_pd_rest#*/}" ;; *) _pd_part="$_pd_rest"; _pd_rest='' ;; esac
		_pd_current="$_pd_current/$_pd_part"
		[ ! -L "$_pd_current" ] || die "refusing symlink in $_pd_path"
		if [ ! -e "$_pd_current" ]; then mkdir -m 700 "$_pd_current" || die "cannot create $_pd_current"; fi
		[ -d "$_pd_current" ] || die "$_pd_current is not a directory"
		_pd_meta="$(ls -ldn "$_pd_current")" || die "cannot inspect $_pd_current"
		_pd_mode="$(printf '%s' "$_pd_meta" | awk '{ print $1 }')"
		_pd_owner="$(printf '%s' "$_pd_meta" | awk '{ print $3 }')"
		case "$_pd_mode" in ?????w*|????????w*)
			if [ -z "$_pd_rest" ]; then die "$_pd_current is writable by another user"; fi
			case "$_pd_mode" in ?????????[tT]*) ;; *) die "$_pd_current is writable without sticky protection" ;; esac ;;
		esac
		if [ -z "$_pd_rest" ]; then
			[ "$_pd_owner" = "$(id -u)" ] || die "$_pd_current belongs to another user"
			chmod 0700 "$_pd_current" || die "cannot secure $_pd_current"
		fi
	done
}
log 'preparing state and token directories'
private_dir "$STATE_DIR"
private_dir "$STATE_DIR/sessions"
private_dir "$TOKEN_DIR"

if [ ! -s "$STATE_DIR/accounts.list" ]; then
	printf '%s\n' \
		'# Optional per-account tuning for the offline round-robin ring.' \
		'# The ring itself is built from the token files in the token directory;' \
		'# an entry here only overrides the limits for a label that has a token.' \
		'# <label> <min_gap_s> <cooldown_s> <max_per_hour> <max_per_day> <jitter_s>' \
		'# defaults: 300 900 8 60 900' >"$STATE_DIR/accounts.list"
	chmod 0600 "$STATE_DIR/accounts.list"
	log "wrote $STATE_DIR/accounts.list (comment only; tune limits per token label if needed)"
fi

log 'applying UCI defaults (existing values are never overwritten)'
uci -q get zirgozar_gt_rotate.rotation >/dev/null 2>&1 || uci set zirgozar_gt_rotate.rotation=rotation
uci -q get zirgozar_gt_rotate.watchdog >/dev/null 2>&1 || uci set zirgozar_gt_rotate.watchdog=watchdog

set_default() {
	[ -n "$(uci -q get "zirgozar_gt_rotate.$1" 2>/dev/null)" ] || uci set "zirgozar_gt_rotate.$1=$2"
}
set_default rotation.enabled 1
set_default rotation.label openwrt-router
set_default rotation.lease_ttl 300
set_default rotation.rotate_after 600
set_default rotation.overlap_ms 500
set_default rotation.warm_checks 2
set_default rotation.health_interval 20
set_default rotation.health_fail_limit 2
set_default rotation.switch_cmd '/etc/init.d/zirgozar reload'
set_default rotation.local_fallback 1
set_default rotation.local_rr "$BIN_DIR/gt-rotate-local-rr.sh"
set_default rotation.token_dir "$TOKEN_DIR"
set_default rotation.session_dir "$STATE_DIR"
set_default rotation.state_dir /var/run/zirgozar-gt
set_default rotation.local_port 1080
set_default rotation.tunnel_match xray
set_default watchdog.enabled 1
set_default watchdog.interval 20
set_default watchdog.stale_after 90
set_default watchdog.fail_limit 2
set_default watchdog.adaptive 1
set_default watchdog.interval_min 10
set_default watchdog.interval_max 60
set_default watchdog.high_latency_cs 150
set_default watchdog.grace 8
set_default watchdog.service zirgozar-gt-rotate
set_default rotation.github_client_id ""
set_default rotation.github_auto_provision 0
set_default rotation.github_repo gh-tunnel
set_default rotation.github_private 1
set_default rotation.github_rotate 0
set_default rotation.github_timeout 15
set_default rotation.github_proxy ""
set_default rotation.github_interface ""
if [ -n "$CONTROL_URL" ]; then
	uci set "zirgozar_gt_rotate.rotation.control_url=$CONTROL_URL"
fi
uci commit zirgozar_gt_rotate
chmod 0600 /etc/config/zirgozar_gt_rotate || die 'cannot secure /etc/config/zirgozar_gt_rotate'

log 'enabling and starting the service'
"$INIT" enable
"$INIT" restart
if [ -x /etc/init.d/zirgozar-gt-provision ]; then
	/etc/init.d/zirgozar-gt-provision enable || true
	/etc/init.d/zirgozar-gt-provision start || true
fi

cat >&2 <<'EOF'

Installed. Missing OpenWrt dependencies were installed automatically above
when a package manager was available (GT_SKIP_DEPS=1 skips that step).
Next steps:
  1. Put one token per account on the router (never in the control plane):
       umask 077; printf '%s' '<token>' > /etc/zirgozar/gt-tokens/gt-alpha
     The file name must equal the account label used by the control plane.
  2. Point the service at the control plane:
       uci set zirgozar_gt_rotate.rotation.control_url='https://<host>:3000'
       uci set zirgozar_gt_rotate.rotation.agent_key='<shared secret>'
       uci commit zirgozar_gt_rotate && /etc/init.d/zirgozar-gt-rotate restart
  3. Watch it:
       logread -f -e gt-rotate
       sh /usr/libexec/zirgozar/gt-rotate-agent.sh status
       sh /usr/libexec/zirgozar/gt-rotate-local-rr.sh status
EOF
