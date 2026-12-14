#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# propagate-github-tunnel.sh - install the account-rotation workflow in a
# repository owned by EVERY GitHub account of a token pool.
#
# Runs on a workstation (needs git, node and - unless --dry-run is used - gh).
# Nothing is created, pushed or stored unless --dry-run is omitted explicitly.
#
#   export GT_TOKENS_JSON='{"alpha":"<token>","bravo":"<token>"}'
#   sh propagate-github-tunnel.sh --dry-run
#   sh propagate-github-tunnel.sh --repo gh-tunnel            # private by default
#
# Per account it verifies the token with `gh api user`, creates the private
# repository when missing, pushes .github/workflows/gt-rotate-dispatch.yml and
# contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs, and stores
# GT_TOKENS_JSON as a repository secret containing only that account's token.
# --share-pool stores the whole pool instead; that lets every selected account
# be used in any of the repositories, but a compromise of one repository's
# Actions secrets would then expose the whole pool. It is opt-in for a reason.
#
# SECURITY: tokens are never printed, never put into a remote URL and never
# written to a temporary file. git authenticates with an ephemeral
# http.extraheader scoped to one command, and gh reads the secret from stdin.
set -u

SOURCE_DIR="$(cd "$(dirname "$0")/../../.." 2>/dev/null && pwd || true)"
REPO_NAME="gh-tunnel"
VISIBILITY="--private"
SHARE_POOL=0
DRY_RUN=0
BRANCH="main"

usage() {
	cat <<'EOF'
usage: propagate-github-tunnel.sh [options]

  --repo <name>        target repository name for every account (default: gh-tunnel)
  --private            create the repository as private (default)
  --public             create the repository as public (explicit opt-in)
  --branch <name>      target branch (default: main)
  --source <dir>       project root that contains .github/ (default: detected)
  --share-pool         store the whole pool JSON in every repository secret
                       (warning: any one repository can then expose all tokens)
  --dry-run            print what would happen, change nothing
  -h, --help           this help

env: GT_TOKENS_JSON  {"<label>":"<token>", ...}   (required)
EOF
}

need_value() {
	[ "$#" -ge 2 ] && [ -n "$2" ] || {
		printf 'missing value for %s\n\n' "$1" >&2
		usage >&2
		exit 2
	}
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--repo)
			need_value "$@"
			REPO_NAME="$2"
			shift 2
			;;
		--branch)
			need_value "$@"
			BRANCH="$2"
			shift 2
			;;
		--source)
			need_value "$@"
			SOURCE_DIR="$2"
			shift 2
			;;
		--private)
			VISIBILITY='--private'
			shift
			;;
		--public)
			VISIBILITY='--public'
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

fail_usage() {
	printf '%s\n' "$*" >&2
	exit 2
}

case "$REPO_NAME" in
	''|-*|*[!A-Za-z0-9_.-]*) fail_usage 'repository name contains unsupported characters' ;;
esac
case "$BRANCH" in
	''|-*|*[!A-Za-z0-9_./-]*|*..*) fail_usage 'branch name contains unsupported characters' ;;
esac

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

# Validate the pool with node: labels must be usable as repository-secret and
# state-file keys, tokens must be non-empty single-line strings. Never print a
# token here; only labels leave this expression.
LABELS="$(node -e '
	const raw = process.env.GT_TOKENS_JSON || "";
	let pool;
	try { pool = JSON.parse(raw); } catch { console.error("GT_TOKENS_JSON is not valid JSON"); process.exit(2); }
	if (!pool || typeof pool !== "object" || Array.isArray(pool)) { console.error("GT_TOKENS_JSON must be an object"); process.exit(2); }
	const re = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/;
	const labels = [];
	for (const [label, token] of Object.entries(pool)) {
		if (!re.test(label)) { console.error("invalid account label: " + JSON.stringify(label)); process.exit(2); }
		if (typeof token !== "string" || !token || /[\u0000-\u001f\u007f\s]/.test(token)) { console.error("empty or invalid token for " + label); process.exit(2); }
		labels.push(label);
	}
	if (!labels.length) { console.error("GT_TOKENS_JSON has no accounts"); process.exit(2); }
	process.stdout.write(labels.join("\n"));
')" || exit 2
[ -n "$LABELS" ] || {
	printf 'GT_TOKENS_JSON has no accounts\n' >&2
	exit 1
}

token_for() { # token_for <label>; value is printed to stdout only for capture
	node -e 'const t = JSON.parse(process.env.GT_TOKENS_JSON || "{}"); process.stdout.write(String(t[process.argv[1]] || ""));' "$1"
}

token_label() { # token_label <token> <fallback>
	node -e 'const t = JSON.parse(process.env.GT_TOKENS_JSON || "{}"); const tok = process.argv[1]; const hit = Object.keys(t).find((k) => t[k] === tok); process.stdout.write(hit || process.argv[2] || "default");' "$1" "${2:-}"
}

# push_files runs in a subshell with its own cleanup trap, so a failed clone,
# push or secret upload cannot leak the temporary work tree and cannot abort the
# loop before the remaining accounts are attempted.
push_files() { # push_files <owner> <repo> <token>
	_p_owner="$1"
	_p_repo="$2"
	_p_token="$3"
	set -eu
	_p_work="$(mktemp -d)"
	_p_dir="$_p_work/repo"
	trap 'rm -rf "$_p_work"' 0 1 2 15
	_p_auth="$(printf 'x-access-token:%s' "$_p_token" | base64 | tr -d '\n')"
	export GIT_TERMINAL_PROMPT=0

	if GH_TOKEN="$_p_token" gh repo view "$_p_owner/$_p_repo" >/dev/null 2>&1; then
		git -c http.extraheader="AUTHORIZATION: basic $_p_auth" \
			clone --quiet --depth 1 "https://github.com/$_p_owner/$_p_repo.git" "$_p_dir"
	else
		GH_TOKEN="$_p_token" gh repo create "$_p_owner/$_p_repo" "$VISIBILITY" \
			--description 'GitHub Tunnel multi-account rotation workspace' >/dev/null
		mkdir -p "$_p_dir"
		(
			cd "$_p_dir"
			git init --quiet
			git symbolic-ref HEAD "refs/heads/$BRANCH"
			git remote add origin "https://github.com/$_p_owner/$_p_repo.git"
		)
	fi

	mkdir -p "$_p_dir/.github/workflows" "$_p_dir/contrib/github-tunnel-proxy/rotate" "$_p_dir/contrib/github-tunnel-proxy/test"
	cp "$WF_SRC" "$_p_dir/.github/workflows/gt-rotate-dispatch.yml"
	cp "$JS_SRC" "$_p_dir/contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs"

	(
		cd "$_p_dir"
		git add .github contrib
		if git diff --cached --quiet; then
			printf '  = %s/%s already up to date\n' "$_p_owner" "$_p_repo"
			exit 0
		fi
		git -c user.name='gt-rotate-bot' -c user.email='gt-rotate-bot@users.noreply.github.com' \
			commit --quiet -m 'chore(gt-rotate): install multi-account rotation control-plane workflow'
		git -c http.extraheader="AUTHORIZATION: basic $_p_auth" \
			push --quiet -u origin "HEAD:refs/heads/$BRANCH"
		printf '  + pushed the workflow to %s/%s (%s)\n' "$_p_owner" "$_p_repo" "$BRANCH"
	)

	if [ "$SHARE_POOL" = '1' ]; then
		_p_secret="$GT_TOKENS_JSON"
	else
		_p_secret="$(node -e 'const t = JSON.parse(process.env.GT_TOKENS_JSON || "{}"); const k = process.argv[1]; process.stdout.write(JSON.stringify({ [k]: t[k] }));' "$(token_label "$_p_token" "$_p_owner")")"
	fi
	# stdin pipe: no temporary secret file is ever created.
	printf '%s' "$_p_secret" | GH_TOKEN="$_p_token" gh secret set GT_TOKENS_JSON \
		--repo "$_p_owner/$_p_repo" >/dev/null
	printf '  * secret GT_TOKENS_JSON stored for %s/%s (one account)\n' "$_p_owner" "$_p_repo"
	if [ "$SHARE_POOL" = '1' ]; then
		printf '  ! share-pool: this repository now holds every token in the pool\n'
	fi
}

printf 'source: %s\nrepository: %s (%s), branch %s%s\n' \
	"$SOURCE_DIR" "$REPO_NAME" "$VISIBILITY" "$BRANCH" "$([ "$DRY_RUN" = '1' ] && printf ' [dry-run]' || true)"
[ "$SHARE_POOL" = '1' ] && printf 'warning: --share-pool is enabled; every target repository secret will contain all account tokens\n'
printf '\n'

applied=0
failed=0
skipped=0

for label in $LABELS; do
	token="$(token_for "$label")"
	if [ -z "$token" ]; then
		printf '! %s: empty token, skipped\n' "$label"
		skipped=$((skipped + 1))
		continue
	fi
	if [ "$DRY_RUN" = '1' ]; then
		printf '. %s: would verify the token, ensure %s, push the control-plane workflow and set the secret\n' "$label" "$REPO_NAME"
		applied=$((applied + 1))
		continue
	fi
	owner="$(GH_TOKEN="$token" gh api user --jq .login 2>/dev/null || true)"
	if [ -z "$owner" ]; then
		printf '! %s: token is invalid or lacks permission, skipped\n' "$label"
		skipped=$((skipped + 1))
		continue
	fi
	case "$owner" in
		*[!A-Za-z0-9-]*)
			printf '! %s: unexpected GitHub login, skipped\n' "$label"
			skipped=$((skipped + 1))
			continue
			;;
	esac
	printf '. %s -> account %s\n' "$label" "$owner"
	if push_files "$owner" "$REPO_NAME" "$token"; then
		applied=$((applied + 1))
	else
		printf '! %s: provisioning failed\n' "$label" >&2
		failed=$((failed + 1))
	fi
done

printf '\nsummary: applied=%s skipped=%s failed=%s\n' "$applied" "$skipped" "$failed"
if [ "$DRY_RUN" = '1' ]; then
	printf 'dry-run complete: no repository, branch or secret was changed.\n'
else
	printf 'Each repository runs one selected account per execution; the Actions workflow verifies credentials and does not host a tunnel.\n'
fi
[ "$failed" -eq 0 ] || exit 1
[ "$skipped" -eq 0 ] || exit 1
exit 0
