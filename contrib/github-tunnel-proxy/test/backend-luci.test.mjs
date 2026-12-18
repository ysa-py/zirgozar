// SPDX-License-Identifier: AGPL-3.0-or-later
//
// End-to-end simulation of the GitHub Tunnel LuCI backend (luci.zirgozar).
//
// The real script is executed under sh against a temporary root that provides:
//   * a minimal jshn (JSON functions the rpcd script uses), backed by python3
//   * a stateful `uci` command
//   * an init-script stub that starts/stops a stand-in agent process
//   * stand-in agent and local round-robin helpers
//
// Nothing here reads or writes the host's configuration. The tests cover the
// chain the LuCI page depends on: method discovery (list), storing a token,
// seeing the account in the status reply, starting/stopping/switching the
// service, and the validation of control_url and the watchdog intervals.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, "..", "..", "..");
const BACKEND = join(ROOT, "package/zirgozar/files/luci.zirgozar");
const VIEW = join(ROOT, "package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar/github_tunnel.js");
const NAV = join(ROOT, "package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/navigation.js");
const UI = join(ROOT, "package/luci-app-zirgozar/root/www/luci-static/resources/zirgozar/ui.js");

const PEER_TOKEN = "unit-test-alpha-credential-0123456789";

/* ------------------------------------------------------------------ jshn shim */
const JSHN_PY = String.raw`
import json, os, sys

path = os.environ["JSHN_STATE"]
def load():
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {"stack": [{}], "pending": [], "input": None}
def save(state):
    with open(path, "w", encoding="utf-8") as f:
        json.dump(state, f)

cmd = sys.argv[1]
state = load()
if cmd == "init":
    state = {"stack": [{}], "pending": [], "input": None}
elif cmd == "load":
    try:
        state["input"] = json.loads(os.environ.get("JSHN_INPUT", ""))
    except Exception:
        sys.exit(1)
elif cmd == "get":
    data = state.get("input") or {}
    if not isinstance(data, dict):
        data = {}
    value = data.get(sys.argv[2], "")
    if isinstance(value, bool):
        value = "1" if value else "0"
    elif value is None:
        value = ""
    elif not isinstance(value, str):
        value = json.dumps(value)
    sys.stdout.write(value)
    save(state)
    sys.exit(0)
elif cmd in ("addstr", "addint", "addbool", "addobj"):
    key = sys.argv[2]
    frame = state["stack"][-1]
    if cmd == "addstr":
        frame[key] = sys.argv[3]
    elif cmd == "addint":
        try:
            frame[key] = int(sys.argv[3])
        except Exception:
            frame[key] = 0
    elif cmd == "addbool":
        frame[key] = sys.argv[3] in ("1", "true", "yes", "on")
    else:
        state["pending"].append(key)
        state["stack"].append({})
elif cmd == "close":
    if len(state["stack"]) > 1:
        child = state["stack"].pop()
        key = state["pending"].pop()
        state["stack"][-1][key] = child
elif cmd == "dump":
    sys.stdout.write(json.dumps(state["stack"][0], separators=(",", ":"), ensure_ascii=False) + "\n")
    state = {"stack": [{}], "pending": [], "input": None}
else:
    sys.exit(2)
save(state)
`;

const JSHN_SH = String.raw`#!/bin/sh
# Minimal jshn-compatible functions for the backend simulation (python3 backed).
json_init() { python3 "$JSHN_PY" init; }
json_load() { JSHN_INPUT="$1" python3 "$JSHN_PY" load; }
json_add_string() { python3 "$JSHN_PY" addstr "$1" "$2"; }
json_add_int() { python3 "$JSHN_PY" addint "$1" "$2"; }
json_add_boolean() { python3 "$JSHN_PY" addbool "$1" "$2"; }
json_add_object() { python3 "$JSHN_PY" addobj "$1"; }
json_close_object() { python3 "$JSHN_PY" close; }
json_dump() { python3 "$JSHN_PY" dump; }
json_escape() { printf '%s' "$1"; }
json_get_var() {
	local _jg_out
	_jg_out="$(python3 "$JSHN_PY" get "$2" 2>/dev/null)"
	eval "$1=\$_jg_out"
	return 0
}
`;

const UCI_SH = [
  "#!/bin/sh",
  "# Stateful uci stub: $RIG_UCI/<config>.<section>.<option> holds the value.",
  "q=0",
  '[ "${1:-}" = "-q" ] && { q=1; shift; }',
  'cmd="${1:-}"',
  "shift 2>/dev/null || true",
  'case "$cmd" in',
  "  get)",
  '    key="$1"',
  '    file="$RIG_UCI/$key"',
  '    if [ -r "$file" ]; then cat "$file"; else [ "$q" = 1 ] || echo "uci: Entry not found" >&2; exit 1; fi',
  "    ;;",
  "  set)",
  '    arg="$1"',
  '    key="${arg%%=*}"',
  '    value="${arg#*=}"',
  '    mkdir -p "$RIG_UCI" 2>/dev/null || true',
  "    printf '%s' \"$value\" > \"$RIG_UCI/$key\" || exit 1",
  "    ;;",
  "  commit) exit 0 ;;",
  "  *) exit 1 ;;",
  "esac",
  "",
].join("\n");


function backendRig() {
  const dir = mkdtempSync(join(tmpdir(), "gt-luci-backend-"));
  const bin = join(dir, "bin");
  const uciDir = join(dir, "uci");
  const libDir = join(dir, "lib", "zirgozar");
  const runDir = join(dir, "run");
  const tokens = join(dir, "tokens");
  const sessions = join(dir, "sessions");
  const initDir = join(dir, "init.d");
  for (const d of [bin, uciDir, libDir, runDir, tokens, sessions, initDir]) mkdirSync(d, { recursive: true });
  const uci = (key, value) => writeFileSync(join(uciDir, key), value);
  uci("zirgozar_gt_rotate.rotation.token_dir", tokens);
  uci("zirgozar_gt_rotate.rotation.session_dir", sessions);
  uci("zirgozar_gt_rotate.rotation.state_dir", runDir);
  uci("zirgozar_gt_rotate.rotation.agent_key", "");
  uci("zirgozar_gt_rotate.rotation.control_url", "http://192.168.1.10:3000");

  writeFileSync(join(dir, "jshn.py"), JSHN_PY);
  writeFileSync(join(dir, "jshn.sh"), JSHN_SH, { mode: 0o755 });
  writeFileSync(join(bin, "uci"), UCI_SH, { mode: 0o755 });
  writeFileSync(join(bin, "logger"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  // pgrep is the fallback gt_running uses when no pid file exists. In the rig
  // no helper runs unless its pid file says so; an inert pgrep keeps the test
  // independent of unrelated processes on the build host.
  writeFileSync(join(bin, "pgrep"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });

  const agent = join(libDir, "gt-rotate-agent.sh");
  writeFileSync(agent, `#!/bin/sh
case "\${1:-}" in
  status)
    cat "$RIG_RUN/status.txt" 2>/dev/null || {
      echo "control_url=http://192.168.1.10:3000"
      echo "lease_file=$RIG_RUN/lease"
      echo "active_link=none"
      echo "lease=none"
      echo "health=ok"
      echo "pending_reports=0"
      echo "last_mode=local"
      echo "last_result=no_lease"
      echo "last_error=control plane unreachable at http://192.168.1.10:3000; offline ring: no eligible token account"
      echo "last_age=7"
    }
    ;;
  request-switch) printf 'request-switch\\n' >> "$RIG_RUN/agent.log"; exit 0 ;;
  sleep) while :; do sleep 1; done ;;
  *) exit 0 ;;
esac
`, { mode: 0o755 });

  writeFileSync(join(libDir, "gt-rotate-local-rr.sh"), `#!/bin/sh
case "\${1:-}" in
  status)
    echo "accounts_file=$RIG_SESSIONS/accounts.list"
    echo "state_file=$RIG_SESSIONS/rotation.state"
    echo "accounts=2"
    echo "cursor=alpha"
    echo "uses_last_24h=1"
    echo "cooldowns=0"
    echo "ring alpha state=eligible retry=0 next=0 hour=1/8 day=1/60 cooldown=0 streak=0"
    echo "ring bravo state=gap retry=125 next=1700000125 hour=0/8 day=0/60 cooldown=0 streak=0"
    ;;
  reset) : > "$RIG_SESSIONS/rotation.state"; exit 0 ;;
  *) exit 0 ;;
esac
`, { mode: 0o755 });

  const init = join(initDir, "zirgozar-gt-rotate");
  writeFileSync(init, `#!/bin/sh
PIDFILE="$RIG_RUN/agent.pid"
AGENT="$RIG_AGENT"
alive() { [ -r "$PIDFILE" ] && [ -n "$(cat "$PIDFILE" 2>/dev/null)" ] && kill -0 "$(cat "$PIDFILE" 2>/dev/null)" 2>/dev/null; }
case "\${1:-}" in
  enable) exit 0 ;;
  start)
    if alive; then exit 0; fi
    sh "$AGENT" sleep >/dev/null 2>&1 &
    printf '%s\\n' "$!" > "$PIDFILE"
    exit 0
    ;;
  stop)
    if alive; then kill "$(cat "$PIDFILE" 2>/dev/null)" 2>/dev/null; fi
    rm -f "$PIDFILE"
    exit 0
    ;;
  restart) "$0" stop; "$0" start; exit 0 ;;
  *) exit 0 ;;
esac
`, { mode: 0o755 });

  // Rewritten copy of the real rpcd backend with the rig paths substituted.
  let src = readFileSync(BACKEND, "utf8");
  const substr = (pattern, replacement) => {
    const before = src;
    src = src.replace(pattern, replacement);
    assert.notEqual(src, before, `backend rewrite did not match ${pattern}`);
  };
  substr(/^ZGZ_LIB=\/usr\/libexec$/m, `ZGZ_LIB=${join(ROOT, "package/zirgozar/files")}`);
  substr(/^\.\s*\/usr\/share\/libubox\/jshn\.sh$/m, `. ${join(dir, "jshn.sh")}`);
  substr(/^GT_INIT=.*$/m, `GT_INIT=${init}`);
  substr(/^GT_ROTATE_DIR=.*$/m, `GT_ROTATE_DIR=${libDir}`);
  const backend = join(dir, "luci.zirgozar");
  writeFileSync(backend, src, { mode: 0o755 });

  const state = join(dir, "jshn.state.json");
  const env = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH}`,
    RIG_UCI: uciDir,
    RIG_RUN: runDir,
    RIG_SESSIONS: sessions,
    RIG_AGENT: agent,
    TMPDIR: dir,
    JSHN_PY: join(dir, "jshn.py"),
    JSHN_STATE: state,
    ZGZ_RUN: join(dir, "zgz-run"),
    ZGZ_ETC: join(dir, "zgz-etc"),
  };
  mkdirSync(join(dir, "zgz-run"), { recursive: true });
  mkdirSync(join(dir, "zgz-etc"), { recursive: true });

  const run = (method, args, stdin) => {
    const argv = [backend, "call", method];
    if (Array.isArray(args)) argv.push(...args);
    const result = spawnSync("sh", argv, { encoding: "utf8", env, input: stdin, timeout: 30_000 });
    let json = null;
    try { json = JSON.parse((result.stdout || "").trim()); } catch { json = null; }
    return { ...result, json };
  };
  const list = () => {
    const result = spawnSync("sh", [backend, "list"], { encoding: "utf8", env, timeout: 30_000 });
    let json = null;
    try { json = JSON.parse((result.stdout || "").trim()); } catch { json = null; }
    return { ...result, json };
  };
  const action = (payload) => run("gtrotate_action", null, JSON.stringify(payload));
  const stopAgent = () => {
    try {
      const pid = Number(readFileSync(join(runDir, "agent.pid"), "utf8").trim());
      if (pid > 0) process.kill(pid, "SIGKILL");
    } catch { /* already gone */ }
  };
  const cleanup = () => { stopAgent(); rmSync(dir, { recursive: true, force: true }); };
  return { dir, env, run, list, action, stopAgent, cleanup, tokens, sessions, runDir, uci };
}

function runWithoutRig(method, stdin) {
  // For static content checks no rig is needed.
  return { method, stdin };
}

/* ------------------------------------------------------------------ static contract */
test("luci backend: rpcd list declares every callable method, including gtrotate_action with the page's arguments", () => {
  const src = readFileSync(BACKEND, "utf8");
  assert.match(src, /^gt_wait_running\(\) \{/m, "the helper start/restart wait with must be defined");
  assert.match(src, /^gt_capture\(\) \{/m, "the bounded status helper must be defined");
  const callBlock = src.slice(src.indexOf("call)\n"), src.indexOf("\n\t\t;;", src.indexOf("call)\n")));
  const callMethods = [...callBlock.matchAll(/^\t{3}([a-z_]+)\)/gm)].map((m) => m[1]);
  assert.ok(callMethods.includes("gtrotate"), "gtrotate is dispatched");
  assert.ok(callMethods.includes("gtrotate_action"), "gtrotate_action is dispatched");
  const listBlock = src.slice(src.indexOf("\tlist)\n"), src.indexOf("\n\t\t;;", src.indexOf("\tlist)\n")));
  const declared = [...listBlock.matchAll(/^\t\tjson_add_object "([a-z_]+)"/gm)].map((m) => m[1]);
  for (const method of callMethods) {
    assert.ok(declared.includes(method), `call) dispatches ${method} but list) does not declare it; rpcd would reject every call`);
  }
  const actionBlock = listBlock.slice(listBlock.indexOf('json_add_object "gtrotate_action"'));
  const args = [...actionBlock.slice(0, actionBlock.indexOf("json_close_object")).matchAll(/json_add_string "([a-z_]+)"/g)].map((m) => m[1]);
  assert.deepEqual(args, ["action", "label", "token", "section", "option", "value"], "argument names must match the view's rpc.declare params");
  const view = readFileSync(VIEW, "utf8");
  assert.match(view, /params: \[ 'action', 'label', 'token', 'section', 'option', 'value' \]/);
  assert.match(view, /method: 'gtrotate'/);
  assert.match(view, /method: 'gtrotate_action'/);
});

test("luci ui: the GitHub Tunnel page is registered in the app router and sidebar, and its poller cannot outlive the page", () => {
  const nav = readFileSync(NAV, "utf8");
  const pages = /var pages = \[([^\]]+)\]/.exec(nav);
  assert.ok(pages, "navigation.js pages list found");
  assert.match(pages[1], /'github_tunnel'/, "the app router must know github_tunnel so it is opened inside the shared frame and its polls are cleared on leave");
  const ui = readFileSync(UI, "utf8");
  assert.match(ui, /\[ 'github_tunnel', '[a-z]+', 'GitHub Tunnel' \]/, "the app sidebar offers a direct link to GitHub Tunnel");
  const view = readFileSync(VIEW, "utf8");
  assert.match(view, /var livePoller = null;/, "poll handle is kept at module level");
  assert.match(view, /poll\.remove\(livePoller\)/, "a re-render removes its previous poller");
  assert.match(view, /if \(rootEl && rootEl\.isConnected\) seenConnected = true;/, "poller tracks whether its page has been in the document");
  assert.match(view, /if \(seenConnected && \(!rootEl \|\| !rootEl\.isConnected\)\)/, "poller stops once the page has left the document");
  assert.match(view, /if \(pollBusy\) return Promise\.resolve\(\);/, "polls never overlap");
  assert.match(view, /poll\.add\(tick, 10\)/, "the page polls at ten seconds");
  assert.match(view, /pollBusy = true;\s*\n\s*return refresh\(\)\.then\(function\(\) \{ pollBusy = false; \}, function\(\) \{ pollBusy = false; \}\);/);
});

/* ------------------------------------------------------------------ live backend */
test("luci backend end-to-end: token-add persists the account and the page sees it, then the service starts, switches, stops and removes it", () => {
  const rig = backendRig();
  try {
    // 1. Method discovery: exactly what rpcd asks for when it loads the plugin.
    const listed = rig.list();
    assert.equal(listed.status, 0, listed.stderr);
    assert.ok(listed.json, `list) must print JSON, got: ${listed.stdout} ${listed.stderr}`);
    assert.ok(listed.json.gtrotate, "list) declares gtrotate");
    assert.deepEqual(Object.keys(listed.json.gtrotate_action), ["action", "label", "token", "section", "option", "value"]);

    // 2. Nothing stored yet: the page's first status reply says so.
    const empty = rig.run("gtrotate");
    assert.equal(empty.status, 0, empty.stderr);
    assert.ok(empty.json && empty.json.ok !== false, `gtrotate must return JSON: ${empty.stdout} ${empty.stderr}`);
    assert.equal(empty.json.ok, undefined, "gtrotate is a plain status object, not an {ok} action reply");
    assert.equal(empty.json.has_tokens, false);
    assert.equal(empty.json.init_present, true);
    assert.equal(empty.json.agent_present, true);
    assert.equal(empty.json.local_rr_present, true);
    assert.equal(empty.json.running, false);
    assert.equal(empty.json.accounts && Object.keys(empty.json.accounts).length, 0);
    assert.equal(empty.json.last_mode, "local", "the agent's last claim mode is passed through");
    assert.equal(empty.json.last_result, "no_lease");
    assert.match(empty.json.last_error, /control plane unreachable/);
    assert.equal(empty.json.last_attempt_age, 7);
    assert.equal(empty.json.next_account, "bravo", "next in the ring comes from the ring state, not the empty cursor");

    // 3. A start before any token is refused with a precise reason.
    const early = rig.action({ action: "start" });
    assert.equal(early.status, 0);
    assert.equal(early.json.ok, false);
    assert.match(early.json.error, /no account token has been stored/);

    // 4. Store the token exactly like the page's "Store the token" button.
    const added = rig.action({ action: "token-add", label: "alpha", token: PEER_TOKEN });
    assert.equal(added.status, 0, added.stderr);
    assert.ok(added.json, `token-add must print JSON: ${added.stdout} ${added.stderr}`);
    assert.equal(added.json.ok, true, `token-add refused: ${JSON.stringify(added.json)}`);
    assert.equal(added.json.label, "alpha");
    assert.equal(added.json.started, true, "the first token starts the service when rotation is enabled");
    assert.ok(!(added.stdout + added.stderr).includes(PEER_TOKEN), "the token must never be echoed back");
    const stored = join(rig.tokens, "alpha");
    assert.ok(existsSync(stored), "the token file is created in token_dir");
    assert.equal(readFileSync(stored, "utf8"), PEER_TOKEN);
    assert.equal(statSync(stored).mode & 0o777, 0o600, "token file mode is 0600");
    assert.equal(existsSync(join(rig.tokens, ".alpha.tmp")), false);

    // 5. The status reply the page reloads after storing now lists the account.
    const after = rig.run("gtrotate");
    assert.equal(after.status, 0, after.stderr);
    assert.ok(after.json, `gtrotate must return JSON: ${after.stdout}`);
    assert.equal(after.json.has_tokens, true);
    assert.equal(after.json.running, true, "the started agent is seen through its pid file");
    assert.equal(after.json.accounts.alpha.ready, true);
    assert.equal(after.json.accounts.alpha.label, "alpha");
    assert.equal(typeof after.json.accounts.alpha.bytes, "number");
    const shown = JSON.stringify(after.json);
    assert.ok(!shown.includes(PEER_TOKEN), "the status reply never contains token material");
    assert.equal(after.json.ring && after.json.ring.alpha.state, "eligible", "ring telemetry passes through");
    assert.equal(after.json.ring.bravo.state, "gap");
    assert.equal(after.json.ring.bravo.retry_seconds, 125);

    // 6. Starting again is refused only for real reasons; stopping works; starting works again.
    const running = rig.action({ action: "start" });
    assert.equal(running.json && running.json.ok, true, JSON.stringify(running.json));
    const stopped = rig.action({ action: "stop" });
    assert.equal(stopped.json && stopped.json.ok, true, JSON.stringify(stopped.json));
    assert.equal(stopped.json.running, false, "stop reports the real running state");
    assert.equal(readFileSync(join(rig.dir, "uci", "zirgozar_gt_rotate.rotation.enabled"), "utf8"), "0");
    const again = rig.action({ action: "start" });
    assert.equal(again.json && again.json.ok, true, JSON.stringify(again.json));
    assert.equal(again.json.running, true);
    assert.equal(readFileSync(join(rig.dir, "uci", "zirgozar_gt_rotate.rotation.enabled"), "utf8"), "1");

    // 7. Fast switch reaches the agent.
    const switched = rig.action({ action: "switch" });
    assert.equal(switched.json && switched.json.ok, true, JSON.stringify(switched.json));
    assert.match(readFileSync(join(rig.runDir, "agent.log"), "utf8"), /request-switch/);

    // 8. Reset keeps the tokens.
    const reset = rig.action({ action: "reset" });
    assert.equal(reset.json && reset.json.ok, true);
    assert.ok(existsSync(stored), "reset must not touch tokens");

    // 9. Token removal: the service stops when the last token is gone.
    const removed = rig.action({ action: "token-remove", label: "alpha" });
    assert.equal(removed.json && removed.json.ok, true, JSON.stringify(removed.json));
    assert.equal(removed.json.removed, true);
    assert.equal(removed.json.stopped, true, "removing the last token stops the service");
    assert.equal(existsSync(stored), false);
    const gone = rig.run("gtrotate");
    assert.equal(gone.json.has_tokens, false);
    assert.equal(gone.json.running, false);
  } finally {
    rig.cleanup();
  }
});

test("luci backend end-to-end: token-add validation refuses bad labels and tokens without writing anything", () => {
  const rig = backendRig();
  try {
    const badLabel = rig.action({ action: "token-add", label: "bad label", token: PEER_TOKEN });
    assert.equal(badLabel.json && badLabel.json.ok, false);
    assert.match(badLabel.json.error, /label may only hold/);
    const badToken = rig.action({ action: "token-add", label: "alpha", token: "short" });
    assert.equal(badToken.json && badToken.json.ok, false);
    assert.match(badToken.json.error, /token length is not plausible/);
    const badChars = rig.action({ action: "token-add", label: "alpha", token: "unit-test token with spaces 0123456789" });
    assert.equal(badChars.json && badChars.json.ok, false);
    assert.match(badChars.json.error, /token contains unsupported characters|token length/);
    assert.deepEqual(rig.run("gtrotate").json.accounts, {});
    // A token pasted with surrounding whitespace/newlines is accepted and stored trimmed.
    const trimmed = rig.action({ action: "token-add", label: " alpha ", token: `  ${PEER_TOKEN}\n` });
    assert.equal(trimmed.json && trimmed.json.ok, true, JSON.stringify(trimmed.json));
    assert.equal(readFileSync(join(rig.tokens, "alpha"), "utf8"), PEER_TOKEN);
  } finally {
    rig.cleanup();
  }
});

test("luci backend end-to-end: control_url validation accepts real control-plane URLs and names the reason when it refuses", () => {
  const rig = backendRig();
  const key = "zirgozar_gt_rotate.rotation.control_url";
  const stored = () => readFileSync(join(rig.dir, "uci", key), "utf8");
  try {
    const good = [
      "http://192.168.1.10:3000",
      "https://control.example.com",
      "http://control.example.com:8080/api/rotation",
      "https://control.example.com/base/?x=1&y=2",
      "http://[2001:db8::1]:3000",
      "http://openwrt.lan:3000/",
    ];
    for (const url of good) {
      const r = rig.action({ action: "set", section: "rotation", option: "control_url", value: url });
      assert.equal(r.json && r.json.ok, true, `${url} must be accepted: ${JSON.stringify(r.json)}`);
      assert.equal(stored(), url);
    }
    // Pasted with surrounding blanks: accepted and stored trimmed.
    const padded = rig.action({ action: "set", section: "rotation", option: "control_url", value: `  ${good[0]}  ` });
    assert.equal(padded.json && padded.json.ok, true, JSON.stringify(padded.json));
    assert.equal(stored(), good[0]);
    // Empty means "no control plane; local fallback only" and is allowed.
    const cleared = rig.action({ action: "set", section: "rotation", option: "control_url", value: "" });
    assert.equal(cleared.json && cleared.json.ok, true, JSON.stringify(cleared.json));
    assert.equal(stored(), "");

    const bad = [
      "ftp://control.example.com",
      "not a url",
      "control.example.com:3000",
      "http://exa mple.com:3000",
      "http://user:pass@control.example.com:3000",
      "http://control.example.com:99999",
      "http://control.example.com:0",
      "http://[2001:db8::1",
      "http://",
    ];
    for (const url of bad) {
      const r = rig.action({ action: "set", section: "rotation", option: "control_url", value: url });
      assert.equal(r.json && r.json.ok, false, `${url} must be refused`);
      assert.match(r.json.error, /control_url must be an http/, r.json.error);
      assert.equal(stored(), "", `${url} must not overwrite the stored value`);
    }
  } finally {
    rig.cleanup();
  }
});

test("luci backend end-to-end: watchdog intervals are whole numbers satisfying interval_min <= interval <= interval_max", () => {
  const rig = backendRig();
  const get = (option) => readFileSync(join(rig.dir, "uci", `zirgozar_gt_rotate.watchdog.${option}`), "utf8");
  const set = (option, value) => rig.action({ action: "set", section: "watchdog", option, value });
  try {
    // Defaults are used when nothing is stored yet: 20 / 10 / 60.
    const valid = set("interval", "30");
    assert.equal(valid.json && valid.json.ok, true, JSON.stringify(valid.json));
    assert.equal(get("interval"), "30");

    const tooHigh = set("interval", "90");
    assert.equal(tooHigh.json && tooHigh.json.ok, false, "base above the stored max must be refused");
    assert.match(tooHigh.json.error, /interval_min <= interval <= interval_max/);
    assert.equal(get("interval"), "30", "a refused write leaves the stored value alone");

    const wider = set("interval_max", "120");
    assert.equal(wider.json && wider.json.ok, true, JSON.stringify(wider.json));
    const nowOk = set("interval", "90");
    assert.equal(nowOk.json && nowOk.json.ok, true, JSON.stringify(nowOk.json));
    assert.equal(get("interval"), "90");

    const minTooHigh = set("interval_min", "100");
    assert.equal(minTooHigh.json && minTooHigh.json.ok, false);
    assert.match(minTooHigh.json.error, /interval_min <= interval <= interval_max/);
    const minLower = set("interval_min", "15");
    assert.equal(minLower.json && minLower.json.ok, true, JSON.stringify(minLower.json));
    const belowMin = set("interval", "5");
    assert.equal(belowMin.json && belowMin.json.ok, false);
    assert.match(belowMin.json.error, /interval_min <= interval <= interval_max/);
    const maxBelowBase = set("interval_max", "60");
    assert.equal(maxBelowBase.json && maxBelowBase.json.ok, false);

    for (const value of ["abc", "", "-5", "1.5", " 20 ", "9999999999999999999999"]) {
      const r = set("interval", value);
      if (value.trim() === "20") {
        assert.equal(r.json && r.json.ok, true, "a padded whole number is trimmed and accepted");
        assert.equal(get("interval"), "20");
      } else {
        assert.equal(r.json && r.json.ok, false, `interval=${JSON.stringify(value)} must be refused`);
        assert.match(r.json.error, /whole number|too long/, r.json.error);
      }
    }

    const bool = set("adaptive", "1");
    assert.equal(bool.json && bool.json.ok, true);
    assert.equal(set("adaptive", "maybe").json && set("adaptive", "maybe").json.ok, false);
    const unknown = set("not_an_option", "1");
    assert.equal(unknown.json && unknown.json.ok, false);
    assert.match(unknown.json.error, /not an editable option/);
    const badSection = rig.action({ action: "set", section: "rotation", option: "nope", value: "1" });
    assert.equal(badSection.json && badSection.json.ok, false);
    assert.match(badSection.json.error, /not an editable option/);

    // Rotation numbers and paths keep their own bounds and messages.
    const badTtl = rig.action({ action: "set", section: "rotation", option: "lease_ttl", value: "5" });
    assert.equal(badTtl.json && badTtl.json.ok, false);
    assert.match(badTtl.json.error, /lease_ttl must be a whole number of seconds between 30 and 86400/);
    const badPort = rig.action({ action: "set", section: "rotation", option: "local_port", value: "70000" });
    assert.equal(badPort.json && badPort.json.ok, false);
    const badPath = rig.action({ action: "set", section: "rotation", option: "token_dir", value: "relative/path" });
    assert.equal(badPath.json && badPath.json.ok, false);
    assert.match(badPath.json.error, /absolute path/);
  } finally {
    rig.cleanup();
  }
});

test("luci backend end-to-end: malformed requests and unknown actions answer with JSON errors, never with an empty reply", () => {
  const rig = backendRig();
  try {
    const malformed = spawnSync("sh", [join(rig.dir, "luci.zirgozar"), "call", "gtrotate_action"], {
      encoding: "utf8", env: rig.env, input: "{not json", timeout: 30_000,
    });
    const parsed = JSON.parse((malformed.stdout || "").trim());
    assert.equal(parsed.ok, false);
    assert.match(parsed.error, /invalid request body/);
    const unknown = rig.action({ action: "does-not-exist" });
    assert.equal(unknown.json && unknown.json.ok, false);
    assert.match(unknown.json.error, /unknown action/);
    // Methods that rpcd knows but this test does not exercise still return JSON.
    const health = rig.run("health");
    assert.equal(health.status, 0, health.stderr);
  } finally {
    rig.cleanup();
  }
});

test("agent status: health is reported from the cached probe, stays cheap, and becomes unknown when stale", () => {
  const dir = mkdtempSync(join(tmpdir(), "gt-agent-status-"));
  const stateDir = join(dir, "run");
  const sessionDir = join(dir, "sessions");
  const tokenDir = join(dir, "tokens");
  for (const d of [stateDir, sessionDir, tokenDir]) mkdirSync(d, { recursive: true });
  const env = {
    ...process.env,
    GT_STATE_DIR: stateDir,
    GT_SESSION_DIR: sessionDir,
    GT_TOKEN_DIR: tokenDir,
    GT_LOCAL_FALLBACK: "0",
    GT_HEALTH_INTERVAL: "20",
    GT_HEALTH_CMD: "sh -c 'exit 1'",
  };
  const AGENT = join(ROOT, "contrib/github-tunnel-proxy/rotate/gt-rotate-agent.sh");
  const status = () => spawnSync("sh", [AGENT, "status"], { encoding: "utf8", env, timeout: 20_000 });
  try {
    // No cache yet: status must not run the failing health command (or it
    // would report "fail"); it reports unknown without blocking.
    const started = Date.now();
    const first = status();
    assert.equal(first.status, 0, first.stderr);
    assert.match(first.stdout, /^health=unknown$/m, first.stdout);
    assert.ok(Date.now() - started < 5000, "status must return without running the health command");

    const now = Math.floor(Date.now() / 1000);
    writeFileSync(join(stateDir, "health.state"), `ok ${now}\n`);
    assert.match(status().stdout, /^health=ok$/m);

    // Stale cache (older than 3 * health_interval + 15 s) is not reused.
    writeFileSync(join(stateDir, "health.state"), `ok ${now - 120}\n`);
    assert.match(status().stdout, /^health=unknown$/m);

    writeFileSync(join(stateDir, "health.state"), `fail ${now}\n`);
    assert.match(status().stdout, /^health=fail$/m);

    // The explicit probe mode still runs the health command and records it.
    // Bound the clock from both sides: the agent records its timestamp while it
    // runs, which may cross a second boundary before the assertion reads the
    // clock. Compare against before/after bounds instead of one Date.now() call.
    const probeBefore = Math.floor(Date.now() / 1000);
    const probed = spawnSync("sh", [AGENT, "status"], { encoding: "utf8", env: { ...env, GT_STATUS_PROBE: "1" }, timeout: 20_000 });
    const probeAfter = Math.floor(Date.now() / 1000);
    assert.equal(probed.status, 0, probed.stderr);
    assert.match(probed.stdout, /^health=fail$/m, probed.stdout);
    const recorded = readFileSync(join(stateDir, "health.state"), "utf8");
    const stamp = /^fail (\d+)$/m.exec(recorded);
    assert.ok(stamp, `health state must record a failure timestamp, got: ${JSON.stringify(recorded)}`);
    const recordedAt = Number(stamp[1]);
    assert.ok(recordedAt >= probeBefore, `recorded timestamp ${recordedAt} is older than the probe start ${probeBefore}`);
    assert.ok(recordedAt <= probeAfter, `recorded timestamp ${recordedAt} is newer than the probe end ${probeAfter}`);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("luci backend end-to-end: automatic provisioning queues a detached worker only when enabled and reports its status", async () => {
  const rig = backendRig();
  try {
    const stub = join(rig.dir, "lib/zirgozar/gt-provision.sh");
    writeFileSync(stub, "#!/bin/sh\nprintf '%s %s\\n' \"$1\" \"$2\" >> \"$RIG_RUN/provision.log\"\n", { mode: 0o755 });
    const log = join(rig.runDir, "provision.log");
    const waitFor = async (path) => {
      for (let i = 0; i < 50; i++) {
        if (existsSync(path)) return true;
        await new Promise((r) => setTimeout(r, 40));
      }
      return false;
    };

    // Disabled by default: storing a token must not queue anything.
    const off = rig.action({ action: "token-add", label: "alpha", token: PEER_TOKEN });
    assert.equal(off.json && off.json.ok, true, JSON.stringify(off.json));
    assert.equal(off.json.provision, "", "auto_provision is off by default");
    await new Promise((r) => setTimeout(r, 150));
    assert.equal(existsSync(log), false, "no worker may run while auto provisioning is disabled");

    // Enable it once, then a new token queues the detached worker.
    rig.uci("zirgozar_gt_rotate.rotation.auto_provision", "1");
    const on = rig.action({ action: "token-add", label: "beta", token: PEER_TOKEN });
    assert.equal(on.json && on.json.ok, true, JSON.stringify(on.json));
    assert.equal(on.json.provision, "queued");
    assert.ok(await waitFor(log), "the detached provisioning worker did not start");
    assert.match(readFileSync(log, "utf8"), /^worker beta$/m);
    assert.ok(existsSync(join(rig.runDir, "provision-beta.json")), "a queued provisioning state is written");
    const status = rig.run("gtrotate");
    assert.equal(status.json.accounts.beta.provision.status, "queued");
    assert.equal(status.json.auto_provision, true);
    assert.equal(status.json.provision_repo, "gh-tunnel");

    // A live lock refuses a duplicate job instead of stacking workers.
    writeFileSync(log, "");
    const lock = join(rig.runDir, "provision-beta.lock");
    mkdirSync(lock, { recursive: true });
    writeFileSync(join(lock, "pid"), String(process.pid));
    const busy = rig.action({ action: "provision", label: "beta" });
    assert.equal(busy.json && busy.json.ok, false);
    assert.match(busy.json.error, /already running/);
    const busyAdd = rig.action({ action: "token-add", label: "beta", token: PEER_TOKEN });
    assert.equal(busyAdd.json && busyAdd.json.ok, true);
    assert.equal(busyAdd.json.provision, "busy");
    assert.equal(readFileSync(log, "utf8"), "", "no second worker may be spawned while the lock is held");

    // Manual provisioning for an unknown account is refused with a precise reason.
    const missing = rig.action({ action: "provision", label: "nobody" });
    assert.equal(missing.json && missing.json.ok, false);
    assert.match(missing.json.error, /no account token/);
  } finally {
    rig.cleanup();
  }
});

test("luci backend end-to-end: oauth-start requires a configured client id and reports a precise error", () => {
  const rig = backendRig();
  try {
    const noClient = rig.action({ action: "oauth-start", label: "alpha" });
    assert.equal(noClient.json && noClient.json.ok, false);
    assert.match(noClient.json.error, /GitHub App client ID is not configured/);
    const set = rig.action({ action: "set", section: "rotation", option: "github_app_client_id", value: "Iv23appclientid" });
    assert.equal(set.json && set.json.ok, true, JSON.stringify(set.json));
    const bad = rig.action({ action: "set", section: "rotation", option: "github_app_client_id", value: "bad id" });
    assert.equal(bad.json && bad.json.ok, false);
    const badProvider = rig.action({ action: "set", section: "rotation", option: "oauth_provider", value: "oauth_app" });
    assert.equal(badProvider.json && badProvider.json.ok, false);
    // Legacy OAuth App remains selectable with its own client ID, never mixed.
    const legacySet = rig.action({ action: "set", section: "rotation", option: "oauth_provider", value: "legacy_oauth_app" });
    assert.equal(legacySet.json && legacySet.json.ok, true, JSON.stringify(legacySet.json));
    const legacyNoClient = rig.action({ action: "oauth-start", label: "alpha" });
    assert.equal(legacyNoClient.json && legacyNoClient.json.ok, false);
    assert.match(legacyNoClient.json.error, /legacy OAuth App client ID is not configured/);
    const legacyClient = rig.action({ action: "set", section: "rotation", option: "oauth_client_id", value: "Iv1.testclientid" });
    assert.equal(legacyClient.json && legacyClient.json.ok, true, JSON.stringify(legacyClient.json));
    const backToApp = rig.action({ action: "set", section: "rotation", option: "oauth_provider", value: "github_app_device_flow" });
    assert.equal(backToApp.json && backToApp.json.ok, true, JSON.stringify(backToApp.json));
    const badRepo = rig.action({ action: "set", section: "rotation", option: "provision_repo", value: "../escape" });
    assert.equal(badRepo.json && badRepo.json.ok, false);
    const start = rig.action({ action: "oauth-start", label: "alpha" });
    // The worker script is not installed in the rig by default.
    assert.equal(start.json && start.json.ok, false);
    assert.match(start.json.error, /provisioning worker is not installed/);
  } finally {
    rig.cleanup();
  }
});

test("gt-provision worker: runs the helper without argv credentials, writes precise failures and honours the lock", () => {
  const dir = mkdtempSync(join(tmpdir(), "gt-provision-worker-"));
  const bin = join(dir, "bin");
  const uciDir = join(dir, "uci");
  const stateDir = join(dir, "run");
  const provDir = join(dir, "provision-state");
  const tokenDir = join(dir, "tokens");
  for (const d of [bin, uciDir, stateDir, provDir, tokenDir]) mkdirSync(d, { recursive: true });
  writeFileSync(join(bin, "uci"), ["#!/bin/sh", "q=0", '[ "${1:-}" = "-q" ] && { q=1; shift; }', 'cmd="${1:-}"; shift 2>/dev/null || true', '[ "$cmd" = get ] || exit 1', 'f="$RIG_UCI/$1"', 'if [ -r "$f" ]; then cat "$f"; else exit 1; fi', ""].join("\n"), { mode: 0o755 });
  writeFileSync(join(bin, "logger"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  for (const [k, v] of Object.entries({
    "zirgozar_gt_rotate.rotation.state_dir": stateDir,
    "zirgozar_gt_rotate.rotation.provision_state_dir": provDir,
    "zirgozar_gt_rotate.rotation.token_dir": tokenDir,
    "zirgozar_gt_rotate.rotation.provision_repo": "gh-tunnel",
    "zirgozar_gt_rotate.rotation.provision_branch": "main",
    "zirgozar_gt_rotate.rotation.provision_enable_rotation": "1",
    "zirgozar_gt_rotate.rotation.provision_verify_run": "1",
    "zirgozar_gt_rotate.rotation.oauth_provider": "github_app_device_flow",
    "zirgozar_gt_rotate.rotation.github_app_client_id": "Iv23appclientid",
    "zirgozar_gt_rotate.rotation.oauth_client_id": "Iv1.testclientid",
  })) writeFileSync(join(uciDir, k), v);
  const TOKEN = "unit-test-alpha-credential-0123456789";
  writeFileSync(join(tokenDir, "alpha"), TOKEN, { mode: 0o600 });
  const fakeHelper = join(dir, "zgz-gt-provision");
  const calls = join(dir, "calls.log");
  writeFileSync(fakeHelper, `#!/bin/sh
printf '%s\\n' "$*" >> "${calls}"
out="$RIG_RUN"
prev=""
for arg in "$@"; do
  [ "$prev" = "-state-dir" ] && out="$arg"
  prev="$arg"
done
case "$1" in
  provision)
    printf '{"version":1,"label":"alpha","status":"ok","step":"done","login":"acct-alpha","repo":"acct-alpha/gh-tunnel","repo_url":"https://github.com/acct-alpha/gh-tunnel","updated_at":1}\\n' > "$out/provision-alpha.json"
    ;;
  device-start)
    printf '{"version":1,"label":"alpha","status":"pending","user_code":"ABCD-1234","verification_uri":"https://github.com/login/device","updated_at":1}\\n' > "$out/oauth-alpha.json"
    ;;
  device-poll)
    printf '%s\\n' "$?" >> "${calls}.poll"
    ;;
esac
exit 0
`, { mode: 0o755 });
  const WORKER = join(ROOT, "contrib/github-tunnel-proxy/rotate/gt-provision.sh");
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, RIG_UCI: uciDir, RIG_RUN: stateDir,
    GT_PROVISION_BIN: fakeHelper, GT_PROVISION_SRC: join(dir, "src") };
  const run = (args) => spawnSync("sh", [WORKER, ...args], { encoding: "utf8", env, timeout: 20_000 });
  try {
    const ok = run(["worker", "alpha"]);
    assert.equal(ok.status, 0, ok.stderr);
    const logged = readFileSync(calls, "utf8");
    assert.match(logged, /provision -label alpha -token-file /);
    assert.ok(logged.includes(`-state-dir ${provDir}`), "the helper must receive the persistent provision state dir, not /var/run");
    assert.ok(!logged.includes(TOKEN), "the token must never appear in helper argv");
    assert.ok(!ok.stdout.includes(TOKEN) && !ok.stderr.includes(TOKEN));
    const state = JSON.parse(readFileSync(join(provDir, "provision-alpha.json"), "utf8"));
    assert.equal(state.status, "ok");
    assert.equal(state.login, "acct-alpha");
    assert.equal(existsSync(join(stateDir, "provision-alpha.json")), false, "provision state must not be written to the runtime dir");
    assert.equal(existsSync(join(stateDir, "provision-alpha.lock")), false, "the lock is released");

    const dev = run(["device-worker", "alpha"]);
    assert.equal(dev.status, 0, dev.stderr);
    const path = join(provDir, "oauth-alpha.json");
    assert.equal(JSON.parse(readFileSync(path, "utf8")).status, "pending");
    assert.ok(readFileSync(calls, "utf8").includes("device-start -provider github_app_device_flow -label alpha -client-id Iv23appclientid"));
    assert.ok(existsSync(calls + ".poll"), "device-poll runs after device-start");

    // Missing helper gives an actionable state, not a silent success.
    writeFileSync(join(provDir, "provision-alpha.json"), "{}");
    const missing = spawnSync("sh", [WORKER, "worker", "alpha"], { encoding: "utf8",
      env: { ...env, GT_PROVISION_BIN: join(dir, "nope") }, timeout: 20_000 });
    assert.notEqual(missing.status, 0);
    const failed = JSON.parse(readFileSync(join(provDir, "provision-alpha.json"), "utf8"));
    assert.equal(failed.status, "failed");
    assert.equal(failed.error_code, "provision_helper_missing");

    // A live lock makes a duplicate worker exit without invoking the helper.
    writeFileSync(calls, "");
    mkdirSync(join(stateDir, "provision-alpha.lock"), { recursive: true });
    writeFileSync(join(stateDir, "provision-alpha.lock/pid"), String(process.pid));
    const locked = run(["worker", "alpha"]);
    assert.equal(locked.status, 0);
    assert.equal(readFileSync(calls, "utf8"), "");

    // A fresh lock without a pid is the mkdir->pid window and must be busy too.
    rmSync(join(stateDir, "provision-alpha.lock"), { recursive: true, force: true });
    mkdirSync(join(stateDir, "provision-alpha.lock"));
    const windowLock = run(["worker", "alpha"]);
    assert.equal(windowLock.status, 0);
    assert.equal(readFileSync(calls, "utf8"), "");
    rmSync(join(stateDir, "provision-alpha.lock"), { recursive: true, force: true });

    // resume re-queues a stale queued job from the persistent state dir
    // (use a new label with no lock and a queued state).
    writeFileSync(join(provDir, "provision-beta.json"), '{"version":1,"label":"beta","status":"queued"}\n');
    const resumed = run(["resume"]);
    assert.equal(resumed.status, 0, resumed.stderr);
    for (let i = 0; i < 50 && !/-label beta/.test(readFileSync(calls, "utf8")); i++) {
      spawnSync("sleep", ["0.04"]);
    }
    assert.match(readFileSync(calls, "utf8"), /provision -label beta/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("luci backend end-to-end: next_account follows the ring order, skips the cursor for anti-repeat and falls back to the soonest eligible", () => {
  const rig = backendRig();
  const stub = join(rig.dir, "lib/zirgozar/gt-rotate-local-rr.sh");
  const writeRings = (body) => writeFileSync(stub, `#!/bin/sh\ncase "\${1:-}" in\n  status)\n    echo "cursor=bravo"\n${body}    ;;\n  *) exit 0 ;;\nesac\n`, { mode: 0o755 });
  try {
    writeRings('    echo "ring alpha state=eligible retry=0 next=0 hour=0/8 day=0/60 cooldown=0 streak=0"\n    echo "ring bravo state=eligible retry=0 next=0 hour=0/8 day=0/60 cooldown=0 streak=0"\n    echo "ring charlie state=eligible retry=0 next=0 hour=0/8 day=0/60 cooldown=0 streak=0"\n');
    const first = rig.run("gtrotate");
    assert.equal(first.status, 0, first.stderr);
    assert.ok(first.json, `gtrotate must print JSON: ${first.stdout}`);
    assert.equal(first.json.cursor, "bravo");
    assert.equal(first.json.next_account, "charlie", "after cursor bravo the next eligible account is charlie, not bravo itself");

    writeRings('    echo "ring alpha state=hourly_cap retry=500 next=0 hour=8/8 day=10/60 cooldown=0 streak=0"\n    echo "ring bravo state=eligible retry=0 next=0 hour=0/8 day=0/60 cooldown=0 streak=0"\n    echo "ring charlie state=gap retry=60 next=0 hour=1/8 day=1/60 cooldown=0 streak=0"\n');
    const second = rig.run("gtrotate");
    assert.equal(second.status, 0, second.stderr);
    assert.equal(second.json.next_account, "charlie", "the cursor bravo is skipped for anti-repeat and charlie becomes available soonest");
    assert.equal(second.json.ring.charlie.state, "gap");
    assert.equal(second.json.ring.alpha.state, "hourly_cap");

    writeRings('    echo "ring shm37944 state=eligible retry=0 next=0 hour=0/8 day=0/60 cooldown=0 streak=0"\n');
    const single = rig.run("gtrotate");
    assert.equal(single.status, 0, single.stderr);
    assert.equal(single.json.next_account, "shm37944", "a one-account ring may repeat the cursor account");
  } finally {
    rig.cleanup();
  }
});
