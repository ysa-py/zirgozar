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

## Review of the proposed 35-minute Actions dispatch (2026-12-21)

The second proposed variant changes the runner lifetime to:

| Setting | Proposed value | Actual effect |
|---|---:|---|
| `timeout-minutes` | `5` | GitHub cancels the entire job after five minutes. |
| `KEEP_ALIVE_MINUTES` | `35` | The agent's internal deadline is 35 minutes, but it cannot outlive the job. |
| Effective maximum session | 5 minutes | The requested session is cut short by 30 minutes. |

The earlier 25/335-minute variant has the same defect: the job ends after 25 minutes, not 335. Raising the job timeout to 35 would resolve only the arithmetic mismatch; it would not make a GitHub-hosted runner an approved host for a personal/general user-traffic tunnel.

There are additional integration mismatches:

- The proposed sparse checkout uses `agent`, but the preserved source is under `contrib/github-tunnel-proxy/agent/`. The current CI package and working-directory contract must be respected.
- The agent publishes a sealed runtime session to `sessions/<session_id>.json` through the GitHub Contents API. That requires repository write permission. The existing dispatch workflow deliberately has only `contents: read`; broadening it to `contents: write` solely to host the tunnel would cross the current control-plane boundary.
- The proposed `actions/checkout@v4` is a floating tag, while this repository's runner CI requires full 40-character action commit pins.
- `SLOT`, `GT_SLOT_A/B/C`, and `EXITS` are runtime controls consumed by the experimental agent. Their presence does not provide a router-side network client or prove end-to-end TCP/UDP/DNS routing.

GitHub's Additional Product Terms effective August 27, 2026 state that, regardless of runner type, Actions must not be used for activities that place a disproportionate burden on GitHub servers; they also limit GitHub-hosted runner activity to work related to the associated software project's production, testing, deployment, or publication. A personal user-traffic relay is not a project CI task. The Actions documentation separately sets a six-hour maximum for a GitHub-hosted job; that technical ceiling is not permission to use a runner as a tunnel host.

Accordingly, the active dispatch workflow remains a bounded, read-only control-plane credential check. The proposed session inputs and long-running agent invocation are not merged into it. No workflow, source file, or existing feature is removed by this review. A future compliant runtime would need a separately authorized execution host and a complete, verified router client; it cannot be created by YAML composition alone.

Official references:
- https://docs.github.com/en/site-policy/github-terms/github-terms-for-additional-products-and-features
- https://docs.github.com/en/actions/reference/limits
- https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax

## Preservation of the user's 5/35-minute workflow values

The complete user-supplied `github-tunnel-v2` YAML has been retained at the end of `.github/workflows/gt-rotate-dispatch.yml` as a commented reference block. In particular, both original values remain unchanged and verbatim: `timeout-minutes: 5` and `KEEP_ALIVE_MINUTES: '35'`. The inputs `session_id`, `client_pub`, `xray_version`, `slot`, `exits`, the three slot-secret references, and the original agent command are preserved in that same comment block.

This is preservation, not activation: comments are ignored by the Actions YAML parser. The live workflow above the block remains the existing 10-minute, `contents: read` control-plane job. The 5-minute job timeout and 35-minute internal deadline remain mutually inconsistent if activated; the job would be cancelled before the requested session deadline. The integration test explicitly verifies both that the requested lines remain in the file and that none of the commented tunnel wiring becomes executable workflow configuration.
