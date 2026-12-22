import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repositoryRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');

function workflowFiles(directory) {
  if (!fs.existsSync(directory)) return [];
  return fs.readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
    const fullPath = path.join(directory, entry.name);
    if (entry.isDirectory()) return workflowFiles(fullPath);
    return /\.ya?ml$/i.test(entry.name) ? [fullPath] : [];
  });
}

test('GitHub-hosted workflow files cannot start the persistent Tunnel runner', () => {
  const directories = [
    path.join(repositoryRoot, '.github', 'workflows'),
    path.join(repositoryRoot, 'contrib', 'github-tunnel-proxy', '.github', 'workflows'),
  ];
  const forbidden = [
    /\bnode\s+(?:\.\/)?agent\/gt-agent\.mjs\b/i,
    /\bKEEP_ALIVE_MINUTES\b/i,
    /\bcloudflared\s+tunnel\s+--url\b/i,
  ];
  const files = directories.flatMap(workflowFiles);
  assert.ok(files.length > 0, 'expected repository CI workflows to be present');
  const newline = String.fromCharCode(10);
  for (const file of files) {
    const source = fs.readFileSync(file, 'utf8');
    // YAML comments are archival documentation, not executable workflow steps.
    // Scan the executable portion while separately enforcing preservation of
    // the exact user-requested 5/35-minute values in a comment-only block.
    // YAML comments are archival documentation, not executable workflow steps.
    // Scan executable lines while explicitly requiring the original requested
    // values to remain in a comment-only block.
    const executable = source
      .split(newline)
      .filter((line) => !line.trimStart().startsWith('#'))
      .join(newline);
    for (const pattern of forbidden) {
      assert.doesNotMatch(executable, pattern, `${path.relative(repositoryRoot, file)} contains a prohibited active long-lived tunnel launch pattern`);
    }
  }

  const dispatchPath = path.join(repositoryRoot, '.github', 'workflows', 'gt-rotate-dispatch.yml');
  const dispatch = fs.readFileSync(dispatchPath, 'utf8');
  const preservedMarker = '# BEGIN PRESERVED USER-SUPPLIED github-tunnel-v2 WORKFLOW (REFERENCE ONLY; NOT EXECUTED)';
  const preservedAt = dispatch.indexOf(preservedMarker);
  assert.notEqual(preservedAt, -1, 'user-supplied workflow must remain preserved as a reference block');
  const preserved = dispatch.slice(preservedAt);
  assert.ok(preserved.includes("#     timeout-minutes: 5"), 'original job timeout must remain exactly 5');
  assert.ok(preserved.includes("#           KEEP_ALIVE_MINUTES: '35'"), 'original internal lifetime must remain exactly 35');
  assert.ok(preserved.includes('#         run: node agent/gt-agent.mjs'), 'original agent command must remain preserved');
  assert.ok(preserved.includes('# END PRESERVED USER-SUPPLIED github-tunnel-v2 WORKFLOW'));
  assert.ok(
    preserved.split(newline).every((line) => !line.trim() || line.trimStart().startsWith('#')),
    'preserved legacy workflow block must remain comments only',
  );
  assert.equal(
    fs.existsSync(path.join(repositoryRoot, 'contrib', 'github-tunnel-proxy', '.github', 'workflows', 'vip-tunnel-v2.yml')),
    false,
    'the long-lived GitHub-hosted tunnel workflow must remain removed',
  );
});

test('the retained Tunnel CI workflow pins Node 24-compatible Actions to reviewed full commit SHAs', () => {
  const workflow = fs.readFileSync(
    path.join(repositoryRoot, '.github', 'workflows', 'test-github-tunnel-runner.yml'),
    'utf8',
  );
  const uses = [...workflow.matchAll(/^\s*(?:-\s*)?uses:\s*([^\s#]+)/gm)].map((match) => match[1]);
  assert.ok(uses.length >= 2, 'expected checkout and setup-node actions');
  for (const reference of uses) {
    assert.match(reference, /^[^@]+@[a-f0-9]{40}$/i, `Action is not pinned to a full SHA: ${reference}`);
  }
  assert.deepEqual(uses.sort(), [
    'actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1',
    'actions/setup-node@8fccf151e3ba8038c300f83b40c8fd1e94f9c5ce',
  ].sort(), 'reviewed Node 24 Action revisions changed; re-audit their action.yml runtime before updating');
});

test('the policy decision remains documented and fail-closed', () => {
  const policyPath = path.join(repositoryRoot, 'docs', 'POLICY_RISK.md');
  assert.ok(fs.existsSync(policyPath), 'policy risk review is required');
  const policy = fs.readFileSync(policyPath, 'utf8');
  assert.match(policy, /BLOCKED for a GitHub-hosted persistent tunnel runtime/i);
  assert.match(policy, /github-terms-for-additional-products-and-features/);
  const safety = fs.readFileSync(path.join(repositoryRoot, 'docs', 'SAFETY.md'), 'utf8');
  assert.match(safety, /## English/);
  assert.match(safety, /## فارسی/);
  assert.match(safety, /https:\/\/www\.accessnow\.org\/help\//);
  assert.match(safety, /https:\/\/www\.frontlinedefenders\.org\/en\/programme\/digital-protection/);
  assert.match(safety, /physical access|دسترسی فیزیکی/i);
  assert.match(safety, /traffic patterns|الگوهای ترافیک/i);
});

test('Gitleaks tree-scan allowlist is limited to reviewed public keys and synthetic fixtures', () => {
  const ignores = fs.readFileSync(path.join(repositoryRoot, '.gitleaksignore'), 'utf8').split(/\r?\n/);
  const expected = [
    'contrib/github-tunnel-proxy/agent/exits.mjs:generic-api-key:46',
    'contrib/github-tunnel-proxy/agent/exits.mjs:generic-api-key:47',
    'contrib/github-tunnel-proxy/agent/exits.mjs:generic-api-key:48',
    'test/test-config.sh:generic-api-key:229',
    'test/test-config.sh:generic-api-key:245',
    'test/test-config.sh:generic-api-key:490',
    'test/test-config.sh:generic-api-key:517',
    'test/test-config.sh:generic-api-key:921',
  ];
  for (const fingerprint of expected) assert.ok(ignores.includes(fingerprint), `missing exact reviewed finding: ${fingerprint}`);
});

test('security workflow scans both commit history and the checked-out merge result', () => {
  const workflow = fs.readFileSync(path.join(repositoryRoot, '.github', 'workflows', 'security.yml'), 'utf8');
  assert.match(workflow, /opts=.*--no-merges/);
  assert.ok(workflow.includes('"$binary" dir'));
  assert.ok(workflow.includes('tree-findings.json'));
  assert.match(workflow, /checked-out result tree separately/i);
});

test('exit runner keeps packet capability off main Xray and bounds OpenVPN verbosity', () => {
  const exits = fs.readFileSync(path.join(repositoryRoot, 'contrib', 'github-tunnel-proxy', 'agent', 'exits.mjs'), 'utf8');
  assert.match(exits, /xray-exit/);
  assert.match(exits, /setcap', 'cap_net_raw\+ep', exitXrayBin/);
  assert.match(exits, /'--verb', '3'/);
  assert.match(exits, /teardown\(slot, gen\)/);
  assert.match(exits, /if \(expectedGen !== null && gen !== expectedGen\) continue/);
  assert.match(exits, /assertCurrent\(slot, gen\)/);
  assert.match(exits, /slot\.state = 'stopping'/);
});

test('runner republishes tunnels recovered after their first health probe failed', () => {
  const agent = fs.readFileSync(path.join(repositoryRoot, 'contrib', 'github-tunnel-proxy', 'agent', 'gt-agent.mjs'), 'utf8');
  assert.match(agent, /recordHealth\(t, await healthy\(t\), HEALTH_MISSES\)/);
  assert.match(agent, /if \(transition\.recovered\)[\s\S]*?changed = true;/);
  assert.match(agent, /publishCurrentSoon\('health-state publication'\)/);
  const retry = fs.readFileSync(path.join(repositoryRoot, 'contrib', 'github-tunnel-proxy', 'agent', 'github-retry.mjs'), 'utf8');
  assert.match(retry, /status === 429/);
  assert.match(retry, /secondary rate limit|abuse detection|rate limit exceeded/);
  assert.match(retry, /providerDelay = Math\.max\(providerDelay \|\| 0, 60_000\)/);
  assert.match(retry, /return Math\.max\(250, providerDelay\)/);
  assert.match(agent, /Date\.now\(\) \+ wait >= DEADLINE/);
  assert.match(agent, /stopping without account or provider fallback/);
});

test('late path publication failures are caught and recorded', () => {
  const agent = fs.readFileSync(
    path.join(repositoryRoot, 'contrib', 'github-tunnel-proxy', 'agent', 'gt-agent.mjs'),
    'utf8',
  );
  const start = agent.indexOf('all.then(async () => {');
  assert.notEqual(start, -1, 'late path publication continuation must exist');
  const end = agent.indexOf('    // Stay up;', start);
  assert.notEqual(end, -1, 'late path publication continuation boundary must exist');
  const continuation = agent.slice(start, end);
  assert.ok(
    continuation.includes("}).catch((e) => fail('late path publication', e));"),
    'late publication rejections must be reported through the runner failure path',
  );
});

test('runner distinguishes transport reachability from authenticated end-to-end readiness', () => {
  const agent = fs.readFileSync(
    path.join(repositoryRoot, 'contrib', 'github-tunnel-proxy', 'agent', 'gt-agent.mjs'),
    'utf8',
  );
  assert.ok(agent.includes('endToEndVerified: false'));
  assert.ok(agent.includes("result.phase = result.transportReachable ? 'transport-reachable' : 'failed';"));
  assert.ok(agent.includes('result.endToEndVerified = false;'));
  assert.ok(!agent.includes("result.phase = usable() ? 'ready' : 'failed';"));
});

test('local named-tunnel connector readiness is not counted as a verified client path', () => {
  const agent = fs.readFileSync(
    path.join(repositoryRoot, 'contrib', 'github-tunnel-proxy', 'agent', 'gt-agent.mjs'),
    'utf8',
  );
  assert.ok(agent.includes('connectorReady: false'));
  assert.ok(agent.includes('result.slot.connectorReady = ok; return false;'));
  assert.ok(!agent.includes('result.slot.ready = ok'));
  assert.ok(agent.includes('await firstTrue([...bringing, ...relayP]);'));
});


test('runner publishes health quarantine and recovery transitions instead of retaining stale paths', () => {
  const agent = fs.readFileSync(
    path.join(repositoryRoot, 'contrib', 'github-tunnel-proxy', 'agent', 'gt-agent.mjs'),
    'utf8',
  );
  assert.match(agent, /recordHealth\(t, await healthy\(t\), HEALTH_MISSES\)/);
  assert.match(agent, /if \(transition\.changed\) changed = true;/);
  assert.match(agent, /if \(transition\.quarantine\)\s*\{[\s\S]*?t\.proc\.kill\('SIGKILL'\)/);
  assert.match(agent, /publishCurrentSoon\('health-state publication'\)/);
  assert.match(agent, /result\.slot\.connectorReady = false/);
});

test('relay change callback handles and reports asynchronous publication failures', () => {
  const relays = fs.readFileSync(
    path.join(repositoryRoot, 'contrib', 'github-tunnel-proxy', 'agent', 'relays.mjs'),
    'utf8',
  );
  const start = relays.indexOf('function changed() {');
  const end = relays.indexOf('\n    function launch(r)', start);
  assert.notEqual(start, -1, 'relay change callback must exist');
  assert.notEqual(end, -1, 'relay launch boundary must exist');
  const callback = relays.slice(start, end);
  assert.match(callback, /Promise\.resolve\(\)\.then\(\(\) => onChange\(\)\)\.catch\(/);
  assert.match(callback, /relay change callback failed/);
  assert.doesNotMatch(callback, /catch\s*\(e\)\s*\{\s*\}/);
});


test('production readiness remains blocked without a permitted host, Lease API and router data-plane client', () => {
  const decision = fs.readFileSync(
    path.join(repositoryRoot, 'docs', 'GITHUB_TUNNEL_EXECUTION_HOST.md'),
    'utf8',
  );
  const setup = fs.readFileSync(
    path.join(repositoryRoot, 'docs', 'GITHUB_TUNNEL_SETUP.md'),
    'utf8',
  );
  assert.match(decision, /BLOCKED — no approved execution host or complete router data plane/);
  assert.match(decision, /BLOCKED_NO_APPROVED_EXECUTION_HOST/);
  assert.match(decision, /BLOCKED_NO_LEASE_API/);
  assert.match(decision, /BLOCKED_NO_ROUTER_SESSION_CLIENT/);
  assert.match(decision, /Self-Serve Subscription Agreement/);
  assert.match(decision, /section 2\.2\.1\(j\)/);
  assert.match(setup, /Execution-host gate — do not mistake GitHub provisioning for a VPN host/);
  assert.match(setup, /Cloudflare Worker, Durable Object/);
});


test('GitHub Actions credential checks have a repository-wide daily resource budget independent of account count', () => {
  const dispatchPath = path.join(repositoryRoot, '.github', 'workflows', 'gt-rotate-dispatch.yml');
  const dispatch = fs.readFileSync(dispatchPath, 'utf8');
  const legacyAt = dispatch.indexOf('# BEGIN PRESERVED USER-SUPPLIED github-tunnel-v2 WORKFLOW');
  assert.notEqual(legacyAt, -1, 'comment-only legacy reference must remain available');
  const active = dispatch.slice(0, legacyAt);

  assert.match(active, /cron: '17 4 \\* \\* \\*'/, 'scheduled credential checks must be daily, not every six hours');
  assert.match(active, /actions: read/, 'preflight needs read-only access to this workflow run history');
  assert.match(active, /group: gt-rotate-dispatch-\\$\\{\\{ github\\.repository \\}\\}/);
  assert.match(active, /cancel-in-progress: false/, 'a running credential check must not be duplicated in parallel');
  assert.match(active, /timeout-minutes: 5/, 'the active credential-only job must have a short hard timeout');
  assert.match(active, /Enforce repository-wide Actions run budget/);
  assert.match(active, /actions\\/workflows\\/gt-rotate-dispatch\\.yml\\/runs\\?per_page=100/);
  assert.match(active, /elapsed.*86400|86400.*elapsed/s);
  assert.match(active, /steps\\.budget\\.outputs\\.allowed/, 'expensive steps must be gated by the budget preflight');

  const rotator = fs.readFileSync(
    path.join(repositoryRoot, 'contrib', 'github-tunnel-proxy', 'rotate', 'gh-account-rotator.mjs'),
    'utf8',
  );
  assert.match(rotator, /GLOBAL_MAX_RUNS_PER_DAY = 1/);
  assert.match(rotator, /state\\.globalRuns\\.push\\(now\\)/);
  assert.match(rotator, /repository_daily_cap/);
  assert.match(rotator, /state\\.globalRuns = normalizeGlobalRuns\\(state\\.globalRuns, now\\)/);
  assert.match(rotator, /budget survives reset|Reset account-selection state only/i);

  const policy = fs.readFileSync(path.join(repositoryRoot, 'docs', 'POLICY_RISK.md'), 'utf8');
  assert.match(policy, /one workflow run per rolling 24-hour window/i);
  assert.match(policy, /Account count does not change this global 24-hour limit/i);
  assert.match(policy, /does not create an account-wide or cross-repository quota pool/i);
});
