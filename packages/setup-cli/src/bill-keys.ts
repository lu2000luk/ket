// The key table of bill.toml (30 §5.2, #601): every table and key `fromBill` accepts, with its type, default,
// derived value, allowed values and meaning. `fromBill` reads keys only through it (an unlisted key is a bug, not a
// user error) and takes defaults and value lists from it; scripts/gen-bill-doc.ts writes the tables of
// docs/reference/bill-toml.md and docs/reference/data/bill.json from it.
import { DOCS_FEATURES, IMAGES } from "./model.ts";

export interface BillTable {
  /** "" = the top level */
  table: string;
  required: boolean;
  /** one paragraph after the table in the reference */
  note?: string;
}

export interface BillKey {
  table: string;
  key: string;
  type: "string" | "integer" | "boolean" | "secret ref" | "inline table";
  /** true, or the condition it is required under */
  required?: true | string;
  /** the value when absent (as written in TOML, strings unquoted) */
  default?: string | number | boolean;
  /** shown instead of `default` when the default is computed */
  defaultText?: string;
  /** a value derived from `name`: written for reading only, must match */
  derived?: string;
  values?: readonly string[];
  /** which kinds the key applies to ("" = always) */
  applies?: string;
  text: string;
  /** secret refs: the only file name allowed */
  file?: string;
}

export const BILL_TABLES: readonly BillTable[] = [
  { table: "", required: true },
  { table: "image", required: true },
  { table: "network", required: false },
  { table: "ket", required: true },
  {
    table: "storage",
    required: false,
    note: "It is mounted at `/var/lib/ket` (`KET_DATA_DIR`): the SQLite app DB, the DuckDB file, the WAL and objects live here.",
  },
  {
    table: "analytics",
    required: true,
    note: "DuckDB takes no other key: it lives in the data volume.",
  },
  {
    table: "app_db",
    required: false,
    note: "SQLite takes no other key: it is `app.db` in the data volume.",
  },
  {
    table: "env",
    required: false,
    note: 'Expert-mode settings that differ from their defaults: `KET_* = "value"`, or a secret ref for a setting that carries credentials (`KET_SMTP_URL = { secret = "KET_SMTP_URL", source = "pasted" }`; the file name must be the key). Every key must be a `KET_*` name ([environment variables](env-vars.md)) other than `KET_DOCS_UPSTREAM`, which `[docs]` sets.',
  },
  {
    table: "docs",
    required: false,
    note: "Hidden: ket-setup never asks for it, `--expert` included; add it by hand and run `ket-setup --bill` again. With `enabled = true` the docs site runs as `<name>-docs` on the install network (read-only, a tmpfs `/tmp`, no volume, no secret) and Ket gets `KET_DOCS_UPSTREAM=http://<name>-docs:3000`, so `<public_url>/docs` shows the site ([docs on your instance](../hosting/docs.md#with-ket-setup)). `enabled = false` or removing the table stops the container and drops `KET_DOCS_UPSTREAM`; only `ket-setup uninstall` removes it.",
  },
];

const CH = "existing clickhouse";
const DORIS = "existing doris";

export const BILL_KEYS: readonly BillKey[] = [
  {
    table: "",
    key: "schema",
    type: "integer",
    required: true,
    values: ["1"],
    text: "the bill format: `1`",
  },
  {
    table: "",
    key: "name",
    type: "string",
    required: true,
    text: "the install name: lower-case letters, digits, `.`, `_`, `-`, up to 40, starting with a letter or digit; prefix of every container, volume and the network",
  },
  {
    table: "image",
    key: "repo",
    type: "string",
    required: true,
    text: "image repository, e.g. `ghcr.io/<owner>/ket`",
  },
  {
    table: "image",
    key: "tag",
    type: "string",
    required: true,
    text: "image tag; `ket-setup upgrade` rewrites this line, `--version X` overrides it for one run",
  },
  { table: "network", key: "name", type: "string", derived: "<name>", text: "the Docker network" },
  { table: "ket", key: "container", type: "string", derived: "<name>", text: "the Ket container" },
  {
    table: "ket",
    key: "secrets_volume",
    type: "string",
    derived: "<name>-secrets",
    text: "the volume holding the secret files",
  },
  {
    table: "ket",
    key: "public_port",
    type: "integer",
    default: 8080,
    text: "host port of the public listener",
  },
  {
    table: "ket",
    key: "admin_port",
    type: "integer",
    default: 9090,
    text: "host port of the admin listener (health, metrics)",
  },
  {
    table: "ket",
    key: "admin_bind",
    type: "string",
    default: "127.0.0.1",
    values: ["127.0.0.1", "0.0.0.0"],
    text: "the host address the admin port is published on",
  },
  {
    table: "ket",
    key: "publish_db_ports",
    type: "boolean",
    default: false,
    text: "publish the managed databases' ports on `127.0.0.1`",
  },
  {
    table: "ket",
    key: "public_url",
    type: "string",
    defaultText: "http://localhost:<public_port>",
    text: "`KET_PUBLIC_URL`, an `http://` or `https://` URL",
  },
  {
    table: "ket",
    key: "secret_key_base",
    type: "secret ref",
    required: true,
    file: "KET_SECRET_KEY_BASE",
    text: "the session and token signing secret",
  },
  {
    table: "ket",
    key: "encryption_keys",
    type: "secret ref",
    required: true,
    file: "KET_ENCRYPTION_KEYS",
    text: "the keyring that encrypts secrets at rest",
  },
  {
    table: "storage",
    key: "kind",
    type: "string",
    default: "volume",
    values: ["volume", "existing", "bind"],
    text: "`volume` (a new volume), `existing` (a volume that must exist), `bind` (a host directory)",
  },
  {
    table: "storage",
    key: "source",
    type: "string",
    derived: "<name>-data (kind volume)",
    text: "`volume`: derived; `existing`: the volume name; `bind`: an absolute host path without `,`",
  },
  {
    table: "analytics",
    key: "kind",
    type: "string",
    required: true,
    values: ["clickhouse", "duckdb", "doris"],
    text: "the analytics database",
  },
  {
    table: "analytics",
    key: "managed",
    type: "boolean",
    default: true,
    applies: "clickhouse, doris",
    text: "`true`: ket-setup runs the database in containers; `false`: an existing server",
  },
  {
    table: "analytics",
    key: "image",
    type: "string",
    default: IMAGES.clickhouse,
    applies: "managed clickhouse",
    text: "the ClickHouse image",
  },
  {
    table: "analytics",
    key: "container",
    type: "string",
    derived: "<name>-clickhouse",
    applies: "managed clickhouse",
    text: "the ClickHouse container",
  },
  {
    table: "analytics",
    key: "volume",
    type: "string",
    derived: "<name>-clickhouse",
    applies: "managed clickhouse",
    text: "the ClickHouse data volume",
  },
  {
    table: "analytics",
    key: "memory",
    type: "string",
    default: "4g",
    applies: "managed clickhouse",
    text: "container memory limit, like `4g` or `512m`",
  },
  {
    table: "analytics",
    key: "url",
    type: "string",
    required: true,
    applies: CH,
    text: "`http(s)://host:port`",
  },
  {
    table: "analytics",
    key: "user",
    type: "string",
    defaultText: "default (ClickHouse), root (Doris)",
    applies: `${CH}, ${DORIS}`,
    text: "database user",
  },
  {
    table: "analytics",
    key: "database",
    type: "string",
    default: "ket",
    applies: `${CH}, doris`,
    text: "database name",
  },
  {
    table: "analytics",
    key: "cluster",
    type: "string",
    default: "",
    applies: CH,
    text: "`KET_CH_CLUSTER`",
  },
  {
    table: "analytics",
    key: "fe_image",
    type: "string",
    default: IMAGES.dorisFe,
    applies: "managed doris",
    text: "the Doris frontend image",
  },
  {
    table: "analytics",
    key: "be_image",
    type: "string",
    default: IMAGES.dorisBe,
    applies: "managed doris",
    text: "the Doris backend image",
  },
  {
    table: "analytics",
    key: "subnet",
    type: "string",
    default: "172.28.0.0/24",
    applies: "managed doris",
    text: "the network's /24; FE at `.10`, BE at `.11`",
  },
  {
    table: "analytics",
    key: "host",
    type: "string",
    required: true,
    applies: DORIS,
    text: "FE host name or IPv4 address",
  },
  {
    table: "analytics",
    key: "query_port",
    type: "integer",
    default: 9030,
    applies: DORIS,
    text: "FE MySQL protocol port",
  },
  {
    table: "analytics",
    key: "http_port",
    type: "integer",
    default: 8030,
    applies: DORIS,
    text: "FE HTTP (Stream Load) port",
  },
  {
    table: "analytics",
    key: "replication",
    type: "integer",
    default: 1,
    applies: "doris",
    text: "`KET_DORIS_REPLICATION`, 1 to 9",
  },
  {
    table: "analytics",
    key: "password",
    type: "secret ref",
    required: "when managed",
    applies: "clickhouse, doris",
    text: "file `KET_CH_PASSWORD` or `KET_DORIS_PASSWORD`",
  },
  {
    table: "app_db",
    key: "kind",
    type: "string",
    default: "sqlite",
    values: ["sqlite", "turso", "postgres"],
    text: "the app database",
  },
  {
    table: "app_db",
    key: "managed",
    type: "boolean",
    default: true,
    applies: "turso, postgres",
    text: "`true`: ket-setup runs it in a container",
  },
  {
    table: "app_db",
    key: "image",
    type: "string",
    defaultText: `${IMAGES.postgres} / ${IMAGES.libsql}`,
    applies: "managed postgres / turso",
    text: "the image",
  },
  {
    table: "app_db",
    key: "container",
    type: "string",
    derived: "<name>-postgres / <name>-libsql",
    applies: "managed postgres / turso",
    text: "the database container",
  },
  {
    table: "app_db",
    key: "volume",
    type: "string",
    derived: "<name>-postgres / <name>-libsql",
    applies: "managed postgres / turso",
    text: "the database volume",
  },
  {
    table: "app_db",
    key: "password",
    type: "secret ref",
    required: true,
    applies: "managed postgres",
    file: "postgres-password",
    text: "the Postgres superuser password",
  },
  {
    table: "app_db",
    key: "jwt_key",
    type: "secret ref",
    required: true,
    applies: "managed turso",
    file: "libsql-jwt-key.pem",
    text: "the libsql-server JWT key",
  },
  {
    table: "app_db",
    key: "url",
    type: "secret ref",
    required: true,
    applies: "turso, postgres",
    file: "KET_APP_DB_URL",
    text: "the connection URL (it carries credentials)",
  },
  {
    table: "docs",
    key: "enabled",
    type: "boolean",
    default: true,
    text: "run the docs site container; `false` stops it and Ket serves the bundled markdown at `/docs` again",
  },
  {
    table: "docs",
    key: "image",
    type: "string",
    defaultText: "[image] repo + -docs",
    text: "the docs image repository, without a tag",
  },
  {
    table: "docs",
    key: "tag",
    type: "string",
    defaultText: "[image] tag",
    text: "pins the docs image tag; without it the tag follows `[image] tag`, so `ket-setup upgrade` moves both",
  },
  {
    table: "docs",
    key: "container",
    type: "string",
    derived: "<name>-docs",
    text: "the docs container",
  },
  {
    table: "docs",
    key: "publish_port",
    type: "integer",
    default: 0,
    text: "`0`: not published (reached through Ket's `/docs`); else the site is also on `127.0.0.1:<port>`",
  },
  {
    table: "docs",
    key: "memory",
    type: "string",
    default: "256m",
    text: "container memory limit, e.g. `256m`",
  },
  {
    table: "docs",
    key: "features",
    type: "inline table",
    defaultText: "{}",
    values: DOCS_FEATURES,
    text: "feature switches of the site as `name = true | false` (`DOCS_FEATURE_<NAME>`), e.g. `{ feedback = false, open_in = true }`",
  },
  {
    table: "docs",
    key: "public_url",
    type: "string",
    defaultText: "[ket] public_url",
    text: "`DOCS_PUBLIC_URL` in the container: the origin the site is served from (version links)",
  },
  {
    table: "docs",
    key: "edit_url",
    type: "string",
    default: "",
    text: "`DOCS_EDIT_URL`: edit link template with `{ref}` and `{path}`, e.g. `https://github.com/<owner>/ket/edit/{ref}/{path}`; empty shows none",
  },
  {
    table: "docs",
    key: "versions_url",
    type: "string",
    default: "",
    text: "`DOCS_VERSIONS_URL`: a docs site with every version, linked from the version select; empty links none",
  },
  {
    table: "env",
    key: "KET_*",
    type: "string",
    text: "a `KET_*` value as a string, or a secret ref whose file is the key",
  },
];

/** The table entry of `[table] key`; throws for a key the table lacks (a bug: every read key must be listed). */
export function billKey(table: string, key: string): BillKey {
  const k = BILL_KEYS.find((x) => x.table === table && x.key === (table === "env" ? "KET_*" : key));
  if (!k) throw new Error(`bill-keys: [${table}] ${key} is not in BILL_KEYS`);
  return k;
}
