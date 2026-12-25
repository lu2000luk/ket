// Project config (`ket.config.ts`, written by `ket init`) and stored credentials (`ket login`).
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { CliError } from "./errors.ts";
import type { Model } from "./local/emulator.ts";

export interface KetConfig {
  /** the Ket server, e.g. https://ket.example.com */
  url?: string;
  /** `prj_` id */
  project?: string;
  /** env slug → `env_` id; `--env <slug>` looks it up here (a raw `env_` id works too) */
  environments?: Record<string, string>;
  defaultEnv?: string;
  /** scripts directory, relative to the config file (default `scripts`) */
  scripts?: string;
  /** what the local bridge emulator serves (`ket dev --local`, @ket/script-test) */
  dev?: {
    config?: Record<string, unknown>;
    models?: Model[];
    clients?: string[];
    flags?: Record<string, unknown>;
    users?: Record<string, Record<string, unknown>>;
    timezone?: string;
  };
}

export interface Project {
  /** directory holding ket.config.* */
  root: string;
  file: string | null;
  config: KetConfig;
  scriptsDir: string;
}

const NAMES = [
  "ket.config.ts",
  "ket.config.mts",
  "ket.config.mjs",
  "ket.config.js",
  "ket.config.json",
];

/** Finds ket.config.* in `from` or `from/ket`, then upwards. A missing config is an empty one rooted at `from`. */
export async function loadProject(from = process.cwd()): Promise<Project> {
  let dir = resolve(from);
  for (;;) {
    for (const d of [dir, join(dir, "ket")])
      for (const n of NAMES) {
        const f = join(d, n);
        if (existsSync(f)) {
          let config: KetConfig;
          try {
            config = n.endsWith(".json")
              ? (JSON.parse(readFileSync(f, "utf8")) as KetConfig)
              : (((await import(pathToFileURL(f).href)) as { default?: KetConfig }).default ?? {});
          } catch (e) {
            throw new CliError(
              `${f} cannot be loaded: ${(e as Error).message}`,
              n.endsWith(".json")
                ? "correct the JSON of the file"
                : `correct the file; node ${f} shows the line`,
            );
          }
          return { root: d, file: f, config, scriptsDir: join(d, config.scripts ?? "scripts") };
        }
      }
    const up = dirname(dir);
    if (up === dir) break;
    dir = up;
  }
  const root = resolve(from);
  return { root, file: null, config: {}, scriptsDir: join(root, "scripts") };
}

/** The `env_` id of `--env` (slug or id), else the default env. */
export function envId(p: Project, env?: string): string {
  const e = env ?? p.config.defaultEnv;
  if (!e)
    throw new CliError(
      "no environment is chosen",
      "pass --env <slug>, or set defaultEnv in ket.config.ts",
    );
  if (e.startsWith("env_")) return e;
  const id = p.config.environments?.[e];
  if (!id)
    throw new CliError(
      `environment ${JSON.stringify(e)} is not in ket.config`,
      `add it to environments, or use one of: ${Object.keys(p.config.environments ?? {}).join(", ") || "(none yet)"}`,
    );
  return id;
}

// ───────── credentials ─────────
// shortcut: a 0600 JSON file under the user's config dir instead of the OS keychain (03 §15.1); a keychain needs a
// native module per OS. Swap `saveToken`/`readToken` when one is added.
export function credentialsPath(): string {
  const base =
    process.env.XDG_CONFIG_HOME ??
    (process.platform === "win32"
      ? (process.env.APPDATA ?? join(homedir(), "AppData", "Roaming"))
      : join(homedir(), ".config"));
  return join(base, "ket", "credentials.json");
}

type Creds = { hosts: Record<string, { token: string; saved_at: string }> };

function readCreds(): Creds {
  try {
    return JSON.parse(readFileSync(credentialsPath(), "utf8")) as Creds;
  } catch {
    return { hosts: {} };
  }
}

export function saveToken(url: string, token: string) {
  const c = readCreds();
  c.hosts[url.replace(/\/+$/, "")] = { token, saved_at: new Date().toISOString() };
  const f = credentialsPath();
  mkdirSync(dirname(f), { recursive: true });
  writeFileSync(f, `${JSON.stringify(c, null, 2)}\n`, { mode: 0o600 });
  try {
    chmodSync(f, 0o600);
  } catch {}
}

export function forgetToken(url: string): boolean {
  const c = readCreds();
  const k = url.replace(/\/+$/, "");
  if (!c.hosts[k]) return false;
  delete c.hosts[k];
  writeFileSync(credentialsPath(), `${JSON.stringify(c, null, 2)}\n`, { mode: 0o600 });
  return true;
}

/** `KET_TOKEN` (CI: a `ket_sat_` key) wins over the stored token of `url`. */
export function readToken(url: string): string | undefined {
  return process.env.KET_TOKEN || readCreds().hosts[url.replace(/\/+$/, "")]?.token;
}

export function serverUrl(p: Project, flag?: string): string {
  const u = flag ?? process.env.KET_URL ?? p.config.url;
  if (!u)
    throw new CliError(
      "no Ket server is set",
      "pass --url https://ket.example.com, or set KET_URL or url in ket.config.ts",
    );
  return u.replace(/\/+$/, "");
}
