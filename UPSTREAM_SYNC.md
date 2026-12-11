# Upstream synchronization

`ysa-py/zirgozar` is a fork of `dreamboxone/zirgozar` with its own history and features (profile
orchestration, weighted routing, per-profile DNS gate, CI/CD gates). This document describes the
mechanism that keeps the fork current **without losing any of that**.

## How it works (`.github/workflows/upstream-sync.yml`)

Runs every three hours (`17 */3 * * *`) and on demand (*Actions → Upstream synchronization → Run workflow*,
optional `dry_run`). One run does, in order:

1. `.github/scripts/upstream_sync.sh` fetches `upstream/master` (branches only, never upstream tags).
2. **Up to date?** If `master` already contains upstream, it reports `UP_TO_DATE` and stops. No branch, no PR.
3. Otherwise it reuses (or creates, from `master`) the single branch **`integration/upstream-sync`** and
   performs a real three-way `git merge --no-ff` of `master` and then `upstream/master`. History is preserved;
   there is no rebase, reset of pushed work, `-X ours/theirs` or force-push.
4. **Conflict?** The merge is aborted, nothing is pushed, every ref is unchanged, the report lists the
   conflicting files and the run fails so the owner is notified (`CONFLICT`).
5. **Protected features.** `.github/upstream-sync-protected.txt` lists target-specific paths
   (`zgz-profile`, `profiles.js`, `docs/profiles.md`, `docs/pr1-reconciliation.md`, `test/test-profile-*`,
   `test/profile-weight-measure.py`, …). A merge that would delete any of them is rejected (`PROTECTED_VIOLATION`).
6. A static gate (`sh -n`, `py_compile`, `node --check` on changed files) runs before anything is published.
7. The branch is pushed **without force**; a rejected push stops with diagnostics (`PUSH_REJECTED`).
8. `.github/scripts/upstream_pr.sh` opens **or updates the one** pull request
   (found by head branch, so no duplicates), makes sure a full *Build and release packages* run exists for the
   PR's exact head commit (it dispatches one with `publish_release=false` – a sync can never publish), waits for it
   and **merges only if that run concluded `success`** (the run includes the mandatory tests, the Xray live
   smoke test, all architecture builds and the skipped-step audit). `--match-head-commit` makes the merge fail
   if the branch moved meanwhile.
9. If the run fails, the PR stays open and unmerged and gets one comment (idempotent via a marker).

The run summary and the `upstream-sync-report` artifact contain: upstream SHA, target SHA, status, commits
ahead/behind, modified files, conflicts, CI run link and the pull-request stage result.

### Status vocabulary

| Status | Meaning | Run result |
|---|---|---|
| `UP_TO_DATE` | nothing new upstream | green |
| `MERGED` | merged and pushed to the integration branch | green (PR stage decides the rest) |
| `CONFLICT` | three-way merge or static gate failed; nothing pushed | red |
| `PROTECTED_VIOLATION` | would delete a target-specific file; nothing pushed | red |
| `PUSH_REJECTED` | branch moved concurrently; no force attempted | red |
| PR stage `MERGED` / `PENDING` / `CI_FAILED` / `MERGE_FAILED` / `BLOCKED` / `NOT_APPLICABLE` | what happened to the pull request | red only for `CI_FAILED`, `MERGE_FAILED` |

## Idempotency

* One branch, one PR: re-running changes nothing when nothing changed; new upstream commits are merged
  *into the same branch* and the same PR is updated.
* A CI run is reused for the same head SHA; the failure comment is posted once per SHA.
* `concurrency: upstream-sync` (no cancel) serializes runs.

## Required GitHub configuration

| Item | Needed for | Notes |
|---|---|---|
| Actions → Workflow permissions: **Read and write**, and *Allow GitHub Actions to create and approve pull requests* | PR creation by `GITHUB_TOKEN` | repository setting |
| Secret `UPSTREAM_SYNC_TOKEN` (optional) | PRs/pushes that should themselves trigger `push`/`pull_request` workflows | fine-grained PAT or GitHub App token: Contents, Pull requests, Actions = write. Without it the built-in token is used and CI is started by explicit `workflow_dispatch`, which works with `GITHUB_TOKEN`. |
| Secret `ZGZ_RELEASE_APK_KEY` | **only** for real releases | must match `build/keys/zirgozar.pem`; never used by test runs or syncs |
| Branch protection on `master` (optional) | stricter review | if it requires reviews the final merge is refused and reported `MERGE_FAILED` |

## Failure handling and AI repair

GitHub Actions cannot repair arbitrary programming defects by itself, and this repository does **not** claim
that it can. When a sync cannot be merged cleanly or CI fails, the system preserves everything, writes the
exact report and refuses to merge. No AI repair agent is configured here; if you add one (for example a coding
agent that watches PRs labelled `upstream-sync`), it must act on the integration branch through a normal
commit and still pass the same CI gate before the merge step runs.

## Manual recovery

```sh
git fetch origin upstream
git checkout -B integration/upstream-sync origin/integration/upstream-sync || git checkout -B integration/upstream-sync origin/master
git merge upstream/master        # resolve semantically, run: sh test/run.sh, commit
git push origin integration/upstream-sync
```

A recoverable backup of `master` taken before the first integration is `backup/master-before-upstream-sync-20261211`.
