// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Hardening and end-to-end regression tests for the multi-account rotation:
//   * pure accounting rules (jitter, gap, daily/hourly caps, exponential cooldown)
//   * the rotator's atomic state, lock, dry-run, missing-token and failure paths
//   * the local round-robin fallback (anti-repeat, lock recovery, exponential cooldown)
//   * the LuCI/ubus/ACL/menu contract and the Actions workflow dry-run contract
//   * a real agent process talking to a fake HTTP control plane: escaped lease
//     ids, staging, hook rollback and outcome reporting.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import http from "node:http";
import {
  chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, readlinkSync,
  rmSync, statSync, utimesSync, writeFileSync,
} from "node:fs";
import { hostname, tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import {
  backoffMs, evaluate, jitterFor, prune, selectNext,
} from "../rotate/gh-account-rotator.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, "..", "..", "..");
const ROTATE = join(HERE, "..", "rotate");
const ROTATOR = join(ROTATE, "gh-account-rotator.mjs");
const LOCAL_RR = join(ROTATE, "gt-rotate-local-rr.sh");
const AGENT = join(ROTATE, "gt-rotate-agent.sh");
const PROPAGATE = join(ROTATE, "propagate-github-tunnel.sh");
const VIEW = join(ROOT, "package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar/github_tunnel.js");
const BACKEND = join(ROOT, "package/zirgozar/files/luci.zirgozar");
const ACL = join(ROOT, "package/luci-app-zirgozar/root/usr/share/rpcd/acl.d/luci-app-zirgozar.json");
const MENU = join(ROOT, "package/luci-app-zirgozar/root/usr/share/luci/menu.d/luci-app-zirgozar.json");
const PKG_MAKEFILE = join(ROOT, "package/zirgozar/Makefile");
const DISPATCH = join(ROOT, ".github/workflows/gt-rotate-dispatch.yml");

const HOUR = 3_600_000;
const DAY = 86_400_000;
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function tempDir() {
  return mkdtempSync(join(tmpdir(), "gt-rotate-hardening-"));
}

function account(label, extra = {}) {
  return {
    label, priority: 10, minGapSeconds: 0, cooldownSeconds: 2, jitterSeconds: 0,
    maxPerHour: 100, maxPerDay: 100, ...extra,
  };
}

function rotationEnv(dir, extra = {}) {
  const alpha = account("alpha", { priority: 30 });
  const bravo = account("bravo", { priority: 20 });
  const charlie = account("charlie", { priority: 10 });
  return {
    GT_ROTATE_STATE: join(dir, "state.json"),
    GT_TOKENS_JSON: JSON.stringify({ alpha: "unit-test-alpha-token", bravo: "unit-test-bravo-token", charlie: "unit-test-charlie-token" }),
    GT_ACCOUNTS: JSON.stringify([alpha, bravo, charlie]),
    ...extra,
  };
}

function parseGithubOutput(text) {
  const out = {};
  const lines = String(text || "").split("\n");
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    if (!line) continue;
    const heredoc = /^([^=<]+)<<(.+)$/.exec(line);
    if (heredoc) {
      const value = [];
      i += 1;
      while (i < lines.length && lines[i] !== heredoc[2]) { value.push(lines[i]); i += 1; }
      out[heredoc[1]] = value.join("\n");
      continue;
    }
    const eq = line.indexOf("=");
    if (eq > 0) out[line.slice(0, eq)] = line.slice(eq + 1);
  }
  return out;
}

/** Run the rotator with an isolated Actions output file and parse its outputs. */
function runRotator(args, env) {
  const dir = tempDir();
  const outputFile = join(dir, "github-output");
  writeFileSync(outputFile, "");
  const result = spawnSync(process.execPath, [ROTATOR, ...args], {
    encoding: "utf8",
    timeout: 20_000,
    env: { ...process.env, ...env, GITHUB_OUTPUT: outputFile },
  });
  const outputs = existsSync(outputFile) ? parseGithubOutput(readFileSync(outputFile, "utf8")) : {};
  rmSync(dir, { recursive: true, force: true });
  return { ...result, outputs };
}

function spawnRotatorAsync(args, env, outputFile) {
  writeFileSync(outputFile, "");
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [ROTATOR, ...args], {
      env: { ...process.env, ...env, GITHUB_OUTPUT: outputFile },
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => { stdout += String(chunk); });
    child.stderr.on("data", (chunk) => { stderr += String(chunk); });
    child.on("close", (status) => resolve({
      status, stdout, stderr, outputs: parseGithubOutput(readFileSync(outputFile, "utf8")),
    }));
  });
}

async function waitFor(predicate, timeoutMs, message) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    if (predicate()) return;
    if (Date.now() >= deadline) throw new Error(message);
    await delay(50);
  }
}

test("hardening: jitter is deterministic and bounded; min gap adds it to the base gap", () => {
  const now = 1_800_000_000_000;
  const plain = account("alpha", { minGapSeconds: 5, jitterSeconds: 0 });
  const jittered = account("alpha", { minGapSeconds: 5, jitterSeconds: 30 });
  const uses = [{ label: "alpha", at: now - 10_000 }];
  const state = { cursor: "bravo", accounts: [plain, jittered], uses, cooldowns: {}, failureStreak: {}, lastError: {} };

  assert.equal(jitterFor(plain, uses), 0);
  const j1 = jitterFor(jittered, uses);
  const j2 = jitterFor(jittered, uses);
  assert.equal(j1, j2, "jitter must be deterministic for the same label and use count");
  assert.ok(j1 >= 0 && j1 < 30, `jitter ${j1} outside [0, 30)`);

  // A use exactly at now-gap is eligible; one millisecond earlier is not.
  const exact = now - (5 + j1) * 1000;
  const atEdge = { ...state, uses: [{ label: "alpha", at: exact }] };
  assert.equal(evaluate(jittered, atEdge, now).eligible, true);
  const beforeEdge = { ...state, uses: [{ label: "alpha", at: exact + 1 }] };
  const blocked = evaluate(jittered, beforeEdge, now);
  assert.equal(blocked.eligible, false);
  assert.equal(blocked.reason, "min_gap");
  assert.equal(blocked.until, exact + 1 + (5 + j1) * 1000);
});

test("hardening: hourly and daily caps report the exact rollover and never go negative", () => {
  const now = 1_800_000_000_000;
  const hourly = account("alpha", { maxPerHour: 2, maxPerDay: 10 });
  const hourlyState = {
    cursor: "bravo", accounts: [hourly], cooldowns: {},
    uses: [{ label: "alpha", at: now - HOUR + 1000 }, { label: "alpha", at: now - HOUR + 2000 }],
  };
  const hourVerdict = evaluate(hourly, hourlyState, now);
  assert.equal(hourVerdict.eligible, false);
  assert.equal(hourVerdict.reason, "hourly_cap");
  assert.equal(hourVerdict.until, now - HOUR + 1000 + HOUR, "the oldest capped use decides the next slot");

  const daily = account("alpha", { maxPerHour: 100, maxPerDay: 2 });
  const dailyState = {
    cursor: "bravo", accounts: [daily], cooldowns: {},
    uses: [{ label: "alpha", at: now - DAY + 1000 }, { label: "alpha", at: now - DAY + 2000 }],
  };
  const dayVerdict = evaluate(daily, dailyState, now);
  assert.equal(dayVerdict.eligible, false);
  assert.equal(dayVerdict.reason, "daily_cap");
  assert.equal(dayVerdict.until, now - DAY + 1000 + DAY);

  // Uses older than two days are not needed by any cap and prune must return them filtered.
  assert.deepEqual(prune([{ label: "alpha", at: now - 2 * DAY - 1 }, { label: "alpha", at: now - 2 * DAY + 1 }], now).length, 1);
});

test("hardening: selection is anti-repeat for multi-account rings, but a single account may repeat", () => {
  const now = 1_800_000_000_000;
  const alpha = account("alpha", { priority: 2 });
  const bravo = account("bravo", { priority: 1 });
  const multi = {
    cursor: "alpha", accounts: [alpha, bravo], uses: [{ label: "alpha", at: now - 3600_000 }],
    cooldowns: { bravo: now + 60_000 }, failureStreak: {}, lastError: {},
  };
  const blocked = selectNext(multi, now, null);
  assert.equal(blocked.pick, null, "alpha must not be selected twice in a row while bravo is cooling down");
  assert.equal(blocked.nextAt, now + 60_000);

  const forced = selectNext(multi, now, "alpha");
  assert.equal(forced.pick, null);
  assert.equal(forced.reason, "anti_repeat");
  assert.throws(() => selectNext(multi, now, "nobody"), /not in the current ring/);

  const single = {
    cursor: "alpha", accounts: [alpha], uses: [{ label: "alpha", at: now - 3600_000 }],
    cooldowns: {}, failureStreak: {}, lastError: {},
  };
  assert.equal(selectNext(single, now, null).pick.label, "alpha", "a one-account ring has no other account to serve");
});

test("hardening: exponential cooldown is bounded, and failure reset only happens on success", () => {
  const a = account("alpha", { cooldownSeconds: 900 });
  assert.equal(backoffMs(a, 1), 900_000);
  assert.equal(backoffMs(a, 2), 1_800_000);
  assert.equal(backoffMs(a, 3), 3_600_000);
  assert.equal(backoffMs(a, 6), 14_400_000, "the exponent is capped at four doublings");
	const b = account("bravo", { cooldownSeconds: 1800 });
	assert.equal(backoffMs(b, 6), 6 * HOUR, "the cooldown itself is capped at six hours");
  assert.equal(backoffMs({ cooldownSeconds: 0 }, 3), 0);
});

test("hardening: old uses are pruned from the persisted state file", () => {
  const dir = tempDir();
  const env = rotationEnv(dir);
  const now = Date.now();
  writeFileSync(env.GT_ROTATE_STATE, JSON.stringify({
    version: 1, cursor: "alpha",
    accounts: JSON.parse(env.GT_ACCOUNTS),
    uses: [
      { label: "alpha", at: now - 3 * DAY }, { label: "bravo", at: now - 3 * DAY }, { label: "charlie", at: now - 3 * DAY },
      { label: "alpha", at: now - 2 * DAY + 60_000 },
    ],
    cooldowns: {},
  }));
  try {
    const run = runRotator(["next"], env);
    assert.equal(run.status, 0, run.stderr);
    const state = JSON.parse(readFileSync(env.GT_ROTATE_STATE, "utf8"));
    assert.ok(state.uses.every((use) => use.at > Date.now() - 2 * DAY), "no use older than the retention window may survive");
    assert.deepEqual(state.uses.map((use) => use.label).sort(), ["alpha", "bravo"], "the retained alpha use plus the next selection");
    assert.ok(state.uses.filter((use) => use.label === "alpha").every((use) => use.at > Date.now() - 2 * DAY));
    assert.equal(statSync(env.GT_ROTATE_STATE).mode & 0o777, 0o600, "rotation state is private");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: peek is a true dry run: no state write, no use, no token output", () => {
  const dir = tempDir();
  const env = rotationEnv(dir);
  try {
    const first = runRotator(["next"], env);
    assert.equal(first.status, 0, first.stderr);
    const stateBefore = readFileSync(env.GT_ROTATE_STATE, "utf8");
    const before = JSON.parse(stateBefore);

    const preview = runRotator(["peek"], env);
    assert.equal(preview.status, 0, preview.stderr);
    assert.equal(preview.outputs.dry_run, "true");
    assert.equal(preview.outputs.token, undefined, "peek must never emit a token");
    assert.equal(readFileSync(env.GT_ROTATE_STATE, "utf8"), stateBefore, "peek must not modify state.json");
    assert.equal(preview.outputs.label, "bravo", "the dry-run preview must show the account the next real run would pick");
    assert.doesNotMatch(preview.stdout + preview.stderr, /unit-test-bravo-token/, "no credential material in a preview");

    const real = runRotator(["next"], env);
    assert.equal(real.status, 0, real.stderr);
    assert.equal(real.outputs.label, preview.outputs.label);
    const after = JSON.parse(readFileSync(env.GT_ROTATE_STATE, "utf8"));
    assert.equal(after.uses.length, before.uses.length + 1);
    assert.equal(real.outputs.token, "unit-test-bravo-token", "the token is delivered through GITHUB_OUTPUT only");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: a missing token is never counted as a use, and the cursor moves past it", () => {
  const dir = tempDir();
  const env = rotationEnv(dir);
  env.GT_TOKENS_JSON = JSON.stringify({ alpha: "", bravo: "unit-test-bravo-token", charlie: "unit-test-charlie-token" });
  try {
    const first = runRotator(["next"], env);
    assert.equal(first.status, 5, first.stderr);
    assert.equal(first.outputs.eligible, "false");
    assert.equal(first.outputs.reason, "missing_token");
    assert.equal(first.outputs.label, "alpha");
    const state = JSON.parse(readFileSync(env.GT_ROTATE_STATE, "utf8"));
    assert.equal(state.uses.length, 0, "nothing was dispatched, so nothing may be recorded as a use");
    assert.equal(state.cursor, "alpha", "the cursor moves past the unusable entry");

    const second = runRotator(["next"], env);
    assert.equal(second.status, 0, second.stderr);
    assert.equal(second.outputs.label, "bravo");
    const after = JSON.parse(readFileSync(env.GT_ROTATE_STATE, "utf8"));
    assert.deepEqual(after.uses.map((use) => use.label), ["bravo"]);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: forced override cannot bypass anti-repeat, caps or a disabled account", () => {
  const dir = tempDir();
  const env = rotationEnv(dir);
  env.GT_ACCOUNTS = JSON.stringify([
    account("alpha", { priority: 30 }), account("bravo", { priority: 20 }), account("charlie", { priority: 10, enabled: false }),
  ]);
  try {
    const first = runRotator(["next"], env);
    assert.equal(first.status, 0, first.stderr);
    assert.equal(first.outputs.label, "alpha");
    const stateBefore = readFileSync(env.GT_ROTATE_STATE, "utf8");

    const repeated = runRotator(["next"], { ...env, GT_FORCED_ACCOUNT: "alpha" });
    assert.equal(repeated.status, 4);
    assert.equal(repeated.outputs.reason, "anti_repeat");
    assert.equal(readFileSync(env.GT_ROTATE_STATE, "utf8"), stateBefore, "a refused forced pick must not alter state");

    const disabled = runRotator(["next"], { ...env, GT_FORCED_ACCOUNT: "charlie" });
    assert.equal(disabled.status, 4);
    assert.equal(disabled.outputs.reason, "disabled");

    const unknown = runRotator(["next"], { ...env, GT_FORCED_ACCOUNT: "nobody" });
    assert.equal(unknown.status, 2);
    assert.match(unknown.stderr, /not in the current ring/);

    const next = runRotator(["next"], { ...env, GT_FORCED_ACCOUNT: "bravo" });
    assert.equal(next.status, 0, next.stderr);
    assert.equal(next.outputs.label, "bravo");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: reported failures grow the cooldown exponentially, success resets it and errors are redacted", () => {
  const dir = tempDir();
  const env = rotationEnv(dir);
  env.GT_ACCOUNTS = JSON.stringify([account("alpha", { cooldownSeconds: 60 })]);
  env.GT_TOKENS_JSON = JSON.stringify({ alpha: "unit-test-alpha-token" });
  try {
    const t0 = Date.now();
    const first = runRotator(["report", "alpha", "failure", "first failure"], env);
    assert.equal(first.status, 0, first.stderr);
    const d1 = Number(first.outputs.cooldown_until) - t0;
    assert.ok(d1 >= 59_000 && d1 <= 65_000, `first cooldown should be ~60s, got ${d1}ms`);
    assert.equal(first.outputs.failure_streak, "1");

    const second = runRotator(["report", "alpha", "failure", "leaked unit-test-alpha-token in error"], env);
    assert.equal(second.status, 0, second.stderr);
    const d2 = Number(second.outputs.cooldown_until) - Date.now();
    assert.ok(d2 >= 118_000 && d2 <= 125_000, `second cooldown should be ~120s, got ${d2}ms`);
    assert.equal(second.outputs.failure_streak, "2");
    const state = JSON.parse(readFileSync(env.GT_ROTATE_STATE, "utf8"));
    assert.doesNotMatch(state.lastError.alpha, /unit-test-alpha-token/, "stored error must be redacted");
    assert.match(state.lastError.alpha, /\[redacted\]/);
    assert.doesNotMatch(second.stderr, /unit-test-alpha-token/, "logged error must be redacted");

    const success = runRotator(["report", "alpha", "success"], env);
    assert.equal(success.status, 0, success.stderr);
    assert.equal(success.outputs.cooldown_until, "0");
    assert.equal(success.outputs.failure_streak, "0");
    const afterSuccess = JSON.parse(readFileSync(env.GT_ROTATE_STATE, "utf8"));
    assert.ok(!(state.cooldowns.alpha > 0) || !(afterSuccess.cooldowns.alpha > 0), "success must clear the cooldown");

    const third = runRotator(["report", "alpha", "failure", "after recovery"], env);
    assert.equal(third.status, 0, third.stderr);
    const d3 = Number(third.outputs.cooldown_until) - Date.now();
    assert.ok(d3 >= 58_000 && d3 <= 65_000, `a success must reset the streak so the next cooldown is 60s again, got ${d3}ms`);
    assert.equal(third.outputs.failure_streak, "1");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: invalid config and a corrupt state file fail closed without overwriting state", () => {
  const dir = tempDir();
  try {
    const state = join(dir, "state.json");
    writeFileSync(state, "{not-json");
    const env = rotationEnv(dir, { GT_ROTATE_STATE: state });
    const corrupt = runRotator(["next"], env);
    assert.equal(corrupt.status, 1);
    assert.match(corrupt.stderr, /cannot read rotation state/);
    assert.equal(readFileSync(state, "utf8"), "{not-json", "a corrupt state file must be left for inspection");

    for (const bad of ['["alpha"]', '{"alpha": 5}', '{"bad label":"unit-test-token"}', "not-json"]) {
      const target = join(dir, `invalid-${Math.random().toString(16).slice(2)}.json`);
      const result = runRotator(["next"], {
        GT_ROTATE_STATE: target,
        GT_TOKENS_JSON: bad,
        GT_ACCOUNTS: JSON.stringify([account("alpha")]),
      });
      assert.notEqual(result.status, 0, `GT_TOKENS_JSON=${bad} should be rejected`);
      assert.equal(existsSync(target), false, "invalid input must not create state");
    }
    const badAccounts = runRotator(["next"], {
      GT_ROTATE_STATE: join(dir, "accounts-bad.json"),
      GT_TOKENS_JSON: JSON.stringify({ alpha: "unit-test-alpha-token" }),
      GT_ACCOUNTS: JSON.stringify([{ label: "alpha", minGapSeconds: "300" }]),
    });
    assert.equal(badAccounts.status, 2);
    assert.match(badAccounts.stderr, /minGapSeconds must be a finite number/);

    const duplicate = runRotator(["next"], {
      GT_ROTATE_STATE: join(dir, "accounts-dup.json"),
      GT_TOKENS_JSON: JSON.stringify({ alpha: "unit-test-alpha-token" }),
      GT_ACCOUNTS: JSON.stringify([account("alpha"), account("alpha")]),
    });
    assert.equal(duplicate.status, 2);
    assert.match(duplicate.stderr, /duplicate label/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: concurrent next calls are serialized by the lock and never select the same account", async () => {
  const dir = tempDir();
  const env = rotationEnv(dir);
  try {
    const [a, b] = await Promise.all([
      spawnRotatorAsync(["next"], env, join(dir, "out-a")),
      spawnRotatorAsync(["next"], env, join(dir, "out-b")),
    ]);
    assert.equal(a.status, 0, a.stderr);
    assert.equal(b.status, 0, b.stderr);
    assert.notEqual(a.outputs.label, b.outputs.label, "two concurrent selections must not both see the same cursor");
    assert.deepEqual([a.outputs.label, b.outputs.label].sort(), ["alpha", "bravo"]);
    const state = JSON.parse(readFileSync(env.GT_ROTATE_STATE, "utf8"));
    assert.equal(state.uses.length, 2);
    assert.deepEqual(state.uses.map((use) => use.label).sort(), ["alpha", "bravo"]);
    assert.equal(existsSync(`${env.GT_ROTATE_STATE}.lock`), false, "the lock directory must be released");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: a stale state lock is recovered, while a live owner causes a bounded timeout", () => {
  const dir = tempDir();
  const env = rotationEnv(dir);
  const lockDir = `${env.GT_ROTATE_STATE}.lock`;
  try {
    const first = runRotator(["next"], env);
    assert.equal(first.status, 0, first.stderr);

    mkdirSync(lockDir, { recursive: true });
    writeFileSync(join(lockDir, "owner.json"), JSON.stringify({ pid: 999_999_999, host: hostname(), startedAt: Date.now() - 60_000, nonce: "stale" }));
    const recovered = runRotator(["next"], { ...env, GT_ROTATE_LOCK_STALE_MS: "30000" });
    assert.equal(recovered.status, 0, recovered.stderr);
    assert.match(recovered.stderr, /removed stale rotation lock/);
    assert.equal(existsSync(lockDir), false);

    mkdirSync(lockDir, { recursive: true });
    writeFileSync(join(lockDir, "owner.json"), JSON.stringify({ pid: process.pid, host: hostname(), startedAt: Date.now(), nonce: "live" }));
    const stateBefore = readFileSync(env.GT_ROTATE_STATE, "utf8");
    const busy = runRotator(["next"], { ...env, GT_ROTATE_LOCK_TIMEOUT_MS: "120", GT_ROTATE_LOCK_STALE_MS: "60000" });
    assert.equal(busy.status, 1);
    assert.match(busy.stderr, /locked by another process/);
    assert.equal(readFileSync(env.GT_ROTATE_STATE, "utf8"), stateBefore, "a busy lock must not partially advance state");
  } finally {
    rmSync(lockDir, { recursive: true, force: true });
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: a short token is still masked before output", () => {
  const dir = tempDir();
  const env = rotationEnv(dir);
  env.GT_TOKENS_JSON = JSON.stringify({ alpha: "short" });
  env.GT_ACCOUNTS = JSON.stringify([account("alpha")]);
  try {
    const run = runRotator(["next"], env);
    assert.equal(run.status, 0, run.stderr);
    assert.match(run.stdout, /^::add-mask::short$/m, "even a short token must be masked");
    const visible = run.stdout.split("\n").filter((line) => !line.startsWith("::add-mask::")).join("\n");
    assert.doesNotMatch(visible, /short/, "the token must not be printed in a normal output line");
    assert.equal(run.outputs.token, "short");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

function writeLocalAccounts(dir) {
  const accounts = join(dir, "accounts.list");
  writeFileSync(accounts, "# label gap cooldown maxHour maxDay jitter\na 0 10 100 100 0\nb 0 10 100 100 0\n");
  return accounts;
}

function localRr(env, args, extraEnv = {}) {
  return spawnSync("sh", [LOCAL_RR, ...args], { encoding: "utf8", env: { ...process.env, ...env, ...extraEnv } });
}

test("hardening: local fallback refuses to repeat the cursor account and recovers a stale lock", () => {
  const dir = tempDir();
  const accounts = writeLocalAccounts(dir);
  const state = join(dir, "rotation.state");
  const env = { GT_ACCOUNTS_FILE: accounts, GT_STATE_FILE: state };
  try {
    const now = Math.floor(Date.now() / 1000);
    writeFileSync(state, `c a\nf b ${now + 60_000}\nu a ${now - 100}\n`);
    const blocked = localRr(env, ["next"]);
    assert.equal(blocked.status, 3, "a cooling b must not make the fallback immediately reuse a");
    assert.equal(blocked.stdout.trim(), "");

    // For the stale-lock part, move the cursor to b so a is the next eligible
    // account; otherwise the anti-repeat rule alone would make next fail.
    writeFileSync(state, `c b\nf b ${now + 60_000}\n`);
    const lock = `${state}.lock`;
    mkdirSync(lock, { recursive: true });
    writeFileSync(join(lock, "owner"), "999999999 1\n");
    const old = new Date(Date.now() - 10 * 60_000);
    utimesSync(lock, old, old);
    const recovered = localRr(env, ["next"]);
    assert.equal(recovered.status, 0, recovered.stderr);
    assert.equal(recovered.stdout.trim(), "a");
    assert.equal(existsSync(lock), false, "the stale lock directory must be cleared");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: local fallback cooldown is exponential and reset by success; reset clears the journal", () => {
  const dir = tempDir();
  const accounts = writeLocalAccounts(dir);
  const state = join(dir, "rotation.state");
  const fixedNow = "2000000000";
  const env = { GT_ACCOUNTS_FILE: accounts, GT_STATE_FILE: state };
  try {
    const nowSec = 2_000_000_000;
    const failed1 = localRr(env, ["report", "a", "failure"], { GT_LOCAL_NOW: fixedNow });
    assert.equal(failed1.status, 0, failed1.stderr);
    const failed2 = localRr(env, ["report", "a", "failure"], { GT_LOCAL_NOW: fixedNow });
    assert.equal(failed2.status, 0, failed2.stderr);
    let journal = readFileSync(state, "utf8");
    assert.match(journal, /^f a (\d+)$/m);
    const cooldownUntil = journal.match(/^f a (\d+)$/m)[1];
    assert.match(journal, /^e a 2$/m, "two failures must be tracked as a streak");
    assert.ok(Number(cooldownUntil) > nowSec, "a cooldown expiry must be persisted");

    const fixed = localRr(env, ["report", "a", "success"], { GT_LOCAL_NOW: fixedNow });
    assert.equal(fixed.status, 0, fixed.stderr);
    journal = readFileSync(state, "utf8");
    assert.match(journal, /^ok a$/m);
    assert.match(journal, /^e a 0$/m);
    const picked = localRr(env, ["next"], { GT_LOCAL_NOW: fixedNow });
    assert.equal(picked.stdout.trim(), "a", "an explicit success clears the cooldown");

    const reset = localRr(env, ["reset"], { GT_LOCAL_NOW: fixedNow });
    assert.equal(reset.status, 0, reset.stderr);
    assert.equal(readFileSync(state, "utf8"), "");
    const status = localRr(env, ["status"], { GT_LOCAL_NOW: fixedNow });
    assert.equal(status.status, 0);
    assert.match(status.stdout, /accounts=2/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: LuCI view, ubus backend, ACL, menu and packaging agree", () => {
  const acl = JSON.parse(readFileSync(ACL, "utf8"))["luci-app-zirgozar"];
  assert.ok(acl.read.ubus["luci.zirgozar"].includes("gtrotate"), "ACL read must grant gtrotate");
  assert.ok(acl.write.ubus["luci.zirgozar"].includes("gtrotate_action"), "ACL write must grant gtrrotate_action");

  const menu = JSON.parse(readFileSync(MENU, "utf8"));
  assert.equal(menu["admin/services/zirgozar/github_tunnel"].action.path, "zirgozar/github_tunnel");

  const backend = readFileSync(BACKEND, "utf8");
  assert.match(backend, /method_gtrotate\(\)/);
  assert.match(backend, /method_gtrotate_action\(\)/);
	assert.match(backend, /^\s*gtrotate\) method_gtrotate ;;$/m);
	assert.match(backend, /^\s*gtrotate_action\) method_gtrotate_action ;;$/m);
  for (const action of ["start", "stop", "restart", "switch", "reset", "token-add", "token-remove", "set"]) {
    assert.ok(backend.includes(`\t\t${action})`) || backend.includes(`\t\t\t\t${action})`) || backend.includes(`${action})`), `backend action missing: ${action}`);
  }
  assert.ok(backend.includes("gt_check_setting"), "UCI set values must go through the per-section validator");
  assert.ok(!backend.includes("gt_apply_setting"), "the old validator name must be gone");
  assert.match(backend, /^gt_wait_running\(\) \{/m, "start/restart must have their wait helper");
  assert.ok(backend.includes("gt_valid_label"), "token labels must be validated");
  assert.doesNotMatch(backend, /printf '\{\\"ok\\":%s[^}]*\$_act/, "backend must not build JSON by raw printf interpolation");

  const view = readFileSync(VIEW, "utf8");
  assert.match(view, /method: 'gtrotate'/);
  assert.match(view, /method: 'gtrotate_action'/);
  assert.match(view, /function truthy\(value\)/);
  assert.doesNotMatch(view, /live\.running === 1 \|\| live\.running === '1'/, "boolean running state must use the shared coercion");
  assert.match(view, /truthy\(r\.ok\)/);
  assert.match(backend, /json_add_object "ring"/, "gtrotate must expose the local anti-ban ring telemetry");
  assert.match(backend, /json_add_string "state" "\$_rstate"/);
  assert.match(view, /live\.ring/, "the view must render the anti-ban ring state");
  assert.match(view, /retry_seconds/);
  const rrSource = readFileSync(LOCAL_RR, "utf8");
  assert.match(rrSource, /^ring_status\(\) \{/m);
  assert.match(rrSource, /ring %s state=%s retry=%d/);
  assert.match(view, /Six hard restarts per window at most/, "the view must state the real restart budget (6 per 10 minutes)");
  assert.doesNotMatch(view, /Three hard restarts per window at most/);
  for (const rel of ["i18n.js", "lang_zh.js", "lang_ru.js"]) {
    const catalog = readFileSync(join(ROOT, "package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar", rel), "utf8");
    assert.ok(catalog.includes("Six hard restarts per window at most"), `${rel} must carry the corrected restart-budget string`);
  }
  assert.ok((view.match(/\.catch\(function\(e\)/g) ?? []).length >= 4, "RPC failures must be caught in every action handler");
  assert.doesNotMatch(view, /On GitHub the same rule runs in Actions: one account per run/, "the view must not claim Actions opens a tunnel session");
  const syntax = spawnSync(process.execPath, ["--check", VIEW], { encoding: "utf8" });
  assert.equal(syntax.status, 0, syntax.stderr);

  const makefile = readFileSync(PKG_MAKEFILE, "utf8");
  assert.match(makefile, /^\/etc\/config\/zirgozar_gt_rotate$/m, "the OpenWrt package must preserve the new UCI config on upgrade");
});

test("hardening: the dispatch workflow uses peek for dry runs and never reports a dry run as success", () => {
  const workflow = readFileSync(DISPATCH, "utf8");
  assert.match(workflow, /gh-account-rotator\.mjs peek/);
  assert.match(workflow, /run-name:.*inputs\.request_id/, "router dispatches must have a unique public run title");
  assert.match(workflow, /GT_CONTROL_MODE:.*inputs\.control_mode.*vars\.GT_CONTROL_MODE/, "router dry runs must override a stale persisted mode");
  assert.match(workflow, /dry_run != true/);
  assert.match(workflow, /Report the real credential outcome/);
  assert.doesNotMatch(workflow, /inputs\.dry_run == true && 'success'/, "dry-run must not fabricate a success outcome");
  assert.doesNotMatch(workflow, /Open the tunnel session/, "the workflow is a credential check, not a hosted tunnel");
  assert.match(workflow, /does not host/);
  assert.equal(workflow.split("key: gt-rotate-state-${{ github.run_id }}-${{ github.run_attempt }}").length - 1, 2, "restore and save must use a per-attempt cache key so a re-run can persist the state it just advanced");
  assert.match(workflow, /github\.event\.repository\.default_branch/, "the pool step must know which branch owns the branch-scoped cache");
  assert.match(workflow, /branch-scoped Actions cache/);
  assert.match(workflow, /vars\.GT_ROTATE_ENABLED == 'true'/, "scheduled runs must require the repository opt-in variable");
  assert.match(workflow, /inputs\.confirm == 'rotate'/, "a real manual run in a repository that is not enabled needs confirm=rotate");
  assert.match(workflow, /^    if: \$\{\{ vars\.GT_ROTATE_ENABLED == 'true' /m, "the execution guard must be a job-level condition so a skipping run checks out and executes nothing");
  assert.match(workflow, /description: "Type 'rotate' to allow one real run/, "the confirm input must explain itself in the dispatch form");
  assert.match(workflow, /refusing to rotate from/);
	assert.doesNotMatch(workflow, /echo[^\n]*(?:\$\{?GT_TOKENS_JSON|steps\.pick\.outputs\.token)/, "the workflow must not echo the pool or the selected token");
});

test("hardening: propagation dry-run is honest, never prints tokens and rejects invalid labels", () => {
  const env = { ...process.env, GT_TOKENS_JSON: JSON.stringify({ alpha: "unit-test-alpha-token", bravo: "unit-test-bravo-token" }) };
  const run = spawnSync("sh", [PROPAGATE, "--dry-run"], { encoding: "utf8", env, timeout: 30_000 });
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stdout, /dry-run complete: no repository, branch or secret was changed/);
  assert.match(run.stdout, /would verify the token, ensure gh-tunnel/);
  assert.doesNotMatch(run.stdout + run.stderr, /unit-test-(?:alpha|bravo)-token/, "dry-run must never echo tokens");
  assert.doesNotMatch(run.stdout, /Every repository now runs/, "an old misleading completion line must be gone");

  const bad = spawnSync("sh", [PROPAGATE, "--dry-run"], {
    encoding: "utf8", timeout: 30_000,
    env: { ...process.env, GT_TOKENS_JSON: JSON.stringify({ "bad label": "unit-test-alpha-token" }) },
  });
  assert.notEqual(bad.status, 0);
  assert.match(bad.stderr, /invalid account label/);
  assert.doesNotMatch(bad.stdout + bad.stderr, /unit-test-alpha-token/);
});

// ---------------------------------------------------------------------------
// Real agent process against a fake HTTP control plane.

async function startFakeControl(leases) {
  const state = { claims: [], reports: [], heartbeats: [], invalid: [], authFailures: [], next: 0 };
  const leasesByKey = new Map();
  const server = http.createServer((req, res) => {
    let body = "";
    req.setEncoding("utf8");
    req.on("data", (chunk) => { body += chunk; });
    req.on("end", () => {
      if (req.headers["x-gt-key"] !== "unit-test-control-shared-key") {
        state.authFailures.push({ path: req.url, present: Boolean(req.headers["x-gt-key"]) });
        res.writeHead(401, { "content-type": "application/json" });
        res.end('{"error":"unauthorized"}');
        return;
      }
      let parsed = {};
      try {
        parsed = body ? JSON.parse(body) : {};
      } catch {
        state.invalid.push({ path: req.url, body });
        res.writeHead(400, { "content-type": "application/json" });
        res.end("{}");
        return;
      }
      res.setHeader("content-type", "application/json");
      if (req.method === "POST" && req.url === "/api/rotation/claim") {
        state.claims.push(parsed);
        // The real control plane honours idempotencyKey for the lease TTL. A
        // response lost to a transient timeout must not make the next retry
        // consume ANOTHER account, so the fake keeps the assignment per key.
        const key = typeof parsed.idempotencyKey === "string" ? parsed.idempotencyKey : "";
        if (key && leasesByKey.has(key)) {
          res.end(JSON.stringify(leasesByKey.get(key)));
          return;
        }
        if (state.next < leases.length) {
          const lease = leases[state.next];
          state.next += 1;
          if (key) leasesByKey.set(key, lease);
          res.end(JSON.stringify(lease));
        } else {
          res.writeHead(429, { "content-type": "application/json" });
          res.end(JSON.stringify({ retryAfterMs: 1000 }));
        }
        return;
      }
      if (req.method === "POST" && req.url === "/api/rotation/report") { state.reports.push(parsed); res.end('{"ok":true}'); return; }
      if (req.method === "POST" && req.url === "/api/rotation/heartbeat") { state.heartbeats.push(parsed); res.end('{"ok":true}'); return; }
      res.writeHead(404, { "content-type": "application/json" });
      res.end("{}");
    });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const url = `http://127.0.0.1:${server.address().port}`;
  return { state, server, url };
}

async function closeFakeControl(server) {
  if (typeof server.closeAllConnections === "function") server.closeAllConnections();
  await new Promise((resolve) => server.close(resolve));
}

function makeAgentFixture(dir, url, hookCommand, extraEnv = {}) {
  const stateDir = join(dir, "run");
  const sessionDir = join(dir, "sessions");
  const tokenDir = join(dir, "tokens");
  const shimDir = join(dir, "bin");
  mkdirSync(stateDir, { recursive: true });
  mkdirSync(sessionDir, { recursive: true });
  mkdirSync(tokenDir, { recursive: true });
  mkdirSync(shimDir, { recursive: true });
  writeFileSync(join(tokenDir, "alpha"), "unit-test-alpha-token\n");
  writeFileSync(join(tokenDir, "bravo"), "unit-test-bravo-token\n");
  chmodSync(join(tokenDir, "alpha"), 0o600);
  chmodSync(join(tokenDir, "bravo"), 0o600);
  // Force the agent's usleep to fail so the millisecond fallback is exercised.
  writeFileSync(join(shimDir, "usleep"), "#!/bin/sh\nexit 1\n");
  chmodSync(join(shimDir, "usleep"), 0o755);
  const env = {
    ...process.env,
    PATH: `${shimDir}:${process.env.PATH}`,
    GT_CONTROL_URL: url,
    GT_AGENT_KEY: "unit-test-control-shared-key",
    GT_STATE_DIR: stateDir,
    GT_SESSION_DIR: sessionDir,
    GT_TOKEN_DIR: tokenDir,
    GT_LOCAL_FALLBACK: "0",
    GT_SWITCH_CMD: hookCommand,
    GT_HEALTH_CMD: "true",
    GT_HEALTH_INTERVAL: "1",
    GT_ROTATE_AFTER: "1",
    GT_WARM_CHECKS: "1",
    GT_OVERLAP_MS: "10",
    GT_LEASE_TTL: "300",
    GT_LABEL: "openwrt-router",
    GT_RUN_ID: "hardening-test",
    GT_LOG_FILE: join(dir, "agent.log"),
    ...extraEnv,
  };
  return { env, stateDir, sessionDir, tokenDir };
}

function startAgent(env) {
  const child = spawn("sh", [AGENT, "run"], { env, stdio: ["ignore", "pipe", "pipe"] });
  let stdout = "";
  let stderr = "";
  child.stdout.on("data", (chunk) => { stdout += String(chunk); });
  child.stderr.on("data", (chunk) => { stderr += String(chunk); });
  const readLogFile = () => {
    try { return readFileSync(env.GT_LOG_FILE, "utf8"); } catch { return ""; }
  };
  return { child, logs: () => `${stdout}\n${stderr}\n--- agent log ---\n${readLogFile()}` };
}

async function stopAgent(child) {
  if (child.exitCode === null) {
    child.kill("SIGTERM");
    await Promise.race([once(child, "exit"), delay(4000)]);
    if (child.exitCode === null) child.kill("SIGKILL");
  }
}

test("hardening+integration: agent stages real sessions, escapes an opaque leaseId and retires the previous lease as success", async () => {
  const dir = tempDir();
  const weirdLease = 'lease-"A"\\1';
  const leases = [
    { leaseId: weirdLease, expiresAt: Math.floor(Date.now() / 1000) + 300, account: { label: "alpha", tokenEnv: "GT_ALPHA_TOKEN" } },
    { leaseId: "lease-bravo-2", expiresAt: Math.floor(Date.now() / 1000) + 300, account: { label: "bravo", tokenEnv: "GT_BRAVO_TOKEN" } },
  ];
  const { state, server, url } = await startFakeControl(leases);
  const hook = join(dir, "switch-hook.sh");
  const hookLog = join(dir, "hook.log");
  writeFileSync(hook, `#!/bin/sh\nprintf 'hook\\n' >> "${hookLog}"\n`);
  chmodSync(hook, 0o755);
  const fixture = makeAgentFixture(dir, url, hook);
  const agent = startAgent(fixture.env);
  try {
    // Wait for the observable outcome (the first lease retired as success) rather
    // than for a raw claim count: a claim retried with the same idempotencyKey
    // after a slow response must not be mistaken for a second lease.
    await waitFor(() => state.reports.some((report) => report.outcome === "success"), 45_000, `agent did not complete the hand-off and retire the first lease as success; logs:\n${agent.logs()}`);
    agent.child.kill("SIGTERM");
    await waitFor(() => state.reports.some((report) => report.outcome === "aborted"), 8000, `agent did not report its lease as aborted on SIGTERM; logs:\n${agent.logs()}`);
    await waitFor(() => agent.child.exitCode !== null, 5000, "agent did not exit after SIGTERM");

    assert.deepEqual(state.invalid, [], "the agent must only send valid JSON");
    assert.deepEqual(state.authFailures, [], "the agent must authenticate every control-plane request");
    assert.equal(state.claims[0].owner, "openwrt-router");
    assert.equal(typeof state.claims[0].ttlSeconds, "number");
    assert.equal(typeof state.claims[0].idempotencyKey, "string");
    assert.ok(state.claims[0].idempotencyKey.length > 0);
    assert.ok(new Set(state.claims.map((claim) => claim.idempotencyKey)).size >= 2, "two distinct claims must use different idempotency keys");

    const success = state.reports.find((report) => report.outcome === "success");
    assert.equal(success.leaseId, weirdLease, "the exact opaque leaseId must survive the JSON round trip");
    assert.equal(success.owner, "openwrt-router");
    assert.equal(success.error, "");
    const aborted = state.reports.find((report) => report.outcome === "aborted");
    assert.equal(aborted.leaseId, "lease-bravo-2");
    assert.equal(aborted.outcome, "aborted", "a clean stop returns the lease without a penalty");

    const sessionDir = fixture.sessionDir;
    const current = readlinkSync(join(sessionDir, "current"));
    assert.match(current, /\/sessions\/bravo-lease-bravo-2$/, "the staged path is sanitised and cannot escape the sessions directory");
    assert.ok(!current.includes('"') && !current.includes("\\"));
    const staged = readdirSync(join(sessionDir, "sessions")).filter((name) => name.startsWith("bravo-"));
    assert.equal(staged.length, 1, "old sessions are cleaned up only after a successful hand-off");
    const tokenPath = join(current, "token");
    assert.equal(readFileSync(tokenPath, "utf8").trim(), "unit-test-bravo-token");
    assert.equal(statSync(tokenPath).mode & 0o777, 0o600, "the staged token file must stay private");
    assert.match(readFileSync(join(fixture.stateDir, "lease"), "utf8"), /^LEASE_ID=lease-bravo-2$/m);
    assert.ok(existsSync(hookLog) && readFileSync(hookLog, "utf8").trim().split("\n").length >= 2, "the switch hook runs for each real stage");
    assert.doesNotMatch(agent.logs(), /unit-test-(?:alpha|bravo)-token/, "the token must never be logged");
  } finally {
    await stopAgent(agent.child);
    await closeFakeControl(server);
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening+integration: a failing switch hook rolls the link back, reports failure and never releases the old lease as success", async () => {
  const dir = tempDir();
  const leases = [
    { leaseId: "lease-alpha-1", expiresAt: Math.floor(Date.now() / 1000) + 300, account: { label: "alpha", tokenEnv: "GT_ALPHA_TOKEN" } },
    { leaseId: "lease-bravo-2", expiresAt: Math.floor(Date.now() / 1000) + 300, account: { label: "bravo", tokenEnv: "GT_BRAVO_TOKEN" } },
  ];
  const { state, server, url } = await startFakeControl(leases);
  const hook = join(dir, "flaky-hook.sh");
  const counter = join(dir, "hook.count");
  writeFileSync(hook, `#!/bin/sh\nn=0\n[ -f "${counter}" ] && n=$(cat "${counter}")\nn=$((n + 1))\nprintf '%s\\n' "$n" >"${counter}"\n[ "$n" -ne 2 ]\n`);
  chmodSync(hook, 0o755);
  const fixture = makeAgentFixture(dir, url, hook);
  const agent = startAgent(fixture.env);
  try {
    await waitFor(
      () => state.reports.some((report) => report.leaseId === "lease-bravo-2" && report.outcome === "failure"),
      45_000,
      `the failed hand-off was not reported; reports=${JSON.stringify(state.reports)} logs:\n${agent.logs()}`,
    );
    const reportsBeforeStop = [...state.reports];
    assert.ok(!reportsBeforeStop.some((report) => report.outcome === "success"), "a failed warm-up must not retire the old lease as success");
    const failure = reportsBeforeStop.find((report) => report.leaseId === "lease-bravo-2");
    assert.match(failure.error, /switch hook failed/);

    const current = readlinkSync(join(fixture.sessionDir, "current"));
    assert.match(current, /\/sessions\/alpha-lease-alpha-1$/, "the previous session must be back in place after rollback");
    assert.match(readFileSync(join(fixture.stateDir, "lease"), "utf8"), /^LEASE_ID=lease-alpha-1$/m, "the old lease stays recorded");
    const count = Number(readFileSync(counter, "utf8").trim());
    assert.ok(count >= 3, `hook calls: ${count} (stage, failed stage, rollback)`);

    agent.child.kill("SIGTERM");
    await waitFor(() => state.reports.some((report) => report.outcome === "aborted" && report.leaseId === "lease-alpha-1"), 8000, `the retained lease was not returned on stop; logs:\n${agent.logs()}`);
    await waitFor(() => agent.child.exitCode !== null, 5000, "agent did not exit after SIGTERM");
    assert.deepEqual(state.invalid, []);
    assert.deepEqual(state.authFailures, [], "the agent must authenticate every control-plane request");
    assert.doesNotMatch(agent.logs(), /unit-test-(?:alpha|bravo)-token/);
  } finally {
    await stopAgent(agent.child);
    await closeFakeControl(server);
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening+integration: the agent rejects a lease id containing whitespace before touching any state", async () => {
  const dir = tempDir();
  const leases = [{ leaseId: "lease id with spaces", expiresAt: Math.floor(Date.now() / 1000) + 300, account: { label: "alpha", tokenEnv: "GT_ALPHA_TOKEN" } }];
  const { state, server, url } = await startFakeControl(leases);
  const fixture = makeAgentFixture(dir, url, "true");
  const agent = startAgent(fixture.env);
  try {
    await waitFor(() => state.claims.length >= 1, 35_000, `agent did not claim; logs:\n${agent.logs()}`);
    const logHas = (needle) => {
      try { return readFileSync(fixture.env.GT_LOG_FILE, "utf8").includes(needle); } catch { return false; }
    };
    await waitFor(() => logHas("invalid claim response"), 12_000, `an unsafe lease was not rejected; logs:\n${agent.logs()}`);
    await delay(1200);
    assert.equal(state.reports.length, 0, "an invalid claim must never be reported as if it were a lease");
    assert.equal(existsSync(join(fixture.stateDir, "lease")), false, "an invalid lease must not be persisted");
    assert.equal(existsSync(join(fixture.sessionDir, "current")), false, "no session may be staged for an invalid lease");
    assert.deepEqual(readdirSync(join(fixture.sessionDir, "sessions")), [], "the sessions directory must stay empty");
    assert.doesNotMatch(agent.logs() + readFileSync(fixture.env.GT_LOG_FILE, "utf8"), /unit-test-alpha-token/, "the token must never be logged");
  } finally {
    await stopAgent(agent.child);
    await closeFakeControl(server);
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: propagation keys secrets by the explicit label and keeps push_files side effects in a subshell", () => {
  const src = readFileSync(PROPAGATE, "utf8");
  for (const needle of [
    "push_files() { # push_files <owner> <repo> <token> <label>",
    '_p_label="${4:-}"',
    'JSON.stringify({ [k]: t[k] })',
    'if ( push_files "$owner" "$REPO_NAME" "$token" "$label" ); then',
    "share one credential",
    'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraheader',
    'Git must support GIT_CONFIG_COUNT (Git 2.31 or newer); refusing token-bearing argv fallback',
    'install_managed_file()',
    'refusing to overwrite an existing non-managed file',
    'git add .github/workflows/gt-rotate-dispatch.yml contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs',
    'classic token lacks required scope(s)',
    'Xx]-[Oo][Aa]uth-[Ss]copes',
    'token permissions:',
    '--enable-rotation',
    '--only',
    'ENABLE_ROTATION',
    'GT_ROTATE_ENABLED',
    'rotation stays disabled',
  ]) {
    assert.ok(src.includes(needle), `propagate-github-tunnel.sh is missing: ${needle}`);
  }
  assert.ok(!src.includes("token_label"), "the reverse value lookup (label resolved by token value) must be gone");
  assert.doesNotMatch(src, /git\s+-c\s+http\.extraheader/, "Git credentials must never fall back to argv");
  assert.doesNotMatch(src, /git add \.github contrib/, "staging must not sweep user-owned repository files");

  const agent = readFileSync(AGENT, "utf8");
  const runStart = agent.indexOf("cmd_run() {");
  assert.ok(runStart > 0, "cmd_run must exist");
  const trapsAt = agent.indexOf("trap 'on_signal TERM' TERM", runStart);
  const pidAt = agent.indexOf('"$PID_FILE.$$"', runStart);
  assert.ok(trapsAt > runStart && pidAt > trapsAt, "signal traps must be installed before the pid file becomes visible");
  const idleAt = agent.indexOf('sleep_ms "$((GT_HEALTH_INTERVAL * 1000))" &', runStart);
  assert.ok(idleAt > 0, "the idle sleep must run in the background so a trapped SIGUSR1 interrupts wait(1)");
  assert.ok(agent.includes('_idle_sleep_pid=$!\n\t\twait "$_idle_sleep_pid" 2>/dev/null'), "the idle sleep must be waited for so the loop can react to a trap");
  for (const file of ["gt-rotate-agent.sh", "gt-rotate-local-rr.sh", "gt-rotate-watchdog.sh", "propagate-github-tunnel.sh", "install-gt-rotate.sh", "zirgozar-gt-rotate.init", "zirgozar-gt-provision.init"]) {
    const text = readFileSync(join(ROTATE, file), "utf8");
    assert.doesNotMatch(text, /^\s*(?:declare\s|typeset\s|shopt\s|set\s+-o\s+pipefail|local\s+-[aA])/m, `${file} contains a Bash-only construct`);
  }
});

test("hardening: propagation fails closed when Git cannot keep auth config out of argv", () => {
  const dir = tempDir();
  const bin = join(dir, "bin");
  const capture = join(dir, "capture");
  mkdirSync(bin, { recursive: true });
  mkdirSync(capture, { recursive: true });
  writeFileSync(join(bin, "git"), [
    "#!/bin/sh",
    'printf \'%s\\n\' "$*" >> "$CAPTURE_DIR/git.log"',
    'case " $* " in *" config --get gt.rotate.probe "*) exit 1 ;; esac',
    "exit 0",
    "",
  ].join("\n"), { mode: 0o755 });
  writeFileSync(join(bin, "gh"), [
    "#!/bin/sh",
    'printf \'%s\\n\' "$*" >> "$CAPTURE_DIR/gh.log"',
    'case "$1:$2" in',
    '  api:user) printf "acct-alpha\\n" ;;',
    '  api:-i) exit 0 ;;',
    "  *) exit 0 ;;",
    "esac",
    "",
  ].join("\n"), { mode: 0o755 });
  const token = "unit-test-legacy-git-credential";
  try {
    const run = spawnSync("sh", [PROPAGATE, "--apply", "--only", "alpha", "--source", ROOT], {
      encoding: "utf8", timeout: 30_000,
      env: { ...process.env, PATH: bin + ":" + process.env.PATH, GT_TOKENS_JSON: JSON.stringify({ alpha: token }), CAPTURE_DIR: capture },
    });
    assert.equal(run.status, 1, run.stdout);
    assert.match(run.stderr, /Git must support GIT_CONFIG_COUNT \(Git 2\.31 or newer\); refusing token-bearing argv fallback/);
    assert.doesNotMatch(run.stdout + run.stderr, new RegExp(token));
    const gitLog = readFileSync(join(capture, "git.log"), "utf8");
    assert.match(gitLog, /config --get gt.rotate.probe/);
    assert.doesNotMatch(gitLog, /clone|push/);
    const ghLog = readFileSync(join(capture, "gh.log"), "utf8");
    assert.doesNotMatch(ghLog, /repo|secret/, "no repository mutation may happen when secure Git auth is unavailable");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("hardening: propagation refuses to overwrite an existing user-owned workflow", () => {
  const dir = tempDir();
  const bin = join(dir, "bin");
  const capture = join(dir, "capture");
  mkdirSync(bin, { recursive: true });
  mkdirSync(capture, { recursive: true });
  const fakeGit = [
    "#!/bin/sh",
    'case " $* " in *" config --get gt.rotate.probe "*) [ "\${GIT_CONFIG_COUNT:-}" = "1" ] && [ "\${GIT_CONFIG_KEY_0:-}" = "gt.rotate.probe" ] && [ "\${GIT_CONFIG_VALUE_0:-}" = "ok" ] && { printf "ok\\n"; exit 0; }; exit 1 ;; esac',
    'printf \'%s\\n\' "$*" >> "$CAPTURE_DIR/git.log"',
    'if [ "$1" = clone ]; then dest="$6"; mkdir -p "$dest/.github/workflows"; printf "%s" "user-owned workflow" > "$dest/.github/workflows/gt-rotate-dispatch.yml"; /bin/cp "$dest/.github/workflows/gt-rotate-dispatch.yml" "$CAPTURE_DIR/workflow.snapshot"; fi',
    "exit 0",
    "",
  ].join("\n");
  const fakeGh = [
    "#!/bin/sh",
    'printf \'%s\\n\' "$*" >> "$CAPTURE_DIR/gh.log"',
    'case "$1:$2" in',
    '  api:user) printf "acct-alpha\\n" ;;',
    '  api:-i) exit 0 ;;',
    '  repo:view) exit 0 ;;',
    "  *) exit 0 ;;",
    "esac",
    "",
  ].join("\n");
  const fakeCp = [
    "#!/bin/sh",
    'printf \'%s\\n\' "$*" >> "$CAPTURE_DIR/cp.log"',
    'exec /bin/cp "$@"',
    "",
  ].join("\n");
  writeFileSync(join(bin, "git"), fakeGit, { mode: 0o755 });
  writeFileSync(join(bin, "gh"), fakeGh, { mode: 0o755 });
  writeFileSync(join(bin, "cp"), fakeCp, { mode: 0o755 });
  const token = "unit-test-user-owned-workflow-token";
  try {
    const run = spawnSync("sh", [PROPAGATE, "--apply", "--only", "alpha", "--source", ROOT], {
      encoding: "utf8", timeout: 30_000,
      env: { ...process.env, PATH: bin + ":" + process.env.PATH, GT_TOKENS_JSON: JSON.stringify({ alpha: token }), CAPTURE_DIR: capture },
    });
    assert.equal(run.status, 1, run.stdout);
    assert.match(run.stderr, /refusing to overwrite an existing non-managed file/);
    assert.doesNotMatch(run.stdout + run.stderr, new RegExp(token));
    assert.equal(readFileSync(join(capture, "workflow.snapshot"), "utf8"), "user-owned workflow");
    assert.equal(existsSync(join(capture, "cp.log")), false, "the install must not call cp over the existing file");
    const gitLog = readFileSync(join(capture, "git.log"), "utf8");
    assert.match(gitLog, /clone/);
    assert.doesNotMatch(gitLog, /push/);
    const ghLog = readFileSync(join(capture, "gh.log"), "utf8");
    assert.doesNotMatch(ghLog, /secret set/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("hardening+integration: propagation stores each repository secret under the explicit label, never a reverse lookup (fake gh/git)", () => {
  const dir = tempDir();
  const bin = join(dir, "bin");
  const capture = join(dir, "capture");
  mkdirSync(bin, { recursive: true });
  mkdirSync(capture, { recursive: true });
  const shared = "unit-test-shared-credential";
  const charlie = "unit-test-charlie-credential";
  const pool = { alpha: shared, bravo: shared, charlie };
  const fakeGit = [
    "#!/bin/sh",
    'printf \'%s\\n\' "$*" >> "$CAPTURE_DIR/git.log"',
    'case " $* " in *" config --get gt.rotate.probe "*) [ "${GIT_CONFIG_COUNT:-}" = "1" ] && [ "${GIT_CONFIG_KEY_0:-}" = "gt.rotate.probe" ] && [ "${GIT_CONFIG_VALUE_0:-}" = "ok" ] && { printf "ok\\n"; exit 0; }; exit 1 ;; esac',
    'case "$1" in clone) mkdir -p "$6" ;; esac',
    'case " $* " in *" diff --cached --quiet "*) exit 1 ;; esac',
    "exit 0",
    "",
  ].join("\n");
  const fakeGh = [
    "#!/bin/sh",
    'cmd="$1"; shift',
    'case "$cmd" in',
    "  api)",
    '    case "$1" in',
    "      user)",
    '        case "$GH_TOKEN" in',
    "          *shared*) printf 'acct-alpha\\n' ;;",
    "          *charlie*) printf 'acct-charlie\\n' ;;",
    "          *) exit 1 ;;",
    "        esac ;;",
    "      *) exit 1 ;;",
    "    esac ;;",
    "  repo)",
    '    case "$1" in',
    "      view) exit 1 ;;",
    "      create) exit 0 ;;",
    "      *) exit 1 ;;",
    "    esac ;;",
    "  secret)",
    '    [ "$1" = set ] || exit 1',
    '    n="$(cat "$CAPTURE_DIR/secret.count" 2>/dev/null || printf 0)"',
    "    n=$((n + 1))",
    '    printf \'%s\' "$n" > "$CAPTURE_DIR/secret.count"',
    '    cat > "$CAPTURE_DIR/secret.$n.json"',
    "    exit 0 ;;",
    "  *) exit 1 ;;",
    "esac",
    "",
  ].join("\n");
  writeFileSync(join(bin, "git"), fakeGit, { mode: 0o755 });
  writeFileSync(join(bin, "gh"), fakeGh, { mode: 0o755 });
  try {
    const run = spawnSync("sh", [PROPAGATE, "--apply", "--repo", "gh-tunnel", "--source", ROOT], {
      encoding: "utf8",
      timeout: 60_000,
      env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, GT_TOKENS_JSON: JSON.stringify(pool), CAPTURE_DIR: capture },
    });
    assert.equal(run.status, 0, `propagation failed.\nstdout: ${run.stdout}\nstderr: ${run.stderr}`);
    assert.match(run.stderr, /labels alpha, bravo share one credential/, "duplicate credentials must be reported");
    assert.match(run.stdout, /-> account acct-alpha/);
    assert.match(run.stdout, /-> account acct-charlie/);
    assert.match(run.stdout, /rotation stays disabled for acct-alpha\/gh-tunnel/, "without --enable-rotation a new repository must not be opted into scheduled runs");
    assert.equal((run.stdout.match(/-> account acct-alpha/g) ?? []).length, 2, "both labels of the shared credential are provisioned");

    const count = Number(readFileSync(join(capture, "secret.count"), "utf8").trim());
    assert.equal(count, 3, "one secret upload per label");
    const uploaded = [1, 2, 3].map((n) => JSON.parse(readFileSync(join(capture, `secret.${n}.json`), "utf8")));
    assert.deepEqual(uploaded, [{ alpha: shared }, { bravo: shared }, { charlie }], "each secret must be keyed by the label being provisioned");
    const leaked = run.stdout + run.stderr;
    assert.ok(!leaked.includes(shared) && !leaked.includes(charlie), "tokens must never be echoed");

    const gitLog = readFileSync(join(capture, "git.log"), "utf8");
    assert.ok(!gitLog.includes(shared) && !gitLog.includes(charlie), "no raw token may reach git's argv or log");
    assert.ok(!gitLog.includes(Buffer.from(`x-access-token:${shared}`).toString("base64")), "no encoded credential may reach git's argv or log");
    assert.match(gitLog, /remote add origin https:\/\/github\.com\/acct-alpha\/gh-tunnel\.git/);
    assert.match(gitLog, /push --quiet -u origin HEAD:refs\/heads\/main/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening+integration: a fast-switch request interrupts the agent's idle sleep instead of waiting a full health interval", async () => {
  const dir = tempDir();
  const leases = [
    { leaseId: "lease-alpha-1", expiresAt: Math.floor(Date.now() / 1000) + 300, account: { label: "alpha", tokenEnv: "GT_ALPHA_TOKEN" } },
    { leaseId: "lease-bravo-2", expiresAt: Math.floor(Date.now() / 1000) + 300, account: { label: "bravo", tokenEnv: "GT_BRAVO_TOKEN" } },
  ];
  const { state, server, url } = await startFakeControl(leases);
  const fixture = makeAgentFixture(dir, url, "true", { GT_HEALTH_INTERVAL: "30", GT_ROTATE_AFTER: "3600" });
  const agent = startAgent(fixture.env);
  try {
    await waitFor(() => state.claims.length >= 1, 35_000, `agent did not claim the first lease; logs:\n${agent.logs()}`);
    const leaseFile = join(fixture.stateDir, "lease");
    const leaseIs = (id) => {
      try { return readFileSync(leaseFile, "utf8").includes(`LEASE_ID=${id}`); } catch { return false; }
    };
    await waitFor(() => leaseIs("lease-alpha-1"), 12_000, `the first lease was not persisted; logs:\n${agent.logs()}`);
    // The loop is about to enter a 30-second idle sleep after its heartbeat. Let
    // it get there, so a fast switch is only possible if the sleep can be
    // interrupted by the trapped SIGUSR1.
    await delay(1500);
    const switchStart = Date.now();
    const request = spawnSync("sh", [AGENT, "request-switch"], { env: fixture.env, encoding: "utf8", timeout: 15_000 });
    assert.equal(request.status, 0, `request-switch failed: ${request.stderr}`);
    // The second LEASE (not a retried claim: the fake returns the same lease for
    // the same idempotency key) proves the switch was not stuck behind sleep.
    await waitFor(() => leaseIs("lease-bravo-2"), 15_000, `the switch waited behind the 30s idle sleep; logs:\n${agent.logs()}`);
    assert.ok(Date.now() - switchStart < 10_000, "a fast switch must not wait for the remaining probe interval");
    assert.match(readlinkSync(join(fixture.sessionDir, "current")), /\/sessions\/bravo-lease-bravo-2$/);
    await waitFor(() => state.reports.some((report) => report.leaseId === "lease-alpha-1" && report.outcome === "success"), 10_000, `the first lease was not retired as success; logs:\n${agent.logs()}`);
    assert.deepEqual(state.invalid, []);
    assert.deepEqual(state.authFailures, [], "the agent must authenticate every control-plane request");
    agent.child.kill("SIGTERM");
    await waitFor(() => state.reports.some((report) => report.leaseId === "lease-bravo-2" && report.outcome === "aborted"), 8000, `the second lease was not returned on stop; logs:\n${agent.logs()}`);
    await waitFor(() => agent.child.exitCode !== null, 5000, "agent did not exit after SIGTERM");
  } finally {
    await stopAgent(agent.child);
    await closeFakeControl(server);
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: local fallback reports per-account anti-ban state for telemetry and the LuCI ring view", () => {
  const dir = tempDir();
  try {
    const accounts = join(dir, "accounts.list");
    const state = join(dir, "rotation.state");
    const now = 2_000_100_000;
    writeFileSync(accounts, "a 600 900 8 60 0\nb 600 900 8 60 0\nc 600 900 8 60 0\n");
    writeFileSync(state, ["c c", `u c ${now - 10}`, `u a ${now - 100}`, `f b ${now + 120}`, "e b 2", "e a 1"].join("\n") + "\n");
    const run = spawnSync("sh", [LOCAL_RR, "status"], {
      encoding: "utf8", timeout: 30_000,
      env: { ...process.env, GT_ACCOUNTS_FILE: accounts, GT_STATE_FILE: state, GT_LOCAL_NOW: String(now) },
    });
    assert.equal(run.status, 0, run.stderr);
    assert.match(run.stdout, /accounts=3/);
    const readRing = (stdout) => {
      const ring = {};
      for (const line of stdout.split("\n")) {
        if (!line.startsWith("ring ")) continue;
        const [kind, label, ...tokens] = line.split(/\s+/);
        assert.equal(kind, "ring");
        ring[label] = Object.fromEntries(tokens.map((token) => {
          const at = token.indexOf("=");
          return [token.slice(0, at), token.slice(at + 1)];
        }));
      }
      return ring;
    };
    const ring = readRing(run.stdout);
    assert.deepEqual(Object.keys(ring).sort(), ["a", "b", "c"]);
    // a: one use 100s ago with a 600s base gap and no jitter -> 500s left.
    assert.equal(ring.a.state, "gap");
    assert.equal(ring.a.retry, "500");
    assert.equal(ring.a.next, String(now + 500));
    assert.equal(ring.a.hour, "1/8");
    assert.equal(ring.a.streak, "1");
    // b: cooling for another 120s with a two-failure streak.
    assert.equal(ring.b.state, "cooldown");
    assert.equal(ring.b.retry, "120");
    assert.equal(ring.b.cooldown, "120");
    assert.equal(ring.b.streak, "2");
    // c: the cursor (last used) account is skipped before the gap check; the
    // reported next time is the earliest the time-based constraints allow.
    assert.equal(ring.c.state, "anti_repeat");
    assert.equal(ring.c.hour, "1/8");
    assert.equal(ring.c.retry, "590");
    assert.equal(ring.c.next, String(now + 590));

    // Hourly and daily caps expose when the window rolls forward.
    const capsAccounts = join(dir, "caps.list");
    const capsState = join(dir, "caps.state");
    const capNow = 2_000_200_000;
    writeFileSync(capsAccounts, "a 0 900 1 100 0\nb 0 900 100 1 0\nc 0 900 100 100 0\n");
    writeFileSync(capsState, ["c c", `u a ${capNow - 10}`, `u b ${capNow - 5}`].join("\n") + "\n");
    const capped = spawnSync("sh", [LOCAL_RR, "status"], {
      encoding: "utf8", timeout: 30_000,
      env: { ...process.env, GT_ACCOUNTS_FILE: capsAccounts, GT_STATE_FILE: capsState, GT_LOCAL_NOW: String(capNow) },
    });
    assert.equal(capped.status, 0, capped.stderr);
    const caps = readRing(capped.stdout);
    assert.equal(caps.a.state, "hourly_cap");
    assert.equal(caps.a.retry, "3590");
    assert.equal(caps.a.hour, "1/1");
    assert.equal(caps.b.state, "daily_cap");
    assert.equal(caps.b.retry, "86395");
    assert.equal(caps.b.day, "1/1");
    assert.equal(caps.c.state, "anti_repeat");
    assert.equal(caps.c.retry, "0");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening+integration: a classic token without the workflow scope is skipped before any repository call (fake gh)", () => {
  const dir = tempDir();
  const bin = join(dir, "bin");
  const capture = join(dir, "capture");
  mkdirSync(bin, { recursive: true });
  mkdirSync(capture, { recursive: true });
  const token = "unit-test-dave-credential";
  const fakeGit = ["#!/bin/sh", 'printf \'%s\\n\' "$*" >> "$CAPTURE_DIR/git.log"', "exit 0", ""].join("\n");
  const fakeGh = [
    "#!/bin/sh",
    'cmd="$1"; shift',
    'case "$cmd" in',
    "  api)",
    '    if [ "$1" = "-i" ]; then printf \'HTTP/2 200\\r\\nx-oauth-scopes: repo\\r\\n\\r\\n\'; exit 0; fi',
    '    case "$1" in user) printf \'acct-dave\\n\' ;; *) exit 1 ;; esac ;;',
    "  repo|secret) exit 0 ;;",
    "  *) exit 1 ;;",
    "esac",
    "",
  ].join("\n");
  writeFileSync(join(bin, "git"), fakeGit, { mode: 0o755 });
  writeFileSync(join(bin, "gh"), fakeGh, { mode: 0o755 });
  try {
    const run = spawnSync("sh", [PROPAGATE, "--apply", "--repo", "gh-tunnel", "--source", ROOT], {
      encoding: "utf8", timeout: 60_000,
      env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, GT_TOKENS_JSON: JSON.stringify({ dave: token }), CAPTURE_DIR: capture },
    });
    assert.equal(run.status, 1, `a token missing the workflow scope must fail the run: ${run.stdout}\n${run.stderr}`);
    assert.match(run.stderr, /classic token lacks required scope\(s\): workflow; skipped \(needs repo and workflow\)/);
    assert.match(run.stdout, /summary: applied=0 skipped=1 failed=0/);
    assert.ok(!run.stdout.includes(token) && !run.stderr.includes(token), "the token must never be echoed");
    assert.equal(existsSync(join(capture, "git.log")), false, "no git command may run for a token that cannot push workflow files");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

function singleStoredTokenFixture(env) {
  const tokenDir = env.GT_TOKEN_DIR;
  const sessionDir = env.GT_SESSION_DIR;
  rmSync(tokenDir, { recursive: true, force: true });
  mkdirSync(tokenDir, { recursive: true });
  writeFileSync(join(tokenDir, "shm37944"), "unit-test-shm37944-credential-0123456789", { mode: 0o600 });
  // A tuning list whose labels have no token files: exactly the setup that used
  // to leave a running agent with no lease even though a token was stored.
  writeFileSync(join(sessionDir, "accounts.list"), "# tuning only\ngt-alpha 300 900 8 60 90\ngt-bravo 300 900 8 60 90\n", { mode: 0o600 });
}

test("hardening: the offline ring is built from token files, ignores stale tuning labels and cleans its temporary list", () => {
  const dir = tempDir();
  const tokens = join(dir, "tokens");
  mkdirSync(tokens, { recursive: true });
  writeFileSync(join(tokens, "shm37944"), "unit-test-shm37944-credential-0123456789", { mode: 0o600 });
  writeFileSync(join(tokens, "tiny"), "", { mode: 0o600 });
  const accounts = join(dir, "accounts.list");
  writeFileSync(accounts, "shm37944 120 600 5 30 10\ngt-alpha 300 900 8 60 90\ngt-bravo 300 900 8 60 90\n");
  const state = join(dir, "rotation.state");
  const env = { ...process.env, GT_ACCOUNTS_FILE: accounts, GT_STATE_FILE: state, GT_TOKEN_DIR: tokens, GT_LOCAL_NOW: "2000000000" };
  try {
    const next = spawnSync("sh", [LOCAL_RR, "next"], { encoding: "utf8", env, timeout: 30_000 });
    assert.equal(next.status, 0, next.stderr);
    assert.equal(next.stdout.trim(), "shm37944", "the only usable account is the stored token label, not a stale label from accounts.list");
    const st = readFileSync(state, "utf8");
    assert.match(st, /^u shm37944 2000000000$/m);
    assert.match(st, /^c shm37944$/m);
    assert.doesNotMatch(st, /gt-alpha|gt-bravo|tiny/);
    const status = spawnSync("sh", [LOCAL_RR, "status"], { encoding: "utf8", env, timeout: 30_000 });
    assert.equal(status.status, 0, status.stderr);
    assert.match(status.stdout, /^accounts=1$/m);
    assert.match(status.stdout, /^cursor=shm37944$/m);
    assert.match(status.stdout, /^ring shm37944 state=gap retry=1[0-2]\d /m, "the tuning line for the token label is applied (120s gap + jitter below 10s)");
    assert.doesNotMatch(status.stdout, /^ring gt-alpha/m, "a tuning entry without a token file is not an account");
    assert.doesNotMatch(status.stdout, /tiny/, "an empty token file is not an account");
    assert.equal(readdirSync(tmpdir()).filter((name) => name.startsWith("gt-rr-accounts.")).length, 0, "the temporary merged list is removed before exit");
    // Without a token directory (manual CLI use) the static list keeps working unchanged.
    const legacy = spawnSync("sh", [LOCAL_RR, "status"], { encoding: "utf8", env: { ...env, GT_TOKEN_DIR: "" }, timeout: 30_000 });
    assert.equal(legacy.status, 0, legacy.stderr);
    assert.match(legacy.stdout, /^ring gt-alpha /m, "manual use of accounts.list keeps working");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening+integration: --only narrows provisioning to named labels and --enable-rotation is the only way to opt a new repository into scheduled runs (fake gh/git)", () => {
  const dir = tempDir();
  const bin = join(dir, "bin");
  const capture = join(dir, "capture");
  mkdirSync(bin, { recursive: true });
  mkdirSync(capture, { recursive: true });
  const tokenAlpha = "unit-test-alpha-credential";
  const tokenDelta = "unit-test-delta-credential";
  const pool = { alpha: tokenAlpha, delta: tokenDelta };
  const fakeGit = [
    "#!/bin/sh",
    'printf \'%s\\n\' "$*" >> "$CAPTURE_DIR/git.log"',
    'case " $* " in *" config --get gt.rotate.probe "*) [ "${GIT_CONFIG_COUNT:-}" = "1" ] && [ "${GIT_CONFIG_KEY_0:-}" = "gt.rotate.probe" ] && [ "${GIT_CONFIG_VALUE_0:-}" = "ok" ] && { printf "ok\\n"; exit 0; }; exit 1 ;; esac',
    'case "$1" in clone) mkdir -p "$6" ;; esac',
    'case " $* " in *" diff --cached --quiet "*) exit 1 ;; esac',
    "exit 0",
    "",
  ].join("\n");
  const fakeGh = [
    "#!/bin/sh",
    'cmd="$1"; shift',
    'case "$cmd" in',
    "  api)",
    '    case "$1" in',
    '      user) case "$GH_TOKEN" in *alpha*) printf \'acct-alpha\\n\' ;; *delta*) printf \'acct-delta\\n\' ;; *) exit 1 ;; esac ;;',
    "      -i) exit 0 ;;",
    "      *) exit 1 ;;",
    "    esac ;;",
    "  repo)",
    '    case "$1" in',
    "      view) exit 1 ;;",
    "      create) exit 0 ;;",
    "      *) exit 1 ;;",
    "    esac ;;",
    "  secret)",
    '    [ "$1" = set ] || exit 1',
    '    cat > "$CAPTURE_DIR/secret.json"',
    "    exit 0 ;;",
    "  variable)",
    '    [ "$1" = set ] || exit 1',
    '    printf \'%s\\n\' "$*" >> "$CAPTURE_DIR/variable.log"',
    "    exit 0 ;;",
    "  *) exit 1 ;;",
    "esac",
    "",
  ].join("\n");
  writeFileSync(join(bin, "git"), fakeGit, { mode: 0o755 });
  writeFileSync(join(bin, "gh"), fakeGh, { mode: 0o755 });
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, GT_TOKENS_JSON: JSON.stringify(pool), CAPTURE_DIR: capture };
  try {
    // Default mode is preview: even --enable-rotation changes nothing without --apply.
    const preview = spawnSync("sh", [PROPAGATE, "--repo", "gh-tunnel", "--source", ROOT, "--enable-rotation"], { encoding: "utf8", timeout: 60_000, env });
    assert.equal(preview.status, 0, preview.stderr);
    assert.match(preview.stdout, /preview only: re-run with --apply/);
    assert.equal(existsSync(join(capture, "secret.json")), false, "preview must not upload a secret");
    assert.equal(existsSync(join(capture, "variable.log")), false, "preview must not set a variable");

    // --only delta --apply: only delta is provisioned; no opt-in for scheduled runs.
    const only = spawnSync("sh", [PROPAGATE, "--apply", "--only", "delta", "--repo", "gh-tunnel", "--source", ROOT], { encoding: "utf8", timeout: 60_000, env });
    assert.equal(only.status, 0, `${only.stdout}\n${only.stderr}`);
    assert.match(only.stdout, /-> account acct-delta/);
    assert.doesNotMatch(only.stdout, /-> account acct-alpha/, "--only must leave the other pool accounts untouched");
    const gitLog = readFileSync(join(capture, "git.log"), "utf8");
    assert.match(gitLog, /remote add origin https:\/\/github\.com\/acct-delta\/gh-tunnel\.git/);
    assert.doesNotMatch(gitLog, /acct-alpha/, "nothing may be cloned, created or pushed for a label excluded by --only");
    assert.match(only.stdout, /rotation stays disabled for acct-delta\/gh-tunnel/);
    assert.equal(existsSync(join(capture, "variable.log")), false, "without --enable-rotation no repository variable may be set");

    // Explicit opt-in: the variable is set, for the selected label only.
    const enabled = spawnSync("sh", [PROPAGATE, "--apply", "--enable-rotation", "--only", "delta", "--repo", "gh-tunnel", "--source", ROOT], { encoding: "utf8", timeout: 60_000, env });
    assert.equal(enabled.status, 0, `${enabled.stdout}\n${enabled.stderr}`);
    assert.match(enabled.stdout, /rotation enabled for acct-delta\/gh-tunnel/);
    const variable = readFileSync(join(capture, "variable.log"), "utf8");
    assert.match(variable, /^set GT_ROTATE_ENABLED --body true --repo acct-delta\/gh-tunnel$/m);
    assert.doesNotMatch(variable, /acct-alpha/);
    assert.ok(!(enabled.stdout + enabled.stderr + only.stdout + only.stderr).includes(tokenAlpha), "tokens must never be echoed");
    assert.ok(!(enabled.stdout + enabled.stderr + only.stdout + only.stderr).includes(tokenDelta), "tokens must never be echoed");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening+integration: a single stored token is enough for the offline ring; the agent adopts a local lease and status reports it", async () => {
  const dir = tempDir();
  const fixture = makeAgentFixture(dir, "http://127.0.0.1:9", "true", { GT_LOCAL_FALLBACK: "1", GT_LOCAL_RR: LOCAL_RR, GT_ROTATE_AFTER: "3600" });
  singleStoredTokenFixture(fixture.env);
  const agent = startAgent(fixture.env);
  const stateDir = fixture.stateDir;
  const sessionDir = join(stateDir, "..", "sessions");
  const leaseFile = join(stateDir, "lease");
  const leaseText = () => { try { return readFileSync(leaseFile, "utf8"); } catch { return ""; } };
  try {
    await waitFor(() => /^LEASE_ACCOUNT=shm37944$/m.test(leaseText()), 35_000, `the stored token never became a local lease; logs:\n${agent.logs()}`);
    const lease = leaseText();
    assert.match(lease, /^LEASE_MODE=local$/m);
    assert.match(lease, /^LEASE_ID=local-/m, "a local lease id includes the epoch, pid and a sequence");
    const rrState = join(sessionDir, "rotation.state");
    const st = readFileSync(rrState, "utf8");
    assert.match(st, /^c shm37944$/m, "the cursor is the account that was selected");
    assert.match(st, /^u shm37944 \d+$/m);
    assert.doesNotMatch(st, /^u gt-(alpha|bravo) /m, "stale tuning labels must never be selected");
    assert.doesNotMatch(st, /^f shm37944 /m, "the account must not be on cooldown");
    const current = readlinkSync(join(sessionDir, "current"));
    assert.match(current, /\/sessions\/shm37944-local-/);
    assert.equal(readFileSync(join(current, "token"), "utf8").trim(), "unit-test-shm37944-credential-0123456789");
    assert.equal(statSync(join(current, "token")).mode & 0o777, 0o600);

    const status = spawnSync("sh", [AGENT, "status"], { encoding: "utf8", env: fixture.env, timeout: 20_000 });
    assert.equal(status.status, 0, status.stderr);
    assert.match(status.stdout, /^lease=local-[^ ]+ account=shm37944 mode=local age=\d+s$/m);
    assert.match(status.stdout, /^health=ok$/m);
    assert.match(status.stdout, /^last_mode=local$/m);
    assert.match(status.stdout, /^last_result=adopted$/m);
    assert.match(status.stdout, /^last_error=$/m, "a successful adoption has no error");
    assert.match(status.stdout, /^last_age=\d+$/m);

    const rrEnv = { ...fixture.env, GT_ACCOUNTS_FILE: join(sessionDir, "accounts.list"), GT_STATE_FILE: rrState };
    const rrStatus = spawnSync("sh", [LOCAL_RR, "status"], { encoding: "utf8", env: rrEnv, timeout: 20_000 });
    assert.equal(rrStatus.status, 0, rrStatus.stderr);
    assert.match(rrStatus.stdout, /^accounts=1$/m);
    assert.match(rrStatus.stdout, /^cursor=shm37944$/m);
    assert.match(rrStatus.stdout, /^ring shm37944 state=/m, "the page's ring is built from the stored token");
    assert.doesNotMatch(rrStatus.stdout, /^ring gt-alpha/m);

    const all = agent.logs() + status.stdout + rrStatus.stdout;
    assert.doesNotMatch(all, /unit-test-shm37944-credential/, "the token must never reach logs or status output");
    assert.match(agent.logs(), /offline round-robin selected shm37944/);
  } finally {
    await stopAgent(agent.child);
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening+integration: a first lease is adopted while the tunnel is still warming up, kept without an account penalty, and stays once it becomes healthy", async () => {
  const dir = tempDir();
  const flag = join(dir, "healthy");
  const fixture = makeAgentFixture(dir, "http://127.0.0.1:9", "true", {
    GT_LOCAL_FALLBACK: "1", GT_LOCAL_RR: LOCAL_RR, GT_ROTATE_AFTER: "3600",
    GT_HEALTH_CMD: `test -f '${flag}'`, GT_HEALTH_INTERVAL: "1",
  });
  singleStoredTokenFixture(fixture.env);
  const agent = startAgent(fixture.env);
  const stateDir = fixture.stateDir;
  const leaseFile = join(stateDir, "lease");
  const rrState = join(fixture.env.GT_SESSION_DIR, "rotation.state");
  const leaseText = () => { try { return readFileSync(leaseFile, "utf8"); } catch { return ""; } };
  const healthText = () => { try { return readFileSync(join(stateDir, "health.state"), "utf8"); } catch { return ""; } };
  try {
    await waitFor(() => /^LEASE_ACCOUNT=shm37944$/m.test(leaseText()), 35_000, `the first lease was not adopted tentatively; logs:\n${agent.logs()}`);
    assert.match(leaseText(), /^LEASE_MODE=local$/m);
    // Give the loop several failing probes: the never-healthy lease must stay,
    // with no failure recorded for the account (that would cool it down).
    await delay(2300);
    assert.match(leaseText(), /^LEASE_ACCOUNT=shm37944$/m, "a tunnel that is still down must not release the first lease");
    assert.doesNotMatch(readFileSync(rrState, "utf8"), /^f shm37944 /m, "the account is not charged for a tunnel that has never been healthy");
    const before = spawnSync("sh", [AGENT, "status"], { encoding: "utf8", env: fixture.env, timeout: 20_000 });
    assert.equal(before.status, 0, before.stderr);
    assert.match(before.stdout, /^health=fail$/m, "the tunnel is honestly reported as not yet reachable");
    assert.match(before.stdout, /^lease=local-[^ ]+ account=shm37944 mode=local/m);

    writeFileSync(flag, "ok");
    await waitFor(() => /^ok \d+$/m.test(healthText()), 15_000, `the tunnel never became healthy in the agent's view; logs:\n${agent.logs()}`);
    await delay(300);
    assert.match(readFileSync(leaseFile, "utf8"), /^LEASE_ACCOUNT=shm37944$/m, "the same lease is kept once the tunnel is healthy");
    assert.doesNotMatch(readFileSync(rrState, "utf8"), /^f shm37944 /m);
    const after = spawnSync("sh", [AGENT, "status"], { encoding: "utf8", env: fixture.env, timeout: 20_000 });
    assert.equal(after.status, 0, after.stderr);
    assert.match(after.stdout, /^health=ok$/m);
    assert.match(after.stdout, /^last_result=adopted$/m);
    assert.match(agent.logs(), /first adoption of shm37944: tunnel is still warming up; adopting the lease under health watch/);
    assert.match(agent.logs(), /tunnel is healthy on shm37944/);
  } finally {
    await stopAgent(agent.child);
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening+integration: an account is charged only after its lease has been healthy; a tunnel failure then reports failure and clears the lease", async () => {
  const dir = tempDir();
  const flag = join(dir, "healthy");
  writeFileSync(flag, "ok");
  const fixture = makeAgentFixture(dir, "http://127.0.0.1:9", "true", {
    GT_LOCAL_FALLBACK: "1", GT_LOCAL_RR: LOCAL_RR, GT_ROTATE_AFTER: "3600",
    GT_HEALTH_CMD: `test -f '${flag}'`, GT_HEALTH_INTERVAL: "1", GT_HEALTH_FAIL_LIMIT: "1",
  });
  singleStoredTokenFixture(fixture.env);
  const agent = startAgent(fixture.env);
  const rrState = join(fixture.env.GT_SESSION_DIR, "rotation.state");
  const leaseText = () => { try { return readFileSync(join(fixture.stateDir, "lease"), "utf8"); } catch { return ""; } };
  try {
    await waitFor(() => /^LEASE_ACCOUNT=shm37944$/m.test(leaseText()), 35_000, `no healthy initial lease; logs:\n${agent.logs()}`);
    await waitFor(() => /^ok \d+$/m.test(readFileSync(join(fixture.stateDir, "health.state"), "utf8")), 10_000, `initial health did not become ok; logs:\n${agent.logs()}`);
    rmSync(flag, { force: true });
    await waitFor(() => /^f shm37944 \d+$/m.test(readFileSync(rrState, "utf8")), 15_000, `the tunnel failure after a healthy lease was not reported as an account failure; logs:\n${agent.logs()}`);
    await waitFor(() => !/^LEASE_ACCOUNT=shm37944$/m.test(leaseText()), 10_000, `the lease was not released after reporting the failure; logs:\n${agent.logs()}`);
    assert.match(readFileSync(rrState, "utf8"), /^e shm37944 \d+$/m, "the failure streak is recorded");
    assert.match(agent.logs(), /active account is now shm37944 \(lease local-/);
    assert.match(agent.logs(), /releasing local-[^ ]+ on shm37944: health check failed/);
  } finally {
    await stopAgent(agent.child);
    rmSync(dir, { recursive: true, force: true });
  }
});

test("hardening: forced PAT dry-run rejects a configured label with no secret even when cooling", () => {
  const dir = tempDir();
  const env = rotationEnv(dir, { GT_FORCED_ACCOUNT: "alpha", GT_TOKENS_JSON: JSON.stringify({ bravo: "unit-test-bravo-token" }) });
  writeFileSync(env.GT_ROTATE_STATE, JSON.stringify({ version: 2, cursor: null, accounts: JSON.parse(env.GT_ACCOUNTS), uses: [], cooldowns: { alpha: Date.now() + 60_000 }, failureStreak: {}, lastError: {} }));
  try {
    const preview = runRotator(["peek"], env);
    assert.equal(preview.status, 5, preview.stderr);
    assert.equal(preview.outputs.reason, "missing_token");
    assert.equal(preview.outputs.label, "alpha");
    assert.equal(preview.outputs.token, undefined);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("hardening: forced labels absent from an implicit ring fail and prototype names cannot masquerade as tokens", () => {
  const dir = tempDir();
  const base = rotationEnv(dir, { GT_ACCOUNTS: "", GT_TOKENS_JSON: JSON.stringify({ bravo: "unit-test-bravo-token" }) });
  try {
    const missing = runRotator(["peek"], { ...base, GT_FORCED_ACCOUNT: "constructor" });
    assert.equal(missing.status, 5, missing.stderr);
    assert.equal(missing.outputs.reason, "missing_token");
    assert.equal(missing.outputs.token, undefined);
    const configured = { ...base, GT_ACCOUNTS: JSON.stringify([account("constructor", { priority: 50 })]), GT_FORCED_ACCOUNT: "constructor" };
    const configuredMissing = runRotator(["peek"], configured);
    assert.equal(configuredMissing.status, 5, configuredMissing.stderr);
    assert.equal(configuredMissing.outputs.reason, "missing_token");
    const present = { ...configured, GT_TOKENS_JSON: JSON.stringify({ constructor: "unit-test-constructor-token" }) };
    const selected = runRotator(["peek"], present);
    assert.equal(selected.status, 0, selected.stderr);
    assert.equal(selected.outputs.label, "constructor");
    assert.equal(selected.outputs.token, undefined);
    const reported = runRotator(["report", "constructor", "failure", "fixture"], present);
    assert.equal(reported.status, 0, reported.stderr);
    assert.equal(reported.outputs.failure_streak, "1");
    const status = runRotator(["status"], present);
    assert.equal(status.status, 0, status.stderr);
    assert.match(status.stdout, /failures=1 token=present/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("hardening: jitter window widens with the failure streak and is capped at one hour", () => {
  const uses = [{ label: "alpha", at: 1_700_000_000_000 }, { label: "alpha", at: 1_700_000_100_000 }];
  const widened = jitterFor(account("alpha", { jitterSeconds: 300 }), uses, 3);
  const directly = jitterFor(account("alpha", { jitterSeconds: 1200 }), uses, 0);
  assert.equal(widened, directly, "three failures must widen a 300s window to the 1200s window");
  assert.ok(widened >= 0 && widened < 1200);
  const capped = jitterFor(account("alpha", { jitterSeconds: 3600 }), uses, 3);
  assert.equal(capped, jitterFor(account("alpha", { jitterSeconds: 3600 }), uses, 0),
    "the one-hour cap must bound any widened window");
  const dir = tempDir();
  try {
    const env = rotationEnv(dir, {
      GT_ACCOUNTS: JSON.stringify([account("alpha", { jitterSeconds: 3601 })]),
    });
    const rejected = runRotator(["next"], env);
    assert.equal(rejected.status, 2, "a jitter window above one hour is a usage error");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("hardening: same-dispatch failover walks past a failed and a tokenless account to the next eligible one", () => {
  const dir = tempDir();
  try {
    const env = rotationEnv(dir, {
      GT_TOKENS_JSON: JSON.stringify({
        alpha: "unit-test-alpha-token", bravo: "", charlie: "unit-test-charlie-token",
      }),
    });
    const first = runRotator(["next"], env);
    assert.equal(first.status, 0, first.stderr);
    assert.equal(first.outputs.label, "alpha");
    const reported = runRotator(["report", "alpha", "failure", "credential verification did not complete"], env);
    assert.equal(reported.status, 0, reported.stderr);
    assert.equal(reported.outputs.failure_streak, "1");
    const tokenless = runRotator(["next"], env);
    assert.equal(tokenless.status, 5, "bravo has no token; the cursor must move past it");
    assert.equal(tokenless.outputs.label, "bravo");
    assert.equal(tokenless.outputs.reason, "missing_token");
    const failover = runRotator(["next"], env);
    assert.equal(failover.status, 0, failover.stderr);
    assert.equal(failover.outputs.label, "charlie", "failover must land on the next eligible account");
    const status = runRotator(["status"], env);
    assert.match(status.stdout, /^alpha\s+cooldown/m, "the failed account stays on cooldown");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("hardening: the dispatch workflow fails over in the same run and only fails when nothing verifies", () => {
  const workflow = readFileSync(DISPATCH, "utf8");
  assert.match(workflow, /Fail over to the next eligible account/);
  assert.match(workflow, /steps\.failover\.outputs\.failover_ok != 'true'/);
  assert.match(workflow, /Fail if no account credential verified/);
  assert.match(workflow, /inputs\.account == ''/, "a forced account must never be silently replaced");
  assert.match(workflow, /attempt.*-lt 5/, "failover attempts must be bounded");
  assert.match(workflow, /BEGIN PRESERVED USER-SUPPLIED github-tunnel-v2 WORKFLOW/);
  assert.doesNotMatch(workflow.split("\n").filter((line) => !line.trimStart().startsWith("#")).join("\n"),
    /node\s+contrib\/github-tunnel-proxy\/agent\/gt-agent\.mjs/, "failover must stay a control-plane check");
});

test("hardening: local ring plan never consumes a use and prefers the Rust brain when present", () => {
  const dir = tempDir();
  const accounts = writeLocalAccounts(dir);
  const state = join(dir, "rotation.state");
  const env = { GT_ACCOUNTS_FILE: accounts, GT_STATE_FILE: state };
  try {
    const fixedNow = { GT_LOCAL_NOW: "2000000000" };
    const fallback = localRr(env, ["plan"], fixedNow);
    assert.equal(fallback.status, 0, fallback.stderr);
    const plan = JSON.parse(fallback.stdout.trim());
    assert.equal(plan.planner, "local-rr-fallback");
    assert.equal(plan.next, "a");
    assert.equal(readFileSync(state, "utf8"), "", "plan must not consume a use or move the cursor");

    const raw = localRr(env, ["plan-json"], fixedNow);
    assert.equal(raw.status, 0, raw.stderr);
    const doc = JSON.parse(raw.stdout.trim());
    assert.equal(doc.now, 2_000_000_000);
    assert.equal(doc.accounts.length, 2);
    assert.equal(doc.accounts[0].label, "a");
    assert.equal(doc.accounts[0].cooldown_seconds, 10);

    const fakeBrain = join(dir, "fake-brain");
    writeFileSync(fakeBrain, "#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' '{\"ok\":true,\"planner\":\"fake-brain\",\"eligible\":true,\"next\":\"a\",\"jitter_seconds\":42}'\n", { mode: 0o755 });
    const brainPlan = localRr(env, ["plan"], { ...fixedNow, GT_BRAIN_BIN: fakeBrain });
    assert.equal(brainPlan.status, 0, brainPlan.stderr);
    assert.equal(JSON.parse(brainPlan.stdout.trim()).planner, "fake-brain");
    assert.equal(readFileSync(state, "utf8"), "", "the brain plan must not consume a use either");
    // A brain that fails must degrade to the shell decision, never to an error.
    const brokenBrain = join(dir, "broken-brain");
    writeFileSync(brokenBrain, "#!/bin/sh\nexit 7\n", { mode: 0o755 });
    const degraded = localRr(env, ["plan"], { ...fixedNow, GT_BRAIN_BIN: brokenBrain });
    assert.equal(degraded.status, 0, degraded.stderr);
    assert.equal(JSON.parse(degraded.stdout.trim()).planner, "local-rr-fallback");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});


test("hardening: every OpenWrt tool carries the same gt dependency contract", () => {
  const listVar = (text, name) => {
    const m = text.match(new RegExp(`^${name}="([^"]+)"`, "m"));
    assert.ok(m, `${name} not found`);
    return m[1].trim().split(/\s+/).sort();
  };
  const sorted = (text) => text.trim().split(/\s+/).sort();
  const installer = readFileSync(join(ROTATE, "install-gt-rotate.sh"), "utf8");
  const backend = readFileSync(BACKEND, "utf8");
  const deps = readFileSync(join(ROOT, "package/zirgozar/files/zgz-deps"), "utf8");
  const required = listVar(installer, "GT_REQUIRED_DEPS");
  const recommended = listVar(installer, "GT_RECOMMENDED_DEPS");
  assert.deepEqual(required.filter((pkg) => recommended.includes(pkg)), [],
    "required and recommended gt packages must be disjoint");
  assert.deepEqual(listVar(backend, "GT_DEPS_REQUIRED"), required,
    "luci.zirgozar GT_DEPS_REQUIRED drifted from install-gt-rotate.sh");
  assert.deepEqual(listVar(backend, "GT_DEPS_RECOMMENDED"), recommended,
    "luci.zirgozar GT_DEPS_RECOMMENDED drifted from install-gt-rotate.sh");
  const fnList = (name) => {
    const m = deps.match(new RegExp(`\\n${name}\\(\\) \\{\\n\\techo "([^"]+)"`));
    assert.ok(m, `zgz-deps ${name}() not found`);
    return sorted(m[1]);
  };
  assert.deepEqual(fnList("gt_required"), required, "zgz-deps gt_required drifted");
  assert.deepEqual(fnList("gt_wanted"), [...required, ...recommended].sort(),
    "zgz-deps gt_wanted must equal required + recommended");
  const config = readFileSync(join(ROTATE, "zirgozar_gt_rotate.config"), "utf8");
  for (const pkg of [...required, ...recommended]) {
    assert.ok(config.includes(pkg), `zirgozar_gt_rotate.config must mention ${pkg}`);
  }
  const makefile = readFileSync(PKG_MAKEFILE, "utf8");
  const dependsLine = makefile.match(/^ {2}DEPENDS:=(.*)$/m);
  assert.ok(dependsLine, "package DEPENDS not found");
  const depends = dependsLine[1].split(/\s+/).map((t) => t.replace(/^\+/, ""));
  for (const pkg of [...required, ...recommended]) {
    assert.ok(depends.includes(pkg), `Makefile DEPENDS must contain +${pkg}`);
  }
});

function extractRunBlock(yaml, stepName) {
  const lines = yaml.split("\n");
  const start = lines.findIndex((l) => l.includes(`- name: ${stepName}`));
  assert.ok(start >= 0, `step not found: ${stepName}`);
  const runAt = lines.findIndex((l, i) => i > start && /^\s+run: \|$/.test(l));
  assert.ok(runAt > start, `run block not found for ${stepName}`);
  const indent = lines[runAt].match(/^(\s+)run:/)[1].length + 2;
  const block = [];
  for (let i = runAt + 1; i < lines.length; i++) {
    const line = lines[i];
    if (line.trim() === "") { block.push(""); continue; }
    if (!line.startsWith(" ".repeat(indent))) break;
    block.push(line.slice(indent));
  }
  return `${block.join("\n")}\n`;
}

test("hardening: the failover step validates output, never burns an API call on an empty token and always cleans up", () => {
  const workflow = readFileSync(DISPATCH, "utf8");
  const failover = extractRunBlock(workflow, "Fail over to the next eligible account");
  assert.match(failover, /trap .*EXIT/, "failover must clean its temp output file on every path");
  assert.match(failover, /umask 077/, "the token-bearing temp file must be created mode 0600");
  const dir = tempDir();
  try {
    const bin = join(dir, "bin"); mkdirSync(bin);
    const shimState = join(dir, "shim-state"); mkdirSync(shimState);
    const runTemp = join(dir, "run-temp"); mkdirSync(runTemp);
    // Fake node implementing the rotator's next/report CLI from a picks
    // queue (label|token|rc|extra-line); token "" writes an empty token=,
    // SKIPTOKENLINE omits the line entirely. Only token LENGTH is ever
    // recorded, never the token itself.
    writeFileSync(join(bin, "node"), `#!/bin/sh
case "$2" in
  next)
    stat -c %a "$GITHUB_OUTPUT" >> "$SHIM_DIR/modes" 2>/dev/null || printf 'stat-failed\\n' >> "$SHIM_DIR/modes"
    line="$(head -n 1 "$SHIM_DIR/picks")"
    [ -n "$line" ] || exit 4
    tail -n +2 "$SHIM_DIR/picks" > "$SHIM_DIR/picks.tmp" && mv "$SHIM_DIR/picks.tmp" "$SHIM_DIR/picks"
    label="$(printf '%s' "$line" | cut -d'|' -f1)"
    token="$(printf '%s' "$line" | cut -d'|' -f2)"
    rc="$(printf '%s' "$line" | cut -d'|' -f3)"
    extra="$(printf '%s' "$line" | cut -d'|' -f4)"
    [ -z "$extra" ] || printf '%s\\n' "$extra" >> "$GITHUB_OUTPUT"
    printf 'label=%s\\n' "$label" >> "$GITHUB_OUTPUT"
    [ "$token" = "SKIPTOKENLINE" ] || printf 'token=%s\\n' "$token" >> "$GITHUB_OUTPUT"
    exit "$rc"
    ;;
  report)
    printf 'report %s %s %s\\n' "$3" "$4" "$5" >> "$SHIM_DIR/calls"
    exit 0
    ;;
esac
exit 99
`, { mode: 0o755 });
    writeFileSync(join(bin, "gh"), `#!/bin/sh
printf 'gh token_len=%s\\n' "\${#GH_TOKEN}" >> "$SHIM_DIR/calls"
[ "\${#GH_TOKEN}" -gt 0 ] || exit 42
printf '%s\\n' "\${SHIM_LOGIN:-octocat}"
`, { mode: 0o755 });
    const script = join(dir, "failover.sh");
    writeFileSync(script, failover);
    const runFailover = (picks) => {
      writeFileSync(join(shimState, "picks"), picks);
      writeFileSync(join(shimState, "calls"), "");
      writeFileSync(join(shimState, "modes"), "");
      const out = join(dir, "step-output.txt");
      writeFileSync(out, "");
      const res = spawnSync("bash", [script], {
        cwd: ROOT,
        env: {
          ...process.env,
          PATH: `${bin}:${process.env.PATH}`,
          SHIM_DIR: shimState,
          RUNNER_TEMP: runTemp,
          GITHUB_OUTPUT: out,
        },
        encoding: "utf8",
        timeout: 30_000,
      });
      return {
        res,
        calls: readFileSync(join(shimState, "calls"), "utf8"),
        modes: readFileSync(join(shimState, "modes"), "utf8"),
        outputs: readFileSync(out, "utf8"),
        leftovers: readdirSync(runTemp).filter((f) => f.startsWith("gt-failover-output")),
      };
    };
    const noEmptyGhCall = (calls) => assert.ok(!calls.includes("token_len=0"),
      `gh must never be called with an empty token: ${calls}`);

    // Happy path: validated label, real verification, success reported.
    let r = runFailover("bravo|sekrit-token|0\n");
    assert.equal(r.res.status, 0, r.res.stderr);
    assert.match(r.calls, /gh token_len=12/);
    assert.match(r.calls, /report bravo success/);
    assert.match(r.outputs, /failover_ok=true/);
    assert.match(r.outputs, /label=bravo/);
    assert.deepEqual(r.modes.trim().split("\n"), ["600"], "temp output must be mode 0600 while the dispatcher writes the token");
    assert.deepEqual(r.leftovers, [], "temp output must be removed after the run");
    assert.ok(!`${r.res.stdout}\n${r.res.stderr}`.includes("sekrit"), "the token must never reach the step log");

    // Empty token line: reported as failure with a redacted reason and NO
    // API call, then the next account is tried in the same run.
    r = runFailover("bravo||0\ncharlie|tok2|0\n");
    assert.equal(r.res.status, 0, r.res.stderr);
    noEmptyGhCall(r.calls);
    assert.match(r.calls, /report bravo failure missing_token_in_output/);
    assert.match(r.calls, /report charlie success/);
    assert.match(r.outputs, /failover_ok=true/);
    assert.deepEqual(r.leftovers, []);

    // Token line entirely absent (malformed output): same safe handling.
    r = runFailover("bravo|SKIPTOKENLINE|0\ncharlie|tok2|0\n");
    assert.equal(r.res.status, 0, r.res.stderr);
    noEmptyGhCall(r.calls);
    assert.match(r.calls, /report bravo failure missing_token_in_output/);
    assert.match(r.calls, /report charlie success/);

    // Invalid label: never reported, never verified, raw value never echoed.
    r = runFailover("bad label!|tok|0\nbravo|tok|0\n");
    assert.equal(r.res.status, 0, r.res.stderr);
    const ghCalls = r.calls.split("\n").filter((l) => l.startsWith("gh ")).length;
    assert.equal(ghCalls, 1, `only the valid pick may be verified: ${r.calls}`);
    assert.ok(!/report bad/.test(r.calls), `invalid label must not be reported: ${r.calls}`);
    assert.match(r.calls, /report bravo success/);
    assert.match(r.res.stdout, /invalid_label_in_output/);
    assert.ok(!r.res.stdout.includes("bad label!"), "the invalid label value must not be echoed");

    // Empty label: same skip, then the next account succeeds.
    r = runFailover("|tok|0\nbravo|tok|0\n");
    assert.equal(r.res.status, 0, r.res.stderr);
    assert.equal(r.calls.split("\n").filter((l) => l.startsWith("gh ")).length, 1);
    assert.match(r.calls, /report bravo success/);

    // Malformed extra lines in the output are ignored.
    r = runFailover("bravo|tok|0|garbage=1\n");
    assert.equal(r.res.status, 0, r.res.stderr);
    assert.match(r.calls, /report bravo success/);

    // A fatal dispatcher exit propagates and the EXIT trap still cleans up.
    r = runFailover("bravo|tok|9\n");
    assert.equal(r.res.status, 9, r.res.stderr);
    noEmptyGhCall(r.calls);
    assert.deepEqual(r.leftovers, [], "trap must remove the temp output even on a fatal exit");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
