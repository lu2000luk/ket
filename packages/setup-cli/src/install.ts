// `ket-setup` (install): 11 §12.3 steps 1–5. Everything goes through the docker CLI; --dry-run prints the commands
// that would change something instead of running them.
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { toBill } from "./bill.ts";
import type { Docker } from "./docker.ts";
import {
  type Answers,
  MIN_DISK_GIB,
  MIN_DOCKER_MAJOR,
  MIN_MEMORY_GIB,
  names,
  validName,
} from "./model.ts";
import { commandLine, planInstall, planLines, runName, type Step } from "./plan.ts";
import {
  checkDisk,
  checkMemory,
  checkPorts,
  checkStorage,
  type DockerInfo,
  hostFix,
  memoryWarning,
  plannedPorts,
  portProblem,
  registryFix,
} from "./preflight.ts";
import { type AskCtx, ask, type ConnCheck, summary } from "./questions.ts";
import { afterVolumes, dropOwnerMark, saveBillStep } from "./saved.ts";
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
  /** health polls, 2 s apart, before giving up (--health-timeout). */
  polls?: number;
  /** Where bill.toml is offered (default: the working directory). */
  cwd?: string;
  io?: FileIo;
  /** process.platform of this host, for the commands of the fixes. */
  platform?: string;
  /** GiB, 0 = no check (--min-memory, --min-disk). */
  minMemory?: number;
  minDisk?: number;
  /** --rollback: remove what a failed run created, without asking. */
  rollback?: boolean;
  /** What to do about an install of that name that already exists (src/resume.ts). */
  existing?: (name: string, image: string) => Promise<Existing>;
  /** The command that continues this run, for the messages of a failure. */
  resume?: string;
  /** The step after which `resume` can continue (it keeps the bill); before it there is only starting over. */
  resumeAfter?: Step;
}

/** free: go on; rename: ask for another name; done: that install was handled, exit with `code`. */
export interface Existing {
  next: "free" | "rename" | "done";
  code: number;
}

export const platformOf = (opts: InstallOpts): string => opts.platform ?? process.platform;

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

const ARCHES = ["", "amd64", "x86_64", "arm64", "aarch64"];

/** Step 1: client present, daemon reachable, server ≥ 24, socket access, 64-bit Linux containers; never installs Docker. */
export async function checkDocker(
  docker: Docker,
  platform: string = process.platform,
): Promise<DockerInfo> {
  const fix = hostFix(platform);
  const v = await docker(["version", "--format", "{{json .}}"]);
  const text = `${v.out}\n${v.err}`;
  if (v.code === 127) {
    throw new SetupError(
      "docker is not installed or not on PATH",
      1,
      `install it: ${fix.install}, then open a new terminal and run ket-setup again`,
    );
  }
  if (/podman/i.test(text)) {
    throw new SetupError(
      "docker is Podman here: ket-setup needs Docker Engine",
      1,
      `install Docker: ${fix.install}, and remove the podman-docker package so docker means Docker`,
    );
  }
  if (/permission denied/i.test(text)) {
    throw new SetupError(
      "this user may not use the Docker socket",
      1,
      'add it to the docker group: sudo usermod -aG docker "$USER" && newgrp docker (or use rootless Docker: https://docs.docker.com/engine/security/rootless/)',
    );
  }
  const parsed = parseJson(v.out);
  const client = str(field(field(parsed, "Client"), "Version"));
  const server = str(field(field(parsed, "Server"), "Version"));
  const down = /cannot connect|error during connect|is the docker daemon running/i.test(text);
  if (client === "" && !down)
    throw new SetupError(
      `docker version failed: ${v.err.trim() || "no output"}`,
      1,
      "run docker version yourself; when it fails too, reinstall Docker: https://docs.docker.com/get-docker/",
    );
  if (server === "" || v.code !== 0) {
    throw new SetupError(
      "the Docker daemon does not answer: it is not running, or DOCKER_HOST points somewhere else",
      1,
      `start it: ${fix.start}, then run ket-setup again (docker context ls shows where the docker command points)`,
    );
  }
  if (major(server) < MIN_DOCKER_MAJOR) {
    throw new SetupError(
      `Docker Engine ${server} is too old: ket-setup needs ${MIN_DOCKER_MAJOR} or newer`,
      1,
      "update Docker: https://docs.docker.com/engine/install/",
    );
  }
  if (str(field(field(parsed, "Server"), "Os")) === "windows") {
    throw new SetupError(
      "Docker runs Windows containers, Ket is a Linux image",
      1,
      fix.linuxEngine,
    );
  }
  const i = await docker(["info", "--format", "{{json .}}"]);
  const info = parseJson(i.out);
  const arch = str(field(field(parsed, "Server"), "Arch")) || str(field(info, "Architecture"));
  if (!ARCHES.includes(arch)) {
    throw new SetupError(
      `Docker runs on ${arch}, Ket has images for amd64 and arm64`,
      1,
      "use a 64-bit x86 or ARM host (a Raspberry Pi 4 or 5 needs the 64-bit OS)",
    );
  }
  return {
    client,
    server,
    os: str(field(info, "OperatingSystem")) || "unknown OS",
    arch: str(field(info, "Architecture")) || "unknown arch",
    cpus: num(field(info, "NCPU")),
    memBytes: num(field(info, "MemTotal")),
    memoryLimit: field(info, "MemoryLimit") !== false,
  };
}

const hasImage = async (docker: Docker, image: string): Promise<boolean> =>
  (await docker(["image", "inspect", image])).code === 0;

/**
 * Step 2: the image is readable; a private image gets one `docker login ghcr.io` (token on stdin). False when the
 * registry does not have it or is out of reach but this host does (offline, or an image built here): nothing to pull.
 */
export async function checkImage(docker: Docker, ui: Ui, image: string): Promise<boolean> {
  const probe = () => docker(["manifest", "inspect", image]);
  let r = await ui.spin(`Checking ${image}`, () => probe());
  if (r.code === 0) return true;
  if (await hasImage(docker, image)) {
    ui.warn(`${image} is not readable at its registry: using the copy on this host`);
    return false;
  }
  if (!/unauthorized|denied|authentication required/i.test(r.err)) {
    throw new SetupError(
      `cannot read ${image}: ${r.err.trim() || "manifest inspect failed"}`,
      1,
      registryFix(r.err, image) ??
        `check the tag (--version) and the repository (--image): docker manifest inspect ${image}`,
    );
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
  if (login.code !== 0)
    throw new SetupError(
      `docker login ghcr.io failed: ${login.err.trim()}`,
      1,
      "create a token with the read:packages scope at https://github.com/settings/tokens and run ket-setup again",
    );
  ui.ok("Logged in to ghcr.io");
  r = await probe();
  if (r.code !== 0)
    throw new SetupError(
      `still cannot read ${image}: ${r.err.trim()}`,
      1,
      "the account needs read access to the package: ask its owner, or pass another repository with --image",
    );
  return true;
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
    if (r.code !== 0)
      throw new SetupError(
        `docker pull ${image} failed: ${r.err.trim()}`,
        1,
        registryFix(r.err, image) ?? stepFix(r.err),
      );
    update(`Pulled ${image}`);
  });
}

/** The docs site image of an enabled `[docs]` table (same ghcr auth as Ket's). */
export async function pullDocs(docker: Docker, ui: Ui, a: Answers): Promise<void> {
  if (!a.docs?.enabled) return;
  if (await checkImage(docker, ui, a.docs.image)) await pull(docker, ui, a.docs.image);
}

/** The pinned images of the databases, pulled before anything is created: a lost network leaves nothing behind. */
export async function pullDatabases(
  docker: Docker,
  ui: Ui,
  a: Answers,
  steps: Step[],
): Promise<void> {
  for (const s of steps) {
    if (s.kind !== "docker" || runName(s.args) === null) continue;
    const image = s.args[s.args.length - 1];
    if (image === a.image || image === a.docs?.image) continue;
    if (!(await hasImage(docker, image))) await pull(docker, ui, image);
  }
}

/** Step 1: the Docker host and what it is. */
export async function dockerHost(docker: Docker, ui: Ui, opts: InstallOpts): Promise<DockerInfo> {
  const info = await ui.spin("Checking Docker", () => checkDocker(docker, platformOf(opts)));
  ui.info(
    `Docker ${info.server} (client ${info.client}) · ${info.os} · ${info.arch} · ${info.cpus} CPUs · ${(info.memBytes / 1024 ** 3).toFixed(1)} GiB`,
  );
  if (!info.memoryLimit)
    ui.warn(
      "This kernel cannot limit container memory, so ClickHouse may take all of it. Raspberry Pi OS: add cgroup_enable=memory cgroup_memory=1 to cmdline.txt and reboot.",
    );
  return info;
}

/** Steps 2–3: the image on the host. */
export async function fetchImage(docker: Docker, ui: Ui, image: string): Promise<void> {
  if (await checkImage(docker, ui, image)) await pull(docker, ui, image);
}

/** Memory for another install, before its image is pulled. */
export const newMemory = (info: DockerInfo, opts: InstallOpts): void =>
  checkMemory(info, opts.minMemory ?? MIN_MEMORY_GIB, platformOf(opts));

/** Disk for another install, read through its image. */
export const newDisk = (docker: Docker, image: string, opts: InstallOpts): Promise<void> =>
  checkDisk(docker, image, opts.minDisk ?? MIN_DISK_GIB, platformOf(opts));

export const askName = (ui: Ui): Promise<string> =>
  ui.text("Install name (prefix of every container, volume and network)", {
    def: "ket",
    validate: validName,
  });

/** The answers against the host, before anything is created: storage, its disk, and the ports (`only`: of these). */
export async function checkAnswers(
  docker: Docker,
  a: Answers,
  steps: Step[],
  opts: InstallOpts,
  only: Set<string> | null = null,
): Promise<void> {
  const platform = platformOf(opts);
  await checkStorage(docker, a);
  if (a.storage.kind === "bind")
    await checkDisk(docker, a.image, opts.minDisk ?? MIN_DISK_GIB, platform, a.storage.source);
  await checkPorts(docker, a.image, a.name, plannedPorts(steps, only), platform);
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
  if (taken.length > 0) {
    throw new SetupError(
      `an install named ${a.name} already exists (${taken.join(", ")})`,
      1,
      `pick another --name, reconcile it with ket-setup --bill bill.toml, or remove it first: ket-setup uninstall --name ${a.name} (--volumes also deletes its data)`,
    );
  }
}

/** What to do about a docker step that failed, from the words Docker uses for the usual causes. */
export function stepFix(err: string): string {
  const e = err.toLowerCase();
  if (e.includes("port is already allocated") || e.includes("address already in use"))
    return "another program uses the port: stop it (ss -ltnp shows which), or choose another port in bill.toml and run ket-setup --bill bill.toml";
  if (e.includes("no space left"))
    return "free disk space (docker system df shows what Docker holds, docker system prune removes what is unused), then run ket-setup again";
  if (e.includes("access permissions") || e.includes("privileged port"))
    return "this host does not let Docker use the port: choose another one from 1024 (Windows: netsh interface ipv4 show excludedportrange protocol=tcp lists the reserved ones)";
  if (e.includes("pool overlaps"))
    return "the network's subnet is used by another one: set [analytics] subnet in bill.toml to a free /24 (docker network ls)";
  if (e.includes("address pools have been fully subnetted"))
    return "Docker has no subnet left: docker network prune removes the unused networks";
  if (e.includes("bind source path does not exist"))
    return "create the host directory of [storage] first (mkdir -p), then run ket-setup again";
  if (e.includes("permission denied"))
    return "the user or the folder lacks the right: check the owner of the bind mount, or use a Docker volume";
  if (e.includes("already in use by container") || e.includes("already exists"))
    return "an earlier run left it: ket-setup status shows it, ket-setup --bill bill.toml continues from there";
  if (e.includes("cannot allocate memory") || e.includes("out of memory"))
    return "the host is out of memory: stop other containers, or lower the memory limits in bill.toml";
  const registry = registryFix(err, "<image>");
  if (registry !== null) return registry;
  return "fix what Docker names above and run ket-setup again: finished steps are kept or rolled back";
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

/** Docker arguments that remove what this run created, newest first. */
export function cleanupArgs(done: Step[]): string[][] {
  const out: string[][] = [];
  for (const s of done) {
    if (s.kind !== "docker") continue;
    const [verb, sub] = s.args;
    const last = s.args[s.args.length - 1];
    if (verb === "network" && sub === "create") out.push(["network", "rm", last]);
    else if (verb === "volume" && sub === "create") out.push(["volume", "rm", last]);
    else if (verb === "run" && sub === "-d")
      out.push(["rm", "-f", s.args[s.args.indexOf("--name") + 1]]);
  }
  return out.reverse();
}

export const cleanupCommands = (done: Step[]): string[] => cleanupArgs(done).map(commandLine);

/**
 * A new install that did not finish: rolled back with --rollback or on a yes, else left to be continued, with the
 * commands of both ways out.
 */
export async function leftover(
  docker: Docker,
  ui: Ui,
  created: Step[],
  opts: InstallOpts,
): Promise<void> {
  const cmds = cleanupArgs(created);
  if (cmds.length === 0) return;
  const resume = resumeOf(created, opts);
  const back =
    opts.rollback === true ||
    (!opts.yes &&
      ui.tty &&
      (await ui.confirm(
        `Remove what this run created?${resume === undefined ? "" : " No keeps it, to continue later"}`,
        false,
      )));
  if (!back) {
    if (resume !== undefined) ui.info(`To continue from here: ${resume}`);
    ui.warn(
      "Nothing was rolled back. To remove this partial install before running ket-setup again:",
    );
    for (const c of cmds) ui.say(`  ${commandLine(c)}`);
    return;
  }
  for (const c of cmds) {
    const r = await docker(c);
    if (r.code === 0) ui.ok(commandLine(c));
    else ui.fail(`${commandLine(c)}: ${r.err.trim().split("\n")[0] ?? ""}`);
  }
  ui.info("Rolled back: this run left nothing behind but the pulled images.");
}

/** The command that continues after `done`: none before the bill it needs is kept. */
const resumeOf = (done: Step[], opts: InstallOpts): string | undefined =>
  opts.resumeAfter === undefined || done.includes(opts.resumeAfter) ? opts.resume : undefined;

/** What Ctrl-C prints while steps run (src/main.ts). */
export const interrupted = { hint: "" };

/** Why a container stopped, from its exit code: Docker's own signal for memory, SIGILL for an old processor. */
function exitFix(code: string, oom: string): string | null {
  if (oom === "true" || code === "137")
    return "it ran out of memory: raise [analytics] memory in bill.toml or Docker's memory, or choose DuckDB, then run ket-setup again";
  if (code === "132")
    return "this processor lacks instructions the program needs (ClickHouse: SSE 4.2, or ARMv8.2 on arm64): choose DuckDB, or run the database on another host";
  return null;
}

/** One health poll: done, still starting, or the failure (crash loop or unhealthy) with its fix. */
async function healthPoll(
  docker: Docker,
  container: string,
): Promise<{ state: "healthy" | "wait" | "failed"; why: string; fix: string }> {
  const r = await docker([
    "inspect",
    "-f",
    "{{.State.Status}} {{.RestartCount}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}} {{.State.ExitCode}} {{.State.OOMKilled}}",
    container,
  ]);
  const [state = "", restarts = "0", health = "", exit = "", oom = ""] = r.out.trim().split(/\s+/);
  if (health === "healthy") return { state: "healthy", why: "", fix: "" };
  const crashed = state === "exited" || state === "dead" || Number(restarts) >= 2;
  if (!crashed && health !== "unhealthy") return { state: "wait", why: "", fix: "" };
  const logs = await docker(["logs", "--tail", "20", container]);
  const tail = `${logs.out}${logs.err}`.trim();
  const why = crashed ? `keeps exiting (${state}, ${restarts} restarts)` : "is unhealthy";
  return {
    state: "failed",
    why: `${container} ${why}${tail === "" ? "" : `; last log lines:\n${tail}`}\n(docker logs ${container})`,
    fix:
      exitFix(exit, oom) ??
      `read why with docker logs --tail 100 ${container}, then run ket-setup again`,
  };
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
      interrupted.hint =
        opts.resume === undefined
          ? "Stopped half-way: run the same command again to finish."
          : `Stopped half-way. To ${resumeOf(done, opts) === undefined ? "remove it and start over" : "continue"}: ${opts.resume}`;
      await ui.spin(s.label, async () => {
        if (s.kind === "docker") {
          const r = await docker(s.args, s.input === undefined ? undefined : { input: s.input });
          if (r.code !== 0) {
            throw new SetupError(
              `${s.label}: ${redacted(r.err, s.input) || `exit ${r.code}`}`,
              1,
              stepFix(r.err),
            );
          }
          return;
        }
        for (let i = 0; i < polls; i++) {
          const h = await healthPoll(docker, s.container);
          if (h.state === "healthy") return;
          if (h.state === "failed") throw new SetupError(h.why, 1, h.fix);
          await sleep(pollMs);
        }
        throw new SetupError(
          `${s.container} did not become healthy in time`,
          1,
          `read why with docker logs --tail 100 ${s.container}; a slow host may only need more time: --health-timeout 1800`,
        );
      });
      done.push(s);
    }
  } catch (e) {
    // a failed docker run may still leave its container behind
    const failed = steps[done.length];
    const created =
      failed?.kind === "docker" && runName(failed.args) !== null ? [...done, failed] : done;
    if (!fresh) {
      ui.warn(
        `Nothing was rolled back. Fix the cause, then run ${opts.resume ?? "ket-setup --bill"} again to finish.`,
      );
    } else {
      await leftover(docker, ui, created, opts);
    }
    throw e;
  } finally {
    interrupted.hint = "";
  }
}

export function printPlan(ui: Ui, steps: Step[]): void {
  for (const l of planLines(steps)) ui.say(l);
}

/** Accept every default; a prompt without one is an error (install --yes). */
export function defaultsUi(ui: Ui): Ui {
  const none = (m: string): never => {
    throw new SetupError(
      `--yes: "${m}" has no default`,
      2,
      "run it without --yes, or set the value in bill.toml and pass --bill",
    );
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
  let info: DockerInfo | null = null;
  if (opts.dryRun) ui.info("would check: docker version, docker manifest inspect, docker pull");
  else info = await dockerHost(docker, ui, opts);
  const memBytes = info?.memBytes ?? 0;
  const q = opts.yes ? defaultsUi(ui) : ui;
  // the name first: an install that exists is continued or checked, not asked about all over again
  let name = opts.name;
  while (opts.existing && !opts.dryRun) {
    name ??= await askName(q);
    const found = await opts.existing(name, opts.image);
    if (found.next === "done") return found.code;
    if (found.next === "free") break;
    name = undefined;
  }
  // only now: an install that exists needs neither this image nor room for another one
  if (info !== null) {
    newMemory(info, opts);
    await fetchImage(docker, ui, opts.image);
    await newDisk(docker, opts.image, opts);
  }
  const ctx: AskCtx = {
    ui: q,
    image: opts.image,
    name,
    expert: opts.expert,
    memBytes,
    ...(opts.dryRun || opts.yes ? {} : { portProblem: portAsk(docker, opts) }),
    check: opts.dryRun ? async () => null : realChecks(docker, opts.image),
    mapCount: opts.dryRun ? async () => null : realMapCount(docker, opts.image),
  };
  const a = await ask(ctx);
  const steps = planInstall(a, opts.setupVersion);
  ui.say("");
  for (const l of summary(a)) ui.say(`  ${l}`);
  ui.say("");
  const bill = toBill(a, opts.setupVersion, today());
  const save = saveBillStep(a.name, a.image, bill, "owner");
  const all = afterVolumes(steps, [save]);
  if (opts.dryRun) {
    printPlan(ui, all);
    return 0;
  }
  const low = memoryWarning(a, memBytes);
  if (low !== null) ui.warn(low);
  if (!opts.yes && !(await ui.confirm("Create?", true))) {
    ui.info("Nothing was created.");
    return 1;
  }
  await preflight(docker, a, steps);
  await checkAnswers(docker, a, steps, opts);
  await pullDatabases(docker, ui, a, steps);
  await apply(docker, ui, all, {
    ...opts,
    resume: `ket-setup --name ${a.name}`,
    resumeAfter: save,
  });
  await createOwner(docker, ui, a, a.admin);
  finished(ui, a);
  await offerBill(q, a, opts);
  return 0;
}

export const today = (): string => new Date().toISOString().slice(0, 10);

/** The port check of the questions: why the port cannot be used, and what to do. */
export const portAsk =
  (docker: Docker, opts: InstallOpts) =>
  async (host: string, port: number): Promise<string | null> => {
    const p = await portProblem(docker, opts.image, "", { host, port }, platformOf(opts));
    return p === null ? null : `${p[0]}\n  Fix: ${p[1]}`;
  };

/** The first owner through the running Ket; without one, how to create it. Either way the question is closed. */
export async function createOwner(
  docker: Docker,
  ui: Ui,
  a: Answers,
  admin: Answers["admin"],
): Promise<void> {
  const n = names(a.name);
  if (admin) {
    await ui.spin(`Owner account ${admin.email}`, async () => {
      const r = await docker(
        // the first project (dev and prod environments), so the dashboard has somewhere to start
        [
          "exec",
          "-i",
          n.ket,
          "/opt/ket/bin/ket-entry",
          "admin",
          "create",
          admin.email,
          "--project",
          "app",
        ],
        {
          input: `${admin.password}\n`,
        },
      );
      if (r.code !== 0)
        throw new SetupError(
          `ket admin create failed: ${(r.out + r.err).trim()}`,
          1,
          `Ket itself runs. Create the account again: docker exec -it ${n.ket} /opt/ket/bin/ket-entry admin create you@example.com`,
        );
    });
  } else {
    ui.info(
      `To create an owner account: docker exec -it ${n.ket} /opt/ket/bin/ket-entry admin create you@example.com --project app`,
    );
  }
  await dropOwnerMark(docker, a.name, a.image);
}

function finished(ui: Ui, a: Answers): void {
  const n = names(a.name);
  ui.ok(`Ket is up: ${a.publicUrl}`);
  ui.say(`  logs:    docker logs -f ${n.ket}`);
  ui.say(`  doctor:  docker exec ${n.ket} /opt/ket/bin/ket-entry doctor`);
  ui.say(`  secrets: in the Docker volume ${n.secrets} (never on the host)`);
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
  try {
    io.write(path, toBill(a, opts.setupVersion, today()));
  } catch (e) {
    // the install is done and its bill is kept in the secrets volume: not a failure of the run
    ui.warn(
      `${path} could not be written (${e instanceof Error ? e.message : String(e)}): ket-setup bill --name ${a.name} prints it`,
    );
    return;
  }
  ui.ok(`Wrote ${path} (no secrets; ket-setup --bill ${path} re-creates this install)`);
}
