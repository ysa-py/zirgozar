# Changelog / یادداشت‌های انتشار

## Post-merge hardening for PR #36 (2026-12-22)

- Unify the account-label contract at 64 characters across the LuCI page, the rotator, the shell ring, the router agent, the dispatch workflow, the propagator and zgz-brain: a whole 64-character label now plans, shows and rotates instead of reading "no eligible account right now".
- Refuse credential-shaped labels (the dispatcher's CREDENTIAL_RE shapes) everywhere a label is accepted; gt-rotate-local-rr.sh now validates zgz-brain plan answers structurally (literal top-level ok:true in any key order or whitespace) and degrades to the deterministic shell fallback on forgery.
- Zero-echo hardening: position-based refusal messages in propagate-github-tunnel.sh and the agent, sanitized section/option names in luci.zirgozar refusals, credential-shaped lease-id rejection in the agent.
- The shell fallback plan now reports effective_gap_seconds and cooldown_seconds like the Rust planner (six-hour cooldown cap); the LuCI brain card shows gap and cooldown advice alongside jitter.
- New label-contract test suite (cross-surface drift lint, 64/65-character regression, brain-JSON forgery matrix, non-echo invariants) plus Rust unit and CLI tests for credential-shaped labels.

## Unified PR #22 follow-up (2026-12-18)

- Integrate complete modular Rust Brain from PR #21 (`zgz-brain/`) with PR #22 shell compatibility (`analyze`, `lkg`, legacy `doctor`), LuCI view/RPC/ACL/menu and FA/RU/ZH translations.
- Install and enable `zirgozar-brain-recover` for independent boot-time LKG recovery; keep `brain.enabled=0` default.
- Harden `tools/gtcrypto`: managed workflow deployed/verified on default and target branches, `workflow_owned_by_user`/`workflow_default_branch_missing` errors, all workflow jobs must be completed and successful/skipped, job-persisted repository visibility with no existing-repo conversion, and interrupted single-use refresh journal.
- Fix `gt_capture` wedged-helper termination delay; add deterministic tests.
- Add unified integration/evidence docs, Persian summary, SBOM inventory and `scripts/bootstrap-dev-env.sh`.


Zirgozar publishes human-readable Persian and English release notes for users in [GitHub Releases](https://github.com/dreamboxone/zirgozar/releases). Version-specific source notes are maintained in [the release notes directory](.github/release-notes/README.md). The release workflow checks both languages before publishing.

زیرگذر تغییرات هر نسخه را به فارسی و انگلیسی در بخش Releases منتشر می‌کند. فهرست زیر به یادداشت رسمی نسخه‌ها ارجاع می‌دهد؛ متن اصلی در همان صفحه انتشار نگهداری می‌شود.

## Recent published releases

- [v5.9.19-r2](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.19-r2) — 2026-12-10
- [v5.9.19-r1](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.19-r1) — 2026-12-10
- [v5.9.18-r2](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.18-r2) — 2026-12-09
- [v5.9.18-r1](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.18-r1) — 2026-12-09
- [v5.9.17-r5](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.17-r5) — 2026-12-08
- [v5.9.17-r4](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.17-r4) — 2026-12-08
- [v5.9.17-r2](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.17-r2) — 2026-12-08
- [v5.9.17-r1](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.17-r1) — 2026-12-08
- [v5.9.15-r1](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.15-r1) — 2026-12-06
- [v5.9.12-r10](https://github.com/dreamboxone/zirgozar/releases/tag/v5.9.12-r10) — 2026-12-03

See the [complete release archive](https://github.com/dreamboxone/zirgozar/releases) for older versions and upgrade guidance. Security reporting: [SECURITY.md](SECURITY.md).


## PR #23 production follow-up — 2026-12-19

- Restore PR #21 multi-path GitHub API/OAuth transport with bounded direct/proxy/VPN/interface selection, independent path health, cooldown, hysteresis and recovery.
- Add a constrained `zgz-gt-provision` compatibility executable alias over the existing hardened `zgz-gt-crypto` binary; support durable Device Flow start, account-scoped polling/local App refresh, safe PAT import and connectivity diagnostics.
- Persist legacy job configuration and public App client ID across worker restart; preserve target repository default-branch behavior and clear pending device credentials on terminal failure.
- Refuse legacy OAuth App credential conversion, unsafe custom workflow/API/state paths, forced early refresh and legacy `GT_TOKENS_JSON` Actions-secret refresh. GitHub App credentials remain local.
- Add regression tests and update parity, migration, audit, production acceptance and release evidence documents.
- Release remains `NOT_PRODUCTION_READY`: current-head CI was queued; no policy-permitted router-side session client or actual traffic data plane is present, and live GitHub/hardware verification remains unperformed.
