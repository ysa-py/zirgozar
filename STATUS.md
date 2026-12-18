# Status — unified Zirgozar branch

Base: PR #22 branch `arena/49ca3e6a-zirgozar` (`287f6abeffbc3828ce2617a9e65dbac4dac91d28`), follow-up branch `fix/zirgozar-pr22-production-completion`.
PR #21 remains at `28ef3343c1b00d970782229181a1633b6d1ef92d`; `master` remains `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`.

| Area | Status | Summary |
|---|---|---|
| Unified Brain | IMPLEMENTED / UNIT_TESTED | complete `zgz-brain/`, compatibility commands, static musl x86_64 release built |
| Provisioning hardening | IMPLEMENTED / UNIT_TESTED / MOCK_GITHUB_VERIFIED | default + target branch workflow verification, visibility persistence, refresh journal, user-owned workflow refusal |
| Capture RPC fix | IMPLEMENTED / UNIT_TESTED / INTEGRATION_TESTED | full Node suite 122/122; focused regression repeated |
| LKG / doctor / recovery | IMPLEMENTED / UNIT_TESTED | shell tests and init recovery tests pass with Rust Brain available |
| OpenWrt packaging | CI_VERIFIED for 27-architecture build matrix / local package consistency UNIT_TESTED | CI run 50377692373 built all 27 matrix packages and passed test/release-gate; no local QEMU system boot |
| Real GitHub | BLOCKED | requires App credentials and account-owner consent |
| Local tunnel data path | NOT_IMPLEMENTED in this policy-gated bundle / BLOCKED | control-plane and crypto/envelope tests pass; no router client/tunnel data path exists to validate |
| Physical router / real network | NOT_TESTED | no device/access |
| CI for new branch | CI_VERIFIED for code commit de54b8d | Brain run 50377692210 (3/3) and Build/release run 50377692373 (34/34 jobs, 39/39 checks) passed |
| Follow-up PR | BLOCKED | branch pushed and CI verified; GitHub PR create API returned HTTP 401 (no GH_TOKEN/GITHUB_TOKEN); create stacked PR from compare URL or provide auth |

See `TEST-REPORT.md` for exact commands, counts and limitations.
