// bill.toml (11 §12.4): every choice of an install, never a secret. A secret is `{ secret = "<FILE>", source = … }`,
// the file of that name in the install's secrets volume. `toBill` and `fromBill` round-trip an Answers (secret
// values and the owner account excluded).

import { billKey } from "./bill-keys.ts";
import {
  type AnalyticsKind,
  type Answers,
  type AppDbKind,
  type Docs,
  defaultAnalytics,
  IMAGES,
  names,
  type Secret,
  validAbsPath,
  validDbIdent,
  validHost,
  validHttpUrl,
  validImage,
  validMemory,
  validName,
  validPort,
  validSubnet,
  validVolume,
} from "./model.ts";
import {
  parseToml,
  TomlError,
  type TomlTable,
  type TomlValue,
  tomlKey,
  tomlString,
} from "./toml.ts";
import { SetupError } from "./tui.ts";

const BILL_DOCS = "docs/reference/bill-toml.md lists every key";

export const SCHEMA = 1;

/** `repo:tag` → [repo, tag] (a registry port's colon is before the last `/`). */
export function splitImage(image: string): [string, string] {
  const i = image.lastIndexOf(":");
  return i > image.lastIndexOf("/") ? [image.slice(0, i), image.slice(i + 1)] : [image, "latest"];
}

/** Where each known secret file is written in the bill; any other file is a `[env]` entry. */
const SECRET_KEYS: Record<string, [string, string]> = {
  KET_SECRET_KEY_BASE: ["ket", "secret_key_base"],
  KET_ENCRYPTION_KEYS: ["ket", "encryption_keys"],
  KET_CH_PASSWORD: ["analytics", "password"],
  KET_DORIS_PASSWORD: ["analytics", "password"],
  KET_APP_DB_URL: ["app_db", "url"],
  "postgres-password": ["app_db", "password"],
  "libsql-jwt-key.pem": ["app_db", "jwt_key"],
};

const SECRET_FILE = /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$/;

type Line = [
  string,
  (
    | string
    | number
    | boolean
    | { ref: string; source: string }
    | { switches: Record<string, boolean> }
  ),
];

export function toBill(a: Answers, setupVersion: string, date: string): string {
  const n = names(a.name);
  const an = a.analytics;
  const ref = (file: string): Line[1] => ({ ref: file, source: a.secrets[file].source });
  const sections: Record<string, Line[]> = {
    image: [],
    network: [["name", n.network]],
    ket: [],
    storage: [],
    analytics: [],
    app_db: [],
    env: [],
  };
  const [repo, tag] = splitImage(a.image);
  sections.image.push(["repo", repo], ["tag", tag]);
  sections.ket.push(
    ["container", n.ket],
    ["public_url", a.publicUrl],
    ["public_port", a.publicPort],
    ["admin_port", a.adminPort],
    ["admin_bind", a.adminBind],
    ["publish_db_ports", a.publishDb],
    ["secrets_volume", n.secrets],
  );
  sections.storage.push(["kind", a.storage.kind], ["source", a.storage.source]);
  const A = sections.analytics;
  A.push(["kind", an.kind]);
  if (an.kind !== "duckdb") A.push(["managed", an.managed]);
  if (an.kind === "clickhouse" && an.managed) {
    A.push(
      ["image", a.images.clickhouse],
      ["container", n.clickhouse],
      ["volume", n.clickhouse],
      ["memory", an.memory],
    );
  } else if (an.kind === "clickhouse") {
    A.push(["url", an.url], ["user", an.user], ["database", an.database], ["cluster", an.cluster]);
  } else if (an.kind === "doris") {
    if (an.managed) {
      A.push(["fe_image", a.images.dorisFe], ["be_image", a.images.dorisBe], ["subnet", an.subnet]);
    } else {
      A.push(["host", an.host], ["query_port", an.queryPort], ["http_port", an.httpPort]);
      A.push(["user", an.user]);
    }
    A.push(["database", an.database], ["replication", an.replication]);
  }
  const D = sections.app_db;
  D.push(["kind", a.appDb.kind]);
  if (a.appDb.kind !== "sqlite") D.push(["managed", a.appDb.managed]);
  if (a.appDb.managed && a.appDb.kind === "postgres") {
    D.push(["image", a.images.postgres], ["container", n.postgres], ["volume", n.postgres]);
  }
  if (a.appDb.managed && a.appDb.kind === "turso") {
    D.push(["image", a.images.libsql], ["container", n.libsql], ["volume", n.libsql]);
  }
  for (const file of Object.keys(a.secrets).sort()) {
    const at = SECRET_KEYS[file];
    if (at) sections[at[0]].push([at[1], ref(file)]);
    else sections.env.push([file, ref(file)]);
  }
  for (const k of Object.keys(a.env).sort()) sections.env.push([k, a.env[k]]);
  if (a.docs) {
    const d = a.docs;
    const [docsRepo, docsTag] = splitImage(d.image);
    sections.docs = [
      ["enabled", d.enabled],
      ["image", docsRepo],
    ];
    if (d.pinned) sections.docs.push(["tag", docsTag]);
    sections.docs.push(
      ["container", n.docs],
      ["publish_port", d.publishPort],
      ["memory", d.memory],
    );
    if (Object.keys(d.features).length > 0)
      sections.docs.push(["features", { switches: d.features }]);
    if (d.publicUrl !== "") sections.docs.push(["public_url", d.publicUrl]);
    if (d.editUrl !== "") sections.docs.push(["edit_url", d.editUrl]);
    if (d.versionsUrl !== "") sections.docs.push(["versions_url", d.versionsUrl]);
  }

  const fmt = (v: Line[1]): string => {
    if (typeof v === "string") return tomlString(v);
    if (typeof v === "number" || typeof v === "boolean") return String(v);
    if ("switches" in v)
      return `{ ${Object.entries(v.switches)
        .map(([k, on]) => `${tomlKey(k)} = ${on}`)
        .join(", ")} }`;
    return `{ secret = ${tomlString(v.ref)}, source = ${tomlString(v.source)} }`;
  };
  const out = [
    `# Written by ket-setup ${setupVersion} on ${date}. No secrets: they live in the Docker volume ${n.secrets}.`,
    `schema = ${SCHEMA}`,
    `name = ${tomlString(a.name)}`,
  ];
  for (const [table, lines] of Object.entries(sections)) {
    if (table === "env" && lines.length === 0) continue;
    out.push("", `[${table}]`);
    for (const [k, v] of lines) out.push(`${tomlKey(k)} = ${fmt(v)}`);
  }
  return `${out.join("\n")}\n`;
}

/** A table of the bill with typed, validated reads; `done` rejects keys nobody read (typos). Every key read must be in
 * BILL_KEYS (bill-keys.ts), whose defaults and value lists apply unless a call passes its own. */
function reader(root: TomlTable, table: string, required: boolean) {
  const raw = table === "" ? root : root[table];
  if (raw === undefined && required)
    throw new SetupError(
      `bill.toml: [${table}] is missing`,
      2,
      `add a [${table}] table; ${BILL_DOCS}`,
    );
  if (raw !== undefined && (typeof raw !== "object" || Array.isArray(raw)))
    throw new SetupError(
      `bill.toml: ${table} must be a table`,
      2,
      `write it as [${table}] with its keys below; ${BILL_DOCS}`,
    );
  const t = (raw ?? {}) as TomlTable;
  const used = new Set<string>();
  const where = (k: string) => (table === "" ? k : `[${table}] ${k}`);
  const fail = (k: string, msg: string): never => {
    throw new SetupError(`bill.toml: ${where(k)}: ${msg}`, 2, `correct ${where(k)}; ${BILL_DOCS}`);
  };
  const get = (k: string): TomlValue | undefined => {
    billKey(table, k);
    used.add(k);
    return t[k];
  };
  const fallback = (k: string) => billKey(table, k).default;
  const r = {
    keys: () => Object.keys(t),
    str(k: string, def?: string, validate?: (v: string) => string | null): string {
      const v = get(k);
      const d = def ?? fallback(k);
      if (v === undefined && typeof d === "string") return d;
      if (typeof v !== "string") return fail(k, "a string is required");
      const e = validate ? validate(v) : null;
      return e === null ? v : fail(k, e);
    },
    int(k: string, def?: number, validate?: (v: string) => string | null): number {
      const v = get(k);
      const d = def ?? fallback(k);
      if (v === undefined && typeof d === "number") return d;
      if (typeof v !== "number") return fail(k, "an integer is required");
      const e = validate ? validate(String(v)) : null;
      return e === null ? v : fail(k, e);
    },
    bool(k: string, def?: boolean): boolean {
      const v = get(k);
      const d = def ?? fallback(k);
      if (v === undefined && typeof d === "boolean") return d;
      return typeof v === "boolean" ? v : fail(k, "true or false");
    },
    oneOf<T extends string>(k: string): T {
      const values = billKey(table, k).values ?? [];
      const v = r.str(k);
      return values.includes(v) ? (v as T) : fail(k, `one of ${values.join(", ")}`);
    },
    /** A derived name: shown in the bill, must match the install name. */
    fixed(k: string, want: string): string {
      const v = get(k);
      if (v !== undefined && v !== want) fail(k, `must be ${want} (derived from the install name)`);
      return want;
    },
    /** `want`: the only file name Ket and the containers read for this role. */
    secretRef(k: string, want: string, required = false): [string, Secret] | null {
      const v = get(k);
      if (v === undefined) return required ? fail(k, `the ${want} secret is required`) : null;
      if (typeof v !== "object" || Array.isArray(v)) return fail(k, "{ secret = …, source = … }");
      const extra = Object.keys(v).filter((x) => x !== "secret" && x !== "source");
      if (extra.length > 0) fail(k, `unknown field ${extra[0]}`);
      const file = v.secret;
      const source = v.source ?? "pasted";
      if (typeof file !== "string" || !SECRET_FILE.test(file)) fail(k, "secret: a file name");
      if (file !== want) fail(k, `secret: must be ${want}`);
      if (source !== "generated" && source !== "pasted") fail(k, "source: generated or pasted");
      return [file as string, { value: "", source: source as Secret["source"] }];
    },
    /** An inline table of booleans whose names are the key's `values` (the site's feature switches). */
    switches(k: string): Record<string, boolean> {
      const v = get(k);
      if (v === undefined) return {};
      if (typeof v !== "object" || Array.isArray(v))
        return fail(k, "an inline table { name = true, … }");
      const allowed = billKey(table, k).values ?? [];
      const out: Record<string, boolean> = {};
      for (const [name, on] of Object.entries(v)) {
        if (!allowed.includes(name))
          fail(k, `unknown switch ${name} (one of ${allowed.join(", ")})`);
        if (typeof on !== "boolean") fail(k, `${name}: true or false`);
        out[name] = on as boolean;
      }
      return out;
    },
    done(): void {
      for (const k of Object.keys(t)) if (!used.has(k)) fail(k, "unknown key");
    },
  };
  return r;
}

/** Parses and validates a bill (trust boundary: an edited file). Secret values are "" (they live in the volume). */
export function fromBill(text: string): Answers {
  let root: TomlTable;
  try {
    root = parseToml(text);
  } catch (e) {
    if (e instanceof TomlError)
      throw new SetupError(
        `bill.toml: ${e.message}`,
        2,
        "correct the line named above: text values need quotes, and each key stands once per table",
      );
    throw e;
  }
  const top = reader(root, "", true);
  if (top.int("schema", 0) !== SCHEMA)
    throw new SetupError(
      `bill.toml: schema must be ${SCHEMA}`,
      2,
      `set schema = ${SCHEMA}, or use the ket-setup version that wrote this bill`,
    );
  const name = top.str("name", undefined, validName);
  const tables = ["image", "network", "ket", "storage", "analytics", "app_db", "env", "docs"];
  const n = names(name);
  const secrets: Record<string, Secret> = {};
  const addSecret = (s: [string, Secret] | null): void => {
    if (s) secrets[s[0]] = s[1];
  };

  const img = reader(root, "image", true);
  const repo = img.str("repo", undefined, validRepo);
  const tag = img.str("tag", undefined, validTag);
  img.done();

  const net = reader(root, "network", false);
  net.fixed("name", n.network);
  net.done();

  const k = reader(root, "ket", true);
  k.fixed("container", n.ket);
  k.fixed("secrets_volume", n.secrets);
  const publicPort = k.int("public_port", undefined, validPort);
  const adminPort = k.int("admin_port", undefined, validPort);
  const adminBind = k.oneOf<"127.0.0.1" | "0.0.0.0">("admin_bind");
  const publishDb = k.bool("publish_db_ports");
  const publicUrl = k.str("public_url", `http://localhost:${publicPort}`, validHttpUrl);
  addSecret(k.secretRef("secret_key_base", "KET_SECRET_KEY_BASE", true));
  addSecret(k.secretRef("encryption_keys", "KET_ENCRYPTION_KEYS", true));
  k.done();

  const st = reader(root, "storage", false);
  const skind = st.oneOf<"volume" | "existing" | "bind">("kind");
  const source =
    skind === "volume"
      ? st.fixed("source", n.data)
      : st.str("source", undefined, skind === "bind" ? validAbsPath : validVolume);
  st.done();

  const images = { ...IMAGES };
  const an = reader(root, "analytics", true);
  const kind = an.oneOf<AnalyticsKind>("kind");
  const analytics = defaultAnalytics(kind);
  if (kind !== "duckdb") analytics.managed = an.bool("managed");
  if (kind === "clickhouse" && analytics.managed) {
    images.clickhouse = an.str("image", images.clickhouse, validImage);
    an.fixed("container", n.clickhouse);
    an.fixed("volume", n.clickhouse);
    analytics.memory = an.str("memory", undefined, validMemory);
  } else if (kind === "clickhouse") {
    analytics.url = an.str("url", undefined, validHttpUrl);
    analytics.user = an.str("user", "default");
    analytics.database = an.str("database", undefined, validDbIdent);
    analytics.cluster = an.str("cluster");
  } else if (kind === "doris") {
    if (analytics.managed) {
      images.dorisFe = an.str("fe_image", images.dorisFe, validImage);
      images.dorisBe = an.str("be_image", images.dorisBe, validImage);
      analytics.subnet = an.str("subnet", analytics.subnet, validSubnet);
      analytics.host = `${analytics.subnet.slice(0, analytics.subnet.lastIndexOf(".") + 1)}10`;
    } else {
      analytics.host = an.str("host", undefined, validHost);
      analytics.queryPort = an.int("query_port", undefined, validPort);
      analytics.httpPort = an.int("http_port", undefined, validPort);
      analytics.user = an.str("user", "root");
    }
    analytics.database = an.str("database", undefined, validDbIdent);
    analytics.replication = an.int("replication", undefined, (v) =>
      /^[1-9]$/.test(v) ? null : "1 to 9",
    );
  }
  if (kind !== "duckdb") {
    const file = kind === "clickhouse" ? "KET_CH_PASSWORD" : "KET_DORIS_PASSWORD";
    addSecret(an.secretRef("password", file, analytics.managed));
  }
  an.done();

  const db = reader(root, "app_db", false);
  const appKind = db.oneOf<AppDbKind>("kind");
  const appManaged = appKind !== "sqlite" && db.bool("managed");
  if (appManaged && appKind === "postgres") {
    images.postgres = db.str("image", images.postgres, validImage);
    db.fixed("container", n.postgres);
    db.fixed("volume", n.postgres);
    addSecret(db.secretRef("password", "postgres-password", true));
  }
  if (appManaged && appKind === "turso") {
    images.libsql = db.str("image", images.libsql, validImage);
    db.fixed("container", n.libsql);
    db.fixed("volume", n.libsql);
    addSecret(db.secretRef("jwt_key", "libsql-jwt-key.pem", true));
  }
  if (appKind !== "sqlite") addSecret(db.secretRef("url", "KET_APP_DB_URL", true));
  db.done();

  const ev = reader(root, "env", false);
  const env: Record<string, string> = {};
  for (const key of ev.keys()) {
    if (!/^KET_[A-Z0-9_]+$/.test(key))
      throw new SetupError(
        `bill.toml: [env] ${key}: not a KET_* name`,
        2,
        "keep only KET_* variables in [env]; docs/reference/env-vars.md lists them",
      );
    if (key === "KET_DOCS_UPSTREAM")
      throw new SetupError(
        `bill.toml: [env] ${key}: set by the [docs] table`,
        2,
        `remove ${key} from [env] and set enabled = true in [docs]`,
      );
    const raw = (root.env as TomlTable)[key];
    if (typeof raw === "string") {
      ev.str(key);
      env[key] = raw;
    } else addSecret(ev.secretRef(key, key));
  }
  ev.done();

  const docs = readDocs(root, n.docs, repo, tag);

  for (const t of Object.keys(root)) {
    if (!["schema", "name", ...tables].includes(t))
      throw new SetupError(
        `bill.toml: unknown key ${t}`,
        2,
        `remove ${t} or fix its spelling; ${BILL_DOCS}`,
      );
  }

  return {
    name,
    image: `${repo}:${tag}`,
    analytics,
    appDb: { kind: appKind, managed: appManaged },
    storage: { kind: skind, source },
    publicPort,
    adminPort,
    adminBind,
    publishDb,
    publicUrl,
    secrets,
    env,
    images,
    admin: null,
    ...(docs === null ? {} : { docs }),
  };
}

const validRepo = (v: string): string | null =>
  /^[a-z0-9][a-z0-9.:/_-]*$/.test(v) ? null : "an image repository";
const validTag = (v: string): string | null =>
  /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$/.test(v) ? null : "an image tag";

/** The hidden `[docs]` table (30 §13.3); null when absent. The image tag follows Ket's unless `tag` pins it. */
function readDocs(root: TomlTable, container: string, repo: string, tag: string): Docs | null {
  if (root.docs === undefined) return null;
  const d = reader(root, "docs", false);
  d.fixed("container", container);
  const pinned = d.keys().includes("tag");
  const docs: Docs = {
    enabled: d.bool("enabled"),
    image: `${d.str("image", `${repo}-docs`, validRepo)}:${d.str("tag", tag, validTag)}`,
    pinned,
    publishPort: d.int("publish_port", undefined, (v) => (v === "0" ? null : validPort(v))),
    memory: d.str("memory", undefined, validMemory),
    features: d.switches("features"),
    publicUrl: d.str("public_url", "", (v) => (v === "" ? null : validHttpUrl(v))),
    editUrl: d.str("edit_url", undefined, (v) => (v === "" ? null : validHttpUrl(v))),
    versionsUrl: d.str("versions_url", undefined, (v) => (v === "" ? null : validHttpUrl(v))),
  };
  d.done();
  return docs;
}

/** Replaces the `[image] tag` of a bill's text, keeping everything else (upgrade); a pinned `[docs] tag` stays. */
export function setBillTag(text: string, tag: string): string {
  const at = text.search(/^[ \t]*\[image\]/m);
  if (at < 0) return text;
  const next = text.slice(at + 1).search(/^[ \t]*\[/m);
  const end = next < 0 ? text.length : at + 1 + next;
  const table = text
    .slice(at, end)
    .replace(/^(\s*tag\s*=\s*)("[^"\n]*"|'[^'\n]*')/m, `$1${tomlString(tag)}`);
  return text.slice(0, at) + table + text.slice(end);
}
