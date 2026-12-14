import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { PassThrough } from 'node:stream';
import { createRelays } from '../agent/relays.mjs';

class FakeProcess extends EventEmitter {
  constructor() {
    super();
    this.stdout = new PassThrough();
    this.stderr = new PassThrough();
    this.exitCode = null;
    this.killed = false;
  }
  kill() {
    if (this.exitCode !== null) return true;
    this.killed = true;
    this.exitCode = 0;
    this.emit('exit', 0);
    this.emit('close', 0);
    return true;
  }
}

test('relay retry clears a prior spawn error and can publish the replacement process', async () => {
  const oldBinary = process.env.LOCALTUNNEL_BIN;
  process.env.LOCALTUNNEL_BIN = '/test/lt';
  const processes = [];
  const dir = `/tmp/gt-relay-retry-test-${process.pid}-${Date.now()}`;
  const relays = createRelays({
    work: dir,
    log: () => {},
    pexec: async () => ({ stdout: '' }),
    sleep: (ms) => new Promise((resolve) => setTimeout(resolve, Math.min(ms, 1))),
    wsPort: 12345,
    wsPath: '/test-path',
    spawnProcess: () => {
      const proc = new FakeProcess();
      processes.push(proc);
      if (processes.length === 1) {
        setImmediate(() => proc.emit('error', Object.assign(new Error('missing binary'), { code: 'ENOENT' })));
      } else {
        setImmediate(() => proc.stdout.write('https://retry-test.loca.lt\n'));
      }
      return proc;
    },
    probe: async () => 101,
  });
  try {
    const initial = await Promise.all(await relays.begin());
    assert.ok(initial.every((started) => started === false));
    assert.equal(processes.length, 1);
    assert.equal(processes[0].killed, true);
    assert.deepEqual(relays.live(), []);

    await relays.supervise(false);
    for (let i = 0; i < 100 && relays.live().length === 0; i++) {
      await new Promise((resolve) => setTimeout(resolve, 1));
    }
    assert.equal(processes.length, 2);
    assert.deepEqual(relays.live(), [{ host: 'retry-test.loca.lt', kind: 'lt' }]);
  } finally {
    await relays.stopAll();
    if (oldBinary === undefined) delete process.env.LOCALTUNNEL_BIN;
    else process.env.LOCALTUNNEL_BIN = oldBinary;
  }
});
