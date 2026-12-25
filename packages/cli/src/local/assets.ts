// Files the local runtime shares with the server (03 §15.2). The published package carries copies in assets/
// (scripts/assets.ts); in the workspace they are read from the repo, so `ket dev` always runs today's host build.
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { CliError } from "../errors.ts";

export const API_VERSION = "2026-11";
/** The host's compatibility date (Ket.Scripts.Runtime.Proc) and the default of built versions. */
export const COMPAT_DATE = "2026-11-01";

const pkg = fileURLToPath(new URL("../../", import.meta.url));
const repo = fileURLToPath(new URL("../../../../", import.meta.url));

/** asset name → its path in the repo */
export const ASSETS: Record<string, string> = {
  "host.js": `${repo}runtime/host/host.js`,
  "ket.capnp.eex": `${repo}runtime/capnp/ket.capnp.eex`,
  [`script-runtime-${API_VERSION}.js`]: `${repo}server/priv/runtime/script-runtime/${API_VERSION}.js`,
  "hooks.json": `${repo}packages/script-types/hooks.json`,
};

export function asset(name: string): string {
  // the repo copy first: in the workspace assets/ may be older than a fresh host build
  const inRepo = ASSETS[name];
  if (inRepo && existsSync(inRepo)) return inRepo;
  const shipped = `${pkg}assets/${name}`;
  if (existsSync(shipped)) return shipped;
  throw new CliError(
    `@ket/cli: asset ${name} is missing`,
    "reinstall @ket/cli; in the Ket repository run pnpm --filter @ket/cli build",
  );
}
