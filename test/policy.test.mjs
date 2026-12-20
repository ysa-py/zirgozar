import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repositoryRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

function workflowFiles(directory) {
  if (!fs.existsSync(directory)) return [];
  return fs.readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
    const fullPath = path.join(directory, entry.name);
    if (entry.isDirectory()) return workflowFiles(fullPath);
    return /\.ya?ml$/i.test(entry.name) ? [fullPath] : [];
  });
}

test('only the manually dispatched Tunnel workflow may start the persistent runner', () => {
  const workflows = path.join(repositoryRoot, '.github', 'workflows');
  const dispatch = path.join(workflows, 'gt-rotate-dispatch.yml');
  assert.ok(fs.existsSync(dispatch), 'the authorized dispatch workflow must exist');
  const dispatchSource = fs.readFileSync(dispatch, 'utf8');
  assert.match(dispatchSource, /\bnode\s+(?:\.\/)?agent\/gt-agent\.mjs\b/i);
  assert.match(dispatchSource, /workflow_dispatch:/);
  assert.match(dispatchSource, /inputs\.session_id/);
  assert.match(dispatchSource, /inputs\.client_pub/);
  assert.match(dispatchSource, /^  schedule:/m, 'the rotation control-plane schedule must remain intact');
  assert.doesNotMatch(dispatchSource, /^\s*push:/m, 'the tunnel workflow must not be triggered by push');
  const forbidden = [
    /\bnode\s+(?:\.\/)?agent\/gt-agent\.mjs\b/i,
    /\bKEEP_ALIVE_MINUTES\b/i,
    /\bcloudflared\s+tunnel\s+--url\b/i,
  ];
  const files = workflowFiles(workflows).filter((file) => file !== dispatch);
  assert.ok(files.length > 0, 'expected other repository CI workflows to be present');
  for (const file of files) {
    const source = fs.readFileSync(file, 'utf8');
    for (const pattern of forbidden) {
      assert.doesNotMatch(source, pattern, `${path.relative(repositoryRoot, file)} contains a prohibited long-lived tunnel launch pattern`);
    }
  }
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

test('the dispatch workflow pins Node 24-compatible Actions to reviewed full commit SHAs', () => {
  const workflow = fs.readFileSync(
    path.join(repositoryRoot, '.github', 'workflows', 'gt-rotate-dispatch.yml'),
    'utf8',
  );
  const uses = [...workflow.matchAll(/^\s*(?:-\s*)?uses:\s*([^\s#]+)/gm)].map((match) => match[1]);
  assert.ok(uses.length >= 5, 'expected checkout, setup-node and cache actions');
  for (const reference of uses) {
    assert.match(reference, /^[^@]+@[a-f0-9]{40}$/i, `Action is not pinned to a full SHA: ${reference}`);
  }
  assert.deepEqual([...new Set(uses)].sort(), [
    'actions/cache/restore@55cc8345863c7cc4c66a329aec7e433d2d1c52a9',
    'actions/cache/save@55cc8345863c7cc4c66a329aec7e433d2d1c52a9',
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
    'agent/exits.mjs:generic-api-key:46',
    'agent/exits.mjs:generic-api-key:47',
    'agent/exits.mjs:generic-api-key:48',
    'test/test-config.sh:generic-api-key:229',
    'test/test-config.sh:generic-api-key:245',
    'test/test-config.sh:generic-api-key:490',
    'test/test-config.sh:generic-api-key:517',
    'test/test-config.sh:generic-api-key:921',
  ];
  for (const fingerprint of expected) assert.ok(ignores.includes(fingerprint), `missing exact reviewed finding: ${fingerprint}`);
});

test('Gitleaks config allowlists the reviewed public Psiphon constants at both runner paths', () => {
  const config = fs.readFileSync(path.join(repositoryRoot, '.gitleaks.toml'), 'utf8');
  assert.ok(config.includes("(^|/)contrib/github\\-tunnel\\-proxy/agent/exits\\.mjs$"), 'historical contrib runner path must stay allowlisted');
  assert.ok(config.includes("(^|/)agent/exits\\.mjs$"), 'root agent runner path must be allowlisted so history scans stay clean');
});

test('security workflow scans both commit history and the checked-out merge result', () => {
  const workflow = fs.readFileSync(path.join(repositoryRoot, '.github', 'workflows', 'security.yml'), 'utf8');
  assert.match(workflow, /opts=.*--no-merges/);
  assert.ok(workflow.includes('"$binary" dir'));
  assert.ok(workflow.includes('tree-findings.json'));
  assert.match(workflow, /checked-out result tree separately/i);
});

test('exit runner keeps packet capability off main Xray and bounds OpenVPN verbosity', () => {
  const exits = fs.readFileSync(path.join(repositoryRoot, 'agent', 'exits.mjs'), 'utf8');
  assert.match(exits, /xray-exit/);
  assert.match(exits, /setcap', 'cap_net_raw\+ep', exitXrayBin/);
  assert.match(exits, /'--verb', '3'/);
  assert.match(exits, /teardown\(slot, gen\)/);
  assert.match(exits, /if \(expectedGen !== null && gen !== expectedGen\) continue/);
  assert.match(exits, /assertCurrent\(slot, gen\)/);
  assert.match(exits, /slot\.state = 'stopping'/);
});

test('runner republishes tunnels recovered after their first health probe failed', () => {
  const agent = fs.readFileSync(path.join(repositoryRoot, 'agent', 'gt-agent.mjs'), 'utf8');
  assert.match(agent, /recordHealth\(t, await healthy\(t\), HEALTH_MISSES\)/);
  assert.match(agent, /if \(transition\.recovered\)[\s\S]*?changed = true;/);
  assert.match(agent, /publishCurrentSoon\('health-state publication'\)/);
  const retry = fs.readFileSync(path.join(repositoryRoot, 'agent', 'github-retry.mjs'), 'utf8');
  assert.match(retry, /status === 429/);
  assert.match(retry, /secondary rate limit|abuse detection|rate limit exceeded/);
  assert.match(retry, /providerDelay = Math\.max\(providerDelay \|\| 0, 60_000\)/);
  assert.match(retry, /return Math\.max\(250, providerDelay\)/);
  assert.match(agent, /Date\.now\(\) \+ wait >= DEADLINE/);
  assert.match(agent, /stopping without account or provider fallback/);
});

test('late path publication failures are caught and recorded', () => {
  const agent = fs.readFileSync(
    path.join(repositoryRoot, 'agent', 'gt-agent.mjs'),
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
    path.join(repositoryRoot, 'agent', 'gt-agent.mjs'),
    'utf8',
  );
  assert.ok(agent.includes('endToEndVerified: false'));
  assert.ok(agent.includes("result.phase = result.transportReachable ? 'transport-reachable' : 'failed';"));
  assert.ok(agent.includes('result.endToEndVerified = false;'));
  assert.ok(!agent.includes("result.phase = usable() ? 'ready' : 'failed';"));
});

test('local named-tunnel connector readiness is not counted as a verified client path', () => {
  const agent = fs.readFileSync(
    path.join(repositoryRoot, 'agent', 'gt-agent.mjs'),
    'utf8',
  );
  assert.ok(agent.includes('connectorReady: false'));
  assert.ok(agent.includes('result.slot.connectorReady = ok; return false;'));
  assert.ok(!agent.includes('result.slot.ready = ok'));
  assert.ok(agent.includes('await firstTrue([...bringing, ...relayP]);'));
});


test('runner publishes health quarantine and recovery transitions instead of retaining stale paths', () => {
  const agent = fs.readFileSync(
    path.join(repositoryRoot, 'agent', 'gt-agent.mjs'),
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
    path.join(repositoryRoot, 'agent', 'relays.mjs'),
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
