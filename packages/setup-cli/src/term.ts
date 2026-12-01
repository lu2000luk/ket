// The terminal under the TUI kit: raw keys on a TTY, plain lines otherwise (piped stdin, CI, NO_COLOR logs).
import { emitKeypressEvents } from "node:readline";

export interface Key {
  name: string;
  ch: string;
  ctrl: boolean;
}

export interface Term {
  readonly tty: boolean;
  readonly color: boolean;
  /** Input is not echoed (piped stdin): prompts end their own line after reading. */
  readonly echo: boolean;
  write(s: string): void;
  /** Next key; TTY only. */
  key(): Promise<Key>;
  /** Next input line without its newline; null at end of input. Non-TTY only. */
  line(): Promise<string | null>;
  raw(on: boolean): void;
}

export function nodeTerm(): Term {
  // stdin and stdout both: a piped stdout means a log, keys would draw into it
  const tty = process.stdin.isTTY === true && process.stdout.isTTY === true;
  const color = tty && (process.env.NO_COLOR ?? "") === "" && process.env.TERM !== "dumb";
  const keys: Key[] = [];
  const keyWaiters: ((k: Key) => void)[] = [];
  const lines: string[] = [];
  const lineWaiters: ((l: string | null) => void)[] = [];
  let buf = "";
  let eof = false;
  let started = false;

  const pushKey = (k: Key): void => {
    const w = keyWaiters.shift();
    if (w) w(k);
    else keys.push(k);
  };
  const pushLine = (l: string | null): void => {
    const w = lineWaiters.shift();
    if (w) w(l);
    else if (l !== null) lines.push(l);
  };

  const start = (): void => {
    if (started) return;
    started = true;
    if (tty) {
      emitKeypressEvents(process.stdin);
      process.stdin.on("keypress", (str, key) => {
        pushKey({ name: key?.name ?? "", ch: str ?? "", ctrl: key?.ctrl === true });
      });
    } else {
      const dec = new TextDecoder();
      process.stdin.on("data", (chunk: Uint8Array) => {
        buf += dec.decode(chunk, { stream: true });
        let i = buf.indexOf("\n");
        while (i >= 0) {
          pushLine(buf.slice(0, i).replace(/\r$/, ""));
          buf = buf.slice(i + 1);
          i = buf.indexOf("\n");
        }
      });
      process.stdin.on("end", () => {
        eof = true;
        if (buf !== "") pushLine(buf);
        buf = "";
        while (lineWaiters.length > 0) pushLine(null);
      });
    }
    process.stdin.resume();
  };

  return {
    tty,
    color,
    echo: process.stdin.isTTY !== true,
    write: (s) => {
      process.stdout.write(s);
    },
    key: () => {
      start();
      const k = keys.shift();
      return k ? Promise.resolve(k) : new Promise((resolve) => keyWaiters.push(resolve));
    },
    line: () => {
      start();
      const l = lines.shift();
      if (l !== undefined) return Promise.resolve(l);
      if (eof) return Promise.resolve(null);
      return new Promise((resolve) => lineWaiters.push(resolve));
    },
    raw: (on) => {
      if (!tty) return;
      try {
        process.stdin.setRawMode(on);
      } catch {
        // a console that refuses raw mode still delivers keys line by line
      }
    },
  };
}

/** A non-TTY terminal over fixed input lines, for tests and scripted runs. */
export function memTerm(input: string[]): Term & { output: () => string } {
  let out = "";
  const queue = input.slice();
  return {
    tty: false,
    color: false,
    echo: true,
    write: (s) => {
      out += s;
    },
    key: () => Promise.reject(new Error("memTerm has no keys")),
    line: () => Promise.resolve(queue.length > 0 ? (queue.shift() ?? null) : null),
    raw: () => {},
    output: () => out,
  };
}
