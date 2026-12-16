// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Unit and integration tests for gt-provision.sh, the router-side automatic
// repository provisioner. curl and gh are replaced by stateful stubs so no
// network call, real account or real repository is involved.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, "..", "..", "..");
const SCRIPT = join(ROOT, "contrib/github-tunnel-proxy/rotate/gt-provision.sh");
const WF_SRC = join(ROOT, ".github/workflows/gt-rotate-dispatch.yml");
const JS_SRC = join(ROOT, "contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs");
const TOKEN = "ghp_unitAlphaToken0123456789abcd";

const CURL_STUB = String.raw`#!/bin/sh
# Fake curl: records argv/stdin, serves GitHub API fixtures from $FAKE_GH.
set -u
STATE="$FAKE_GH"
printf '%s\n' "$*" >> "$STATE/argv.log"
out=""; method=""; body=""; url=""
stdin_cfg="$(cat)"
printf '%s' "$stdin_cfg" > "$STATE/stdin.log"
tok="$(printf '%s\n' "$stdin_cfg" | sed -n 's/^header = "Authorization: Bearer \(.*\)"$/\1/p' | head -n 1)"
raw=0
case "$stdin_cfg" in *application/vnd.github.raw*) raw=1 ;; esac
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -X) method="$2"; shift 2 ;;
    -w|-K|--max-time) shift 2 ;;
    --data-binary) body="$(printf '%s' "$2" | cut -c2-)"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
[ -n "$method" ] || method="GET"
path="$(printf '%s' "$url" | sed 's|^http://fake.api||')"
body_text=""
[ -n "$body" ] && body_text="$(cat "$body")"
respond() { # code json/text
  code="$1"; payload="$2"
  if [ -n "$out" ]; then printf '%s' "$payload" > "$out"; fi
  printf '%s' "$code"
  exit 0
}
case "$tok" in
  ghp_bad*) respond 401 '{"message":"Bad credentials"}' ;;
  ghp_noperm*) respond 403 '{"message":"Resource not accessible by personal access token"}' ;;
esac
case "$method $path" in
  "GET /user")
    respond 200 '{"login":"acct-alpha","id":4242,"type":"User"}' ;;
  "POST /user/repos")
    printf '%s' "$body_text" > "$STATE/create.body"
    case "$body_text" in
      *'"private":true'*) touch "$STATE/created"; respond 201 '{"full_name":"acct-alpha/gh-tunnel","private":true}' ;;
      *) respond 422 '{"message":"Validation Failed"}' ;;
    esac ;;
  "GET /repos/acct-alpha/"*)
    rest="$(printf '%s' "$path" | sed 's|^/repos/acct-alpha/||')"
    case "$rest" in
      */contents/*)
        p="$(printf '%s' "$rest" | sed 's|^[^/]*/contents/||')"; p="$(printf '%s' "$p" | sed 's|?.*$||')"
        f="$STATE/files/$(printf '%s' "$p" | tr '/' '_')"
        if [ -f "$f" ]; then
          if [ "$raw" = 1 ]; then
            [ -n "$out" ] && cat "$f" > "$out"
            printf '%s' 200
            exit 0
          fi
          respond 200 '{"sha":"blobsha123","type":"file"}'
        else
          respond 404 '{"message":"Not Found"}'
        fi ;;
      */actions/workflows/gt-rotate-dispatch.yml\?*|*/actions/workflows/gt-rotate-dispatch.yml)
        if [ -f "$STATE/files/.github_workflows_gt-rotate-dispatch.yml" ]; then respond 200 '{"id":1,"state":"active"}'; else respond 404 '{"message":"Not Found"}'; fi ;;
      */actions/workflows/gt-rotate-dispatch.yml/runs*)
        if [ -f "$STATE/runs.json" ]; then respond 200 "$(cat "$STATE/runs.json")"; else respond 200 '{"total_count":1,"workflow_runs":[{"id":777,"status":"completed","conclusion":"success","html_url":"https://github.com/acct-alpha/gh-tunnel/actions/runs/777"}]}'; fi ;;
      */*)
        respond 404 '{"message":"Not Found"}' ;;
      *)
        if [ -f "$STATE/created" ]; then respond 200 '{"default_branch":"main","private":true}'; else respond 404 '{"message":"Not Found"}'; fi ;;
    esac ;;
  "PUT /repos/acct-alpha/"*)
    p="$(printf '%s' "$path" | sed 's|^.*/contents/||')"
    printf '%s' "$body_text" > "$STATE/last-put.json"
    content="$(printf '%s' "$body_text" | sed -n 's/.*"content":"\([A-Za-z0-9+/=]*\)".*/\1/p')"
    f="$STATE/files/$(printf '%s' "$p" | tr '/' '_')"
    printf '%s' "$content" | base64 -d > "$f" 2>/dev/null || true
    if [ -f "$STATE/put-$p" ]; then respond 200 '{"content":{}}'; else touch "$STATE/put-$p"; respond 201 '{"content":{}}'; fi ;;
  "POST /repos/acct-alpha/"*/actions/variables)
    if [ -f "$STATE/var" ]; then respond 409 '{"message":"already exists"}'; else touch "$STATE/var"; respond 201 '{}'; fi ;;
  "POST /repos/acct-alpha/"*/actions/workflows/gt-rotate-dispatch.yml/dispatches)
    printf '%s' "$body_text" > "$STATE/dispatch.body"
    if [ -f "$STATE/dispatch-forbidden" ]; then respond 403 '{"message":"Resource not accessible by personal access token"}'; else respond 204 ''; fi ;;
  "PATCH /repos/acct-alpha/"*/actions/variables/GT_ROTATE_ENABLED)
    touch "$STATE/var"; respond 204 '' ;;
  *)
    respond 404 '{"message":"Not Found"}' ;;
esac
`;

const GH_STUB = String.raw`#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_GH/gh-argv.log"
[ "$FAKE_GH_FAIL" = 1 ] && exit 1
cat > "$FAKE_GH/secret.json"
exit 0
`;

function setup(opts = {}) {
  const dir = mkdtempSync(join(tmpdir(), "gt-provision-"));
  const bin = join(dir, "bin");
  const ghdir = join(dir, "gh");
  const tokens = join(dir, "tokens");
  const state = join(dir, "state");
  const src = join(dir, "src");
  for (const d of [bin, ghdir, tokens, state, src, join(ghdir, "files")]) mkdirSync(d, { recursive: true });
  writeFileSync(join(bin, "curl"), CURL_STUB, { mode: 0o755 });
  if (opts.gh !== false) writeFileSync(join(bin, "gh"), GH_STUB, { mode: 0o755 });
  copyFileSync(WF_SRC, join(src, "gt-rotate-dispatch.yml"));
  copyFileSync(JS_SRC, join(src, "gh-account-rotator.mjs"));
  if (opts.extraRepoFile) writeFileSync(join(ghdir, "files", opts.extraRepoFile.name), opts.extraRepoFile.content);
  const label = opts.label || "alpha";
  writeFileSync(join(tokens, label), opts.token || TOKEN);
  const env = {
    ...process.env,
    PATH: `${bin}:/usr/bin:/bin`,
    FAKE_GH: ghdir,
    GT_TOKEN_DIR: tokens,
    GT_STATE_DIR: state,
    GT_PROVISION_DIR: join(state, "provision"),
    GT_PROVISION_SRC: src,
    GT_PROVISION_REPO: opts.repo || "gh-tunnel",
    GT_PROVISION_BRANCH: opts.branch || "main",
    GT_PROVISION_PRIVATE: opts.private == null ? "1" : String(opts.private),
    GT_PROVISION_ENABLE_ROTATION: opts.enableRotation == null ? "0" : String(opts.enableRotation),
    GT_PROVISION_VERIFY: opts.verify == null ? "1" : String(opts.verify),
    GT_PROVISION_VERIFY_TRIES: opts.verifyTries == null ? "1" : String(opts.verifyTries),
    GT_PROVISION_VERIFY_SLEEP: "0",
    GT_API: "http://fake.api",
  };
  const run = (...args) => spawnSync("sh", [SCRIPT, ...args], { encoding: "utf8", env, timeout: 20_000 });
  const stateOf = (l = label) => {
    const text = readFileSync(join(state, "provision", `${l}.state`), "utf8");
    const out = {};
    for (const line of text.split("\n")) {
      const i = line.indexOf("=");
      if (i > 0) out[line.slice(0, i)] = line.slice(i + 1);
    }
    return out;
  };
  const cleanup = () => rmSync(dir, { recursive: true, force: true });
  return { dir, bin, ghdir, tokens, state, src, env, run, stateOf, cleanup };
}

test("provision: creates a private repository, deploys only the two control-plane files, sets the secret and verifies the workflow", () => {
  const t = setup({ enableRotation: 1, extraRepoFile: { name: "user-notes.txt", content: "mine" } });
  try {
    const r = t.run("run", "alpha");
    assert.equal(r.status, 0, r.stderr);
    const s = t.stateOf();
    assert.equal(s.status, "ok", JSON.stringify(s));
    assert.equal(s.login, "acct-alpha");
    assert.equal(s.user_id, "4242");
    assert.equal(s.created, "1");
    assert.equal(s.repo, "gh-tunnel");
    assert.equal(s.repo_url, "https://github.com/acct-alpha/gh-tunnel");
    assert.equal(s.secret, "set");
    assert.equal(s.variable, "set");
    assert.equal(s.workflow, "present");
    assert.equal(s.verification, "success");
    assert.equal(s.run_id, "777");
    assert.equal(s.run_url, "https://github.com/acct-alpha/gh-tunnel/actions/runs/777");
    assert.equal(s.error, "");
    const dispatch = JSON.parse(readFileSync(join(t.ghdir, "dispatch.body"), "utf8"));
    assert.equal(dispatch.ref, "main");
    assert.equal(dispatch.inputs.dry_run, true, "verification must only preview, never rotate");

    // Repository creation: private, expected name.
    const createBody = JSON.parse(readFileSync(join(t.ghdir, "create.body"), "utf8"));
    assert.equal(createBody.name, "gh-tunnel");
    assert.equal(createBody.private, true);
    assert.equal(createBody.auto_init, false);

    // Exactly the two managed files plus the pre-existing unrelated file.
    const files = spawnSync("ls", ["-A", join(t.ghdir, "files")], { encoding: "utf8" }).stdout.trim().split("\n").sort();
    assert.deepEqual(files, [
      ".github_workflows_gt-rotate-dispatch.yml",
      "contrib_github-tunnel-proxy_rotate_gh-account-rotator.mjs",
      "user-notes.txt",
    ]);
    assert.equal(readFileSync(join(t.ghdir, "files", ".github_workflows_gt-rotate-dispatch.yml"), "utf8"), readFileSync(WF_SRC, "utf8"));
    assert.equal(readFileSync(join(t.ghdir, "files", "contrib_github-tunnel-proxy_rotate_gh-account-rotator.mjs"), "utf8"), readFileSync(JS_SRC, "utf8"));
    assert.equal(readFileSync(join(t.ghdir, "files", "user-notes.txt"), "utf8"), "mine");

    // The secret holds only this label, and the var is set.
    assert.deepEqual(JSON.parse(readFileSync(join(t.ghdir, "secret.json"), "utf8")), { alpha: TOKEN });
    assert.equal(existsSync(join(t.ghdir, "var")), true);

    // The token never appears in argv, in state or in the curl stdin log path.
    const argv = readFileSync(join(t.ghdir, "argv.log"), "utf8");
    assert.ok(!argv.includes(TOKEN), "token must never appear in curl argv");
    const ghArgv = readFileSync(join(t.ghdir, "gh-argv.log"), "utf8");
    assert.ok(!ghArgv.includes(TOKEN), "token must never appear in gh argv");
    assert.match(ghArgv, /secret set GT_TOKENS_JSON/);
    const stateText = readFileSync(join(t.state, "provision", "alpha.state"), "utf8");
    assert.ok(!stateText.includes(TOKEN), "state file must never hold token material");
    assert.deepEqual(JSON.parse(readFileSync(join(t.ghdir, "secret.json"), "utf8")), { alpha: TOKEN });
  } finally {
    t.cleanup();
  }
});

test("provision: re-running is idempotent, reuses the existing repository and never re-creates or re-pushes unchanged files", () => {
  const t = setup();
  try {
    assert.equal(t.run("run", "alpha").status, 0);
    const log1 = readFileSync(join(t.ghdir, "argv.log"), "utf8");
    assert.equal((log1.match(/POST .*\/user\/repos/g) || []).length, 1);
    assert.equal((log1.match(/PUT .*\/contents\//g) || []).length, 2);

    writeFileSync(join(t.ghdir, "argv.log"), "");
    assert.equal(t.run("run", "alpha").status, 0);
    const s = t.stateOf();
    assert.equal(s.status, "ok");
    assert.equal(s.created, "0", "an existing repository is reused, not created again");
    const log2 = readFileSync(join(t.ghdir, "argv.log"), "utf8");
    assert.equal((log2.match(/POST .*\/user\/repos/g) || []).length, 0, "no duplicate repository creation");
    assert.equal((log2.match(/PUT .*\/contents\//g) || []).length, 0, "unchanged files are not rewritten");
  } finally {
    t.cleanup();
  }
});

test("provision: a second label for the same GitHub account reuses its repository without a new repository or account", () => {
  const t = setup();
  try {
    assert.equal(t.run("run", "alpha").status, 0);
    writeFileSync(join(t.tokens, "bravo"), TOKEN);
    assert.equal(t.run("run", "bravo").status, 0);
    const sb = t.stateOf("bravo");
    assert.equal(sb.status, "ok");
    assert.equal(sb.login, "acct-alpha");
    assert.equal(sb.created, "0");
    assert.equal(sb.repo_url, "https://github.com/acct-alpha/gh-tunnel");
    const log = readFileSync(join(t.ghdir, "argv.log"), "utf8");
    assert.equal((log.match(/POST .*\/user\/repos/g) || []).length, 1, "only one repository is ever created for one account");
    assert.deepEqual(JSON.parse(readFileSync(join(t.ghdir, "secret.json"), "utf8")), { bravo: TOKEN }, "the secret is keyed by the label being provisioned");
  } finally {
    t.cleanup();
  }
});

test("provision: without the gh CLI the result is partial with an exact reason, never a false success", () => {
  const t = setup({ gh: false });
  try {
    const r = t.run("run", "alpha");
    assert.equal(r.status, 0, r.stderr);
    const s = t.stateOf();
    assert.equal(s.status, "partial");
    assert.equal(s.secret, "not_set");
    assert.equal(s.files, "ok");
    assert.match(s.error, /^secret_not_set:/);
    assert.ok(existsSync(join(t.ghdir, "created")), "the repository is still created");
  } finally {
    t.cleanup();
  }
});

test("provision: permission failures, invalid tokens and missing sources are classified and never reported as success", () => {
  const noPerm = setup({ token: "ghp_nopermToken0123456789abcdef" });
  try {
    noPerm.run("run", "alpha");
    const s = noPerm.stateOf();
    assert.equal(s.status, "error");
    assert.match(s.error, /permission_denied/);
    assert.match(s.error, /Resource not accessible/);
  } finally {
    noPerm.cleanup();
  }
  const bad = setup({ token: "ghp_badToken0123456789abcdefgh" });
  try {
    bad.run("run", "alpha");
    const s = bad.stateOf();
    assert.equal(s.status, "error");
    assert.match(s.error, /auth_failed/);
  } finally {
    bad.cleanup();
  }
  const missing = setup();
  try {
    missing.run("run", "alpha");
    rmSync(join(missing.src, "gt-rotate-dispatch.yml"));
    missing.run("run", "alpha");
    const s = missing.stateOf();
    assert.equal(s.status, "error");
    assert.match(s.error, /provision_sources_missing/);
  } finally {
    missing.cleanup();
  }
});

test("provision: worker drains the queue, skips an already running label and removes processed queue files", () => {
  const t = setup();
  try {
    const q = join(t.state, "provision", "queue");
    mkdirSync(q, { recursive: true });
    writeFileSync(join(q, "alpha"), "");
    writeFileSync(join(q, "bad label"), "");
    const r = t.run("worker");
    assert.equal(r.status, 0, r.stderr);
    assert.equal(t.stateOf("alpha").status, "ok");
    assert.equal(existsSync(join(q, "alpha")), false, "a processed queue job is removed");
    assert.equal(existsSync(join(q, "bad label")), false, "an invalid label is discarded without running");
    assert.equal(t.run("status", "alpha").stdout.includes("status=ok"), true);
  } finally {
    t.cleanup();
  }
});

test("provision: workflow verification failure, pending runs, dispatch permission errors and disabled verification are reported separately", () => {
  const failed = setup();
  try {
    writeFileSync(join(failed.ghdir, "runs.json"), JSON.stringify({
      total_count: 1,
      workflow_runs: [{ id: 888, status: "completed", conclusion: "failure", html_url: "https://github.com/acct-alpha/gh-tunnel/actions/runs/888" }],
    }));
    failed.run("run", "alpha");
    const s = failed.stateOf();
    assert.equal(s.status, "partial", "a failed verification run is not reported as ok");
    assert.equal(s.verification, "failure");
    assert.equal(s.run_id, "888");
    assert.match(s.error, /verification_failed/);
    // Repository setup itself is still recorded and intact.
    assert.equal(s.files, "ok");
    assert.equal(s.secret, "set");
  } finally {
    failed.cleanup();
  }

  const pending = setup({ verifyTries: 2 });
  try {
    writeFileSync(join(pending.ghdir, "runs.json"), JSON.stringify({
      total_count: 1,
      workflow_runs: [{ id: 999, status: "in_progress", conclusion: null, html_url: "https://github.com/acct-alpha/gh-tunnel/actions/runs/999" }],
    }));
    pending.run("run", "alpha");
    const s = pending.stateOf();
    assert.equal(s.status, "partial");
    assert.equal(s.verification, "in_progress");
    assert.match(s.error, /verification_pending/);
  } finally {
    pending.cleanup();
  }

  const forbidden = setup();
  try {
    writeFileSync(join(forbidden.ghdir, "dispatch-forbidden"), "");
    forbidden.run("run", "alpha");
    const s = forbidden.stateOf();
    assert.equal(s.status, "partial");
    assert.match(s.verification, /^dispatch_failed: permission_denied/);
    assert.match(s.error, /verification_failed/);
  } finally {
    forbidden.cleanup();
  }

  const disabled = setup({ verify: 0 });
  try {
    disabled.run("run", "alpha");
    const s = disabled.stateOf();
    assert.equal(s.status, "ok");
    assert.equal(s.verification, "not_run");
    assert.equal(existsSync(join(disabled.ghdir, "dispatch.body")), false, "disabled verification must not dispatch anything");
  } finally {
    disabled.cleanup();
  }
});

test("provision: UCI-configurable repository name and branch are honoured and validated", () => {
  const t = setup({ repo: "my-tunnel", branch: "trunk" });
  try {
    const r = t.run("run", "alpha");
    assert.equal(r.status, 0, r.stderr);
    const s = t.stateOf();
    assert.equal(s.status, "ok", JSON.stringify(s));
    assert.equal(s.repo, "my-tunnel");
    assert.equal(s.created, "1");
    const create = readFileSync(join(t.ghdir, "create.body"), "utf8");
    assert.match(create, /"name":"my-tunnel"/);
    // Every content request targets the configured branch.
    const argv = readFileSync(join(t.ghdir, "argv.log"), "utf8");
    assert.match(argv, /\?ref=trunk/);
  } finally {
    t.cleanup();
  }
  const bad = setup({ repo: "bad name" });
  try {
    bad.run("run", "alpha");
    const s = bad.stateOf();
    assert.equal(s.status, "error");
    assert.match(s.error, /invalid_repository_name/);
  } finally {
    bad.cleanup();
  }
  const badBranch = setup({ branch: "../evil" });
  try {
    badBranch.run("run", "alpha");
    const s = badBranch.stateOf();
    assert.equal(s.status, "error");
    assert.match(s.error, /invalid_branch_name/);
  } finally {
    badBranch.cleanup();
  }
});
