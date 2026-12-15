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
| Fine-grained personal access token | **Administration: read/write** (create and administer repositories), **Contents: read/write** (push commits), **Workflows: read/write** (add or update `.github/workflows/*`), **Secrets: read/write** (repository secrets). **Metadata: read** is implied and always granted. |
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
A failed stage, hook or warm-up restores the previous session. These steps
minimise the hand-off gap; they are not a guarantee of zero interruption.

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

## 5. Automatic provisioning of one repository per account

```sh
export GT_TOKENS_JSON='{"alpha":"<token>","bravo":"<token>"}'
sh contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh --dry-run
sh contrib/github-tunnel-proxy/rotate/propagate-github-tunnel.sh --repo gh-tunnel
```

For every label the script verifies the token, creates the repository (private
by default), pushes the control-plane workflow and the rotator, and stores the
repository secret `GT_TOKENS_JSON` keyed by that explicit label. A label is
never recovered by searching the pool for a token value. `--public` publishes
the repository; `--share-pool` puts every token in every repository secret and
is opt-in. Two labels with the same token are warned about: they are one GitHub
account, and the label processed last wins for that repository.

## 6. Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `refusing to allow a Personal Access Token to create or update workflow` | classic token without `workflow` scope, or fine-grained token without Workflows write | add the scope/permission and re-run |
| `HTTP 403 Resource not accessible by personal access token` on repository creation | classic token without `repo`, or fine-grained token without Administration write | add the scope/permission |
| `HTTP 403 Must have admin rights to Repository` when setting the secret | token without Secrets write (fine-grained) or not the repository owner | add Secrets write or use the owner token |
| Workflow run says the branch is not the default branch | branch-scoped cache guard | run from the default branch |
| LuCI shows `not set yet` for the ring | no local rotation journal yet | start the service or wait for the first lease |
| LuCI account row has no anti-ban badge | `accounts.list` labels differ from token labels | use the same labels in `accounts.list` |
