#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Integrate upstream (dreamboxone/zirgozar) into the target fork with a real
# three-way merge on ONE integration branch. It never rewrites history: no
# force-push, no reset of user work, no blind ours/theirs. On any conflict it
# aborts the merge, leaves every ref untouched and reports precisely.
#
# Environment:
#   UPSTREAM_URL   default https://github.com/dreamboxone/zirgozar.git
#   UPSTREAM_REF   default master          TARGET_BRANCH default master
#   SYNC_BRANCH    default integration/upstream-sync
#   TARGET_REF     override of origin/$TARGET_BRANCH (tests)
#   DRY_RUN=1      merge locally, never push
# Outputs (GITHUB_OUTPUT): status (UP_TO_DATE|MERGED|CONFLICT|PROTECTED_VIOLATION|PUSH_REJECTED),
#                          upstream_sha target_sha branch_changed(true|false) report
# Exit: 0 UP_TO_DATE/MERGED, 1 anything that needs a human.
set -uo pipefail
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/dreamboxone/zirgozar.git}"
UPSTREAM_REF="${UPSTREAM_REF:-master}"
TARGET_BRANCH="${TARGET_BRANCH:-master}"
SYNC_BRANCH="${SYNC_BRANCH:-integration/upstream-sync}"
TARGET_REF="${TARGET_REF:-origin/$TARGET_BRANCH}"
REPORT="${REPORT:-upstream-sync-report.md}"
OUT="${GITHUB_OUTPUT:-/dev/null}"
out() { printf '%s=%s\n' "$1" "$2" >> "$OUT"; }

git config user.name  "${GIT_AUTHOR_NAME:-zirgozar-upstream-sync}"
git config user.email "${GIT_AUTHOR_EMAIL:-upstream-sync@users.noreply.github.com}"

git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "$UPSTREAM_URL"
git remote set-url upstream "$UPSTREAM_URL"
# branches only; never let upstream tags overwrite or add to ours
git fetch --no-tags --quiet upstream "+refs/heads/$UPSTREAM_REF:refs/remotes/upstream/$UPSTREAM_REF" || { echo "::error::cannot fetch upstream"; exit 1; }
git fetch --no-tags --quiet origin "+refs/heads/*:refs/remotes/origin/*" || { echo "::error::cannot fetch origin"; exit 1; }

up_sha="$(git rev-parse "upstream/$UPSTREAM_REF")"
target_sha="$(git rev-parse "$TARGET_REF")"
out upstream_sha "$up_sha"; out target_sha "$target_sha"

report() { # status detail
	{
		echo "# Upstream synchronization report"
		echo
		echo "| Item | Value |"; echo "|---|---|"
		echo "| Status | **$1** |"
		echo "| Upstream | \`$UPSTREAM_URL\` @ \`$up_sha\` |"
		echo "| Target | \`$TARGET_BRANCH\` @ \`$target_sha\` |"
		echo "| Integration branch | \`$SYNC_BRANCH\` @ \`${head_sha:-n/a}\` |"
		echo "| Commits behind upstream | ${behind:-0} |"
		echo "| Commits ahead of upstream (target-specific) | ${ahead:-0} |"
		echo "| Files changed by the sync | ${nfiles:-0} |"
		echo
		[ -z "${2:-}" ] || { echo "$2"; echo; }
		if [ -n "${files:-}" ]; then echo "<details><summary>Modified files</summary>"; echo; echo '```'; printf '%s\n' "$files" | head -n 300; echo '```'; echo "</details>"; fi
	} > "$REPORT"
	[ -z "${GITHUB_STEP_SUMMARY:-}" ] || cat "$REPORT" >> "$GITHUB_STEP_SUMMARY"
	out report "$REPORT"
}

read -r ahead behind < <(git rev-list --left-right --count "$TARGET_REF...upstream/$UPSTREAM_REF")
# ---- nothing to do
if git merge-base --is-ancestor "upstream/$UPSTREAM_REF" "$TARGET_REF"; then
	echo "UP TO DATE: $TARGET_REF already contains upstream/$UPSTREAM_REF ($up_sha)"
	out status UP_TO_DATE; out branch_changed false; head_sha="$target_sha"
	report UP_TO_DATE "The target already contains every upstream commit. Nothing to integrate."
	exit 0
fi

# ---- the single integration branch: reuse it when it exists, never recreate it
if git show-ref --verify --quiet "refs/remotes/origin/$SYNC_BRANCH"; then
	git checkout -q -B "$SYNC_BRANCH" "origin/$SYNC_BRANCH"
	echo "reusing existing $SYNC_BRANCH @ $(git rev-parse --short HEAD)"
else
	git checkout -q -B "$SYNC_BRANCH" "$TARGET_REF"
	echo "creating $SYNC_BRANCH from $TARGET_REF"
fi
start_sha="$(git rev-parse HEAD)"

merge_in() { # ref message
	git merge-base --is-ancestor "$1" HEAD && return 0
	git merge --no-ff --no-edit -m "$2" "$1" >/dev/null 2>"$REPORT.merge.err" && return 0
	conflicts="$(git diff --name-only --diff-filter=U)"
	git merge --abort 2>/dev/null || git reset -q --merge
	git reset -q --hard "$start_sha"      # only our own, unpushed merge attempt
	return 1
}

head_sha="$start_sha"
if ! merge_in "$TARGET_REF" "Merge $TARGET_BRANCH into $SYNC_BRANCH"; then
	out status CONFLICT; out branch_changed false
	report CONFLICT "Merging \`$TARGET_BRANCH\` into the integration branch conflicted (the branch holds work that disagrees with the target). Conflicting files:

\`\`\`
$conflicts
\`\`\`
Nothing was pushed. Resolve manually on \`$SYNC_BRANCH\`."
	echo "::error::conflict merging $TARGET_BRANCH into $SYNC_BRANCH"; exit 1
fi
if ! merge_in "upstream/$UPSTREAM_REF" "Merge upstream $UPSTREAM_REF ($(git rev-parse --short "upstream/$UPSTREAM_REF")) into $SYNC_BRANCH"; then
	out status CONFLICT; out branch_changed false
	report CONFLICT "Three-way merge of upstream \`$up_sha\` conflicted. Conflicting files (diagnostics only; nothing was pushed, every ref is unchanged):

\`\`\`
$conflicts
\`\`\`
Resolve semantically (never blind ours/theirs) in a local clone:

\`\`\`
git fetch origin upstream && git checkout -B $SYNC_BRANCH origin/${SYNC_BRANCH#origin/} 2>/dev/null || git checkout -B $SYNC_BRANCH $TARGET_REF
git merge upstream/$UPSTREAM_REF   # fix the conflicts, run the tests, commit, push
\`\`\`"
	echo "::error::upstream merge conflicts: $(echo "$conflicts" | tr '\n' ' ')"; exit 1
fi
head_sha="$(git rev-parse HEAD)"
files="$(git diff --name-status "$TARGET_REF"...HEAD)"; nfiles="$(printf '%s\n' "$files" | grep -c .)"

# ---- target-specific features must survive
violations=""
while IFS= read -r p; do
	case "$p" in ''|'#'*) continue ;; esac
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		git cat-file -e "$TARGET_REF:$f" 2>/dev/null || continue
		git cat-file -e "HEAD:$f" 2>/dev/null || violations="$violations$f
"
	done < <(git ls-tree -r --name-only "$TARGET_REF" | grep -F -- "$p" | awk -v p="$p" 'index($0,p)==1')
done < .github/upstream-sync-protected.txt
if [ -n "$violations" ]; then
	git reset -q --hard "$start_sha"
	out status PROTECTED_VIOLATION; out branch_changed false
	report PROTECTED_VIOLATION "The merge result would delete target-specific files:

\`\`\`
$violations\`\`\`
Nothing was pushed."
	echo "::error::merge would delete protected target-specific files"; exit 1
fi

# ---- cheap static gate before anything is published (the full suite runs in CI)
bad=""
for f in $(git diff --name-only "$TARGET_REF"...HEAD --diff-filter=AM); do
	case "$f" in
		*.sh) sh -n "$f" 2>/dev/null || bad="$bad$f (sh syntax)
" ;;
		*.py) python3 -m py_compile "$f" 2>/dev/null || bad="$bad$f (python syntax)
" ;;
		*.js) command -v node >/dev/null && { node --check "$f" 2>/dev/null || bad="$bad$f (js syntax)
"; } ;;
	esac
done
find . -name __pycache__ -type d -prune -exec rm -rf {} + 2>/dev/null
if [ -n "$bad" ]; then
	git reset -q --hard "$start_sha"; out status CONFLICT; out branch_changed false
	report CONFLICT "The merge result fails static syntax checks:

\`\`\`
$bad\`\`\`"
	echo "::error::merged files fail syntax checks"; exit 1
fi

if [ "$head_sha" = "$start_sha" ]; then
	out status UP_TO_DATE; out branch_changed false
	report UP_TO_DATE "The integration branch already contains upstream \`$up_sha\`."
	exit 0
fi

if [ "${DRY_RUN:-}" = 1 ]; then
	echo "DRY RUN: merge is clean ($nfiles files); not pushing"
	out status MERGED; out branch_changed false
	report MERGED "Dry run: the merge is clean and passed the protected-file and syntax gates. Not pushed."
	exit 0
fi

# ---- publish without force: a rejected (non fast-forward) push is a stop signal
if ! git push origin "HEAD:refs/heads/$SYNC_BRANCH" 2>"$REPORT.push.err"; then
	out status PUSH_REJECTED; out branch_changed false
	report PUSH_REJECTED "Pushing \`$SYNC_BRANCH\` was rejected (someone pushed to it meanwhile). No force-push is attempted.

\`\`\`
$(tail -n 5 "$REPORT.push.err")
\`\`\`"
	exit 1
fi
out status MERGED; out branch_changed true
report MERGED "Upstream \`$up_sha\` was merged (three-way) into \`$SYNC_BRANCH\` and pushed without force. A pull request and a full CI run follow; merging happens only after that run succeeds."
echo "MERGED: $SYNC_BRANCH @ $head_sha"
