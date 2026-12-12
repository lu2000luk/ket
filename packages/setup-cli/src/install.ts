// `ket-setup` (install): 11 §12.3 steps 1–5. Everything goes through the docker CLI; --dry-run prints the commands
// that would change something instead of running them.
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { toBill } from "./bill.ts";
import { commandLine, type Docker } from "./docker.ts";
import { type Answers, MIN_DOCKER_MAJOR, names } from "./model.ts";
import { planInstall, type Step } from "./plan.ts";
import { type AskCtx, ask, type ConnCheck, summary } from "./questions.ts";
import { SetupError, type Ui } from "./tui.ts";

export interface InstallOpts {
  image: string;
  setupVersion: string;
  name?: string;
  dryRun: boolean;
  yes: boolean;
  expert: boolean;
  /** ms between health polls (tests use 0). */
  pollMs?: number;
  /** health polls before giving up. */
  polls?: number;
  /** Where bill.toml is offered (default: the working directory). */
  cwd?: string;
  io?: FileIo;
}

/** The only host files ket-setup touches: the bill it reads or is asked to write. */
export interface FileIo {
  exists: (path: string) => boolean;
  read: (path: string) => string;
  write: (path: string, text: string) => void;
}

export const nodeIo: FileIo = {
  exists: (p) => existsSync(p),
  read: (p) => readFileSync(p, "utf8"),
  write: (p, t) => writeFileSync(p, t, "utf8"),
};

export interface DockerInfo {
  client: string;
  server: string;
  os: string;
  arch: string;
  cpus: number;
  memBytes: number;
}

const major = (v: string): number => Number.parseInt(v.split(".")[0] ?? "0", 10) || 0;

/** The first JSON line of `out` (docker and ket doctor print one), or null. */
function parseJson(out: string): unknown {
  const line = out.split("\n").find((l) => l.trim().startsWith("{") || l.trim().startsWith("["));
  if (line === undefined) return null;
  try {
    return JSON.parse(line);
  } catch {
    return null;
  }
}

const field = (v: unknown, k: string): unknown =>
  typeof v === "object" && v !== null && !Array.isArray(v)
    ? (v as Record<string, unknown>)[k]
    : undefined;
const str = (v: unknown): string => (typeof v === "string" ? v : "");
const num = (v: unknown): number => (typeof v === "number" ? v : 0);

/** Step 1: client present, daemon reachable, server ≥ 24, socket access; never installs Docker. */
export async function checkDocker(docker: Docker): Promise<DockerInfo> {
  const v = await docker(["version", "--format", "{{json .}}"]);
  const text = `${v.out}\n${v.err}`;
  if (v.code === 127) {
    throw new SetupError(
      "docker is not installed or not on PATH. Install Docker Engine 24+ or Docker Desktop: https://docs.docker.com/get-docker/",
    );
  }
  if (/permission denied/i.test(text)) {
    throw new SetupError(
      "this user cannot reach the Docker socket. Add it to the docker group (sudo usermod -aG docker $USER, then log in again) or use rootless Docker.",
    );
  }
  const parsed = parseJson(v.out);
  const client = str(field(field(parsed, "Client"), "Version"));
  const server = str(field(field(parsed, "Server"), "Version"));
  if (client === "") throw new SetupError(`docker version failed: ${v.err.trim() || "no output"}`);
  if (server === "" || v.code !== 0) {
    throw new SetupError(
      "the Docker daemon is not reachable. Start Docker (Docker Desktop, or sudo systemctl start docker) and run ket-setup again.",
    );
  }
  if (major(server) < MIN_DOCKER_MAJOR) {
    throw new SetupError(
      `Docker Engine ${server} is too old: ket-setup needs ${MIN_DOCKER_MAJOR} or newer.`,
    );
  }
  const i = await docker(["info", "--format", "{{json .}}"]);
  const info = parseJson(i.out);
  return {
    client,
    server,
    os: str(field(info, "OperatingSystem")) || "unknown OS",
    arch: str(field(info, "Architecture")) || "unknown arch",
    cpus: num(field(info, "NCPU")),
    memBytes: num(field(info, "MemTotal")),
  };
}

/** Step 2: the image is readable; a private image gets one `docker login ghcr.io` (token on stdin). */
export async function checkImage(docker: Docker, ui: Ui, image: string): Promise<void> {
  const probe = () => docker(["manifest", "inspect", image]);
  let r = await ui.spin(`Checking ${image}`, () => probe());
  if (r.code === 0) return;
  if (!/unauthorized|denied|authentication required/i.test(r.err)) {
    throw new SetupError(`cannot read ${image}: ${r.err.trim() || "manifest inspect failed"}`);
  }
  ui.warn(`${image} is private: ghcr.io wants a GitHub login.`);
  ui.say("  Create a token with the read:packages scope at https://github.com/settings/tokens");
  ui.say("  (Docker's credential store keeps it; ket-setup never writes it).");
  const user = await ui.text("GitHub username", {
    validate: (v) => (/^[A-Za-z0-9-]{1,39}$/.test(v) ? null : "a GitHub username"),
  });
  const token = await ui.password("Token (read:packages)", {
    validate: (v) => (v.trim() === "" ? "the token" : null),
  });
  const login = await docker(["login", "ghcr.io", "-u", user, "--password-stdin"], {
    input: `${token.trim()}\n`,
  });
  if (login.code !== 0) throw new SetupError(`docker login ghcr.io failed: ${login.err.trim()}`);
  ui.ok("Logged in to ghcr.io");
  r = await probe();
  if (r.code !== 0) throw new SetupError(`still cannot read ${image}: ${r.err.trim()}`);
}

/** Step 3: pull with layer progress. */
export async function pull(docker: Docker, ui: Ui, image: string): Promise<void> {
  await ui.spin(`Pulling ${image}`, async (update) => {
    const layers = new Map<string, boolean>();
    const r = await docker(["pull", image], {
      onLine: (line) => {
        const m = /^([0-9a-f]{12}): (.+)$/.exec(line.trim());
        if (!m) return;
        layers.set(m[1], /Pull complete|Already exists/.test(m[2]) || layers.get(m[1]) === true);
        const doneCount = [...layers.values()].filter((x) => x).length;
        update(`Pulling ${image} (${doneCount}/${layers.size} layers)`);
      },
    });
    if (r.code !== 0) throw new SetupError(`docker pull ${image} failed: ${r.err.trim()}`);
    update(`Pulled ${image}`);
  });
}

/** The docs site image of an enabled `[docs]` table (same ghcr auth as Ket's). */
export async function pullDocs(docker: Docker, ui: Ui, a: Answers): Promise<void> {
  if (!a.docs?.enabled) return;
  await checkImage(docker, ui, a.docs.image);
  await pull(docker, ui, a.docs.image);
}

/** Connection tests against existing databases, run from a throwaway Ket container (secrets via env names). */
export function realChecks(
  docker: Docker,
  image: string,
): (c: ConnCheck) => Promise<string | null> {
  return async (c) => {
    const base = ["run", "--rm", "--add-host", "host.docker.internal:host-gateway"];
    if (c.kind === "doris") {
      // validated host (letters, digits, '.', '-') and integer ports: safe inside the Elixir literal
      const expr = [c.queryPort, c.httpPort]
        .map(
          (p) =>
            `case :gen_tcp.connect(~c"${c.host}", ${p}, [], 5000) do {:ok, s} -> :gen_tcp.close(s); e -> IO.puts("port ${p}: #{inspect(e)}"); System.halt(1) end`,
        )
        .join("; ");
      const r = await docker([...base, image, "eval", expr]);
      return r.code === 0 ? null : (r.out.trim() || r.err.trim() || "unreachable").split("\n")[0];
    }
    // `ket doctor --json` with only the store under test configured; a throwaway key base lets the config parse
    const env: Record<string, string> = { KET_SECRET_KEY_BASE: "x".repeat(64) };
    if (c.kind === "clickhouse") {
      env.KET_CH_URL = c.url;
      env.KET_CH_USER = c.user;
      if (c.password !== "") env.KET_CH_PASSWORD = c.password;
    } else {
      env.KET_APP_DB_URL = c.url;
    }
    const flags = Object.keys(env).flatMap((k) => ["-e", k]);
    const r = await docker([...base, ...flags, image, "doctor", "--json"], { env });
    const want = c.kind === "clickhouse" ? "ClickHouse" : "app DB";
    const parsed = parseJson(r.out);
    if (!Array.isArray(parsed)) {
      return `ket doctor gave no result: ${r.err.trim().split("\n")[0] ?? ""}`;
    }
    const results = parsed.map((x: unknown) => ({
      check: str(field(x, "check")),
      status: str(field(x, "status")),
      detail: str(field(x, "detail")),
    }));
    const config = results.find((x) => x.check === "config" && x.status === "error");
    if (config) return config.detail;
    const hit = results.find((x) => x.check === want);
    if (!hit) return `ket doctor did not check the ${want}`;
    return hit.status === "error" ? hit.detail : null;
  };
}

export function realMapCount(docker: Docker, image: string): () => Promise<number | null> {
  return async () => {
    const r = await docker([
      "run",
      "--rm",
      "--entrypoint",
      "cat",
      image,
      "/proc/sys/vm/max_map_count",
    ]);
    const n = Number.parseInt(r.out.trim(), 10);
    return r.code === 0 && Number.isFinite(n) ? n : null;
  };
}

/** Objects this install would create must not exist yet (re-runs reconcile through --bill, #204). */
export async function preflight(docker: Docker, a: Answers, steps: Step[]): Promise<void> {
  const taken: string[] = [];
  const ps = await docker([
    "ps",
    "-a",
    "--filter",
    `label=io.ket.install=${a.name}`,
    "--format",
    "{{.Names}}",
  ]);
  for (const c of ps.out.split("\n").filter((l) => l.trim() !== ""))
    taken.push(`container ${c.trim()}`);
  for (const s of steps) {
    if (s.kind !== "docker") continue;
    const [verb, sub] = s.args;
    if (verb === "network" && sub === "create") {
      const name = s.args[s.args.length - 1];
      if ((await docker(["network", "inspect", name])).code === 0) taken.push(`network ${name}`);
    } else if (verb === "volume" && sub === "create") {
      const name = s.args[s.args.length - 1];
      if ((await docker(["volume", "inspect", name])).code === 0) taken.push(`volume ${name}`);
    } else if (verb === "run" && s.args[1] === "-d") {
      const name = s.args[s.args.indexOf("--name") + 1];
      if (
        (await docker(["container", "inspect", name])).code === 0 &&
        !taken.includes(`container ${name}`)
      ) {
        taken.push(`container ${name}`);
      }
    }
  }
  if (
    a.storage.kind === "existing" &&
    (await docker(["volume", "inspect", a.storage.source])).code !== 0
  ) {
    throw new SetupError(`the volume ${a.storage.source} does not exist`);
  }
  if (taken.length > 0) {
    throw new SetupError(
      `an install named ${a.name} already exists (${taken.join(", ")}). Pick another name, reconcile it with ket-setup --bill bill.toml, or remove it first (ket-setup uninstall --name ${a.name}).`,
    );
  }
}

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

/** `r.err`'s first line with every word of the step's stdin (a secret, or SQL holding one) masked. */
export function redacted(err: string, input: string | undefined): string {
  let line = err.trim().split("\n")[0] ?? "";
  if (input === undefined) return line;
  const words = input.split(/[\s'"();,]+/).filter((w) => w.length >= 4);
  for (const w of words.sort((x, y) => y.length - x.length)) line = line.replaceAll(w, "***");
  return line;
}

/** Commands that remove what this run created, newest first (re-running needs them; uninstall is #204). */
export function cleanupCommands(done: Step[]): string[] {
  const out: string[] = [];
  for (const s of done) {
    if (s.kind !== "docker") continue;
    const [verb, sub] = s.args;
    const last = s.args[s.args.length - 1];
    if (verb === "network" && sub === "create") out.push(`docker network rm ${last}`);
    else if (verb === "volume" && sub === "create") out.push(`docker volume rm ${last}`);
    else if (verb === "run" && sub === "-d")
      out.push(`docker rm -f ${s.args[s.args.indexOf("--name") + 1]}`);
  }
  return out.reverse();
}

/** One health poll: done, still starting, or a failure message (crash loop or unhealthy). */
async function healthPoll(docker: Docker, container: string): Promise<"healthy" | "wait" | string> {
  const r = await docker([
    "inspect",
    "-f",
    "{{.State.Status}} {{.RestartCount}} {{if .State.Health}}{{.State.Health.Status}}{{end}}",
    container,
  ]);
  const [state = "", restarts = "0", health = ""] = r.out.trim().split(/\s+/);
  if (health === "healthy") return "healthy";
  const crashed = state === "exited" || state === "dead" || Number(restarts) >= 2;
  if (!crashed && health !== "unhealthy") return "wait";
  const logs = await docker(["logs", "--tail", "20", container]);
  const tail = `${logs.out}${logs.err}`.trim();
  const why = crashed ? `keeps exiting (${state}, ${restarts} restarts)` : "is unhealthy";
  return `${container} ${why}${tail === "" ? "" : `; last log lines:\n${tail}`}\n(docker logs ${container})`;
}

/**
 * Step 5: run the plan, each step a spinner line; on failure print how to remove what was created (`fresh`: only
 * for a new install; a reconcile of a working one is completed by running it again).
 */
export async function apply(
  docker: Docker,
  ui: Ui,
  steps: Step[],
  opts: InstallOpts,
  fresh = true,
): Promise<void> {
  const pollMs = opts.pollMs ?? 2000;
  const polls = opts.polls ?? 300;
  const done: Step[] = [];
  try {
    for (const s of steps) {
      await ui.spin(s.label, async () => {
        if (s.kind === "docker") {
          const r = await docker(s.args, s.input === undefined ? undefined : { input: s.input });
          if (r.code !== 0) {
            throw new SetupError(`${s.label}: ${redacted(r.err, s.input) || `exit ${r.code}`}`);
          }
          return;
        }
        for (let i = 0; i < polls; i++) {
          const h = await healthPoll(docker, s.container);
          if (h === "healthy") return;
          if (h !== "wait") throw new SetupError(h);
          await sleep(pollMs);
        }
        throw new SetupError(
          `timed out waiting for ${s.container}: see docker logs ${s.container}`,
        );
      });
      done.push(s);
    }
  } catch (e) {
    const cmds = cleanupCommands(done);
    // a failed docker run may still leave its container behind
    const failed = steps[done.length];
    if (failed?.kind === "docker" && failed.args[0] === "run" && failed.args[1] === "-d") {
      cmds.unshift(...cleanupCommands([failed]));
    }
    if (!fresh) {
      ui.warn("Nothing was rolled back. Fix the cause and run ket-setup --bill again to finish.");
    } else if (cmds.length > 0) {
      ui.warn(
        "Nothing was rolled back. To remove this partial install before running ket-setup again:",
      );
      for (const c of cmds) ui.say(`  ${c}`);
    }
    throw e;
  }
}

export function printPlan(ui: Ui, steps: Step[]): void {
  for (const s of steps) {
    if (s.kind === "docker") {
      ui.say(
        `${commandLine(s.args)}${s.input === undefined ? "" : "   # stdin: secret, not shown"}`,
      );
    } else {
      ui.say(
        `# wait until ${s.container} is healthy (docker inspect -f '{{.State.Health.Status}}')`,
      );
    }
  }
}

/** Accept every default; a prompt without one is an error (install --yes). */
export function defaultsUi(ui: Ui): Ui {
  const none = (m: string): never => {
    throw new SetupError(`--yes: "${m}" has no default; run without --yes`, 2);
  };
  return {
    ...ui,
    select: async (m, choices, def) => {
      const c = choices.find((x) => x.value === def) ?? choices[0];
      ui.info(`${m}: ${c.label}`);
      return c.value;
    },
    confirm: async (m, def) => {
      // the owner account needs an email and password: --yes skips it
      const v = m.startsWith("Create the first owner") ? false : def;
      ui.info(`${m} ${v ? "yes" : "no"}`);
      return v;
    },
    text: async (m, o) => {
      const v = o?.def ?? "";
      const error = o?.validate ? o.validate(v) : null;
      if (error !== null) none(m);
      ui.info(`${m}: ${v}`);
      return v;
    },
    password: async (m) => none(m),
  };
}

export async function install(docker: Docker, ui: Ui, opts: InstallOpts): Promise<number> {
  ui.say(`ket-setup ${opts.setupVersion}${opts.dryRun ? " (dry run: nothing is changed)" : ""}`);
  let memBytes = 0;
  if (opts.dryRun) {
    ui.info("would check: docker version, docker manifest inspect, docker pull");
  } else {
    const info = await ui.spin("Checking Docker", () => checkDocker(docker));
    const gib = (info.memBytes / 1024 ** 3).toFixed(1);
    ui.info(
      `Docker ${info.server} (client ${info.client}) · ${info.os} · ${info.arch} · ${info.cpus} CPUs · ${gib} GiB`,
    );
    memBytes = info.memBytes;
    await checkImage(docker, ui, opts.image);
    await pull(docker, ui, opts.image);
  }
  const q = opts.yes ? defaultsUi(ui) : ui;
  const ctx: AskCtx = {
    ui: q,
    image: opts.image,
    name: opts.name,
    expert: opts.expert,
    memBytes,
    check: opts.dryRun ? async () => null : realChecks(docker, opts.image),
    mapCount: opts.dryRun ? async () => null : realMapCount(docker, opts.image),
  };
  const a = await ask(ctx);
  const steps = planInstall(a, opts.setupVersion);
  ui.say("");
  for (const l of summary(a)) ui.say(`  ${l}`);
  ui.say("");
  if (opts.dryRun) {
    printPlan(ui, steps);
    return 0;
  }
  if (!opts.yes && !(await ui.confirm("Create?", true))) {
    ui.info("Nothing was created.");
    return 1;
  }
  await preflight(docker, a, steps);
  await apply(docker, ui, steps, opts);
  const n = names(a.name);
  if (a.admin) {
    const admin = a.admin;
    await ui.spin(`Owner account ${admin.email}`, async () => {
      const r = await docker(
        ["exec", "-i", n.ket, "/opt/ket/bin/ket-entry", "admin", "create", admin.email],
        {
          input: `${admin.password}\n`,
        },
      );
      if (r.code !== 0) throw new SetupError(`ket admin create failed: ${(r.out + r.err).trim()}`);
    });
  }
  ui.ok(`Ket is up: ${a.publicUrl}`);
  ui.say(`  logs:    docker logs -f ${n.ket}`);
  ui.say(`  doctor:  docker exec ${n.ket} /opt/ket/bin/ket-entry doctor`);
  if (!a.admin)
    ui.say(
      `  owner:   docker exec -it ${n.ket} /opt/ket/bin/ket-entry admin create you@example.com`,
    );
  ui.say(`  secrets: in the Docker volume ${n.secrets} (never on the host)`);
  await offerBill(q, a, opts);
  return 0;
}

/** Step 6: `Write bill.toml to <cwd>? (Y/n)`; an existing bill is overwritten only on an explicit yes. */
export async function offerBill(ui: Ui, a: Answers, opts: InstallOpts): Promise<void> {
  const io = opts.io ?? nodeIo;
  const cwd = opts.cwd ?? process.cwd();
  const path = join(cwd, "bill.toml");
  const exists = io.exists(path);
  const ok = exists
    ? await ui.confirm(`${path} exists: overwrite it with this install's bill?`, false)
    : await ui.confirm(`Write bill.toml to ${cwd}?`, true);
  if (!ok) return;
  io.write(path, toBill(a, opts.setupVersion, new Date().toISOString().slice(0, 10)));
  ui.ok(`Wrote ${path} (no secrets; ket-setup --bill ${path} re-creates this install)`);
}
