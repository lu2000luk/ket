import type { KpkEvent } from "@ket/wire";
import { b64, storage, unb64 } from "./util.ts";

/**
 * A frozen batch: the encoded frame next to its logical events (SDK_SPEC.md §4). The bytes have
 * no IDENTITY section: user tokens are added in memory at send time and never persisted.
 */
export interface Frame {
  id: string;
  /** Epoch ms when the batch was frozen; the 7-day retry cap counts from here. */
  created: number;
  events: KpkEvent[];
  bytes: Uint8Array;
  codec: number;
  /** The SDK_STATS delta written into the frame, handed back to the counters if it is dropped. */
  stats: Record<string, number> | null;
}

export interface Store {
  /** True when events must carry explicit uuids (no atomic freeze). */
  explicit: boolean;
  /** Appends an event; resolves to how many oldest events the persisted-size cap dropped. */
  put(ev: KpkEvent): Promise<number>;
  /** The oldest unfrozen events, with their keys. */
  pending(max: number): Promise<{ keys: number[]; events: KpkEvent[] }>;
  count(): Promise<number>;
  /** Moves the events under `keys` into a frame in one step; false if any is already gone. */
  freeze(keys: number[], f: Frame): Promise<boolean>;
  frames(): Promise<Frame[]>;
  /** Replaces one frame by zero or more (acknowledge, drop, split, re-encode) in one step; throws if the write failed. */
  replace(id: string, next: Frame[]): Promise<void>;
  clear(): Promise<void>;
}

export const MAX_EVENTS = 10_000;
export const MAX_BYTES = 5 * 1024 * 1024;
export interface Caps {
  events: number;
  bytes: number;
}
const CAPS: Caps = { events: MAX_EVENTS, bytes: MAX_BYTES };

const evSize = (e: KpkEvent) => JSON.stringify(e).length;
const frSize = (f: Frame) => f.bytes.length + f.events.length * 64;

interface St {
  seq: number;
  ev: [key: number, e: KpkEvent, sz: number][];
  fr: Frame[];
}

/** Memory queue; `run` is the one place state is read and written, so subclasses can persist. */
export class MemStore implements Store {
  explicit = true;
  st: St = { seq: 0, ev: [], fr: [] };
  private caps: Caps;
  constructor(caps: Caps = CAPS) {
    this.caps = caps;
  }

  protected run<T>(f: (s: St) => T): T {
    return f(this.st);
  }

  private trim(s: St): number {
    let n = s.ev.length + s.fr.reduce((a, f) => a + f.events.length, 0);
    let bytes = s.ev.reduce((a, e) => a + e[2], 0) + s.fr.reduce((a, f) => a + frSize(f), 0);
    let dropped = 0;
    while ((n > this.caps.events || bytes > this.caps.bytes) && (s.fr.length || s.ev.length)) {
      const f = s.fr.shift();
      if (f) {
        n -= f.events.length;
        bytes -= frSize(f);
        dropped += f.events.length;
      } else {
        const e = s.ev.shift() as St["ev"][number];
        n--;
        bytes -= e[2];
        dropped++;
      }
    }
    return dropped;
  }

  async put(ev: KpkEvent) {
    return this.run((s) => {
      s.ev.push([++s.seq, ev, evSize(ev)]);
      return this.trim(s);
    });
  }
  async pending(max: number) {
    return this.run((s) => {
      const p = s.ev.slice(0, max);
      return { keys: p.map((e) => e[0]), events: p.map((e) => e[1]) };
    });
  }
  async count() {
    return this.run((s) => s.ev.length);
  }
  async freeze(keys: number[], f: Frame) {
    return this.run((s) => {
      const set = new Set(keys);
      if (s.ev.filter((e) => set.has(e[0])).length !== set.size) return false;
      s.ev = s.ev.filter((e) => !set.has(e[0]));
      s.fr.push(f);
      return true;
    });
  }
  async frames() {
    return this.run((s) => [...s.fr].sort((a, b) => a.created - b.created));
  }
  async replace(id: string, next: Frame[]) {
    this.run((s) => {
      const i = s.fr.findIndex((f) => f.id === id);
      s.fr.splice(i < 0 ? s.fr.length : i, i < 0 ? 0 : 1, ...next);
    });
  }
  async clear() {
    this.run((s) => {
      s.ev = [];
      s.fr = [];
    });
  }
}

type Wire = Omit<St, "fr"> & { fr: (Omit<Frame, "bytes"> & { bytes: string })[] };

/**
 * The localStorage fallback: one key holds events and frames, so a freeze is a single `setItem`,
 * and every operation re-reads it, so tabs share one queue.
 * shortcut: O(queue size) per write; it only runs where IndexedDB is unavailable.
 */
export class LsStore extends MemStore {
  private ls = storage("localStorage");
  private name: string;
  /** Events the quota fallback dropped since the last put; reported by put as dropped. */
  private lost = 0;
  constructor(name: string, caps?: Caps) {
    super(caps);
    this.name = name;
  }

  protected override run<T>(f: (s: St) => T): T {
    const raw = this.ls.get(this.name);
    if (raw) {
      try {
        const j = JSON.parse(raw) as Wire;
        this.st = { ...j, fr: j.fr.map((x) => ({ ...x, bytes: unb64(x.bytes) })) };
      } catch {
        this.st = { seq: 0, ev: [], fr: [] };
      }
    }
    const out = f(this.st);
    const save = () =>
      this.ls.set(
        this.name,
        JSON.stringify({ ...this.st, fr: this.st.fr.map((x) => ({ ...x, bytes: b64(x.bytes) })) }),
      );
    // Quota exceeded: drop the oldest half of the unfrozen events once and try again.
    if (!save()) {
      const half = Math.ceil(this.st.ev.length / 2);
      this.st.ev = this.st.ev.slice(half);
      this.lost += half;
      if (!save()) this.lost += this.st.ev.length;
    }
    return out;
  }

  override async put(ev: KpkEvent) {
    const n = await super.put(ev);
    const lost = this.lost;
    this.lost = 0;
    return n + lost;
  }
}

const req = <T>(r: IDBRequest<T>) =>
  new Promise<T>((res, rej) => {
    r.onsuccess = () => res(r.result);
    r.onerror = () => rej(r.error);
  });
const done = (t: IDBTransaction) =>
  new Promise<boolean>((res) => {
    t.oncomplete = () => res(true);
    t.onabort = t.onerror = () => res(false);
  });

interface Rec {
  e: KpkEvent;
  sz: number;
}

/** IndexedDB queue: events and frames live in two stores, and a freeze is one transaction. */
export async function openIdb(name: string, caps: Caps = CAPS): Promise<Store> {
  const db = await new Promise<IDBDatabase>((res, rej) => {
    const r = indexedDB.open(name, 1);
    r.onupgradeneeded = () => {
      r.result.createObjectStore("events", { autoIncrement: true });
      r.result.createObjectStore("frames", { keyPath: "id" });
    };
    r.onsuccess = () => res(r.result);
    r.onerror = () => rej(r.error);
    r.onblocked = () => rej(new Error("blocked"));
  });
  // Estimates, re-read from the database whenever they exceed a cap.
  let n = 0;
  let bytes = 0;
  const measure = async () => {
    const t = db.transaction(["events", "frames"]);
    const [recs, frames] = await Promise.all([
      req(t.objectStore("events").getAll() as IDBRequest<Rec[]>),
      req(t.objectStore("frames").getAll() as IDBRequest<Frame[]>),
    ]);
    n = recs.length + frames.reduce((a, f) => a + f.events.length, 0);
    bytes = recs.reduce((a, r) => a + r.sz, 0) + frames.reduce((a, f) => a + frSize(f), 0);
    return frames;
  };
  await measure();
  const over = () => n > caps.events || bytes > caps.bytes;

  const trim = async () => {
    const frames = await measure();
    if (!over()) return 0;
    const t = db.transaction(["events", "frames"], "readwrite");
    const fs = t.objectStore("frames");
    let dropped = 0;
    for (const f of frames.sort((a, b) => a.created - b.created)) {
      if (!over()) break;
      fs.delete(f.id);
      n -= f.events.length;
      bytes -= frSize(f);
      dropped += f.events.length;
    }
    const cur = t.objectStore("events").openCursor();
    await new Promise<void>((res) => {
      cur.onsuccess = () => {
        const c = cur.result;
        if (!c || !over()) return res();
        n--;
        bytes -= (c.value as Rec).sz;
        dropped++;
        c.delete();
        c.continue();
      };
      cur.onerror = () => res();
    });
    await done(t);
    return dropped;
  };

  return {
    explicit: false,
    async put(ev) {
      const sz = evSize(ev);
      const t = db.transaction("events", "readwrite");
      t.objectStore("events").add({ e: ev, sz } satisfies Rec);
      if (!(await done(t))) return 1; // aborted (quota): the event is lost, and counted as dropped
      n++;
      bytes += sz;
      return over() ? trim() : 0;
    },
    async pending(max) {
      const s = db.transaction("events").objectStore("events");
      const [keys, recs] = await Promise.all([
        req(s.getAllKeys(undefined, max)),
        req(s.getAll(undefined, max) as IDBRequest<Rec[]>),
      ]);
      return { keys: keys as number[], events: recs.map((r) => r.e) };
    },
    count: () => req(db.transaction("events").objectStore("events").count()),
    async freeze(keys, f) {
      const t = db.transaction(["events", "frames"], "readwrite");
      const es = t.objectStore("events");
      const have = await Promise.all(keys.map((k) => req(es.count(k))));
      if (have.some((c) => c !== 1)) {
        t.abort();
        return false;
      }
      for (const k of keys) es.delete(k);
      t.objectStore("frames").put(f);
      if (!(await done(t))) return false;
      bytes += frSize(f) - f.events.reduce((a, e) => a + evSize(e), 0);
      return true;
    },
    async frames() {
      const f = await req(
        db.transaction("frames").objectStore("frames").getAll() as IDBRequest<Frame[]>,
      );
      return f.sort((a, b) => a.created - b.created);
    },
    async replace(id, next) {
      const t = db.transaction("frames", "readwrite");
      const s = t.objectStore("frames");
      const old = await req(s.get(id) as IDBRequest<Frame | undefined>);
      s.delete(id);
      for (const f of next) s.put(f);
      if (!(await done(t))) throw new Error(`could not replace frame ${id}`);
      n += next.reduce((a, f) => a + f.events.length, 0) - (old?.events.length ?? 0);
      bytes += next.reduce((a, f) => a + frSize(f), 0) - (old ? frSize(old) : 0);
    },
    async clear() {
      const t = db.transaction(["events", "frames"], "readwrite");
      t.objectStore("events").clear();
      t.objectStore("frames").clear();
      await done(t);
      n = bytes = 0;
    },
  };
}
