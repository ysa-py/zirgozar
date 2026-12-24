// SPDX-License-Identifier: AGPL-3.0-or-later
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  STAGE_CODES,
  DeviceFlowError,
  createAuditLogger,
  startDeviceFlow,
  pollForToken,
  redact,
} from '../agent/device-flow.mjs';

const CLIENT = 'Iv1.0123456789abcdef';
const SCOPES = ['public_repo', 'read:org'];

function jsonResponse(body, status = 200) {
  return { status, json: async () => body };
}

function queueFetch(responses) {
  const calls = [];
  const fetchImpl = async (url, init) => {
    calls.push({ url, init });
    const next = responses.shift();
    if (next instanceof Error) throw next;
    return next;
  };
  return { fetchImpl, calls };
}

function recordingAudit() {
  const lines = [];
  const audit = createAuditLogger({ write: (line) => lines.push(line), now: () => 1700000000000 });
  return { lines, audit };
}

test('startDeviceFlow refuses to run without explicit owner consent', async () => {
  await assert.rejects(
    () => startDeviceFlow({ clientId: CLIENT, scopes: SCOPES, fetchImpl: async () => jsonResponse({}) }),
    (error) => error instanceof DeviceFlowError && error.stage === STAGE_CODES.CONSENT_REQUIRED,
  );
});

test('startDeviceFlow issues a code and never grants a token by itself', async () => {
  const { fetchImpl, calls } = queueFetch([
    jsonResponse({ device_code: 'dev-1', user_code: 'ABCD-1234', verification_uri: 'https://github.com/login/device', expires_in: 900, interval: 5 }),
  ]);
  const { lines, audit } = recordingAudit();
  const flow = await startDeviceFlow({
    fetchImpl, clientId: CLIENT, scopes: SCOPES, consentAcknowledged: true, audit,
  });
  assert.equal(flow.userCode, 'ABCD-1234');
  assert.equal(flow.verificationUri, 'https://github.com/login/device');
  assert.equal(calls.length, 1);
  assert.match(calls[0].init.body, /client_id=/);
  assert.ok(lines.some((line) => line.includes('code-issued')));
  assert.ok(!lines.join('').includes('dev-1'), 'device code must not reach the audit sink');
});

test('startDeviceFlow rejects a malformed or errored response', async () => {
  await assert.rejects(
    () => startDeviceFlow({
      clientId: CLIENT, scopes: SCOPES, consentAcknowledged: true,
      fetchImpl: async () => jsonResponse({ error: 'incorrect_client_credentials' }),
    }),
    (error) => error.stage === STAGE_CODES.REJECTED,
  );
  await assert.rejects(
    () => startDeviceFlow({
      clientId: CLIENT, scopes: SCOPES, consentAcknowledged: true,
      fetchImpl: async () => jsonResponse({ device_code: 'only' }),
    }),
    (error) => error.stage === STAGE_CODES.MALFORMED,
  );
});

test('pollForToken walks pending, honors slow_down, then returns the approved token', async () => {
  const { fetchImpl, calls } = queueFetch([
    jsonResponse({ error: 'authorization_pending' }),
    jsonResponse({ error: 'slow_down' }),
    jsonResponse({ error: 'authorization_pending' }),
    jsonResponse({ access_token: 'ghs_SUPERSECRETVALUE0123456789abcdef', scope: 'public_repo read:org', token_type: 'bearer', expires_in: 3600 }),
  ]);
  const sleeps = [];
  const { lines, audit } = recordingAudit();
  const token = await pollForToken({
    fetchImpl,
    clientId: CLIENT,
    deviceCode: 'dev-1',
    requestedScopes: SCOPES,
    interval: 5,
    sleep: async (ms) => { sleeps.push(ms); },
    audit,
  });
  assert.equal(token.accessToken, 'ghs_SUPERSECRETVALUE0123456789abcdef');
  assert.equal(token.scope, 'public_repo read:org');
  assert.deepEqual(sleeps, [5000, 5000, 10000, 10000], 'slow_down adds five seconds to the interval');
  assert.equal(calls.length, 4);
  assert.ok(lines.some((line) => line.includes('approved')));
  assert.ok(!lines.join('').includes('ghs_SUPERSECRETVALUE0123456789abcdef'),
    'the access token must never reach the audit sink');
});

test('pollForToken fails closed on denial, expiry and unknown errors', async () => {
  const cases = [
    [{ error: 'access_denied' }, STAGE_CODES.CONSENT_DENIED],
    [{ error: 'expired_token' }, STAGE_CODES.DEVICE_EXPIRED],
    [{ error: 'wrong_client_id' }, STAGE_CODES.REJECTED],
  ];
  for (const [body, stage] of cases) {
    const { fetchImpl } = queueFetch([jsonResponse(body)]);
    await assert.rejects(
      () => pollForToken({
        fetchImpl, clientId: CLIENT, deviceCode: 'dev-1', requestedScopes: SCOPES,
        interval: 1, sleep: async () => {},
      }),
      (error) => error.stage === stage,
      `expected ${stage}`,
    );
  }
});

test('pollForToken rejects a scope escalation instead of accepting more access', async () => {
  const { fetchImpl } = queueFetch([
    jsonResponse({ access_token: 'ghs_x', scope: 'public_repo read:org repo:status', token_type: 'bearer' }),
  ]);
  const { lines, audit } = recordingAudit();
  await assert.rejects(
    () => pollForToken({
      fetchImpl, clientId: CLIENT, deviceCode: 'dev-1', requestedScopes: SCOPES,
      interval: 1, sleep: async () => {}, audit,
    }),
    (error) => error.stage === STAGE_CODES.SCOPE_ESCALATION,
  );
  assert.ok(lines.some((line) => line.includes('scope-escalation')));
});

test('pollForToken rejects a partial grant as well as an escalation', async () => {
  const { fetchImpl } = queueFetch([
    jsonResponse({ access_token: 'ghs_x', scope: 'public_repo', token_type: 'bearer' }),
  ]);
  await assert.rejects(
    () => pollForToken({
      fetchImpl, clientId: CLIENT, deviceCode: 'dev-1', requestedScopes: SCOPES,
      interval: 1, sleep: async () => {},
    }),
    (error) => error.stage === STAGE_CODES.SCOPE_ESCALATION,
  );
});

test('pollForToken stops at the polling budget instead of looping forever', async () => {
  const { fetchImpl } = queueFetch(
    Array.from({ length: 5 }, () => jsonResponse({ error: 'authorization_pending' })),
  );
  await assert.rejects(
    () => pollForToken({
      fetchImpl, clientId: CLIENT, deviceCode: 'dev-1', requestedScopes: SCOPES,
      interval: 1, sleep: async () => {}, maxPolls: 5,
    }),
    (error) => error.stage === STAGE_CODES.POLL_EXPIRED,
  );
});

test('transport failures surface as their own stage, with the message redacted', async () => {
  const { fetchImpl } = queueFetch([new Error('connect ETIMEDOUT token_ABCDEFGHIJKLMNOPQRSTUVWX')]);
  await assert.rejects(
    () => pollForToken({
      fetchImpl, clientId: CLIENT, deviceCode: 'dev-1', requestedScopes: SCOPES,
      interval: 1, sleep: async () => {},
    }),
    (error) => error.stage === STAGE_CODES.TRANSPORT && !error.detail.includes('token_ABCDEFGHIJKLMNOPQRSTUVWX'),
  );
});

test('redact scrubs token-shaped runs and the audit logger drops credential fields', () => {
  assert.equal(redact('bearer ghs_abcdefghijklmnopqrstuvwx1234'), 'bearer <redacted>');
  const lines = [];
  const audit = createAuditLogger({ write: (line) => lines.push(line), now: () => 1 });
  audit('x', { access_token: 'ghs_should_not_appear', note: 'ghs_abcdefghijklmnopqrstuvwx', poll: 3 });
  const joined = lines.join('');
  assert.ok(!joined.includes('ghs_should_not_appear'));
  assert.ok(!joined.includes('ghs_abcdefghijklmnopqrstuvwx'));
  assert.ok(joined.includes('"poll":3'));
});
