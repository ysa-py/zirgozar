# Feature parity — what this tree does and does not claim

Reviewed: 2026-12-23, against `master` at `ac10fbd6e671df6e66381fed6beeafcd80c8b890`.

"Parity" here means: the same user-visible capability that existed before this
work still exists, still behaves the same way, and is still covered by a test.
It does **not** mean the tree is feature-complete against the product vision —
`STATUS.md` and `TEST-REPORT.md` carry that boundary.

## Preserved without change

| Area | Where | Evidence |
|---|---|---|
| All 781 tracked files | `git diff --name-status ac10fbd..HEAD` | no `D` rows |
| UCI schema, options and defaults | `package/zirgozar/files/*` | `test/test-config.sh` 274/0 |
| Profiles A/B/C, transports, protocols | `zgz-mkconfig`, `zgz-parse` | `test/test-profiles.sh` 105/0 |
| Persian / English / Russian / Simplified Chinese | `luci-i18n`, `test/test-i18n.js` | `node test/test-i18n.js` |
| LuCI pages, RPC methods, page identifiers | `luci/` | `test/test-*-ui.js` |
| Xray version-tracking policy (`releases/latest`) | `build/xray-version.sh` | `test/test-build-xray-version.py` |
| Patterniha selection and compatibility floors | `zgz-common.sh` `find_xray` | `test/test-patterniha.sh`, `test/test-core-check.sh` 47/0 |
| Legacy nested outbound **input** parsing | `zgz-parse`, `xray_flatten_config`, fixtures | `test/test-lx-config.py`, `best.json` fixtures, `test-config.sh` |
| GitHub Tunnel components, workflows, docs | `contrib/github-tunnel-proxy/`, `.github/` | runner test workflow, `docs/BUG_LEDGER.md` |
| Existing warnings baseline | `build/shell-warnings.json` etc. | `check-shell-warnings.py` → 0 new, 1 retained |

## Changed on purpose, with the reason

| Area | Before | After | Why |
|---|---|---|---|
| `block` outbound schema | one schema for every core | chosen per core (`xray_block_outbound`) | one schema cannot both block and stay quiet on every supported core — see `AUDIT.md` BLOCK-001 |
| `find_xray` on a `firewall` config | any candidate accepted | candidates identifiable as an older Xray refused | an older core parses `firewall` and ignores it — a fail-open |
| Generated-config readers | `settings['servers'][0]` | flat first, nested fallback | Xray 26.12.22 removed the nested form from generated output; legacy **input** is still accepted |
| Route admission | probe only | probe **and** core admission | ADM-001 |
| URL logging | raw | through `url_safe`/`url_redact` | LOG-001 |

## Explicitly not claimed

* Feature parity with PR #21/#22/#23 by commit ancestry — those branches are
  divergent; parity is judged by behavior and tests, as `STATUS.md` states.
* Hardware parity on the Google WiFi AC-1304 — **HARDWARE-PENDING**.
* GitHub Tunnel router-side data plane — **OPEN**, see `docs/BUG_LEDGER.md`
  GT-101/GT-108/GT-109.
* Aether end-to-end topology — **BLOCKED**, see `docs/psiphon-tor-topology.md`.
