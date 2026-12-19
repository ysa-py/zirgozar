# Zirgozar feature parity and acceptance map

Audit base: 44ae15271b72295aa3f8cfb4ef82e3d6f796cadb
Canonical PR: #23, OPEN/unmerged on fix/zirgozar-pr22-production-completion.
Work branch: feat/zirgozar-phase0-audit-ci, based on the exact PR #23 head.
Method: source and regression-test inspection. PRESENT means source and a named acceptance test were found. PARTIAL means implementation exists but a requested behavior or acceptance dimension is missing. ABSENT means no implementation was found in the reviewed tree. Fake services in test directories are simulation, not real provider or network evidence.

## F1–F23

| F-ID | Status | Source evidence (file:line) | Existing test / evidence | Missing acceptance or work |
|---|---|---|---|---|
| F1 Self-healing supervisor | PARTIAL | package/zirgozar/files/zgz-lkg:46-90; package/zirgozar/files/zgz-profile:685-790; package/zirgozar/files/zirgozar-brain-recover.init:4-8,59-80 | test/test-lkg.sh; test/test-profile-monitor.sh | LKG and bounded restart/recovery exist. One end-to-end procd crash-loop/reboot/corruption test and exponential backoff+jitter proof are not evidenced. |
| F2 Carrier health/failover | PARTIAL | package/zirgozar/files/zgz-profile:566-650,685-790,1000-1170; package/zirgozar/files/zirgozar.config:97-160 | test/test-profile-monitor.sh; test/test-profile-health.sh | Complete-route probes, fail threshold, quarantine and recovery exist. Score is explicitly reported, not used as the balancing decision; carrier-level TTFB/handshake/loss and real carrier acceptance need work. |
| F3 Adaptive anti-DPI engine | PARTIAL | zgz-brain/src/bandit.rs:1-46; zgz-brain/src/classifier.rs:1-45; zgz-brain/src/probe/mod.rs:1-80; zgz-brain/src/config.rs:13-69 | .github/workflows/rust-brain.yml; test/test-probe.sh; test/test-probe-coreless.sh | Deterministic discounted-UCB and bounded classifier/probes exist, not Thompson sampling. No automatic profile-parameter adaptation or opt-in anonymous aggregate sharing. Brain/probes default off. |
| F4 GitHub App provisioning | PARTIAL | tools/gtcrypto/provision.go; tools/gtcrypto/store.go; contrib/github-tunnel-proxy/rotate/gt-rotate-agent.sh; LuCI github_tunnel.js | tools/gtcrypto/provision_test.go; tools/gtcrypto/legacy_cli_test.go; .github/workflows/test-github-tunnel-runner.yml | Device Flow, durable jobs, repo provisioning and revocation path have source/mock coverage. Real owner consent, private repo provisioning, real dispatch and real App revoke are NOT RUN pending owner authorization and App secret. |
| F5 Safe apply | PARTIAL | zgz-brain/src/apply.rs:1-9,23-60,203-217; zgz-brain/src/config.rs:37-69 | Rust unit tests in apply.rs; .github/workflows/rust-brain.yml | Staged validation, persistent journal, timed confirmation, rollback and lock exist as optional Brain apply. Normal shell/Xray router config path is not yet demonstrated using this adapter on real OpenWrt. |
| F6 Verified updates | PARTIAL | package/zirgozar/files/zgz-delta; zgz-delta-plan; zgz-cores; build/build-apk.sh | test/test-unified-update.py; test/test-package-install.sh; test/test-package-publish.sh | Delta/package hashes and APK signing/attestation exist in parts. Unified signed manifest/minisign key rotation, anti-rollback floor, signed revoke manifest, signed IPK acceptance and service-start rollback are not demonstrated. |
| F7 Leak protection | PARTIAL | package/zirgozar/files/zirgozar-killswitch.init:9-25; zgz-dns:7-22,48-72,109-165; zirgozar.config:145-160 | test/test-dns-firewall.py; test/test-profile-ipv6.sh; test/test-profile-dnsgate.sh | DNS isolation, DNS fail-fast, firewall guard, IPv6 policy and kill-switch code exist. Combined TCP+UDP/DNS/IPv6 packet-capture leak test and signed-update first-start kill-switch scenario are missing. |
| F8 Bootstrap under blocking | PARTIAL | package/zirgozar/files/zgz-aether:470-520; package/zirgozar/files/psiphon-server-entries; Aether bridge/relay settings | test/test-aether.sh; test/test-aether-v240.js | Bundled Psiphon entries and Tor bridge settings exist. Actual obfs4/snowflake/meek availability and automatic fallback order under total blackout are not verified for target binaries. |
| F9 Diagnostics | PARTIAL | package/zirgozar/files/zgz-doctor:1-31; zgz-brain/src/privacy.rs:1-180; zgz-profile health/status | test/test-lkg.sh; Rust privacy unit tests; test/test-profile-health.sh | Offline JSON doctor and redaction helpers exist. One-click bounded export bundle, rotated structured JSON logs and integrated Persian error catalog are not evidenced. |
| F10 Network impairment harness | ABSENT | No tc netem scenario or impairment matrix found under test/ or .github/workflows/ | No dedicated test scenario found | Add CI-only scenarios for port block, SNI RST, throttling, DNS poisoning and UDP/QUIC drop. Label results SIMULATED (netem/nftables). |
| F11 GitHub Tunnel data plane | ABSENT | tools/gtcrypto/README.md:3,17-23; tools/gtcrypto/main.go:105-161,184-290 | Envelope primitive tests and HMAC signer tests are not tunnel acceptance | No router session fetcher, pinned endpoint identity, durable replay window, renewal scheduler, TCP mux, UDP relay, Xray/Aether outbound, fw4 ready gate or DNS traffic forwarding. Persistent user-traffic relay on GitHub Actions is not an allowed architecture; use only a separately authorized provider permitting the traffic. |
| F12 Multi-account rotation | PARTIAL | tools/gtcrypto/provision.go; tools/gtcrypto/store.go; contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs; gt-rotate-agent.sh | rotate.test.mjs; rotate-hardening.test.mjs; tools/gtcrypto/provision_test.go | Account-scoped provisioning/rotation helpers exist, but no verified policy-permitted sequential user-traffic session scheduler, usage governor or zero-downtime endpoint migration. Never rotate to evade limits. |
| F13 Smart split routing | PARTIAL | zirgozar.config:31-67,600-620; zgz-geo:7-45; zgz-clients-firewall; zgz-acl-tunnel | test/test-country-routing.sh; test/test-acl-l2tp.sh; test/test-acl.sh; test/test-geo-integrity.sh; dual-version guest QEMU custom scenario | Geo direct rules and per-source ACL/MAC/IP matching exist. Optional per-file SHA-256 and detached usign verification are restored, but empty defaults leave authenticity unchecked until an administrator configures a trusted key/digest; guest SSID tunnel-only/rate-limited acceptance is still absent. |
| F14 Signed hot-reloadable profile packs | ABSENT | No signed profile-pack loader, manifest or rollback path found | No dedicated scenario found | Need signed profile schema, signature key rotation, safe hot reload, rollback and budgeted acceptance. |
| F15 DPI reachability classifier | PARTIAL | zgz-brain/src/probe/mod.rs:1-80; classifier.rs:1-45; regime.rs | Rust Brain probe/classifier unit tests; test/test-probe.sh | Local features include TCP/TLS, SNI/RST, UDP, DNS mismatch, throughput and active-probe indicators. A complete independently labelled on-router classifier with carrier actions and privacy-reviewed sharing is not verified. |
| F16 Blackout/offline mode | ABSENT | No signed USB/LAN peer bundle import/export or peer configuration protocol found | test/test-unified-update.py is not blackout acceptance | Implement signed offline bundles, LAN-only services and peer exchange with all egress blocked. |
| F17 Time bootstrap without RTC | ABSENT | No HTTPS Date quorum, clock-jump guard or product boot-time time source found; QEMU sets the test guest clock manually | test/openwrt-system-qemu.sh clock setup is harness initialization | Implement bounded multi-source time quorum and reject large jumps absent quorum, with clock-failure tests. |
| F18 Config/subscription import | PARTIAL | package/zirgozar/files/zgz-parse; LuCI subscribe.js/node.js; resources/zirgozar/qr.js | test/test-parser-fuzz.py; test/test-subs-ui.js; test/test-nodes-ui.js | Several link and subscription formats are handled. TUIC/strict Clash+sing-box matrix, native Rust+Go fuzzing, subscription hash pinning and QR acceptance matrix need expansion. |
| F19 Resource governor | PARTIAL | zgz-profile:34-36,399-415,612-650; zgz-probe:65-88; zirgozar.config:118-135 | test/test-profile-monitor.sh; test/test-probe-coreless.sh | Worker and probe caps plus resource reporting exist. No per-component RAM limits, oom score policy, 64/128 MB degradation tests or measured flash-write/hour budget. |
| F20 Security/supply chain | PARTIAL | .github/workflows/release.yml; ci_audit.py; docs/sbom.cdx.json; build/build-apk.sh; tools/gtcrypto/store.go; zgz-brain/src/privacy.rs | CodeQL; test/test-crypto-hardening.py; test/test-gt-uci-permissions.sh; package signature/content checks | Pinned actions, CodeQL, SBOM, APK signing/attestation, file modes and redaction exist. No complete unprivileged service profile/capabilities/seccomp, non-test stub scan or reproducible double-build proof. |
| F21 Observability | PARTIAL | zgz-profile health/status; package/zirgozar/files/luci.zirgozar; LuCI traffic.js | test/test-profile-health.sh; test/test-health.sh | ubus health/route state, worker/RAM/fd/connection metrics and LuCI views exist. LAN-only Prometheus endpoint and alert-hook acceptance are not evidenced. |
| F22 LuCI UX/i18n | PARTIAL | resources/zirgozar/i18n.js; lang_ru.js; lang_zh.js; views/settings.js and github_tunnel.js | test/test-i18n.js; test/test-ui.js | English/Persian/Chinese/Russian switching and Persian RTL are tested. Persian first-run wizard, full four-language key parity for every view and secret-render assertion need completion. |
| F23 Architecture/runtime matrix | PARTIAL | .github/workflows/release.yml build matrix; test/openwrt-system-qemu.sh; build/build-apk.sh; build/build-ipk.sh | Package matrix; previous 25.12.6 x86_64 QEMU evidence | Multi-architecture package builds exist. Only x86_64 system QEMU 25.12 APK was previously run; no 24.10 IPK system QEMU, per-arch qemu-user smoke or owner-run IPQ4019 report. |

## PR #21 distinctive behavior and current disposition

| AmneziaWG config import and account cache durability | PARTIAL (AMZ-001) | `tools/amnezia/main.go` and `main_test.go` are present in PR #23; PR #21 introduced file+directory fsync and `TestSaveAccountPrivateAndDurable`, both absent from PR #23 before the AMZ-001 repair. See AUDIT.md and the dedicated regression test. |

| PR #21 feature | Status | Evidence / qualification |
|---|---|---|
| GT_PATHS_JSON / github_paths_json multi-path direct/proxy/VPN/interface transport | REIMPLEMENTED | tools/gtcrypto/connectivity.go and connectivity_test.go; router interface binding NOT RUN. |
| DNS/TCP/TLS/HTTP failure classes, bounded probes, path scoring/cooldown/hysteresis/recovery | REIMPLEMENTED | tools/gtcrypto/connectivity.go and connectivity_test.go; live WAN behavior NOT RUN. |
| zgz-gt-provision legacy command name | REIMPLEMENTED, constrained | legacy_cli.go, legacy_cli_test.go and package alias staging. |
| Pending Device Flow and App token-pair migration | REIMPLEMENTED, constrained | legacy_cli.go, legacy_cli_test.go, store.go; only verified GitHub App Device Flow states are migrated. |
| legacy_oauth_app conversion | INTENTIONALLY RETIRED for automatic conversion | Owner reauthorization required; credentials are not silently relabelled as GitHub App/PAT. |
| Local App refresh and account isolation | REIMPLEMENTED | store.go, provision.go and provision_test.go. |
| Remote App grant revocation | IMPLEMENTED IN SOURCE / MOCK COVERED | github revoke LABEL and LuCI path exist. Real owner-authorized revoke NOT RUN without owner App secret and consent. |
| GT_TOKENS_JSON refresh upload | INTENTIONALLY RETIRED | Refreshed App credentials remain local; existing PAT secrets are not overwritten. |
| Legacy UCI option bridges | PARTIAL | store.go and luci.zirgozar; every old key still needs exact legacy fixture/migration proof. |
| Persian provisioning documentation | PRESENT | docs/fa/github-tunnel-provision.md. |

## Geo data integrity acceptance

| Feature | Status | Evidence | Residual limit |
|---|---|---|---|
| GEO-001 Geo database integrity | RESTORED IN SOURCE; CONFIG-OPT-IN | `package/zirgozar/files/zgz-geo`; `zirgozar.config` keys `geoip_sha256`, `geosite_sha256`, `geo_sign_key`, `geoip_sig_url`, `geosite_sig_url` | `test/test-geo-integrity.sh` runs on host and is copied into both 25.12.6/APK and 24.10.8/IPK QEMU guests against installed `/usr/libexec/zgz-geo`; injected data/signature rename failures assert last-good pair rollback | Empty defaults preserve legacy behavior and do not authenticate mutable sources. Test `usign` is a stub: a production trusted key and matching real detached signatures are not configured. Power loss during the two-file commit window is not a single atomic filesystem operation. |

## PR #22 distinctive implementation preserved

| PR #22 area | Status | Evidence / qualification |
|---|---|---|
| Go X25519/HKDF-SHA256/AES-256-GCM envelope primitives | PRESENT, not a tunnel | tools/gtcrypto/main.go:105-290; tests validate primitives only. README leaves fetch/replay/expiry to caller. |
| GitHub App Device Flow, queue, API provisioning, workflow correlation | PRESENT / MOCK-COVERED | provision.go, store.go, provision_test.go; live owner authorization NOT RUN. |
| Rust Brain source and package separation | PRESERVED | zgz-brain/src; optional independent package; disabled by default. |
| LKG snapshot and recovery transaction | PRESENT | zgz-brain/src/apply.rs; package/zirgozar/files/zgz-lkg; test/test-lkg.sh. |
| Procd recovery and optional Brain service | PRESENT | zirgozar-brain.init and zirgozar-brain-recover.init; optional daemon remains disabled unless enabled. |
| CI/security/package gates | PRESENT, incomplete for requested gates | release.yml and ci_audit.py; dual-version summary artifacts and supply-chain pins remain missing as listed in AUDIT.md. |

## Interpretation

- PRESENT means implementation and acceptance path exist; it does not mean every production gate is satisfied.
- Fake services under test directories are SIMULATED and do not prove GitHub, Internet or VPN behavior.
- x86_64 QEMU does not prove ARMv7 or physical Gale/IPQ4019 behavior.
- CI cannot reproduce Iran-side filtering. Claims about filtering remain NOT RUN unless backed by real capture from a permitted network.
- GitHub Actions may run repository CI/build/provision-control tasks only, not persistent unrestricted user-traffic relay sessions or account rotation to evade quotas/billing.
- No owner secrets or separately authorized user-traffic endpoint are available in this session.