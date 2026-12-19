# Assumptions and operator constraints

Updated: 2026-12-20
Repository: ysa-py/zirgozar
Baseline PR #23 HEAD: 6e284f8fc259f5707f620514d5bc2e083f994206
Work branch: feat/zirgozar-phase0-audit-ci

1. PR #23 remains the canonical integration base; work occurs only on the feat branch and is proposed back without merging PR #23.
2. PR #21, #22 and #23 stay open/unmerged. Do not edit master, force-push, delete branches or rewrite history.
3. Existing UCI defaults and user settings must be preserved. New features default disabled unless a safe existing design requires otherwise; no install-time network bootstrap is introduced.
4. GitHub OAuth Device Flow consent is the only expected interactive user approval. The App owner must still configure the public client ID and any required private App secret/signing key outside source control; no secret is copied into chat, repo, workflow logs or artifacts.
5. No GitHub token, private key, release signing key, AUTOFIX_PAT or AI_API_KEY is available to this session. Live-owner tests requiring them are NOT RUN until the owner uses a separate OWNER-SETUP process.
6. GitHub Actions may run repository-related CI, build, test and publication tasks only. It will not be used as a persistent VPN/data-plane relay or as a way to rotate around runner minutes, rate limits, billing or provider enforcement.
7. F11 requires a separately authorized endpoint whose provider terms explicitly permit target traffic and whose identity key can be provisioned securely. No such endpoint contract or credential is available in this repository session; real data-plane implementation/verification is blocked. Do not invent a free host or claim guaranteed zero recurring cost.
8. Cached sessions may support only their documented validity period and revocation model; no design can guarantee that an unavailable endpoint, expired credential, unreachable GitHub API and unreachable rendezvous all recover automatically during a total blackout.
9. The 25.12 QEMU run from 2026-12-19 validates x86_64 OpenWrt package installation and RPC only. It does not validate Gale/IPQ4019, ARMv7 resource use, Iran carrier DPI or a working tunnel.
10. The Psiphon-reverse + Tor-chain failure has not been reproduced with the real router and real upstream carriers in the evidence reviewed. Existing test/test-aether.sh uses a fake Aether executable to validate argv/ports only; it is not runtime/egress evidence.
11. OpenWrt 24.10 validation must use a supported 24.10.x release image and the IPK/opkg package path. Do not infer this from APK tests or package-build success.
12. The no-mock-in-production scan must scope only files actually shipped or executed in production. Test fixtures and fake endpoints remain under test directories and must not be copied into packages.
13. SIMULATED (netem/nftables) is reserved for controlled CI network emulation. It cannot be labelled as real Iranian DPI behavior.
14. ARMv7 Gale is treated as a low-resource target only after exact device identity and hardware test output are available; host or x86_64 QEMU memory/CPU figures are not substituted for device measurements.
15. For evidence, a CI status is attached only to the exact source SHA. Artifact summary.txt must be retrieved verbatim; absence of that artifact means the user's summary-artifact acceptance criterion is not satisfied.
16. No zero downtime, zero cost, fully automatic recovery or works under blackout guarantee is accepted without measured end-to-end evidence and an explicit provider availability/terms contract.