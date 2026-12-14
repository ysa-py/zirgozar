// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Regression tests for the multi-account rotation helpers that ship with the
// GitHub Tunnel integration:
//   rotate/gh-account-rotator.mjs  (GitHub Actions side, one account per run)
//   rotate/gt-rotate-local-rr.sh   (offline OpenWrt round-robin fallback)
//   rotate/gt-rotate-agent.sh      (OpenWrt lease consumer)
//
// They are executed by the "GitHub Tunnel runner tests" workflow
// (npm test in contrib/github-tunnel-proxy), so a change that breaks the
// one-account-at-a-time rule, the persisted cursor, the anti-ban spacing or the
// cooldown handling fails CI instead of silently hammering an account.

import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { once } from "node:events";
import test from "node:test";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROTATE = join(HERE, "..", "rotate");
const ROTATOR = join(ROTATE, "gh-account-rotator.mjs");
const LOCAL_RR = join(ROTATE, "gt-rotate-local-rr.sh");
const AGENT = join(ROTATE, "gt-rotate-agent.sh");
const WATCHDOG = join(ROTATE, "gt-rotate-watchdog.sh");
const UCI_CONFIG = join(ROTATE, "zirgozar_gt_rotate.config");

/** Low-entropy synthetic labels: no credential-shaped literals in this file. */
function fakeTokens(labels) {
  const out = {};
  for (const label of labels) out[label] = `unit-test-${label}-token`;
  return out;
}

function runRotator(args, env) {
  const result = spawnSync(process.execPath, [ROTATOR, ...args], {
    encoding: "utf8",
    env: { ...process.env, ...env },
  });
  const outputs = {};
  for (const line of (result.stdout || "").split("\n")) {
    const index = line.indexOf("=");
    if (index > 0) outputs[line.slice(0, index)] = line.slice(index + 1);
  }
  return { ...result, outputs };
}

function makeStateDir() {
  return mkdtempSync(join(tmpdir(), "gt-rotate-test-"));
}

const ACCOUNTS = [
  { label: "alpha", priority: 30, minGapSeconds: 0, cooldownSeconds: 2, jitterSeconds: 0, maxPerHour: 100, maxPerDay: 100 },
  { label: "bravo", priority: 20, minGapSeconds: 0, cooldownSeconds: 2, jitterSeconds: 0, maxPerHour: 100, maxPerDay: 100 },
  { label: "charlie", priority: 10, minGapSeconds: 0, cooldownSeconds: 2, jitterSeconds: 0, maxPerHour: 100, maxPerDay: 100 },
];

test("rotation: shell helpers are valid POSIX sh and clean under node --check", () => {
  for (const file of [
    "gt-rotate-agent.sh",
    "gt-rotate-watchdog.sh",
    "gt-rotate-local-rr.sh",
    "install-gt-rotate.sh",
    "zirgozar-gt-rotate.init",
  ]) {
    const check = spawnSync("sh", ["-n", join(ROTATE, file)], { encoding: "utf8" });
    assert.equal(check.status, 0, `sh -n failed for ${file}: ${check.stderr}`);
  }
  const nodeCheck = spawnSync(process.execPath, ["--check", ROTATOR], { encoding: "utf8" });
  assert.equal(nodeCheck.status, 0, nodeCheck.stderr);
});

test("rotation: actions dispatcher walks the ring one account per run and persists the cursor", () => {
  const dir = makeStateDir();
  const env = {
    GT_ROTATE_STATE: join(dir, "state.json"),
    GT_TOKENS_JSON: JSON.stringify(fakeTokens(["alpha", "bravo", "charlie"])),
    GT_ACCOUNTS: JSON.stringify(ACCOUNTS),
  };
  try {
    const order = [];
    for (let i = 0; i < 7; i += 1) {
      const run = runRotator(["next"], env);
      assert.equal(run.status, 0, run.stderr);
      assert.equal(run.outputs.eligible, "true");
      order.push(run.outputs.label);
      const report = runRotator(["report", run.outputs.label, "success"], env);
      assert.equal(report.status, 0, report.stderr);
    }
    // strict round-robin: after the last account the first one is served again
    assert.deepEqual(order, ["alpha", "bravo", "charlie", "alpha", "bravo", "charlie", "alpha"]);
    for (let i = 1; i < order.length; i += 1) {
      assert.notEqual(order[i], order[i - 1], "the same account must never run twice in a row");
    }
    const state = JSON.parse(readFileSync(env.GT_ROTATE_STATE, "utf8"));
    assert.equal(state.cursor, "alpha", "the cursor must survive in the state file");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("rotation: actions dispatcher masks the token and never prints it unmasked", () => {
  const dir = makeStateDir();
  const env = {
    GT_ROTATE_STATE: join(dir, "state.json"),
    GT_TOKENS_JSON: JSON.stringify(fakeTokens(["alpha"])),
    GT_ACCOUNTS: JSON.stringify([ACCOUNTS[0]]),
  };
  try {
    const run = runRotator(["next"], env);
    assert.equal(run.status, 0, run.stderr);
    assert.match(run.stdout, /::add-mask::unit-test-alpha-token/);
    const status = runRotator(["status"], env);
    assert.equal(status.status, 0, status.stderr);
    assert.doesNotMatch(status.stdout, /unit-test-alpha-token/, "status must never echo tokens");
    assert.match(status.stdout, /token=present/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("rotation: a reported failure puts the account on cooldown and the next turn skips it", () => {
  const dir = makeStateDir();
  const env = {
    GT_ROTATE_STATE: join(dir, "state.json"),
    GT_TOKENS_JSON: JSON.stringify(fakeTokens(["alpha", "bravo", "charlie"])),
    GT_ACCOUNTS: JSON.stringify(ACCOUNTS),
  };
  try {
    const first = runRotator(["next"], env);
    assert.equal(first.outputs.label, "alpha");
    const failed = runRotator(["report", "alpha", "failure", "simulated edge error"], env);
    assert.equal(failed.status, 0, failed.stderr);
    assert.notEqual(failed.outputs.cooldown_until, "0");

    const second = runRotator(["next"], env);
    assert.equal(second.outputs.label, "bravo", "the cooling account must be skipped");

    const status = runRotator(["status"], env);
    assert.match(status.stdout, /alpha\s+cooldown/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("rotation: the hourly cap is enforced and reports when the next slot opens", () => {
  const dir = makeStateDir();
  const capped = [{ ...ACCOUNTS[0], maxPerHour: 1 }, { ...ACCOUNTS[1], maxPerHour: 1 }];
  const env = {
    GT_ROTATE_STATE: join(dir, "state.json"),
    GT_TOKENS_JSON: JSON.stringify(fakeTokens(["alpha", "bravo"])),
    GT_ACCOUNTS: JSON.stringify(capped),
  };
  try {
    assert.equal(runRotator(["next"], env).outputs.label, "alpha");
    assert.equal(runRotator(["next"], env).outputs.label, "bravo");
    const blocked = runRotator(["next"], env);
    assert.equal(blocked.status, 4, "a fully capped pool must refuse instead of reusing an account");
    assert.equal(blocked.outputs.eligible, "false");
    assert.ok(Number(blocked.outputs.retry_after_ms) > 0, "the caller must learn when to retry");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("rotation: the OpenWrt offline fallback rotates, wraps and honours a cooldown", () => {
  const dir = makeStateDir();
  const accounts = join(dir, "accounts.list");
  const state = join(dir, "rotation.state");
  writeFileSync(accounts, "a 0 2 100 100 0\nb 0 2 100 100 0\nc 0 2 100 100 0\n");
  chmodSync(LOCAL_RR, 0o755);
  const env = { ...process.env, GT_ACCOUNTS_FILE: accounts, GT_STATE_FILE: state };
  const call = (...args) =>
    spawnSync("sh", [LOCAL_RR, ...args], { encoding: "utf8", env });

  try {
    const order = [];
    for (let i = 0; i < 6; i += 1) {
      const next = call("next");
      assert.equal(next.status, 0, next.stderr);
      order.push(next.stdout.trim());
    }
    assert.deepEqual(order, ["a", "b", "c", "a", "b", "c"], "strict round-robin with wrap-around");

    const report = call("report", "a", "failure");
    assert.equal(report.status, 0, report.stderr);
    const afterCooldown = call("next");
    assert.equal(afterCooldown.status, 0, afterCooldown.stderr);
    assert.notEqual(afterCooldown.stdout.trim(), "a", "a cooling account must be skipped");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("rotation: the offline fallback journal is a compactable, human-readable state", () => {
  const dir = makeStateDir();
  const accounts = join(dir, "accounts.list");
  const state = join(dir, "rotation.state");
  writeFileSync(accounts, "# comment\na 0 2 100 100 0\nb 0 2 100 100 0\n");
  const env = { ...process.env, GT_ACCOUNTS_FILE: accounts, GT_STATE_FILE: state };
  try {
    spawnSync("sh", [LOCAL_RR, "next"], { encoding: "utf8", env });
    const journal = readFileSync(state, "utf8");
    assert.match(journal, /^u [ab] \d+$/m, "every use is journalled with a timestamp");
    assert.match(journal, /^c [ab]$/m, "the cursor is journalled");
    const status = spawnSync("sh", [LOCAL_RR, "status"], { encoding: "utf8", env });
    assert.equal(status.status, 0, status.stderr);
    assert.match(status.stdout, /accounts=2/);
    assert.match(status.stdout, /cursor=[ab]/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});


test("rotation: the agent refreshes <state_dir>/heartbeat so the watchdog does not restart it", async () => {
  // gt-rotate-watchdog.sh hard-restarts the service when
  // <state_dir>/heartbeat is missing or older than stale_after, and that file
  // must be written by the agent itself: the HTTP heartbeat is skipped for
  // local/offline leases. Before this assertion existed the agent never wrote
  // the file and the watchdog would restart a perfectly healthy tunnel.
  const dir = makeStateDir();
  const stateDir = join(dir, "run");
  const stderr = [];
  const child = spawn("sh", [AGENT, "run"], {
    env: {
      ...process.env,
      // Nothing listens on this port: the claim fails immediately, which keeps
      // the agent in its "no account available" loop without a control plane.
      GT_CONTROL_URL: "http://127.0.0.1:9",
      GT_STATE_DIR: stateDir,
      GT_SESSION_DIR: join(dir, "sessions"),
      GT_TOKEN_DIR: join(dir, "tokens"),
      GT_LOCAL_FALLBACK: "0",
      GT_SWITCH_CMD: "true",
      GT_HEALTH_CMD: "true",
      GT_HEALTH_INTERVAL: "1",
      GT_ROTATE_AFTER: "600",
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  child.stdout.resume();
  child.stderr.on("data", (chunk) => stderr.push(String(chunk)));

  try {
    const heartbeat = join(stateDir, "heartbeat");
    let value = "";
    const deadline = Date.now() + 20000;
    while (Date.now() < deadline) {
      if (existsSync(heartbeat)) {
        value = readFileSync(heartbeat, "utf8").trim();
        if (/^\d+$/.test(value)) break;
      }
      await new Promise((resolve) => setTimeout(resolve, 200));
    }
    assert.match(
      value,
      /^\d{9,11}$/,
      `the agent must write an epoch timestamp to ${heartbeat}; stderr: ${stderr.join("")}`,
    );
    const age = Math.floor(Date.now() / 1000) - Number(value);
    assert.ok(age >= 0 && age < 60, `heartbeat is not fresh (${age}s old)`);

    // Both sides must agree on the path and on the default state directory,
    // otherwise the watchdog reads a file nobody writes.
    const agentSource = readFileSync(AGENT, "utf8");
    const watchdogSource = readFileSync(WATCHDOG, "utf8");
    assert.match(agentSource, /HEARTBEAT_FILE="\$GT_STATE_DIR\/heartbeat"/);
    assert.match(watchdogSource, /HEARTBEAT_FILE="\$WD_STATE_DIR\/heartbeat"/);
    assert.match(agentSource, /GT_STATE_DIR="\$\(cfg state_dir "\$\{GT_STATE_DIR:-\}" '\/var\/run\/zirgozar-gt'\)"/);
    assert.match(watchdogSource, /_val=\/var\/run\/zirgozar-gt/);
    // The loop has to beat on every iteration, not only once at startup.
    assert.ok(
      (agentSource.match(/^\s*beat$/gm) ?? []).length >= 2,
      "cmd_run must call beat on startup and on every loop iteration",
    );
  } finally {
    child.kill("SIGTERM");
    if (child.exitCode === null) {
      await Promise.race([once(child, "exit"), new Promise((resolve) => setTimeout(resolve, 5000))]);
    }
    rmSync(dir, { recursive: true, force: true });
  }
});

test("rotation: the UCI config declares the section names the scripts and the installer read", () => {
  // UCI resolves zirgozar_gt_rotate.<section>.<option> by SECTION NAME, while
  // install-gt-rotate.sh creates the sections as
  // `uci set zirgozar_gt_rotate.rotation=rotation`. A config file that names the
  // sections 'main' therefore silently disables every option.
  const config = readFileSync(UCI_CONFIG, "utf8");
  const sections = {};
  for (const line of config.split("\n")) {
    const found = /^\s*config\s+(\S+)\s+'([^']+)'\s*$/.exec(line);
    if (found) sections[found[1]] = found[2];
  }
  assert.deepEqual(
    sections,
    { rotation: "rotation", watchdog: "watchdog" },
    "section names must equal the section types so zirgozar_gt_rotate.rotation.<option> resolves",
  );

  const declared = new Set(Object.values(sections));
  for (const file of ["gt-rotate-agent.sh", "gt-rotate-watchdog.sh", "install-gt-rotate.sh", "zirgozar-gt-rotate.init"]) {
    const text = readFileSync(join(ROTATE, file), "utf8");
    for (const ref of text.matchAll(/zirgozar_gt_rotate\.([A-Za-z_][A-Za-z0-9_]*)\./g)) {
      assert.ok(
        declared.has(ref[1]),
        `${file} reads UCI section "${ref[1]}" but the config only declares: ${[...declared].join(", ")}`,
      );
    }
  }

  const install = readFileSync(join(ROTATE, "install-gt-rotate.sh"), "utf8");
  assert.match(install, /uci set zirgozar_gt_rotate\.rotation=rotation/);
  assert.match(install, /uci set zirgozar_gt_rotate\.watchdog=watchdog/);

  const init = readFileSync(join(ROTATE, "zirgozar-gt-rotate.init"), "utf8");
  assert.match(init, /config_load zirgozar_gt_rotate/);
  assert.match(init, /config_get_bool enabled rotation enabled 1/);
  assert.match(init, /config_get_bool wd_enabled watchdog enabled 1/);

  // Every default the installer pushes must exist in the shipped config file.
  for (const found of install.matchAll(/set_default (\w+)\.(\w+) /g)) {
    assert.match(
      config,
      new RegExp(`^\\s*option ${found[2]} `, "m"),
      `install-gt-rotate.sh sets ${found[1]}.${found[2]} but the config has no such option`,
    );
  }
});

// --- adaptive probe engine (GT-105) -----------------------------------------

test("rotation: the adaptive watchdog engine passes its own self-test", () => {
  const run = spawnSync("sh", [WATCHDOG, "selftest"], { encoding: "utf8" });
  assert.equal(run.status, 0, `watchdog selftest failed:\n${run.stdout}${run.stderr}`);
  assert.match(run.stdout, /selftest: passed/);
  assert.match(run.stdout, /ok - first success seeds the latency/);
  assert.match(run.stdout, /ok - a failure shortens the interval/);
  assert.match(run.stdout, /ok - the interval is clamped to the range/);
});

test("rotation: the adaptive engine options are declared in the UCI config", () => {
  const config = readFileSync(UCI_CONFIG, "utf8");
  const watchdog = config.slice(config.indexOf("config watchdog"));
  for (const option of ["adaptive", "interval_min", "interval_max", "high_latency_cs"]) {
    assert.match(
      watchdog,
      new RegExp(`option ${option} '\\d+'`),
      `zirgozar_gt_rotate.watchdog.${option} must have a numeric default`,
    );
  }
  const init = readFileSync(join(ROTATE, "zirgozar-gt-rotate.init"), "utf8");
  // A rotation with no token has nothing to rotate; starting the agent anyway
  // would only fill the log and hold a lease hot for no reason.
  assert.match(init, /rotation_has_token/);
  assert.match(init, /config_get_bool enabled rotation enabled 1/);
});

test("rotation: the watchdog keeps its state across a respawn", () => {
  const script = readFileSync(WATCHDOG, "utf8");
  assert.match(script, /ADAPTIVE_FILE="\$WD_STATE_DIR\/adaptive\.state"/);
  assert.match(script, /load_adaptive/);
  assert.match(script, /save_adaptive/);
  // The interval must never fall below interval_min, or the probe would spin.
  assert.match(script, /\[ "\$WD_INTERVAL_MIN" -lt 1 \] && WD_INTERVAL_MIN=1/);
});
