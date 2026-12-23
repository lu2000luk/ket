// What an install is (every answer of 11 §12.3) and how it maps to Docker objects.

export const VERSION = "0.1.0";
export const IMAGE_REPO = "ghcr.io/lu2000luk/ket";

/** Database images run by ket-setup when the operator wants them in containers (pinned, 11 §12.3). */
export const IMAGES: Images = {
  clickhouse: "clickhouse/clickhouse-server:25.8.33.6",
  postgres: "postgres:17.12",
  libsql: "ghcr.io/tursodatabase/libsql-server:v0.24.33",
  dorisFe: "apache/doris:fe-4.1.5",
  dorisBe: "apache/doris:be-4.1.5",
};

export interface Images {
  clickhouse: string;
  postgres: string;
  libsql: string;
  dorisFe: string;
  dorisBe: string;
}

export const MIN_DOCKER_MAJOR = 24;
/** GiB Docker must have (--min-memory, --min-disk; 0 turns the check off). */
export const MIN_MEMORY_GIB = 1.5;
export const MIN_DISK_GIB = 5;
export const DORIS_MAP_COUNT = 2_000_000;
export const SECRETS_MOUNT = "/run/ket-secrets";

export type AnalyticsKind = "clickhouse" | "duckdb" | "doris";
export type AppDbKind = "sqlite" | "turso" | "postgres";

export interface Secret {
  value: string;
  source: "generated" | "pasted";
}

export interface Analytics {
  kind: AnalyticsKind;
  /** true: ket-setup runs it in containers (ClickHouse, Doris). */
  managed: boolean;
  /** ClickHouse: container memory limit (`4g`); Doris: unused. */
  memory: string;
  /** ClickHouse (existing): base URL without credentials or database. */
  url: string;
  user: string;
  database: string;
  cluster: string;
  /** Doris (existing): FE host; managed: the FE's fixed address. */
  host: string;
  queryPort: number;
  httpPort: number;
  replication: number;
  /** Doris (managed): the install network's /24 (FE .10, BE .11, others from .128/25). */
  subnet: string;
}

export interface AppDb {
  kind: AppDbKind;
  managed: boolean;
}

export interface Storage {
  /** volume: `<name>-data` created here; existing: a named volume that already exists; bind: a host directory. */
  kind: "volume" | "existing" | "bind";
  source: string;
}

/** The hidden `[docs]` table (30 §13.3): the docs site container next to Ket. Never asked; only a bill sets it. */
export interface Docs {
  enabled: boolean;
  /** `repo:tag`; the tag follows `[image] tag` unless `pinned`. */
  image: string;
  pinned: boolean;
  /** 0: not published; else `127.0.0.1:<port>` → 3000. */
  publishPort: number;
  memory: string;
  /** `DOCS_FEATURE_<NAME>` overrides. */
  features: Record<string, boolean>;
  /** DOCS_PUBLIC_URL; "" = the Ket public URL. */
  publicUrl: string;
  /** DOCS_EDIT_URL; "" = no edit links. */
  editUrl: string;
  /** DOCS_VERSIONS_URL; "" = no link to other versions. */
  versionsUrl: string;
}

/** The site's feature switches (apps/docs/app/features.ts; a test keeps the two lists equal). */
export const DOCS_FEATURES = [
  "search",
  "mcp",
  "llms",
  "markdown",
  "copy",
  "open_in",
  "try_it",
  "versions",
  "edit",
  "last_updated",
  "bundles",
  "feedback",
  "analytics",
] as const;

export const DOCS_PORT = 3000;

export interface Answers {
  name: string;
  image: string;
  analytics: Analytics;
  appDb: AppDb;
  storage: Storage;
  publicPort: number;
  adminPort: number;
  adminBind: "127.0.0.1" | "0.0.0.0";
  publishDb: boolean;
  publicUrl: string;
  /** Files of the secrets volume: `KET_*` vars Ket reads through KET_SECRETS_DIR, plus database bootstrap files. */
  secrets: Record<string, Secret>;
  /** Expert mode: non-secret KET_* values changed from their defaults. */
  env: Record<string, string>;
  /** Database images (IMAGES unless the bill pins others, 11 §12.5). */
  images: Images;
  /** First owner account, created once Ket is ready. */
  admin: { email: string; password: string } | null;
  /** The hidden `[docs]` table; only a bill sets it (the questions never ask, 30 §13.3). */
  docs?: Docs;
}

export function defaultAnalytics(kind: AnalyticsKind): Analytics {
  return {
    kind,
    managed: kind !== "duckdb",
    memory: "4g",
    url: "",
    user: kind === "doris" ? "root" : "ket",
    database: "ket",
    cluster: "",
    host: "",
    queryPort: 9030,
    httpPort: 8030,
    replication: 1,
    subnet: "172.28.0.0/24",
  };
}

export const names = (n: string) => ({
  network: n,
  ket: n,
  secrets: `${n}-secrets`,
  data: `${n}-data`,
  clickhouse: `${n}-clickhouse`,
  postgres: `${n}-postgres`,
  libsql: `${n}-libsql`,
  dorisFe: `${n}-doris-fe`,
  dorisBe: `${n}-doris-be`,
  docs: `${n}-docs`,
});

/** `a.b.c.0/24` → `a.b.c.` */
export const subnetPrefix = (subnet: string): string =>
  subnet.slice(0, subnet.lastIndexOf(".") + 1);

// --- validation (trust boundary: every value typed by the operator) ---------------------------------------------

export const validName = (v: string): string | null =>
  /^[a-z0-9][a-z0-9_.-]{0,39}$/.test(v)
    ? null
    : "lower-case letters, digits, '.', '_' or '-' (up to 40), starting with a letter or digit";

export const validPort = (v: string): string | null => {
  const n = Number(v);
  return Number.isInteger(n) && n >= 1 && n <= 65535 ? null : "a port from 1 to 65535";
};

export const validHttpUrl = (v: string): string | null =>
  /^https?:\/\/[^\s/?#@]+(:\d+)?(\/[^\s?#]*)?$/.test(v) ? null : "an http:// or https:// URL";

export const validHost = (v: string): string | null =>
  /^[A-Za-z0-9]([A-Za-z0-9.-]{0,252})$/.test(v) ? null : "a host name or IPv4 address";

export const validDbIdent = (v: string): string | null =>
  /^[A-Za-z_][A-Za-z0-9_]{0,62}$/.test(v) ? null : "letters, digits and _ (starting with a letter)";

export const validMemory = (v: string): string | null =>
  /^[1-9][0-9]*[mg]$/.test(v) ? null : "a size like 4g or 512m";

export const validSubnet = (v: string): string | null => {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.0\/24$/.exec(v);
  return m && [m[1], m[2], m[3]].every((o) => Number(o) <= 255)
    ? null
    : "an IPv4 /24 like 172.28.0.0/24";
};

/** A Docker image reference with a tag (`repo:tag`). */
export const validImage = (v: string): string | null =>
  /^[a-z0-9][a-z0-9.:/_-]*:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$/.test(v)
    ? null
    : "an image like repo:tag";

export const validEmail = (v: string): string | null =>
  /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(v) ? null : "an email address";

export const validAbsPath = (v: string): string | null =>
  /^(\/|[A-Za-z]:[\\/])[^,]*$/.test(v) ? null : "an absolute host path without ','";

/** Docker's own volume-name rule (existing volumes may use upper case). */
export const validVolume = (v: string): string | null =>
  /^[A-Za-z0-9][A-Za-z0-9_.-]*$/.test(v) ? null : "a Docker volume name";

/** `KET_SECRET_KEY_BASE`: 64+ bytes. */
export const validKeyBase = (v: string): string | null =>
  new TextEncoder().encode(v).length >= 64 ? null : "64 or more bytes";

/** `KET_ENCRYPTION_KEYS`: `kid:base64(32 bytes)`, comma list. */
export const validKeyring = (v: string): string | null => {
  const ok = v.split(",").every((item) => {
    const m = /^([A-Za-z0-9_-]{1,32}):([A-Za-z0-9+/]{43}=)$/.exec(item.trim());
    return m !== null;
  });
  return ok && v.trim() !== "" ? null : "kid:base64(32 bytes), comma separated (k1:…=)";
};

/** Expert-mode vars that carry credentials go to the secrets volume, never into `-e` or the bill. */
export const isSecretVar = (name: string): boolean =>
  /PASSWORD|SECRET|TOKEN|_KEYS$|_KEY_BASE$/.test(name) ||
  [
    "KET_SMTP_URL",
    "KET_VALKEY_URL",
    "KET_KMS_URI",
    "KET_APP_DB_URL",
    "KET_APP_DB_READ_URL",
    "KET_JOBS_DB_URL",
    "KET_CH_READ_URL",
    "KET_DORIS_READ_URL",
  ].includes(name);
