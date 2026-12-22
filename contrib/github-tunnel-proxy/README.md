# GitHub Tunnel proxy (experimental bundle)

This directory holds the preserved GitHub Tunnel runner source under
`contrib/` so it can be syntax-checked and regression-tested without being
wired into a production data plane.

What is supported today is the **control plane**, documented in
[`rotate/README.md`](rotate/README.md):

- one-account-at-a-time strict round-robin with a persisted cursor
  (account 1, then 2, then 3, then back to 1), never the same account twice
  in a row while another exists;
- minimum gap plus deterministic jitter (fifteen minutes by default),
  hourly/daily caps, and an exponential cooldown after a failure with
  failover to the next eligible account in the same dispatch;
- an Actions-side dispatcher (`.github/workflows/gt-rotate-dispatch.yml`)
  that selects and verifies one credential per run and records the outcome;
- an OpenWrt router agent with an offline persisted round-robin fallback,
  automatic dependency installation (`zgz-deps install gt`, or the LuCI
  **Install dependencies automatically** button), and an optional local
  Rust planner (`zgz-brain gt-plan`) that advises on spacing;
- the LuCI page **Services -> Zirgozar -> GitHub Tunnel**.

What is **not** supported is hosting a persistent user-traffic tunnel on
GitHub-hosted Actions runners. That use is blocked by policy — see
[`docs/POLICY_RISK.md`](../../docs/POLICY_RISK.md) — and account rotation
must never be used to multiply provider allowances or evade limits. The
`agent/` runner code remains an experimental code sample for static and
unit-test review only; no workflow in this repository starts it.

Layout:

| Path | Role |
| --- | --- |
| `agent/` | Experimental runner source (tested, not deployed by CI) |
| `rotate/` | Multi-account rotation: Actions dispatcher, router agent, watchdog, offline ring, installer, UCI defaults |
| `test/` | Node regression suite for the runner and the rotation contract |
