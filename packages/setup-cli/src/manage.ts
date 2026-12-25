// An existing install (11 §12.5–§12.6): `--bill` reconcile and upgrade, `status`, `uninstall`. Every Docker object
// of an install carries `io.ket.install=<name>`; containers also carry `io.ket.spec`, the hash of their run
// arguments, so a reconcile keeps what is unchanged and recreates only what the bill changed.
import { fromBill, setBillTag, splitImage, toBill } from "./bill.ts";
import type { Docker } from "./docker.ts";
import {
  apply,
  checkAnswers,
  dockerHost,
  fetchImage,
  type InstallOpts,
  newDisk,
  newMemory,
  nodeIo,
  printPlan,
  pullDatabases,
  pullDocs,
  realMapCount,
  today,
} from "./install.ts";
import {
  type Answers,
  DORIS_MAP_COUNT,
  names,
  VERSION,
  validKeyBase,
  validKeyring,
} from "./model.ts";
import { billHeader, ketOneOff, planInstall, runName, SPEC_LABEL, type Step } from "./plan.ts";
import { checkStorage, memoryWarning } from "./preflight.ts";
import {
  afterVolumes,
  RESTORE_MARK,
  readSaved,
  SAVED_BILL,
  sameBill,
  saveBillStep,
  savedOf,
} from "./saved.ts";
import { genKeyBase, genKeyring, genPassword, managedAppSecrets } from "./secrets.ts";
import { SetupError, type Ui } from "./tui.ts";

export interface Container {
  spec: string;
  image: string;
  state: string;
  status: string;
}

/** What exists of an install: only objects carrying its label count as its own. */
export interface State {
  networks: Set<string>;
  volumes: Set<string>;
  containers: Map<string, Container>;
  /** Planned names taken by objects without the install label. */
  foreign: string[];
  /** Files present in the secrets volume. */
  secretFiles: Set<string>;
}

const label = (name: string) => `label=io.ket.install=${name}`;
const rows = (s: string): string[] =>
  s
    .split("\n")
    .map((l) => l.trim())
    .filter((l) => l !== "");

export async function gather(
  docker: Docker,
  name: string,
  image: string,
  steps: Step[],
): Promise<State> {
  const ps = await docker([
    "ps",
    "-a",
    "--filter",
    label(name),
    "--format",
    `{{.Names}}\t{{.Label "${SPEC_LABEL}"}}\t{{.Image}}\t{{.State}}\t{{.Status}}`,
  ]);
  if (ps.code !== 0)
    throw new SetupError(
      `docker ps failed: ${ps.err.trim()}`,
      1,
      "start Docker and check that docker ps works for this user",
    );
  const containers = new Map<string, Container>();
  for (const l of rows(ps.out)) {
    const [n = "", spec = "", img = "", state = "", status = ""] = l.split("\t");
    containers.set(n, { spec, image: img, state, status });
  }
  const ls = async (kind: "network" | "volume") =>
    new Set(
      rows((await docker([kind, "ls", "--filter", label(name), "--format", "{{.Name}}"])).out),
    );
  const networks = await ls("network");
  const volumes = await ls("volume");
  const foreign: string[] = [];
  for (const s of steps) {
    if (s.kind !== "docker") continue;
    const [verb, sub] = s.args;
    const last = s.args[s.args.length - 1];
    const run = runName(s.args);
    if (verb === "network" && sub === "create" && !networks.has(last)) {
      if ((await docker(["network", "inspect", last])).code === 0) foreign.push(`network ${last}`);
    } else if (verb === "volume" && sub === "create" && !volumes.has(last)) {
      if ((await docker(["volume", "inspect", last])).code === 0) foreign.push(`volume ${last}`);
    } else if (run !== null && !containers.has(run)) {
      if ((await docker(["container", "inspect", run])).code === 0)
        foreign.push(`container ${run}`);
    }
  }
  const secretFiles = new Set<string>();
  const sv = names(name).secrets;
  if (volumes.has(sv) && image !== "") {
    const r = await docker([
      "run",
      "--rm",
      "--network",
      "none",
      "-v",
      `${sv}:/s:ro`,
      "--entrypoint",
      "ls",
      image,
      "-1A",
      "/s",
    ]);
    if (r.code !== 0)
      throw new SetupError(
        `cannot list the volume ${sv}: ${r.err.trim()}`,
        1,
        `check it with docker volume inspect ${sv}`,
      );
    for (const f of rows(r.out)) secretFiles.add(f);
  }
  return { networks, volumes, containers, foreign, secretFiles };
}

export interface Diff {
  create: string[];
  recreate: string[];
  keep: string[];
  /** Containers of the install the bill no longer has. */
  extra: string[];
}

const specOf = (args: string[]): string =>
  (args.find((x) => x.startsWith(`${SPEC_LABEL}=`)) ?? "").slice(SPEC_LABEL.length + 1);

export function diff(steps: Step[], state: State): Diff {
  const d: Diff = { create: [], recreate: [], keep: [], extra: [] };
  const planned = new Set<string>();
  for (const s of steps) {
    const run = s.kind === "docker" ? runName(s.args) : null;
    if (s.kind !== "docker" || run === null) continue;
    planned.add(run);
    const have = state.containers.get(run);
    if (!have) d.create.push(run);
    else if (have.spec !== specOf(s.args)) d.recreate.push(run);
    else d.keep.push(run);
  }
  d.extra = [...state.containers.keys()].filter((c) => !planned.has(c)).sort();
  return d;
}

/** The plan minus what exists; `recreate` containers are stopped and removed before they are run again. */
export function reconcileSteps(steps: Step[], state: State, recreate: Set<string>): Step[] {
  const out: Step[] = [];
  for (const s of steps) {
    if (s.kind !== "docker") {
      out.push(s);
      continue;
    }
    const [verb, sub] = s.args;
    const last = s.args[s.args.length - 1];
    const run = runName(s.args);
    if (verb === "network" && sub === "create" && state.networks.has(last)) continue;
    if (verb === "volume" && sub === "create" && state.volumes.has(last)) continue;
    if (s.secret !== undefined && state.secretFiles.has(s.secret)) continue;
    const have = run === null ? undefined : state.containers.get(run);
    if (run !== null && have) {
      if (!recreate.has(run)) {
        // a kept container that was stopped (docker stop, a host reboot of a `no`-restart daemon) is started again
        if (have.state === "exited" || have.state === "created")
          out.push({ kind: "docker", label: `Start ${run}`, args: ["start", run] });
        continue;
      }
      out.push({ kind: "docker", label: `Stop ${run}`, args: ["stop", "-t", "30", run] });
      out.push({ kind: "docker", label: `Remove ${run}`, args: ["rm", run] });
    }
    out.push(s);
  }
  return out;
}

/**
 * Fills the secrets missing from the volume (11 §12.5): generated ones are generated again, pasted ones are asked
 * for on a TTY; without a TTY a missing pasted secret fails. Credentials a database volume already holds (`used`),
 * and the keyring of existing data (`dataPresent`), are never regenerated. Returns the files it generated.
 */
export async function resolveSecrets(
  ui: Ui,
  a: Answers,
  state: State,
  dryRun: boolean,
  dataPresent: () => Promise<boolean> = async () =>
    a.storage.kind !== "volume" || state.volumes.has(a.storage.source),
  used: (volume: string) => Promise<boolean> = async (v) => state.volumes.has(v),
): Promise<string[]> {
  const n = names(a.name);
  const missing = new Set(Object.keys(a.secrets).filter((f) => !state.secretFiles.has(f)));
  const generated: string[] = [];
  if (dryRun) {
    for (const f of missing) a.secrets[f].value = "<secret>";
    return generated;
  }
  const lost = (file: string, why: string): never => {
    throw new SetupError(
      `the secret ${file} is missing from ${n.secrets} and ${why}`,
      1,
      `put it back: docker run --rm -i -e KET_SECRETS_DIR=/s -v ${n.secrets}:/s ${a.image} secrets put ${file}`,
    );
  };
  const appKind = a.appDb.kind;
  if (a.appDb.managed && appKind !== "sqlite") {
    const group = Object.keys(managedAppSecrets(appKind, a.name));
    const gone = group.filter((f) => missing.has(f));
    if (gone.length > 0) {
      const volume = appKind === "postgres" ? n.postgres : n.libsql;
      const held = await used(volume);
      if (held && gone.length < group.length)
        lost(gone[0], `${group.join(" and ")} belong together`);
      if (held) lost(gone[0], `the database in ${volume} keeps its credentials`);
      if (group.some((f) => a.secrets[f].source !== "generated")) lost(gone[0], "it was pasted");
      Object.assign(a.secrets, managedAppSecrets(appKind, a.name));
      for (const f of group) {
        missing.delete(f);
        // one of the pair may be there from a run that stopped between the two: both are written again
        state.secretFiles.delete(f);
      }
      generated.push(...group);
    }
  }
  const gens: Record<string, () => string> = {
    KET_SECRET_KEY_BASE: genKeyBase,
    KET_ENCRYPTION_KEYS: genKeyring,
    KET_CH_PASSWORD: genPassword,
    KET_DORIS_PASSWORD: genPassword,
  };
  for (const f of [...missing].sort()) {
    const s = a.secrets[f];
    if (f === "KET_DORIS_PASSWORD" && a.analytics.managed && (await used(n.dorisFe)))
      lost(f, `Doris in ${n.dorisFe} keeps its root password`);
    // a pasted keyring is asked for: typing the old one is how existing data is reattached
    if (f === "KET_ENCRYPTION_KEYS" && s.source === "generated" && (await dataPresent()))
      lost(f, `the data in ${a.storage.source} is encrypted with it`);
    if (s.source === "generated" && gens[f]) {
      s.value = gens[f]();
      generated.push(f);
      ui.info(`${f}: missing, generated`);
      continue;
    }
    if (!ui.tty) lost(f, "it was pasted: run on a terminal to type it");
    const validate =
      f === "KET_SECRET_KEY_BASE"
        ? validKeyBase
        : f === "KET_ENCRYPTION_KEYS"
          ? validKeyring
          : (v: string) => (v === "" ? "a value" : null);
    s.value = await ui.password(`${f} (missing from ${n.secrets})`, { validate });
  }
  return generated;
}

/** Whether the Ket data (volume, existing volume or bind path) holds anything: then its keyring must not change. */
async function hasData(docker: Docker, a: Answers, state: State): Promise<boolean> {
  if (a.storage.kind === "volume" && !state.volumes.has(a.storage.source)) return false;
  return holds(docker, a.image, dataMount(a));
}

/** The storage of Ket's data at /v. */
export const dataMount = (a: Answers, readonly = true): string[] =>
  a.storage.kind === "bind"
    ? ["--mount", `type=bind,source=${a.storage.source},target=/v${readonly ? ",readonly" : ""}`]
    : ["-v", `${a.storage.source}:/v${readonly ? ":ro" : ""}`];

/** Whether what `mount` puts at /v has any file: the volumes of a run that stopped early are still empty. */
async function holds(docker: Docker, image: string, mount: string[]): Promise<boolean> {
  const r = await docker([
    "run",
    "--rm",
    "--network",
    "none",
    ...mount,
    "--entrypoint",
    "ls",
    image,
    "-A",
    "/v",
  ]);
  // unreadable counts as data: a new keyring would lock it out for good
  return r.code !== 0 || r.out.trim() !== "";
}

/** Before an image change of the Ket container: pending migrations decide whether rolling back stays possible. */
async function upgradeCheck(docker: Docker, ui: Ui, a: Answers, from: string, yes: boolean) {
  const [, oldTag] = splitImage(from);
  ui.info(`Upgrade ${from} → ${a.image}`);
  const r = await ui.spin("Pending schema migrations", () =>
    docker(ketOneOff(a, a.image, ["schema", "status"])),
  );
  const text = `${r.out}\n${r.err}`;
  const pending = rows(text).filter((l) => /pending/.test(l));
  if (r.code !== 0) {
    ui.warn(`schema status failed: ${rows(text)[0] ?? `exit ${r.code}`}`);
  } else if (pending.length > 0) {
    for (const l of pending) ui.warn(l.replace(/^[^A-Za-z]+/, ""));
    ui.warn(`Ket migrates at boot: once it has, going back to the tag ${oldTag} is not possible.`);
  } else {
    ui.info(`No pending migrations: putting the tag ${oldTag} back stays possible.`);
  }
  if (!yes && !(await ui.confirm(`Recreate the Ket container with ${a.image}?`, true))) {
    throw new SetupError("Nothing was changed.", 1, "");
  }
}

export interface BillOpts extends InstallOpts {
  /** The bill's text. */
  bill: string;
}

/** A restore that never finished: starting Ket on half of the data would look like a working install. */
export const unfinishedRestore = (name: string): SetupError =>
  new SetupError(
    `${name} is a restore that did not finish, so its data is incomplete`,
    1,
    `run the restore again, it replaces this one: ket-setup restore --name ${name} --from <backup>; or remove it: ket-setup uninstall --name ${name} --volumes`,
  );

/** `ket-setup --bill`: steps 1–5 without questions, as a reconcile against what exists (11 §12.5). */
export async function billInstall(docker: Docker, ui: Ui, opts: BillOpts): Promise<number> {
  const a = fromBill(opts.bill);
  if (opts.name !== undefined && opts.name !== a.name) {
    throw new SetupError(
      `--name ${opts.name} differs from the bill's name ${a.name}`,
      2,
      "use the name from the bill, or leave out --name",
    );
  }
  const n = names(a.name);
  ui.say(billHeader(a, opts.setupVersion, opts.dryRun));
  if (opts.dryRun) {
    await resolveSecrets(ui, a, emptyState(), true);
    printPlan(
      ui,
      afterVolumes(planInstall(a, opts.setupVersion), [
        saveBillStep(a.name, a.image, toBill(a, opts.setupVersion, today())),
      ]),
    );
    return 0;
  }
  const info = await dockerHost(docker, ui, opts);
  await fetchImage(docker, ui, a.image);
  await pullDocs(docker, ui, a);
  const state = await gather(docker, a.name, a.image, planInstall(a, opts.setupVersion));
  if (state.foreign.length > 0) {
    throw new SetupError(
      `these names are taken by objects that are not part of the install ${a.name}: ${state.foreign.join(", ")}`,
      1,
      "rename or remove them (docker rename, docker rm), or choose another name in the bill",
    );
  }
  if (state.secretFiles.has(RESTORE_MARK)) throw unfinishedRestore(a.name);
  const fresh = state.containers.size === 0 && state.volumes.size === 0;
  if (fresh) {
    newMemory(info, opts);
    await newDisk(docker, a.image, opts);
  }
  // before anything mounts it: docker run creates a volume that is missing
  await checkStorage(docker, a);
  const generated = await resolveSecrets(
    ui,
    a,
    state,
    false,
    () => hasData(docker, a, state),
    async (v) => state.volumes.has(v) && (await holds(docker, a.image, ["-v", `${v}:/v:ro`])),
  );
  const steps = planInstall(a, opts.setupVersion);
  const d = diff(steps, state);
  const recreate = new Set<string>();
  // ClickHouse takes its password from the file only when its container is created, Ket reads it at boot: a new
  // password recreates both, or the run would report "up to date" while Ket is refused
  if (generated.includes("KET_CH_PASSWORD") && a.analytics.managed) {
    for (const c of [n.clickhouse, n.ket]) {
      if (!d.keep.includes(c)) continue;
      d.keep = d.keep.filter((x) => x !== c);
      recreate.add(c);
      ui.info(`${c}: recreated for the new KET_CH_PASSWORD`);
    }
  }
  for (const c of d.recreate) {
    if (c === n.ket) {
      const from = state.containers.get(c)?.image ?? "";
      if (from !== a.image) await upgradeCheck(docker, ui, a, from, opts.yes);
      recreate.add(c);
    } else if (c === n.docs) {
      // no volume, nothing to lose: a new tag (following Ket's) or setting just recreates it
      recreate.add(c);
    } else if (
      opts.yes ||
      (await ui.confirm(
        `${c} differs from the bill (image or settings): recreate it? Its volume stays.`,
        false,
      ))
    ) {
      recreate.add(c);
    } else {
      ui.warn(`${c} kept as it is`);
    }
  }
  const stops: Step[] = [];
  for (const c of d.extra) {
    if (c === n.docs) {
      // [docs] enabled = false or removed: stopped (Ket loses KET_DOCS_UPSTREAM), removed only by uninstall
      if (state.containers.get(c)?.state === "running")
        stops.push({ kind: "docker", label: `Stop ${c}`, args: ["stop", "-t", "10", c] });
      ui.info(`${c}: [docs] is off, the container is stopped (ket-setup uninstall removes it)`);
      continue;
    }
    ui.warn(
      `${c} is not in the bill: left in place (ket-setup uninstall removes the whole install)`,
    );
  }
  for (const c of d.keep) ui.info(`${c} unchanged`);
  const starts = d.keep.filter((c) => state.containers.get(c)?.state !== "running");
  const touched = new Set([...d.create, ...recreate, ...starts]);
  if (touched.size > 0) {
    const low = memoryWarning(a, info.memBytes);
    if (low !== null) ui.warn(low);
    if (a.analytics.kind === "doris" && a.analytics.managed) {
      const count = await realMapCount(docker, a.image)();
      if (count !== null && count < DORIS_MAP_COUNT)
        ui.warn(
          `vm.max_map_count is ${count}, Doris needs ${DORIS_MAP_COUNT}: sudo sysctl -w vm.max_map_count=${DORIS_MAP_COUNT} (Docker Desktop: wsl -d docker-desktop sysctl -w vm.max_map_count=${DORIS_MAP_COUNT})`,
        );
    }
    // room is asked of a new install only
    await checkAnswers(docker, a, steps, fresh ? opts : { ...opts, minDisk: 0 }, touched);
    await pullDatabases(docker, ui, a, steps);
  }
  const text = toBill(a, opts.setupVersion, today());
  const kept = state.secretFiles.has(SAVED_BILL) ? await readSaved(docker, a.name, a.image) : null;
  const save = kept !== null && sameBill(kept, text) ? [] : [saveBillStep(a.name, a.image, text)];
  await apply(
    docker,
    ui,
    [...afterVolumes(reconcileSteps(steps, state, recreate), save), ...stops],
    opts,
    fresh,
  );
  const changed = [...d.create, ...recreate];
  if (changed.length > 0) ui.ok(`Created or recreated: ${changed.join(", ")}`);
  if (changed.length === 0 && stops.length === 0) ui.ok(`${a.name} is up to date`);
  ui.ok(`Ket is up: ${a.publicUrl}`);
  return 0;
}

export const emptyState = (): State => ({
  networks: new Set(),
  volumes: new Set(),
  containers: new Map(),
  foreign: [],
  secretFiles: new Set(),
});

/** Compares dotted numeric tags (`1.2.0`, `v1.2`); null when either is not one (`latest`, `main`). */
export function compareTags(x: string, y: string): number | null {
  const parts = (t: string) =>
    /^v?\d+(\.\d+)*$/.test(t) ? t.replace(/^v/, "").split(".").map(Number) : null;
  const [p, q] = [parts(x), parts(y)];
  if (p === null || q === null) return null;
  for (let i = 0; i < Math.max(p.length, q.length); i++) {
    const d = (p[i] ?? 0) - (q[i] ?? 0);
    if (d !== 0) return Math.sign(d);
  }
  return 0;
}

/**
 * `ket-setup upgrade [--version X]`: sets `[image] tag`, reconciles, and writes the bill back on success. Without
 * --version the tag is this ket-setup's own version, never one older than the bill's (a downgrade past migrations).
 * Without a bill file, the bill kept in the secrets volume is used, and only that one is updated.
 */
export async function upgrade(
  docker: Docker,
  ui: Ui,
  opts: InstallOpts & { billPath: string; tag?: string },
): Promise<number> {
  const io = opts.io ?? nodeIo;
  const file = io.exists(opts.billPath);
  const name = opts.name ?? "ket";
  const before = file ? io.read(opts.billPath) : await savedOf(docker, name, opts.image);
  if (before === null)
    throw new SetupError(
      `${opts.billPath} does not exist, and ${name} keeps no bill in its secrets volume`,
      2,
      "run ket-setup upgrade in the folder of your bill.toml, or pass --bill <file> or --name <install>",
    );
  let tag = opts.tag;
  if (tag === undefined) {
    const [, current] = splitImage(fromBill(before).image);
    const cmp = compareTags(VERSION, current);
    if (cmp === null || cmp < 0) {
      throw new SetupError(
        `the bill's tag ${current} is newer than this ket-setup ${VERSION} or not a version`,
        2,
        "pass --version <tag>, or download the newest ket-setup",
      );
    }
    tag = VERSION;
  }
  const text = setBillTag(before, tag);
  const code = await billInstall(docker, ui, { ...opts, bill: text });
  if (code === 0 && !opts.dryRun && file) {
    io.write(opts.billPath, text);
    ui.ok(`${opts.billPath}: [image] tag = "${tag}"`);
  }
  return code;
}

async function volumeSize(docker: Docker, image: string, volume: string): Promise<string> {
  if (image === "") return "?";
  const r = await docker([
    "run",
    "--rm",
    "--network",
    "none",
    "-v",
    `${volume}:/v:ro`,
    "--entrypoint",
    "du",
    image,
    "-sh",
    "/v",
  ]);
  return r.code === 0 ? (r.out.trim().split(/\s+/)[0] ?? "?") : "?";
}

/** `ket-setup status`: containers, health, image tags, volumes and sizes, and drift from the bill when there is one. */
export async function status(
  docker: Docker,
  ui: Ui,
  opts: { name: string; bill?: string; setupVersion: string; image: string },
): Promise<number> {
  const saved = opts.bill === undefined ? await savedOf(docker, opts.name, opts.image) : null;
  const text = opts.bill ?? saved;
  const a = text === null ? null : fromBill(text);
  const name = a?.name ?? opts.name;
  const steps = a ? planInstall(a, opts.setupVersion) : [];
  const state = await gather(docker, name, "", steps);
  if (state.containers.size === 0 && state.networks.size === 0 && state.volumes.size === 0) {
    ui.warn(`no install named ${name} on this Docker host`);
    return 1;
  }
  ui.say(`Install ${name}`);
  for (const [c, v] of [...state.containers].sort((x, y) => x[0].localeCompare(y[0]))) {
    const mark = v.state === "running" && !/unhealthy|starting/.test(v.status) ? ui.ok : ui.warn;
    mark.call(ui, `${c}  ${v.status}  ${v.image}`);
  }
  for (const net of state.networks) ui.info(`network ${net}`);
  const image =
    state.containers.get(names(name).ket)?.image ?? [...state.containers.values()][0]?.image ?? "";
  for (const v of [...state.volumes].sort())
    ui.info(`volume ${v}  ${await volumeSize(docker, image, v)}`);
  if (a) {
    const d = diff(steps, state);
    const drift = [
      ...d.create.map((c) => `${c}: in the bill, not created`),
      ...d.recreate.map((c) => `${c}: differs from the bill (ket-setup --bill reconciles it)`),
      ...d.extra
        .filter((c) => c !== names(name).docs || state.containers.get(c)?.state === "running")
        .map((c) => `${c}: not in the bill`),
    ];
    if (drift.length === 0)
      ui.ok(saved === null ? "matches the bill" : "matches the bill kept in its secrets volume");
    for (const l of drift) ui.warn(`drift: ${l}`);
  } else {
    ui.info("no bill.toml here and none in the secrets volume: drift not checked (--bill <file>)");
  }
  return 0;
}

/** `ket-setup uninstall`: removes the labeled containers and network; volumes only with --volumes (11 §12.6). */
export async function uninstall(
  docker: Docker,
  ui: Ui,
  opts: { name: string; volumes: boolean; images: boolean; yes: boolean; dryRun: boolean },
): Promise<number> {
  const state = await gather(docker, opts.name, "", []);
  const containers = [...state.containers.keys()].sort();
  if (containers.length === 0 && state.networks.size === 0 && state.volumes.size === 0) {
    ui.warn(`no install named ${opts.name} on this Docker host`);
    return 1;
  }
  const imgs = [...new Set([...state.containers.values()].map((c) => c.image))].sort();
  const cmds: string[][] = [
    ...containers.map((c) => ["rm", "-f", c]),
    ...[...state.networks].map((x) => ["network", "rm", x]),
  ];
  const vols = [...state.volumes].sort();
  if (opts.volumes) {
    ui.warn("--volumes deletes every database and file of this install:");
    for (const v of vols) ui.say(`  ${v}  ${await volumeSize(docker, imgs[0] ?? "", v)}`);
    cmds.push(...vols.map((v) => ["volume", "rm", v]));
  }
  if (opts.images) cmds.push(...imgs.map((i) => ["image", "rm", i]));
  if (opts.dryRun) {
    for (const c of cmds) ui.say(["docker", ...c].join(" "));
    return 0;
  }
  if (opts.volumes) {
    await ui.text(`Type the install name (${opts.name}) to delete its volumes`, {
      validate: (v) => (v === opts.name ? null : `type ${opts.name}`),
    });
  } else if (
    !opts.yes &&
    !(await ui.confirm(
      `Remove ${containers.length} containers and the network of ${opts.name}?`,
      true,
    ))
  ) {
    ui.info("Nothing was removed.");
    return 1;
  }
  let failed = 0;
  for (const c of cmds) {
    const r = await docker(c);
    if (r.code === 0) ui.ok(`docker ${c.join(" ")}`);
    else {
      failed++;
      ui.fail(`docker ${c.join(" ")}: ${r.err.trim().split("\n")[0] ?? ""}`);
    }
  }
  if (!opts.volumes && vols.length > 0)
    ui.info(`volumes kept: ${vols.join(", ")} (ket-setup uninstall --volumes removes them)`);
  ui.info(
    `bill.toml and ghcr.io credentials are left alone${opts.images ? "" : ", and so are the images"}`,
  );
  return failed === 0 ? 0 : 1;
}
