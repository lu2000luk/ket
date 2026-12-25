// The questions of 11 §12.3 step 4, in order. Each existing database gets a connection test before moving on.
import { ENV_GROUPS } from "./env-catalog.ts";
import {
  type Analytics,
  type AnalyticsKind,
  type Answers,
  type AppDb,
  type AppDbKind,
  DORIS_MAP_COUNT,
  defaultAnalytics,
  IMAGES,
  isSecretVar,
  names,
  type Secret,
  type Storage,
  validAbsPath,
  validDbIdent,
  validEmail,
  validHost,
  validHttpUrl,
  validKeyBase,
  validKeyring,
  validMemory,
  validName,
  validPort,
  validSubnet,
  validVolume,
} from "./model.ts";
import { genKeyBase, genKeyring, genPassword, managedAppSecrets } from "./secrets.ts";
import type { Choice, Ui } from "./tui.ts";

/** A connection check run against what the operator typed: null = ok, else why it failed. */
export type ConnCheck =
  | { kind: "clickhouse"; url: string; user: string; password: string }
  | { kind: "doris"; host: string; queryPort: number; httpPort: number }
  | { kind: "app"; url: string };

export interface AskCtx {
  ui: Ui;
  image: string;
  /** --name, when given (skips the question). */
  name?: string;
  expert: boolean;
  /** Docker's memory in bytes (0 when unknown, e.g. --dry-run). */
  memBytes: number;
  check: (c: ConnCheck) => Promise<string | null>;
  /** `vm.max_map_count` as a container sees it (null when unknown). */
  mapCount: () => Promise<number | null>;
  /** Why a host port cannot be published (with its fix), or null; absent: not asked (--dry-run). */
  portProblem?: (host: string, port: number) => Promise<string | null>;
  /** `ket-setup restore`: no owner account question (the backup has its members). */
  restore?: boolean;
}

/** Settings ket-setup itself decides; expert mode does not offer them. */
const MANAGED = new Set([
  // derived from the hidden [docs] table, never asked (30 §13.3)
  "KET_DOCS_UPSTREAM",
  "KET_SECRET_KEY_BASE",
  "KET_ENCRYPTION_KEYS",
  "KET_CH_PASSWORD",
  "KET_CH_URL",
  "KET_CH_USER",
  "KET_PUBLIC_URL",
  "KET_HTTP_HOST_PORT",
  "KET_ADMIN_HOST_PORT",
  "KET_HTTP_PORT",
  "KET_ADMIN_PORT",
  "KET_DATA_DIR",
  "KET_SECRETS_DIR",
  "KET_APP_DB_URL",
  "KET_AUTO_MIGRATE",
  "KET_STORAGE_URL",
  "KET_ANALYTICS_DB",
  "KET_DUCKDB_PATH",
  "KET_DORIS_URL",
  "KET_DORIS_HTTP_URL",
  "KET_DORIS_USER",
  "KET_DORIS_PASSWORD",
  "KET_DORIS_REPLICATION",
]);

const num = (s: string): number => Number(s);

/** 50 % of Docker's memory, whole GiB, at least 1g; 4g when unknown. */
export function halfMemory(bytes: number): string {
  if (bytes <= 0) return "4g";
  return `${Math.max(1, Math.floor(bytes / 2 / 1024 ** 3))}g`;
}

async function loopCheck(ui: Ui, ctx: AskCtx, c: ConnCheck, what: string): Promise<boolean> {
  const error = await ui.spin(`Connecting to ${what}`, () => ctx.check(c));
  if (error === null) return true;
  ui.fail(`${what}: ${error}`);
  return !(await ui.confirm("Change the connection details?", true));
}

async function askAnalytics(ctx: AskCtx, secrets: Record<string, Secret>): Promise<Analytics> {
  const { ui } = ctx;
  for (;;) {
    const kind = (await ui.select(
      "Analytics database",
      [
        { value: "clickhouse", label: "ClickHouse", hint: "default, scales out" },
        { value: "duckdb", label: "DuckDB", hint: "embedded, single container" },
        { value: "doris", label: "Doris", hint: "Apache Doris (MySQL protocol)" },
      ],
      "clickhouse",
    )) as AnalyticsKind;
    const a = defaultAnalytics(kind);
    if (kind === "duckdb") return a;
    const running = await ui.select(
      "Is it already running?",
      [
        { value: "no", label: "No", hint: "run it in containers" },
        { value: "yes", label: "Yes", hint: "connect to it" },
      ],
      "no",
    );
    a.managed = running === "no";
    if (kind === "clickhouse" && a.managed) {
      a.memory = await ui.text("ClickHouse memory limit", {
        def: halfMemory(ctx.memBytes),
        validate: validMemory,
      });
      secrets.KET_CH_PASSWORD = { value: genPassword(), source: "generated" };
      return a;
    }
    if (kind === "clickhouse") {
      for (;;) {
        a.url = await ui.text("ClickHouse URL", {
          def: "http://host.docker.internal:8123",
          validate: validHttpUrl,
        });
        a.user = await ui.text("ClickHouse user", { def: "default" });
        const pw = await ui.password("ClickHouse password (empty for none)");
        a.database = await ui.text("Database", { def: "ket", validate: validDbIdent });
        a.cluster = await ui.text("Cluster (empty for none)", { def: "" });
        if (pw !== "") secrets.KET_CH_PASSWORD = { value: pw, source: "pasted" };
        else delete secrets.KET_CH_PASSWORD;
        const url = `${a.url.replace(/\/+$/, "")}/${a.database}`;
        const c: ConnCheck = { kind: "clickhouse", url, user: a.user, password: pw };
        if (await loopCheck(ui, ctx, c, "ClickHouse")) return a;
      }
    }
    if (a.managed) {
      const count = await ctx.mapCount();
      if (count !== null && count < DORIS_MAP_COUNT) {
        ui.warn(`vm.max_map_count is ${count}; Doris BEs need ${DORIS_MAP_COUNT} or more.`);
        ui.say("  Raise it on the Docker host (ket-setup never changes the host):");
        ui.say(`    Linux:           sudo sysctl -w vm.max_map_count=${DORIS_MAP_COUNT}`);
        ui.say(
          `    Docker Desktop:  wsl -d docker-desktop sysctl -w vm.max_map_count=${DORIS_MAP_COUNT}`,
        );
        if (!(await ui.confirm("Continue with Doris anyway?", false))) continue;
      }
      a.subnet = await ui.text("Subnet of the install network (Doris needs fixed addresses)", {
        def: a.subnet,
        validate: validSubnet,
      });
      a.host = `${a.subnet.slice(0, a.subnet.lastIndexOf(".") + 1)}10`;
      secrets.KET_DORIS_PASSWORD = { value: genPassword(), source: "generated" };
      return a;
    }
    for (;;) {
      a.host = await ui.text("Doris FE host", { def: "host.docker.internal", validate: validHost });
      a.queryPort = num(await ui.text("Query port", { def: "9030", validate: validPort }));
      a.httpPort = num(await ui.text("HTTP port", { def: "8030", validate: validPort }));
      a.user = await ui.text("Doris user", { def: "root" });
      const pw = await ui.password("Doris password (empty for none)");
      a.database = await ui.text("Database", { def: "ket", validate: validDbIdent });
      a.replication = num(
        await ui.text("Replication (replication_num of every Ket table)", {
          def: "1",
          validate: (v) => (/^[1-9]$/.test(v) ? null : "1 to 9"),
        }),
      );
      if (pw !== "") secrets.KET_DORIS_PASSWORD = { value: pw, source: "pasted" };
      else delete secrets.KET_DORIS_PASSWORD;
      const c: ConnCheck = {
        kind: "doris",
        host: a.host,
        queryPort: a.queryPort,
        httpPort: a.httpPort,
      };
      if (await loopCheck(ui, ctx, c, "Doris")) return a;
    }
  }
}

async function askAppDb(
  ctx: AskCtx,
  name: string,
  secrets: Record<string, Secret>,
): Promise<AppDb> {
  const { ui } = ctx;
  const kind = (await ui.select(
    "App database",
    [
      { value: "sqlite", label: "SQLite file", hint: "default, in the data volume" },
      { value: "turso", label: "Turso", hint: "libSQL server" },
      { value: "postgres", label: "Postgres", hint: "Postgres 17 or AlloyDB" },
    ],
    "sqlite",
  )) as AppDbKind;
  if (kind === "sqlite") return { kind, managed: false };
  const running = await ui.select(
    "Is it already running?",
    [
      { value: "no", label: "No", hint: "run it in a container" },
      { value: "yes", label: "Yes", hint: "connect to it" },
    ],
    "no",
  );
  if (running === "no") {
    Object.assign(secrets, managedAppSecrets(kind, name));
    return { kind, managed: true };
  }
  for (;;) {
    let url: string;
    if (kind === "turso") {
      const base = await ui.text("Turso URL", {
        validate: (v) => (/^libsql:\/\/[^\s?#]+$/.test(v) ? null : "libsql://<db>-<org>.turso.io"),
      });
      const token = await ui.password("Auth token", {
        validate: (v) => (v.trim() === "" ? "the database's auth token" : null),
      });
      url = `${base}?authToken=${encodeURIComponent(token.trim())}`;
    } else {
      const host = await ui.text("Postgres host", {
        def: "host.docker.internal",
        validate: validHost,
      });
      const port = await ui.text("Port", { def: "5432", validate: validPort });
      const db = await ui.text("Database", { def: "ket", validate: validDbIdent });
      const user = await ui.text("User", { def: "ket" });
      const pw = await ui.password("Password");
      const tls = await ui.select(
        "TLS",
        [
          { value: "require", label: "require" },
          { value: "disable", label: "disable", hint: "only on a private network" },
        ],
        "require",
      );
      const cred = `${encodeURIComponent(user)}${pw === "" ? "" : `:${encodeURIComponent(pw)}`}`;
      url = `postgres://${cred}@${host}:${port}/${db}${tls === "require" ? "?ssl=true" : ""}`;
    }
    secrets.KET_APP_DB_URL = { value: url, source: "pasted" };
    if (await loopCheck(ui, ctx, { kind: "app", url }, kind === "turso" ? "Turso" : "Postgres")) {
      return { kind, managed: false };
    }
  }
}

async function askSecret(
  ui: Ui,
  label: string,
  gen: () => string,
  validate: (v: string) => string | null,
): Promise<Secret> {
  const how = await ui.select(
    label,
    [
      { value: "generate", label: "Generate" },
      { value: "paste", label: "Paste" },
    ],
    "generate",
  );
  if (how === "generate") return { value: gen(), source: "generated" };
  return {
    value: await ui.password(`Paste the ${label.toLowerCase()}`, { validate }),
    source: "pasted",
  };
}

async function askStorage(ctx: AskCtx, name: string): Promise<Storage> {
  const { ui } = ctx;
  const choices: Choice[] = [
    { value: "volume", label: `Docker volume ${name}-data`, hint: "default" },
    { value: "existing", label: "An existing named volume" },
  ];
  if (ctx.expert) choices.push({ value: "bind", label: "A host directory (bind mount)" });
  const kind = await ui.select(
    "Storage (data volume: app DB file, WAL, objects)",
    choices,
    "volume",
  );
  if (kind === "existing") {
    const source = await ui.text("Volume name", { validate: validVolume });
    return { kind, source };
  }
  if (kind === "bind") {
    return { kind, source: await ui.text("Host directory", { validate: validAbsPath }) };
  }
  return { kind: "volume", source: names(name).data };
}

/** A port nobody uses yet: a busy one says who holds it and is asked for again. */
async function askPort(
  ctx: AskCtx,
  label: string,
  def: number,
  host: string,
  taken?: number,
): Promise<number> {
  let next = def;
  for (;;) {
    const port = num(
      await ctx.ui.text(label, {
        def: String(next),
        validate: (v) =>
          validPort(v) ?? (num(v) === taken ? `${v} is the public port: another one` : null),
      }),
    );
    const problem = ctx.portProblem ? await ctx.portProblem(host, port) : null;
    if (problem === null) return port;
    ctx.ui.fail(problem);
    next = port < 65535 ? port + 1 : def;
    if (next === taken) next++;
  }
}

/** The first owner account, or null when the answer is no. */
export async function askOwner(ui: Ui): Promise<Answers["admin"]> {
  if (!(await ui.confirm("Create the first owner account once Ket is up?", true))) return null;
  const email = await ui.text("Owner email", { validate: validEmail });
  const password = await ui.password("Owner password (12+ characters)", {
    validate: (v) => (v.length >= 12 ? null : "12 or more characters"),
  });
  return { email, password };
}

async function askExpert(ui: Ui, analytics: AnalyticsKind, secrets: Record<string, Secret>) {
  const env: Record<string, string> = {};
  for (const g of ENV_GROUPS) {
    const vars = g.vars.filter(
      (v) =>
        !MANAGED.has(v.name) &&
        !(v.name.startsWith("KET_CH_") && analytics !== "clickhouse") &&
        !(v.name.startsWith("KET_DORIS_") && analytics !== "doris") &&
        !(v.name.startsWith("KET_DUCKDB_") && analytics !== "duckdb"),
    );
    if (vars.length === 0) continue;
    if (!(await ui.confirm(`Change ${g.group} settings? (${vars.length})`, false))) continue;
    for (const v of vars) {
      if (v.help !== "") ui.info(v.help);
      if (isSecretVar(v.name)) {
        const value = await ui.password(`${v.name} (empty keeps it unset)`);
        if (value !== "") secrets[v.name] = { value, source: "pasted" };
        continue;
      }
      const value = await ui.text(v.name, { def: v.def });
      if (value !== v.def && value !== "") env[v.name] = value;
    }
  }
  return env;
}

export async function ask(ctx: AskCtx): Promise<Answers> {
  const { ui } = ctx;
  const secrets: Record<string, Secret> = {};
  const name =
    ctx.name ??
    (await ui.text("Install name (prefix of every container, volume and network)", {
      def: "ket",
      validate: validName,
    }));
  const analytics = await askAnalytics(ctx, secrets);
  const appDb = await askAppDb(ctx, name, secrets);
  secrets.KET_SECRET_KEY_BASE = await askSecret(ui, "Secret key base", genKeyBase, validKeyBase);
  secrets.KET_ENCRYPTION_KEYS = await askSecret(ui, "Encryption keyring", genKeyring, validKeyring);
  const storage = await askStorage(ctx, name);
  const publicPort = await askPort(ctx, "Public port", 8080, "");
  // checked on loopback, the default: "all interfaces" is checked again before anything is created
  const adminPort = await askPort(
    ctx,
    "Admin port",
    publicPort === 9090 ? 9091 : 9090,
    "127.0.0.1",
    publicPort,
  );
  const adminBind = (await ui.select(
    "Admin port reachable from",
    [
      { value: "127.0.0.1", label: "This host only (127.0.0.1)", hint: "default" },
      { value: "0.0.0.0", label: "All interfaces" },
    ],
    "127.0.0.1",
  )) as "127.0.0.1" | "0.0.0.0";
  const anyManagedDb = analytics.managed || appDb.managed;
  const publishDb = anyManagedDb
    ? await ui.confirm("Publish the database ports on 127.0.0.1?", false)
    : false;
  const publicUrl = await ui.text("Public URL", {
    def: `http://localhost:${publicPort}`,
    validate: validHttpUrl,
  });
  const expert = ctx.expert || (await ui.confirm("Expert settings?", false));
  const env = expert ? await askExpert(ui, analytics.kind, secrets) : {};
  const admin = ctx.restore ? null : await askOwner(ui);
  return {
    name,
    image: ctx.image,
    analytics,
    appDb,
    storage,
    publicPort,
    adminPort,
    adminBind,
    publishDb,
    publicUrl,
    secrets,
    env,
    images: { ...IMAGES },
    admin,
  };
}

/** The summary screen (row 12): every choice, secrets only as generated / pasted. */
export function summary(a: Answers): string[] {
  const an = a.analytics;
  const where = (managed: boolean) => (managed ? "in containers" : "existing");
  const analytics =
    an.kind === "duckdb"
      ? "DuckDB (embedded)"
      : an.kind === "clickhouse"
        ? `ClickHouse, ${where(an.managed)}${an.managed ? `, memory ${an.memory}` : `, ${an.url}/${an.database}`}`
        : `Doris, ${where(an.managed)}, ${an.managed ? `subnet ${an.subnet}` : `${an.host}:${an.queryPort}`}`;
  const app =
    a.appDb.kind === "sqlite"
      ? "SQLite file in the data volume"
      : `${a.appDb.kind}, ${where(a.appDb.managed)}`;
  const storage =
    a.storage.kind === "bind" ? `host directory ${a.storage.source}` : `volume ${a.storage.source}`;
  const lines = [
    `Install      ${a.name}  (image ${a.image})`,
    `Analytics    ${analytics}`,
    `App DB       ${app}`,
    `Storage      ${storage}`,
    `Ports        public ${a.publicPort}, admin ${a.adminBind}:${a.adminPort}${a.publishDb ? ", database ports on 127.0.0.1" : ""}`,
    `Public URL   ${a.publicUrl}`,
  ];
  for (const k of Object.keys(a.secrets).sort())
    lines.push(`Secret       ${k}: ${a.secrets[k].source}`);
  for (const k of Object.keys(a.env).sort()) lines.push(`Setting      ${k}=${a.env[k]}`);
  if (a.docs)
    lines.push(
      `Docs site    ${a.docs.enabled ? `${a.docs.image} at ${a.publicUrl.replace(/\/+$/, "")}/docs` : "off"}`,
    );
  lines.push(
    `Owner        ${a.admin ? a.admin.email : "not created (run ket admin create later)"}`,
  );
  return lines;
}
