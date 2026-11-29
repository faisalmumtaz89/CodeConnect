// The host's side of its link to ccd (mac/protocol/src/host.rs): sequence numbers, the messages kept until ccd
// acknowledges them, the one attached connection, and whole lines in. It names no Node API, so the pinned Bun's type
// checker checks it against the protocol's types (test/protocol.test.ts); main.ts wires the run's socket to it.
import type { FromHost, PermissionRequest, ToHost } from './protocol.ts';
import type { Facts, Say, Start, Wake } from './start.ts';

/** A connection from ccd: lines out, optional drain notification, and closing it. */
export interface Connection {
  write(text: string): unknown;
  /** Optional backpressure resume hook (e.g. socket `once('drain', cb)`). */
  onDrain?: (callback: () => void) => unknown;
  destroy(): unknown;
}

/** What the link calls on: the run's start and stop, its facts for the state message, and its end. */
export interface Run {
  start(command: Start): void;
  /** One more message from the person. */
  say(command: Say): void;
  /** ccd's line waking the agent for its mail. */
  wake(command: Wake): void;
  /** ccd's answer to one of the run's permission requests. */
  answer(command: Extract<ToHost, { type: 'answer' }>): void;
  /** An app's Stop of the turn the command names. */
  interrupt(command: Extract<ToHost, { type: 'interrupt' }>): void;
  /** A change of the run's model, effort or permission mode. */
  setting(command: Extract<ToHost, { type: 'set_model' | 'set_mode' }>): void;
  /** ccd ends the run (H5). */
  stop(): void;
  facts(): Facts;
  /** The run's permission requests still open, for the state message. */
  pending(): PermissionRequest[];
  /** The run is over and ccd has acknowledged every message: nothing is left for the host to do. */
  drained(): void;
}

export type Unsequenced<M = FromHost> = M extends FromHost ? Omit<M, 'seq'> : never;

interface KeptEntry {
  seq: number;
  isState: boolean;
  wire: string;
}

const REPLAY_CHUNK_BYTES = 65_536;
const ACK_PREFIX = '{"type":"ack","seq":';

/** Fast parser for canonical Rust `ToHost::Ack` lines (`{"type":"ack","seq":<uint>}`), returning -1 otherwise. */
function parseCanonicalAck(text: string): number {
  const len = text.length;
  // Minimum `{"type":"ack","seq":0}` is 22 chars; cap at 15 digits so `Number.isSafeInteger` always holds.
  if (len < 22 || len > 36 || text.charCodeAt(9) !== 97 || text.charCodeAt(len - 1) !== 125) return -1;
  if (!text.startsWith(ACK_PREFIX)) return -1;
  const first = text.charCodeAt(20);
  if (first < 48 || first > 57) return -1;
  // Reject leading zeros on multi-digit numbers (`01` is not valid JSON).
  if (first === 48 && len > 22) return -1;
  let value = first - 48;
  for (let i = 21; i < len - 1; i += 1) {
    const code = text.charCodeAt(i);
    if (code < 48 || code > 57) return -1;
    value = value * 10 + (code - 48);
  }
  return value;
}

/** The link for one host's life. */
export function createLink(run: Run) {
  let seq = 0;
  const kept: (KeptEntry | undefined)[] = [];
  let head = 0;
  let hasState = false;
  let attacher: Connection | null = null;
  let finished = false;
  let draining = false;
  let writtenSeq = 0;
  let attachGen = 0;
  let flushingGen = 0;
  let keptEpoch = 0;

  function firstIndexAfter(targetSeq: number): number {
    let lo = head;
    let hi = kept.length;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      if (kept[mid]!.seq <= targetSeq) lo = mid + 1;
      else hi = mid;
    }
    return lo;
  }

  function writeOrDrain(connection: Connection, text: string, endSeq: number): boolean {
    const gen = attachGen;
    writtenSeq = endSeq;
    const ok = connection.write(text);
    if (gen !== attachGen || attacher !== connection) return false;
    if (ok === false && connection.onDrain !== undefined) {
      let syncDrained = false;
      draining = true;
      connection.onDrain(() => {
        if (gen !== attachGen || attacher !== connection) return;
        draining = false;
        if (flushingGen === gen) {
          syncDrained = true;
        } else {
          flushPending(connection);
        }
      });
      if (gen !== attachGen || attacher !== connection) return false;
      return syncDrained;
    }
    return true;
  }

  function flushPending(connection: Connection): void {
    const gen = attachGen;
    if (flushingGen === gen || draining) return;
    const prevFlushingGen = flushingGen;
    flushingGen = gen;
    try {
      while (gen === attachGen && attacher === connection && !draining) {
        let index = writtenSeq === 0 ? head : firstIndexAfter(writtenSeq);
        const len = kept.length;
        if (index >= len) return;
        const savedEpoch = keptEpoch;
        let buf = '';
        let chunkEndSeq = writtenSeq;
        while (index < len) {
          const entry = kept[index]!;
          if (buf.length > 0 && buf.length + entry.wire.length > REPLAY_CHUNK_BYTES) {
            if (!writeOrDrain(connection, buf, chunkEndSeq)) return;
            buf = '';
            if (keptEpoch !== savedEpoch) break;
          }
          buf += entry.wire;
          chunkEndSeq = entry.seq;
          index += 1;
        }
        if (buf.length > 0) {
          if (!writeOrDrain(connection, buf, chunkEndSeq)) return;
        }
        if (head >= kept.length || kept[kept.length - 1]!.seq <= writtenSeq) return;
      }
    } finally {
      flushingGen = prevFlushingGen;
    }
  }

  // Every message has the next sequence number and is kept until ccd acknowledges it.
  function send(body: Unsequenced): void {
    const nextSeq = seq + 1;
    const message = { ...body, seq: nextSeq } as FromHost;
    const wire = `${JSON.stringify(message)}\n`;
    seq = nextSeq;
    const isState = body.type === 'state';
    if (isState) hasState = true;
    kept.push({ seq: nextSeq, isState, wire });
    keptEpoch += 1;
    if (attacher !== null && !draining && flushingGen !== attachGen) {
      const conn = attacher;
      const gen = attachGen;
      const prevFlushingGen = flushingGen;
      flushingGen = gen;
      try {
        writeOrDrain(conn, wire, nextSeq);
      } finally {
        flushingGen = prevFlushingGen;
      }
      if (gen === attachGen && attacher === conn && !draining && head < kept.length && kept[kept.length - 1]!.seq > writtenSeq) {
        flushPending(conn);
      }
    }
  }

  // Everything up to `upTo` is committed in ccd's store.
  function drop(upTo: number): void {
    if (typeof upTo !== 'number' || !Number.isFinite(upTo)) return;
    const len = kept.length;
    if (head >= len) return;
    if (upTo >= kept[len - 1]!.seq) {
      kept.length = 0;
      head = 0;
      hasState = false;
      keptEpoch += 1;
      return;
    }
    if (kept[head]!.seq > upTo) return;
    let nextHead: number;
    if (head + 1 < len && kept[head + 1]!.seq > upTo) {
      nextHead = head + 1;
    } else {
      let lo = head + 1;
      let hi = len;
      while (lo < hi) {
        const mid = (lo + hi) >>> 1;
        if (kept[mid]!.seq <= upTo) lo = mid + 1;
        else hi = mid;
      }
      nextHead = lo;
    }
    for (let i = head; i < nextHead; i += 1) kept[i] = undefined;
    head = nextHead;
    if (head >= 256 && head * 2 >= len) {
      const rem = len - head;
      kept.copyWithin(0, head, len);
      kept.length = rem;
      head = 0;
    }
    keptEpoch += 1;
  }

  // Asked after an acknowledgement and when the run ends; an attach asks for itself, once it has dropped what ccd's
  // cursor commits and every superseded state.
  function settle(): void {
    if (finished && head === kept.length) run.drained();
  }

  // A newer attach replaces the attached connection: the older one is closed, so nothing more it sent is applied.
  // ccd's cursor is committed, so what precedes it is dropped; every later message follows in order, then one state.
  // A state is a snapshot the next one supersedes, so the kept ones go: the replay holds none, and the first state
  // ccd reads on a connection ends its replay.
  function attach(connection: Connection, after: number): void {
    if (attacher !== connection) attacher?.destroy();
    attacher = connection;
    attachGen += 1;
    draining = false;
    writtenSeq = 0;
    drop(after);
    const len = kept.length;
    if (hasState && head < len) {
      let w = 0;
      for (let i = head; i < len; i += 1) {
        const entry = kept[i]!;
        if (!entry.isState) {
          kept[w] = entry;
          w += 1;
        }
      }
      kept.length = w;
      head = 0;
      hasState = false;
      keptEpoch += 1;
    }
    // A run that is over, committed up to ccd's cursor: a ccd that died before its ack re-attaches with that cursor,
    // so this attach is the end's acknowledgement.
    if (finished && head === kept.length) {
      run.drained();
      return;
    }
    const nextSeq = seq + 1;
    const stateMessage = { type: 'state', ...run.facts(), pending: run.pending(), seq: nextSeq } as FromHost;
    const stateWire = `${JSON.stringify(stateMessage)}\n`;
    seq = nextSeq;
    hasState = true;
    kept.push({ seq: nextSeq, isState: true, wire: stateWire });
    keptEpoch += 1;
    flushPending(connection);
  }

  function apply(connection: Connection, text: string): void {
    const ackSeq = parseCanonicalAck(text);
    if (ackSeq >= 0) {
      drop(ackSeq);
      settle();
      return;
    }
    let message: ToHost;
    try {
      message = JSON.parse(text);
    } catch {
      return;
    }
    if (!message || typeof message !== 'object') return;
    switch (message.type) {
      case 'attach':
        attach(connection, message.after);
        break;
      case 'ack':
        drop(message.seq);
        settle();
        break;
      case 'start':
        run.start(message);
        break;
      case 'say':
        run.say(message);
        break;
      case 'wake':
        run.wake(message);
        break;
      case 'answer':
        run.answer(message);
        break;
      case 'interrupt':
        run.interrupt(message);
        break;
      case 'set_model':
      case 'set_mode':
        run.setting(message);
        break;
      case 'stop':
        run.stop();
        break;
    }
  }

  return {
    send,
    /** The run is over: once ccd has acknowledged every message, the run is drained. */
    finish(): void {
      finished = true;
      settle();
    },
    /** Applies each whole line of `text` in order, and returns what follows the last one: a partial line. */
    read(connection: Connection, text: string): string {
      let start = 0;
      let end = text.indexOf('\n');
      if (end < 0) return text;
      const len = text.length;
      do {
        if (end > start) apply(connection, text.slice(start, end));
        start = end + 1;
        if (start >= len) return '';
        end = text.indexOf('\n', start);
      } while (end >= 0);
      return text.slice(start);
    },
    closed(connection: Connection): void {
      if (attacher === connection) {
        attacher = null;
        draining = false;
        attachGen += 1;
      }
    },
  };
}
