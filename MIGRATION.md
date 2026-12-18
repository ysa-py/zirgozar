# Migration notes — PR #22 + PR #21 unified branch

This change is backward compatible for existing configurations and callers.

## From PR #22 or older branch
1. **Brain location**: the optional crate moved from `tools/zgz-brain` to `zgz-brain` and packaging/build scripts now reference `zgz-brain`. The binary still installs as `/usr/libexec/zirgozar/zgz-brain` through `package/zgz-brain`.
2. **Brain UCI**: existing top-level `brain_enabled` is still honored by `zgz_brain_enabled()`; the shipped configuration uses a `config brain 'brain'` section (`option enabled '0'` by default). No manual migration is required.
3. **Shell Brain commands**: PR #22 scripts/tools using `analyze`, `lkg mark|observe|status`, and legacy positional `doctor [--json] <dir>` keep working through `zgz-brain/src/compat.rs`; explicit `doctor --json --config …` remains the modular Brain doctor.
4. **LuCI**: the existing `github_tunnel` and `doctor` RPC/ACL remain; `brain` and `brain_action` are added. Brain is disabled by default; UI shows installed/absent cleanly when binary is missing.
5. **Boot recovery**: `zirgozar-brain-recover` is installed and enabled by package post-install so startup LKG checks run even when `brain.enabled=0`.

## Provisioning behavior changes
- On a new or existing repository with a custom target branch, the managed workflow and rotator helper are written and verified on the **default branch first**, then the target branch. `workflow_dispatch` cannot work otherwise.
- A differing file at the workflow path without both markers (`Zirgozar managed file` and `managed-by: zirgozar-github-tunnel`) fails with `workflow_owned_by_user`; unrelated files are never removed.
- Existing repository visibility is never converted. `private` requests require a private repository; a `public` request may reuse an existing private one. Visibility is stored in the provisioning job so a pending Device Flow job does not lose it when configuration changes.
- A repository refresh interrupted before the new access/refresh pair is saved is treated as consumed: the account is marked for reauthorization instead of replaying a single-use refresh token.

## Rollback
The branch is additive/stacked; revert the branch or individual commits to return to PR #22 `287f6abe…`. Original PR #21/#22 branches were not rewritten. Token/account state written by the new journal path is private and cleared on the next successful refresh or reauthorization.
