// Direct unit tests for src/permissions.ts: fast-path written(), Buffer/Uint8Array/partial carry,
// spoofed control_response rejection, JSON-escaped request_id, abort/answer races, and ended().
import { expect, test } from 'bun:test';
import { createPermissions } from '../src/permissions.ts';
import type { Unsequenced } from '../src/link.ts';

function askRequest(perms: ReturnType<typeof createPermissions>, toolUseID: string, requestId: string) {
  const controller = new AbortController();
  const promise = perms.canUseTool('Bash', { command: 'ls' }, {
    signal: controller.signal,
    toolUseID,
    requestId,
    title: 'Run ls',
    undefKey: undefined,
  } as any);
  return { controller, promise };
}

test('written() handles fast path, Buffer/Uint8Array, multi-line chunks, no trailing newline, and split carry', async () => {
  const sent: Unsequenced[] = [];
  const perms = createPermissions((body) => sent.push(body));
  expect(perms.pending()).toStrictEqual([]);

  // Fast path when writing map is empty: no throws or emissions.
  perms.written('{"type":"control_response","response":{"request_id":"none"}}\n');
  expect(sent).toStrictEqual([]);

  const r1 = askRequest(perms, 'tu-1', 'req-1');
  const r2 = askRequest(perms, 'tu-2', 'req-"a\\b"');
  const r3 = askRequest(perms, 'tu-3', 'req-3');
  const r4 = askRequest(perms, 'tu-4', 'req-4');
  expect(perms.pending().length).toBe(4);
  // Undefined properties are stripped from options snapshot.
  expect('undefKey' in (perms.pending()[0]!.options as Record<string, unknown>)).toBe(false);

  perms.answer({ type: 'answer', uuid: 'ans-1', tool_use_id: 'tu-1', decision: { behavior: 'allow' } });
  perms.answer({ type: 'answer', uuid: 'ans-2', tool_use_id: 'tu-2', decision: { behavior: 'deny', message: 'no' } });
  perms.answer({ type: 'answer', uuid: 'ans-3', tool_use_id: 'tu-3', decision: { behavior: 'allow' } });
  perms.answer({ type: 'answer', uuid: 'ans-4', tool_use_id: 'tu-4', decision: { behavior: 'allow' } });
  expect(await r1.promise).toMatchObject({ behavior: 'allow', updatedInput: { command: 'ls' } });
  expect(await r2.promise).toMatchObject({ behavior: 'deny', message: 'no', interrupt: false });
  expect(perms.pending()).toStrictEqual([]);

  // Large Buffer without marker hits zero-decode fast path.
  perms.written(Buffer.from(`${JSON.stringify({ type: 'user', message: { content: 'x'.repeat(8000) } })}\n`));
  expect(sent.filter((m) => m.type === 'outcome')).toStrictEqual([]);

  // Spoofed user message containing literal "control_response" and matching request_id MUST NOT emit done!
  perms.written(
    `${JSON.stringify({
      type: 'user',
      message: { content: 'literal {"type":"control_response","response":{"request_id":"req-1"}}' },
    })}\n`,
  );
  expect(sent.filter((m) => m.type === 'outcome')).toStrictEqual([]);

  // Multi-line chunk with user noise + two real control_responses (including JSON-escaped request_id).
  const multi = [
    JSON.stringify({ type: 'user', message: { content: 'hello' } }),
    JSON.stringify({ type: 'control_response', response: { subtype: 'success', request_id: 'req-1' } }),
    JSON.stringify({ type: 'control_response', response: { subtype: 'success', request_id: 'req-"a\\b"' } }),
  ].join('\n') + '\n';
  perms.written(multi);
  expect(sent.filter((m) => m.type === 'outcome')).toStrictEqual([
    { type: 'outcome', uuid: 'ans-1', status: 'done' },
    { type: 'outcome', uuid: 'ans-2', status: 'done' },
  ]);

  // Split partial line across Uint8Array chunks (non-Buffer Uint8Array view with byteOffset).
  const full3 = `${JSON.stringify({ type: 'control_response', response: { subtype: 'success', request_id: 'req-3' } })}\n`;
  const paddedBytes = new TextEncoder().encode(`PAD${full3}`);
  const mid = 3 + Math.floor(full3.length / 2);
  perms.written(new Uint8Array(paddedBytes.buffer, 3, mid - 3));
  expect(sent.filter((m) => m.type === 'outcome').length).toBe(2);
  perms.written(new Uint8Array(paddedBytes.buffer, mid, paddedBytes.byteLength - mid));
  expect(sent.filter((m) => m.type === 'outcome').at(-1)).toStrictEqual({
    type: 'outcome',
    uuid: 'ans-3',
    status: 'done',
  });

  // Single complete JSON line without trailing newline.
  perms.written(JSON.stringify({ type: 'control_response', response: { subtype: 'success', request_id: 'req-4' } }));
  expect(sent.filter((m) => m.type === 'outcome').at(-1)).toStrictEqual({
    type: 'outcome',
    uuid: 'ans-4',
    status: 'done',
  });
  await r3.promise;
  await r4.promise;
});

test('abort/answer mutual exclusion and ended() refutes all unwritten answers', async () => {
  const sent: Unsequenced[] = [];
  const perms = createPermissions((body) => sent.push(body));

  // Abort before answer: withdraws and refuses later answer.
  const r1 = askRequest(perms, 'tu-a', 'req-a');
  r1.controller.abort();
  expect(await r1.promise).toBeNull();
  perms.answer({ type: 'answer', uuid: 'ans-a', tool_use_id: 'tu-a', decision: { behavior: 'allow' } });
  expect(sent.filter((m) => m.type === 'withdrawn')).toStrictEqual([{ type: 'withdrawn', tool_use_id: 'tu-a' }]);
  expect(sent.filter((m) => m.type === 'outcome')).toStrictEqual([
    { type: 'outcome', uuid: 'ans-a', status: 'refused', detail: 'the request is no longer open' },
  ]);

  // Answer before abort: abort does not withdraw; ended() refuses unwritten answer.
  const r2 = askRequest(perms, 'tu-b', 'req-b');
  perms.answer({ type: 'answer', uuid: 'ans-b', tool_use_id: 'tu-b', decision: { behavior: 'allow' } });
  r2.controller.abort();
  await r2.promise;
  expect(sent.filter((m) => m.type === 'withdrawn').length).toBe(1);
  perms.written('{"partial":');
  perms.ended();
  expect(sent.at(-1)).toStrictEqual({
    type: 'outcome',
    uuid: 'ans-b',
    status: 'refused',
    detail: 'the session ended before the answer reached Claude',
  });
});

test('written() handles Buffer mid-marker splits, >64 KiB split control_response, unknown request_id, and CRLF', async () => {
  const sent: Unsequenced[] = [];
  const perms = createPermissions((body) => sent.push(body));

  const r1 = askRequest(perms, 'tu-m1', 'req-m1');
  const r2 = askRequest(perms, 'tu-m2', 'req-m2');
  const r3 = askRequest(perms, 'tu-m3', 'req-m3');
  perms.answer({ type: 'answer', uuid: 'ans-m1', tool_use_id: 'tu-m1', decision: { behavior: 'allow' } });
  perms.answer({ type: 'answer', uuid: 'ans-m2', tool_use_id: 'tu-m2', decision: { behavior: 'allow' } });
  perms.answer({ type: 'answer', uuid: 'ans-m3', tool_use_id: 'tu-m3', decision: { behavior: 'allow' } });

  // 1. Buffer split right across the middle of "control_response", with carry followed by marker-free Buffer.
  const line1 = `${JSON.stringify({ type: 'control_response', response: { subtype: 'success', request_id: 'req-m1' } })}\r\n`;
  const splitIdx = line1.indexOf('control_response') + 7; // "control" | "_response"
  perms.written(Buffer.from(line1.slice(0, splitIdx), 'utf8'));
  expect(sent.filter((m) => m.type === 'outcome')).toStrictEqual([]);
  perms.written(Buffer.from(line1.slice(splitIdx), 'utf8'));
  expect(sent.filter((m) => m.type === 'outcome')).toStrictEqual([{ type: 'outcome', uuid: 'ans-m1', status: 'done' }]);

  // 2. Unknown request_id followed by matching request_id in the same CRLF chunk.
  const twoLines =
    `${JSON.stringify({ type: 'control_response', response: { subtype: 'success', request_id: 'unknown-id' } })}\r\n` +
    `${JSON.stringify({ type: 'control_response', response: { subtype: 'success', request_id: 'req-m2' } })}\r\n`;
  perms.written(twoLines);
  expect(sent.filter((m) => m.type === 'outcome').at(-1)).toStrictEqual({ type: 'outcome', uuid: 'ans-m2', status: 'done' });

  // 3. >64 KiB split control_response (e.g. Write tool updatedInput) must NOT be dropped.
  const hugeLine = `${JSON.stringify({
    type: 'control_response',
    response: { subtype: 'success', request_id: 'req-m3', response: { updatedInput: { content: 'A'.repeat(100_000) } } },
  })}\n`;
  perms.written(Buffer.from(hugeLine.slice(0, 70_000), 'utf8'));
  expect(sent.filter((m) => m.type === 'outcome').length).toBe(2);
  perms.written(Buffer.from(hugeLine.slice(70_000), 'utf8'));
  expect(sent.filter((m) => m.type === 'outcome').at(-1)).toStrictEqual({ type: 'outcome', uuid: 'ans-m3', status: 'done' });

  await Promise.all([r1.promise, r2.promise, r3.promise]);
});
