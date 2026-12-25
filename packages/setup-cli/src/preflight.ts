// Host checks before anything is created (11 §12.3): the Docker engine and its OS and architecture, memory, disk,
// ports, the storage, and the network errors of a pull. Everything goes through the docker CLI, so the answers are
// those of the machine Docker runs on (Docker Desktop's VM, a remote DOCKER_HOST), not of the one ket-setup runs on.
import type { Docker } from "./docker.ts";
import type { Answers } from "./model.ts";
import { runName, type Step } from "./plan.ts";
import { SetupError } from "./tui.ts";

export interface DockerInfo {
  client: string;
  server: string;
  os: string;
  arch: string;
  cpus: number;
  memBytes: number;
  /** false: the kernel cannot limit a container's memory (Raspberry Pi OS without cgroup_enable=memory). */
  memoryLimit: boolean;
}

const GIB = 1024 ** 3;
const DOCS = "https://docs.docker.com/get-docker/";

/** The exact command per OS for what a person has to do on the host. */
export function hostFix(platform: string): {
  install: string;
  start: string;
  linuxEngine: string;
  memory: string;
  disk: string;
  who: (port: number) => string;
} {
  if (platform === "win32")
    return {
      install: `winget install -e --id Docker.DockerDesktop   (or ${DOCS})`,
      start: "docker desktop start   (or open Docker Desktop from the Start menu)",
      linuxEngine:
        '& "$Env:ProgramFiles\\Docker\\Docker\\DockerCli.exe" -SwitchLinuxEngine   (or Docker Desktop\'s tray menu > Switch to Linux containers)',
      memory:
        "raise memory= under [wsl2] in %UserProfile%\\.wslconfig, run wsl --shutdown, and start Docker Desktop again",
      disk: "raise the disk limit in Docker Desktop > Settings > Resources",
      who: (p) => `netstat -ano | findstr :${p}   (the last column is the process id)`,
    };
  if (platform === "darwin")
    return {
      install: `brew install --cask docker   (or ${DOCS})`,
      start: "open -a Docker",
      linuxEngine: "switch Docker to Linux containers",
      memory: "raise the memory limit in Docker Desktop > Settings > Resources",
      disk: "raise the disk limit in Docker Desktop > Settings > Resources",
      who: (p) => `lsof -nP -iTCP:${p} -sTCP:LISTEN`,
    };
  return {
    install: `curl -fsSL https://get.docker.com | sudo sh   (or ${DOCS})`,
    start: "sudo systemctl start docker",
    linuxEngine: "switch Docker to Linux containers",
    memory: "stop other services, add memory or swap",
    disk: "free space on the disk of /var/lib/docker, or move Docker's data-root to a larger one",
    who: (p) => `sudo ss -ltnp 'sport = :${p}'`,
  };
}

// --- network ----------------------------------------------------------------------------------------------------

/** What to do about an image that cannot be read or pulled, or null when the error is of another kind. */
export function registryFix(err: string, image: string): string | null {
  const e = err.toLowerCase();
  if (e.includes("no matching manifest"))
    return "this image has no build for this processor: choose another database (DuckDB runs inside Ket), or emulate with DOCKER_DEFAULT_PLATFORM=linux/amd64";
  if (e.includes("toomanyrequests") || e.includes("rate limit"))
    return "the registry limits anonymous pulls: run docker login with a free account, or wait an hour, then run ket-setup again";
  if (e.includes("x509") || e.includes("certificate"))
    return "the certificate was refused: check this host's clock (sudo timedatectl set-ntp true), and add your proxy's CA to Docker when one inspects TLS";
  if (e.includes("proxyconnect"))
    return "Docker's proxy does not answer: correct HTTP_PROXY and HTTPS_PROXY in the Docker daemon's settings (https://docs.docker.com/engine/daemon/proxy/)";
  if (
    /no such host|i\/o timeout|tls handshake|network is unreachable|connection refused|connection reset|server misbehaving|deadline exceeded|no route to host/.test(
      e,
    )
  )
    return `this host cannot reach the registry: check its network, DNS and proxy, then run ket-setup again. Offline: on another machine docker pull ${image} && docker save -o ket.tar ${image}, copy the file here and run docker load -i ket.tar`;
  return null;
}

// --- memory and disk --------------------------------------------------------------------------------------------

const gib = (bytes: number): string => (bytes / GIB).toFixed(1);

/** Too little memory stops the run before the image is pulled. `minGib` 0 turns it off. */
export function checkMemory(info: DockerInfo, minGib: number, platform: string): void {
  if (info.memBytes > 0 && info.memBytes < minGib * GIB)
    throw new SetupError(
      `Docker has ${gib(info.memBytes)} GiB of memory, Ket needs ${minGib} GiB`,
      1,
      `${hostFix(platform).memory}; --min-memory 0 goes on anyway`,
    );
}

/** After the questions: the chosen databases against Docker's memory (a warning: limits are not reservations). */
export function memoryWarning(a: Answers, memBytes: number): string | null {
  if (memBytes <= 0 || !a.analytics.managed) return null;
  const m = /^(\d+)([mg])$/.exec(a.analytics.memory);
  const ch = m === null ? 0 : Number(m[1]) / (m[2] === "m" ? 1024 : 1);
  // Doris: FE and BE JVMs with their defaults
  const need = 1 + (a.analytics.kind === "doris" ? 8 : ch);
  const have = memBytes / GIB;
  return need <= have
    ? null
    : `${a.analytics.kind === "doris" ? "Doris" : `ClickHouse (${a.analytics.memory})`} and Ket may use ${need.toFixed(1)} GiB, Docker has ${have.toFixed(1)} GiB: a lower limit or DuckDB is safer here.`;
}

const mountOf = (source: string): string[] => ["--mount", `type=bind,source=${source},target=/v`];

/** Free space where the data goes (Docker's disk, or the bind-mounted directory), read with `df` in a container. */
export async function checkDisk(
  docker: Docker,
  image: string,
  minGib: number,
  platform: string,
  bind = "",
): Promise<void> {
  if (minGib <= 0) return;
  const r = await docker([
    "run",
    "--rm",
    "--network",
    "none",
    ...(bind === "" ? [] : mountOf(bind)),
    "--entrypoint",
    "df",
    image,
    "-Pk",
    bind === "" ? "/" : "/v",
  ]);
  const cols = (r.out.trim().split("\n").pop() ?? "").trim().split(/\s+/);
  const free = Number(cols[3]) * 1024;
  // an unreadable answer is no reason to stop: a full disk still fails with its own message
  if (r.code !== 0 || cols.length < 6 || !Number.isFinite(free) || free >= minGib * GIB) return;
  throw new SetupError(
    `${gib(free)} GiB free ${bind === "" ? "on Docker's disk" : `in ${bind}`}, ket-setup wants ${minGib} GiB`,
    1,
    bind === ""
      ? `docker system df shows what Docker holds and docker system prune removes what is unused; ${hostFix(platform).disk}; --min-disk 0 goes on anyway`
      : "free space there or choose another directory; --min-disk 0 goes on anyway",
  );
}

// --- ports ------------------------------------------------------------------------------------------------------

export interface PortUse {
  /** "" = every interface. */
  host: string;
  port: number;
  container: string;
}

/** The host ports the plan publishes, for the containers in `only` (null: all). */
export function plannedPorts(steps: Step[], only: Set<string> | null = null): PortUse[] {
  const out: PortUse[] = [];
  for (const s of steps) {
    const run = s.kind === "docker" ? runName(s.args) : null;
    if (s.kind !== "docker" || run === null || (only !== null && !only.has(run))) continue;
    s.args.forEach((x, i) => {
      if (x !== "-p") return;
      const parts = s.args[i + 1].split(":");
      const host = parts.length === 3 ? parts[0] : "";
      out.push({ host, port: Number(parts[parts.length - 2]), container: run });
    });
  }
  return out;
}

const PORT_ERROR =
  /port is already allocated|address already in use|ports are not available|access permissions|privileged port|failed to bind/i;

/** What stands in the way of publishing a host port, as `[why, fix]`; null when it is free (or ours already). */
export async function portProblem(
  docker: Docker,
  image: string,
  install: string,
  p: { host: string; port: number },
  platform: string,
): Promise<[string, string] | null> {
  // publishing it for a moment asks exactly what the real container will ask, on whatever host Docker runs
  const r = await docker([
    "run",
    "--rm",
    "-p",
    `${p.host === "" ? "" : `${p.host}:`}${p.port}:1`,
    "--entrypoint",
    "true",
    image,
  ]);
  if (r.code === 0 || !PORT_ERROR.test(r.err)) return null;
  if (/privileged port/i.test(r.err))
    return [
      `port ${p.port} needs root, and this Docker is rootless`,
      "choose a port from 1024, or allow it: sudo setcap cap_net_bind_service=ep $(which rootlesskit) && systemctl --user restart docker",
    ];
  if (/access permissions/i.test(r.err))
    return [
      `Windows reserves port ${p.port}`,
      "choose another port: netsh interface ipv4 show excludedportrange protocol=tcp lists the reserved ones (net stop winnat && net start winnat as administrator frees some)",
    ];
  const ps = await docker([
    "ps",
    "--filter",
    `publish=${p.port}`,
    "--format",
    '{{.Names}}\t{{.Label "io.ket.install"}}',
  ]);
  const [holder = "", owner = ""] = (ps.out.trim().split("\n")[0] ?? "").split("\t");
  if (holder !== "" && owner === install) return null;
  return holder === ""
    ? [
        `port ${p.port} is in use by another program`,
        `find it with ${hostFix(platform).who(p.port)} and stop it, or choose another port`,
      ]
    : [
        `port ${p.port} is in use by the container ${holder}`,
        `docker stop ${holder}, or choose another port`,
      ];
}

/** Every port of the plan is free and used once, before anything is created. */
export async function checkPorts(
  docker: Docker,
  image: string,
  install: string,
  ports: PortUse[],
  platform: string,
): Promise<void> {
  const seen = new Map<number, string>();
  const problems: string[] = [];
  const fixes: string[] = [];
  for (const p of ports) {
    const other = seen.get(p.port);
    if (other !== undefined) {
      problems.push(
        `port ${p.port} is asked for twice (${other === p.container ? `both ports of ${other}` : `${other} and ${p.container}`})`,
      );
      fixes.push("give the public, admin and database ports different numbers");
      continue;
    }
    seen.set(p.port, p.container);
    const bad = await portProblem(docker, image, install, p, platform);
    if (bad === null) continue;
    problems.push(bad[0]);
    fixes.push(bad[1]);
  }
  if (problems.length > 0)
    throw new SetupError(
      problems.join("; "),
      1,
      `${[...new Set(fixes)].join("; ")} (bill.toml: public_port and admin_port of [ket]; publish_db_ports = false for the databases)`,
    );
}

// --- storage ----------------------------------------------------------------------------------------------------

/** An existing volume or a host directory: it exists, no other container writes to it, and Ket may. */
export async function checkStorage(docker: Docker, a: Answers): Promise<void> {
  const { kind, source } = a.storage;
  if (kind === "volume") return;
  if (kind === "existing" && (await docker(["volume", "inspect", source])).code !== 0)
    throw new SetupError(
      `the volume ${source} does not exist`,
      1,
      `create it (docker volume create ${source}), or choose one that docker volume ls shows ([storage] in bill.toml)`,
    );
  const ps = await docker([
    "ps",
    "--filter",
    `volume=${source}`,
    "--format",
    '{{.Names}}\t{{.Label "io.ket.install"}}',
  ]);
  for (const l of ps.out.split("\n")) {
    const [name = "", owner = ""] = l.trim().split("\t");
    if (name !== "" && owner !== a.name)
      throw new SetupError(
        `${source} is in use by the running container ${name}`,
        1,
        `two programs writing the same data damage it: docker stop ${name} first, or choose other storage`,
      );
  }
  if (kind !== "bind") return;
  const r = await docker([
    "run",
    "--rm",
    "--network",
    "none",
    ...mountOf(source),
    "--entrypoint",
    "sh",
    a.image,
    "-c",
    "touch /v/.ket-setup-probe && rm /v/.ket-setup-probe",
  ]);
  if (r.code === 0) return;
  const missing = /does not exist|no such file/i.test(r.err);
  throw new SetupError(
    missing ? `the directory ${source} does not exist` : `Ket's user may not write to ${source}`,
    1,
    missing
      ? `create it: mkdir -p ${source}`
      : `sudo chown -R "$(docker run --rm --entrypoint id ${a.image} -u)" ${source}`,
  );
}
