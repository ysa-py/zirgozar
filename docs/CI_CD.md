# CI/CD reference

All workflows live in `.github/workflows/`. Third-party actions are pinned to commit SHAs; default token
permission is `contents: read` and jobs add only what they need.

## `release.yml` — *Build and release packages*

Triggers: every push, pull request, version tag `v*`, and **manual** (`workflow_dispatch`).

### Manual inputs

| Input | Default | Effect |
|---|---|---|
| `publish_release` | `false` | `true` *requests* a release. It is published only if the release gate passes (below). Unticked ⇒ `NO RELEASE REQUESTED — Build and testing only.` |
| `validate_release_notes` | `false` | validate the real Persian + English notes without publishing. Unticked and no release ⇒ `NOT APPLICABLE — This is a test-only execution.` |
| `overwrite_existing` | `false` | allow `publish_release` to replace an already existing release for the same version (duplicate-tag prevention otherwise blocks) |

### Jobs

| Job | Needs | Runs | Purpose |
|---|---|---|---|
| `security` | – | always | reusable `security.yml` (secret scan, dependency/static checks) |
| `test` | – | always | plan (`ci_control.sh plan`), superseded-run cancellation report, release-notes check, Go/JS/Python/shell suites, profile suites, IPv6/nft namespaces, ucode DNS translation, sing-box/lx/patterniha, informational live-subscription check |
| `live-smoke` | `test` | **exactly once** per run, x86_64 | `build/live-smoke.sh`: resolve + download the official Xray, verify ELF x86-64 and exec bit, generate config with `zgz-mkconfig`, `xray run -test`, start the real process, ports 1082/1053/10853 listening, statistics API answers `outbound>>>proxy>>>traffic`, SIGTERM stop with ports released; diagnostics artifact on failure |
| `build` ×30 | `test`, `security` | always | one per OpenWrt architecture (matrix in the workflow): Amnezia importer, APK build + **signature verification**, IPK build, content/permission/version checks, APK≡IPK file-set comparison, unified-package migration. No x86_64 binary is executed on other architectures. |
| `release-gate` | `test`, `security`, `live-smoke`, `build` | always (unless cancelled) | assembles + verifies the release tree on **every** run (all architectures present, naming, `SHA256SUMS -c`), then decides `PUBLISH ALLOWED` / `BLOCKED` / `RELEASE NOT REQUESTED` and states why |
| `release` | all above | only when the gate says `PUBLISH ALLOWED` | ARM soft-float cores, assemble, **provenance attestation** + `gh attestation verify`, publish |
| `ci-summary` | all | always | job table in the six-state vocabulary + skipped-step audit; fails on any unexplained skip |

### Release gate (all must hold, else `BLOCKED`, run fails)

1. A release was requested: version tag push, push to `master` whose commit message starts with `Release `, or manual `publish_release=true`.
2. `test`, `security`, `live-smoke` and **every** architecture build concluded `success` (a *skipped* prerequisite is a failure).
3. The tag equals `v<VERSION>-r<RELEASE>` from `build/packages.inc.sh`; manual publishing only from `master` or a `v*` tag.
4. No release with that tag exists (unless `overwrite_existing=true`).
5. Real Persian **and** English notes exist and assemble (`build/release-notes.sh`).
6. Artifacts verified; the APKs were signed with `ZGZ_RELEASE_APK_KEY` whose public half equals `build/keys/zirgozar.pem`
   (test runs use a throw-away key and still verify signatures).
7. The `ZGZ_RELEASE_APK_KEY` secret is configured. If a release is requested without it, the `plan` step
   reports `BLOCKED — package signing`, **all architectures still build and verify with an ephemeral test
   key** (so one missing secret no longer turns 30 build jobs red), and the release gate fails once with the
   single reason *"the ZGZ_RELEASE_APK_KEY repository secret is not configured"*. (Run #104 was exactly this
   case: `publish_release=true` without the secret.)
   `ci-summary` then reports that one cause as **BLOCKED** (verdict *PASSED with BLOCKED release*) instead of
   raising the same error a second time, and the per-architecture jobs write a plain log line rather than
   30 identical annotations. Runs #104 and #108 were exactly this case: `publish_release=true` without the secret.

### One-time release-key setup (needed once per fork)

A fork cannot sign with the upstream author's private key, so the first release from a fork needs its own
key pair. This is the only manual step, because it creates the trust anchor your users will install:

```sh
ZGZ_REPLACE_TRUST_ANCHOR=yes sh tools/make-release-key.sh ~/zgz-key   # writes build/keys/zirgozar.pem
gh secret set ZGZ_RELEASE_APK_KEY --repo <owner>/<repo> < ~/zgz-key/zirgozar-release.key
git add build/keys/zirgozar.pem && git commit -m 'Release signing: fork public key' && git push
```

Back the private key up somewhere safe and delete the local copy. `tools/make-release-key.sh` never prints the
private key, never overwrites one, and refuses to replace the committed public key without
`ZGZ_REPLACE_TRUST_ANCHOR=yes` (replacing it means existing users must add the new key).

Secret scanning uses the pinned gitleaks CLI (version + SHA-256 in `security.yml`), not `gitleaks-action`,
which still targets the deprecated Node.js 20 runtime. `.gitleaks.toml` extends the default ruleset and
attaches path-plus-exact-value allowlists to the single `generic-api-key` rule for the reviewed non-secret
fixtures; the clean and synthetic-positive controls run with that config, so an over-broad allowlist fails
the job instead of silently disabling detection. `.gitleaksignore` remains only for historical fingerprints.

Go helpers are gated by `.github/workflows/go-checks.yml` (push/PR paths `tools/**`): `gofmt -l`/`gofmt -d`
must find no unformatted file, then `go vet ./...` and `go test -race -count=1 ./...` run for both
`tools/amnezia` and `tools/gtcrypto`. `release.yml` repeats the gates and requires `prebuilt/x86_64/xray` to
exist after `build-core.sh` instead of letting the probe silently skip. `.github/workflows/gt-rotate-dispatch.yml`
is a control-plane credential check; it never hosts a tunnel and a dry run (`peek`) never writes rotation state.

### Skipped-step audit (what run #78 looked like, and what replaced it)

| Original skip (run #78) | Classification | Now |
|---|---|---|
| `test` › *Stop superseded builds on master* | legitimate conditional, but silent | always runs, prints `NOT APPLICABLE` unless a push to master; uses `cancel` (not `force-cancel`), failures are warnings, not `\|\| true` |
| `test` › *Check Persian and English release notes* | release-only, silent | always runs; `NOT APPLICABLE — This is a test-only execution.` or a real validation |
| 29× `build` › *Fetch Xray…* / *Start it for real* | architecture-specific (x86_64 binary) but placed in the matrix | moved to the single `live-smoke` job; matrix jobs print `NOT APPLICABLE` with the reason |
| `release` job skipped | release-only, unexplained | `release-gate` explains on every run; `ci-summary` verifies the skip is the explained one |

`.github/scripts/ci_audit.py` allow-lists only failure-only diagnostics steps; anything else skipped fails the run.

### Status vocabulary
`PASSED`, `FAILED`, `NOT RUN`, `NOT APPLICABLE`, `BLOCKED`, `RELEASE NOT REQUESTED`.

### Live subscription check
Informational (external data). Entries refused by the official core for FinalMask `merge` are re-tested with the
Xray-patterniha core that Zirgozar's `find_xray` selects for them; the report separates *explained by core selection*
from *external-data problems*. Deterministic coverage is mandatory: `test-xray-merge-mask.sh`, `test-finalmask-check.sh`,
`test-patterniha.sh`, `test-config*.sh`.

## Other workflows

| Workflow | Trigger | Permissions | Notes |
|---|---|---|---|
| `upstream-sync.yml` | every 3 h, manual | contents/pull-requests/actions: write (job only) | see `UPSTREAM_SYNC.md` |
| `security.yml` | call from release, weekly, manual | contents/pull-requests: read | |
| `codeql.yml` | push master, PR, weekly | `security-events: write` (job) | |
| `fuzz.yml` | push master, PR, weekly | contents: read | |
| `scorecard.yml` | push master, weekly | read-all + job-level write for SARIF | |
| `coverage.yml` | PR, push master | contents: read | |
| `download-badge.yml` | every 6 h, release published, manual | contents: write | commits `.github/badges/downloads.svg` only |
| `dependabot.yml` | weekly | – | GitHub Actions and the Go module in `tools/amnezia` |

## Secrets

`ZGZ_RELEASE_APK_KEY` (release signing, release runs only), `UPSTREAM_SYNC_TOKEN` (optional, see `UPSTREAM_SYNC.md`).
`GITHUB_TOKEN` is used otherwise. No key or token is ever written to a file or log.
