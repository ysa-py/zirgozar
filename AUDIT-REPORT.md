# Targeted security and compatibility audit

**Date:** 2026-12-16
**Repository baseline:** `ysa-py/zirgozar`, commit `dbe4b51b052d44e7571cf0cecf862f0f5d6af60a`
**Status:** Findings below are addressed in the current working tree; this is not a release sign-off.

## Scope and confidence

This pass focused on subscription fetching, temporary-file handling, backup restoration, and source-level preservation of the fork's existing package surface. It used source inspection and local regression tests, and the full test runner completed in the sandbox after installing a test-only Ucode toolchain. It did **not** run on an OpenWrt router or build/install a target package. Several hardware/kernel/core-dependent checks skipped or could not run in this container, so target-device behavior and runtime compatibility remain unverified. `AUDIT.md` is historical and its real-router observations are not evidence for this pass.

## Findings

### ZGZ-001 — Subscription fetches must not accept arbitrary URL schemes

**Risk:** An imported or edited subscription URL, or a redirect, could otherwise make a privileged fetcher attempt a non-HTTP resource such as a local file.

**Change:** `zgz-nodes` restricts curl to `http` and `https` for both requests and redirects. Redirects are handled manually, bounded, parsed, and revalidated before the next request; curl is not allowed to follow them implicitly.

**Evidence:** `test/test-security-hardening.sh` exercises the production URL validator and redirect loop with a deterministic curl stub.

### ZGZ-002 — Subscription URLs can contain credentials and feed tokens

**Risk:** Logging the complete URL can disclose userinfo, paths, query credentials, and fragments to the router log.

**Change:** Subscription fetch and mirror log messages use `sub_url_for_log`, which emits only the HTTP(S) scheme and a redaction marker. Non-HTTP input is fully redacted.

**Evidence:** The regression suite checks primary and fallback log paths and exercises the redaction helper with credentials, query strings, and fragments.

### ZGZ-003 — Reject private destinations and prevent DNS changes between validation and connect

**Risk:** A subscription host or redirect that resolves to loopback, private, link-local, reserved, or mixed public/private addresses could reach router services or metadata endpoints. SOCKS5 remote DNS also allowed the local proxy to resolve a public hostname differently from the address set checked by the fetcher.

**Change:** The fetcher validates every resolved address and rejects unsafe or unresolved destinations by default. It manually validates redirects, blocks public-to-private redirects even when the private-feed override is enabled, and pins validated DNS answers with curl `--resolve` for direct/plain requests and ordinary SOCKS5 proxy requests; literal IP URLs need no DNS pin. Ordinary proxy requests use `socks5://` (local resolution); SOCKS-side DNS (`socks5h://`) remains available only for an explicitly opted-in private or unresolved initial origin and its same-origin path. Cookies are not forwarded across origins.

Private-feed compatibility is opt-in per subscription or globally; the global UCI default is `0`. The production `fetch_sources`/`fetch_one` callback path is exercised with the repository's OpenWrt config-helper shim to verify that the global package is loaded before the option is read. This is shim-based coverage, not a real-router UCI test.

**Evidence:** `test/test-security-hardening.sh` checks unsafe address classes, mixed DNS answers, redirects, UCI opt-ins, and the generated public/private SOCKS arguments. A local SOCKS5 protocol probe with the installed curl confirmed the distinction: `socks5://` plus `--resolve` sent the pinned IP as the SOCKS destination, while `socks5h://` sent the hostname. The probe did not involve an OpenWrt Xray instance.

**Compatibility note:** Public proxy-mode requests now reach the SOCKS listener as a pinned IP. Whether that affects domain-based routing rules in a particular Xray configuration requires target-router validation.

### ZGZ-004 — Replace predictable temporary paths used by privileged writers

**Risk:** Predictable PID-based temporary names can be pre-created or raced, potentially redirecting a privileged write or replacing another concurrent operation's scratch file.

**Change:** The clients RPC uses a private `mktemp` directory for its IPv6 scratch file, and the LuCI rotation-status capture uses a randomized private `mktemp` file instead of a PID-derived `/tmp` name. Token rotation, active-connection identity, DNS configuration/host generation, country lists, failed package-index cache updates, and self-update downloads use randomized `mktemp` paths before publication. The paths that publish by rename do so atomically; country lists still pass through the existing copy-if-different helper. Token files remain mode `0600`; generated shared DNS/cache lists are set to mode `0644` before publication. If a fresh active-connection identity cannot be written, stale identity and associated exit/connectivity caches are removed rather than reused.

**Evidence:** The token-add integration test verifies content and mode, and its rotation-status case asserts the capture file is removed. `test/test-exit-cache.sh` verifies failure to create a new identity clears stale caches. DNS and core-version suites exercise their affected paths; the apk/opkg updater fixtures also verify randomized-directory cleanup and the failure path when `mktemp` cannot create it. BusyBox `mktemp` accepted the templates used here and created mode-`0600` files in the local environment.

### ZGZ-005 — Backup restore member parsing must handle hostile names and types

**Risk:** Parsing the last whitespace-delimited field of `tar -tv` can hide a path prefix or traversal when a member name contains spaces. BusyBox tar also removes leading `../` while listing; a traversal such as `../etc/config/zirgozar` can therefore appear to match an allowlisted path. Non-regular members such as FIFOs and device nodes are not backup content and must be rejected before extraction.

**Change:** Restore validates tar's single-name listing separately from verbose metadata, rejects whitespace/control characters and traversal, applies the existing path allowlist, and rejects every entry type except regular files and directories. It now captures tar's stderr together with both listings: any diagnostic is invalid input, so a tar normalization warning cannot be mistaken for an allowed original name. This is a guard for the tested tar implementations, not a raw tar-header parser.

**Evidence:** Adversarial tests cover absolute and parent paths, a traversal whose normalized name matches an allowlisted path, a space-hidden traversal, hard links, a FIFO, and a character device. `sh test/test-backup.sh`: **40 passed, 0 failed** with GNU tar 1.34 and with BusyBox tar 1.36.1 (using BusyBox `ash`) in both the earlier run and the current rerun. The full `sh test/run.sh` also includes and passed this suite.

## Compatibility guard

`compat/feature-inventory.json` and `tools/check-compat-inventory.py` establish a source-level baseline from the fork's base commit and are run by `test/test-package.sh`. The latest check reports **134 baseline package paths, 43 helpers, 20 LuCI views, 39 RPC ACL entries, and 197 UCI defaults preserved**, with the intentional additional global private-feed option. This is an inventory of source/configuration surfaces, not proof of runtime compatibility.

## Verification performed

- `PATH=<temporary-ucode>:$PATH RIG_UCODE_MODULE_DIR=<temporary-module-dir> RIG_ROOT=/tmp/zgz-final-run sh test/run.sh`: **completed successfully**, exit 0, with no suite failures; the Ucode signer vector was enabled and passed. It covers package, compatibility, security, backup, config, DNS, and other repository tests. The output explicitly notes skips for the package-manager migration fixture (no built APK/dist supplied), OpenWrt `uci`/`jshn`, dnsmasq, Xray/core binaries, network namespaces or nft kernel access. The reporter at the end confirms no suite returned failure; inspect skips before interpreting this as complete runtime coverage.
- `sh test/test-package.sh`: **340 passed, 0 failed**.
- `python3 test/test-ci-audit.py`: **10 passed, 0 failed**.
- `python3 test/test-unified-update.py`: **16 apk/opkg fixture scenarios passed**, including temporary-directory failure and cleanup.
- `sh test/test-security-hardening.sh`: **60 passed, 0 failed**; also passed under BusyBox `ash`.
- `sh test/test-backup.sh`: **40 passed, 0 failed** with GNU tar and BusyBox tar; current full-run suite also passed.
- `sh test/test-dns.sh`: **106 passed, 0 failed** (nft/kernel and live-dnsmasq checks skipped where unavailable).
- `sh test/test-sources.sh`: **65 passed, 0 failed**.
- `sh test/test-exit-cache.sh`: **10 passed, 0 failed**.
- `sh test/test-versions.sh`: **59 passed, 0 failed**.
- `python3 test/test-delta.py`: **11 differential-update checks passed** using a temporary build of the CI-pinned Ucode source.
- `python3 test/test-gt-auth-ucode.py <temporary-ucode> <temporary-module-dir>`: deterministic HMAC vector and **11 fail-closed cases passed** with a digest-enabled temporary Ucode build.
- `PATH=<temporary-gawk>:<temporary-ucode>:$PATH python3 build/check-native-languages.py <temporary-report>`: **8 standalone Ucode scripts compiled, 0 failures; GNU awk lint exit 0**.
- With the digest-enabled temporary Ucode binary, `sh test/test-config.sh`: **254 passed, 0 failed**.
- Additional standalone suites passed in isolated temporary roots: RPC reload; LX config; `test/test-lx-options.sh` (**9/0**); DNS bootstrap; FinalMask; `test/test-native-bootstrap.sh` (**2/0**); `test/test-tunnel-endpoints.sh` (**15/0**); `test/test-core-check.sh` (**50/0**).
- `node --test contrib/github-tunnel-proxy/test/backend-luci.test.mjs`: **9 passed, 0 failed**.
- `node --test contrib/github-tunnel-proxy/test/rotate-hardening.test.mjs`: **31 passed, 0 failed**.
- `python3 test/test-warning-policy.py`: warning-policy unit tests passed. `build/check-shell-warnings.py` reported **0 new findings** against the base in both POSIX/Bash mode (137 scripts, ShellCheck 0.9.0) and OpenWrt BusyBox mode (43 scripts, ShellCheck 0.11.0). The new security-hardening shell test also has no ShellCheck warning-level findings under 0.9.0.
- POSIX `sh -n` and BusyBox `ash -n` passed for the touched production and regression-test shell scripts.
- `git diff --check` is clean.

**Environment limits:** An explicit run of `sh test/test-rules.sh` with nft installed had **74 passed and 27 failed**, all failing when nft could not initialize the netlink cache (`Operation not permitted`). A user/network namespace attempt also failed (`Operation not supported`). These are not product-test passes; the full runner used its documented nft/kernel skip paths. Rust/Go toolchains, target package installation, and real-router validation remain unavailable or outstanding. Test-only Ucode and ShellCheck tools were installed or built under `/tmp/zgz-audit-tools`; no system packages were installed. No claim of a complete audit or release readiness is made.
