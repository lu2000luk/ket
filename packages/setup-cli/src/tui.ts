// consola-like prompts and status lines over a Term (11 §12.1): select with arrows and type-to-filter, confirm,
// text with a grey default and inline validation, masked password, spinners, ✔ ✖ ⚠ ℹ lines. Without a TTY every
// prompt is a numbered or plain line read from stdin, and nothing is colored.
import type { Key, Term } from "./term.ts";

/** A failure for the person at the terminal: what happened and why (`message`), and what to do about it (`fix`). */
export class SetupError extends Error {
  exit: number;
  fix: string;
  constructor(message: string, exit: number, fix: string) {
    super(message);
    this.exit = exit;
    this.fix = fix;
  }
  /** as `ket-setup` prints it after the ✖ */
  get text(): string {
    return this.fix === "" ? this.message : `${this.message}\n  Fix: ${this.fix}`;
  }
}

export interface Choice {
  value: string;
  label: string;
  hint?: string;
}

export type Validate = (value: string) => string | null;

export interface Ui {
  readonly tty: boolean;
  select(message: string, choices: Choice[], def?: string): Promise<string>;
  confirm(message: string, def: boolean): Promise<boolean>;
  text(message: string, opts?: { def?: string; validate?: Validate }): Promise<string>;
  password(message: string, opts?: { validate?: Validate }): Promise<string>;
  spin<T>(label: string, fn: (update: (label: string) => void) => Promise<T>): Promise<T>;
  ok(message: string): void;
  fail(message: string): void;
  warn(message: string): void;
  info(message: string): void;
  say(message: string): void;
}

const ESC = "\u001b[";
const FRAMES = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];

const isEnter = (k: Key): boolean => k.name === "return" || k.name === "enter";

export function makeUi(t: Term): Ui {
  const paint = (code: string) => (s: string) => (t.color ? `${ESC}${code}m${s}${ESC}0m` : s);
  const grey = paint("90");
  const cyan = paint("36");
  const green = paint("32");
  const red = paint("31");
  const yellow = paint("33");
  const bold = paint("1");

  const line = (s: string): void => t.write(`${s}\n`);
  const done = (message: string, answer: string): void =>
    line(`${green("✔")} ${message} ${grey("·")} ${cyan(answer)}`);

  const key = async (): Promise<Key> => {
    const k = await t.key();
    if (k.ctrl && (k.name === "c" || k.name === "d")) {
      t.raw(false);
      t.write(`${ESC}?25h\n`);
      throw new SetupError("cancelled", 130, "");
    }
    return k;
  };

  const readLine = async (secret = false): Promise<string> => {
    const l = await t.line(secret);
    // never echo the answer itself: it may be a password (a hidden line's newline is not echoed either)
    if (t.echo || secret) t.write("\n");
    if (l === null) {
      throw new SetupError(
        "no answer: the input ended before the last question",
        2,
        "run ket-setup in a terminal, pass --yes for the defaults, or --bill bill.toml for an unattended install",
      );
    }
    // a secret keeps its spaces, as in TTY mode
    return secret ? l : l.trim();
  };

  // one line of input on a TTY: printable keys, backspace, enter; `mask` hides it
  const edit = async (prefix: string, def: string, mask: boolean): Promise<string> => {
    let value = "";
    const draw = (): void => {
      const shown = mask ? "•".repeat(value.length) : value;
      t.write(`\r${ESC}2K${prefix}${value === "" && def !== "" ? grey(def) : shown}`);
    };
    t.raw(true);
    draw();
    for (;;) {
      const k = await key();
      if (isEnter(k)) break;
      if (k.name === "backspace") value = value.slice(0, -1);
      else if (k.ch.length === 1 && k.ch >= " " && !k.ctrl) value += k.ch;
      draw();
    }
    t.raw(false);
    t.write(`\r${ESC}2K`);
    return value === "" ? def : value;
  };

  const numbered = async (message: string, choices: Choice[], start: number): Promise<string> => {
    line(`? ${message}`);
    choices.forEach((c, i) => {
      const hint = c.hint ? ` - ${c.hint}` : "";
      line(`  ${i + 1}) ${c.label}${hint}${i === start ? " (default)" : ""}`);
    });
    for (;;) {
      t.write(`  [1-${choices.length}] `);
      const a = await readLine();
      if (a === "") return choices[start].value;
      const n = Number(a);
      const hit =
        Number.isInteger(n) && n >= 1 && n <= choices.length
          ? choices[n - 1]
          : choices.find((c) => c.value === a || c.label.toLowerCase() === a.toLowerCase());
      if (hit) return hit.value;
      line(`  ${red("✖")} pick a number from 1 to ${choices.length}`);
    }
  };

  const select = async (message: string, choices: Choice[], def?: string): Promise<string> => {
    const start = Math.max(
      0,
      choices.findIndex((c) => c.value === def),
    );
    if (!t.tty) return numbered(message, choices, start);
    let filter = "";
    let idx = start;
    let drawn = 0;
    t.raw(true);
    t.write(`${ESC}?25l`);
    for (;;) {
      const shown = choices.filter((c) => c.label.toLowerCase().includes(filter.toLowerCase()));
      if (idx >= shown.length) idx = Math.max(0, shown.length - 1);
      const help = filter === "" ? "(↑↓ enter, type to filter)" : `filter: ${filter}`;
      let s = drawn > 0 ? `${ESC}${drawn}A\r${ESC}J` : "";
      s += `${cyan("?")} ${bold(message)} ${grey(help)}\n`;
      shown.forEach((c, i) => {
        const label = i === idx ? `${cyan("❯")} ${cyan(c.label)}` : `  ${c.label}`;
        s += `${label}${c.hint ? ` ${grey(c.hint)}` : ""}\n`;
      });
      if (shown.length === 0) s += `  ${grey("no match")}\n`;
      drawn = 1 + Math.max(shown.length, 1);
      t.write(s);
      const k = await key();
      const n = shown.length;
      if (k.name === "up") idx = n > 0 ? (idx - 1 + n) % n : 0;
      else if (k.name === "down") idx = n > 0 ? (idx + 1) % n : 0;
      else if (isEnter(k) && n > 0) {
        t.raw(false);
        t.write(`${ESC}${drawn}A\r${ESC}J${ESC}?25h`);
        done(message, shown[idx].label);
        return shown[idx].value;
      } else if (k.name === "backspace") {
        filter = filter.slice(0, -1);
        idx = 0;
      } else if (k.ch.length === 1 && k.ch > " " && !k.ctrl) {
        filter += k.ch;
        idx = 0;
      }
    }
  };

  const confirm = async (message: string, def: boolean): Promise<boolean> => {
    const hint = def ? "(Y/n)" : "(y/N)";
    for (;;) {
      let a: string;
      if (t.tty) {
        t.raw(true);
        t.write(`${cyan("?")} ${bold(message)} ${grey(hint)} `);
        const k = await key();
        t.raw(false);
        t.write(`\r${ESC}2K`);
        a = isEnter(k) ? "" : k.ch;
      } else {
        t.write(`? ${message} ${hint} `);
        a = await readLine();
      }
      const v = a.toLowerCase();
      if (v === "" || v === "y" || v === "yes" || v === "n" || v === "no") {
        const yes = v === "" ? def : v.startsWith("y");
        if (t.tty) done(message, yes ? "yes" : "no");
        return yes;
      }
      line(`  ${red("✖")} answer y or n`);
    }
  };

  const ask = async (message: string, def: string, mask: boolean, validate?: Validate) => {
    for (;;) {
      let v: string;
      if (t.tty) {
        v = await edit(`${cyan("?")} ${bold(message)} `, def, mask);
      } else {
        t.write(`? ${message}${def !== "" && !mask ? ` [${def}]` : ""} `);
        const a = await readLine(mask);
        v = a === "" ? def : a;
      }
      const error = validate ? validate(v) : null;
      if (error === null) {
        if (t.tty) done(message, mask ? "•".repeat(Math.min(v.length, 12)) : v);
        return v;
      }
      line(`  ${red("✖")} ${error}`);
    }
  };

  return {
    tty: t.tty,
    select,
    confirm,
    text: (message, opts) => ask(message, opts?.def ?? "", false, opts?.validate),
    password: (message, opts) => ask(message, "", true, opts?.validate),
    spin(label, fn) {
      return spinWith(t, cyan, green, red, label, fn);
    },
    ok: (m) => line(`${green("✔")} ${m}`),
    fail: (m) => line(`${red("✖")} ${m}`),
    warn: (m) => line(`${yellow("⚠")} ${m}`),
    info: (m) => line(`${cyan("ℹ")} ${m}`),
    say: (m) => line(m),
  };
}

async function spinWith<T>(
  t: Term,
  cyan: (s: string) => string,
  green: (s: string) => string,
  red: (s: string) => string,
  label: string,
  fn: (update: (l: string) => void) => Promise<T>,
): Promise<T> {
  const line = (s: string): void => t.write(`${s}\n`);
  let current = label;
  let frame = 0;
  let timer: ReturnType<typeof setInterval> | undefined;
  if (t.tty) {
    t.write(`${ESC}?25l`);
    timer = setInterval(() => {
      frame = (frame + 1) % FRAMES.length;
      t.write(`\r${ESC}2K${cyan(FRAMES[frame])} ${current}`);
    }, 80);
  } else {
    line(`… ${label}`);
  }
  const stop = (): void => {
    if (timer !== undefined) clearInterval(timer);
    if (t.tty) t.write(`\r${ESC}2K${ESC}?25h`);
  };
  try {
    const result: T = await fn((l) => {
      current = l;
    });
    stop();
    line(`${green("✔")} ${current}`);
    return result;
  } catch (e) {
    stop();
    line(`${red("✖")} ${current}`);
    throw e;
  }
}
