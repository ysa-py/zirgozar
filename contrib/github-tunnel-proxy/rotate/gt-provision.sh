#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# gt-provision.sh - router-side GitHub Tunnel repository provisioner.
#
# Runs on OpenWrt (BusyBox ash) and installs the minimal control-plane files
# into the repository owned by one account label:
#
#   GET  /user                                      identify the token owner
#   GET  /repos/<owner>/<repo>                      reuse an existing repository
#   POST /user/repos                                create a private repository
#   GET/PUT /repos/.../contents/<path>              deploy ONLY the two files
#                                                   the workflow needs
#   POST/PATCH /repos/.../actions/variables         optional GT_ROTATE_ENABLED
#   gh secret set GT_TOKENS_JSON                    one-label secret (gh CLI)
#   GET  /repos/.../actions/workflows/<file>        verify the workflow exists
#
# The full Zirgozar tree is never cloned or forked. Existing repositories are
# reused; files that already match are not rewritten; the operation is
# idempotent and safe to retry. The token is sent to curl through -K - (stdin
# config), never on argv, never in a URL and never printed.
#
# Status: <state_dir>/provision/<label>.state, one key=value per line.
# Queue:  <state_dir>/provision/queue/<label> (one empty file per pending job).
#
# Subcommands:
#   worker              process every queued label (bounded), then exit
#   run <label>         provision one label now
#   status <label>      print the last state file
set -u

TAB="$(printf '\t')"
GT_TOKEN_DIR="${GT_TOKEN_DIR:-/etc/zirgozar/gt-tokens}"
GT_STATE_DIR="${GT_STATE_DIR:-/var/run/zirgozar-gt}"
GT_PROVISION_DIR="${GT_PROVISION_DIR:-$GT_STATE_DIR/provision}"
GT_PROVISION_SRC="${GT_PROVISION_SRC:-/usr/share/zirgozar/gt-rotate}"
GT_PROVISION_REPO="${GT_PROVISION_REPO:-gh-tunnel}"
GT_PROVISION_BRANCH="${GT_PROVISION_BRANCH:-main}"
GT_PROVISION_PRIVATE="${GT_PROVISION_PRIVATE:-1}"
GT_PROVISION_ENABLE_ROTATION="${GT_PROVISION_ENABLE_ROTATION:-0}"
GT_API="${GT_API:-https://api.github.com}"
CURL_BIN="${GT_CURL:-curl}"
GH_BIN="${GT_GH:-gh}"
API_TIMEOUT="${GT_API_TIMEOUT:-20}"
# Safe verification run after setup: a dry_run workflow_dispatch, polled a
# bounded number of times. 0 skips it and records verification=not_run.
GT_PROVISION_VERIFY="${GT_PROVISION_VERIFY:-1}"
GT_PROVISION_VERIFY_TRIES="${GT_PROVISION_VERIFY_TRIES:-20}"
GT_PROVISION_VERIFY_SLEEP="${GT_PROVISION_VERIFY_SLEEP:-3}"

LOCK_DIR=""
TMP_DIR=""
TOK=""
LABEL=""
R_LOGIN=""
R_UID=""
R_REPO=""
R_URL=""
R_CREATED=0
R_BRANCH=""
R_FILES=""
R_SECRET="not_set"
R_VAR="skipped"
R_WF="missing"
R_VERIFY="not_run"
R_RUN_ID=""
R_RUN_URL=""

clean() { # single-line, bounded
	printf '%s' "$1" | tr -d '\r\n' | cut -c1-200
}

json_str() { # <file> <key>
	tr ',' '\n' <"$1" 2>/dev/null | sed -n 's/^.*"'"$2"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*$/\1/p' | head -n 1
}

json_num() { # <file> <key>
	tr ',' '\n' <"$1" 2>/dev/null | sed -n 's/^.*"'"$2"'"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*$/\1/p' | head -n 1
}

classify() { # <http_code> <response_file>
	_c="$1"
	_f="$2"
	_msg="$(clean "$(json_str "$_f" message)")"
	case "$_c" in
		401) printf '%s' 'auth_failed: the token is invalid, expired or revoked' ;;
		403)
			case "$_msg" in
				*[Rr]ate*limit*) printf '%s' 'rate_limited: GitHub API rate limit reached; retry later' ;;
				*[Pp]ermission*|*not\ accessible*|*[Rr]esource*) printf '%s' "permission_denied: $_msg" ;;
				*) printf '%s' "http_403: $_msg" ;;
			esac
			;;
		404) printf '%s' "not_found: $_msg" ;;
		422) printf '%s' "validation_failed: $_msg" ;;
		'') printf '%s' 'network_error: the GitHub API is unreachable' ;;
		*) printf '%s' "http_$_c: $_msg" ;;
	esac
}

write_state() { # <status> <error>; the R_* globals are the shared fields
	_dir="$GT_PROVISION_DIR"
	mkdir -p "$_dir" 2>/dev/null || return 1
	chmod 700 "$_dir" 2>/dev/null || true
	_tm="$(mktemp "$_dir/.state.XXXXXX")" || return 1
	chmod 600 "$_tm" 2>/dev/null || true
	{
		printf 'label=%s\n' "$(clean "$LABEL")"
		printf 'updated=%s\n' "$(date +%s 2>/dev/null || echo 0)"
		printf 'status=%s\n' "$(clean "$1")"
		printf 'error=%s\n' "$(clean "${2:-}")"
		printf 'login=%s\n' "$(clean "$R_LOGIN")"
		printf 'user_id=%s\n' "$(clean "$R_UID")"
		printf 'repo=%s\n' "$(clean "$R_REPO")"
		printf 'repo_url=%s\n' "$(clean "$R_URL")"
		printf 'created=%s\n' "$R_CREATED"
		printf 'files=%s\n' "$(clean "$R_FILES")"
		printf 'secret=%s\n' "$R_SECRET"
		printf 'variable=%s\n' "$R_VAR"
		printf 'workflow=%s\n' "$R_WF"
		printf 'verification=%s\n' "$(clean "$R_VERIFY")"
		printf 'run_id=%s\n' "$(clean "$R_RUN_ID")"
		printf 'run_url=%s\n' "$(clean "$R_RUN_URL")"
	} >"$_tm" 2>/dev/null || { rm -f "$_tm"; return 1; }
	mv -f "$_tm" "$_dir/$LABEL.state" 2>/dev/null || { rm -f "$_tm"; return 1; }
}

finish() { # <status> <error>
	write_state "$1" "${2:-}" || true
	exit 0
}

acquire_lock() {
	mkdir -p "$GT_PROVISION_DIR/locks" 2>/dev/null || return 1
	_ld="$GT_PROVISION_DIR/locks/$LABEL.lock"
	if ! mkdir "$_ld" 2>/dev/null; then
		_oldpid="$(cat "$_ld/pid" 2>/dev/null || true)"
		case "$_oldpid" in
			''|*[!0-9]*) ;;
			*) kill -0 "$_oldpid" 2>/dev/null && return 1 ;;
		esac
		rm -rf "$_ld" 2>/dev/null || return 1
		mkdir "$_ld" 2>/dev/null || return 1
	fi
	printf '%s\n' "$$" >"$_ld/pid" 2>/dev/null || true
	LOCK_DIR="$_ld"
	return 0
}

cleanup() {
	[ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR" 2>/dev/null
	[ -n "$LOCK_DIR" ] && rm -rf "$LOCK_DIR" 2>/dev/null
	return 0
}

# api <method> <path> <outfile> [bodyfile]
# Prints the HTTP status code. The token travels in curl's stdin config.
api() {
	_m="$1"
	_p="$2"
	_o="$3"
	_b="${4:-}"
	_extra=""
	[ -n "$_b" ] && _extra="--data-binary @$_b"
	# shellcheck disable=SC2086
	printf 'header = "Authorization: Bearer %s"\nheader = "Accept: application/vnd.github+json"\nheader = "X-GitHub-Api-Version: 2022-11-28"\n' "$TOK" |
		"$CURL_BIN" -sS -K - -o "$_o" -w '%{http_code}' --max-time "$API_TIMEOUT" -X "$_m" $_extra "$GT_API$_p" 2>/dev/null ||
		printf '%s' '000'
}

api_raw() { # <path> <outfile>; raw file content for byte comparison
	printf 'header = "Authorization: Bearer %s"\nheader = "Accept: application/vnd.github.raw"\nheader = "X-GitHub-Api-Version: 2022-11-28"\n' "$TOK" |
		"$CURL_BIN" -sS -K - -o "$2" -w '%{http_code}' --max-time "$API_TIMEOUT" "$GT_API$1" 2>/dev/null ||
		printf '%s' '000'
}

deploy_file() { # <repo_path> <local_file>; returns 0 ok, 1 missing source, 2 api failure
	_dest="$1"
	_src="$2"
	[ -r "$_src" ] || return 1
	_raw="$TMP_DIR/raw"
	_meta="$TMP_DIR/meta.json"
	_gc="$(api_raw "/repos/$R_LOGIN/$R_REPO/contents/$_dest?ref=$R_BRANCH" "$_raw")"
	if [ "$_gc" = 200 ] && cmp -s "$_raw" "$_src"; then
		return 0
	fi
	_sha=""
	_gc="$(api "GET" "/repos/$R_LOGIN/$R_REPO/contents/$_dest?ref=$R_BRANCH" "$_meta")"
	case "$_gc" in
		200) _sha="$(json_str "$_meta" sha)" ;;
		404) _sha="" ;;
		*) GEN_ERR="$(classify "$_gc" "$_meta")"; return 2 ;;
	esac
	_b64="$(base64 <"$_src" 2>/dev/null | tr -d '\r\n')" || { GEN_ERR='content_encode_failed: cannot base64 the local file'; return 2; }
	[ -n "$_b64" ] || { GEN_ERR='content_encode_failed: the local file is empty'; return 2; }
	_put="$TMP_DIR/put.json"
	{
		printf '{"message":"chore(gt-rotate): deploy %s","content":"%s","branch":"%s"' "$_dest" "$_b64" "$R_BRANCH"
		[ -n "$_sha" ] && printf ',"sha":"%s"' "$_sha"
		printf '}\n'
	} >"$_put"
	_pc="$(api "PUT" "/repos/$R_LOGIN/$R_REPO/contents/$_dest" "$TMP_DIR/put.out" "$_put")"
	case "$_pc" in
		200|201) return 0 ;;
		*) GEN_ERR="$(classify "$_pc" "$TMP_DIR/put.out")"; return 2 ;;
	esac
}

run_label() {
	LABEL="$1"
	case "$LABEL" in
		''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) return 2 ;;
	esac
	R_LOGIN=""
	R_UID=""
	R_REPO=""
	R_URL=""
	R_CREATED=0
	R_FILES=""
	R_SECRET="not_set"
	R_VAR="skipped"
	R_WF="missing"
	R_VERIFY="not_run"
	R_RUN_ID=""
	R_RUN_URL=""
	# A second worker for the same label must leave the running job alone.
	acquire_lock || return 0
	trap cleanup EXIT INT TERM HUP
	write_state 'running' '' || return 0

	_tf="$GT_TOKEN_DIR/$LABEL"
	if [ ! -s "$_tf" ]; then
		finish 'error' 'token_missing: the token file does not exist'
	fi
	TOK="$(tr -d '\r\n' <"$_tf" 2>/dev/null || true)"
	case "$TOK" in
		''|*[!A-Za-z0-9_.-]*) finish 'error' 'token_invalid: the stored token has unsupported characters' ;;
	esac
	[ "${#TOK}" -ge 20 ] || finish 'error' 'token_invalid: the stored token is too short'

	case "$GT_PROVISION_REPO" in
		''|-*|*[!A-Za-z0-9_.-]*) finish 'error' 'invalid_repository_name' ;;
	esac
	case "$GT_PROVISION_BRANCH" in
		''|-*|*[!A-Za-z0-9_./-]*|*..*) finish 'error' 'invalid_branch_name' ;;
	esac
	TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gt-prov.XXXXXX" 2>/dev/null)" || finish 'error' 'tmpdir_failed: cannot create a temporary directory'

	# 1. Identify the real token owner.
	_code="$(api GET /user "$TMP_DIR/user.json")"
	[ "$_code" = 200 ] || finish 'error' "$(classify "$_code" "$TMP_DIR/user.json")"
	R_LOGIN="$(json_str "$TMP_DIR/user.json" login)"
	R_UID="$(json_num "$TMP_DIR/user.json" id)"
	case "$R_LOGIN" in
		''|*[!A-Za-z0-9-]*) finish 'error' 'unexpected_login: GitHub returned an unsafe account login' ;;
	esac
	R_REPO="$GT_PROVISION_REPO"
	R_URL="https://github.com/$R_LOGIN/$R_REPO"

	# 2. Reuse an existing repository or create a private one.
	_code="$(api GET "/repos/$R_LOGIN/$R_REPO" "$TMP_DIR/repo.json")"
	_repo_exists=0
	case "$_code" in
		200) _repo_exists=1 ;;
		404) _repo_exists=0 ;;
		*) finish 'error' "$(classify "$_code" "$TMP_DIR/repo.json")" ;;
	esac
	if [ "$_repo_exists" = 1 ]; then
		R_CREATED=0
		_def="$(json_str "$TMP_DIR/repo.json" default_branch)"
		case "$_def" in ''|*[!A-Za-z0-9_./-]*|*..*) _def="$GT_PROVISION_BRANCH" ;; esac
		R_BRANCH="$_def"
	else
		_priv="false"
		case "$GT_PROVISION_PRIVATE" in 1|true|yes|on) _priv="true" ;; esac
		R_BRANCH="$GT_PROVISION_BRANCH"
		printf '{"name":"%s","private":%s,"auto_init":false,"description":"GitHub Tunnel control plane"}\n' "$R_REPO" "$_priv" >"$TMP_DIR/create.json"
		_code="$(api POST /user/repos "$TMP_DIR/create.out" "$TMP_DIR/create.json")"
		case "$_code" in
			201) R_CREATED=1 ;;
			422)
				# Created by a concurrent request or already exists: verify it.
				_vc="$(api GET "/repos/$R_LOGIN/$R_REPO" "$TMP_DIR/repo.json")"
				[ "$_vc" = 200 ] || finish 'error' "$(classify "$_code" "$TMP_DIR/create.out")"
				R_CREATED=0
				_def="$(json_str "$TMP_DIR/repo.json" default_branch)"
				case "$_def" in ''|*[!A-Za-z0-9_./-]*|*..*) _def="$GT_PROVISION_BRANCH" ;; esac
				R_BRANCH="$_def"
				;;
			*) finish 'error' "$(classify "$_code" "$TMP_DIR/create.out")" ;;
		esac
	fi

	# 3. Deploy ONLY the two files the rotation workflow needs.
	WF_SRC="$GT_PROVISION_SRC/gt-rotate-dispatch.yml"
	JS_SRC="$GT_PROVISION_SRC/gh-account-rotator.mjs"
	if [ ! -r "$WF_SRC" ] || [ ! -r "$JS_SRC" ]; then
		finish 'error' 'provision_sources_missing: the packaged workflow files are not installed'
	fi
	GEN_ERR=""
	deploy_file '.github/workflows/gt-rotate-dispatch.yml' "$WF_SRC"
	_rc=$?
	[ "$_rc" = 0 ] || {
		[ "$_rc" = 1 ] && finish 'error' 'provision_sources_missing: the packaged workflow file is not readable'
		finish 'error' "${GEN_ERR:-file_deploy_failed}"
	}
	deploy_file 'contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs' "$JS_SRC"
	_rc=$?
	[ "$_rc" = 0 ] || {
		[ "$_rc" = 1 ] && finish 'error' 'provision_sources_missing: the packaged rotator file is not readable'
		finish 'error' "${GEN_ERR:-file_deploy_failed}"
	}
	R_FILES='ok'

	# 4. Opt the repository into scheduled runs only when asked to.
	case "$GT_PROVISION_ENABLE_ROTATION" in
		1|true|yes|on)
			printf '{"name":"GT_ROTATE_ENABLED","value":"true"}\n' >"$TMP_DIR/var.json"
			_code="$(api POST "/repos/$R_LOGIN/$R_REPO/actions/variables" "$TMP_DIR/var.out" "$TMP_DIR/var.json")"
			case "$_code" in
				201) R_VAR='set' ;;
				409)
					_code="$(api PATCH "/repos/$R_LOGIN/$R_REPO/actions/variables/GT_ROTATE_ENABLED" "$TMP_DIR/var.out" "$TMP_DIR/var.json")"
					case "$_code" in
						200|204) R_VAR='set' ;;
						*) finish 'error' "variable_failed: $(classify "$_code" "$TMP_DIR/var.out")" ;;
					esac
					;;
				*) finish 'error' "variable_failed: $(classify "$_code" "$TMP_DIR/var.out")" ;;
			esac
			;;
	esac

	# 5. One-label repository secret. GitHub seals secrets with libsodium; the
	#    router has no sodium binding, so the gh CLI (when installed) does the
	#    sealing. Without it the repository stays "partial" with an exact reason
	#    instead of a fake success.
	if command -v "$GH_BIN" >/dev/null 2>&1; then
		_sec="{\"$LABEL\":\"$TOK\"}"
		if printf '%s' "$_sec" | GH_TOKEN="$TOK" "$GH_BIN" secret set GT_TOKENS_JSON --repo "$R_LOGIN/$R_REPO" >/dev/null 2>&1; then
			R_SECRET='set'
		fi
	fi

	# 6. Verify GitHub recognises the workflow on the target branch.
	_code="$(api GET "/repos/$R_LOGIN/$R_REPO/actions/workflows/gt-rotate-dispatch.yml?ref=$R_BRANCH" "$TMP_DIR/wf.json")"
	if [ "$_code" = 200 ]; then
		R_WF='present'
	fi

	if [ "$R_SECRET" != 'set' ]; then
		finish 'partial' 'secret_not_set: install the gh CLI on the router or set the Actions secret GT_TOKENS_JSON manually; the repository, workflow files and variable are configured'
	fi
	if [ "$R_WF" != 'present' ]; then
		finish 'partial' 'workflow_not_recognized: GitHub did not list gt-rotate-dispatch.yml on the target branch yet'
	fi

	# 7. Safe verification run: a dry_run dispatch only previews the next
	#    account (no use consumed, no outcome recorded). The repository, the
	#    secret, the workflow and the run result are reported as separate
	#    states; a successful repository setup is not a successful run.
	case "$GT_PROVISION_VERIFY" in
		1|true|yes|on)
			printf '{"ref":"%s","inputs":{"dry_run":true}}\n' "$R_BRANCH" >"$TMP_DIR/dispatch.json"
			_code="$(api POST "/repos/$R_LOGIN/$R_REPO/actions/workflows/gt-rotate-dispatch.yml/dispatches" "$TMP_DIR/dispatch.out" "$TMP_DIR/dispatch.json")"
			case "$_code" in
				200|201|204)
					_vi=0
					while [ "$_vi" -lt "$GT_PROVISION_VERIFY_TRIES" ]; do
						_code="$(api GET "/repos/$R_LOGIN/$R_REPO/actions/workflows/gt-rotate-dispatch.yml/runs?event=workflow_dispatch&branch=$R_BRANCH&per_page=1" "$TMP_DIR/runs.json")"
						if [ "$_code" = 200 ]; then
							R_RUN_ID="$(json_num "$TMP_DIR/runs.json" id)"
							_conc="$(json_str "$TMP_DIR/runs.json" conclusion)"
							_sw="$(json_str "$TMP_DIR/runs.json" status)"
							_u="$(json_str "$TMP_DIR/runs.json" html_url)"
							if [ -z "$_u" ] || [ -n "$(printf '%s' "$_u" | tr -d 'A-Za-z0-9._:/?=&%-')" ]; then _u=""; fi
							R_RUN_URL="$_u"
							if [ -n "$_conc" ]; then
								R_VERIFY="$_conc"
								break
							fi
							R_VERIFY="${_sw:-pending}"
						fi
						_vi=$((_vi + 1))
						if [ "$_vi" -lt "$GT_PROVISION_VERIFY_TRIES" ]; then
							sleep "$GT_PROVISION_VERIFY_SLEEP" 2>/dev/null || sleep 1
						fi
					done
					;;
				*)
					R_VERIFY="dispatch_failed: $(classify "$_code" "$TMP_DIR/dispatch.out")"
					;;
			esac
			;;
	esac
	case "$R_VERIFY" in
		success) finish 'ok' '' ;;
		not_run) finish 'ok' '' ;;
		dispatch_failed:*|failure|cancelled|timed_out|action_required|startup_failure)
			finish 'partial' "verification_failed: the safe dry-run workflow ended as ${R_VERIFY}" ;;
		*)
			finish 'partial' "verification_pending: the dry-run workflow was dispatched and is ${R_VERIFY}; the repository setup itself succeeded" ;;
	esac
}

cmd_worker() {
	_q="$GT_PROVISION_DIR/queue"
	[ -d "$_q" ] || return 0
	_n=0
	for _f in "$_q"/*; do
		[ -f "$_f" ] || continue
		_l="${_f##*/}"
		case "$_l" in
			''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) rm -f "$_f" 2>/dev/null; continue ;;
		esac
		# run_label runs in a subshell? No: it calls exit in finish(). Run it
		# in a subshell so one job cannot end the whole queue, and keep going.
		( run_label "$_l" ) >/dev/null 2>&1
		rm -f "$_f" 2>/dev/null
		_n=$((_n + 1))
		[ "$_n" -ge 20 ] && break
	done
	return 0
}

case "${1:-}" in
	worker) cmd_worker ;;
	run)
		[ -n "${2:-}" ] || exit 2
		run_label "$2"
		;;
	status)
		[ -n "${2:-}" ] || exit 2
		case "$2" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) exit 2 ;; esac
		cat "$GT_PROVISION_DIR/$2.state" 2>/dev/null || exit 1
		;;
	*)
		printf 'usage: gt-provision.sh worker | run <label> | status <label>\n' >&2
		exit 2
		;;
esac
