# zgz-gt-provision — GitHub Tunnel account onboarding helper

`zgz-gt-provision` is the small Go helper behind the LuCI **Connect GitHub
account** and **automatic provisioning** flow. It has two jobs:

1. **OAuth device flow** (official GitHub flow, public client ID only, no client
   secret on the router): request a device code, show `user_code` and
   `https://github.com/login/device`, poll until the account owner approves, and
   store the access token in `/etc/zirgozar/gt-tokens/<label>` with mode `0600`
   (directory `0700`, atomic rename).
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
```

The router backend runs these in the detached, lock-protected
`gt-provision.sh` worker; rpcd returns immediately.

## Files and privacy

* Public status is written atomically to `/etc/zirgozar/gt-provision/oauth-<label>.json`
  and `provision-<label>.json`. These files never contain a token, device code or
  repository secret value.
* The pending device code lives only in `oauth-<label>.secret.json` (mode `0600`)
  and is removed after the exchange.
* Tokens are read by the helper from the mode-0600 token file, never passed on
  argv, never printed and never put in a URL.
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
