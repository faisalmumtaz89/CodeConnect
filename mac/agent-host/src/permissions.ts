// The run's permission requests: each `canUseTool` call claude makes is held open and sent to ccd as `permission`,
// answered once by ccd's `answer`, and told back `done` only once the SDK has written the answer into claude's input,
// so `done` means the answer reached claude. A request the SDK drops unanswered (an interrupt, the run's stop or its
// end) is `withdrawn`; an answer to a request no longer open, or one the run ended before it could be written, is
// `refused`. A question (AskUserQuestion) is one of them: ccd's answer to it carries the answers as its input. An
// "Allow for this session" answer carries claude's own rules for the request, ccd having made the session their
// destination.
import type { CanUseTool, PermissionResult, PermissionUpdate } from '@anthropic-ai/claude-agent-sdk';
import type { Unsequenced } from './link.ts';
import type { Json, PermissionRequest, ToHost } from './protocol.ts';

type Answer = Extract<ToHost, { type: 'answer' }>;

export function createPermissions(send: (body: Unsequenced) => void) {
  // Open requests by tool-use id, each with its control request id and the SDK's resolver.
  const open = new Map<string, { request: PermissionRequest; controlId: string; resolve: (result: PermissionResult | null) => void }>();
  // Answers resolved and not yet seen written to claude's input: ccd's answer uuid by control request id.
  const writing = new Map<string, string>();

  const canUseTool: CanUseTool = (toolName, input, options) => {
    const { signal, toolUseID, requestId, ...rest } = options;
    const request: PermissionRequest = {
      tool_use_id: toolUseID,
      tool_name: toolName,
      input: input as Json,
      options: JSON.parse(JSON.stringify(rest)) as Json,
    };
    return new Promise((resolve) => {
      open.set(toolUseID, { request, controlId: requestId, resolve });
      signal.addEventListener(
        'abort',
        () => {
          if (!open.delete(toolUseID)) return;
          send({ type: 'withdrawn', tool_use_id: toolUseID });
          // No answer is written for a request the SDK dropped.
          resolve(null);
        },
        { once: true },
      );
      send({ type: 'permission', request });
    });
  };

  function answer(command: Answer): void {
    const held = open.get(command.tool_use_id);
    if (held === undefined) {
      send({ type: 'outcome', uuid: command.uuid, status: 'refused', detail: 'the request is no longer open' });
      return;
    }
    open.delete(command.tool_use_id);
    writing.set(held.controlId, command.uuid);
    const decision = command.decision;
    held.resolve(
      decision.behavior === 'allow'
        ? {
            behavior: 'allow',
            updatedInput: (decision.updated_input ?? held.request.input) as Record<string, unknown>,
            ...(decision.updated_permissions === undefined
              ? {}
              : { updatedPermissions: decision.updated_permissions as unknown as PermissionUpdate[] }),
          }
        : { behavior: 'deny', message: decision.message, interrupt: decision.interrupt === true },
    );
  }

  const MARKER = 'control_response';
  const MARKER_BYTES = Buffer.from(MARKER);
  const MAX_CARRY = 16 * 1024 * 1024;
  let carry = '';
  let discarding = false;

  function checkLine(text: string): boolean {
    let parsed: { type?: unknown; response?: { request_id?: unknown } } | null;
    try {
      parsed = JSON.parse(text);
    } catch {
      return false;
    }
    if (!parsed || typeof parsed !== 'object' || parsed.type !== 'control_response') return true;
    const id = parsed.response?.request_id;
    const uuid = typeof id === 'string' ? writing.get(id) : undefined;
    if (uuid === undefined) return true;
    writing.delete(id as string);
    send({ type: 'outcome', uuid, status: 'done' });
    return true;
  }

  function scanComplete(str: string, limit: number): void {
    let pos = str.indexOf(MARKER);
    while (pos >= 0 && pos < limit && writing.size > 0) {
      const lineStart = pos === 0 ? 0 : str.lastIndexOf('\n', pos - 1) + 1;
      const nl = str.indexOf('\n', pos);
      const lineEnd = nl >= 0 && nl < limit ? nl : limit;
      checkLine(str.slice(lineStart, lineEnd));
      pos = lineEnd + 1 < limit ? str.indexOf(MARKER, lineEnd + 1) : -1;
    }
  }

  /** A chunk the SDK wrote to claude's input: an answer's control response in it has reached claude. */
  function written(chunk: unknown): void {
    if (writing.size === 0) {
      if (carry.length !== 0) carry = '';
      discarding = false;
      return;
    }
    if (Buffer.isBuffer(chunk)) {
      if (carry.length === 0 && !discarding && chunk.length > 0 && chunk[chunk.length - 1] === 10 && !chunk.includes(MARKER_BYTES)) {
        return;
      }
    }
    let raw =
      typeof chunk === 'string'
        ? chunk
        : chunk instanceof Uint8Array
          ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength).toString('utf8')
          : String(chunk);
    if (raw.length === 0) return;

    if (discarding) {
      const firstNl = raw.indexOf('\n');
      if (firstNl < 0) return;
      discarding = false;
      raw = raw.slice(firstNl + 1);
      if (raw.length === 0) return;
    }

    const len = raw.length;
    // Fast path: whole newline-terminated chunk with no partial carry (normal SDK write).
    if (carry.length === 0 && raw.charCodeAt(len - 1) === 10) {
      scanComplete(raw, len);
      return;
    }

    const combined = carry.length === 0 ? raw : carry + raw;
    const lastNl = combined.lastIndexOf('\n');
    if (lastNl >= 0) {
      scanComplete(combined, lastNl + 1);
      if (writing.size === 0) {
        carry = '';
        return;
      }
      const tail = combined.slice(lastNl + 1);
      if (tail.length === 0) {
        carry = '';
        return;
      }
      if (tail.includes(MARKER) && checkLine(tail)) {
        carry = '';
        return;
      }
      if (tail.length <= MAX_CARRY) {
        carry = tail;
      } else {
        carry = '';
        discarding = true;
      }
    } else {
      if (combined.includes(MARKER) && checkLine(combined)) {
        carry = '';
        return;
      }
      if (combined.length <= MAX_CARRY) {
        carry = combined;
      } else {
        carry = '';
        discarding = true;
      }
    }
  }

  /** The run is over: an answer never written to claude's input never reached it. */
  function ended(): void {
    carry = '';
    discarding = false;
    for (const uuid of writing.values()) {
      send({ type: 'outcome', uuid, status: 'refused', detail: 'the session ended before the answer reached Claude' });
    }
    writing.clear();
  }

  return {
    canUseTool,
    answer,
    written,
    ended,
    pending: () => (open.size === 0 ? [] : [...open.values()].map((held) => held.request)),
  };
}
