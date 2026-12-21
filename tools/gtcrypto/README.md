# OpenWrt GitHub Tunnel envelope crypto helper

`zgz-gt-crypto` is a Go helper for the experimental v2 session envelope and opt-in GitHub App account provisioning. It contains a bounded HTTPS GitHub API/OAuth client for account management; it does not start or maintain a tunnel. The crypto implementation uses the vendored Go `x/crypto` and `x/sys` BSD-3-Clause modules; their licenses are shipped under `/usr/share/doc/zirgozar/`.

## Commands

Generate a fresh X25519 identity. The private key is persisted as canonical unpadded base64url in a new mode-0600 file; the public key is the only output:

```sh
/usr/libexec/zirgozar/zgz-gt-crypto keygen /etc/zirgozar/gt-client.key
```

Open an already-fetched v2 envelope, binding it to the expected session ID and current expiry. The decrypted payload (with `commandKey` removed) and HMAC command key are atomically stored as separate mode-0600 files. Stdout contains only the session ID and expiry metadata:

```sh
/usr/libexec/zirgozar/zgz-gt-crypto open \
  /etc/zirgozar/gt-client.key SESSION_ID /tmp/gt/envelope.json \
  /etc/zirgozar/gt-session.json /etc/zirgozar/gt-command.key
```

The opener checks canonical base64url, exact envelope fields/version/algorithm/session ID, X25519-HKDF-SHA256-AES-256-GCM authentication, command-key encoding, payload JSON, and `endsAt`. Key and output files are rejected when symlinked, non-regular, accessible to group/other users, or located in a group/world-writable directory. The caller remains responsible for fetching the envelope over an approved authenticated path, durable replay protection, expiry scheduling, and cleaning up prior session state.

The envelope commands are cryptographic primitives, **not** a complete OpenWrt tunnel client. They do not invoke the HMAC signer, dispatch commands, configure Xray, or establish an end-to-end data path. The separate GitHub provisioning commands below implement Device Flow and repository management; they do not provide tunnel transport. Do not present this as production-ready without target-device and permitted-host acceptance.

The deterministic test vector is generated independently with Node.js `crypto` and verifies the exact X25519/HKDF/AES-GCM envelope protocol emitted by `contrib/github-tunnel-proxy/agent/seal.mjs`.

## GitHub App account management

The account-management commands are intended for the router's detached service and LuCI RPC, not direct use with credentials on the command line:

```sh
zgz-gt-crypto github status
zgz-gt-crypto github connect [LABEL]
zgz-gt-crypto github provision LABEL
zgz-gt-crypto github diagnose LABEL
zgz-gt-crypto github retry LABEL
zgz-gt-crypto github disconnect LABEL
zgz-gt-crypto github once
zgz-gt-crypto github worker
```

The application owner must register a GitHub App, enable Device Flow and configure its repository permissions. The user must approve each account at `https://github.com/login/device`; the public client ID is set through UCI, and private keys/client secrets are never required in LuCI. `GT_GITHUB_CLIENT_ID`, `GT_PROVISION_AUTO`, `GT_PROVISION_REPO`, `GT_PROVISION_BRANCH`, `GT_PROVISION_PRIVATE`, `GT_PROVISION_ROTATE`, `GT_PROVISION_ROOT`, `GT_TOKEN_DIR`, `GT_PROVISION_SOURCE`, `GT_GITHUB_PROXY`, `GT_GITHUB_INTERFACE` and `GT_GITHUB_TIMEOUT` are environment settings supplied by the service/RPC. Access and refresh credentials are private persistent state; status output deliberately redacts them.

Provisioning owns only the managed workflow and rotator script; it preserves unrelated files, verifies GitHub identity and account ownership, and checks the workflow/run/managed job and named steps. The App verification step uses GitHub's built-in token; the legacy PAT verification dispatch is a real one-account run (`confirm=rotate`, `dry_run=false`) that previews, picks an account, verifies that token with `gh api user`, reports the outcome and saves the rotation cursor. No manual input or repository variable is needed, and the forced label still follows all anti-ban rules. Verification succeeds only when the pick, the credential check and the outcome report all ran; a pick that ends with nothing eligible is not counted as a verified credential, and the worker retries with a fresh dispatch and backoff instead of reporting success. When the repository already had a preserved `GT_TOKENS_JSON` secret, the dispatch does not force the job's own label, because that pool may be keyed by another label of the same account and forcing it fails with exit 5 (`missing_token`); the repository's own pool then selects the account. It does not validate an App user token or a tunnel, and it never hosts user traffic. The router's local tunnel and offline fallback remain independent. No real GitHub account or workflow is touched by tests.

An authorized connect job resumes provisioning after transient failures without asking for another device code. The default branch reported by each repository is kept per job; `GT_PROVISION_BRANCH` is the fallback when GitHub has not reported one. A public random `request_id` is passed to the managed workflow and appears in its run name, so an unrelated manual dispatch cannot be mistaken for the router's verification run. A rejected dispatch is resent on retry; a network/5xx response is ambiguous, so the worker first searches for the same request ID and resends after 30 seconds if it is absent. An accepted dispatch is not resent while GitHub is indexing the run.

In legacy PAT mode, an existing `GT_TOKENS_JSON` secret is never overwritten. The first attempt stops with `existing_secret_unmodified`; GitHub cannot reveal its contents. Pressing **Keep existing secret and retry** explicitly acknowledges it and continues without replacing it. The dispatch keeps PAT verification mode and `confirm=rotate`. A freshly created or previously verified pool forces the requested account label; a preserved pool secret omits it so the repository's own pool selects the account instead of failing on a label that pool does not hold. The workflow runs the real pick, credential check and outcome report steps, and the managed check verifies those named steps, not the secret's plaintext or an end-to-end tunnel.
