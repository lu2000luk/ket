// What ket-setup keeps about an install inside its secrets volume, so a run that stopped half-way is continued from
// where it was without a file on the host: the bill (no secret is in it), and the mark of a restore that is not done.
// Ket reads only KET_* files of that volume.
import type { Docker } from "./docker.ts";
import { names } from "./model.ts";
import type { Step } from "./plan.ts";

export const SAVED_BILL = "bill.toml";
/** Present from the first volume of `ket-setup restore` until the data is verified: Ket must not start on it. */
export const RESTORE_MARK = ".ket-setup-restore";

const shell = (name: string, image: string, script: string): string[] => [
  "run",
  "--rm",
  "-i",
  "--network",
  "none",
  "--user",
  "0:0",
  "-v",
  `${names(name).secrets}:/s`,
  "--entrypoint",
  "sh",
  image,
  "-c",
  script,
];

/** Present from the kept bill of a guided install until the question of its first owner is answered for good. */
export const OWNER_MARK = ".ket-setup-owner";

/**
 * Writes the bill; `restored` also lifts the restore mark, `owner` sets the owner mark. Same directory rename: never a
 * half-written bill.
 */
export const saveBillStep = (
  name: string,
  image: string,
  text: string,
  mark: "restored" | "owner" | null = null,
): Step => ({
  kind: "docker",
  label: "Bill kept in the secrets volume",
  args: shell(
    name,
    image,
    `cat > /s/${SAVED_BILL}.new && mv /s/${SAVED_BILL}.new /s/${SAVED_BILL}${mark === "restored" ? ` && rm -f /s/${RESTORE_MARK}` : mark === "owner" ? ` && : > /s/${OWNER_MARK}` : ""}`,
  ),
  input: text,
  note: "this install's bill.toml, no secrets",
});

export const dropOwnerMark = (docker: Docker, name: string, image: string) =>
  docker(shell(name, image, `rm -f /s/${OWNER_MARK}`));

export const restoreMarkStep = (name: string, image: string, source: string): Step => ({
  kind: "docker",
  label: "Restore mark",
  args: shell(name, image, `cat > /s/${RESTORE_MARK}`),
  input: source,
  note: "the backup's address",
});

/** `steps` with `extra` right after the network and the volumes, before anything uses them. */
export function afterVolumes(steps: Step[], extra: Step[]): Step[] {
  const at = steps.findIndex(
    (s) => s.kind !== "docker" || !(s.args[1] === "create" && s.args[0] !== "container"),
  );
  return at < 0 ? [...steps, ...extra] : [...steps.slice(0, at), ...extra, ...steps.slice(at)];
}

/** The kept bill of an install by name, through the image its Ket container has (else `image`); null without one. */
export async function savedOf(docker: Docker, name: string, image: string): Promise<string | null> {
  const n = names(name);
  // `docker run -v` would create a missing volume
  if ((await docker(["volume", "inspect", n.secrets])).code !== 0) return null;
  const r = await docker(["container", "inspect", "-f", "{{.Config.Image}}", n.ket]);
  const own = r.code === 0 ? r.out.trim() : "";
  return readSaved(docker, name, own === "" ? image : own);
}

export async function readSaved(
  docker: Docker,
  name: string,
  image: string,
): Promise<string | null> {
  const r = await docker([
    "run",
    "--rm",
    "--network",
    "none",
    "--user",
    "0:0",
    "-v",
    `${names(name).secrets}:/s:ro`,
    "--entrypoint",
    "cat",
    image,
    `/s/${SAVED_BILL}`,
  ]);
  return r.code === 0 && r.out.includes("schema") ? r.out : null;
}

/** The same choices: everything but the dated first line. */
export const sameBill = (x: string, y: string): boolean =>
  x.slice(x.indexOf("\n") + 1).trim() === y.slice(y.indexOf("\n") + 1).trim();
