import test from 'node:test';
import assert from 'node:assert/strict';
import { parseStrictJson } from '../agent/strict-json.mjs';

test('strict JSON accepts ordinary values and exactly the 64-container boundary', () => {
    assert.deepEqual(parseStrictJson(Buffer.from('{"x":[1,true,null,"ok"]}')), { x: [1, true, null, 'ok'] });
    const atLimit = `${'['.repeat(64)}0${']'.repeat(64)}`;
    const overLimit = `${'['.repeat(65)}0${']'.repeat(65)}`;
    assert.doesNotThrow(() => parseStrictJson(Buffer.from(atLimit)));
    assert.throws(() => parseStrictJson(Buffer.from(overLimit)), /nesting/);
});

test('strict JSON rejects duplicate escaped keys, invalid UTF-8, invalid scalar escapes and trailing data', () => {
    for (const bytes of [
        Buffer.from('{"a":1,"\\u0061":2}'),
        Buffer.from([0x7b, 0x22, 0x78, 0x22, 0x3a, 0x22, 0xff, 0x22, 0x7d]),
        Buffer.from('{"x":"\\ud800"}'),
        Buffer.from('{} false'),
    ]) assert.throws(() => parseStrictJson(bytes));
});
