// Answers → the ordered Docker steps of 11 §12.3 step 5. Pure: the same answers give the same commands (tests
// compare them per analytics × app-DB combination); secrets appear only in `input`, never in `args`.
import { type Answers, DOCS_PORT, names, SECRETS_MOUNT, subnetPrefix } from "./model.ts";

export type Step =
  | {
      kind: "docker";
      label: string;
      args: string[];
      input?: string;
      /** The secrets-volume file this step writes. */
      secret?: string;
      /** What `input` is when it is no secret (shown by --dry-run). */
      note?: string;
    }
  | { kind: "healthy"; label: string; container: string };

export const SPEC_LABEL = "io.ket.spec";

/** Quotes one argument for display as a POSIX shell word. */
export function shellWord(a: string): string {
  return /^[A-Za-z0-9_./:=@,+%-]+$/.test(a) ? a : `'${a.replaceAll("'", `'"'"'`)}'`;
}

export function commandLine(args: string[]): string {
  return ["docker", ...args].map(shellWord).join(" ");
}

/** The first line of `ket-setup --bill`. */
export const billHeader = (a: Answers, setupVersion: string, dryRun: boolean): string =>
  `ket-setup ${setupVersion} · bill ${a.name} · ${a.image}${dryRun ? " (dry run: nothing is changed, existing objects are not compared)" : ""}`;

/** The lines `--dry-run` prints for `steps` (secrets go on stdin, so they are never in a line). */
export const planLines = (steps: Step[]): string[] =>
  steps.map((s) =>
    s.kind === "docker"
      ? `${commandLine(s.args)}${s.input === undefined ? "" : `   # stdin: ${s.note ?? "secret, not shown"}`}`
      : `# wait until ${s.container} is healthy (docker inspect -f '{{.State.Health.Status}}')`,
  );

/**
 * FNV-1a of a container's `docker run` arguments without the setup-version label: the `io.ket.spec` label a
 * reconcile compares to decide keep or recreate (11 §12.5).
 */
export function specHash(args: string[]): string {
  const kept = args.filter(
    (x, i) =>
      !x.startsWith("io.ket.setup-version=") &&
      !(x === "--label" && (args[i + 1] ?? "").startsWith("io.ket.setup-version=")),
  );
  let h = 0x811c9dc5;
  for (const ch of new TextEncoder().encode(kept.join("\u0000"))) {
    h ^= ch;
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  return h.toString(16).padStart(8, "0");
}

/** The container a `docker run -d` step creates, or null. */
export const runName = (args: string[]): string | null =>
  args[0] === "run" && args[1] === "-d" ? args[args.indexOf("--name") + 1] : null;

const tcpProbe = (port: number, path: string): string =>
  `exec 3<>/dev/tcp/127.0.0.1/${port} && printf 'GET ${path} HTTP/1.0\\r\\n\\r\\n' >&3 && head -n1 <&3 | grep -q ' 200 '`;

export function labels(a: Answers, setupVersion: string): string[] {
  return ["--label", `io.ket.install=${a.name}`, "--label", `io.ket.setup-version=${setupVersion}`];
}

/** Non-secret environment of the Ket container. */
export function ketEnv(a: Answers): Record<string, string> {
  const n = names(a.name);
  const an = a.analytics;
  const env: Record<string, string> = {
    KET_PUBLIC_URL: a.publicUrl,
    KET_SECRETS_DIR: SECRETS_MOUNT,
    KET_AUTO_MIGRATE: "true",
    KET_ANALYTICS_DB: an.kind,
  };
  if (an.kind === "clickhouse") {
    env.KET_CH_URL = an.managed
      ? `http://${n.clickhouse}:8123/ket`
      : `${an.url.replace(/\/+$/, "")}/${an.database}`;
    env.KET_CH_USER = an.user;
    if (an.cluster !== "") env.KET_CH_CLUSTER = an.cluster;
  } else if (an.kind === "doris") {
    const host = an.managed ? `${subnetPrefix(an.subnet)}10` : an.host;
    env.KET_DORIS_URL = `mysql://${host}:${an.queryPort}/${an.database}`;
    env.KET_DORIS_HTTP_URL = `http://${host}:${an.httpPort}`;
    env.KET_DORIS_USER = an.user;
    env.KET_DORIS_REPLICATION = String(an.replication);
  }
  // the image defaults KET_CH_URL for compose; blank it so another backend boots without the warning
  if (an.kind !== "clickhouse") env.KET_CH_URL = "";
  if (a.docs?.enabled) env.KET_DOCS_UPSTREAM = `http://${n.docs}:${DOCS_PORT}`;
  return { ...env, ...a.env };
}

const envArgs = (env: Record<string, string>): string[] =>
  Object.keys(env)
    .sort()
    .flatMap((k) => ["-e", `${k}=${env[k]}`]);

const health = (cmd: string): string[] => [
  "--health-cmd",
  cmd,
  "--health-interval",
  "5s",
  "--health-timeout",
  "5s",
  "--health-retries",
  "120",
];

/** Mounts and environment of the Ket container (also used by one-off `docker run --rm` commands). */
function ketParts(a: Answers): string[] {
  const n = names(a.name);
  const data =
    a.storage.kind === "bind"
      ? ["--mount", `type=bind,source=${a.storage.source},target=/var/lib/ket`]
      : ["-v", `${a.storage.source}:/var/lib/ket`];
  return [
    ...data,
    "-v",
    `${n.secrets}:${SECRETS_MOUNT}:ro`,
    ...envArgs(ketEnv(a)),
    "--add-host",
    "host.docker.internal:host-gateway",
  ];
}

/** `docker run --rm` of `image` with the Ket container's network, volumes and settings (upgrade checks). */
export const ketOneOff = (a: Answers, image: string, cmd: string[]): string[] => [
  "run",
  "--rm",
  "--network",
  names(a.name).network,
  ...ketParts(a),
  image,
  ...cmd,
];

export function planInstall(a: Answers, setupVersion: string): Step[] {
  const steps = planSteps(a, setupVersion);
  for (const s of steps) {
    if (s.kind !== "docker" || runName(s.args) === null) continue;
    const at = s.args.indexOf(`io.ket.setup-version=${setupVersion}`) + 1;
    s.args.splice(at, 0, "--label", `${SPEC_LABEL}=${specHash(s.args)}`);
  }
  return steps;
}

function planSteps(a: Answers, setupVersion: string): Step[] {
  const n = names(a.name);
  const lb = labels(a, setupVersion);
  const an = a.analytics;
  const steps: Step[] = [];
  const docker = (
    label: string,
    args: string[],
    input?: string,
    extra: { secret?: string } = {},
  ): void => {
    steps.push(
      input === undefined
        ? { kind: "docker", label, args, ...extra }
        : { kind: "docker", label, args, input, ...extra },
    );
  };
  const ro = ["-v", `${n.secrets}:${SECRETS_MOUNT}:ro`];
  const common = (name: string): string[] => [
    "run",
    "-d",
    "--name",
    name,
    "--network",
    n.network,
    "--restart",
    "unless-stopped",
    ...lb,
  ];
  const publish = (host: number, container: number): string[] =>
    a.publishDb ? ["-p", `127.0.0.1:${host}:${container}`] : [];
  const dorisManaged = an.kind === "doris" && an.managed;
  const prefix = subnetPrefix(an.subnet);

  // network
  const subnet = dorisManaged ? ["--subnet", an.subnet, "--ip-range", `${prefix}128/25`] : [];
  docker(`Network ${n.network}`, [
    "network",
    "create",
    "--driver",
    "bridge",
    ...subnet,
    ...lb,
    n.network,
  ]);

  // volumes
  const volumes = [n.secrets];
  if (a.storage.kind === "volume") volumes.unshift(a.storage.source);
  if (an.managed && an.kind === "clickhouse") volumes.push(n.clickhouse);
  if (dorisManaged) volumes.push(n.dorisFe, n.dorisBe);
  if (a.appDb.managed && a.appDb.kind === "postgres") volumes.push(n.postgres);
  if (a.appDb.managed && a.appDb.kind === "turso") volumes.push(n.libsql);
  for (const v of volumes) docker(`Volume ${v}`, ["volume", "create", ...lb, v]);

  // secrets: one throwaway container per file, value on stdin; root writes, the image's `ket` user owns it
  for (const file of Object.keys(a.secrets).sort()) {
    docker(
      `Secret ${file}`,
      [
        "run",
        "--rm",
        "-i",
        "--network",
        "none",
        "--user",
        "0:0",
        "-v",
        `${n.secrets}:/s`,
        "--entrypoint",
        "sh",
        a.image,
        "-c",
        `umask 077 && cat > /s/${file} && chown ket /s/${file}`,
      ],
      a.secrets[file].value,
      { secret: file },
    );
  }

  // analytics
  if (an.kind === "clickhouse" && an.managed) {
    docker(`ClickHouse ${n.clickhouse}`, [
      ...common(n.clickhouse),
      "-v",
      `${n.clickhouse}:/var/lib/clickhouse`,
      ...ro,
      "-e",
      "CLICKHOUSE_DB=ket",
      "-e",
      "CLICKHOUSE_USER=ket",
      "-e",
      `CLICKHOUSE_PASSWORD_FILE=${SECRETS_MOUNT}/KET_CH_PASSWORD`,
      "-e",
      "CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1",
      "--ulimit",
      "nofile=262144:262144",
      "--memory",
      an.memory,
      ...publish(8123, 8123),
      ...health(`bash -c "${tcpProbe(8123, "/ping")}"`),
      a.images.clickhouse,
    ]);
    steps.push({
      kind: "healthy",
      label: `ClickHouse ${n.clickhouse} healthy`,
      container: n.clickhouse,
    });
  }
  if (dorisManaged) {
    const fe = `fe1:${prefix}10:9010`;
    docker(`Doris FE ${n.dorisFe}`, [
      ...common(n.dorisFe),
      "--ip",
      `${prefix}10`,
      "-v",
      `${n.dorisFe}:/opt/apache-doris/fe/doris-meta`,
      "-e",
      `FE_SERVERS=${fe}`,
      "-e",
      "FE_ID=1",
      ...publish(9030, 9030),
      ...publish(8030, 8030),
      ...health("curl -sf http://127.0.0.1:8030/api/bootstrap"),
      a.images.dorisFe,
    ]);
    docker(`Doris BE ${n.dorisBe}`, [
      ...common(n.dorisBe),
      "--ip",
      `${prefix}11`,
      "-v",
      `${n.dorisBe}:/opt/apache-doris/be/storage`,
      "-e",
      `FE_SERVERS=${fe}`,
      "-e",
      `BE_ADDR=${prefix}11:9050`,
      ...health("curl -sf http://127.0.0.1:8040/api/health"),
      a.images.dorisBe,
    ]);
    steps.push({ kind: "healthy", label: `Doris FE ${n.dorisFe} healthy`, container: n.dorisFe });
    steps.push({ kind: "healthy", label: `Doris BE ${n.dorisBe} healthy`, container: n.dorisBe });
    // the images start with a password-less root; set ours, read from the secrets volume (never argv or the bill;
    // a reconcile has no value in hand). Idempotent, so every run repeats it: once root has a password the first
    // mysql is refused and the database is created with the password, so a rerun completes a failed first run.
    const mysql = `mysql -h ${prefix}10 -P 9030 -uroot`;
    const create = `CREATE DATABASE IF NOT EXISTS ${an.database};`;
    docker("Doris root password and database", [
      "run",
      "--rm",
      "--network",
      n.network,
      "--user",
      "0:0",
      "-v",
      `${n.secrets}:/s:ro`,
      "--entrypoint",
      "sh",
      a.images.dorisBe,
      "-c",
      `pw=$(cat /s/KET_DORIS_PASSWORD) && { printf "SET PASSWORD FOR 'root' = PASSWORD('%s');\\n%s\\n" "$pw" '${create}' | ${mysql} 2>/dev/null || printf '%s\\n' '${create}' | MYSQL_PWD="$pw" ${mysql}; }`,
    ]);
  }

  // app DB
  if (a.appDb.managed && a.appDb.kind === "postgres") {
    docker(`Postgres ${n.postgres}`, [
      ...common(n.postgres),
      "-v",
      `${n.postgres}:/var/lib/postgresql/data`,
      ...ro,
      "-e",
      "POSTGRES_USER=ket",
      "-e",
      "POSTGRES_DB=ket",
      "-e",
      `POSTGRES_PASSWORD_FILE=${SECRETS_MOUNT}/postgres-password`,
      ...publish(5432, 5432),
      ...health("pg_isready -U ket -d ket"),
      a.images.postgres,
    ]);
    steps.push({ kind: "healthy", label: `Postgres ${n.postgres} healthy`, container: n.postgres });
  }
  if (a.appDb.managed && a.appDb.kind === "turso") {
    docker(`libSQL server ${n.libsql}`, [
      ...common(n.libsql),
      "-v",
      `${n.libsql}:/var/lib/sqld`,
      ...ro,
      "-e",
      "SQLD_NODE=primary",
      "-e",
      `SQLD_AUTH_JWT_KEY_FILE=${SECRETS_MOUNT}/libsql-jwt-key.pem`,
      ...publish(8081, 8080),
      ...health(`bash -c "${tcpProbe(8080, "/health")}"`),
      a.images.libsql,
    ]);
    steps.push({
      kind: "healthy",
      label: `libSQL server ${n.libsql} healthy`,
      container: n.libsql,
    });
  }

  // the docs site (hidden [docs] table, 30 §13.3): no volume, no secret, read-only; Ket proxies /docs to it
  const d = a.docs;
  if (d?.enabled) {
    const env: Record<string, string> = {
      DOCS_PUBLIC_URL: d.publicUrl === "" ? a.publicUrl : d.publicUrl,
    };
    if (d.editUrl !== "") env.DOCS_EDIT_URL = d.editUrl;
    if (d.versionsUrl !== "") env.DOCS_VERSIONS_URL = d.versionsUrl;
    for (const [f, on] of Object.entries(d.features))
      env[`DOCS_FEATURE_${f.toUpperCase()}`] = String(on);
    docker(`Docs site ${n.docs}`, [
      ...common(n.docs),
      "--read-only",
      "--tmpfs",
      "/tmp",
      "--memory",
      d.memory,
      ...envArgs(env),
      ...(d.publishPort === 0 ? [] : ["-p", `127.0.0.1:${d.publishPort}:${DOCS_PORT}`]),
      // health: the image's own HEALTHCHECK on /docs/_health
      d.image,
    ]);
    steps.push({ kind: "healthy", label: `Docs site ${n.docs} healthy`, container: n.docs });
  }

  // Ket
  docker(`Ket ${n.ket}`, [
    ...common(n.ket),
    ...ketParts(a),
    "--ulimit",
    "nofile=65536:65536",
    "-p",
    `${a.publicPort}:8080`,
    "-p",
    `${a.adminBind}:${a.adminPort}:9090`,
    ...health(`bash -c "${tcpProbe(9090, "/_health/ready")}"`),
    a.image,
  ]);
  // its healthcheck probes /_health/ready inside the container: works with a remote DOCKER_HOST too
  steps.push({ kind: "healthy", label: `Ket ${n.ket} ready`, container: n.ket });
  return steps;
}
