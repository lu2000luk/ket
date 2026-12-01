// The only way ket-setup touches the host: the docker CLI (11 §12.3). Secrets reach docker on stdin or through
// the child's environment (`-e NAME` without a value), never on argv.
import { spawn } from "node:child_process";

export interface RunResult {
  code: number;
  out: string;
  err: string;
}

export interface RunOpts {
  /** Written to the child's stdin, then closed. */
  input?: string;
  /** Extra environment for the docker process (values referenced by `-e NAME`). */
  env?: Record<string, string>;
  /** Called per stdout line as it arrives (pull progress). */
  onLine?: (line: string) => void;
}

export type Docker = (args: string[], opts?: RunOpts) => Promise<RunResult>;

export function realDocker(bin = "docker"): Docker {
  return (args, opts) =>
    new Promise((resolve) => {
      const env: Record<string, string | undefined> = { ...process.env, ...(opts?.env ?? {}) };
      const child = spawn(bin, args, { stdio: ["pipe", "pipe", "pipe"], env });
      const dec = new TextDecoder();
      const decErr = new TextDecoder();
      let out = "";
      let err = "";
      let pending = "";
      child.stdout?.on("data", (d: Uint8Array) => {
        const s = dec.decode(d, { stream: true });
        out += s;
        if (opts?.onLine) {
          pending += s;
          const parts = pending.split(/\r?\n|\r/);
          pending = parts.pop() ?? "";
          for (const p of parts) opts.onLine(p);
        }
      });
      child.stderr?.on("data", (d: Uint8Array) => {
        err += decErr.decode(d, { stream: true });
      });
      child.on("error", (e: Error) => resolve({ code: 127, out, err: `${bin}: ${e.message}` }));
      child.on("close", (code: number | null) => resolve({ code: code ?? 1, out, err }));
      // a child that died before reading its stdin must not crash the CLI (EPIPE)
      child.stdin?.on("error", () => {});
      if (opts?.input !== undefined) child.stdin?.write(opts.input);
      child.stdin?.end();
    });
}

/** Quotes one argument for display as a POSIX shell word. */
export function shellWord(a: string): string {
  return /^[A-Za-z0-9_./:=@,+%-]+$/.test(a) ? a : `'${a.replaceAll("'", `'"'"'`)}'`;
}

export function commandLine(args: string[]): string {
  return ["docker", ...args].map(shellWord).join(" ");
}
