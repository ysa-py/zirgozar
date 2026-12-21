# GitHub Tunnel archive alignment

## Scope and pre-flight

The supplied `cloud-tunnel-main.tar.gz` was inspected before repository changes. It contains 45 archive members (39 regular files, six directories). No absolute paths, parent traversal entries, symlinks, or hardlinks were present.

The source bundle is retained under `contrib/github-tunnel-proxy/` as an isolated experimental code and regression-test bundle. It is not a supported production router data plane. The original archive's GitHub-hosted workflow ran a 345-minute persistent session and is **not** restored. The safe `.github/workflows/gt-rotate-dispatch.yml` is the repository's bounded control-plane credential check; it does not start the agent, cloudflared, Psiphon, VPN Gate, Xray, or a user-traffic relay.

The encrypted `sessions/*.json` runtime payload from the archive is deliberately not copied into Git. Session envelopes are per-run runtime state, not reusable source/test fixtures, and must not be published in repository history.

## Alignment matrix

| Archive member group | Repository location | Integration |
|---|---|---|
| `agent/*.mjs` | `contrib/github-tunnel-proxy/agent/` | Preserved as experimental source; syntax and regression tests run from the nested Node package. |
| `rotate/*` | `contrib/github-tunnel-proxy/rotate/` | Preserved shell, local round-robin, watchdog, UCI defaults, init scripts and Actions rotator source. |
| `test/*.test.mjs` | `contrib/github-tunnel-proxy/test/` | Preserved Node test suite, including policy, crypto, retry, relay, concurrency and rotation regressions. |
| `package.json` | `contrib/github-tunnel-proxy/package.json` | Owns the Node 22 syntax and regression commands; no root-level package manifest is required. |
| `.github/workflows/gt-rotate-dispatch.yml` | `.github/workflows/gt-rotate-dispatch.yml` | Replaced by the policy-bounded control-plane workflow. The 345-minute session-launch workflow remains excluded. |
| Encrypted `sessions/*.json` | Not committed | Runtime credential/session material is excluded from Git history. |
| OpenWrt package references | `package/zirgozar/Makefile` | All rotation script/config source paths point to the preserved `contrib/` tree. |
| Runner CI | `.github/workflows/test-github-tunnel-runner.yml` | Runs `npm run check`, `npm test`, plus the repository integration/packaging regression. |
| Compatibility baseline | `compat/inventory.py` | Recognizes the intentional source relocation from legacy root paths to `contrib/`; encrypted session payloads are explicitly treated as non-source state. |

## Verified failure classes addressed

- The current package Makefile referenced `rotate/gt-rotate-agent.sh` and related root paths that no longer existed after the source bundle was moved. Those paths now resolve under `contrib/github-tunnel-proxy/rotate/`.
- `compat/inventory.py` attempted to read the old root UCI config path and raised `FileNotFoundError`. Its source lookup now points to the preserved contrib tree, and its compatibility check understands the documented relocation rather than treating a move as a deletion.
- The runner Actions workflow previously ran npm commands from the repository root even though the package manifest belongs with the contrib bundle. It now runs in the nested package and separately executes the root integration test.
- The previous root-level workflow integration test referred to missing `agent/`, `rotate/`, and root `package.json` paths. It now verifies the actual contrib-to-package-to-workflow contract.
- The persistent tunnel-launch workflow is not reintroduced; automated policy tests reject long-lived tunnel launch patterns.

## Test evidence and boundaries

The Node package uses only Node's built-in test runner. The nested workflow checks all runner modules and executes the regression suite. The repository integration test verifies the Makefile mappings and the workflow's policy boundary.

A GitHub Actions result on the new commit is required before claiming that CI is green. This source bundle does not prove a full router-side GitHub Tunnel data plane: there is no verified router network client that fetches/opens a session, persists replay state, signs commands, connects Xray to the session, and routes router TCP/UDP/DNS end-to-end.

No physical Google WiFi AC-1304/IPQ4019 test, ARM Cortex-A7 runtime/resource test, RF/ISP DPI test, or real Tor/Psiphon/Aether composite-route acceptance is claimed by this change.
