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

for f in gt-rotate-agent.sh gt-rotate-watchdog.sh gt-rotate-local-rr.sh gt-provision.sh zirgozar-gt-rotate.init; do
	[ -r "$SRC_DIR/$f" ] || die "missing $SRC_DIR/$f"
done
# The provisioning worker deploys these two control-plane files through the
# GitHub Contents API; the source tree keeps them at their canonical paths.
PROVISION_SRC=/usr/share/zirgozar/gt-provision
WF_SRC="$SRC_DIR/../../../.github/workflows/gt-rotate-dispatch.yml"
[ -r "$WF_SRC" ] || WF_SRC="$SRC_DIR/gt-rotate-dispatch.yml"
ROT_SRC="$SRC_DIR/gh-account-rotator.mjs"
[ -r "$WF_SRC" ] || WF_SRC=''
[ -r "$ROT_SRC" ] || ROT_SRC=''
[ -x /sbin/procd ] || die 'procd not found: this service is for OpenWrt'

copy_file() { # copy_file <mode> <source> <destination>
	_mode="$1"
	_src="$2"
	_dst="$3"
	_tmp="${_dst}.tmp.$$"
	mkdir -p "$(dirname "$_dst")" || die "cannot create the directory for $_dst"
	rm -f "$_tmp" 2>/dev/null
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
copy_file 0755 "$SRC_DIR/gt-provision.sh" "$BIN_DIR/gt-provision.sh"
copy_file 0755 "$SRC_DIR/zirgozar-gt-rotate.init" "$INIT"
if [ -n "$WF_SRC" ] && [ -n "$ROT_SRC" ]; then
	copy_file 0644 "$WF_SRC" "$PROVISION_SRC/gt-rotate-dispatch.yml"
	copy_file 0644 "$ROT_SRC" "$PROVISION_SRC/gh-account-rotator.mjs"
else
	log 'warning: control-plane sources not found beside the installer; automatic provisioning needs them in /usr/share/zirgozar/gt-provision'
fi

log 'preparing state and token directories'
mkdir -p "$STATE_DIR/sessions" "$TOKEN_DIR"
chmod 0700 "$STATE_DIR" "$TOKEN_DIR"

if [ ! -s "$STATE_DIR/accounts.list" ]; then
	printf '%s\n' \
		'# Optional per-account tuning for the offline round-robin ring.' \
		'# The ring itself is built from the token files in the token directory;' \
		'# an entry here only overrides the limits for a label that has a token.' \
		'# <label> <min_gap_s> <cooldown_s> <max_per_hour> <max_per_day> <jitter_s>' \
		'# defaults: 300 900 8 60 90' >"$STATE_DIR/accounts.list"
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
set_default rotation.auto_provision 0
set_default rotation.provision_repo gh-tunnel
set_default rotation.provision_branch ''
set_default rotation.provision_enable_rotation 1
set_default rotation.provision_verify_run 1
set_default rotation.oauth_provider github_app_device_flow
set_default rotation.github_app_client_id ''
set_default rotation.oauth_client_id ''
set_default rotation.github_paths_json ''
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
if [ -n "$CONTROL_URL" ]; then
	uci set "zirgozar_gt_rotate.rotation.control_url=$CONTROL_URL"
fi
uci commit zirgozar_gt_rotate

log 'enabling and starting the service'
"$INIT" enable
"$INIT" restart

cat >&2 <<'EOF'

Installed. Next steps:
  1. Put one token per account on the router (never in the control plane):
       umask 077; printf '%s' '<token>' > /etc/zirgozar/gt-tokens/gt-alpha
     The file name must equal the account label used by the control plane.
  2. Point the service at the control plane:
       uci set zirgozar_gt_rotate.rotation.control_url='http://<host>:3000'
       uci set zirgozar_gt_rotate.rotation.agent_key='<shared secret>'
       uci commit zirgozar_gt_rotate && /etc/init.d/zirgozar-gt-rotate restart
  3. Watch it:
       logread -f -e gt-rotate
       sh /usr/libexec/zirgozar/gt-rotate-agent.sh status
       sh /usr/libexec/zirgozar/gt-rotate-local-rr.sh status
EOF
