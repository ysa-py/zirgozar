// SPDX-License-Identifier: AGPL-3.0-or-later
import test from 'node:test';
import assert from 'node:assert/strict';
import { readBoundedResponse } from '../agent/http-bounds.mjs';

test('bounded response reader accepts the exact byte limit without trusting a length hint', async () => {
  const response = new Response(new ReadableStream({
    start(controller) { controller.enqueue(Buffer.from('ab')); controller.enqueue(Buffer.from('cd')); controller.close(); },
  }));
  assert.deepEqual(await readBoundedResponse(response, 4), Buffer.from('abcd'));
});

test('bounded response reader cancels a chunked body as soon as it exceeds the limit', async () => {
  let cancelled = false;
  let pulls = 0;
  const response = new Response(new ReadableStream({
    pull(controller) {
      if (pulls++ < 3) controller.enqueue(Buffer.from('abc'));
    },
    cancel() { cancelled = true; },
  }));
  await assert.rejects(readBoundedResponse(response, 5, 'fixture'), /fixture exceeds size limit/);
  assert.equal(cancelled, true);
});

test('bounded response reader rejects an oversized Content-Length before reading', async () => {
  let cancelled = false;
  const response = new Response(new ReadableStream({
    pull(controller) { controller.enqueue(Buffer.from('too much')); },
    cancel() { cancelled = true; },
  }), { headers: { 'Content-Length': '8' } });
  await assert.rejects(readBoundedResponse(response, 4), /HTTP response exceeds size limit/);
  assert.equal(cancelled, true);
});
