# FOLLOWUP-AUDIT — PR #41 production-completion audit

Additive follow-up register produced before any product code was changed, as
required by the execution directive. Findings reference symbols that were read
out of the tree, not remembered; nothing here is inferred from comments.

## 1. Identity and ancestry

| Item | Value |
|---|---|
| Repository | `ysa-py/zirgozar` |
| Parent PR | [#41](https://github.com/ysa-py/zirgozar/pull/41) — OPEN, MERGEABLE |
| Parent branch | `arena/65187c9a-zirgozar` |
| Parent HEAD (verified this session) | `038091aa7029c7e3aa95690d29c093bb38de8b00` |
| Parent base branch | `master` |
| Parent base SHA | `ac10fbd6e671df6e66381fed6beeafcd80c8b890` |
| Commits on the parent PR | 18 |
| Files changed by the parent PR | 34 |
| Other open PRs | none |
| Existing follow-up branch | none (`feat/pr41-production-hardening` does not exist) |
| Local worktree at audit time | clean, `HEAD == 038091a`, in sync with `origin` |

Ancestry: `master @ ac10fbd` ← (18 commits) ← `arena/65187c9a-zirgozar @ 038091a`.

> **Recovery note.** The session opened with `HEAD` reset to the base SHA
> `ac10fbd` while the tree still held the parent PR's content as unstaged
> changes. `git add -A` followed by `git diff --cached 038091a` reported **0
> differing files**, proving the content was exactly the published head, and
> `git reset --mixed 038091a` restored the branch pointer without touching a
> single file. No history was rewritten and no commit was amended.

## 2. Complete file inventory

787 tracked files.

| Area | Files | Contents |
|---|---|---|
| `.github/` | 220 | 13 workflows, agent scripts, fixtures |
| `test/` | 154 | suites, `rig.sh`, `run.sh`, fixtures, QEMU harness |
| `package/` | 141 | `zirgozar/files/*` (51 executables/scripts), LuCI, init, ucode |
| `tools/` | 112 | Go helpers, tunnel tooling |
| `contrib/` | 39 | `github-tunnel-proxy/` agent, rotate, crypto |
| `zgz-brain/` | 37 | optional Rust brain |
| `docs/` | 30 | BUG_LEDGER, topology, threat model |
| `build/` | 22 | packaging, lint and warning-policy scripts |
| root | 13 | `README*`, `STATUS.md`, `TEST-REPORT.md`, `RISK.md`, `SECURITY.md`, `THREAT-MODEL.md`, `UPSTREAM_SYNC.md` |

Product scripts under `package/zirgozar/files/`: `zgz-common.sh`, `zgz-profile`,
`zgz-mkconfig`, `zgz-cores`, `zgz-nodes`, `zgz-geo`, `zgz-sbconfig`,
`zgz-parse`, `zgz-aether`, `zgz-dns`, `zgz-dns-local`, `zgz-doctor`,
`zgz-gt-auth`, `zgz-balancing`, `zgz-rules`, `zgz-aces`-family scripts,
`luci.zirgozar`, `luci.zirgozar_clients`, plus 40 more.

## 3. Test inventory

154 entries in `test/`. `test/run.sh` drives **85 distinct suites**; the
authoritative local baseline is `.arena-artifacts/run-p5.log`:
**40 suites / 2415 ok / 0 FAIL / 12 skip / exit 0**.

`release.yml` `run_suite` floors (the authoritative minimums): block-enforcement
**70**, routes **14**, weighted **13**, profiles **105**, admission **39**,
redaction **29**.

Suites that need an external binary and self-skip without it:
`test-block-enforcement.sh` (`RIG_XRAY`), `test-profile-dnsgate.sh`
(`RIG_XRAY` + `RIG_DNSMASQ`), `test-transport-live.py` (patterniha only),
`test-profile-routes.sh` / `test-profiles.sh` (`RIG_XRAY`).

## 4. Build targets

`release.yml` job `build`, matrix `openwrt_arch` (34 entries) — includes
`arm_cortex-a7_neon-vfpv4` (AC-1304 / Gale, ipq40xx), `arm_cortex-a7`,
`arm_cortex-a5_vfpv4`, `arm_cortex-a8/a9` variants, `aarch64_*`,
`mips_24kc`, `mipsel_24kc`, `mips64_*`, `riscv64_riscv64`, `x86_64`,
`i386_pentium4`, `loongarch64_generic`.

Two OpenWrt generations: **25.12.6 / apk** and **24.10.8 / opkg (ipk)**.

QEMU acceptance artifacts are already named correctly
(`openwrt-test-25.12.6`, `openwrt-test-24.10.8`) and
`test/openwrt-system-qemu.sh` writes `summary.txt` whose last line is
`RESULT: PASS` / `RESULT: FAIL` (`:61`, `:65`, `:101`, `:104`).

Package-name selection in `release.yml` already uses the exact patterns
`dist/zirgozar-*.apk` (`:935`, `:937`), `dist/zirgozar_*_${arch}.ipk`
(`:939`) for the main package and `dist/luci-app-zirgozar-*.apk` /
`dist/luci-app-zirgozar_*_all.ipk` (`:994`, `:995`) for the UI-less
compatibility package. **No `luci-app-*.apk` pattern selects the main
package.** Verified, no change required.

## 5. Security controls present

| Control | State |
|---|---|
| Third-party Actions pinned to 40-hex SHAs | **all active `uses:` entries** — a comment-stripped scan of the 13 workflows found zero mutable tags. `gt-rotate-dispatch.yml:413` (`actions/checkout@v4`) is inside a commented-out block |
| `security.yml` | shellcheck at `--severity=error` over first-party scripts, busybox-variant pass, `check-shell-warnings.py` against a pinned base |
| `codeql.yml` | JS/TS + Python + Actions analysis |
| `scorecard.yml`, `coverage.yml`, `fuzz.yml` | present |
| Gitleaks | `.gitleaksignore` is **50 lines**, each entry commented with a reason; no blanket patterns |
| `release-gate` | `needs: [test, security, live-smoke, build]` — publish is gated, not just compilation |
| Secrets in logs | `url_authority` / `url_safe` / `url_redact` in `zgz-common.sh`, `test/test-log-redaction.sh` (floor 29) |

## 6. Findings

Severity: **P0** = incorrect safety-relevant behaviour, **P1** = correctness
with a workaround, **P2** = robustness, **P3** = hygiene.

### ADM-002 — `route_enter()` reports success when there is no core (P0)

* **File / function** — `package/zirgozar/files/zgz-profile`, `route_enter()`,
  first `case` block:
  ```sh
  case "$(route_core_state "$1")" in
      ADMITTED) return 0 ;;
      NOT_APPLICABLE) return 0 ;;
  esac
  ```
* **Call site that turns it into a wrong eligibility** — `tick_route()`:
  `_adm=0` … `elif [ "$_state" = TRAFFIC_VERIFIED ]; then if route_enter "$_tag"; then _adm=1` …
  and finally `_el=0; [ "$_state" = TRAFFIC_VERIFIED ] && [ "$_adm" = 1 ] && _el=1`.
* **Reproduction** — remove `$RIG/core/xray`, run `zgz-profile tick` on a route
  whose probe passes; the registry row reports `eligible=1` while
  `dns_gate_follow` closes the gate with `no core is installed to hold an
  admitted route`.
* **Root cause** — `NOT_APPLICABLE` was folded into "admitted" so that a
  machine without a core would not look like "the core rejected this route".
  That preserved one distinction by destroying another: *no core* became
  indistinguishable from *core holds it*.
* **Required correction** — only `ADMITTED` may set `_adm=1`. `NOT_APPLICABLE`
  must leave `_adm=0` with a reason that still says "no core", not "the core
  refused". Every caller of `route_enter` must keep the semantic difference in
  its message.
* **Regression test** — `test/test-profile-admission.sh` new case: no-core
  asserts `eligible=0`, state stays independently meaningful, gate closed, no
  `re-entered balancing` event, node records untouched.
* **Real validation** — real core absent, real core present, real core stopped.
* **Status** — CONFIRMED, open.

### REC-001 — `route_leave()` final verification ignores unexpected replicas (P0)

* **File / function** — `zgz-profile`, `route_leave()`. The removal loop
  collects `$_rl_expect` **and** stale `"$1"|"$1"_W*` tags from the *first*
  listing, but the closing check only re-tests `$_rl_expect`:
  ```sh
  for _rl_t in $_rl_expect; do
      case " $_rl_after_all " in *" $_rl_t "*) return 1 ;; esac
  done
  ```
* **Reproduction** — a core that answers `rmo` successfully without changing
  its state, or a replica created between the listing and the verification:
  the primary is gone, `ROUTE_W4` remains, `route_leave` returns 0.
* **Root cause** — the invariant was implemented as "every *expected* tag is
  absent" instead of "no *route-owned* tag remains".
* **Required correction** — re-scan the second listing for the whole
  route-owned set (`$1`, `$1_W<n>` with the exact grammar so `NODE_A` cannot
  match `NODE_AB`), including tags not present in `route_tags`. A malformed or
  unavailable API during verification must return 1, never 0.
* **Regression test** — primary gone / `_W2` left; `_W2` gone / `_W3` left;
  unexpected old `_W4` left; API success with no state change; first removal
  ok and second fails; verification listing fails; a similarly named
  unrelated route (`NODE_AB` next to `NODE_A`) untouched.
* **Real validation** — real `xray api lso/rmo` against the pinned core.
* **Status** — CONFIRMED, open.

### BRK-001 — time-only budget re-arm still present (P0)

* **File / function** — `zgz-profile`, `tick_route()` breaker block:
  ```sh
  if [ "$_rs" -ge "$_rmax" ]; then
      if [ $((_mt - _last)) -ge "$_rcool" ]; then
          _rs=0; sset "$_tag" restarts 0
          ev "$_tag" "restart budget re-armed after ${_rcool}s without a restart"
  ```
* **Reproduction** — a worker that stays `FAILED` for longer than
  `route_restart_cooldown`; the budget is refilled although nothing improved,
  so the breaker admits another full burst of restarts.
* **Root cause** — the cooldown path was kept from the previous design, where
  "re-arm on a clock, never in a burst" was the whole contract. The
  sustained-health contract added later did not remove it.
* **Required correction** — delete the time-only reset for an unhealthy route.
  The budget returns only after a sustained, fully-verified healthy interval
  (process alive and owned, listener owned, probe passing, route actually
  admitted, not quarantined). Keep monotonic time, reboot detection and the
  injectable `ZGZ_MONO_NOW` clock.
* **Regression test** — `test/test-profile-monitor.sh`: keep the original
  `restart budget re-armed after 6s` expectation as a documented superseded
  reference, add the corrected expectation (an unhealthy route past the
  cooldown is **not** re-armed; a sustained healthy interval is), and cover
  wall-clock forward/backward, simulated reboot, invalid uptime input, flapping
  before cooldown.
* **Real validation** — injected clock, no sleeps; process kill/TERM with PID
  and start-identity checks.
* **Status** — CONFIRMED, open.

### DNS-001 — the monitor opens the gate on start and on stop (P0)

* **File / function** — `zgz-profile`, `cmd_monitor()`:
  ```sh
  trap '[ -z "$_sp" ] || kill "$_sp" 2>/dev/null; dns_gate_apply open "the monitor stopped" || true; exit 0' TERM INT HUP
  dns_gate_apply open "the monitor started; the first tick decides" || true
  ...
  dns_gate_apply open "the main switch is off" || true
  ```
* **Reproduction** — start `zgz-profile monitor` with no core and no verified
  route; the resolver's upstream file is populated before any decision is
  made. SIGTERM to the monitor re-opens it a second time.
* **Root cause** — a closed gate with nobody to reopen it was judged worse
  than an open gate with nobody to verify it. Under `route_dns_failfast=1`
  that inverts the safety contract.
* **Required correction** — under fail-fast the gate must not be opened by
  monitor lifecycle events. Startup should leave the gate as it is and let the
  first tick decide; shutdown should leave it closed (or as the last verified
  decision left it). The explicit user override `route_dns_failfast=0` keeps
  its documented meaning and must not be reinterpreted.
* **Regression test** — `test/test-profile-dnsgate.sh`: monitor start with no
  core keeps the gate closed; monitor SIGTERM keeps it closed; monitor start
  with an admitted route opens only after the first tick; `route_dns_failfast=0`
  still opens.
* **Real validation** — real dnsmasq + real Xray (CI supplies both).
* **Status** — CONFIRMED, open.

### JSON-001 — route tags and API answers are parsed with `grep`/`sed` (P0)

* **File / function** — `zgz-profile`, `route_tags()` and `lso_tag_list()`:
  ```sh
  route_tags() { grep -o '"tag": *"[^"]*"' "$ROUTES/$1.outbound.json" | sed 's/.*: *"\(.*\)"/\1/' ... }
  lso_tag_list() { grep -o '"tag": *"[^"]*"' | sed 's/.*: *"\(.*\)"/\1/' | tr '\n' ' '; }
  ```
* **Reproduction** — a stored outbound containing `"tag": "a\"b"`, a tag value
  containing `":"`, a truncated API answer, or an `{"error": ...}` object: the
  extraction yields wrong or empty tags, and an empty list is indistinguishable
  from a valid answer with no matches.
* **Root cause** — the JSON is small and `grep` was the cheapest reader; the
  two failure modes (invalid response, valid-empty) were never separated.
* **Required correction** — parse with a parser that exists on OpenWrt
  (`jshn` or `ucode`), never with a regex. Distinguish `VALID_EMPTY` from
  `INVALID_RESPONSE` from `API_UNAVAILABLE`; a parser failure must fail closed.
  Keep BusyBox compatibility.
* **Regression test** — empty, malformed, truncated, escaped, duplicate-key,
  missing `tag`, non-string `tag`, error-object and oversized responses, plus
  a run against the real pinned core's actual `api lso` output.
* **Real validation** — real `xray api lso` fixture captured from v26.12.22.
* **Status** — CONFIRMED, open.

### BLK-002 — block-capability detection is a binary-string heuristic (P0)

* **File / function** — `package/zirgozar/files/zgz-common.sh` `:626`, `:634`
  (`grep -aq 'json:"firewall"' "$core"`) and `:739` (the refusal in
  `find_xray`).
* **Reproduction** — a core that carries the struct tag but does not enforce
  the rule, or a fork that enforces it under another name: the probe picks
  `freedom+firewall` and traffic passes.
* **Root cause** — the string is a good *hint* about which schema the binary
  parses; it is not evidence that the rule blocks a packet.
* **Required correction** — layered evidence: verified version + pinned
  SHA-256 + known release metadata, falling back to an isolated behavioural
  probe; **unknown/unverified core fails closed** (select `blackhole`), never
  `freedom`. `xray run -test` must never be cited as enforcement proof.
* **Regression test** — keep `test/test-block-enforcement.sh` (77 checks,
  floor 70) untouched and add cases for: unknown binary, version mismatch,
  checksum mismatch, sing-box conversion preserving block-all.
* **Real validation** — already established for v26.11.9 / v26.12.22 /
  patterniha 26.11.20 by the existing suite's server-side egress counter.
* **Status** — FIXED in `1cd4298`. `xray_parses_block` answers only "can
  this binary parse a firewall rule"; `xray_block_capability` adds a version
  measured against a server-side counter (`XRAY_BLOCK_VERIFIED='26.12.22'`)
  and answers `enforces` or `unknown`. The emitter gives `freedom+firewall`
  only on `enforces` and `blackhole` otherwise, so an unknown core blocks.
  `find_xray` keeps the parse question only, with a comment saying why it is
  a different question. Local suite `test/test-block-capability.sh` (16
  checks, no core needed) covers every layer and asserts the emitter never
  runs the core, never with `-test`; registered in `test/run.sh` and
  `release.yml`. Full run `2356 ok / 0 FAIL / 18 skip` rc 0
  (`.arena-artifacts/run-b2.log`).

### SEC-001 — `go-version: stable` in four workflows (P2)

* **Files** — `coverage.yml:19`, `go-checks.yml:38`,
  `openwrt-qemu-smoke.yml:49`, `security.yml:127`. `release.yml` already pins
  `'1.26.12'` (`:117`, `:807`) and `'1.22.10'` (`:1185`).
* **Root cause** — a moving toolchain is not reproducible and is exactly the
  mutable reference class §15.1 forbids.
* **Required correction** — pin each to the version the repository already
  approved, and document any deliberate exception.
* **Status** — FIXED in `483d58a`. All four (`coverage.yml`, `go-checks.yml`,
  `openwrt-qemu-smoke.yml`, `security.yml`) now pin `'1.26.12'`, the version
  `release.yml` already builds and fuzzes with. An active-`uses:` scan of
  every workflow reports 0 mutable or unpinned references; all workflow
  files parse as YAML. The Go jobs themselves are CI-verified - there is no
  Go toolchain in this workspace.

### DOC-001 — documentation inconsistencies called out by the directive (P1)

* `RISK.md` describes **two** temporary DEBUG commits; `git log` shows five
  (`41d0a40`, `4b9590d`, `28c7d56`, `9ee3a06`, `fa6a692`). History is
  immutable; the register must be corrected, not the commits.
* `OWNER-SETUP.md` must separate the historical `41964cd` snapshot from the
  current parent head `038091a`.
* Any statement that treats mock GitHub tests as live provisioning, Xray
  socket tests as router tests, or cross-compilation as runtime acceptance
  must be relabelled with the evidence vocabulary in §23.
* **Status** — FIXED in the DOC-001 commit. `RISK.md` R-10 now records all
  five DEBUG commits with their SHAs, and R-02 points at the suite's current
  52/0 rather than 39/0. `OWNER-SETUP.md` no longer presents `41964cd` as
  HEAD: `git rev-parse HEAD` is documented as moving with every push, with
  the audited snapshot named separately. A repo-wide scan for evidence
  vocabulary (mock-vs-live, cross-build-vs-boot) found the documents already
  using `MOCK_GITHUB_VERIFIED` / `BLOCKED` / `NOT_TESTED` correctly; the two
  unscoped `CI_VERIFIED` and `OPENWRT_QEMU_VERIFIED` bullets in
  `TEST-REPORT.md` and `docs/PRODUCTION-ACCEPTANCE.md` now name the commit
  they were measured at.

### Suspected / to be measured

| ID | Severity | Item | Status |
|---|---|---|---|
| RACE-001 | P1 | concurrent `tick` runs share `$REGISTRY.new` and the per-route `.state` files without a single-flight lock | **CLOSED** `dc5dcef` — `tick_take`/`tick_drop` on fd 8 (`flock -n`, package dependency `+flock`, deliberately not the allocator's fd 9 because `cmd_routes` → `port_of` takes that lock from inside the tick). A second tick does no work and says why on stderr; the kernel releases the descriptor however the process exits, so a tick that dies mid-pass cannot wedge the next one. Evidence: `test/test-profile-singleflight.sh` (registered, floor 33) — probe without the fix **10 passed, 3 failed**, with it **13 passed, 0 failed** |
| PROC-001 | P1 | `zgz-profile` kills by pid in `tick_route`; start-identity is read from `$_pst` but not re-validated at kill time in every path | **CLOSED** `5227389` — new `proc_signal()` in `zgz-common.sh` compares the live start time immediately before signalling; used by the worker repair (as an `if` condition, because `set -e` must not end the tick that refused a signal), the DNS gate HUP, and the monitor's trap. `dns_gate_pid` records `pid start-time` in `resolver.start` and rejects the same pid carrying a different start time; a legitimate restart is adopted under its new identity. Evidence: nine checks in the same suite — probe **28 passed, 5 failed** without it, **33 passed, 0 failed** with it |
| DNS-002 | P1 | `dns_gate_follow` reads the registry file directly; a partially written file (no lock) could be read mid-`mv` | **CLOSED** `a2b2dfd` — routes.tsv and the registry are replaced by rename only (a failed list is cleaned up, never published), the registry replace is refused when the destination is not a regular file (`mv x dir` would move the new list *into* it), and all four readers require `-f` before `-s`. The reader in `cmd_health` needed `if` rather than `A && B || C`: under `set -e` the short-circuit form ran `awk` on a registry that does not exist yet and took the command down — found as 29 failing checks in `test-profile-health.sh`. Evidence: probe **19 passed, 4 failed** without it, **22 passed, 0 failed** with it |
| I18N-001 | P2 | new strings added by PR #41 are English-only | **CLOSED, no change needed** — the diff from the base commit adds no LuCI/UI string at all (only `test/coverage-luci.py`); the shipped catalog is `package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/i18n.js` and `test/test-i18n.js` reports complete Chinese/Russian/Persian catalogs, language switching and Persian direction. Event-log and stderr text is deliberately English: it is what an operator greps and what the suites assert on, not UI copy |
| BUDGET-001 | P2 | no measurement of peak RSS/startup under 64 MB | **OPEN** — `BUDGET.md` states the budgets (≤12 MB idle above baseline, ≤96 MB peak) and marks every hardware number `UNMEASURED`. A truthful measurement needs the real core, which cannot be built in this sandbox (Go toolchain unreachable) and has not been run on the AC-1304: it belongs to the QEMU/hardware session, not to a claim made here |

## 7. Dependency graph

```
zgz-common.sh  ── url_authority/url_safe/url_redact, find_xray, xray_flatten_config,
                   cfg/cfg_num/cfg_bool, sget/sset, ev, proc_is_owned
      │
      ├── zgz-mkconfig ──> outbound.json (flat settings since 41964cd) ──> Xray
      │        └── zgz-sbconfig (ucode) ──> sing-box config (block-all normaliser)
      │
      ├── zgz-profile ── route_tags / route_held_tags / route_core_state /
      │        │         route_enter / route_leave / tick_route / cmd_tick /
      │        │         dns_gate_apply / dns_gate_follow / cmd_monitor
      │        │              └── xray_bin / xray_api ──> Xray gRPC API (api-in)
      │        └── ROUTES/*.outbound.json, REGISTRY (route-registry.tsv), .state files
      │
      ├── zgz-cores ── Xray / patterniha download, version resolve, SHA-256
      ├── zgz-nodes / zgz-geo ── subscriptions, geo assets (redaction helpers)
      ├── zgz-aether ── Profile A/B/C workers, listeners, port allocation
      ├── zgz-dns / zgz-dns-local ── dnsmasq config, servers-file (gate target)
      ├── zgz-doctor ── health claims (must share the profile's state model)
      ├── zgz-gt-auth ── GitHub Device Flow (UCI, 0600 token files)
      └── luci.zirgozar / zgz-rpc ── RPC + ACL ── LuCI views

contrib/github-tunnel-proxy/ ── agent/*.mjs, rotate/, crypto envelope
        └── tools/gtcrypto (Go: X25519 -> HKDF-SHA256 -> AES-256-GCM)

fw4/nftables ── zgz-common.sh helpers + zgz-clients-firewall
CI ── .github/workflows/release.yml ── test → security → live-smoke → build
        (34-arch matrix, QEMU 25.12.6 apk + 24.10.8 ipk) → release-gate → release
```

## 8. New test requirements

1. **Admission** — the 19 cases in §4 of the directive (no core, stopped core,
   API down, timeout, refusal, absent route, primary present, one replica
   missing, all present, malformed, empty, duplicates, restart between list and
   admission, restart between admission and gate, recovery, pin present/absent,
   multiple eligible, none eligible).
2. **Removal** — the 8 cases in §5.
3. **Breaker** — the 15 cases in §6.
4. **JSON** — the 13 response shapes in §7.
5. **DNS Gate** — monitor start/stop/signal, core crash/restart, API outage,
   quarantine, recovery, pin disappearance, IPv6, measured REFUSED timing.
6. **Stress** — 100 admission/removal cycles, concurrent reconciliation,
   gate-transition race, corrupted state, low-memory.
   **DONE `76839b3`** — `test/test-profile-stress.sh`, registered in
   `test/run.sh` and `release.yml` with floor **19**. One hundred
   enter/leave cycles with the admission count asserted from the event log
   (a `route_enter` that answers success without asking the core fails it),
   eight concurrent ticks, a gate transition sampled 300 times while eight
   follows race it plus an inode check on the state file, a corrupted
   registry and a truncated routes row fed to a tick, and a full tick under
   `ulimit -v 131072`. The memory ceiling covers the script layer only;
   BUDGET.md's peak figure stays a hardware measurement (BUDGET-001).
   Probes: restoring the in-place gate write → **18 passed, 1 failed**;
   short-circuiting `route_enter` → **18 passed, 1 failed**; suite with the
   product intact → **19 passed, 0 failed**.

## 8b. Section 13 mapping (what the directive names, what exists)

The directive's section 13 items are P2/observability in the risk table
above (row 9). Mapped to what the tree actually contains, so nothing is
claimed twice and nothing is silently dropped:

| Item | Status | Evidence |
|---|---|---|
| §13.1 through-core canary | **covered by the existing probes, no separate canary** | A route probe runs from the profile through the worker, whose upstream *is* the core inbound: `route_probe_url`/`route_egress_url` in `zgz-profile`, exercised by `test-profile-monitor.sh` (floor 71) and `test-profile-admission.sh` (floor 52). A dedicated canary process would be new observability, not a fix; not added without a requirement that says what it must report |
| §13.2 core-restart reconciliation | **covered** | `route_enter` is called from the reconcile path (`zgz-profile:1061,1087`) on every tick for a route the core does not hold, and the admission suite's cases include restart between list and admission, restart between admission and gate, and recovery (`test-profile-admission.sh`, floor 52) |
| §13.5 bounded single-flight recovery | **covered** | Single-flight `tick_take`/`tick_drop` (`dc5dcef`, floor 33); restart budget bounded and re-armed only by sustained health (BRK-001, `5d312d2`); signal identity on every repair (`proc_signal`, `5227389`) |
| §13.7 race tests | **covered by this pass** | `test/test-profile-stress.sh` (floor 19): eight concurrent ticks with registry well-formedness, a gate transition sampled 300x while eight follows race it, plus the inode proof; and `test-profile-singleflight.sh` (floor 33) for the lock itself |
| §19 tiers 1-7 | **OPEN - specification not present** | No tier definition exists in this repository (`FOLLOWUP-AUDIT.md`, `RISK.md`, `TEST-REPORT.md`, `docs/PRODUCTION-ACCEPTANCE.md` contain no "tier"). Implementing tiers without the directive text would invent a contract; recorded rather than guessed |
| §23 registers and evidence labels | **partially covered** | The registers are this file plus `RISK.md` (R-10 five DEBUG SHAs), `TEST-REPORT.md`, `docs/PRODUCTION-ACCEPTANCE.md`; `HARDWARE_PENDING`/`NOT_PRODUCTION_READY` remain in place. Five DEBUG commits are R-10's requirement and are listed there |

## 9. Toolchain and dependency inventory (this environment)

| Tool | State at audit |
|---|---|
| `python3` 3.11.2 | present |
| `.venv` | **rebuilt this session**: `shellcheck` 0.12.0, `ruff` 0.17.8, `cmake`, `ninja`, `pyyaml` (all from PyPI) |
| `node` / `npm` | present |
| `gcc`, `cc`, `make` | present |
| `ucode` | **rebuilt this session** at `/tmp/ucode-prefix` from `github.com/jow-/ucode` `20eb2ca9` with `-DSOCKET_SUPPORT=ON -DDIGEST_SUPPORT=OFF` against a locally built json-c 0.18; `libucode.so.0`, `libjson-c.so.5`, `ucc`, `ucode`, `udbg`, `utpl` present. System `pkg-config` is absent, so `/tmp/shim/pkg-config` answers for json-c |
| Go toolchain | **absent, and not obtainable here**: `go.dev`, `dl.google.com`, `objects.githubusercontent.com` and `apt` are outside the network allowlist; PyPI/npm carry no real toolchain. Consequence: Xray cannot be rebuilt locally, so real-core suites run in CI (which builds Xray from source) and are labelled `CI_VERIFIED`, not `VERIFIED-REAL-CORE` locally |
| `dnsmasq` | absent locally → `test-profile-dnsgate.sh` self-skips, runs in CI |
| Network allowlist | `github.com`, `codeload.github.com`, `api.github.com`, `registry.npmjs.org`, `pypi.org`, `files.pythonhosted.org` |

## 10. Risk classification and implementation order

| Order | Finding | Severity | Risk if skipped |
|---|---|---|---|
| 1 | ADM-002 | P0 | registry reports `eligible=1` with no core; a consumer trusting it would route on a false premise |
| 2 | REC-001 | P0 | traffic keeps flowing through a balancer entry that was reported removed |
| 3 | BRK-001 | P0 | unbounded restart bursts on a permanently failed worker |
| 4 | DNS-001 | P0 | DNS answers leak through an unverified path at monitor start/stop |
| 5 | JSON-001 | P0 | a malformed API answer is read as "no tags", which both false-opens and false-closes |
| 6 | BLK-002 | P0 | an unverified core may be given a `freedom` block outbound |
| 7 | DOC-001, SEC-001 | P1/P2 | misleading evidence and an unreproducible toolchain |
| 8 | RACE-001, PROC-001, DNS-002 | P1 | intermittent corruption on a live router |
| 9 | advanced features (canary, reconciliation, diagnostics) | P2 | observability only |

## 11. Evidence required per fix

Every fix above must land with: (a) a regression test that fails before the
fix and passes after it, (b) `sh -n` + `shellcheck --severity=error` +
`test-warning-policy.py` + `check-shell-warnings.py` at 0 new findings,
(c) a full `sh test/run.sh` with the exact counts, and (d) an entry in
`TEST-REPORT.md` carrying one of the §23 labels — `SOURCE_REVIEWED`,
`UNIT_TESTED`, `SIMULATED`, `REAL_CORE_VERIFIED`, `REAL_NETWORK_VERIFIED`,
`CI_VERIFIED`, `OPENWRT_SYSTEM_QEMU_VERIFIED`, `HARDWARE_PENDING`, `BLOCKED`,
`NOT_RUN`, `NOT_PRODUCTION_READY`. Nothing may be promoted without the
evidence that label requires.

## 12. Post-PR-41 hardening — 2026-12-24 (branch `arena/65187c9a-zirgozar`)

Dated record of the fail-closed hardening applied after PR #41 merged
into master at `af219c1`. Every entry carries the §11 evidence label its
proof actually supports; nothing is promoted beyond it. Delivery is the
commits below on the PR #42 branch; no release is published.

### P0-1 — the DNS gate is fail-closed through the whole monitor lifecycle (`30fdce0`)

**Root cause.** `cmd_monitor` opened the gate at start, on every
TERM/INT/HUP and with the main switch off — three `dns_gate_try open`
calls whose only justification was "a closed gate with nobody to reopen
it would turn a stopped monitor into a dead resolver". Under
`route_dns_failfast=1` that is precisely the defect the gate exists to
prevent: the resolver was pointed at a route nothing was verifying, and
a registry row left over from before could ride along.

**Fix.** `dns_gate_lifecycle()` closes under fail-fast at start, at
every signal and at switch-off; only `dns_gate_follow` — which re-asks
the core on every pass — may open; `route_dns_failfast=0` keeps the
user's override with the same wording follow records it. Two adjacent
defects surfaced on the same path: a refused admission was reported
under "could not be asked" (the reason now says the core answered and
does not hold the route), and `dns_gate_apply` could record an open it
had not written when the gate path was not a regular file (`mv` would
move the body *into* a directory) — the same guard the registry replace
already uses now fails the apply before anything is written, and the
body is re-read before the state may claim it.

**Tests — `UNIT_TESTED` / `SIMULATED` (real dnsmasq and real Xray in
CI, stand-in routes), `test/test-profile-dnsgate.sh`, floor 41 → 50.**
The §6.4 matrix: stale registry with the core gone (closed, rcode 5,
refusal-only body); malformed core document (never an admission);
refused admission (reason names the refusal); injected `.new` write
failure (the state does not claim an open); stale resolver start
identity (never signaled, no upstream written); exactly one configured
upstream; monitor start over an old open gate with the tick lock held —
closed *before* any pass, reason its own start; SIGTERM, SIGINT and
SIGHUP each leave it closed with reason "the monitor stopped"; a pass
takes over the decision once the lock is released and still closes;
main switch off ends closed with that reason; `route_dns_failfast=0`
starts and stops open; a monitor restart over stale rows is still
closed; an empty outbound set leaves it closed.
`test/test-profile-gate.sh` (floor 26, `UNIT_TESTED`) flips its
obstruction fixture to the state the new lifecycle cannot write and now
counts the three attempts it records — start, first pass, signal.

### P0-2 — the restart budget re-arms only with sustained health *and* admission (`2f21e0f`)

**Root cause.** the sustained-health predicate was
`_probe=ok && _state=TRAFFIC_VERIFIED && _rs>0` — health alone, so a
route the core refused to hold (no core, refused outbound, missing
replica) bought its restart budget back on probe health alone: the
remaining half of BRK-001.

**Fix.** `_adm=1` beside the existing checks. `TRAFFIC_VERIFIED` is
only ever set for a probe answered by the process that owns the port,
and quarantine never reaches the branch, so admission is the one
ingredient that was missing; a streak interrupted by lost admission or
a probe flap restarts from the tick that earned it.

**Tests — `UNIT_TESTED`, injected `ZGZ_MONO_NOW`, no real sleeps,
`test/test-profile-monitor.sh`, floor 71 → 100 (106 checks).**
Admission present: streak starts, half window held, re-arm with its
event. Admission absent: no streak, no refill even at +99999 s past the
cooldown. Admission lost mid-streak: the streak breaks at once and the
next begins on the restoring tick. Quarantine, a probe flap, a recycled
pid, a foreign listener and a dead worker each buy nothing. A future
monotonic stamp drops the counters (another boot) and restarts the
streak instead of believing it. The section runs against the same
`api lso|ado|rmo` stand-in core the admission suite uses and removes it
afterwards, so every later check is coreless again — the suite's
`eligible 0` guarantees stay intact. While building these cases the
suite's own worker swaps were found to leave the port manifest naming
the dead stand-in: the allocator then released the row and handed the
next pass a different port while the test kept binding the old one,
which the monitor rightly failed to see — `set_owner` now records each
swap's identity the way `start_worker` does.

### Re-audit §8–§16 — `SOURCE_REVIEWED`, 2026-12-24

Admission states and weighted-replica ownership: admission 52/0,
weighted 13/0, routes 14/0 in the full run below. The ucode structural
JSON parser is unchanged (the one `grep '"tag"'` left in
`zgz-common.sh` is a key-presence check, not a value reader). Block
capability: 22/0, layered provenance untouched, no `xray run -test`
used as its proof. LOG-001 redaction: 29/0, no sink touched. GitHub
Tunnel: GT-011 intact, no persistent runner (the `@v4` and
"persistent" grep hits are comments that warn against exactly that).
Aether/Tor/Psiphon claims: untouched, no config invented. §15: every
listener this change adds binds 127.0.0.1 only. §16: the only workflow
edit is two suite floor numbers; every active `uses:` remains a full
commit SHA. No new confirmed defect in §8–§16.

**Gates at `2f21e0f`:** `ruff check .` rc 0; `check-shell-warnings.py`
new 0 / retained 0 under ShellCheck 0.9.0 (CI parity) and 0.12.0;
`test-warning-policy.py` and `test-language-warnings.py` rc 0;
`test-ci-audit.py` 17/0; syntax sweep 144 shell + 70 JS + compileall
clean; full `sh test/run.sh` **2431 passed, 0 failed, rc 0** on exactly
this tree. `BUDGET-001` stays OPEN / HARDWARE-PENDING; the §19 tiers
stay OPEN — SPECIFICATION NOT PRESENT; the status stays
`NOT_PRODUCTION_READY`. `CI_VERIFIED` for this section is pending the
workflow runs of `30fdce0` and `2f21e0f` and is not claimed before
they are green.

## 13. Tunnel, topology and evidence hardening — 2026-12-24 (branch `arena/65187c9a-zirgozar`)

Follow-on pass after §12: the directive asked for forensic sweeps, the
Psiphon/Tor pair-order investigation, a consent-gated tunnel lifecycle and
advanced evidence capabilities. Every entry carries the §11 label its proof
supports; blocked legs are labelled, never simulated.

### AETH-001 — instrumentation and a real-socket topology matrix (`da4db71`, `c345426`)

`AUDIT.md` required sanitized startup logs, listener ownership and
independent probes of the upstream and final SOCKS before any layer of the
pair order may be blamed. Delivered:

* **`zgz-aether` launch diagnostics** (`UNIT_TESTED`, `test-aether.sh`
  70 → 72/0): one redacted NDJSON record per launch stage in
  `$ZGZ_RUN/aether-diag.ndjson` - the listener table as actually launched
  (ports plus both validated roles), register/prepared/exec stages, and the
  stage and static reason of a rejected launch through `fail()`. Only stage
  names, validated enums, ports and static messages are written; option
  values never reach the file; token-shaped runs are redacted as a second
  line of defence; the file is bounded to 200 records; a diagnostics write
  can never fail a launch; validation-only modes stay silent.
* **`test/test-aether-topology.sh`** (`UNIT_TESTED / SIMULATED` - real
  wrapper, real sockets, stand-in Aether; **27/0, floor 25**): both pair
  orders (Profile A Tor-reverse outside / Psiphon-chain inside, Profile B
  the reverse) through `zgz-aether` in worker mode. Per order: four
  distinct listeners, the order's role flags and `--upstream`, launch
  diagnostics naming the same listeners and roles, four independent
  `socks5h` probes (carrier, chain, main, upstream) to a hostname only the
  exit can map - so a hop that resolved locally would fail the matrix -
  UDP ASSOCIATE refused with a protocol code instead of a hang, five
  sequential chain connections, a closed carrier failing the chain
  promptly, SIGTERM releasing every listener. Shared: reverse+reverse,
  reverse-over-HTTP/3 and reverse-over-plain-WireGuard refused before
  launch; an occupied main port failing with `E_BIND_COLLISION`. The
  suite is fully local: no Tor, no Psiphon, no Aether binary, no egress.

**AETH-001 stays OPEN / BLOCKED for the real-binary data path** (release
assets unreachable from this sandbox; port mapping unchanged per AUDIT's
no-guessing rule). What changed is the evidence: our layer's half of the
contract - wrapper, argv, ports, chain composition, teardown, structured
stage failures - is now regression-guarded in both directions, and the
instrumentation AUDIT asked for exists for the run against the real
binary. `docs/psiphon-tor-topology.md` and the AUDIT rows carry the same
labels.

### Consent-gated Device Flow (`4cc7273`) — `UNIT_TESTED`, live leg NOT RUN

`contrib/github-tunnel-proxy/agent/device-flow.mjs` (GT-101): the flow
refuses to start unless the caller states the owner will approve the code
in a browser (`E_CONSENT_REQUIRED`), hands back the user code and
verification URI for display, and polls until the owner decides - denial,
device expiry, unknown rejections, malformed bodies, transport errors and
a bounded poll budget each carry their own stage code. The granted scope
must match the requested list exactly: escalation *and* partial grants
fail closed (`E_SCOPE_ESCALATION`). The audit sink takes events, not
credentials: credential fields are dropped and every string is scrubbed of
token-shaped runs. `test/device-flow.test.mjs` **10/0**; `npm test`
**176/0**; BUG_LEDGER GT-101 moves to partially addressed with the live
auth leg honestly marked NOT RUN (it needs the owner's browser approval -
this environment cannot give consent on the owner's behalf).

### Rotation handoff verified in a chained job (`abba74e`) — `UNIT_TESTED`

The rotate job now writes `.gt-rotate/heartbeat` into the same
per-attempt cache bundle it saves, and a `verify-cutover` job chained with
`needs: rotate` restores that attempt's bundle and runs
`rotate/gt-lease-check.sh`: state must parse with unique identities and a
cursor inside the pool, the heartbeat must be numeric, not from the
future, and inside its TTL (default 900 s); verdicts are one JSON line
each, fail-closed. A run that rotated nothing says so explicitly. The job
starts no tunnel and holds no tunnel secret (GT-011); the preserved
reference block is untouched. `test/lease-check.test.mjs` **10/0**;
rotate-hardening's per-attempt cache-key count moves 2 → 3 (same
invariant, one more legitimate occurrence, spelled out in the message).

### Diagnostics bundle exporter (`fe7ea8e`) — `UNIT_TESTED`

`zgz-diag-bundle`: bounded NDJSON (default 800 lines) with the policy
rules, v4/v6 routing table, fwmark routes, kernel listening sockets, the
Aether stage trail, the event timeline and a word-count summary of that
timeline. Offline, no credentials, no config files (markers planted in
`bridge.json`/`best.json` stay out), every free-text line scrubbed of
token-shaped runs while IPv6 and timestamps survive; missing sources
degrade to explicit `available:false` sections; always exits 0.
`test/test-diag-bundle.sh` **10/0, floor 9**.

### Reproducible SBOM (`873e9ba`) — `UNIT_TESTED`

`build/make-sbom.sh` emits SPDX 2.3 for a release tree - every `.apk` and
`.ipk` with SHA-256 and size, the source revision, creation time from the
source commit - byte-reproducible across runs, written before
`SHA256SUMS` so the release integrity pass covers it, package assets only
(no checksum cycle). `test/test-sbom.sh` **7/0, floor 6**; empty and
missing directories fail instead of emitting an empty document.
Multi-arch verification itself is unchanged and already enforced by
`assemble_release.sh` (all matrix architectures, `sha256sum -c`).

### What exists and was verified rather than rebuilt

* **Adaptive health scoring with hysteresis**: the route monitor's 0-100
  score, quarantine windows, flap guard and admission-gated re-arm (§12
  P0-2) - `test-profile-monitor.sh` 106/0, floor 100.
* **Chaos/fault-injection hooks**: carrier-death and bind-collision
  injection live in the topology matrix (test-side, no product backdoor).
* **Live Aether/Tor/Psiphon and GitHub Tunnel operation**: NOT RUN /
  BLOCKED here - no egress to those services and no owner consent is
  obtainable from this sandbox; no live claim is made anywhere above.

### Gates at this section

`ruff check .` rc 0; `check-shell-warnings.py` new 0 / retained 0 under
ShellCheck 0.9.0 and 0.12.0 (**118 scripts**); policy/language rc 0;
`test-ci-audit.py` 17/0; `test-package.sh` 386/0; `npm test` 176/0;
`workflow-integration` 5/0; full `sh test/run.sh` — count in the run log
cited by the PR. `CI_VERIFIED` for these commits is pending their
workflow runs and is not claimed before they are green. Status stays
`NOT_PRODUCTION_READY`; BUDGET-001 stays OPEN / HARDWARE-PENDING; §19
tiers stay OPEN — SPECIFICATION NOT PRESENT.
