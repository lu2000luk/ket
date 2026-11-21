// `@ket/js/node`: the server client, compressing with zstd from node:zlib, with request scopes on
// AsyncLocalStorage, an optional file-backed queue, crash handlers (06 §2.1) and shutdown hooks.
import { AsyncLocalStorage } from "node:async_hooks";
import { readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { gunzipSync } from "node:zlib";
import { nodeZip } from "./node-zip.ts";
import {
  createServerClient,
  type KetServer,
  type Persist,
  type PersistedQueue,
  type RequestScope,
  type ServerFlagsOptions,
  type ServerOptions,
} from "./server.ts";
import type { CrashOptions } from "./server-crash.ts";

export type * from "./server.ts";
export { crashRequest, LIB_VERSION, requestMeta } from "./server.ts";
export { mintUserToken } from "./token.ts";

export interface NodeServerOptions extends ServerOptions {
  /** `rulesPath`: a rules file (`ket flags export`, JSON or gzipped JSON) for offline use. */
  flags?: false | (ServerFlagsOptions & { rulesPath?: string });
  /**
   * A file that holds the queue across restarts (SDK_SPEC §4: "memory on servers, a file optionally"):
   * rewritten at most every 250 ms and at shutdown, read back at init. One file per process.
   */
  queuePath?: string;
  /** Flush on `beforeExit` (the event loop ran dry). Default true. */
  flushOnExit?: boolean;
}

export interface KetNodeServer extends KetServer {
  /**
   * On each signal (default SIGTERM and SIGINT): `shutdown(timeoutMs)` (default 10 s), then the
   * signal is raised again so the process ends as it would have, unless another listener handles
   * it. Returns a function that removes the handlers.
   */
  handleSignals(o?: { signals?: NodeJS.Signals[]; timeoutMs?: number }): () => void;
}

/** Reads a rules file once; a missing or malformed file throws at init. */
const readRules = (path: string) => {
  const b = readFileSync(path);
  return JSON.parse((b[0] === 0x1f && b[1] === 0x8b ? gunzipSync(b) : b).toString("utf8"));
};

/** The queue snapshot as a JSON file, written to a temporary name and renamed over the old one. */
export function fileQueue(path: string, log: (...a: unknown[]) => void = () => {}): Persist {
  return {
    load() {
      try {
        const j = JSON.parse(readFileSync(path, "utf8"));
        return j?.v === 1 ? (j as PersistedQueue) : null;
      } catch (e) {
        if ((e as { code?: string }).code !== "ENOENT")
          log("queue file unreadable; starting empty", e);
        return null;
      }
    },
    save(q) {
      try {
        writeFileSync(`${path}.tmp`, JSON.stringify({ v: 1, ...q }));
        renameSync(`${path}.tmp`, path);
      } catch (e) {
        log("queue file write failed; events stay in memory", e);
      }
    },
  };
}

const MAX_SOURCE = 1024 * 1024;
const SOURCES = 50;

/** Source lines of local files for crash context; null for URLs, missing or big files. */
function sourceReader() {
  const cache = new Map<string, string[] | null>();
  return (p: string): string[] | null => {
    if (cache.has(p)) return cache.get(p) ?? null;
    let lines: string[] | null = null;
    try {
      const file = p.startsWith("file://") ? fileURLToPath(p) : p;
      if (/^[a-z]+:\/\//i.test(file) || file.startsWith("node:")) throw new Error("not a file");
      if (statSync(file).size <= MAX_SOURCE) lines = readFileSync(file, "utf8").split(/\r?\n/);
    } catch {
      lines = null;
    }
    cache.set(p, lines);
    if (cache.size > SOURCES) cache.delete(cache.keys().next().value as string);
    return lines;
  };
}

/** What `installCrashHandlers` needs of `process` (a fake in tests). */
export type ProcessLike = Pick<NodeJS.Process, "on" | "off" | "listenerCount" | "exit">;

const EXIT_WAIT = 2000;

/**
 * The uncaught-error handlers (06 §2.1). Node's default mode turns an unhandled rejection into an
 * uncaught exception (origin `unhandledRejection`), so one listener sees both; `"capture"` adds an
 * `unhandledRejection` listener that keeps the process alive. Returns the uninstaller.
 */
export function installCrashHandlers(
  ket: KetServer,
  o: CrashOptions,
  proc: ProcessLike = process,
): () => void {
  const onUncaught = (err: unknown, origin?: string) => {
    ket.captureException(err, {
      handled: false,
      level: "fatal",
      mechanism: origin === "unhandledRejection" ? "onunhandledrejection" : "onuncaughtexception",
    });
    if (o.exit === false || proc.listenerCount("uncaughtException") > 1) return;
    // Node would print the error and exit 1; do the same once the crash is out (or 2 s passed).
    const done = () => {
      console.error(err);
      proc.exit(1);
    };
    const t = setTimeout(done, EXIT_WAIT);
    void ket.flush().finally(() => {
      clearTimeout(t);
      done();
    });
  };
  const onRejection = (reason: unknown) => {
    ket.captureException(reason, {
      handled: false,
      level: "error",
      mechanism: "onunhandledrejection",
    });
  };
  proc.on("uncaughtException", onUncaught);
  if (o.unhandledRejections === "capture") proc.on("unhandledRejection", onRejection);
  return () => {
    proc.off("uncaughtException", onUncaught);
    proc.off("unhandledRejection", onRejection);
  };
}

export const init = (key: `ket_sk_${string}`, o: NodeServerOptions): KetNodeServer => {
  const f = o.flags;
  const flags = f && { ...f, ...(f.rulesPath ? { rules: readRules(f.rulesPath) } : {}) };
  const log = (...a: unknown[]) => {
    if (o.debug) console.log("[ket]", ...a);
  };
  const ket = createServerClient(
    key,
    { ...o, flags },
    {
      lib: "ket-node",
      zip: nodeZip,
      scope: new AsyncLocalStorage<RequestScope>(),
      ...(o.queuePath ? { persist: fileQueue(o.queuePath, log) } : {}),
      crash: {
        platform: "node",
        contexts: {
          runtime: { name: "node", version: process.versions.node },
          os: { name: process.platform, arch: process.arch },
        },
        readSource: sourceReader(),
      },
    },
  );
  const offs: (() => void)[] = [];
  if (o.crashes !== false && o.crashes?.uncaught !== false)
    offs.push(installCrashHandlers(ket, o.crashes ?? {}));
  if (o.flushOnExit !== false) {
    // a flush that finds nothing schedules nothing, so the next beforeExit lets the process end
    const onExit = () => void ket.flush();
    process.on("beforeExit", onExit);
    offs.push(() => process.off("beforeExit", onExit));
  }
  const shutdown = ket.shutdown;
  return Object.assign(ket, {
    async shutdown(ms?: number) {
      for (const off of offs.splice(0)) off();
      await shutdown(ms);
    },
    handleSignals(s: { signals?: NodeJS.Signals[]; timeoutMs?: number } = {}) {
      const signals = s.signals ?? ["SIGTERM", "SIGINT"];
      const handlers = signals.map((sig) => {
        const h = () => {
          off();
          void ket.shutdown(s.timeoutMs ?? 10_000).finally(() => {
            if (process.listenerCount(sig) === 0) process.kill(process.pid, sig);
          });
        };
        process.on(sig, h);
        return [sig, h] as const;
      });
      const off = () => {
        for (const [sig, h] of handlers) process.off(sig, h);
      };
      offs.push(off);
      return off;
    },
  });
};
