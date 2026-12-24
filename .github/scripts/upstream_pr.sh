#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Open or update the ONE synchronization pull request, make sure the full CI run
# exists for its exact head commit, and merge only after that run succeeded.
set -uo pipefail
BR="${SYNC_BRANCH:-integration/upstream-sync}"; BASE="${TARGET_BRANCH:-master}"
OUT="${GITHUB_OUTPUT:-/dev/null}"; S="${GITHUB_STEP_SUMMARY:-/dev/null}"
res() { printf 'result=%s\n' "$1" >> "$OUT"; printf '\n**Pull request stage: %s** — %s\n' "$1" "$2" | tee -a "$S"; }

if [ "${DRY_RUN:-}" = 1 ]; then res NOT_APPLICABLE "dry run: no pull request, no CI dispatch, no merge"; exit 0; fi
pr="$(gh pr list --head "$BR" --base "$BASE" --state open --json number -q '.[0].number // empty')"
case "${STATUS:-}" in
	MERGED|UP_TO_DATE) : ;;
	*) res BLOCKED "synchronization status is '${STATUS:-unknown}'; no pull request is opened or merged"; exit 0 ;;
esac
if [ -z "$pr" ] && [ "$STATUS" = UP_TO_DATE ]; then res NOT_APPLICABLE "already synchronized and no pull request is waiting"; exit 0; fi

git fetch --no-tags -q origin "$BR" || { res BLOCKED "integration branch does not exist on origin"; exit 0; }
sha="$(git rev-parse "origin/$BR")"
title="Sync upstream dreamboxone/zirgozar ($(git rev-parse --short "upstream/master" 2>/dev/null || echo latest))"
body="$(cat upstream-sync-report.md 2>/dev/null || echo 'See the Upstream synchronization workflow run.')"
if [ -z "$pr" ]; then
	git merge-base --is-ancestor "origin/$BR" "origin/$BASE" && { res NOT_APPLICABLE "the integration branch is already contained in $BASE"; exit 0; }
	pr="$(gh pr create --base "$BASE" --head "$BR" --title "$title" --body "$body" | sed 's#.*/##')" || { res MERGE_FAILED "could not open the pull request"; exit 0; }
	echo "opened PR #$pr"
else
	gh pr edit "$pr" --title "$title" --body "$body" >/dev/null && echo "updated PR #$pr"
fi

# CI for exactly this commit: reuse an existing run, otherwise dispatch one (test-only: no release)
find_run() { gh run list --workflow release.yml --branch "$BR" --event workflow_dispatch --limit 20 \
	--json databaseId,headSha,status,conclusion -q "[.[]|select(.headSha==\"$sha\")][0] // empty"; }
run="$(find_run)"
if [ -z "$run" ]; then
	gh workflow run release.yml --ref "$BR" -f publish_release=false -f validate_release_notes=false || { res CI_FAILED "could not dispatch the CI run"; exit 0; }
	for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do sleep 10; run="$(find_run)"; [ -n "$run" ] && break; done
fi
[ -n "$run" ] || { res CI_FAILED "the CI run did not appear"; exit 0; }
id="$(printf '%s' "$run" | python3 -c 'import json,sys;print(json.load(sys.stdin)["databaseId"])')"
echo "CI run: https://github.com/${GITHUB_REPOSITORY:-}/actions/runs/$id"
for _ in $(seq 1 120); do   # up to two hours
	st="$(gh run view "$id" --json status,conclusion -q '.status+" "+(.conclusion // "")')"
	case "$st" in completed*) break ;; esac
	sleep 60
done
case "$st" in
	"completed success")
		if gh pr merge "$pr" --merge --match-head-commit "$sha" --subject "Merge upstream sync (PR #$pr)"; then res MERGED "CI run $id succeeded; PR #$pr merged into $BASE"
		else res MERGE_FAILED "CI succeeded but the merge was refused (branch protection or a newer commit)"; fi ;;
	completed*)
		marker="<!-- sync-ci-failed:$sha -->"
		grep -qF "$marker" < <(gh pr view "$pr" --json comments -q '.comments[].body') || \
			gh pr comment "$pr" --body "$marker
CI run [$id](https://github.com/${GITHUB_REPOSITORY:-}/actions/runs/$id) concluded \`${st#completed }\`. The pull request was **not** merged. No AI repair agent is configured for this repository, so a maintainer must inspect the run's CI/CD audit summary and fix the integration branch."
		res CI_FAILED "CI run $id concluded '${st#completed }'; PR #$pr left open and unmerged" ;;
	*) res PENDING "CI run $id is still '$st' after two hours; PR #$pr stays open and is re-evaluated by the next scheduled run" ;;
esac
