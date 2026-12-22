#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# propagate-github-tunnel.sh - install the account-rotation workflow in a
# repository owned by the selected GitHub accounts of a token pool.
#
# Runs on a workstation (needs git, node and - unless only previewing - gh).
# PREVIEW IS THE DEFAULT: nothing is created, cloned, pushed or stored unless
# --apply is given explicitly. --only <labels> restricts provisioning to the
# named pool accounts, so a token that is merely present in the pool is never
# provisioned by accident.
#
#   export GT_TOKENS_JSON='{"alpha":"<token>","bravo":"<token>"}'
#   sh propagate-github-tunnel.sh                               # preview only
#   sh propagate-github-tunnel.sh --only alpha --apply          # one account
#   sh propagate-github-tunnel.sh --apply --enable-rotation     # all, opted in
#
# The pushed workflow does not execute in a brand-new repository: scheduled runs
# are skipped until the repository variable GT_ROTATE_ENABLED=true exists, and a
# manual run without that variable only previews or needs confirm=rotate.
# --enable-rotation sets that variable after a successful push; without it the
# repositories stay inert for scheduled runs.
#
# Per account it verifies the token with `gh api user`, creates the private
# repository when missing, pushes .github/workflows/gt-rotate-dispatch.yml and
# contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs, and stores
# GT_TOKENS_JSON as a repository secret containing only that account's token.
# The secret is keyed by the pool label that was verified for that repository:
# the label is passed through explicitly and is never looked up by token value.
# --share-pool stores the whole pool instead; that lets every selected account
# be used in any of the repositories, but a compromise of one repository's
# Actions secrets would then expose the whole pool. It is opt-in for a reason.
#
# SECURITY: tokens are never printed, never put into a remote URL and never
# written to a temporary file. git authenticates with an ephemeral
# http.extraheader scoped to one command: passed through git's environment
# config where the installed git supports GIT_CONFIG_COUNT (so no credential
# material appears in argv). Older Git is refused rather than given an argv
# fallback. gh reads the secret from stdin.
set -u

SOURCE_DIR="$(cd "$(dirname "$0")/../../.." 2>/dev/null && pwd || true)"
REPO_NAME="gh-tunnel"
VISIBILITY="--private"
SHARE_POOL=0
APPLY=0
DRY_RUN=1
ENABLE_ROTATION=0
ONLY_LABELS=""
BRANCH="main"

usage() {
	cat <<'EOF'
usage: propagate-github-tunnel.sh [options]

  --repo <name>        target repository name for every account (default: gh-tunnel)
  --private            create the repository as private (default)
  --public             create the repository as public (explicit opt-in)
  --branch <name>      target branch (default: main)
  --source <dir>       project root that contains .github/ (default: detected)
  --only <a,b>         provision only these pool labels (others are left untouched)
  --apply              really provision: verify tokens, clone/create repositories,
                       push the workflow and store the repository secret
  --dry-run            preview only; change nothing (this is also the default)
  --enable-rotation    after a successful push set the repository variable
                       GT_ROTATE_ENABLED=true for each provisioned repository;
                       without it scheduled runs stay skipped
  --share-pool         store the whole pool JSON in every repository secret
                       (warning: any one repository can then expose all tokens)
  -h, --help           this help

env: GT_TOKENS_JSON  {"<label>":"<token>", ...}   (required)

token permissions:
  classic PAT          scopes: repo, workflow
  fine-grained PAT     Administration RW (create/administer repositories),
                       Contents RW (push), Workflows RW (.github/workflows),
                       Secrets RW (repository secrets), Variables RW only when
                       --enable-rotation is used; Metadata read is implied
  GitHub App token     the same repository permissions as fine-grained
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
		--apply)
			APPLY=1
			shift
			;;
		--dry-run)
			APPLY=0
			shift
			;;
		--enable-rotation)
			ENABLE_ROTATION=1
			shift
			;;
		--only)
			need_value "$@"
			ONLY_LABELS="$2"
			shift 2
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

# --apply is the only way to leave preview mode; the same applies when both
# flags are given and --dry-run comes last.
DRY_RUN=$((1 - APPLY))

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
	const credRe = /\b(?:gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{16,})\b/;
	const labels = [];
	let entry = 0;
	for (const [label, token] of Object.entries(pool)) {
		entry++;
		// Refusals carry the entry position, never the value: a credential
		// pasted into a label field must not be repeated back on a runner log.
		if (!re.test(label) || credRe.test(label)) { console.error("GT_TOKENS_JSON entry " + entry + ": invalid account label"); process.exit(2); }
		if (typeof token !== "string" || !token || /[\u0000-\u001f\u007f\s]/.test(token)) { console.error("GT_TOKENS_JSON entry " + entry + ": empty or invalid token"); process.exit(2); }
		labels.push(label);
	}
	if (!labels.length) { console.error("GT_TOKENS_JSON has no accounts"); process.exit(2); }
	process.stdout.write(labels.join("\n"));
')" || exit 2
[ -n "$LABELS" ] || {
	printf 'GT_TOKENS_JSON has no accounts\n' >&2
	exit 1
}

if [ -n "$ONLY_LABELS" ]; then
	LABELS="$(GT_LABELS="$LABELS" GT_ONLY="$ONLY_LABELS" node -e '
		const labels = (process.env.GT_LABELS || "").split("\n").filter(Boolean);
		const wanted = (process.env.GT_ONLY || "").split(",").map((s) => s.trim()).filter(Boolean);
		if (!wanted.length) { console.error("--only needs at least one label"); process.exit(2); }
		const re = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/;
		const credRe = /\b(?:gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{16,})\b/;
		for (let wi = 0; wi < wanted.length; wi++) {
			const w = wanted[wi];
			if (!re.test(w) || credRe.test(w)) { console.error("--only argument " + (wi + 1) + ": invalid account label"); process.exit(2); }
			if (!labels.includes(w)) console.error("warning: " + w + " is not in GT_TOKENS_JSON; ignored");
		}
		const chosen = labels.filter((l) => wanted.includes(l));
		if (!chosen.length) { console.error("no --only label matches GT_TOKENS_JSON"); process.exit(2); }
		process.stdout.write(chosen.join("\n"));
	')" || exit 2
fi

# Two labels holding the same credential are ONE GitHub account, not two. Say so
# loudly: the repository of that account is provisioned once per label and each
# repository secret is keyed by the label being provisioned, so the label that
# was processed last wins there. Only labels leave this expression, never tokens.
node -e '
	const pool = JSON.parse(process.env.GT_TOKENS_JSON || "{}");
	const seen = new Map();
	for (const [label, token] of Object.entries(pool)) {
		if (!seen.has(token)) seen.set(token, []);
		seen.get(token).push(label);
	}
	for (const labels of seen.values()) {
		if (labels.length > 1) console.error("warning: labels " + labels.join(", ") + " share one credential; the repository secret is keyed by the label being provisioned");
	}
' || true

token_for() { # token_for <label>; value is printed to stdout only for capture
	node -e 'const t = JSON.parse(process.env.GT_TOKENS_JSON || "{}"); process.stdout.write(String(t[process.argv[1]] || ""));' "$1"
}

# push_files is called as "( push_files ... )" so its set -eu and its cleanup
# trap are scoped to one account: a failed clone, push or secret upload cannot
# leak the temporary work tree, cannot leave errexit behind in the main loop and
# cannot abort the loop before the remaining accounts are attempted.
#
# The repository secret is keyed by the explicit label argument, never by a
# reverse lookup of a token value in the pool (that picks the wrong key when two
# labels share a credential).

install_managed_file() { # install_managed_file <source> <target>
	_im_src="$1"
	_im_target="$2"
	if [ -L "$_im_target" ] || { [ -e "$_im_target" ] && [ ! -f "$_im_target" ]; }; then
		printf 'push_files: refusing unsafe managed-file target %s\n' "$_im_target" >&2
		return 1
	fi
	if [ -e "$_im_target" ]; then
		if cmp -s "$_im_src" "$_im_target"; then
			return 0
		fi
		printf 'push_files: refusing to overwrite an existing non-managed file: %s\n' "$_im_target" >&2
		return 1
	fi
	cp "$_im_src" "$_im_target"
}

push_files() { # push_files <owner> <repo> <token> <label>
	_p_owner="$1"
	_p_repo="$2"
	_p_token="$3"
	_p_label="${4:-}"
	set -eu
	case "$_p_label" in
		''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) printf 'push_files: missing or invalid label\n' >&2; return 1 ;;
	esac
	# Same 64-character bound as the pool validation above.
	[ "${#_p_label}" -le 64 ] || { printf 'push_files: missing or invalid label\n' >&2; return 1; }
	_p_work="$(mktemp -d)"
	_p_dir="$_p_work/repo"
	trap 'rm -rf "$_p_work"' 0 1 2 15
	_p_auth="$(printf 'x-access-token:%s' "$_p_token" | base64 | tr -d '\n')"
	export GIT_TERMINAL_PROMPT=0
	# GIT_CONFIG_COUNT is required so the Authorization header never appears
	# in git's argv. Fail closed on older Git instead of using an unsafe "-c"
	# credential fallback.
	if [ "$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=gt.rotate.probe GIT_CONFIG_VALUE_0=ok git config --get gt.rotate.probe 2>/dev/null)" != "ok" ]; then
		printf '%s\n' 'push_files: Git must support GIT_CONFIG_COUNT (Git 2.31 or newer); refusing token-bearing argv fallback' >&2
		return 1
	fi

	if GH_TOKEN="$_p_token" gh repo view "$_p_owner/$_p_repo" >/dev/null 2>&1; then
		GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraheader GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $_p_auth" \
			git clone --quiet --depth 1 "https://github.com/$_p_owner/$_p_repo.git" "$_p_dir"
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

	# Create only real directories beneath the temporary clone. Refuse symlinked
	# ancestors so a repository cannot redirect writes outside its work tree.
	for _p_candidate in \
		"$_p_dir/.github" \
		"$_p_dir/.github/workflows" \
		"$_p_dir/contrib" \
		"$_p_dir/contrib/github-tunnel-proxy" \
		"$_p_dir/contrib/github-tunnel-proxy/rotate"; do
		if [ -L "$_p_candidate" ] || { [ -e "$_p_candidate" ] && [ ! -d "$_p_candidate" ]; }; then
			printf 'push_files: refusing unsafe managed-file directory %s\n' "$_p_candidate" >&2
			return 1
		fi
		[ -d "$_p_candidate" ] || mkdir "$_p_candidate" || return 1
	done

	_p_workflow="$_p_dir/.github/workflows/gt-rotate-dispatch.yml"
	_p_helper="$_p_dir/contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs"
	install_managed_file "$WF_SRC" "$_p_workflow" || return 1
	install_managed_file "$JS_SRC" "$_p_helper" || return 1

	(
		cd "$_p_dir"
		git add .github/workflows/gt-rotate-dispatch.yml contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs
		if git diff --cached --quiet; then
			printf '  = %s/%s already up to date\n' "$_p_owner" "$_p_repo"
			exit 0
		fi
		git -c user.name='gt-rotate-bot' -c user.email='gt-rotate-bot@users.noreply.github.com' \
			commit --quiet -m 'chore(gt-rotate): install multi-account rotation control-plane workflow'
		GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraheader GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $_p_auth" \
			git push --quiet -u origin "HEAD:refs/heads/$BRANCH"
		printf '  + pushed the workflow to %s/%s (%s)\n' "$_p_owner" "$_p_repo" "$BRANCH"
	)

	if [ "$SHARE_POOL" = '1' ]; then
		_p_secret="$GT_TOKENS_JSON"
	else
		_p_secret="$(node -e 'const t = JSON.parse(process.env.GT_TOKENS_JSON || "{}"); const k = process.argv[1]; if (typeof t[k] !== "string" || !t[k]) { console.error("GT_TOKENS_JSON has no token for label " + k); process.exit(2); } process.stdout.write(JSON.stringify({ [k]: t[k] }));' "$_p_label")" || return 1
	fi
	# stdin pipe: no temporary secret file is ever created.
	printf '%s' "$_p_secret" | GH_TOKEN="$_p_token" gh secret set GT_TOKENS_JSON \
		--repo "$_p_owner/$_p_repo" >/dev/null
	if [ "$SHARE_POOL" = '1' ]; then
		printf '  * secret GT_TOKENS_JSON stored for %s/%s (the whole pool)\n' "$_p_owner" "$_p_repo"
		printf '  ! share-pool: this repository now holds every token in the pool\n'
	else
		printf '  * secret GT_TOKENS_JSON stored for %s/%s (one account: %s)\n' "$_p_owner" "$_p_repo" "$_p_label"
	fi

	# Execution opt-in for this repository. Without this variable the pushed
	# workflow skips every scheduled run, so a freshly created repository cannot
	# start rotating accounts on its own.
	if [ "${ENABLE_ROTATION:-0}" = '1' ]; then
		if GH_TOKEN="$_p_token" gh variable set GT_ROTATE_ENABLED --body true --repo "$_p_owner/$_p_repo" >/dev/null 2>&1; then
			printf '  * rotation enabled for %s/%s (GT_ROTATE_ENABLED=true)\n' "$_p_owner" "$_p_repo"
		else
			printf '  ! %s/%s: could not set the repository variable GT_ROTATE_ENABLED (needs repo scope or Variables write); the repository stays disabled for scheduled runs\n' "$_p_owner" "$_p_repo" >&2
			return 1
		fi
	else
		printf '  - rotation stays disabled for %s/%s: scheduled runs are skipped until the repository variable GT_ROTATE_ENABLED=true is set (re-run with --enable-rotation)\n' "$_p_owner" "$_p_repo"
	fi

}

printf 'source: %s\nrepository: %s (%s), branch %s%s\n' \
	"$SOURCE_DIR" "$REPO_NAME" "$VISIBILITY" "$BRANCH" "$([ "$DRY_RUN" = '1' ] && printf ' [dry-run]' || true)"
if [ "$SHARE_POOL" = '1' ]; then
	printf 'warning: --share-pool is enabled; every target repository secret will contain all account tokens\n'
fi
if [ "$DRY_RUN" = '1' ] && [ "$ENABLE_ROTATION" = '1' ]; then
	printf 'note: with --apply the provisioned repositories would also get the opt-in variable GT_ROTATE_ENABLED=true\n'
fi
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
	# Classic PATs advertise their scopes in a response header; fine-grained and
	# GitHub App tokens do not send it (GitHub enforces those at the call). For
	# a classic token, fail here with the exact missing scope instead of a
	# generic "provisioning failed": repo is needed to create/push and
	# workflow to add files under .github/workflows/.
	scopes="$(GH_TOKEN="$token" gh api -i user 2>/dev/null | tr -d '\r' | sed -n 's/^[Xx]-[Oo][Aa]uth-[Ss]copes:[[:space:]]*//p' | head -n 1 | tr -d ' ')"
	if [ -n "$scopes" ]; then
		missing_scopes=""
		case ",$scopes," in *",repo,"*) ;; *) missing_scopes="$missing_scopes repo" ;; esac
		case ",$scopes," in *",workflow,"*) ;; *) missing_scopes="$missing_scopes workflow" ;; esac
		if [ -n "$missing_scopes" ]; then
			printf '! %s: classic token lacks required scope(s):%s; skipped (needs repo and workflow)\n' "$label" "$missing_scopes" >&2
			skipped=$((skipped + 1))
			continue
		fi
	fi
	printf '. %s -> account %s\n' "$label" "$owner"
	if ( push_files "$owner" "$REPO_NAME" "$token" "$label" ); then
		applied=$((applied + 1))
	else
		printf '! %s: provisioning failed\n' "$label" >&2
		failed=$((failed + 1))
	fi
done

printf '\nsummary: applied=%s skipped=%s failed=%s\n' "$applied" "$skipped" "$failed"
if [ "$DRY_RUN" = '1' ]; then
	printf 'dry-run complete: no repository, branch or secret was changed.\n'
	printf 'preview only: re-run with --apply to provision; add --enable-rotation to opt the new repositories into scheduled runs.\n'
else
	printf 'Provisioned repositories hold the control-plane workflow only; scheduled runs stay skipped until the repository variable GT_ROTATE_ENABLED=true is set. The workflow verifies credentials and does not host a tunnel.\n'
fi
[ "$failed" -eq 0 ] || exit 1
[ "$skipped" -eq 0 ] || exit 1
exit 0
