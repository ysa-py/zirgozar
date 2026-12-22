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
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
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

// The round-robin and per-account tests below isolate account policy from the
// independent repository-wide Actions budget. This helper ages only that
// budget journal; per-account uses/cooldowns remain untouched.
function clearRepositoryBudget(env) {
  const state = JSON.parse(readFileSync(env.GT_ROTATE_STATE, "utf8"));
  state.globalRuns = [];
  writeFileSync(env.GT_ROTATE_STATE, JSON.stringify(state));
}

const ACCOUNTS = [
  { label: "alpha", priority: 30, minGapSeconds: 0, cooldownSeconds: 2, jitterSeconds: 0, maxPerHour: 100, maxPerDay: 100 },
  { label: "bravo", priority: 20, minGapSeconds: 0, cooldownSeconds: 2, jitterSeconds: 0, maxPerHour: 100, maxPerDay: 100 },
  { label: "charlie", priority: 10, minGapSeconds: 0, cooldownSeconds: 2, jitterSeconds: 0, maxPerHour: 100, maxPerDay: 100 },
];

test("rotation: control-plane agent key never appears in argv and clear-text remote HTTP is refused", () => {
  const dir = makeStateDir();
  try {
    const bin = join(dir, "bin");
    const argsFile = join(dir, "curl.args");
    const stdinFile = join(dir, "curl.stdin");
    const envFile = join(dir, "curl.env");
    mkdirSync(bin, { recursive: true });
    const fakeCurl = join(bin, "curl");
    writeFileSync(fakeCurl, `#!/bin/sh
printf '%s\\n' "$@" > "$RIG_CURL_ARGS"
env > "$RIG_CURL_ENV"
cat > "$RIG_CURL_STDIN"
printf '{"ok":true}\\n'
`, { mode: 0o755 });

    const source = readFileSync(AGENT, "utf8");
    const main = source.lastIndexOf('case "${1:-run}" in');
    assert.ok(main > 0, "agent command dispatcher must exist");
    const harness = join(dir, "http-post.sh");
    writeFileSync(harness, source.slice(0, main) + `
load_config
http_post /api/rotation/claim '{"idempotencyKey":"test"}'
`, { mode: 0o755 });

    const secret = "unit-test-agent-shared-key";
    const run = (url) => spawnSync("sh", [harness], {
      encoding: "utf8",
      env: {
        ...process.env,
        PATH: bin + ":" + process.env.PATH,
        GT_CONTROL_URL: url,
        GT_AGENT_KEY: secret,
        RIG_CURL_ARGS: argsFile,
        RIG_CURL_STDIN: stdinFile,
        RIG_CURL_ENV: envFile,
      },
      timeout: 5000,
    });

    const remote = run("https://control.example.test");
    assert.equal(remote.status, 0, remote.stderr);
    const argv = readFileSync(argsFile, "utf8");
    assert.doesNotMatch(argv, /unit-test-agent-shared-key/, "shared key must not be visible in curl argv");
    assert.doesNotMatch(readFileSync(envFile, "utf8"), /GT_AGENT_KEY=unit-test-agent-shared-key/, "shared key must not be exported to child environments");
    assert.match(argv, /-H\n@-\n/, "curl must read the auth header from stdin");
    assert.equal(readFileSync(stdinFile, "utf8"), "x-gt-key: unit-test-agent-shared-key\n");

    rmSync(argsFile, { force: true });
    rmSync(stdinFile, { force: true });
    rmSync(envFile, { force: true });
    const loopback = run("http://127.0.0.1:3000");
    assert.equal(loopback.status, 0, loopback.stderr);
    assert.ok(existsSync(argsFile), "loopback HTTP must remain available for a local control plane");

    rmSync(argsFile, { force: true });
    rmSync(stdinFile, { force: true });
    rmSync(envFile, { force: true });
    const clearRemote = run("http://192.168.1.10:3000");
    assert.equal(clearRemote.status, 2, "remote clear-text HTTP must fail closed");
    assert.equal(existsSync(argsFile), false, "refused clear-text URL must never invoke curl");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("rotation: shell helpers are valid POSIX sh and clean under node --check", () => {
  for (const file of [
    "gt-rotate-agent.sh",
    "gt-rotate-watchdog.sh",
    "gt-rotate-local-rr.sh",
    "install-gt-rotate.sh",
    "zirgozar-gt-rotate.init",
    "zirgozar-gt-provision.init",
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
      if (i > 0) clearRepositoryBudget(env);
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

    clearRepositoryBudget(env);
    const second = runRotator(["next"], env);
    assert.equal(second.outputs.label, "bravo", "the cooling account must be skipped");

    const status = runRotator(["status"], env);
    assert.match(status.stdout, /alpha\s+cooldown/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});



test("rotation: one repository-wide Actions run per day cannot be multiplied by account count or reset", () => {
  const dir = makeStateDir();
  const env = {
    GT_ROTATE_STATE: join(dir, "state.json"),
    GT_TOKENS_JSON: JSON.stringify(fakeTokens(["alpha", "bravo", "charlie"])),
    GT_ACCOUNTS: JSON.stringify(ACCOUNTS),
  };
  try {
    const first = runRotator(["next"], env);
    assert.equal(first.status, 0, first.stderr);
    assert.equal(first.outputs.label, "alpha");
    assert.equal(first.outputs.repository_runs_last_day, "1");
    assert.equal(first.outputs.repository_daily_cap, "1");

    const second = runRotator(["next"], env);
    assert.equal(second.status, 4, "a second account must not get a second repository Actions run");
    assert.equal(second.outputs.reason, "repository_daily_cap");
    assert.equal(second.outputs.eligible, "false");
    assert.ok(Number(second.outputs.retry_after_ms) > 0);

    const forced = runRotator(["next"], { ...env, GT_FORCED_ACCOUNT: "bravo" });
    assert.equal(forced.status, 4, "forcing another account must not bypass the global budget");
    assert.equal(forced.outputs.reason, "repository_daily_cap");

    const preview = runRotator(["peek"], env);
    assert.equal(preview.status, 4, "preview runs respect the same workflow budget");
    assert.equal(preview.outputs.reason, "repository_daily_cap");

    const reset = runRotator(["reset"], env);
    assert.equal(reset.status, 0, reset.stderr);
    const persisted = JSON.parse(readFileSync(env.GT_ROTATE_STATE, "utf8"));
    assert.equal(persisted.globalRuns.length, 1, "reset must retain the rolling repository run history");

    const afterReset = runRotator(["next"], env);
    assert.equal(afterReset.status, 4, "reset must not grant an extra Actions run");
    const status = runRotator(["status"], env);
    assert.match(status.stdout, /repository_runs_last_day=1\\/1/);
    assert.match(status.stdout, /repository_budget=cooldown/);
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
    clearRepositoryBudget(env);
    assert.equal(runRotator(["next"], env).outputs.label, "bravo");
    clearRepositoryBudget(env);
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


test("rotation: standalone installer is idempotent, copies optional assets and refuses symlink state", () => {
  const dir = makeStateDir();
  try {
    const source = join(dir, "source");
    const bin = join(dir, "bin");
    const uci = join(dir, "uci");
    const state = join(dir, "state");
    const tokens = join(dir, "tokens");
    const share = join(dir, "share");
    const init = join(dir, "init.d", "zirgozar-gt-rotate");
    const provision = join(dir, "init.d", "zirgozar-gt-provision");
    const procd = join(dir, "procd");
    const log = join(dir, "install.log");
    for (const path of [source, bin, uci]) mkdirSync(path, { recursive: true });
    for (const name of ["gt-rotate-agent.sh", "gt-rotate-watchdog.sh", "gt-rotate-local-rr.sh", "zirgozar-gt-rotate.init", "zirgozar-gt-provision.init"]) {
      writeFileSync(join(source, name), '#!/bin/sh\nprintf "%s %s\n" "$0" "$1" >> "$RIG_INSTALL_LOG"\nexit 0\n', { mode: 0o755 });
    }
    writeFileSync(join(source, "gh-account-rotator.mjs"), "// fixture\n");
    writeFileSync(procd, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    writeFileSync(join(bin, "uci"), `#!/bin/sh
[ "$1" = "-q" ] && shift
cmd="$1"; shift
case "$cmd" in
  get) file="$RIG_UCI/$1"; [ -f "$file" ] || exit 1; cat "$file" ;;
  set) key="\${1%%=*}"; value="\${1#*=}"; printf '%s' "$value" > "$RIG_UCI/$key" ;;
  commit)
    umask 077
    : > "$RIG_UCI_CONFIG"
    chmod 0644 "$RIG_UCI_CONFIG"
    exit 0
    ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
    const helper = join(dir, "helper");
    const workflow = join(dir, "workflow.yml");
    writeFileSync(helper, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    writeFileSync(workflow, "# fixture workflow\n");
    const uciConfig = join(dir, "etc", "config", "zirgozar_gt_rotate");
    mkdirSync(dirname(uciConfig), { recursive: true });
    writeFileSync(uciConfig, "existing config\\n", { mode: 0o644 });
    let script = readFileSync(join(ROTATE, "install-gt-rotate.sh"), "utf8");
    script = script.replace(`[ "$(id -u)" = '0' ] || die 'must be run as root'`, "true")
      .replaceAll("/usr/libexec/zirgozar", join(dir, "lib"))
      .replaceAll("/etc/init.d/zirgozar-gt-rotate", init)
      .replaceAll("/etc/init.d/zirgozar-gt-provision", provision)
      .replaceAll("/etc/zirgozar/gt-tokens", tokens)
      .replaceAll("/etc/zirgozar/gt", state)
      .replaceAll("/usr/share/zirgozar/github-tunnel", share)
      .replaceAll("/etc/config/zirgozar_gt_rotate", uciConfig)
      .replaceAll("/sbin/procd", procd);
    const installer = join(dir, "installer.sh");
    writeFileSync(installer, script, { mode: 0o755 });
    const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, RIG_UCI: uci, RIG_UCI_CONFIG: uciConfig, RIG_INSTALL_LOG: log, GT_CRYPTO_BIN: helper, GT_WORKFLOW_SOURCE: workflow };
    const run = () => spawnSync("sh", [installer, source, "https://control.example.test"], { encoding: "utf8", env, timeout: 15_000 });
    const first = run();
    assert.equal(first.status, 0, first.stderr);
    assert.equal(statSync(tokens).mode & 0o777, 0o700);
    assert.equal(statSync(state).mode & 0o777, 0o700);
    assert.equal(statSync(uciConfig).mode & 0o777, 0o600, "UCI rotation config must not expose agent_key");
    assert.equal(statSync(join(dir, "lib", "zgz-gt-crypto")).mode & 0o777, 0o755);
    assert.equal(readFileSync(join(share, "gt-rotate-dispatch.yml"), "utf8"), "# fixture workflow\n");
    assert.ok(existsSync(join(share, "gh-account-rotator.mjs")));
    assert.equal(readFileSync(join(uci, "zirgozar_gt_rotate.rotation.control_url"), "utf8"), "https://control.example.test");
    writeFileSync(join(uci, "zirgozar_gt_rotate.rotation.github_proxy"), "https://proxy.example.test");
    const second = run();
    assert.equal(second.status, 0, second.stderr);
    assert.equal(readFileSync(join(uci, "zirgozar_gt_rotate.rotation.github_proxy"), "utf8"), "https://proxy.example.test");
    assert.equal(statSync(uciConfig).mode & 0o777, 0o600, "repeat install must re-secure existing UCI config");
    assert.match(readFileSync(log, "utf8"), /zirgozar-gt-provision start/);
    rmSync(tokens, { recursive: true, force: true });
    const target = join(dir, "target");
    mkdirSync(target, { mode: 0o700 });
    writeFileSync(join(target, "sentinel"), "untouched");
    symlinkSync(target, tokens);
    const refused = run();
    assert.equal(refused.status, 1);
    assert.match(refused.stderr, /refusing symlink/);
    assert.equal(readFileSync(join(target, "sentinel"), "utf8"), "untouched");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("rotation: provisioning worker bridges PR21 UCI settings and detects legacy paths", () => {
  const provisionInit = readFileSync(join(ROTATE, "zirgozar-gt-provision.init"), "utf8");
  const backend = readFileSync(join(HERE, "..", "..", "..", "package/zirgozar/files/luci.zirgozar"), "utf8");
  for (const key of ["provision_visibility", "provision_branch", "provision_repo", "github_paths_json", "github_app_client_id", "provision_state_dir"]) {
    assert.ok(provisionInit.includes(key) || backend.includes(key), "legacy UCI key is not bridged: " + key);
  }
  assert.match(provisionInit, /GT_PATHS_JSON=/);
  assert.match(backend, /GT_PROVISION_VISIBILITY=/);
  assert.match(backend, /GT_PROVISION_BRANCH=/);
});
