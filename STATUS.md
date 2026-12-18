# Status — unified Zirgozar branch

Base: PR #22 branch `arena/49ca3e6a-zirgozar` (`287f6abeffbc3828ce2617a9e65dbac4dac91d28`), follow-up branch `fix/zirgozar-pr22-production-completion`.
PR #21 remains at `28ef3343c1b00d970782229181a1633b6d1ef92d`; `master` remains `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`.

| Area | Status | Summary |
|---|---|---|
| Unified Brain | IMPLEMENTED / UNIT_TESTED | complete `zgz-brain/`, compatibility commands, static musl x86_64 release built |
| Provisioning hardening | IMPLEMENTED / UNIT_TESTED / MOCK_GITHUB_VERIFIED | default + target branch workflow verification, visibility persistence, refresh journal, user-owned workflow refusal |
| Capture RPC fix | IMPLEMENTED / UNIT_TESTED / INTEGRATION_TESTED | full Node suite 122/122; focused regression repeated |
| LKG / doctor / recovery | IMPLEMENTED / UNIT_TESTED | shell tests and init recovery tests pass with Rust Brain available |
| OpenWrt packaging | SOURCE_REVIEWED / PARTIAL | package consistency tests pass; no SDK/IPK/QEMU here |
| Real GitHub | BLOCKED | requires App credentials and account-owner consent |
| Local tunnel data path | NOT_IMPLEMENTED in this policy-gated bundle / BLOCKED | control-plane and crypto/envelope tests pass; no router client/tunnel data path exists to validate |
| Physical router / real network | NOT_TESTED | no device/access |
| CI for new branch | NOT_TESTED / BLOCKED | push performed if authorized; no new workflow run observed at report time |
| Follow-up PR | BLOCKED unless API credentials available | branch push via connected Git; PR API creation requires authorization |

See `TEST-REPORT.md` for exact commands, counts and limitations.
