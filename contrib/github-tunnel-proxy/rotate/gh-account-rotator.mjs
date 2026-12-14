#!/usr/bin/env node
// SPDX-License-Identifier: AGPL-3.0-or-later
/**
 * gh-account-rotator.mjs - one-account-per-run round-robin dispatcher for the
 * GitHub Actions side of the multi-account GitHub Tunnel.
 *
 * State lives in .gt-rotate/state.json (commit it back from the workflow, or
 * keep it in a cache) so the pointer survives runner restarts:
 *   { cursor: "bravo", accounts: [...], uses: [{label, at}], cooldowns: {label: until} }
 *
 * Rules (identical to the control plane's rotation core):
 *   - strict round-robin, one account per run, starting after the persisted cursor
 *   - after the last account the rotation restarts from the FIRST account
 *   - min gap + deterministic jitter between two uses of the same account
 *   - hourly and daily caps, exponential cooldown after a failure
 *   - never the same account twice in a row when more than one account exists
 *
 * Tokens: the secret GT_TOKENS_JSON holds {"<label>": "<token>", ...}. The
 * script masks the selected token with ::add-mask:: and only writes it to the
 * action outputs (never to stdout/logs). No third-party dependencies.
 *
 * Usage:
 *   node gh-account-rotator.mjs next
 *   node gh-account-rotator.mjs report <label> success|failure [error]
 *   node gh-account-rotator.mjs status
 */
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

const STATE_PATH = process.env.GT_ROTATE_STATE ?? ".gt-rotate/state.json";
const HOUR = 3_600_000;
const DAY = 86_400_000;
const MAX_BACKOFF = 6 * HOUR;

const DEFAULTS = {
  minGapSeconds: 300,
  cooldownSeconds: 900,
  maxPerHour: 6,
  maxPerDay: 40,
  jitterSeconds: 90,
  priority: 0,
  enabled: true,
};

function log(msg) {
  process.stderr.write(`[gt-rotate] ${msg}\n`);
}

function loadTokens() {
  const raw = process.env.GT_TOKENS_JSON ?? "";
  if (!raw.trim()) return {};
  try {
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === "object" ? parsed : {};
  } catch {
    throw new Error("GT_TOKENS_JSON is not valid JSON");
  }
}

function loadConfiguredAccounts(tokens) {
  const fromEnv = process.env.GT_ACCOUNTS;
  if (fromEnv && fromEnv.trim()) {
    try {
      const parsed = JSON.parse(fromEnv);
      if (Array.isArray(parsed)) return parsed;
    } catch {
      throw new Error("GT_ACCOUNTS must be a JSON array");
    }
  }
  return Object.keys(tokens).map((label, index) => ({ label, priority: 100 - index }));
}

function loadState(tokens) {
  if (existsSync(STATE_PATH)) {
    const state = JSON.parse(readFileSync(STATE_PATH, "utf8"));
    return {
      cursor: state.cursor ?? null,
      accounts: Array.isArray(state.accounts) && state.accounts.length ? state.accounts : loadConfiguredAccounts(tokens),
      uses: Array.isArray(state.uses) ? state.uses : [],
      cooldowns: state.cooldowns ?? {},
    };
  }
  return { cursor: null, accounts: loadConfiguredAccounts(tokens), uses: [], cooldowns: {} };
}

function saveState(state) {
  mkdirSync(dirname(STATE_PATH), { recursive: true });
  writeFileSync(STATE_PATH, `${JSON.stringify(state, null, 2)}\n`);
}

function ringOrder(accounts) {
  return [...accounts]
    .map((a) => ({ ...DEFAULTS, ...a }))
    .sort((a, b) => b.priority - a.priority || String(a.label).localeCompare(String(b.label)));
}

function jitter(account, uses) {
  if (!account.jitterSeconds) return 0;
  const idHash = [...String(account.label)].reduce((acc, ch) => (acc * 33 + ch.charCodeAt(0)) % 100003, 7);
  const count = uses.filter((u) => u.label === account.label).length;
  return (idHash * 31 + (count + 1) * 40503) % account.jitterSeconds;
}

function evaluate(account, state, now) {
  if (account.enabled === false) return { eligible: false, reason: "disabled", until: null };
  const cooldownUntil = state.cooldowns[account.label] ?? 0;
  if (cooldownUntil > now) return { eligible: false, reason: "cooldown", until: cooldownUntil };
  const mine = state.uses.filter((u) => u.label === account.label).map((u) => u.at);
  const last = mine.length ? Math.max(...mine) : 0;
  const gap = (account.minGapSeconds + jitter(account, state.uses)) * 1000;
  if (last && now < last + gap) return { eligible: false, reason: "min_gap", until: last + gap };
  const hourly = mine.filter((t) => t > now - HOUR).length;
  if (account.maxPerHour > 0 && hourly >= account.maxPerHour) {
    const sorted = mine.filter((t) => t > now - HOUR).sort((a, b) => a - b);
    return { eligible: false, reason: "hourly_cap", until: sorted[sorted.length - account.maxPerHour] + HOUR + 1 };
  }
  const daily = mine.filter((t) => t > now - DAY).length;
  if (account.maxPerDay > 0 && daily >= account.maxPerDay) {
    const sorted = mine.filter((t) => t > now - DAY).sort((a, b) => a - b);
    return { eligible: false, reason: "daily_cap", until: sorted[sorted.length - account.maxPerDay] + DAY + 1 };
  }
  return { eligible: true, reason: "ready", until: now };
}

function prune(uses, now) {
  return uses.filter((u) => u.at > now - 2 * DAY);
}

function pickNext(state, now, forced) {
  const ring = ringOrder(state.accounts);
  if (ring.length === 0) return { pick: null, nextAt: null };
  if (forced) {
    const found = ring.find((a) => a.label === forced);
    if (found) return { pick: found, nextAt: now };
  }
  const cursorIndex = state.cursor === null ? -1 : ring.findIndex((a) => a.label === state.cursor);
  const skipped = [];
  for (let step = 1; step <= ring.length; step += 1) {
    const index = (((cursorIndex + step) % ring.length) + ring.length) % ring.length;
    const account = ring[index];
    if (ring.length > 1 && account.label === state.cursor) continue;
    const verdict = evaluate(account, state, now);
    if (verdict.eligible) return { pick: account, nextAt: now };
    skipped.push(verdict.until);
  }
  const dates = skipped.filter((v) => typeof v === "number" && Number.isFinite(v));
  return { pick: null, nextAt: dates.length ? Math.min(...dates) : null };
}

function writeOutputs(values) {
  const lines = Object.entries(values).map(([k, v]) => `${k}=${v}`);
  if (process.env.GITHUB_OUTPUT) {
    appendFileSync(process.env.GITHUB_OUTPUT, `${lines.join("\n")}\n`);
  }
  for (const line of lines) process.stdout.write(`${line}\n`);
}

function cmdNext() {
  const tokens = loadTokens();
  const state = loadState(tokens);
  const now = Date.now();
  state.uses = prune(state.uses, now);

  const forced = process.env.GT_FORCED_ACCOUNT?.trim() || null;
  const { pick, nextAt } = pickNext(state, now, forced);
  if (!pick) {
    log(
      nextAt
        ? `no eligible account now; earliest next slot in ${Math.ceil((nextAt - now) / 1000)}s`
        : "no eligible account now; pool is empty or fully disabled",
    );
    writeOutputs({ eligible: "false", retry_after_ms: String(nextAt ? Math.max(0, nextAt - now) : 0) });
    saveState(state);
    process.exit(4);
  }

  const token = tokens[pick.label] ?? "";
  if (!token) {
    log(`account ${pick.label} has no token in GT_TOKENS_JSON; refusing to dispatch`);
    state.cursor = pick.label;
    state.uses.push({ label: pick.label, at: now });
    state.cooldowns[pick.label] = now + pick.cooldownSeconds * 1000;
    saveState(state);
    process.exit(5);
  }

  if (token.length >= 8) process.stdout.write(`::add-mask::${token}\n`);
  state.cursor = pick.label;
  state.uses.push({ label: pick.label, at: now });
  delete state.cooldowns[pick.label];
  prune(state.uses, now);
  saveState(state);

  log(`selected ${pick.label} (cursor now ${state.cursor})`);
  writeOutputs({
    eligible: "true",
    label: pick.label,
    login: pick.login ?? "",
    token,
    cursor: state.cursor ?? "",
    used_last_hour: String(state.uses.filter((u) => u.at > now - HOUR).length),
    used_last_day: String(state.uses.filter((u) => u.at > now - DAY).length),
  });
}

function cmdReport(label, outcome, error) {
  if (!label || !["success", "failure"].includes(outcome)) {
    log("usage: report <label> success|failure [error]");
    process.exit(2);
  }
  const tokens = loadTokens();
  const state = loadState(tokens);
  const now = Date.now();
  const ring = ringOrder(state.accounts);
  const account = ring.find((a) => a.label === label);
  if (!account) {
    log(`unknown account label: ${label}`);
    process.exit(2);
  }
  if (outcome === "success") {
    delete state.cooldowns[label];
  } else {
    const failures = (state.uses.filter((u) => u.label === label && u.failed).length ?? 0) + 1;
    const backoff = Math.min(account.cooldownSeconds * 1000 * 2 ** Math.min(failures - 1, 4), MAX_BACKOFF);
    state.cooldowns[label] = now + backoff;
    const lastUse = [...state.uses].reverse().find((u) => u.label === label);
    if (lastUse) lastUse.failed = true;
    log(`failure on ${label}: cooldown ${Math.round(backoff / 1000)}s${error ? ` (${error})` : ""}`);
  }
  state.uses = prune(state.uses, now);
  saveState(state);
  writeOutputs({ reported: label, outcome, cooldown_until: String(state.cooldowns[label] ?? 0) });
}

function cmdStatus() {
  const tokens = loadTokens();
  const state = loadState(tokens);
  const now = Date.now();
  const ring = ringOrder(state.accounts);
  for (const account of ring) {
    const verdict = evaluate(account, state, now);
    const mine = state.uses.filter((u) => u.label === account.label);
    process.stdout.write(
      `${account.label.padEnd(16)} ${verdict.eligible ? "eligible" : verdict.reason.padEnd(10)} ` +
        `hour=${mine.filter((u) => u.at > now - HOUR).length}/${account.maxPerHour} ` +
        `day=${mine.filter((u) => u.at > now - DAY).length}/${account.maxPerDay} ` +
        `token=${tokens[account.label] ? "present" : "MISSING"}\n`,
    );
  }
  process.stdout.write(`cursor=${state.cursor ?? "none"}\n`);
}

const [command, ...args] = process.argv.slice(2);
try {
  if (command === "next") cmdNext();
  else if (command === "report") cmdReport(args[0], args[1], args[2]);
  else if (command === "status") cmdStatus();
  else {
    log("usage: gh-account-rotator.mjs next | report <label> success|failure [error] | status");
    process.exit(2);
  }
} catch (error) {
  log(error instanceof Error ? error.message : String(error));
  process.exit(1);
}
