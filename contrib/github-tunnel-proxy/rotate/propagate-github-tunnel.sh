#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# propagate-github-tunnel.sh - install the multi-account rotation workflow in a
# repository owned by EVERY GitHub account of a token pool.
#
# Runs on a workstation (needs git, node and - unless --dry-run is used - gh).
# Nothing is created or pushed unless --dry-run is omitted explicitly.
#
#   export GT_TOKENS_JSON='{"alpha":"<token>","bravo":"<token>"}'
#   sh propagate-github-tunnel.sh --dry-run
#   sh propagate-github-tunnel.sh --repo gh-tunnel --private
#
# Per account it: verifies the token with `gh api user`, creates the repository
# when missing, pushes .github/workflows/gt-rotate-dispatch.yml and
# contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs, and stores
# GT_TOKENS_JSON as a repository secret containing only that account's token
# (use --share-pool for the whole pool).
#
# SECURITY: tokens are never printed, never put into a remote URL (git
# authenticates with an ephemeral http.extraheader) and only written to a
# mode-0600 temporary file that is deleted right after `gh secret set`.
set -eu

SOURCE_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
REPO_NAME="gh-tunnel"
VISIBILITY="--public"
SHARE_POOL=0
DRY_RUN=0
BRANCH="main"

usage() {
	cat <<'EOF'
usage: propagate-github-tunnel.sh [options]

  --repo <name>        target repository name for every account (default: gh-tunnel)
  --private            create the repository as private (default: public)
  --branch <name>      target branch (default: main)
  --source <dir>       project root that contains .github/ (default: detected)
  --share-pool         store the whole pool JSON in every repository secret
  --dry-run            print what would happen, change nothing
  -h, --help           this help

env: GT_TOKENS_JSON  {"<label>":"<token>", ...}   (required)
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
		--repo)
			REPO_NAME="${2:?missing value for --repo}"
			shift 2
			;;
		--branch)
			BRANCH="${2:?missing value for --branch}"
			shift 2
			;;
		--source)
			SOURCE_DIR="${2:?missing value for --source}"
			shift 2
			;;
		--private)
			VISIBILITY='--private'
			shift
			;;
		--share-pool)
			SHARE_POOL=1
			shift
			;;
		--dry-run)
			DRY_RUN=1
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			printf 'unknown option: %s\n\n' "$1" >&2
			usage >&2
			exit 2
			;;
	esac
done

command -v git >/dev/null 2>&1 || {
	printf 'git is required\n' >&2
	exit 1
}
command -v node >/dev/null 2>&1 || {
	printf 'node is required\n' >&2
	exit 1
}
[ -n "${GT_TOKENS_JSON:-}" ] || {
	printf 'GT_TOKENS_JSON is required\n' >&2
	exit 1
}
if [ "$DRY_RUN" != '1' ]; then
	command -v gh >/dev/null 2>&1 || {
		printf 'gh (GitHub CLI) is required unless --dry-run is used\n' >&2
		exit 1
	}
fi

WF_SRC="$SOURCE_DIR/.github/workflows/gt-rotate-dispatch.yml"
[ -r "$WF_SRC" ] || WF_SRC="$SOURCE_DIR/public/github/gt-rotate-dispatch.yml"
JS_SRC="$SOURCE_DIR/contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs"
[ -r "$JS_SRC" ] || JS_SRC="$SOURCE_DIR/public/scripts/gh-account-rotator.mjs"

for required in "$WF_SRC" "$JS_SRC"; do
	[ -r "$required" ] || {
		printf 'missing %s\n' "$required" >&2
		exit 1
	}
done

LABELS="$(node -e 'const t = JSON.parse(process.env.GT_TOKENS_JSON || "{}"); process.stdout.write(Object.keys(t).join(" "));')"
[ -n "$LABELS" ] || {
	printf 'GT_TOKENS_JSON has no accounts\n' >&2
	exit 1
}

token_for() { # token_for <label>
	node -e 'const t = JSON.parse(process.env.GT_TOKENS_JSON || "{}"); process.stdout.write(String(t[process.argv[1]] || ""));' "$1"
}

token_label() { # token_label <token> <fallback>
	node -e 'const t = JSON.parse(process.env.GT_TOKENS_JSON || "{}"); const tok = process.argv[1]; const hit = Object.keys(t).find((k) => t[k] === tok); process.stdout.write(hit || process.argv[2] || "default");' "$1" "${2:-}"
}

push_files() { # push_files <owner> <repo> <token>
	_p_owner="$1"
	_p_repo="$2"
	_p_token="$3"
	_p_work="$(mktemp -d)"

	if GH_TOKEN="$_p_token" gh repo view "$_p_owner/$_p_repo" >/dev/null 2>&1; then
		git clone --quiet --depth 1 "https://github.com/$_p_owner/$_p_repo.git" "$_p_work/repo"
		_p_dir="$_p_work/repo"
	else
		GH_TOKEN="$_p_token" gh repo create "$_p_owner/$_p_repo" "$VISIBILITY" \
			--description 'GitHub Tunnel multi-account rotation workspace' >/dev/null
		mkdir -p "$_p_work/repo"
		_p_dir="$_p_work/repo"
		(
			cd "$_p_dir" || exit 1
			git init --quiet
			git symbolic-ref HEAD "refs/heads/$BRANCH"
		)
	fi

	mkdir -p "$_p_dir/.github/workflows" "$_p_dir/contrib/github-tunnel-proxy/rotate"
	cp "$WF_SRC" "$_p_dir/.github/workflows/gt-rotate-dispatch.yml"
	cp "$JS_SRC" "$_p_dir/contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs"

	_p_auth="$(printf 'x-access-token:%s' "$_p_token" | base64 | tr -d '\n')"
	(
		cd "$_p_dir" || exit 1
		git add .github contrib
		if git diff --cached --quiet; then
			printf '  = %s/%s already up to date\n' "$_p_owner" "$_p_repo"
			exit 0
		fi
		git -c user.name='gt-rotate-bot' -c user.email='gt-rotate-bot@users.noreply.github.com' \
			commit --quiet -m 'chore(gt-rotate): install multi-account rotation workflow'
		git -c http.extraheader="AUTHORIZATION: basic $_p_auth" \
			push --quiet -u origin "HEAD:refs/heads/$BRANCH"
		printf '  + pushed the workflow to %s/%s (%s)\n' "$_p_owner" "$_p_repo" "$BRANCH"
	)

	if [ "$SHARE_POOL" = '1' ]; then
		_p_secret="$GT_TOKENS_JSON"
	else
		_p_secret="$(node -e 'const t = JSON.parse(process.env.GT_TOKENS_JSON || "{}"); const k = process.argv[1]; process.stdout.write(JSON.stringify({ [k]: t[k] }));' "$(token_label "$_p_token" "$_p_owner")")"
	fi
	_p_secret_file="$(umask 077; mktemp)"
	printf '%s' "$_p_secret" >"$_p_secret_file"
	GH_TOKEN="$_p_token" gh secret set GT_TOKENS_JSON --repo "$_p_owner/$_p_repo" <"$_p_secret_file" >/dev/null
	rm -f "$_p_secret_file"
	printf '  * secret GT_TOKENS_JSON stored for %s/%s\n' "$_p_owner" "$_p_repo"

	rm -rf "$_p_work"
}

printf 'source: %s\nrepository: %s (%s), branch %s%s\n\n' \
	"$SOURCE_DIR" "$REPO_NAME" "$VISIBILITY" "$BRANCH" "$([ "$DRY_RUN" = '1' ] && printf ' [dry-run]' || true)"

for label in $LABELS; do
	token="$(token_for "$label")"
	if [ -z "$token" ]; then
		printf '! %s: empty token, skipped\n' "$label"
		continue
	fi
	if [ "$DRY_RUN" = '1' ]; then
		printf '· %s: would verify the token, ensure %s/%s, push the workflow and set the secret\n' "$label" "$label" "$REPO_NAME"
		continue
	fi
	owner="$(GH_TOKEN="$token" gh api user --jq .login 2>/dev/null || true)"
	if [ -z "$owner" ]; then
		printf '! %s: token is invalid or lacks permission, skipped\n' "$label"
		continue
	fi
	printf '· %s -> account %s\n' "$label" "$owner"
	push_files "$owner" "$REPO_NAME" "$token"
done

printf '\ndone. Every repository now runs one account per execution with a persisted round-robin cursor.\n'
