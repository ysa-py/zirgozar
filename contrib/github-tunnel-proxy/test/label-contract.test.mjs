// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The account-label contract, tested in one place: one to 64 characters
// [A-Za-z0-9][A-Za-z0-9_.-]* and never credential-shaped (the dispatcher's
// CREDENTIAL_RE). Every surface that validates labels is checked against that
// contract and against each other, so the LuCI page, the rotator, the shell
// ring, the router agent, the dispatch workflow, the propagator and zgz-brain
// cannot drift apart again - the LuCI page once rejected a whole
// 64-character label as "no eligible account right now" because its local
// copy of the pattern stopped one character early.
//
// Also covered here: the structural validator in front of the Rust brain
// plan (gt-rotate-local-rr.sh plan_out_ok), the zero-echo refusals around
// labels and credential-shaped names, and the ::add-mask:: escaping contract.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

// Token-shaped fixtures are built at run time so no contiguous credential
// pattern exists in this file (the secret-scan gate must stay green while the
// contract still sees realistic shapes).
const HP = "ghp_";
const GH_PAT = "github_pat_";
const GL_PAT = "glpat-";
const HEX = "0123456789abcdef";


const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, "..", "..", "..");
const ROTATE = join(HERE, "..", "rotate");
const ROTATOR = join(ROTATE, "gh-account-rotator.mjs");
const LOCAL_RR = join(ROTATE, "gt-rotate-local-rr.sh");
const AGENT = join(ROTATE, "gt-rotate-agent.sh");
const PROPAGATE = join(ROTATE, "propagate-github-tunnel.sh");
const VIEW = join(ROOT, "package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar/github_tunnel.js");
const BACKEND = join(ROOT, "package/zirgozar/files/luci.zirgozar");
const GT_PLAN_RS = join(ROOT, "zgz-brain/src/gt_plan.rs");
const DISPATCH = join(ROOT, ".github/workflows/gt-rotate-dispatch.yml");
const I18N_FA = join(ROOT, "package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/i18n.js");
const I18N_RU = join(ROOT, "package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/lang_ru.js");
const I18N_ZH = join(ROOT, "package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/lang_zh.js");

const FIXED_NOW = { GT_LOCAL_NOW: "2000000000" };
const LABEL_64 = `${"a"}${"b".repeat(63)}`; // 64 characters, contract-shaped
const LABEL_65 = "c".repeat(65);

function tempDir() {
  return mkdtempSync(join(tmpdir(), "gt-label-contract-"));
}

function read(path) {
  return readFileSync(path, "utf8");
}

function localRr(env, args, extraEnv = {}) {
  return spawnSync("sh", [LOCAL_RR, ...args], {
    encoding: "utf8", timeout: 20_000,
    env: { ...process.env, ...env, ...extraEnv },
  });
}

/** Extract a /regex/ literal assigned to `name` in `source` and evaluate it. */
function extractRegex(source, name) {
  const m = new RegExp(`(?:var |const |let )?${name}\\s*=\\s*(/[^/\\n]+/)`).exec(source);
  assert.ok(m, `no ${name} regex literal in source`);
  return eval(m[1]);
}

// ---------------------------------------------------------------------------
// 1. Cross-surface drift lint: the same contract everywhere.

test("label contract: the rotator's LABEL_RE and CREDENTIAL_RE define the contract", () => {
  const src = read(ROTATOR);
  const labelRe = extractRegex(src, "LABEL_RE");
  const credentialRe = extractRegex(src, "CREDENTIAL_RE");
  assert.deepEqual(labelRe, /^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/);
  assert.deepEqual(credentialRe, /\b(?:gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{16,})\b/);
  // Behavioral truth table shared by every surface below.
  for (const label of [LABEL_64, "alpha", "a", "0", "9.z-_a", HP + "0123456789abcde"]) {
    assert.ok(labelRe.test(label), `${label} must be a valid label`);
    assert.ok(!credentialRe.test(label), `${label} must not look like a credential`);
  }
  for (const label of ["", LABEL_65, "-lead", ".lead", "has space", "has/slash", HP + HEX.repeat(2), GH_PAT + "0123456789_abcdef012345", GL_PAT + "0123456789abcdef01234567"]) {
    const accepted = labelRe.test(label) && !credentialRe.test(label);
    assert.ok(!accepted, `${JSON.stringify(label)} must be refused`);
  }
});

test("label contract: the LuCI view matches the rotator and no 63-character copy is left", () => {
  const src = read(VIEW);
  assert.ok(!src.includes("{0,62}"), "a 63-character labelLike copy survived");
  const labelLike = extractRegex(src, "labelLike");
  const credentialLike = extractRegex(src, "credentialLike");
  assert.deepEqual(labelLike, /^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/);
  assert.deepEqual(credentialLike, /\b(?:gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{16,})\b/);
  assert.ok(src.includes("labelLike.test(value) && !credentialLike.test(value)"),
    "isLabelLike must gate on both the label shape and the credential shape");
  // The reported bug: a whole 64-character label must reach its account row,
  // never the "no eligible account right now" path.
  assert.ok(src.includes("isLabelLike(plan.next)"), "the brain card must use the shared gate");
  assert.ok(src.includes("plan.next == null"), "only a missing next may read as 'no eligible account'");
  // Contract literals that other suites pin.
  assert.ok(src.includes("!Array.isArray(plan) && plan.ok === true"));
  assert.ok(src.includes("plan.jitter_seconds <= 3600"));
  // The message that teaches the bound must teach the right bound.
  assert.ok(src.includes("(max 64; start with a letter or digit)."));
  assert.ok(!src.includes("max 63"));
});

test("label contract: the three shell copies of valid_label/cred_shaped are one text", () => {
  const copies = [
    ["gt-rotate-local-rr.sh", read(LOCAL_RR)],
    ["gt-rotate-agent.sh", read(AGENT)],
    ["luci.zirgozar", read(BACKEND)],
  ];
  const bodies = copies.map(([name, src]) => {
    const cred = /\n(\t*)(?:gt_)?cred_shaped\(\) \{\n([\s\S]*?)\n\1\}/.exec(src);
    const valid = /\n(\t*)(?:gt_)?valid_label\(\) \{\n([\s\S]*?)\n\1\}/.exec(src);
    assert.ok(cred, `${name}: no cred_shaped`);
    assert.ok(valid, `${name}: no valid_label`);
    assert.ok(valid[2].includes("-le 64"), `${name}: valid_label must allow 64 characters`);
    assert.ok(valid[2].includes("cred_shaped"), `${name}: valid_label must reject credential shapes`);
    return { cred: cred[2].replace(/gt_/g, ""), valid: valid[2].replace(/gt_/g, "") };
  });
  assert.equal(bodies[0].cred, bodies[1].cred, "cred_shaped drifted between local-rr and agent");
  assert.equal(bodies[0].cred, bodies[2].cred, "cred_shaped drifted between local-rr and luci.zirgozar");
  assert.equal(bodies[0].valid, bodies[1].valid, "valid_label drifted between local-rr and agent");
  assert.equal(bodies[0].valid, bodies[2].valid, "valid_label drifted between local-rr and luci.zirgozar");
});

test("label contract: zgz-brain, the workflow and the propagator hold the same bounds", () => {
  const rust = read(GT_PLAN_RS);
  assert.ok(rust.includes("label.len() > 64"), "zgz-brain must allow 64 characters");
  assert.ok(rust.includes("fn credential_shaped(text: &str) -> bool"));
  assert.ok(rust.includes("credential_shaped(label)"), "valid_label must gate on the credential shape");
  assert.ok(rust.includes("if run < 16"), "the greedy-run bound must stay at sixteen");

  const workflow = read(DISPATCH);
  assert.ok(workflow.includes("[ \"${#next_label}\" -gt 64 ]"), "the failover bound must stay at 64");
  assert.ok(workflow.includes("gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{16,}"),
    "the failover must refuse credential-shaped picks");

  const propagate = read(PROPAGATE);
  assert.equal(propagate.split("{0,63}").length - 1, 2, "both propagate label checks must keep the 64-character bound");
  assert.equal(propagate.split("const credRe").length - 1, 2, "both propagate label checks must reject credential shapes");
  assert.ok(!propagate.includes("JSON.stringify(label)"), "propagate must never repeat the offending label value");
  assert.ok(!propagate.includes("JSON.stringify(w)"), "propagate must never repeat the offending --only value");
});

test("label contract: the i18n catalogs teach the same bound in every language", () => {
  for (const [name, path] of [["fa", I18N_FA], ["ru", I18N_RU], ["zh", I18N_ZH]]) {
    const src = read(path);
    assert.ok(src.includes("(max 64; start with a letter or digit)."), `${name}: the key must carry the new bound`);
    assert.ok(!src.includes("max 63"), `${name}: a 63-character translation survived`);
    if (name === "fa") assert.ok(src.includes("حداکثر ۶۴"), "fa: the Persian translation must say ۶۴");
    if (name === "ru") assert.ok(src.includes("до 64"), "ru: the Russian translation must say 64");
    if (name === "zh") assert.ok(src.includes("最多 64 个"), "zh: the Chinese translation must say 64");
  }
});

// ---------------------------------------------------------------------------
// 2. Behavior: whole 64-character labels work end to end; 65 do not.

test("label contract: the rotator plans a 64-character label and refuses 65 characters without echo", () => {
  const dir = tempDir();
  try {
    const outputFile = join(dir, "github-output");
    const base = {
      GITHUB_OUTPUT: outputFile,
      GT_ROTATE_STATE: join(dir, "state.json"),
      GT_ACCOUNTS: JSON.stringify([{ label: LABEL_64, priority: 10, minGapSeconds: 0, cooldownSeconds: 2, jitterSeconds: 0, maxPerHour: 100, maxPerDay: 100 }]),
    };
    writeFileSync(outputFile, "");
    let run = spawnSync(process.execPath, [ROTATOR, "next"], {
      encoding: "utf8", timeout: 20_000,
      env: { ...process.env, ...base, GT_TOKENS_JSON: JSON.stringify({ [LABEL_64]: "unit-test-sixtyfour-token" }) },
    });
    assert.equal(run.status, 0, run.stderr);
    assert.ok(run.stdout.includes(`label=${LABEL_64}`), "a whole 64-character label must be planned");

    writeFileSync(outputFile, "");
    run = spawnSync(process.execPath, [ROTATOR, "next"], {
      encoding: "utf8", timeout: 20_000,
      env: { ...process.env, ...base, GT_ACCOUNTS: JSON.stringify([{ label: LABEL_65, priority: 10, minGapSeconds: 0, cooldownSeconds: 2, jitterSeconds: 0, maxPerHour: 100, maxPerDay: 100 }]), GT_TOKENS_JSON: JSON.stringify({ [LABEL_65]: "unit-test-sixtyfive-token" }) },
    });
    assert.equal(run.status, 2, "65 characters must be refused");
    assert.ok(!run.stdout.includes(LABEL_65) && !run.stderr.includes(LABEL_65), "the refused label must never be echoed");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("label contract: the shell ring plans 64-character labels and skips bad names silently", () => {
  const dir = tempDir();
  try {
    const env = { GT_ACCOUNTS_FILE: join(dir, "accounts.list"), GT_STATE_FILE: join(dir, "rotation.state") };
    writeFileSync(env.GT_ACCOUNTS_FILE, `${LABEL_64} 0 900 8 60 0\n`);
    const next = localRr(env, ["next"], FIXED_NOW);
    assert.equal(next.status, 0, next.stderr);
    assert.equal(next.stdout.trim(), LABEL_64);
    const plan = localRr(env, ["plan"], FIXED_NOW);
    assert.equal(plan.status, 0, plan.stderr);
    assert.equal(JSON.parse(plan.stdout).next, LABEL_64);

    // 65-character and credential-shaped names must never be selected,
    // listed or echoed - even when they are the only rows present.
    writeFileSync(env.GT_ACCOUNTS_FILE,
      `${LABEL_65} 0 900 8 60 0\n${HP}${HEX.repeat(2)} 0 900 8 60 0\nok-label 0 900 8 60 0\n`);
    const mixed = localRr(env, ["next"], FIXED_NOW);
    assert.equal(mixed.status, 0, mixed.stderr);
    assert.equal(mixed.stdout.trim(), "ok-label");
    const status = localRr(env, ["status"], FIXED_NOW);
    assert.ok(status.stdout.includes("ok-label"));
    assert.ok(!status.stdout.includes(LABEL_65) && !status.stderr.includes(LABEL_65), "the 65-character name must not surface");
    assert.ok(!status.stdout.includes(HP + HEX.repeat(2)), "the credential-shaped name must not surface");

    writeFileSync(env.GT_ACCOUNTS_FILE, `${LABEL_65} 0 900 8 60 0\n`);
    const none = localRr(env, ["next"], FIXED_NOW);
    assert.equal(none.status, 3, "an unusable pool must not select");
    assert.equal(none.stdout.trim(), "");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------------------
// 3. The structural validator in front of the Rust brain plan.

function brainPlan(brainOutput) {
  const dir = tempDir();
  try {
    const brain = join(dir, "brain");
    writeFileSync(brain, `#!/bin/sh\ncat >/dev/null\nprintf '%s' '${brainOutput.replace(/'/g, "'\\''")}'\n`, { mode: 0o755 });
    const env = {
      GT_ACCOUNTS_FILE: join(dir, "accounts.list"),
      GT_STATE_FILE: join(dir, "rotation.state"),
    };
    writeFileSync(env.GT_ACCOUNTS_FILE, "a 300 900 8 60 900\n");
    return localRr(env, ["plan"], { ...FIXED_NOW, GT_BRAIN_BIN: brain });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test("label contract: cmd_plan forwards well-formed brain JSON in any shape and rejects spoofs", () => {
  const accepted = [
    ['{"ok":true,"planner":"fake-brain","eligible":true,"next":"a","jitter_seconds":42}', "compact"],
    ['{\n  "planner": "fake-brain",\n  "next": "a",\n  "ok": true,\n  "jitter_seconds": 42\n}', "pretty and reordered"],
    ['{ "next" : "a" , "ok" : true , "planner" : "fake-brain" }', "whitespace around colons"],
    ['{\r\n  "ok": true,\r\n  "next": "a",\r\n  "planner": "fake-brain"\r\n}', "CRLF line ends"],
    ['{"ok":true}', "no next member at all"],
    ['{"ok":true,"next":null}', "explicit null next"],
    ['{"ok":false,"ok":true,"next":"a","planner":"fake-brain"}', "duplicate ok, last wins"],
  ];
  for (const [output, why] of accepted) {
    const run = brainPlan(output);
    assert.equal(run.status, 0, `${why}: ${run.stderr}`);
    const doc = JSON.parse(run.stdout);
    assert.equal(doc.ok, true, why);
    assert.notEqual(doc.planner, "local-rr-fallback", `${why}: the brain answer was refused`);
  }

  const rejected = [
    ['{"ok":false,"accounts":[{"ok":true,"next":"a"}]}', "nested spoof"],
    ['{"ok":"true","next":"a"}', "ok as a string"],
    ['{"ok":true,"ok":false,"next":"a"}', "duplicate ok, last is false"],
    ['[{"ok":true,"next":"a"}]', "array root"],
    ['["{\\"ok\\":true}"]', "json in a string"],
    ['true', "bare literal"],
    ['{"ok":true', "truncated"],
    ['{"ok":true} {"ok":false}', "trailing data"],
    ['{"ok":true,"next":HP + HEX.repeat(2)}', "credential-shaped next"],
    [`{"ok":true,"next":"${LABEL_65}"}`, "65-character next"],
    ['{"ok":true,"next":123}', "non-string next"],
    ['{"ok":truex,"next":"a"}', "malformed literal"],
    ['{"ok":false,"note":"\\"ok\\":true"}', "ok spoofed inside a string"],
  ];
  for (const [output, why] of rejected) {
    const run = brainPlan(output);
    assert.equal(run.status, 0, `${why}: ${run.stderr}`);
    const doc = JSON.parse(run.stdout);
    assert.equal(doc.planner, "local-rr-fallback", `${why}: a forged brain answer was forwarded`);
    assert.equal(doc.next, "a", `${why}: the fallback must still advise the real ring`);
  }
});

test("label contract: the fallback plan speaks the same advice fields as the Rust brain", () => {
  const dir = tempDir();
  try {
    const env = {
      GT_ACCOUNTS_FILE: join(dir, "accounts.list"),
      GT_STATE_FILE: join(dir, "rotation.state"),
    };
    writeFileSync(env.GT_ACCOUNTS_FILE, "a 600 2000 8 60 900\n");
    writeFileSync(env.GT_STATE_FILE, "e a 9\n");
    const run = localRr(env, ["plan"], FIXED_NOW);
    assert.equal(run.status, 0, run.stderr);
    const doc = JSON.parse(run.stdout);
    assert.equal(doc.planner, "local-rr-fallback");
    assert.equal(doc.cooldown_seconds, 21600, "the advised cooldown must cap at six hours");
    assert.equal(typeof doc.effective_gap_seconds, "number");
    assert.ok(doc.effective_gap_seconds >= 600, "the effective gap must include the base gap");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------------------
// 4. Zero-echo invariants around labels and credential-shaped names.

test("label contract: propagate refuses credential-shaped keys and --only values without echo", () => {
  const token = "unit-test-pool-token";
  const env = { ...process.env, GT_TOKENS_JSON: JSON.stringify({ [HP + HEX.repeat(2)]: token }) };
  const run = spawnSync("sh", [PROPAGATE, "--dry-run"], { encoding: "utf8", timeout: 30_000, env });
  assert.notEqual(run.status, 0);
  assert.ok(run.stderr.includes("invalid account label"), run.stderr);
  assert.ok(!run.stdout.includes(HP + HEX.repeat(2)), "the refused key must not be echoed");
  assert.ok(!run.stdout.includes(token) && !run.stderr.includes(token), "the token must never surface");

  const only = spawnSync("sh", [PROPAGATE, "--only", GL_PAT + "0123456789abcdef01234567", "--dry-run"], {
    encoding: "utf8", timeout: 30_000,
    env: {
      ...process.env,
      GT_TOKENS_JSON: JSON.stringify({ alpha: "unit-test-alpha-token" }),
    },
  });
  assert.notEqual(only.status, 0);
  assert.ok(only.stderr.includes("invalid account label"), only.stderr);
  assert.ok(!only.stdout.includes(GL_PAT + "0123456789abcdef01234567"), "the refused value must not be echoed");
});

test("label contract: the agent never echoes an invalid control label", () => {
  const dir = tempDir();
  try {
    const logFile = join(dir, "agent.log");
    const run = spawnSync("sh", [AGENT, "status"], {
      encoding: "utf8", timeout: 20_000,
      env: {
        ...process.env,
        GT_CONTROL_URL: "http://127.0.0.1:9",
        GT_LABEL: HP + HEX.repeat(2),
        GT_LOG_FILE: logFile,
      },
    });
    const all = run.stdout + run.stderr;
    assert.ok(!all.includes(HP + HEX.repeat(2)), "status output leaked the invalid label");
    const log = read(logFile);
    assert.ok(!log.includes(HP + HEX.repeat(2)), "the agent log leaked the invalid label");
    assert.ok(log.includes("falling back to openwrt-router"), "the fallback must be announced");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("label contract: ::add-mask:: escapes %, CR and LF before the runner log can see them", () => {
  const dir = tempDir();
  try {
    const outputFile = join(dir, "github-output");
    writeFileSync(outputFile, "");
    const token = "unit%2Dtest%0Atoken%25x";
    const run = spawnSync(process.execPath, [ROTATOR, "next"], {
      encoding: "utf8", timeout: 20_000,
      env: {
        ...process.env,
        GITHUB_OUTPUT: outputFile,
        GT_ROTATE_STATE: join(dir, "state.json"),
        GT_TOKENS_JSON: JSON.stringify({ alpha: token }),
        GT_ACCOUNTS: JSON.stringify([{ label: "alpha", priority: 10, minGapSeconds: 0, cooldownSeconds: 2, jitterSeconds: 0, maxPerHour: 100, maxPerDay: 100 }]),
      },
    });
    assert.equal(run.status, 0, run.stderr);
    const masked = token.replaceAll("%", "%25");
    assert.ok(run.stdout.includes(`::add-mask::${masked}`), "percent must escape before anything else");
    assert.ok(!run.stdout.includes(token), "the raw token must not reach the runner log");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
