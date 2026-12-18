# zgz-gt-provision — GitHub Tunnel account onboarding helper

`zgz-gt-provision` is the small Go helper behind the LuCI **Connect GitHub
account** and **automatic provisioning** flow. It has three jobs:

1. **GitHub App device flow by default** (`github_app_device_flow`; official
   GitHub flow, public App client ID only, no App private key on the router).
   It requests only `offline_access`; permissions come from the GitHub App
   registration. The legacy `legacy_oauth_app` provider remains selectable and
   requests `repo workflow offline_access` with a separate OAuth App client ID;
   old pending state/tokens without a provider stay legacy. Show `user_code` and
   `https://github.com/login/device`, poll until the account owner approves, and
   store the access token, rotating refresh token and both expiry timestamps in
   `/etc/zirgozar/gt-tokens/<label>.pair` (canonical versioned generation, mode
   `0600`) plus legacy mirror files. `refresh` performs the official
   device-flow refresh grant (client ID + refresh token, no client secret),
   writes a crash journal before the exchange, atomically replaces the pair,
   and reports `reauth_required` for expired/revoked/rotated grants.
2. **Idempotent repository provisioning** through the GitHub REST API:
   validate the token with `GET /user`, create a private repository (or reuse an
   existing one), deploy only `.github/workflows/gt-rotate-dispatch.yml` and
   `contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs` with the Contents
   API, upload `GT_TOKENS_JSON` as a sealed repository secret (libsodium
   `crypto_box_seal`), optionally set `GT_ROTATE_ENABLED=true`, confirm the
   workflow is listed, and dispatch a safe `dry_run=true` verification run and
   read its conclusion.

The full Zirgozar project is never cloned or forked into the target repository.
Unrelated files, branches and commits in an existing repository are untouched.

## Commands

```sh
zgz-gt-provision device-start -label alpha -client-id <public-client-id> \
  -state-dir /etc/zirgozar/gt-provision -token-dir /etc/zirgozar/gt-tokens \
  -repo gh-tunnel -branch main \
  -workflow /usr/share/zirgozar/gt-provision/gt-rotate-dispatch.yml \
  -rotator /usr/share/zirgozar/gt-provision/gh-account-rotator.mjs
zgz-gt-provision device-poll  -label alpha -state-dir /etc/zirgozar/gt-provision
zgz-gt-provision provision -label alpha -token-file /etc/zirgozar/gt-tokens/alpha ...
zgz-gt-provision refresh -label alpha -state-dir /etc/zirgozar/gt-provision \
  -token-dir /etc/zirgozar/gt-tokens -update-secret
zgz-gt-provision connectivity   # probes explicit GT_PATHS_JSON paths, prints status
```

Verification dispatches `dry_run=true` with a unique 32-hex `operation_id`
input and requires the run title `GitHub Tunnel rotation [operation_id]`, exact
`workflow_dispatch` event (empty/wrong events are rejected), exact branch and
commit SHA, a valid timestamp after the dispatch, a new run ID not present in
the pre-dispatch snapshot, `completed` status and conclusion `success`.

`GT_PATHS_JSON` (optional UCI `github_paths_json`) accepts an explicit array of
trusted paths: `direct`, `proxy` (explicit HTTP/HTTPS proxy URL), `vpn` or
`interface` (explicit interface name), optional address family `4`/`6`, priority
and authorized `https://` probe URL. The manager distinguishes DNS, TCP, TLS,
HTTP, authentication, rate-limit and remote-endpoint failures, uses bounded
scores with cooldown/hysteresis to avoid flapping, redacts proxy credentials and
never disables TLS verification or inserts a public proxy.

The router backend runs these in the detached, lock-protected
`gt-provision.sh` worker; rpcd returns immediately.

## Repository policy, branches and durable state

* `-visibility private|public` (UCI `provision_visibility`) defaults to
  `private`. Existing repositories are never converted: the helper reads the
  real `private` field and fails with `visibility_mismatch` when it differs from
  policy. State records actual owner, repository name, visibility, match result,
  target branch, branch-initialized and created/reused flags.
* For a newly created repository with a custom `-branch`, the helper reads the
  verified default-branch commit and creates `refs/heads/<branch>` from it,
  verifies the new ref, then deploys files. An already-created branch is
  accepted idempotently and never force-updated. An ordinary existing
  repository with a missing branch fails with `branch_not_found`.
* Every provisioning phase transition is persisted atomically with file and
  directory fsync. A state-write failure sets `STATE_PERSISTENCE_FAILED`; the
  helper exits non-zero and a retry reconciles existing GitHub state instead of
  claiming success. Symlinked state directories/files are rejected.
* One repository receives only its own account credential (`{label: token}`).
  Multiple authorized accounts use separate private repositories; the local
  agent/offline round-robin selects among local tokens for the router lease,
  while each repository's Actions secret never carries another account's token
  and never carries a refresh token.

## Files and privacy

* Public status is written atomically to `/etc/zirgozar/gt-provision/oauth-<label>.json`
  and `provision-<label>.json`. These files never contain a token, device code or
  repository secret value.
* The pending device code lives only in `oauth-<label>.secret.json` (mode `0600`)
  and is removed after the exchange.
* Tokens are read by the helper from mode-0600 files, never passed on argv,
  never printed and never put in a URL. Public refresh status is written to
  `token-<label>.json` without token material. Refresh tokens are never placed
  in the Actions repository secret; after a refresh `-update-secret` replaces
  `GT_TOKENS_JSON` with the fresh access token so scheduled runs never depend
  on an expired secret.
* Errors are classified (`network_dns`, `network_tcp`, `network_tls`,
  `invalid_token`, `github_rate_limited`, `missing_permission_<scope>`, ...)
  and redacted before they reach the state file.

## Permissions

For a fine-grained personal access token (fallback when the device flow cannot
be used): **Repository creation: write** (or **Administration: write** where the
account/API still requires it), **Contents: read/write**, **Workflows:
read/write**, **Secrets: read/write**, **Variables: read/write** when scheduled
rotation is enabled, **Actions: read/write** for the dry-run verification, and
**Metadata: read**. Classic PATs need `repo` and `workflow`.

## Build and tests

```sh
cd tools/gtprovision && go test -race -count=1 ./...
```

The tests use a local `httptest` GitHub mock for the full provisioning and device
flow, and open the sealed secret with the recipient private key to verify the
libsodium sealed-box layout. No real token or repository is used.

This helper is a provisioning client, not a tunnel server and not a bypass for
censorship, DPI or GitHub rate limits. If the GitHub endpoint is unreachable, the
job stays queued/failed with a classified network error and can be retried when
connectivity returns.

## Version 6.0 behaviour (workflow prerequisite and visibility)

- The managed workflow `.github/workflows/gt-rotate-dispatch.yml` and the
  rotator helper are deployed to the repository default branch **and** to the
  selected execution branch. Both files are verified against the local content
  hash on both branches. GitHub accepts `workflow_dispatch` only when the
  workflow exists on the default branch, so a missing or mismatched
  default-branch workflow fails with `workflow_default_branch_missing` before
  any dispatch. The verification run must finish `success` and every job must
  be completed with `success` or `skipped`.
- The workflow file carries `# managed-by: zirgozar-github-tunnel`. An existing
  workflow that differs and does not carry the marker (and is not recorded as
  previously deployed for the same account/repository) is user-owned: it is
  refused with `workflow_owned_by_user` and never overwritten. Repeated runs
  create no content commits; interrupted deployments resume idempotently.
- `device-start` accepts `-visibility private|public` (default `private`). The
  value is validated, stored in the private pending OAuth file, survives a
  reboot, defaults to `private` for legacy pending files, and is passed to
  `runProvision`. Existing repositories never change visibility; a mismatch
  fails with `visibility_mismatch`.
- Tests: `provision_branch_visibility_test.go` (workflow/branch/visibility/Device
  Flow integration) and `multi_account_test.go` (three-identity isolation).
