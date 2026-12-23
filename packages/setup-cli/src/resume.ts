// An install of the asked-for name is already there (11 §12.5): a run that stopped half-way is continued from the bill
// it kept in the secrets volume, a complete one is checked and repaired, and the name can be freed or changed.
// Running ket-setup twice is therefore always safe.
import { fromBill } from "./bill.ts";
import type { Docker } from "./docker.ts";
import { createOwner, type Existing, fetchImage, type InstallOpts, offerBill } from "./install.ts";
import { billInstall, diff, gather, unfinishedRestore, uninstall } from "./manage.ts";
import { names } from "./model.ts";
import { planInstall } from "./plan.ts";
import { askOwner } from "./questions.ts";
import { OWNER_MARK, RESTORE_MARK, readSaved, SAVED_BILL } from "./saved.ts";
import { type Choice, SetupError, type Ui } from "./tui.ts";

const FREE: Existing = { next: "free", code: 0 };

export const existingInstall =
  (docker: Docker, ui: Ui, opts: InstallOpts) =>
  async (name: string, image: string): Promise<Existing> => {
    const found = await gather(docker, name, "", []);
    if (found.containers.size + found.networks.size + found.volumes.size === 0) return FREE;
    // its secrets volume is read through the image it runs: a full or offline host has no other
    const own = found.containers.get(names(name).ket)?.image ?? "";
    if (own === "") await fetchImage(docker, ui, image);
    const reader = own === "" ? image : own;
    const state = await gather(docker, name, reader, []);
    if (state.secretFiles.has(RESTORE_MARK)) throw unfinishedRestore(name);
    const bill = state.secretFiles.has(SAVED_BILL) ? await readSaved(docker, name, reader) : null;
    const rename: Choice = { value: "rename", label: "Install under another name" };
    const remove: Choice = {
      value: "remove",
      label: "Remove it and start over",
      hint: "deletes its containers and volumes",
    };
    const cancel: Choice = { value: "cancel", label: "Cancel" };

    if (bill === null) {
      const missing = `an install named ${name} exists and keeps no bill to continue from`;
      if (opts.yes)
        throw new SetupError(
          missing,
          1,
          `reconcile it with ket-setup --bill bill.toml, pick another --name, or remove it first: ket-setup uninstall --name ${name} --volumes`,
        );
      ui.warn(missing);
      return act(await ui.select("What now?", [rename, remove, cancel], "rename"));
    }

    const a = fromBill(bill);
    const d = diff(planInstall(a, opts.setupVersion), state);
    const down = d.keep.filter((c) => state.containers.get(c)?.state !== "running");
    const partial = d.create.length + down.length > 0;
    if (partial)
      ui.warn(
        `The install ${name} is not complete: ${[
          ...d.create.map((c) => `${c} missing`),
          ...down.map((c) => `${c} stopped`),
        ].join(", ")}.`,
      );
    else ui.info(`The install ${name} is already here and runs ${a.image}.`);
    if (image !== a.image)
      ui.info(`It keeps ${a.image}; ket-setup upgrade --name ${name} moves it to a newer one.`);
    if (opts.yes) return resume();
    const go: Choice = partial
      ? { value: "resume", label: "Continue it", hint: "keeps every earlier answer and secret" }
      : { value: "resume", label: "Check and repair it", hint: "changes only what differs" };
    return act(await ui.select("What now?", [go, rename, remove, cancel], "resume"));

    async function act(choice: string): Promise<Existing> {
      if (choice === "resume") return resume();
      if (choice === "rename") return { next: "rename", code: 0 };
      if (choice === "cancel") {
        ui.info("Nothing was changed.");
        return { next: "done", code: 1 };
      }
      const code = await uninstall(docker, ui, {
        name,
        volumes: true,
        images: false,
        yes: false,
        dryRun: false,
      });
      return code === 0 ? FREE : { next: "done", code };
    }

    async function resume(): Promise<Existing> {
      const code = await billInstall(docker, ui, {
        ...opts,
        name,
        bill: bill ?? "",
        resume: `ket-setup --name ${name}`,
      });
      // the questions after the containers were never reached: Ket was missing, or cut off in its first boot
      if (code === 0 && (state.secretFiles.has(OWNER_MARK) || d.create.includes(names(name).ket))) {
        await createOwner(docker, ui, a, opts.yes ? null : await askOwner(ui));
        if (!opts.yes) await offerBill(ui, a, opts);
      }
      return { next: "done", code };
    }
  };
