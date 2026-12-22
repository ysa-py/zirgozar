#!/usr/bin/env node
// SPDX-License-Identifier: AGPL-3.0-or-later
// Zirgozar managed file: auto-provisioning owns this path; preserve other files.
/**
 * gh-account-rotator.mjs - one-account-per-run round-robin dispatcher for the
 * GitHub Actions side of the GitHub Tunnel rotation control plane.
 *
 * State lives in .gt-rotate/state.json (restored from and saved to the Actions
 * cache) so the pointer survives runner restarts. The file is written
 * atomically (temp file + fsync + rename) under an atomic mkdir lock, and a
 * stale lock left behind by a killed runner is recovered after its lease.
 *
 * Rules (identical to the router side):
 *   - strict round-robin, one account per run, starting after the persisted cursor
 *   - after the last account the rotation restarts from the FIRST account
 *   - never the same account twice in a row when more than one account exists
 *   - min gap + deterministic jitter between two uses of the same account
 *   - hourly and daily caps, exponential cooldown after a failure, reset on success
 *
 * Tokens: the secret GT_TOKENS_JSON holds {"<label>": "<token>", ...}. The
 * selected token is passed to the Actions runner with ::add-mask:: and written
 * only to GITHUB_OUTPUT. It is never echoed in plain text on stdout/stderr, and
 * errors stored in the state file are redacted.
 *
 * Usage:
 *   node gh-account-rotator.mjs next
 *   node gh-account-rotator.mjs peek
 *   node gh-account-rotator.mjs report <label> success|failure [error]
 *   node gh-account-rotator.mjs status
 *   node gh-account-rotator.mjs reset
 *
 * Exit codes: 0 selected / reported / status ok; 1 error; 2 usage/validation;
 * 4 nothing eligible right now; 5 selected account has no token.
 */
import {
  appendFileSync, chmodSync, closeSync, existsSync, fsyncSync, mkdirSync, openSync,
  readFileSync, renameSync, rmSync, statSync, unlinkSync, writeFileSync,
} from "node:fs";
import { randomBytes } from "node:crypto";
import { hostname } from "node:os";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";

const HOUR = 3_600_000;
const DAY = 86_400_000;
const MAX_BACKOFF = 6 * HOUR;
const USES_RETENTION_MS = 2 * DAY;
const MAX_CLOCK_SKEW_MS = 5 * 60_000;
// One real Actions credential-check run per repository per rolling 24-hour
// window. This is global across the whole account pool, so adding accounts
// cannot multiply the repository's Actions execution budget.
const GLOBAL_MAX_RUNS_PER_DAY = 1;
const STATE_VERSION = 3;
const LABEL_RE = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/;
const LOCK_TIMEOUT_DEFAULT_MS = 10_000;
const LOCK_STALE_DEFAULT_MS = 30_000;

const DEFAULTS = {
  minGapSeconds: 86_400,
  cooldownSeconds: 3_600,
  maxPerHour: 1,
  maxPerDay: 1,
  jitterSeconds: 900,
  priority: 0,
  enabled: true,
};

export const EXIT = Object.freeze({ OK: 0, ERROR: 1, USAGE: 2, NO_ELIGIBLE: 4, NO_TOKEN: 5 });

const RUN_ID = process.env.GT_RUN_ID || process.env.GITHUB_RUN_ID || "";

export class CliError extends Error {
  constructor(message, exitCode = EXIT.ERROR) {
    super(message);
    this.name = "CliError";
    this.exitCode = exitCode;
  }
}

function log(message) {
  const line = `[gt-rotate]${RUN_ID ? ` [run ${RUN_ID}]` : ""} ${message}`;
  process.stderr.write(`${line}\n`);
}

function statePath(env) {
  return env.GT_ROTATE_STATE ?? ".gt-rotate/state.json";
}

function integerSetting(env, name, fallback, minimum) {
  const raw = env[name];
  if (raw === undefined || raw === "") return fallback;
  if (!/^\d+$/.test(raw)) throw new CliError(`${name} must be an integer number of milliseconds`, EXIT.USAGE);
  const value = Number(raw);
  if (!Number.isSafeInteger(value) || value < minimum) throw new CliError(`${name} is out of range`, EXIT.USAGE);
  return value;
}

function sleepSync(ms) {
  if (!(ms > 0)) return;
  const wait = new Int32Array(new SharedArrayBuffer(4));
  Atomics.wait(wait, 0, 0, ms);
}

/** Remove anything that looks like a credential from stored/logged diagnostics. */
export function redactSecrets(value, tokens = {}) {
  let out = String(value ?? "");
  for (const token of Object.values(tokens)) {
    if (typeof token === "string" && token.length >= 4) out = out.split(token).join("[redacted]");
  }
  out = out.replace(/\b(?:gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{16,})\b/g, "[redacted]");
  return out.replace(/[\u0000-\u001f\u007f]+/g, " ").trim().slice(0, 400);
}

function ownValue(object, key, fallback) {
  return object && Object.prototype.hasOwnProperty.call(object, key) ? object[key] : fallback;
}

function parseObjectJson(raw, label) {
  let value;
  try {
    value = JSON.parse(raw);
  } catch {
    throw new CliError(`${label} is not valid JSON`, EXIT.USAGE);
  }
  return value;
}

export function loadTokens(env = process.env) {
  const raw = env.GT_TOKENS_JSON ?? "";
  if (!raw.trim()) return {};
  const parsed = parseObjectJson(raw, "GT_TOKENS_JSON");
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new CliError("GT_TOKENS_JSON must be a JSON object mapping labels to tokens", EXIT.USAGE);
  }
  const tokens = {};
  for (const [label, token] of Object.entries(parsed)) {
    if (!LABEL_RE.test(label)) throw new CliError(`GT_TOKENS_JSON has an invalid account label: ${JSON.stringify(label)}`, EXIT.USAGE);
    if (typeof token !== "string") throw new CliError(`token for ${label} must be a string`, EXIT.USAGE);
    if (token === "") {
      tokens[label] = "";
      continue;
    }
    if (/[\u0000-\u001f\u007f]/.test(token)) throw new CliError(`token for ${label} contains control characters`, EXIT.USAGE);
    if (/\s/.test(token)) throw new CliError(`token for ${label} contains whitespace`, EXIT.USAGE);
    tokens[label] = token;
  }
  return tokens;
}

function numberField(raw, key, label, { min = 0, integer = false } = {}) {
  if (raw[key] === undefined) return undefined;
  const value = raw[key];
  if (typeof value !== "number" || !Number.isFinite(value) || value < min) {
    throw new CliError(`${label}.${key} must be a finite number >= ${min}`, EXIT.USAGE);
  }
  if (integer && !Number.isInteger(value)) throw new CliError(`${label}.${key} must be an integer`, EXIT.USAGE);
  return value;
}

export function normalizeAccount(raw, source = "account") {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) throw new CliError(`${source} must be an object`, EXIT.USAGE);
  if (typeof raw.label !== "string" || !LABEL_RE.test(raw.label)) {
    throw new CliError(`${source}.label must match ${LABEL_RE}`, EXIT.USAGE);
  }
  const where = `${source}(${raw.label})`;
  const account = { label: raw.label };
  if (raw.login !== undefined) {
    if (typeof raw.login !== "string" || raw.login.length > 100 || /[\u0000-\u001f\u007f]/.test(raw.login)) {
      throw new CliError(`${where}.login must be a single-line string of at most 100 characters`, EXIT.USAGE);
    }
    account.login = raw.login;
  }
  for (const key of ["priority", "minGapSeconds", "cooldownSeconds", "maxPerHour", "maxPerDay", "jitterSeconds"]) {
    const value = numberField(raw, key, where, { min: key === "priority" ? -1e9 : 0, integer: key === "maxPerHour" || key === "maxPerDay" });
    if (value !== undefined) account[key] = value;
  }
  if (raw.enabled !== undefined) {
    if (typeof raw.enabled !== "boolean") throw new CliError(`${where}.enabled must be true or false`, EXIT.USAGE);
    account.enabled = raw.enabled;
  }
  return account;
}

export function normalizeAccounts(rawAccounts, source = "GT_ACCOUNTS") {
  if (!Array.isArray(rawAccounts)) throw new CliError(`${source} must be a JSON array`, EXIT.USAGE);
  const accounts = [];
  const seen = new Set();
  for (const raw of rawAccounts) {
    const account = normalizeAccount(raw, source);
    if (seen.has(account.label)) throw new CliError(`${source} contains duplicate label ${account.label}`, EXIT.USAGE);
    seen.add(account.label);
    accounts.push(account);
  }
  return accounts;
}

/** Current configuration. null means "not configured here, keep the state ring". */
export function loadConfiguredAccounts(tokens, env = process.env) {
  if (env.GT_ACCOUNTS && env.GT_ACCOUNTS.trim()) {
    const parsed = parseObjectJson(env.GT_ACCOUNTS, "GT_ACCOUNTS");
    if (!Array.isArray(parsed)) throw new CliError("GT_ACCOUNTS must be a JSON array", EXIT.USAGE);
    return normalizeAccounts(parsed, "GT_ACCOUNTS");
  }
  const labels = Object.keys(tokens);
  if (labels.length) return labels.map((label, index) => ({ label, priority: 100 - index }));
  return null;
}

export function ringOrder(accounts) {
  return [...accounts]
    .map((account) => ({ ...DEFAULTS, ...account }))
    .sort((a, b) => b.priority - a.priority || (String(a.label) < String(b.label) ? -1 : String(a.label) > String(b.label) ? 1 : 0));
}

export function prune(uses, now) {
  return uses.filter((use) => use.at > now - USES_RETENTION_MS);
}

function normalizeUses(rawUses, now) {
  if (!Array.isArray(rawUses)) return [];
  const uses = [];
  for (const raw of rawUses) {
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) continue;
    if (typeof raw.label !== "string" || !LABEL_RE.test(raw.label)) continue;
    if (typeof raw.at !== "number" || !Number.isFinite(raw.at) || raw.at <= 0) continue;
    // A corrupted clock or a hand-edited state file must not lock an account
    // out until year 3000: clamp future timestamps to "now" so they count as a
    // use immediately instead of blocking the ring forever.
    const at = raw.at > now + MAX_CLOCK_SKEW_MS ? now : raw.at;
    uses.push({ label: raw.label, at, ...(raw.failed === true ? { failed: true } : {}) });
  }
  return prune(uses, now);
}

function normalizeGlobalRuns(rawRuns, now) {
  if (!Array.isArray(rawRuns)) return [];
  const runs = [];
  for (const raw of rawRuns) {
    if (typeof raw !== "number" || !Number.isFinite(raw) || raw <= 0) continue;
    // Clamp future timestamps so corrupt clocks cannot lock out the repository
    // indefinitely; they count as a run now, which fails safely.
    const at = raw > now + MAX_CLOCK_SKEW_MS ? now : raw;
    if (at > now - USES_RETENTION_MS) runs.push(at);
  }
  return runs.sort((a, b) => a - b);
}

function baseState(accounts) {
  return {
    version: STATE_VERSION,
    cursor: null,
    accounts,
    uses: [],
    globalRuns: [],
    cooldowns: {},
    failureStreak: {},
    lastError: {},
  };
}

function readStateFile(path, now) {
  let parsed;
  try {
    parsed = JSON.parse(readFileSync(path, "utf8"));
  } catch (error) {
    throw new CliError(`cannot read rotation state ${path}: ${error instanceof Error ? error.message : String(error)}`, EXIT.ERROR);
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new CliError(`rotation state ${path} must be a JSON object`, EXIT.ERROR);
  }
  return parsed;
}

/**
 * Load and validate the state. `configured` comes from the current environment;
 * when it is non-null it replaces the persisted ring, so removing an account
 * from the pool takes effect immediately. A corrupt file fails closed.
 */
export function loadState(tokens, configured, env = process.env, now = Date.now()) {
  const path = statePath(env);
  let raw = null;
  if (existsSync(path)) raw = readStateFile(path, now);

  let accounts;
  if (configured !== null) accounts = normalizeAccounts(configured, "configured accounts");
  else if (raw && raw.accounts !== undefined) accounts = normalizeAccounts(raw.accounts, "state.accounts");
  else accounts = [];

  if (!raw) return baseState(accounts);

  const labels = new Set(accounts.map((account) => account.label));
  const restrict = configured !== null || accounts.length > 0;
  let cursor = typeof raw.cursor === "string" && raw.cursor !== "" ? raw.cursor : null;
  if (cursor && restrict && !labels.has(cursor)) cursor = null;

  const allUses = normalizeUses(raw.uses, now);
  let uses = allUses;
  if (restrict) uses = uses.filter((use) => labels.has(use.label));
  // Migrate old state files from the complete previous journal, before the
  // current account list is applied. Removing a label must not erase its past
  // contribution to this repository's global Actions budget.
  if (raw.globalRuns !== undefined && !Array.isArray(raw.globalRuns)) {
    throw new CliError(`rotation state ${path}.globalRuns must be an array`, EXIT.ERROR);
  }
  const globalRuns = normalizeGlobalRuns(
    raw.globalRuns === undefined ? allUses.map((use) => use.at) : raw.globalRuns,
    now,
  );

  const cooldowns = {};
  if (raw.cooldowns && typeof raw.cooldowns === "object" && !Array.isArray(raw.cooldowns)) {
    for (const [label, until] of Object.entries(raw.cooldowns)) {
      if (restrict && !labels.has(label)) continue;
      if (typeof until === "number" && Number.isFinite(until) && until > 0) cooldowns[label] = until;
    }
  }
  const failureStreak = {};
  if (raw.failureStreak && typeof raw.failureStreak === "object" && !Array.isArray(raw.failureStreak)) {
    for (const [label, count] of Object.entries(raw.failureStreak)) {
      if (restrict && !labels.has(label)) continue;
      if (typeof count === "number" && Number.isFinite(count) && count >= 0) failureStreak[label] = Math.floor(count);
    }
  }
  const lastError = {};
  if (raw.lastError && typeof raw.lastError === "object" && !Array.isArray(raw.lastError)) {
    for (const [label, message] of Object.entries(raw.lastError)) {
      if (restrict && !labels.has(label)) continue;
      if (typeof message === "string") lastError[label] = message.slice(0, 400);
    }
  }
  return { version: STATE_VERSION, cursor, accounts, uses, globalRuns, cooldowns, failureStreak, lastError };
}

function fsyncDirectory(directory) {
  let fd;
  try {
    fd = openSync(directory, "r");
    fsyncSync(fd);
  } catch {
    // Some filesystems (and Windows) do not support fsync on a directory; the
    // data file itself has already been fsynced.
  } finally {
    if (fd !== undefined) {
      try { closeSync(fd); } catch { /* nothing left to do */ }
    }
  }
}

/** Atomic write: temp file in the same directory, fsync, rename, fsync dir. */
export function atomicWriteFile(path, content, mode = 0o600) {
  const directory = dirname(path);
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const temp = join(directory, `.${randomBytes(6).toString("hex")}.tmp`);
  let fd;
  try {
    fd = openSync(temp, "wx", mode);
    writeFileSync(fd, content, "utf8");
    fsyncSync(fd);
    closeSync(fd);
    fd = undefined;
    renameSync(temp, path);
    try { chmodSync(path, mode); } catch { /* best effort on exotic filesystems */ }
    fsyncDirectory(directory);
  } catch (error) {
    if (fd !== undefined) {
      try { closeSync(fd); } catch { /* ignore */ }
    }
    try { unlinkSync(temp); } catch { /* ignore */ }
    throw error;
  }
}

function serializeState(state) {
  return `${JSON.stringify({
    version: STATE_VERSION,
    cursor: state.cursor ?? null,
    accounts: state.accounts,
    uses: state.uses,
    globalRuns: state.globalRuns ?? [],
    cooldowns: state.cooldowns,
    failureStreak: state.failureStreak ?? {},
    lastError: state.lastError ?? {},
  }, null, 2)}\n`;
}

export function saveState(state, now, env = process.env) {
  const path = statePath(env);
  const clean = {
    ...state,
    uses: prune(state.uses, now),
    globalRuns: normalizeGlobalRuns(state.globalRuns ?? [], now),
    cooldowns: { ...(state.cooldowns ?? {}) },
    failureStreak: { ...(state.failureStreak ?? {}) },
    lastError: { ...(state.lastError ?? {}) },
  };
  for (const [label, count] of Object.entries(clean.failureStreak)) {
    if (!count) delete clean.failureStreak[label];
  }
  for (const [label, message] of Object.entries(clean.lastError)) {
    if (!message) delete clean.lastError[label];
  }
  atomicWriteFile(path, serializeState(clean));
  // Keep the in-memory copy in sync with what was persisted.
  state.uses = clean.uses;
  state.globalRuns = clean.globalRuns;
  state.failureStreak = clean.failureStreak;
  state.lastError = clean.lastError;
}

function processAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error && error.code === "EPERM";
  }
}

function lockIsStale(lockPath, staleMs) {
  let owner = null;
  try {
    owner = JSON.parse(readFileSync(join(lockPath, "owner.json"), "utf8"));
  } catch {
    owner = null;
  }
  if (owner && typeof owner === "object") {
    const started = typeof owner.startedAt === "number" && Number.isFinite(owner.startedAt) ? owner.startedAt : 0;
    if (owner.host === hostname() && Number.isInteger(owner.pid) && !processAlive(owner.pid)) return true;
    if (started && Date.now() - started > staleMs) return true;
    return false;
  }
  try {
    return Date.now() - statSync(lockPath).mtimeMs > staleMs;
  } catch {
    return false;
  }
}

/**
 * Atomic mkdir lock with stale-lock recovery. The lock is held only for the
 * short synchronous state transition, never across a network call.
 */
export function acquireLock(env = process.env) {
  const path = statePath(env);
  const lockPath = `${path}.lock`;
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  const timeoutMs = integerSetting(env, "GT_ROTATE_LOCK_TIMEOUT_MS", LOCK_TIMEOUT_DEFAULT_MS, 1);
  const staleMs = integerSetting(env, "GT_ROTATE_LOCK_STALE_MS", LOCK_STALE_DEFAULT_MS, 1);
  const started = Date.now();
  let attempts = 0;
  for (;;) {
    try {
      mkdirSync(lockPath, { mode: 0o700 });
      break;
    } catch (error) {
      if (!error || error.code !== "EEXIST") {
        throw new CliError(`cannot create rotation lock ${lockPath}: ${error instanceof Error ? error.message : String(error)}`, EXIT.ERROR);
      }
    }
    if (lockIsStale(lockPath, staleMs)) {
      // Reclaim by rename(2) first (atomic, same directory), then verify what
      // was moved really was the stale lock. If a fresh owner won the race and
      // its lock was moved, put it back instead of deleting a live lock.
      const grave = `${lockPath}.stale.${process.pid}.${randomBytes(4).toString("hex")}`;
      try {
        renameSync(lockPath, grave);
      } catch {
        // Another process reclaimed it first; evaluate the path again.
      }
      if (existsSync(grave)) {
        let movedOwner = null;
        let movedLen = 0;
        try {
          const rawOwner = readFileSync(join(grave, "owner.json"), "utf8");
          movedLen = rawOwner.length;
          movedOwner = JSON.parse(rawOwner);
        } catch {
          movedOwner = null;
        }
        const movedWasLive = Boolean(movedOwner) && movedLen > 0 && movedOwner.host === hostname()
          && Number.isInteger(movedOwner.pid) && processAlive(movedOwner.pid);
        if (movedWasLive) {
          try {
            if (!existsSync(lockPath)) renameSync(grave, lockPath);
          } catch {
            // The path was taken meanwhile; the moved lock is dropped below.
          }
        }
        if (existsSync(grave)) {
          try { rmSync(grave, { recursive: true, force: true }); } catch { /* ignore */ }
        }
        if (!movedWasLive) log(`removed stale rotation lock ${lockPath}`);
        attempts += 1;
        sleepSync(Math.min(25 + attempts * 25, 250));
        continue;
      }
    }
    if (Date.now() - started >= timeoutMs) {
      let owner = "";
      try { owner = readFileSync(join(lockPath, "owner.json"), "utf8").replace(/\s+/g, " ").slice(0, 200); } catch { /* ignore */ }
      throw new CliError(`rotation state is locked by another process ${owner ? `(${owner})` : ""}; timed out after ${timeoutMs}ms`, EXIT.ERROR);
    }
    attempts += 1;
    sleepSync(Math.min(25 + attempts * 25, 250));
  }

  const nonce = randomBytes(12).toString("hex");
  const owner = { pid: process.pid, host: hostname(), startedAt: Date.now(), nonce };
  try {
    atomicWriteFile(join(lockPath, "owner.json"), `${JSON.stringify(owner)}\n`, 0o600);
  } catch (error) {
    try { rmSync(lockPath, { recursive: true, force: true }); } catch { /* ignore */ }
    throw new CliError(`cannot record rotation lock owner: ${error instanceof Error ? error.message : String(error)}`, EXIT.ERROR);
  }

  let released = false;
  return function releaseLock() {
    if (released) return;
    released = true;
    try {
      const current = JSON.parse(readFileSync(join(lockPath, "owner.json"), "utf8"));
      if (current && current.nonce === nonce) rmSync(lockPath, { recursive: true, force: true });
    } catch {
      // The lock may already have been recovered as stale; never delete a lock
      // whose owner file is not provably ours.
    }
  };
}

export function withLock(fn, env = process.env) {
  const release = acquireLock(env);
  try {
    return fn();
  } finally {
    release();
  }
}

/** Deterministic jitter in [0, jitterSeconds) derived from label + use count. */
export function jitterFor(account, uses) {
  const jitterSeconds = Math.floor(Number(account.jitterSeconds) || 0);
  if (jitterSeconds <= 0) return 0;
  const idHash = [...String(account.label)].reduce((acc, ch) => (acc * 33 + ch.charCodeAt(0)) % 100003, 7);
  const count = uses.filter((use) => use.label === account.label).length;
  return (idHash * 31 + (count + 1) * 40503) % jitterSeconds;
}

/** Exponential error cooldown, reset by a reported success. */
export function backoffMs(account, failures) {
  const base = Math.max(0, Number(account.cooldownSeconds) || 0) * 1000;
  const exponent = Math.max(0, Math.min(Math.floor(failures) - 1, 4));
  return Math.min(base * 2 ** exponent, MAX_BACKOFF);
}

export function evaluate(account, state, now) {
  if (account.enabled === false) return { eligible: false, reason: "disabled", until: null };
  const cooldownUntil = ownValue(state.cooldowns, account.label, 0);
  if (typeof cooldownUntil === "number" && Number.isFinite(cooldownUntil) && cooldownUntil > now) {
    return { eligible: false, reason: "cooldown", until: cooldownUntil };
  }
  const mine = state.uses.filter((use) => use.label === account.label).map((use) => use.at).filter((at) => Number.isFinite(at));
  const sorted = mine.sort((a, b) => a - b);
  const last = sorted.length ? sorted[sorted.length - 1] : 0;
  if (last) {
    const gapMs = (Math.max(0, Number(account.minGapSeconds) || 0) + jitterFor(account, state.uses)) * 1000;
    if (now < last + gapMs) return { eligible: false, reason: "min_gap", until: last + gapMs };
  }
  const hourly = sorted.filter((at) => at > now - HOUR);
  if (account.maxPerHour > 0 && hourly.length >= account.maxPerHour) {
    return { eligible: false, reason: "hourly_cap", until: hourly[hourly.length - account.maxPerHour] + HOUR };
  }
  const daily = sorted.filter((at) => at > now - DAY);
  if (account.maxPerDay > 0 && daily.length >= account.maxPerDay) {
    return { eligible: false, reason: "daily_cap", until: daily[daily.length - account.maxPerDay] + DAY };
  }
  return { eligible: true, reason: "ready", until: now };
}

/**
 * Pure selection step. `forced` only changes the starting point/override; it
 * never bypasses enabled, cooldown, min-gap, caps or the anti-repeat rule.
 */
export function selectNext(state, now, forced = null) {
  const ring = ringOrder(state.accounts);
  if (ring.length === 0) return { pick: null, nextAt: null, reason: "pool_empty", forced: false };
  const antiRepeat = ring.length > 1 && state.cursor !== null;

  if (forced) {
    const account = ring.find((candidate) => candidate.label === forced);
    if (!account) throw new CliError(`forced account ${JSON.stringify(forced)} is not in the current ring`, EXIT.USAGE);
    if (antiRepeat && account.label === state.cursor) {
      return { pick: null, nextAt: null, reason: "anti_repeat", forced: true, account: account.label };
    }
    const verdict = evaluate(account, state, now);
    if (verdict.eligible) return { pick: account, nextAt: now, reason: "forced", forced: true };
    return { pick: null, nextAt: verdict.until ?? null, reason: verdict.reason, forced: true, account: account.label };
  }

  const cursorIndex = state.cursor === null ? -1 : ring.findIndex((account) => account.label === state.cursor);
  const blocked = [];
  for (let step = 1; step <= ring.length; step += 1) {
    const index = (((cursorIndex + step) % ring.length) + ring.length) % ring.length;
    const account = ring[index];
    if (antiRepeat && account.label === state.cursor) continue;
    const verdict = evaluate(account, state, now);
    if (verdict.eligible) return { pick: account, nextAt: now, reason: "ready", forced: false };
    if (typeof verdict.until === "number" && Number.isFinite(verdict.until)) blocked.push(verdict.until);
  }
  const nextAt = blocked.length ? Math.min(...blocked) : null;
  return { pick: null, nextAt, reason: nextAt === null ? "no_eligible_account" : "capped_or_cooling", forced: false };
}

function forcedAccount(env) {
  return env.GT_FORCED_ACCOUNT?.trim() || null;
}

function writeOutputs(values, env = process.env) {
  const lines = [];
  for (const [key, value] of Object.entries(values)) {
    const text = String(value ?? "");
    if (/[\r\n]/.test(text)) {
      const delimiter = `gt_rotate_${randomBytes(8).toString("hex")}`;
      lines.push({ key, text: `${key}<<${delimiter}\n${text}\n${delimiter}` });
    } else {
      lines.push({ key, text: `${key}=${text}` });
    }
  }
  const rendered = `${lines.map((line) => line.text).join("\n")}\n`;
  if (env.GITHUB_OUTPUT) appendFileSync(env.GITHUB_OUTPUT, rendered);
  for (const { key, text } of lines) {
    // The token is a secret: it goes to the Actions output file only and is
    // shown as a placeholder in human-readable output. Other values are safe
    // single-line fields that have been validated above.
    process.stdout.write(key === "token" ? "token=***\n" : `${text}\n`);
  }
}

function usedCounts(state, now) {
  return {
    used_last_hour: String(state.uses.filter((use) => use.at > now - HOUR).length),
    used_last_day: String(state.uses.filter((use) => use.at > now - DAY).length),
  };
}

export function repositoryBudget(state, now) {
  const recent = normalizeGlobalRuns(state.globalRuns ?? [], now).filter((at) => at > now - DAY);
  if (recent.length >= GLOBAL_MAX_RUNS_PER_DAY) {
    return {
      eligible: false,
      reason: "repository_daily_cap",
      nextAt: recent[recent.length - GLOBAL_MAX_RUNS_PER_DAY] + DAY,
      used: recent.length,
      limit: GLOBAL_MAX_RUNS_PER_DAY,
    };
  }
  return { eligible: true, reason: "ready", nextAt: now, used: recent.length, limit: GLOBAL_MAX_RUNS_PER_DAY };
}

function repositoryCounts(state, now) {
  const budget = repositoryBudget(state, now);
  return { repository_runs_last_day: String(budget.used), repository_daily_cap: String(budget.limit) };
}

function noEligible(selection, state, now, env, extra = {}) {
  const retry = typeof selection.nextAt === "number" && Number.isFinite(selection.nextAt) ? Math.max(0, selection.nextAt - now) : 0;
  log(`no eligible account right now (${selection.reason})${retry ? `; earliest next slot in ${Math.ceil(retry / 1000)}s` : ""}`);
  writeOutputs({
    eligible: "false",
    retry_after_ms: String(retry),
    reason: selection.reason,
    cursor: state.cursor ?? "",
    ...repositoryCounts(state, now),
    ...extra,
  }, env);
  return { retryAfterMs: retry, reason: selection.reason };
}

function markUse(state, label, now) {
  state.cursor = label;
  state.uses.push({ label, at: now });
  delete state.cooldowns[label];
  delete state.lastError[label];
  delete state.failureStreak[label];
}

export function cmdNext(env = process.env) {
  return withLock(() => {
    const now = Date.now();
    const tokens = loadTokens(env);
    const configured = loadConfiguredAccounts(tokens, env);
    const state = loadState(tokens, configured, env, now);
    state.uses = prune(state.uses, now);
    state.globalRuns = normalizeGlobalRuns(state.globalRuns, now);
    const budget = repositoryBudget(state, now);
    if (!budget.eligible) {
      noEligible({ pick: null, nextAt: budget.nextAt, reason: budget.reason }, state, now, env);
      saveState(state, now, env);
      return EXIT.NO_ELIGIBLE;
    }
    // Count the runner invocation before account selection. A missing token or
    // all-cooling pool still consumes Actions compute; another label cannot
    // bypass the repository-wide daily budget.
    state.globalRuns.push(now);
    state.globalRuns = normalizeGlobalRuns(state.globalRuns, now);
    // Persist the budget before validating account inputs or attempting token
    // lookup. A malformed forced label or missing token still used this runner.
    saveState(state, now, env);
    const forced = forcedAccount(env);
    if (forced && !state.accounts.some((account) => account.label === forced)) {
      throw new CliError(`GT_FORCED_ACCOUNT=${JSON.stringify(forced)} is not in the current ring`, EXIT.USAGE);
    }
    const selection = selectNext(state, now, forced);

    if (!selection.pick) {
      noEligible(selection, state, now, env);
      saveState(state, now, env);
      return EXIT.NO_ELIGIBLE;
    }

    const pick = selection.pick;
    const token = ownValue(tokens, pick.label, "");
    if (!token) {
      // Never count an account as used when there was nothing to dispatch. The
      // cursor still moves past it so the next run can serve the rest of the
      // ring instead of failing forever on the same misconfigured entry.
      log(`account ${pick.label} has no token in GT_TOKENS_JSON; refusing to dispatch`);
      if (!selection.forced) {
        state.cursor = pick.label;
        state.uses = prune(state.uses, now);
      }
      saveState(state, now, env);
      writeOutputs({
        eligible: "false",
        label: pick.label,
        login: pick.login ?? "",
        cursor: selection.forced ? state.cursor ?? "" : pick.label,
        reason: "missing_token",
        ...usedCounts(state, now),
        ...repositoryCounts(state, now),
      }, env);
      return EXIT.NO_TOKEN;
    }

    // Mask before anything can print or store the token. A short value is
    // masked too; an arbitrary minimum length only creates a leak window.
    process.stdout.write(`::add-mask::${token}\n`);
    markUse(state, pick.label, now);
    const pruned = prune(state.uses, now); // keep the returned array - do not discard it
    state.uses = pruned;
    saveState(state, now, env);
    log(`selected ${pick.label} (cursor now ${state.cursor})`);
    writeOutputs({
      eligible: "true",
      label: pick.label,
      login: pick.login ?? "",
      token,
      cursor: state.cursor ?? "",
      ...usedCounts(state, now),
      ...repositoryCounts(state, now),
    }, env);
    return EXIT.OK;
  }, env);
}

/** Dry-run: same decision logic, but no state file write and no token output. */
export function cmdPeek(env = process.env) {
  const now = Date.now();
  const tokens = loadTokens(env);
  const configured = loadConfiguredAccounts(tokens, env);
  const state = loadState(tokens, configured, env, now);
  state.uses = prune(state.uses, now);
  state.globalRuns = normalizeGlobalRuns(state.globalRuns, now);
  const budget = repositoryBudget(state, now);
  if (!budget.eligible) {
    noEligible({ pick: null, nextAt: budget.nextAt, reason: budget.reason }, state, now, env, { dry_run: "true" });
    return EXIT.NO_ELIGIBLE;
  }
  const forced = forcedAccount(env);
  const forcedConfig = forced ? state.accounts.find((account) => account.label === forced) : null;
  if (forced && !forcedConfig && env.GT_ACCOUNTS?.trim()) {
    throw new CliError(`GT_FORCED_ACCOUNT=${JSON.stringify(forced)} is not in the current ring`, EXIT.USAGE);
  }
  if (forced && !ownValue(tokens, forced, "")) {
    log(`account ${forced} has no token in GT_TOKENS_JSON (dry-run)`);
    writeOutputs({ eligible: "false", dry_run: "true", label: forced, login: forcedConfig?.login ?? "", reason: "missing_token", cursor: state.cursor ?? "", ...usedCounts(state, now) }, env);
    return EXIT.NO_TOKEN;
  }
  if (forced && !forcedConfig) {
    throw new CliError(`GT_FORCED_ACCOUNT=${JSON.stringify(forced)} is not in the current ring`, EXIT.USAGE);
  }
  const selection = selectNext(state, now, forced);
  if (!selection.pick) {
    noEligible(selection, state, now, env, { dry_run: "true" });
    return EXIT.NO_ELIGIBLE;
  }
  const pick = selection.pick;
  const token = ownValue(tokens, pick.label, "");
  if (!token) {
    log(`account ${pick.label} has no token in GT_TOKENS_JSON (dry-run)`);
    writeOutputs({
      eligible: "false",
      dry_run: "true",
      label: pick.label,
      login: pick.login ?? "",
      reason: "missing_token",
      cursor: state.cursor ?? "",
      ...usedCounts(state, now),
    }, env);
    return EXIT.NO_TOKEN;
  }
  log(`dry-run: would select ${pick.label} (cursor now ${state.cursor ?? "none"})`);
  writeOutputs({
    eligible: "true",
    dry_run: "true",
    label: pick.label,
    login: pick.login ?? "",
    cursor: pick.label,
    ...usedCounts(state, now),
    ...repositoryCounts(state, now),
  }, env);
  return EXIT.OK;
}

export function cmdReport(label, outcome, error, env = process.env) {
  if (!label || !["success", "failure"].includes(outcome)) {
    throw new CliError("usage: report <label> success|failure [error]", EXIT.USAGE);
  }
  if (!LABEL_RE.test(label)) throw new CliError(`invalid account label: ${JSON.stringify(label)}`, EXIT.USAGE);

  return withLock(() => {
    const now = Date.now();
    const tokens = loadTokens(env);
    const configured = loadConfiguredAccounts(tokens, env);
    const state = loadState(tokens, configured, env, now);
    state.uses = prune(state.uses, now);
    const ring = ringOrder(state.accounts);
    const account = ring.find((candidate) => candidate.label === label);
    if (!account) throw new CliError(`unknown account label: ${label}`, EXIT.USAGE);

    let backoff = 0;
    if (outcome === "success") {
      delete state.cooldowns[label];
      delete state.lastError[label];
      delete state.failureStreak[label];
    } else {
      const failures = (ownValue(state.failureStreak, label, 0) ?? 0) + 1;
      state.failureStreak = state.failureStreak ?? {};
      state.failureStreak[label] = Math.min(failures, 1_000_000);
      backoff = backoffMs(account, failures);
      state.cooldowns[label] = now + backoff;
      const lastUse = [...state.uses].reverse().find((use) => use.label === label);
      if (lastUse) lastUse.failed = true;
      const safeError = redactSecrets(error ?? "", tokens);
      if (safeError) {
        state.lastError = state.lastError ?? {};
        state.lastError[label] = safeError;
      }
      log(`failure on ${label}: cooldown ${Math.round(backoff / 1000)}s (streak ${failures})${safeError ? ` (${safeError})` : ""}`);
    }
    state.uses = prune(state.uses, now);
    saveState(state, now, env);
    const values = {
      reported: label,
      outcome,
      cooldown_until: String(ownValue(state.cooldowns, label, 0) ?? 0),
      retry_after_ms: String(backoff),
      failure_streak: String(ownValue(state.failureStreak, label, 0) ?? 0),
    };
    writeOutputs(values, env);
    return EXIT.OK;
  }, env);
}

export function cmdStatus(env = process.env) {
  const now = Date.now();
  const tokens = loadTokens(env);
  const configured = loadConfiguredAccounts(tokens, env);
  const state = loadState(tokens, configured, env, now);
  const ring = ringOrder(state.accounts);
  for (const account of ring) {
    const verdict = evaluate(account, state, now);
    const mine = state.uses.filter((use) => use.label === account.label);
    const failures = ownValue(state.failureStreak, account.label, 0) ?? 0;
    process.stdout.write(
      `${account.label.padEnd(16)} ${verdict.eligible ? "eligible" : verdict.reason.padEnd(10)} ` +
        `hour=${mine.filter((use) => use.at > now - HOUR).length}/${account.maxPerHour} ` +
        `day=${mine.filter((use) => use.at > now - DAY).length}/${account.maxPerDay} ` +
        `failures=${failures} token=${ownValue(tokens, account.label, "") ? "present" : "MISSING"}\n`,
    );
  }
  const budget = repositoryBudget(state, now);
  process.stdout.write(`repository_runs_last_day=${budget.used}/${budget.limit}\n`);
  process.stdout.write(`repository_budget=${budget.eligible ? "available" : "cooldown"}\n`);
  process.stdout.write(`cursor=${state.cursor ?? "none"}\n`);
  return EXIT.OK;
}

/** Operator escape hatch; tokens are untouched. Uses the same atomic write. */
export function cmdReset(env = process.env) {
  return withLock(() => {
    const now = Date.now();
    const tokens = loadTokens(env);
    const configured = loadConfiguredAccounts(tokens, env);
    const state = loadState(tokens, configured, env, now);
    state.cursor = null;
    state.uses = [];
    // Reset account-selection state only. The rolling repository Actions
    // budget survives reset to prevent account-pool budget multiplication.
    state.globalRuns = normalizeGlobalRuns(state.globalRuns, now);
    state.cooldowns = {};
    state.failureStreak = {};
    state.lastError = {};
    saveState(state, now, env);
    writeOutputs({ reset: "true", eligible: "true", dry_run: "false", ...repositoryCounts(state, now) }, env);
    return EXIT.OK;
  }, env);
}

export function main(argv = process.argv.slice(2), env = process.env) {
  const [command, ...args] = argv;
  try {
    if (command === "next") return cmdNext(env);
    if (command === "peek") return cmdPeek(env);
    if (command === "report") return cmdReport(args[0], args[1], args[2], env);
    if (command === "status") return cmdStatus(env);
    if (command === "reset") return cmdReset(env);
    throw new CliError("usage: gh-account-rotator.mjs next | peek | report <label> success|failure [error] | status | reset", EXIT.USAGE);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    log(redactSecrets(message));
    return error instanceof CliError ? error.exitCode : EXIT.ERROR;
  }
}

const invokedDirectly = process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url;
if (invokedDirectly) process.exitCode = main();
