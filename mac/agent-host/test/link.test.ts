// Direct unit tests for src/link.ts: deque compaction, ack edge cases, pre-serialization,
// chunked replay, backpressure/drain epochs, and index-offset line framing.
import { expect, test } from 'bun:test';
import { type Connection, createLink, type Run } from '../src/link.ts';

function makeRun(overrides: Partial<Run> = {}) {
  const calls: string[] = [];
  let drainedCount = 0;
  const run: Run = {
    start: (c) => calls.push(`start:${c.uuid}`),
    say: (c) => calls.push(`say:${c.uuid}`),
    wake: (c) => calls.push(`wake:${c.uuid}`),
    answer: (c) => calls.push(`answer:${c.uuid}`),
    interrupt: (c) => calls.push(`interrupt:${c.uuid}`),
    setting: (c) => calls.push(`setting:${c.uuid}`),
    stop: () => calls.push('stop'),
    facts: () => ({ model: 'sonnet' }),
    pending: () => [],
    drained: () => {
      drainedCount += 1;
    },
    ...overrides,
  };
  return { run, calls, drainedCount: () => drainedCount };
}

function mockConn(opts: { backpressureAt?: (callIndex: number, text: string) => boolean; syncDrain?: boolean } = {}) {
  const writes: string[] = [];
  const drainCallbacks: (() => void)[] = [];
  let destroyed = false;
  let writeIndex = 0;
  const conn: Connection = {
    write(text: string) {
      writes.push(text);
      const idx = writeIndex;
      writeIndex += 1;
      if (opts.backpressureAt?.(idx, text)) return false;
      return true;
    },
    onDrain(cb: () => void) {
      if (opts.syncDrain) {
        cb();
      } else {
        drainCallbacks.push(cb);
      }
    },
    destroy() {
      destroyed = true;
    },
  };
  const parsed = () =>
    writes
      .join('')
      .split('\n')
      .filter((line) => line.length > 0)
      .map((line) => JSON.parse(line));
  const flushDrain = () => {
    const next = drainCallbacks.shift();
    if (next) next();
  };
  return { conn, writes, parsed, flushDrain, drainCount: () => drainCallbacks.length, isDestroyed: () => destroyed };
}

test('deque ack edge cases, malformed acks, and 10,000-message sliding-window compaction', () => {
  const { run, drainedCount } = makeRun();
  const link = createLink(run);
  const c1 = mockConn();
  link.read(c1.conn, '{"type":"attach","after":0}\n');
  // Slide 10,000 messages with 2 always in flight so periodic compaction runs repeatedly.
  for (let i = 1; i <= 10_000; i += 1) {
    link.send({ type: 'sdk', message: { n: i } });
    if (i >= 3) {
      // Alternate canonical fast-path ack and non-canonical whitespace ack.
      const line = i % 2 === 0 ? `{"type":"ack","seq":${i - 1}}\n` : `{"type": "ack", "seq": ${i - 1}}\n`;
      expect(link.read(c1.conn, line)).toBe('');
    }
  }
  // Out-of-order, duplicate, zero, and malformed acks must not drop unacked tail (seq 10000 and 10001).
  link.read(c1.conn, '{"type":"ack","seq":0}\n{"type":"ack","seq":5}\n{"type":"ack"}\n{"type":"ack","seq":"999999"}\n');
  // Leading zero (non-JSON) and primitives must not crash or drop anything.
  link.read(c1.conn, '{"type":"ack","seq":01}\nnull\n123\n"hi"\n[]\n\n');
  const c2 = mockConn();
  link.read(c2.conn, '{"type":"attach","after":0}\n');
  const replayed = c2.parsed();
  expect(replayed.map((m) => [m.type, m.seq])).toStrictEqual([
    ['sdk', 10_000],
    ['sdk', 10_001],
    ['state', 10_002],
  ]);
  // Future ack + finish drains cleanly.
  link.finish();
  expect(drainedCount()).toBe(0);
  link.read(c2.conn, '{"type":"ack","seq":999999}\n');
  expect(drainedCount()).toBe(1);
});

test('finish + attach drain semantics and interleaved state stripping', () => {
  const { run, drainedCount } = makeRun();
  const link = createLink(run);
  const c1 = mockConn();
  link.read(c1.conn, '{"type":"attach","after":0}\n'); // state 1
  link.send({ type: 'sdk', message: { k: 'a' } }); // sdk 2
  const c2 = mockConn();
  link.read(c2.conn, '{"type":"attach","after":0}\n'); // strips state 1, sends sdk 2 + state 3
  link.send({ type: 'sdk', message: { k: 'b' } }); // sdk 4
  link.send({ type: 'exited', code: 0 }); // exited 5
  link.finish();
  expect(drainedCount()).toBe(0);

  // Attach at cursor 4: strips state 3, keeps exited 5, emits state 6, does not drain yet.
  const c3 = mockConn();
  link.read(c3.conn, '{"type":"attach","after":4}\n');
  expect(c3.parsed().map((m) => [m.type, m.seq])).toStrictEqual([
    ['exited', 5],
    ['state', 6],
  ]);
  expect(drainedCount()).toBe(0);

  // Attach at cursor 5: drops exited 5, strips state 6 -> empty & finished -> drains with NO state emitted.
  const c4 = mockConn();
  link.read(c4.conn, '{"type":"attach","after":5}\n');
  expect(c4.writes).toStrictEqual([]);
  expect(drainedCount()).toBe(1);
});

test('pre-serialization snapshots sent objects against later caller mutation', () => {
  const { run } = makeRun();
  const link = createLink(run);
  const payload: { value: string } = { value: 'original' };
  link.send({ type: 'sdk', message: payload });
  payload.value = 'mutated';
  const c1 = mockConn();
  link.read(c1.conn, '{"type":"attach","after":0}\n');
  expect(c1.parsed()[0].message).toStrictEqual({ value: 'original' });
});

test('chunked replay coalesces >256 KiB writes and preserves oversized single lines whole', () => {
  const { run } = makeRun();
  const link = createLink(run);
  const pad = 'x'.repeat(600);
  for (let i = 0; i < 500; i += 1) {
    link.send({ type: 'sdk', message: { i, pad } });
  }
  const huge = 'y'.repeat(128 * 1024);
  link.send({ type: 'sdk', message: { huge } });

  const c1 = mockConn();
  link.read(c1.conn, '{"type":"attach","after":0}\n');
  expect(c1.writes.length).toBeLessThan(20);
  expect(c1.writes.length).toBeGreaterThan(4);
  // Every individual write ends on a complete newline boundary.
  for (const w of c1.writes) {
    expect(w.endsWith('\n')).toBe(true);
  }
  const lines = c1.parsed();
  expect(lines.length).toBe(502);
  expect(lines[500].message.huge.length).toBe(128 * 1024);
  expect(lines[501].type).toBe('state');
  for (let i = 0; i < lines.length; i += 1) {
    expect(lines[i].seq).toBe(i + 1);
  }
});

test('backpressure preserves strict seq order with live sends and acks arriving mid-drain', () => {
  const { run } = makeRun();
  const link = createLink(run);
  const big = 'a'.repeat(40_000);
  for (let i = 0; i < 6; i += 1) link.send({ type: 'sdk', message: { i, big } }); // seq 1..6

  const c1 = mockConn({ backpressureAt: (idx) => idx === 0 });
  link.read(c1.conn, '{"type":"attach","after":0}\n'); // seq 7 = state, pauses after chunk 0 (seq 1..2)
  expect(c1.drainCount()).toBe(1);
  const pausedSeqs = c1.parsed().map((m) => m.seq);
  expect(pausedSeqs.length).toBeGreaterThan(0);
  expect(pausedSeqs.length).toBeLessThan(7);

  // Live send AND ack arrive while paused on drain: live send MUST NOT jump ahead!
  link.send({ type: 'sdk', message: { live: true } }); // seq 8
  link.read(c1.conn, `{"type":"ack","seq":${pausedSeqs.at(-1)!}}\n`);
  expect(c1.parsed().length).toBe(pausedSeqs.length);

  c1.flushDrain();
  const all = c1.parsed();
  expect(all.map((m) => m.seq)).toStrictEqual([1, 2, 3, 4, 5, 6, 7, 8]);
  expect(all[6].type).toBe('state');
  expect(all[7].message).toStrictEqual({ live: true });
});

test('backpressure ignores stale drain after socket replacement, same-socket re-attach, or close', () => {
  const { run } = makeRun();
  const link = createLink(run);
  const big = 'b'.repeat(40_000);
  for (let i = 0; i < 5; i += 1) link.send({ type: 'sdk', message: { i, big } });

  // Case 1: New socket replaces old socket mid-drain; firing old drain must do nothing.
  const c1 = mockConn({ backpressureAt: (idx) => idx === 0 });
  link.read(c1.conn, '{"type":"attach","after":0}\n');
  const c1Before = c1.writes.length;
  const c2 = mockConn({ backpressureAt: (idx) => idx === 0 || idx === 1 });
  link.read(c2.conn, '{"type":"attach","after":0}\n');
  expect(c1.isDestroyed()).toBe(true);
  c1.flushDrain();
  expect(c1.writes.length).toBe(c1Before);

  // Case 2: Same socket re-attaches mid-drain; stale epoch drain must be ignored.
  const c2CountBeforeReattach = c2.writes.length;
  link.read(c2.conn, '{"type":"attach","after":0}\n');
  expect(c2.writes.length).toBeGreaterThan(c2CountBeforeReattach);
  const c2AfterSecondAttach = c2.writes.length;
  // First queued drain belongs to the superseded attach epoch -> ignored.
  c2.flushDrain();
  expect(c2.writes.length).toBe(c2AfterSecondAttach);
  // Second queued drain belongs to the active epoch -> flushes remaining lines.
  c2.flushDrain();
  expect(c2.writes.length).toBeGreaterThan(c2AfterSecondAttach);
  expect(c2.parsed().at(-1).type).toBe('state');

  // Case 3: closed() mid-drain clears draining so next connection flushes immediately.
  const c3 = mockConn({ backpressureAt: (idx) => idx === 0 });
  link.read(c3.conn, '{"type":"attach","after":0}\n');
  link.closed(c3.conn);
  c3.flushDrain(); // ignored
  const c4 = mockConn();
  link.read(c4.conn, '{"type":"attach","after":0}\n');
  expect(c4.parsed().at(-1).type).toBe('state');
});

test('synchronous re-entrant onDrain, send, and close inside write preserve order and do not throw', () => {
  const { run } = makeRun();
  const link = createLink(run);
  const big = 'c'.repeat(40_000);
  for (let i = 0; i < 5; i += 1) link.send({ type: 'sdk', message: { i, big } });

  const sync = mockConn({ backpressureAt: () => true, syncDrain: true });
  link.read(sync.conn, '{"type":"attach","after":0}\n');
  expect(sync.parsed().map((m) => m.seq)).toStrictEqual([1, 2, 3, 4, 5, 6]);

  // Re-entrant send() fired inside write() mid-replay must still arrive strictly after replay items.
  let injected = false;
  const reentrantWrites: string[] = [];
  const reentrantConn: Connection = {
    write(text) {
      reentrantWrites.push(text);
      if (!injected) {
        injected = true;
        link.send({ type: 'sdk', message: { reentrant: true } });
      }
      return true;
    },
    destroy() {},
  };
  link.read(reentrantConn, '{"type":"attach","after":0}\n');
  const reentrantParsed = reentrantWrites
    .join('')
    .trimEnd()
    .split('\n')
    .map((l) => JSON.parse(l));
  expect(reentrantParsed.map((m) => m.seq)).toStrictEqual([1, 2, 3, 4, 5, 7, 8]);
  expect(reentrantParsed[5].type).toBe('state');
  expect(reentrantParsed[6].message).toStrictEqual({ reentrant: true });

  let closeConn: Connection;
  let closeWrites = 0;
  closeConn = {
    write() {
      closeWrites += 1;
      link.closed(closeConn);
      return false;
    },
    onDrain() {
      throw new Error('must not register onDrain after synchronous closed()');
    },
    destroy() {},
  };
  link.read(closeConn, '{"type":"attach","after":0}\n');
  expect(closeWrites).toBe(1);
});

test('read() handles 1-byte chunks, CRLF, batched lines, non-canonical acks, and all ToHost commands', () => {
  const { run, calls } = makeRun();
  const link = createLink(run);
  const c = mockConn();
  for (let i = 0; i < 6; i += 1) link.send({ type: 'sdk', message: { i } });
  const batch = [
    '{"type":"say","uuid":"s1","text":"hi"}\r\n',
    '{"type":"wake","uuid":"w1","text":"mail"}\n',
    '{"type":"set_mode","uuid":"m1","mode":"plan"}\n',
    '{"type":"stop","uuid":"st1"}\n',
    '{"seq":2,"type":"ack"}\n',
    '{"type":"ack","seq":3}\r\n',
    '{"type":"ack","seq":',
  ].join('');
  let rem = '';
  for (let i = 0; i < batch.length; i += 1) {
    rem = link.read(c.conn, rem + batch[i]!);
  }
  expect(rem).toBe('{"type":"ack","seq":');
  expect(calls).toStrictEqual(['say:s1', 'wake:w1', 'setting:m1', 'stop']);
  // Verify reversed-key and CRLF acks dropped seq 1..3 so attach(0) replays 4..6 + state(7).
  link.read(c.conn, '{"type":"attach","after":0}\n');
  expect(c.parsed().map((m) => m.seq)).toStrictEqual([4, 5, 6, 7]);
  // 16-digit seq (>36 chars) falls back to JSON.parse and drops everything.
  link.read(c.conn, '{"type":"ack","seq":1000000000000000}\n');
  const c2 = mockConn();
  link.read(c2.conn, '{"type":"attach","after":0}\n');
  expect(c2.parsed().map((m) => m.seq)).toStrictEqual([8]);
});

test('ABA re-entrant ack+send during flushPending, live send backpressure, and mid-drain compaction preserve every seq', () => {
  // 1. ABA repro: empty kept -> attach pushes state(1) -> write() acks 1 AND sends msg(2) -> msg(2) MUST still flush!
  const { run: run1 } = makeRun();
  const link1 = createLink(run1);
  let abaTriggered = false;
  const abaWrites: string[] = [];
  const abaConn: Connection = {
    write(text) {
      abaWrites.push(text);
      if (!abaTriggered) {
        abaTriggered = true;
        link1.read(abaConn, '{"type":"ack","seq":1}\n');
        link1.send({ type: 'sdk', message: { aba: 2 } });
      }
      return true;
    },
    destroy() {},
  };
  link1.read(abaConn, '{"type":"attach","after":0}\n');
  link1.send({ type: 'sdk', message: { aba: 3 } });
  const abaMsgs = abaWrites
    .join('')
    .trimEnd()
    .split('\n')
    .map((l) => JSON.parse(l));
  expect(abaMsgs.map((m) => m.seq)).toStrictEqual([1, 2, 3]);

  // 2. Live send() backpressure + re-entrant live send() + compaction (head >= 256) mid-drain.
  const { run: run2 } = makeRun();
  const link2 = createLink(run2);
  const c = mockConn({ backpressureAt: (idx) => idx === 1 });
  link2.read(c.conn, '{"type":"attach","after":0}\n'); // write idx 0: state(1)
  link2.send({ type: 'sdk', message: { n: 2 } }); // write idx 1 -> pauses on drain!
  expect(c.drainCount()).toBe(1);
  for (let i = 3; i <= 400; i += 1) {
    link2.send({ type: 'sdk', message: { n: i } });
  }
  // Ack seq 1..300 mid-drain (triggers kept compaction head >= 256 while draining).
  for (let i = 1; i <= 300; i += 1) {
    link2.read(c.conn, `{"type":"ack","seq":${i}}\n`);
  }
  c.flushDrain();
  const got = c.parsed().map((m) => m.seq);
  expect(got[0]).toBe(1);
  expect(got[1]).toBe(2);
  expect(got.at(-1)).toBe(400);
  // Every remaining unacked message 301..400 must arrive in strict order without gaps.
  expect(got.slice(2)).toStrictEqual(Array.from({ length: 100 }, (_, i) => 301 + i));

  // 3. Re-entrant live send() inside live write() preserves strict seq order.
  const { run: run3 } = makeRun();
  const link3 = createLink(run3);
  let liveReentered = false;
  const liveWrites: string[] = [];
  const liveConn: Connection = {
    write(text) {
      liveWrites.push(text);
      if (!liveReentered && text.includes('"first":true')) {
        liveReentered = true;
        link3.send({ type: 'sdk', message: { nested: true } });
      }
      return true;
    },
    destroy() {},
  };
  link3.read(liveConn, '{"type":"attach","after":0}\n');
  link3.send({ type: 'sdk', message: { first: true } });
  const liveMsgs = liveWrites
    .join('')
    .trimEnd()
    .split('\n')
    .map((l) => JSON.parse(l));
  expect(liveMsgs.map((m) => m.seq)).toStrictEqual([1, 2, 3]);
  expect(liveMsgs[1].message).toStrictEqual({ first: true });
  expect(liveMsgs[2].message).toStrictEqual({ nested: true });
});
