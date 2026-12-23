// `ket-setup restore` (13 §9, 11 §12.2): a fresh install from a backup. The source (URL or file), its credentials and
// the passphrase are asked for (or read from KET_BACKUP_*), the header is inspected by a throwaway Ket container, the
// install questions run (or a bill is read), then the network, volumes, secrets and databases are created with Ket
// stopped, `ket backup restore --mode empty` runs in `docker run --rm` against them, and the Ket container starts.
import { isAbsolute, resolve } from "node:path";
import { fromBill, toBill } from "./bill.ts";
import { commandLine, type Docker } from "./docker.ts";
import {
  apply,
  askName,
  checkAnswers,
  defaultsUi,
  dockerHost,
  fetchImage,
  type InstallOpts,
  leftover,
  newDisk,
  newMemory,
  nodeIo,
  offerBill,
  portAsk,
  preflight,
  printPlan,
  pullDatabases,
  pullDocs,
  realChecks,
  realMapCount,
  stepFix,
  today,
} from "./install.ts";
import { dataMount, emptyState, gather, resolveSecrets, uninstall } from "./manage.ts";
import { type Answers, names, validAbsPath, validKeyring } from "./model.ts";
import { ketOneOff, planInstall, runName, type Step } from "./plan.ts";
import { memoryWarning } from "./preflight.ts";
import { type AskCtx, ask, summary } from "./questions.ts";
import { afterVolumes, RESTORE_MARK, restoreMarkStep, saveBillStep } from "./saved.ts";
import { SetupError, type Ui } from "./tui.ts";

export interface RestoreOpts extends InstallOpts {
  /** `--from <url>` or the positional file/URL; asked for when absent. */
  from?: string;
  /** The bill's text (`--bill`): the install answers come from it. */
  bill?: string;
  /** KET_BACKUP_ACCESS_KEY_ID, KET_BACKUP_SECRET_ACCESS_KEY, KET_BACKUP_PASSPHRASE of the CLI's environment. */
  env: Record<string, string | undefined>;
  acceptUnauthenticated: boolean;
  skipPreverify: boolean;
}

/** Where a file source is mounted in the one-off containers. */
const IN_CONTAINER = "/restore/backup.ketbak";
/** The backup's keyring goes to the secrets volume (never the data volume, which can be a host directory). */
const KEYRING_OUT = ".ket-setup-keyring.json";
const KEYRING_DIR = "/run/ket-setup-keyring";

export const REMOTE = /^(s3|r2|hf):\/\/\S+$/;

/** A source the operator typed: a remote URL, or a host file (`file://` URL or path) mounted read-only. */
export type Source = { kind: "remote"; url: string } | { kind: "file"; path: string };

export function parseSource(raw: string, cwd: string): Source | string {
  const v = raw.trim();
  if (REMOTE.test(v)) return { kind: "remote", url: v };
  if (/^[a-z0-9]+:\/\//.test(v) && !v.startsWith("file://"))
    return "s3://, r2://, hf://buckets/…, file:// or a file path";
  let path = v.startsWith("file://") ? decodeURIComponent(v.slice("file://".length)) : v;
  // file:///C:/x → C:/x
  if (/^\/[A-Za-z]:[\\/]/.test(path)) path = path.slice(1);
  if (path === "") return "a file path or URL";
  // a drive path is absolute on every host OS (node's isAbsolute only knows it on Windows)
  if (!isAbsolute(path) && !/^[A-Za-z]:[\\/]/.test(path)) path = resolve(cwd, path);
  const bad = validAbsPath(path);
  return bad === null ? { kind: "file", path } : bad;
}

/** `docker run` flags that give a one-off Ket container the source and the backup credentials (values via env). */
function sourceArgs(src: Source, env: Record<string, string>): string[] {
  const mount =
    src.kind === "file"
      ? ["--mount", `type=bind,source=${src.path},target=${IN_CONTAINER},readonly`]
      : [];
  return [...mount, ...Object.keys(env).flatMap((k) => ["-e", k])];
}

const srcArg = (src: Source): string => (src.kind === "file" ? IN_CONTAINER : src.url);
const shown = (src: Source): string => (src.kind === "file" ? src.path : src.url);

/** The JSON object of `out` (pretty-printed by `ket backup … --json`, maybe after log lines), or null. */
export function jsonOf(out: string): Record<string, unknown> | null {
  const lines = out.split("\n");
  const at = lines.findIndex((l) => l.startsWith("{"));
  const end = out.lastIndexOf("}");
  if (at < 0 || end < 0) return null;
  try {
    const v = JSON.parse(out.slice(lines.slice(0, at).join("\n").length, end + 1));
    return typeof v === "object" && v !== null && !Array.isArray(v)
      ? (v as Record<string, unknown>)
      : null;
  } catch {
    return null;
  }
}

const obj = (v: unknown): Record<string, unknown> =>
  typeof v === "object" && v !== null && !Array.isArray(v) ? (v as Record<string, unknown>) : {};

/** What the restore needs from the header (13 §5.2): recipients, the keyring inside, the authentication. */
export interface HeaderFacts {
  backupId: string;
  createdAt: string;
  ketVersion: string;
  scope: string;
  appDbKind: string;
  analyticsKind: string;
  encrypted: boolean;
  keyringKids: string[];
  /** The kid of an unencrypted header MAC'd with the keyring (`auth: "keyring:<kid>"`), else null. */
  authKid: string | null;
  passphrase: boolean;
  keyringInside: boolean;
  unauthenticated: boolean;
}

export function headerFacts(inspect: Record<string, unknown>): HeaderFacts {
  const h = obj(inspect.header);
  const enc = obj(h.encryption);
  const recipients = Array.isArray(enc.recipients) ? enc.recipients.map(obj) : [];
  const s = (v: unknown) => (typeof v === "string" ? v : "");
  return {
    backupId: s(h.backupId),
    createdAt: s(h.createdAt),
    ketVersion: s(h.ketVersion),
    scope: s(obj(h.scope).kind),
    appDbKind: s(obj(h.schema).appDbKind),
    analyticsKind: s(obj(h.schema).analyticsKind),
    encrypted: h.encrypted === true,
    keyringKids: recipients.filter((r) => r.type === "keyring").map((r) => s(r.kid)),
    authKid:
      typeof h.auth === "string" && h.auth.startsWith("keyring:")
        ? h.auth.slice("keyring:".length)
        : null,
    passphrase: recipients.some((r) => r.type === "passphrase"),
    keyringInside: obj(h.contents).keyring === true,
    unauthenticated: h.auth === "none",
  };
}

/** Kids of a `KET_ENCRYPTION_KEYS` value. */
const kids = (keyring: string): string[] =>
  keyring
    .split(",")
    .map((x) => x.trim().split(":")[0] ?? "")
    .filter((x) => x !== "");

/** `{"keys": [{kid, key}]}` (the backup's `keyring/keyring.json`) → `kid:base64,…`. */
export function keyringValue(json: string): string {
  let keys: unknown;
  try {
    keys = obj(JSON.parse(json)).keys;
  } catch {
    keys = null;
  }
  const value = (Array.isArray(keys) ? keys.map(obj) : [])
    .map((k) => `${String(k.kid ?? "")}:${String(k.key ?? "")}`)
    .join(",");
  if (validKeyring(value) !== null)
    throw new SetupError(
      "the backup's keyring could not be read back",
      1,
      "run the restore again, and paste KET_ENCRYPTION_KEYS of the backed-up install when asked",
    );
  return value;
}

/** What the restore does about keys: the passphrase it needs, and whether the keyring comes out of the backup. */
export interface KeyPlan {
  needPassphrase: boolean;
  keyringFromBackup: boolean;
  /** Set when the install's keyring cannot open the vault rows of the backup. */
  warning: string | null;
}

/** Decides from the header and the install's keyring (pasted or generated); throws when nothing can open it. */
export function keyPlan(h: HeaderFacts, keyring: { value: string; source: string }): KeyPlan {
  const pasted = keyring.source === "pasted";
  const opens = pasted && h.keyringKids.some((k) => kids(keyring.value).includes(k));
  // the restore refuses a header MAC it cannot check, so ask before anything is created
  if (h.authKid !== null && !(pasted && kids(keyring.value).includes(h.authKid))) {
    throw new SetupError(
      `the backup's header is authenticated with the keyring (kid ${h.authKid})`,
      1,
      "paste the keyring of the backed-up install (KET_ENCRYPTION_KEYS)",
    );
  }
  if (h.encrypted && !opens && !h.passphrase) {
    throw new SetupError(
      `the backup opens only with the keyring (kid ${h.keyringKids.join(", ")})`,
      1,
      "paste the keyring of the backed-up install (KET_ENCRYPTION_KEYS)",
    );
  }
  const keyringFromBackup = !pasted && h.keyringInside;
  return {
    needPassphrase: h.encrypted && !opens,
    keyringFromBackup,
    warning:
      pasted || keyringFromBackup
        ? null
        : "a new keyring cannot open the secrets stored in the backup's vault (integration credentials, env secrets); paste the old keyring to keep them",
  };
}

const exitReason: Record<number, string> = {
  2: "the source or an input was refused",
  3: "verification found a mismatch between the backup and the restored data",
  4: "the key failed: wrong passphrase or keyring",
  5: "the backup's schema is newer than this image",
};

/** Where data of an earlier restore can stay (ket-setup removes only the volumes it made), and how to empty it. */
interface Outside {
  what: string;
  fix: string;
}

const outsideStorage = (a: Answers): Outside[] =>
  a.storage.kind === "volume"
    ? []
    : [
        {
          what: `${a.storage.kind === "bind" ? "the directory" : "the volume"} ${a.storage.source}`,
          fix: `${commandLine(["run", "--rm", "--user", "0:0", ...dataMount(a, false), "--entrypoint", "find", a.image, "/v", "-mindepth", "1", "-delete"])} (deletes every file in it)`,
        },
      ];

function outsideDbs(a: Answers): Outside[] {
  const out: Outside[] = [];
  if (a.appDb.kind !== "sqlite" && !a.appDb.managed)
    out.push({
      what: "the app database of KET_APP_DB_URL",
      fix:
        a.appDb.kind === "postgres"
          ? `psql "$KET_APP_DB_URL" -c 'DROP SCHEMA public CASCADE' -c 'CREATE SCHEMA public' (deletes everything in it)`
          : "create a new, empty Turso database (turso db create <name>) and paste its URL",
    });
  const an = a.analytics;
  if (an.kind !== "duckdb" && !an.managed) {
    const at = an.kind === "clickhouse" ? an.url : `${an.host}:${an.queryPort}`;
    const on = an.cluster === "" ? "" : ` ON CLUSTER '${an.cluster}'`;
    out.push({
      what: `the database ${an.database} at ${at}`,
      fix: `run there: DROP DATABASE ${an.database}${on}; CREATE DATABASE ${an.database}${on}; (deletes everything in it)`,
    });
  }
  return out;
}

const emptyFix = (left: Outside[]): string =>
  left.map((o) => `empty ${o.what}: ${o.fix}`).join("; ");

/** A host directory or a volume of the operator's that already holds the databases the restore would create. */
async function checkEmpty(docker: Docker, a: Answers): Promise<void> {
  if (a.storage.kind === "volume") return;
  const r = await docker([
    "run",
    "--rm",
    "--network",
    "none",
    "--user",
    "0:0",
    ...dataMount(a),
    "--entrypoint",
    "ls",
    a.image,
    "-A",
    "/v",
  ]);
  const files = r.out.split("\n").map((l) => l.trim());
  const held = [
    ...(a.appDb.kind === "sqlite" ? ["app.db"] : []),
    ...(a.analytics.kind === "duckdb" ? ["analytics.duckdb"] : []),
  ].filter((f) => files.includes(f));
  if (r.code !== 0 || held.length === 0) return;
  const [storage] = outsideStorage(a);
  throw new SetupError(
    `${storage.what} already holds ${held.join(" and ")}, of an earlier restore or another install: a restore needs empty storage`,
    1,
    `${emptyFix([storage])}, or choose other storage; then run the restore again`,
  );
}

function restoreFix(code: number, err: string, a: Answers): string {
  const left = [...outsideStorage(a), ...outsideDbs(a)];
  if (left.length > 0 && (code === 3 || (code === 2 && err.includes("without orgs"))))
    return `ket-setup removes only the volumes it made, so data of an earlier restore stays elsewhere. Before the next one, ${emptyFix(left)}`;
  if (code === 2) return "check the source address and its credentials, then run the restore again";
  if (code === 3)
    return "the tables above differ: remove the partial install and restore again, or restore another backup";
  if (code === 4)
    return "enter the passphrase of the backup, or paste KET_ENCRYPTION_KEYS of the backed-up install";
  if (code === 5) return "pass --version with the backed-up Ket version or a newer one";
  return stepFix(err);
}

const tail = (s: string, n = 3): string => s.trim().split("\n").slice(-n).join("\n");

/** Asks for whatever the source needs that the environment lacks; values only ever go to docker via env. */
async function askCredentials(
  ui: Ui,
  src: Source,
  opts: RestoreOpts,
): Promise<Record<string, string>> {
  const env: Record<string, string> = {};
  if (src.kind !== "remote") return env;
  const id = opts.env.KET_BACKUP_ACCESS_KEY_ID;
  const secret = opts.env.KET_BACKUP_SECRET_ACCESS_KEY;
  const hf = src.url.startsWith("hf://");
  env.KET_BACKUP_ACCESS_KEY_ID =
    id !== undefined && id !== ""
      ? id
      : await ui.text(hf ? "Hugging Face user name (KET_BACKUP_ACCESS_KEY_ID)" : "Access key id", {
          validate: (v) => (v.trim() === "" ? "the key id" : null),
        });
  env.KET_BACKUP_SECRET_ACCESS_KEY =
    secret !== undefined && secret !== ""
      ? secret
      : await ui.password(hf ? "Hugging Face token" : "Secret access key", {
          validate: (v) => (v === "" ? "the secret" : null),
        });
  return env;
}

async function inspect(
  docker: Docker,
  ui: Ui,
  image: string,
  src: Source,
  env: Record<string, string>,
): Promise<HeaderFacts> {
  // a throwaway key base lets the config parse; nothing is stored
  const all = { ...env, KET_SECRET_KEY_BASE: "x".repeat(64) };
  const r = await ui.spin(`Reading the header of ${shown(src)}`, () =>
    docker(
      [
        "run",
        "--rm",
        "--add-host",
        "host.docker.internal:host-gateway",
        ...sourceArgs(src, all),
        image,
        "backup",
        "inspect",
        srcArg(src),
        "--json",
      ],
      { env: all },
    ),
  );
  const parsed = r.code === 0 ? jsonOf(r.out) : null;
  if (parsed === null) {
    throw new SetupError(
      `cannot read the backup: ${tail(r.err) || tail(r.out) || `exit ${r.code}`}`,
      r.code === 5 ? 5 : 1,
      r.code === 5
        ? "the backup is newer than this version: pass the --version that wrote it, or a later one"
        : "check the address and the credentials (KET_BACKUP_ACCESS_KEY_ID, KET_BACKUP_SECRET_ACCESS_KEY), and that this host reaches it",
    );
  }
  return headerFacts(parsed);
}

/** The Ket container's run step and its readiness wait: everything before them runs first, then the restore. */
function split(a: Answers, steps: Step[]): [Step[], Step[]] {
  const at = steps.findIndex((s) => s.kind === "docker" && runName(s.args) === names(a.name).ket);
  return [steps.slice(0, at), steps.slice(at)];
}

/** `docker run --rm` of the image with the install's network, volumes and settings plus the source. */
export function restoreArgs(
  a: Answers,
  src: Source,
  env: Record<string, string>,
  flags: string[],
): string[] {
  const args = ketOneOff(a, a.image, [
    "backup",
    "restore",
    srcArg(src),
    "--mode",
    "empty",
    "--yes",
    "--json",
    ...flags,
  ]);
  // after `run --rm --network <name>`
  args.splice(4, 0, ...sourceArgs(src, env));
  if (flags.includes("--keyring-out"))
    args.splice(4, 0, "-v", `${names(a.name).secrets}:${KEYRING_DIR}`);
  return args;
}

/** A root shell in the secrets volume (at /s), no network. */
const secretsShell = (a: Answers, script: string): string[] => [
  "run",
  "--rm",
  "--network",
  "none",
  "--user",
  "0:0",
  "-v",
  `${names(a.name).secrets}:/s`,
  "--entrypoint",
  "sh",
  a.image,
  "-c",
  script,
];

/** The empty keyring file, owned by the image's `ket` user so the restore (not root) can write it. */
async function keyringFile(docker: Docker, a: Answers): Promise<void> {
  const r = await docker(
    secretsShell(a, `umask 077 && : > /s/${KEYRING_OUT} && chown ket /s/${KEYRING_OUT}`),
  );
  if (r.code !== 0)
    throw new SetupError(`preparing the keyring file failed: ${tail(r.err)}`, 1, stepFix(r.err));
}

const dropKeyringFile = (docker: Docker, a: Answers) =>
  docker(secretsShell(a, `rm -f /s/${KEYRING_OUT}`));

/** Reads the keyring the restore wrote into the secrets volume, writes KET_ENCRYPTION_KEYS, then deletes the file. */
async function keyringFromBackup(docker: Docker, a: Answers, steps: Step[]): Promise<void> {
  const r = await docker(secretsShell(a, `cat /s/${KEYRING_OUT}`));
  if (r.code !== 0)
    throw new SetupError(`the backup's keyring was not written: ${tail(r.err)}`, 1, stepFix(r.err));
  // the file stays until KET_ENCRYPTION_KEYS holds the keyring: a parse or write failure keeps it
  const value = keyringValue(r.out);
  const write = steps.find((s) => s.kind === "docker" && s.secret === "KET_ENCRYPTION_KEYS");
  if (write?.kind !== "docker")
    throw new SetupError(
      "the install plan has no KET_ENCRYPTION_KEYS step",
      1,
      "this is a bug in ket-setup: report it with your bill.toml",
    );
  const w = await docker(write.args, { input: value });
  if (w.code !== 0)
    throw new SetupError(`writing KET_ENCRYPTION_KEYS failed: exit ${w.code}`, 1, stepFix(w.err));
  a.secrets.KET_ENCRYPTION_KEYS = { value, source: "pasted" };
  await dropKeyringFile(docker, a);
}

/**
 * A restore of this name that stopped half-way holds nothing but part of a backup: it is removed so this one can start
 * from empty. "stop" when the answer is no.
 */
async function clearUnfinished(
  docker: Docker,
  ui: Ui,
  name: string,
  image: string,
  opts: RestoreOpts,
): Promise<"none" | "cleared" | "stop"> {
  const state = await gather(docker, name, image, []);
  if (!state.secretFiles.has(RESTORE_MARK) || state.containers.has(names(name).ket)) return "none";
  ui.warn(`An earlier restore of ${name} did not finish.`);
  if (!opts.yes && !(await ui.confirm("Remove it and start over?", true))) {
    ui.info("Nothing was changed.");
    return "stop";
  }
  // its name was just confirmed, and everything in its volumes came from the backup
  const typed: Ui = { ...ui, text: async () => name };
  const code = await uninstall(docker, typed, {
    name,
    volumes: true,
    images: false,
    yes: true,
    dryRun: false,
  });
  return code === 0 ? "cleared" : "stop";
}

export async function restore(docker: Docker, ui: Ui, opts: RestoreOpts): Promise<number> {
  const cwd = opts.cwd ?? process.cwd();
  ui.say(
    `ket-setup ${opts.setupVersion} restore${opts.dryRun ? " (dry run: nothing is changed, the backup is not read)" : ""}`,
  );
  const fromArg = opts.from === undefined ? null : parseSource(opts.from, cwd);
  if (typeof fromArg === "string")
    throw new SetupError(
      `source: ${fromArg}`,
      2,
      "pass --from with an s3://, r2://, hf://buckets/… or file:// address, or a file path",
    );
  const src =
    fromArg ??
    (parseSource(
      await ui.text("Backup (s3://, r2://, hf://buckets/…, file:// URL or a file path)", {
        validate: (v) => {
          const s = parseSource(v, cwd);
          return typeof s === "string" ? s : null;
        },
      }),
      cwd,
    ) as Source);
  const io = opts.io ?? nodeIo;
  if (src.kind === "file" && !opts.dryRun && !io.exists(src.path)) {
    throw new SetupError(`${src.path} does not exist`, 2, "check the path of the .ketbak file");
  }
  const billed = opts.bill === undefined ? null : fromBill(opts.bill);
  if (billed !== null && opts.name !== undefined && opts.name !== billed.name)
    throw new SetupError(
      `--name ${opts.name} differs from the bill's name ${billed.name}`,
      2,
      "use the name from the bill, or leave out --name",
    );
  const image = billed?.image ?? opts.image;

  const q = opts.yes ? defaultsUi(ui) : ui;
  let memBytes = 0;
  let name = billed?.name ?? opts.name;
  let cleared = false;
  let h: HeaderFacts | null = null;
  const env: Record<string, string> = {};
  if (!opts.dryRun) {
    const info = await dockerHost(docker, ui, opts);
    memBytes = info.memBytes;
    newMemory(info, opts);
    await fetchImage(docker, ui, image);
    // before the disk check: what an unfinished restore holds may be the space this one needs
    name ??= await askName(q);
    const earlier = await clearUnfinished(docker, ui, name, image, opts);
    if (earlier === "stop") return 1;
    cleared = earlier === "cleared";
    await newDisk(docker, image, opts);
    if (billed !== null) await pullDocs(docker, ui, billed);
    Object.assign(env, await askCredentials(ui, src, opts));
    h = await inspect(docker, ui, image, src, env);
    ui.info(
      `Backup ${h.backupId || "?"} · ${h.scope || "?"} · Ket ${h.ketVersion || "?"} · ${h.createdAt || "?"} · ${h.appDbKind}/${h.analyticsKind} (any app DB and analytics kind can receive it)`,
    );
    if (h.unauthenticated) {
      ui.warn(
        "the header is not authenticated (no keyring, no encryption): tampering is not detected",
      );
      const ok =
        opts.acceptUnauthenticated ||
        (!opts.yes && (await ui.confirm("Restore an unauthenticated backup?", false)));
      if (!ok)
        throw new SetupError(
          "the backup's header is not authenticated, so nobody can tell whether it was changed",
          2,
          "when you trust its source, pass --accept-unauthenticated",
        );
    }
  }

  // the install: a bill, or the questions (no owner account: the backup has its members)
  let a: Answers;
  if (billed !== null) {
    a = billed;
    await resolveSecrets(ui, a, emptyState(), opts.dryRun, async () => false);
  } else {
    const ctx: AskCtx = {
      ui: q,
      image: opts.image,
      name,
      expert: opts.expert,
      memBytes,
      ...(opts.dryRun || opts.yes ? {} : { portProblem: portAsk(docker, opts) }),
      restore: true,
      check: opts.dryRun ? async () => null : realChecks(docker, opts.image),
      mapCount: opts.dryRun ? async () => null : realMapCount(docker, opts.image),
    };
    a = await ask(ctx);
  }

  const flags: string[] = [];
  let fromBackup = false;
  if (h !== null) {
    const k = keyPlan(h, a.secrets.KET_ENCRYPTION_KEYS);
    if (k.warning !== null) {
      ui.warn(k.warning);
      if (!opts.yes && !(await ui.confirm("Restore with a new keyring?", false)))
        throw new SetupError("Nothing was created.", 1, "");
    }
    if (k.needPassphrase) {
      const pw = opts.env.KET_BACKUP_PASSPHRASE;
      env.KET_BACKUP_PASSPHRASE =
        pw !== undefined && pw !== ""
          ? pw
          : await ui.password("Backup passphrase", {
              validate: (v) => (v === "" ? "the passphrase" : null),
            });
    }
    if (k.keyringFromBackup) {
      fromBackup = true;
      flags.push("--keyring-out", `${KEYRING_DIR}/${KEYRING_OUT}`);
    }
  } else if (opts.env.KET_BACKUP_PASSPHRASE) {
    env.KET_BACKUP_PASSPHRASE = opts.env.KET_BACKUP_PASSPHRASE;
  }
  if (opts.acceptUnauthenticated) flags.push("--accept-unauthenticated");
  if (opts.skipPreverify) flags.push("--skip-preverify");

  const steps = planInstall(a, opts.setupVersion);
  const [before, ketSteps] = split(a, steps);
  const first = afterVolumes(before, [restoreMarkStep(a.name, a.image, shown(src))]);
  // lifts the mark; built when it runs: the keyring may come out of the backup in between
  const kept = () =>
    saveBillStep(a.name, a.image, toBill(a, opts.setupVersion, today()), "restored");
  const cmd = restoreArgs(a, src, env, flags);
  ui.say("");
  for (const l of summary(a).filter((x) => !x.startsWith("Owner"))) ui.say(`  ${l}`);
  ui.say(`  Restore      ${shown(src)} (empty mode)`);
  ui.say("");
  if (opts.dryRun) {
    printPlan(ui, first);
    const secrets = Object.keys(env).length > 0 ? "   # env: backup credentials, not shown" : "";
    ui.say(`${commandLine(cmd)}${secrets}`);
    printPlan(ui, [kept(), ...ketSteps]);
    return 0;
  }
  const low = memoryWarning(a, memBytes);
  if (low !== null) ui.warn(low);
  // the storage is looked at below (checkEmpty); databases elsewhere are only named
  const left = outsideDbs(a);
  if (cleared && left.length > 0)
    ui.warn(
      `The earlier restore may have left data that ket-setup cannot remove. When this one goes to the same place, first ${emptyFix(left)}`,
    );
  if (!opts.yes && !(await ui.confirm("Create the install and restore the backup?", true))) {
    ui.info("Nothing was created.");
    return 1;
  }
  await preflight(docker, a, steps);
  await checkAnswers(docker, a, steps, opts);
  await checkEmpty(docker, a);
  await pullDatabases(docker, ui, a, steps);
  await apply(docker, ui, first, opts);
  if (fromBackup) await keyringFile(docker, a);

  // Ket is not running: the CLI restore is the dead-instance path (13 §8), schema migrated, loaded and verified
  const r = await ui.spin(`Restoring ${shown(src)} (empty mode)`, () => docker(cmd, { env }));
  const report = jsonOf(r.out);
  if (r.code !== 0) {
    if (fromBackup) await dropKeyringFile(docker, a);
    for (const m of Array.isArray(report?.mismatches) ? report.mismatches.map(obj) : [])
      ui.fail(`${String(m.table)}: ${String(m.reason)}`);
    ui.warn("Ket was not started. Running the restore again replaces this unfinished one.");
    await leftover(docker, ui, first, opts);
    throw new SetupError(
      `restore failed (exit ${r.code}${exitReason[r.code] ? `: ${exitReason[r.code]}` : ""}): ${tail(r.err) || tail(r.out)}`,
      r.code >= 2 && r.code <= 5 ? r.code : 1,
      restoreFix(r.code, r.err, a),
    );
  }
  const c = obj(report?.counts);
  ui.ok(
    `Restored ${String(c.rows ?? "?")} rows in ${String(c.tables ?? "?")} tables, ${String(c.objects ?? "?")} objects; counts verified against the backup`,
  );
  for (const w of Array.isArray(report?.warnings) ? report.warnings : []) ui.warn(String(w));
  if (fromBackup) {
    await ui.spin("Keyring from the backup → KET_ENCRYPTION_KEYS", () =>
      keyringFromBackup(docker, a, steps),
    );
  }

  await apply(
    docker,
    ui,
    [kept(), ...ketSteps],
    { ...opts, resume: `ket-setup --name ${a.name}` },
    false,
  );
  const n = names(a.name);
  ui.ok(`Ket is up: ${a.publicUrl}`);
  ui.say(`  logs:    docker logs -f ${n.ket}`);
  ui.say("  sign in with an account of the backed-up install");
  ui.say(`  secrets: in the Docker volume ${n.secrets} (never on the host)`);
  if (billed === null) await offerBill(opts.yes ? defaultsUi(ui) : ui, a, opts);
  return 0;
}
