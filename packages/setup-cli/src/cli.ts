// ket-setup commands and flags (11 §12.2). Exit codes: 0 ok, 1 failed, 2 usage, 130 cancelled.
import { isAbsolute, join } from "node:path";
import { fromBill, setBillTag } from "./bill.ts";
import { type Docker, realDocker } from "./docker.ts";
import { type FileIo, type InstallOpts, install, nodeIo } from "./install.ts";
import { billInstall, status, uninstall, upgrade } from "./manage.ts";
import { IMAGE_REPO, VERSION, validName } from "./model.ts";
import { restore } from "./restore.ts";
import { SetupError, type Ui } from "./tui.ts";

export const USAGE = `ket-setup ${VERSION}: install Ket on this Docker host

usage:
  ket-setup [install] [flags]        ask every choice, then create the containers, network and volumes
  ket-setup --bill <file>            unattended install or upgrade from a bill.toml
  ket-setup upgrade [--version X]    move the install to another image tag
  ket-setup status                   containers, health, image tags, volumes, bill drift
  ket-setup uninstall [--volumes]    remove the install's containers and network (volumes only with --volumes)
  ket-setup restore [--from <url> | <file>] [--bill <file>]
                                     fresh install from a backup: the containers are created with Ket stopped,
                                     ket backup restore --mode empty runs through the image, then Ket starts

  status, upgrade and uninstall read ./bill.toml when it exists (or --bill <file>); bill.toml is never deleted.

flags:
  --name <install>    prefix of every container, volume and network (default: asked, ket)
  --version <tag>     image tag (default ${VERSION}); alone, prints the ket-setup version
  --image <repo>      image repository (default ${IMAGE_REPO}; env KET_SETUP_IMAGE)
  --dry-run           print the docker commands instead of running them
  --yes               accept every default without asking
  --expert            ask every KET_* setting
  --health-timeout <seconds>   how long each container may take to become healthy (default 600)
  --volumes           uninstall: also delete the volumes (asks to type the install name)
  --images            uninstall: also remove the pulled images
  --from <url>        restore: s3://, r2://, hf://buckets/… or file:// (or a file path as the argument)
  --accept-unauthenticated   restore: allow a backup whose header is not authenticated
  --skip-preverify    restore: no verify pass before writing a remote backup

  restore reads KET_BACKUP_ACCESS_KEY_ID, KET_BACKUP_SECRET_ACCESS_KEY and KET_BACKUP_PASSPHRASE from the
  environment, else asks; secrets never come from the bill.
  -h, --help          this text
`;

export interface Args {
  command: "install" | "upgrade" | "status" | "uninstall" | "restore" | "help" | "version";
  name?: string;
  tag?: string;
  image?: string;
  bill?: string;
  dryRun: boolean;
  yes: boolean;
  expert: boolean;
  healthTimeout?: number;
  volumes: boolean;
  images: boolean;
  /** restore: the source URL or file. */
  from?: string;
  acceptUnauthenticated: boolean;
  skipPreverify: boolean;
}

export function parseArgs(argv: string[]): Args | string {
  const a: Args = {
    command: "install",
    dryRun: false,
    yes: false,
    expert: false,
    volumes: false,
    images: false,
    acceptUnauthenticated: false,
    skipPreverify: false,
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
    else if (arg === "--accept-unauthenticated") a.acceptUnauthenticated = true;
    else if (arg === "--skip-preverify") a.skipPreverify = true;
    else if (arg === "--version") {
      const v = value(i);
      if (v === null) return { ...a, command: "version" };
      a.tag = v;
      i++;
    } else if (arg === "--name" || arg === "--image" || arg === "--bill" || arg === "--from") {
      const v = value(i);
      if (v === null) return `${arg} needs a value`;
      if (arg === "--name") a.name = v;
      else if (arg === "--image") a.image = v;
      else if (arg === "--from") {
        if (a.from !== undefined) return "one backup source";
        a.from = v;
      } else a.bill = v;
      i++;
    } else if (arg === "--health-timeout") {
      const n = Number(value(i));
      if (!Number.isInteger(n) || n < 10 || n > 86_400)
        return "--health-timeout takes seconds, 10 to 86400";
      a.healthTimeout = n;
      i++;
    } else if (arg.startsWith("-")) {
      return `unknown flag ${arg}`;
    } else if (
      i === 0 &&
      ["install", "upgrade", "status", "uninstall", "restore", "help"].includes(arg)
    ) {
      a.command = arg as Args["command"];
    } else if (a.command === "restore" && a.from === undefined) {
      a.from = arg;
    } else {
      return `unexpected argument ${arg}`;
    }
  }
  if (
    a.command !== "restore" &&
    (a.from !== undefined || a.acceptUnauthenticated || a.skipPreverify)
  )
    return "--from, --accept-unauthenticated and --skip-preverify belong to restore";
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
  deps?: { docker: Docker; cwd: string; io: FileIo },
): Promise<number> {
  const docker = deps?.docker ?? realDocker();
  const cwd = deps?.cwd ?? process.cwd();
  const io = deps?.io ?? nodeIo;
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
  const repo = args.image ?? env.KET_SETUP_IMAGE ?? IMAGE_REPO;
  const opts: InstallOpts = {
    image: `${repo}:${args.tag ?? VERSION}`,
    setupVersion: VERSION,
    name: args.name,
    dryRun: args.dryRun,
    yes: args.yes,
    expert: args.expert,
    ...(args.healthTimeout === undefined ? {} : { polls: Math.ceil(args.healthTimeout / 2) }),
    cwd,
    io,
  };
  const here = join(cwd, "bill.toml");
  const billPath =
    args.bill === undefined ? null : isAbsolute(args.bill) ? args.bill : join(cwd, args.bill);
  const readBill = (path: string): string => {
    if (!io.exists(path))
      throw new SetupError(
        `${path} does not exist`,
        2,
        "run ket-setup in the folder of your bill.toml, or pass its path with --bill",
      );
    return io.read(path);
  };
  try {
    if (args.command === "install" && billPath === null) return await install(docker, ui, opts);
    if (args.command === "install" && billPath !== null) {
      const text = readBill(billPath);
      // --version X with a bill: that tag for this run, the file is left as it is
      const bill = args.tag === undefined ? text : setBillTag(text, args.tag);
      return await billInstall(docker, ui, { ...opts, bill });
    }
    if (args.command === "restore") {
      const text = billPath === null ? undefined : readBill(billPath);
      return await restore(docker, ui, {
        ...opts,
        from: args.from,
        bill: text === undefined || args.tag === undefined ? text : setBillTag(text, args.tag),
        env,
        acceptUnauthenticated: args.acceptUnauthenticated,
        skipPreverify: args.skipPreverify,
      });
    }
    if (args.command === "upgrade") {
      return await upgrade(docker, ui, {
        ...opts,
        billPath: billPath ?? here,
        tag: args.tag,
      });
    }
    const path = billPath ?? (io.exists(here) ? here : null);
    const bill = path === null ? undefined : readBill(path);
    if (args.command === "status") {
      return await status(docker, ui, { name: args.name ?? "ket", bill, setupVersion: VERSION });
    }
    const name = args.name ?? (bill === undefined ? "ket" : fromBill(bill).name);
    return await uninstall(docker, ui, {
      name,
      volumes: args.volumes,
      images: args.images,
      yes: args.yes,
      dryRun: args.dryRun,
    });
  } catch (e) {
    if (e instanceof SetupError) {
      ui.fail(e.fix === "" ? e.message : `${e.message}\n  Fix: ${e.fix}`);
      return e.exit;
    }
    ui.fail(
      `unexpected error: ${e instanceof Error ? e.message : String(e)}\n  Fix: run it again with --dry-run to see each step; ket-setup status shows what exists`,
    );
    return 1;
  }
}
