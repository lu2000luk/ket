// ket-setup commands and flags (11 §12.2). Exit codes: 0 ok, 1 failed, 2 usage, 130 cancelled.
import { realDocker } from "./docker.ts";
import { install } from "./install.ts";
import { IMAGE_REPO, VERSION, validName } from "./model.ts";
import { SetupError, type Ui } from "./tui.ts";

export const USAGE = `ket-setup ${VERSION}: install Ket on this Docker host

usage:
  ket-setup [install] [flags]        ask every choice, then create the containers, network and volumes
  ket-setup --bill <file>            unattended install or upgrade from a bill.toml
  ket-setup upgrade [--version X]    move the install to another image tag
  ket-setup status                   containers, health, image tags, volumes, bill drift
  ket-setup uninstall [--volumes]    remove the install's containers and network (volumes only with --volumes)

flags:
  --name <install>    prefix of every container, volume and network (default: asked, ket)
  --version <tag>     image tag (default ${VERSION}); alone, prints the ket-setup version
  --image <repo>      image repository (default ${IMAGE_REPO}; env KET_SETUP_IMAGE)
  --dry-run           print the docker commands instead of running them
  --yes               accept every default without asking
  --expert            ask every KET_* setting
  -h, --help          this text
`;

export interface Args {
  command: "install" | "upgrade" | "status" | "uninstall" | "help" | "version";
  name?: string;
  tag?: string;
  image?: string;
  bill?: string;
  dryRun: boolean;
  yes: boolean;
  expert: boolean;
  volumes: boolean;
  images: boolean;
}

export function parseArgs(argv: string[]): Args | string {
  const a: Args = {
    command: "install",
    dryRun: false,
    yes: false,
    expert: false,
    volumes: false,
    images: false,
  };
  const value = (i: number): string | null => {
    const v = argv[i + 1];
    return v === undefined || v.startsWith("--") ? null : v;
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "-h" || arg === "--help") return { ...a, command: "help" };
    if (arg === "--dry-run") a.dryRun = true;
    else if (arg === "--yes" || arg === "-y") a.yes = true;
    else if (arg === "--expert") a.expert = true;
    else if (arg === "--volumes") a.volumes = true;
    else if (arg === "--images") a.images = true;
    else if (arg === "--version") {
      const v = value(i);
      if (v === null) return { ...a, command: "version" };
      a.tag = v;
      i++;
    } else if (arg === "--name" || arg === "--image" || arg === "--bill") {
      const v = value(i);
      if (v === null) return `${arg} needs a value`;
      if (arg === "--name") a.name = v;
      else if (arg === "--image") a.image = v;
      else a.bill = v;
      i++;
    } else if (arg.startsWith("-")) {
      return `unknown flag ${arg}`;
    } else if (i === 0 && ["install", "upgrade", "status", "uninstall", "help"].includes(arg)) {
      a.command = arg as Args["command"];
    } else {
      return `unexpected argument ${arg}`;
    }
  }
  if (a.name !== undefined && validName(a.name) !== null) return `--name: ${validName(a.name)}`;
  if (a.tag !== undefined && !/^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$/.test(a.tag))
    return "--version: not an image tag";
  if (a.image !== undefined && !/^[a-z0-9.:/_-]+$/.test(a.image))
    return "--image: not an image repository";
  return a;
}

export async function run(
  argv: string[],
  ui: Ui,
  env: Record<string, string | undefined>,
): Promise<number> {
  const args = parseArgs(argv);
  if (typeof args === "string") {
    ui.fail(args);
    ui.say("run ket-setup --help for usage");
    return 2;
  }
  if (args.command === "help") {
    ui.say(USAGE);
    return 0;
  }
  if (args.command === "version") {
    ui.say(VERSION);
    return 0;
  }
  if (args.command !== "install" || args.bill !== undefined) {
    // shortcut: bill.toml, upgrade, status and uninstall are roadmap #204; until then only the interactive install
    ui.fail(
      "this build of ket-setup only runs the interactive install (bill.toml, upgrade, status and uninstall come next)",
    );
    return 2;
  }
  const repo = args.image ?? env.KET_SETUP_IMAGE ?? IMAGE_REPO;
  const image = `${repo}:${args.tag ?? VERSION}`;
  try {
    return await install(realDocker(), ui, {
      image,
      setupVersion: VERSION,
      name: args.name,
      dryRun: args.dryRun,
      yes: args.yes,
      expert: args.expert,
    });
  } catch (e) {
    if (e instanceof SetupError) {
      ui.fail(e.message);
      return e.exit;
    }
    ui.fail(`unexpected error: ${e instanceof Error ? e.message : String(e)}`);
    return 1;
  }
}
