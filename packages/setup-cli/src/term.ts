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
  /** Next input line without its newline; null at end of input. Non-TTY only. `hide`: a TTY stdin does not echo
   * it (stdout piped to a log while a person types a password). */
  line(hide?: boolean): Promise<string | null>;
  raw(on: boolean): void;
}

/** `stdin`/`stdout`: the process's own; tests pass streams (a TTY test stream emits its own "keypress" events). */
export function nodeTerm(
  stdin: typeof process.stdin = process.stdin,
  // a literal, not process.stdout: scriptc cannot width-coerce a WriteStream into this record (SC2002)
  stdout: Pick<typeof process.stdout, "isTTY" | "write"> = {
    // the types say boolean, but it is undefined on a pipe, which a compiled boolean cannot hold
    isTTY: process.stdout.isTTY === true,
    write: (s: string) => process.stdout.write(s),
  },
): Term {
  // stdin and stdout both: a piped stdout means a log, keys would draw into it
  const tty = stdin.isTTY === true && stdout.isTTY === true;
  const color = tty && (process.env.NO_COLOR ?? "") === "" && process.env.TERM !== "dumb";
  const keys: Key[] = [];
  const keyWaiters: ((k: Key) => void)[] = [];
  const lines: string[] = [];
  const lineWaiters: ((l: string | null) => void)[] = [];
  let buf = "";
  let eof = false;
  let started = false;
  // a TTY stdin under a piped stdout: raw mode while a hidden line is read, so the OS does not echo it
  let hidden = false;
  const setRaw = (on: boolean): void => {
    try {
      stdin.setRawMode(on);
    } catch {
      // no raw mode: the line is echoed as before
    }
  };
  // consumes keys of the hidden line; returns what follows its end
  const hiddenChars = (s: string): string => {
    let i = 0;
    for (; i < s.length && hidden; i++) {
      const ch = s[i];
      if (ch === "\r" || ch === "\n") {
        hidden = false;
        setRaw(false);
        pushLine(buf);
        buf = "";
        if (ch === "\r" && s[i + 1] === "\n") i++;
      } else if (ch === "\u007f" || ch === "\b") {
        buf = buf.slice(0, -1);
      } else if (ch === "\u0003" || ch === "\u0004") {
        setRaw(false);
        stdout.write("\n");
        process.exit(130);
      } else {
        buf += ch;
      }
    }
    return s.slice(i);
  };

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
      // scriptc lowers emitKeypressEvents on process.stdin only (SC2020); a test stream emits "keypress" itself
      if (stdin === process.stdin) emitKeypressEvents(process.stdin);
      stdin.on("keypress", (str, key) => {
        pushKey({ name: key?.name ?? "", ch: str ?? "", ctrl: key?.ctrl === true });
      });
    } else {
      const dec = new TextDecoder();
      stdin.on("data", (chunk: Uint8Array) => {
        const s = dec.decode(chunk, { stream: true });
        // hiddenChars changes buf: read it only after the call
        const rest = hidden ? hiddenChars(s) : s;
        buf += rest;
        let i = buf.indexOf("\n");
        while (i >= 0) {
          pushLine(buf.slice(0, i).replace(/\r$/, ""));
          buf = buf.slice(i + 1);
          i = buf.indexOf("\n");
        }
      });
      stdin.on("end", () => {
        eof = true;
        if (buf !== "") pushLine(buf);
        buf = "";
        while (lineWaiters.length > 0) pushLine(null);
      });
    }
    stdin.resume();
  };

  return {
    tty,
    color,
    echo: stdin.isTTY !== true,
    write: (s) => {
      stdout.write(s);
    },
    key: () => {
      start();
      const k = keys.shift();
      return k ? Promise.resolve(k) : new Promise((resolve) => keyWaiters.push(resolve));
    },
    line: (hide) => {
      start();
      const l = lines.shift();
      if (l !== undefined) return Promise.resolve(l);
      if (eof) return Promise.resolve(null);
      if (hide === true && !tty && stdin.isTTY === true && buf === "") {
        hidden = true;
        setRaw(true);
      }
      return new Promise((resolve) => lineWaiters.push(resolve));
    },
    raw: (on) => {
      if (!tty) return;
      try {
        stdin.setRawMode(on);
      } catch {
        // a console that refuses raw mode still delivers keys line by line
      }
    },
  };
}

/** A non-TTY terminal over fixed input lines, for tests and scripted runs. */
export function memTerm(input: string[]): Term & { output: () => string; hidden: () => number } {
  let out = "";
  let hiddenReads = 0;
  const queue = input.slice();
  return {
    tty: false,
    color: false,
    echo: true,
    write: (s) => {
      out += s;
    },
    key: () => Promise.reject(new Error("memTerm has no keys")),
    line: (hide) => {
      if (hide === true) hiddenReads++;
      return Promise.resolve(queue.length > 0 ? (queue.shift() ?? null) : null);
    },
    raw: () => {},
    output: () => out,
    hidden: () => hiddenReads,
  };
}
