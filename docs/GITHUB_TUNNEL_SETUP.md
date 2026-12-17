# GitHub Tunnel multi-account rotation - setup guide

This guide covers what a GitHub token needs and how to set up the one-account-
at-a-time rotation on OpenWrt and in GitHub Actions. The rotation is a
control-plane mechanism: on GitHub-hosted Actions it selects and verifies one
account credential per run; it does not host a user-traffic tunnel. Hosting a
persistent tunnel on GitHub-hosted runners is prohibited by the repository
policy (`docs/POLICY_RISK.md`, `contrib/github-tunnel-proxy/README.md`) and by
the GitHub Actions terms. The tunnel itself runs on the router.

## 1. GitHub token permissions

One token per GitHub account, stored in `GT_TOKENS_JSON` on the Actions side
and in `/etc/zirgozar/gt-tokens/<label>` on the router. The router only reads a
token file locally; the token is never sent to the rotation control plane.

| Token type | Permissions needed |
| --- | --- |
| Classic personal access token | scopes `repo` and `workflow` |
| Fine-grained personal access token | **Administration: read/write** (create and administer repositories), **Contents: read/write** (push commits), **Workflows: read/write** (add or update `.github/workflows/*`), **Secrets: read/write** (repository secrets), **Variables: read/write** only when provisioning with `--enable-rotation` (sets `GT_ROTATE_ENABLED`). **Metadata: read** is implied and always granted. |
| GitHub App installation token | the same repository permissions as the fine-grained row |

Why each one is needed:

* **repo / Administration** - `gh repo create` for a missing repository and
  `gh api user` to learn which account a token belongs to.
* **Contents / repository write** - pushing the workflow and the rotator to the
  repository, and letting the workflow save its cache.
* **Workflows** - pushing files under `.github/workflows/`; GitHub rejects
  such a push with "refusing to allow a Personal Access Token to create or
  update workflow" when this permission is missing.
* **Secrets / Actions secrets** - `gh secret set GT_TOKENS_JSON`.
* **Variables** - `gh variable set GT_ROTATE_ENABLED --body true`, only when
  `propagate-github-tunnel.sh --enable-rotation` is used to opt new repositories
  into scheduled runs. Without that flag the repositories stay inert.
* **Actions** permission is implied for repository secrets on fine-grained
  tokens; for an organization repository the token also needs access to that
  organization (and SSO authorisation if the organization enforces SAML).

Classic tokens report their scopes in the `X-OAuth-Scopes` response header.
`propagate-github-tunnel.sh` checks that header and skips a token that lacks
`repo` or `workflow`, with the missing scope named. Fine-grained and GitHub App
tokens do not send that header; GitHub checks their permissions on each call
and the script reports the failure for that account.

## 2. Router-side setup (OpenWrt)

1. Copy `contrib/github-tunnel-proxy/rotate/` to the router and run
   `sh install-gt-rotate.sh /tmp/gt-rotate http://<control-plane>:3000`.
2. Open **Services -> Zirgozar -> GitHub Tunnel** in LuCI (or use UCI).
3. Add one token per account. The label must match the account label the
   control plane returns; tokens are written with mode `0600` and are never
   read back into the browser.
4. Set the control-plane URL, rotate interval, lease TTL and, if the control
   plane requires it, the shared key (`x-gt-key`).
5. Press **Start**. Storing the first token while rotation is enabled starts
   the service and enables it at boot; **Stop** sets `enabled=0`.
6. Check `logread -e gt-rotate` and
   `sh /usr/libexec/zirgozar/gt-rotate-agent.sh status`.

The agent claims one lease at a time, stages the next session under
`/etc/zirgozar/gt/sessions/`, swaps the `current` symlink, runs the reload hook
and warms the session up. Only after that does it retire the previous lease.
A failed stage, hook or warm-up of a later session restores the previous
session. These steps minimise the hand-off gap; they are not a guarantee of
zero interruption.

Offline fallback (control plane unreachable, empty `control_url`, or every
claim rejected): the ring is built from the token files in `token_dir`.
`accounts.list` only overrides the limits of labels that have a token; a label
there without a token file is ignored. The first lease of a run is adopted while
the tunnel is still warming up and is kept while the local tunnel is unreachable;
health failures are charged to the account only after its lease has been healthy
at least once. The page's **Last attempt** row prints the agent's last
claim/adoption outcome and the reason (for example `local · no_lease · control
plane unreachable at http://…; offline ring: no eligible token account
(cooldown, gap or cap)`), and **Next in the ring** names the account the offline
ring would use next. If an account is stuck in a cooldown caused by an earlier
failed attempt, press **Forget learned state** once after fixing the tunnel; the
stored tokens are untouched.

## 3. Control-plane contract

```
POST /api/rotation/claim      {owner, ttlSeconds, idempotencyKey, runId}
     -> 200 {leaseId, expiresAt, account:{label, tokenEnv}}
     -> 429 {retryAfterMs}
POST /api/rotation/report     {leaseId, outcome: success|failure|aborted, error, owner}
POST /api/rotation/heartbeat  {leaseId, ttlSeconds}
```

The claim endpoint must honour `idempotencyKey` for the lease TTL: a retried
claim after a lost response must return the same lease, not consume another
account.

## 4. GitHub Actions setup (credential control plane)

1. Set the repository secret `GT_TOKENS_JSON` to a JSON object that maps each
   label to its token. Use `gh secret set GT_TOKENS_JSON < pool.json` so the
   file content goes through stdin, then delete `pool.json`.
2. Optionally set the repository variable `GT_ACCOUNTS` with per-account
   limits: label, login, priority, minGapSeconds, cooldownSeconds, maxPerHour,
   maxPerDay, jitterSeconds.
3. Run the workflow from the **default branch**: Actions caches are
   branch-scoped, so a run from another branch is refused with a notice.
   Preview first with `workflow_dispatch` input `dry_run=true`; a dry run uses
   `peek`, consumes no account and records no outcome. Then run it without
   `dry_run`.
4. One account per run is selected in strict round-robin. After the last
   account the first one is used again; the same account is never used twice in
   a row while more than one exists.
5. Scheduled runs are guarded for new repositories: the `rotate` job is skipped
   as a whole unless the repository variable `GT_ROTATE_ENABLED` is `true` (set
   by `propagate-github-tunnel.sh --apply --enable-rotation`). Previewing with
   `dry_run=true` is always allowed. For a real manual run in a repository that
   is not enabled, dispatch with the input `confirm=rotate`; otherwise the job is
   skipped. A newly created repository therefore never rotates on its own just
   because the workflow file was pushed there, and a skipped run checks nothing
   out and makes no API call.

## 5. Automatic provisioning of one repository per account

```sh
export GT_TOKENS_JSON='{"alpha":"<token>","bravo":"<token>"}'
# Preview only (the default): nothing is cloned, created, pushed or stored.
sh contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh
# Provision exactly one named account:
sh contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh --only alpha --apply
# Provision every pool label and opt them into scheduled runs:
sh contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh --apply --enable-rotation
```

The script never writes anything unless `--apply` is given (`--dry-run` is
accepted and means preview). Without `--only`, every label in the pool is
provisioned on `--apply`; with `--only alpha,bravo` only those labels are
touched, so a token that merely exists in the pool does not create or clone a
repository by itself. For every selected label the script verifies the token,
creates the repository (private by default), pushes the control-plane workflow
and the rotator, and stores the repository secret `GT_TOKENS_JSON` keyed by that
explicit label. A label is never recovered by searching the pool for a token
value. The workflow pushed into a new repository stays inert for scheduled runs
until `--enable-rotation` sets the repository variable `GT_ROTATE_ENABLED=true`.
`--public` publishes the repository; `--share-pool` puts every token in every
repository secret and is opt-in. Two labels with the same token are warned
about: they are one GitHub account, and the label processed last wins for that
repository.

## 5b. Automatic provisioning from LuCI (official device flow)

No terminal command is needed for a new account. In **Services -> Zirgozar ->
GitHub Tunnel**:

1. Save the public **OAuth client ID** of an OAuth app with the device flow
   enabled. Only this public client ID is stored in UCI
   (`zirgozar_gt_rotate.rotation.oauth_client_id`); no client secret lives on the
   router.
2. Set the target repository name (default `gh-tunnel`, always private), the
   target branch (empty follows the repository default branch), and whether
   `GT_ROTATE_ENABLED=true` and a safe `dry_run=true` verification run should be
   enabled.
3. Enter an account label and click **Connect GitHub account**. The page shows
   the short `user_code` and the `https://github.com/login/device` link. GitHub
   asks the account owner to approve the requested `repo workflow` access; the
   router never sees a password or a 2FA code.
4. A detached worker runs `zgz-gt-provision`: it validates the token with
   `GET /user`, creates a new private repository (or safely reuses an existing
   one), writes only `.github/workflows/gt-rotate-dispatch.yml` and
   `contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs` through the
   Contents API, seals the account token into the `GT_TOKENS_JSON` repository
   secret, optionally sets `GT_ROTATE_ENABLED=true`, confirms GitHub lists the
   workflow, and dispatches a safe dry-run verification whose conclusion is
   shown on the page.

The full Zirgozar project is never cloned or forked into an account repository.
Unrelated files and commits in an existing repository are preserved. A
second label for the same authoritative numeric GitHub account id is refused
with `duplicate_account`; concurrent requests are serialized by a per-account
file lock, so they cannot create multiple repositories. Remove the old label
or reuse it instead. This check includes unverified, running and failed state
records because an interrupted run may already have created the repository.

**One-time opt-in:** enable **Automatic provisioning when a token is stored**
(`auto_provision=1`, off by default) once. After that, saving any new account
token in LuCI queues the same bounded worker automatically; the rpcd call
returns at once. A per-label `mkdir` lock under the runtime directory prevents duplicate jobs,
the job and OAuth state is persisted under `/etc/zirgozar/gt-provision`
(`provision_state_dir`), and the init script resumes queued or pending jobs
after a reboot. The **Provision** button retries a failed job.

Permissions for a fine-grained PAT fallback (when device flow is not used):
Repository creation write (or Administration write where the account/API still
requires it), Contents read/write, Workflows read/write, Secrets read/write,
Variables read/write (only when scheduled rotation is enabled), Actions
read/write (dry-run verification), Metadata read. Classic PATs need `repo` and
`workflow`. Failures are classified (`invalid_token`, `github_rate_limited`,
`missing_permission_secrets`, `missing_permission_workflows`,
`branch_not_found`, `network_dns`, `network_tcp`, `network_tls`, ...), and a
token is never printed, logged, returned to the browser or passed on argv. If
GitHub is unreachable the job records the network error and can be retried when
connectivity returns; no token bypasses filtering, DPI or rate limits.

## 6. Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `refusing to allow a Personal Access Token to create or update workflow` | classic token without `workflow` scope, or fine-grained token without Workflows write | add the scope/permission and re-run |
| `HTTP 403 Resource not accessible by personal access token` on repository creation | classic token without `repo`, or fine-grained token without Repository creation write (or Administration write) | add the scope/permission |
| `HTTP 403 Must have admin rights to Repository` when setting the secret | token without Secrets write (fine-grained) or not the repository owner | add Secrets write or use the owner token |
| Workflow run says the branch is not the default branch | branch-scoped cache guard | run from the default branch |
| LuCI shows `not set yet` for "Next in the ring" | no token account is visible in `token_dir` yet | store a token: the ring is built from the token files in `token_dir` |
| LuCI account row has no anti-ban badge | the label has no token file in `token_dir` | only token labels are part of the ring; `accounts.list` entries without a token are ignored |
| Service running, account stored, but lease/account show none | control plane unreachable and no eligible offline account, or the switch hook / warm-up failed, or a stale cooldown is blocking the account | read the **Last attempt** row: `no_lease` with `offline ring: no eligible token account (cooldown, gap or cap)` means the account is cooling/gapped/capped (press **Forget learned state** once after fixing the tunnel); `not_adopted` names a staging, hook or warm-up problem. The account is only charged for a health failure after its lease has been healthy once. |
| Tunnel shows unreachable while a lease is held | the local tunnel has not answered yet | this is not charged to the account; the lease is kept while the agent keeps probing. Check the local proxy/port (`local_port`, `tunnel_match` or a `health_cmd`) or press **Switch account now** once the tunnel is up. With no lease the Tunnel row shows `—` because no session was started. |
| A new repository's scheduled workflow run is skipped | execution guard: the repository is not opted in | set the repository variable `GT_ROTATE_ENABLED=true` (or re-run propagate with `--apply --enable-rotation`); a manual run can preview with `dry_run=true` or use `confirm=rotate` |
