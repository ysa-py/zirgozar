# Risk register

Reviewed: 2026-12-23. Severity is the impact if the risk lands, not the
likelihood of this session noticing it. Status uses the project's own labels:
`OPEN`, `MITIGATED`, `BLOCKED`, `ACCEPTED`.

| ID | Risk | Severity | Current status | Evidence / mitigation | What would close it |
|---|---|---|---|---|---|
| R-01 | The blocking outbound does not block on the core that parses it, so a fail-open rule is presented as fail-closed | **P0** | **MITIGATED** | `AUDIT.md` BLOCK-001; version-aware schema + `find_xray` refusal; `test/test-block-enforcement.sh` 77/0 on three real cores | nothing further — but any new core generation must be added to the measured matrix |
| R-02 | A route is reported eligible while the core does not hold it, and client DNS opens on that report | **P0** | **MITIGATED** | `AUDIT.md` ADM-001/ADM-002/REC-001; `test/test-profile-admission.sh` 52/0 | re-verify after any change to `route_enter`/`route_leave`/`dns_gate_follow` |
| R-03 | A subscription credential lands in the runtime log or a support bundle | **P1** | **MITIGATED** | `AUDIT.md` LOG-001; `test/test-log-redaction.sh` 29/0 | extend the source guard to any new `log`/`warn` site |
| R-04 | A balancer with no usable member silently answers from the default outbound | **P0** if generated | **MITIGATED** | measured on 26.12.22; `zgz-mkconfig` writes `fallbackTag` on every balancer; static + runtime assertion in the block-enforcement suite | none while the generator is the only source of balancers |
| R-05 | Aether: Psiphon reverse + Tor chain produces no usable websites (AETH-001) | **P1** | **BLOCKED** | real Aether 2.4.0 binary unobtainable in this environment; structural assertions only — see `docs/psiphon-tor-topology.md` | obtain the official binary (or build from a verified tag) and run the topology matrix with real traffic |
| R-06 | GitHub Tunnel has no router-side data plane (GT-101/108/109) | **P1** | **OPEN** | `docs/BUG_LEDGER.md`; a workflow that starts a runner is not a tunnel | authenticated session client, Xray integration, fw4 rules, real packet forwarding |
| R-07 | Session crypto primitives exist but are not wired to a client (GT-102/103/104) | **P1** | **OPEN** | ledger rows; cross-built and vector-tested only | client lifecycle + replay persistence + device test |
| R-08 | Package build on the OpenWrt SDK host is unreachable, so APK build evidence is missing | **P2** | **BLOCKED** | `sh build/build-apk.sh` → BLOCKED; IPK built locally | run against a reachable SDK |
| R-09 | No AC-1304 hardware acceptance | **P2** | **HARDWARE-PENDING** | `BUDGET.md` | run `hardware-test.sh` on the device |
| R-10 | Five `DEBUG: … (temporary)` commits remain in PR #41 history (`41d0a40`, `4b9590d`, `28c7d56`, `9ee3a06`, `fa6a692`) | **P3** | **ACCEPTED** | their content is already gone from `release.yml`; removing the messages needs a force-push, which is forbidden | none without a force-push |
| R-11 | `test-balancing-live.sh` fails in this sandbox because `http://www.gstatic.com/generate_204` is unreachable | **P3** | **ACCEPTED** | pre-existing, identical at the base commit; not in `release.yml` nor `test/run.sh` | run on a network that can reach it |
| R-12 | History-dependent gates (`test-language-warnings.py`, `build/check-language-warnings.py`) cannot run locally — a required historical commit is absent | **P3** | **ACCEPTED** | let CI run them; both are in the workflows | — |
| R-13 | Future Xray removes `blackhole` entirely (`PrintRemovedFeatureError`) | **P2** | **ACCEPTED, guarded** | the block-enforcement suite fails loudly on such a core, and `find_xray` refuses the configuration rather than running it unenforced | update `xray_block_outbound` when that release appears |
| R-14 | `ruff` reports 45 findings | **P3** | **ACCEPTED** | byte-identical to the base commit `ac10fbd` (line drift only); not a new-warning regression | a dedicated cleanup change, not mixed into this one |

## Standing rules that keep these risks from coming back

1. A test that fails is fixed in the product, never in the expectation.
2. Configuration acceptance is never reported as enforcement — the
   block-enforcement suite exists to keep that honest.
3. `NOT_RUN`, `BLOCKED` and `HARDWARE-PENDING` are never reported as `PASS`.
4. No force-push, no merge, no deletion of a test, assertion or file.
