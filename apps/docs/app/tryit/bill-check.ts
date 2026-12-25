// The `bill.toml` validator of the bill page (30 §8.8): `ket-setup`'s own parser and plan
// (`packages/setup-cli`), so a message and the Docker commands are exactly what `ket-setup --bill <file> --dry-run`
// prints.
import { fromBill } from "../../../../packages/setup-cli/src/bill.ts";
import { IMAGE_REPO, VERSION } from "../../../../packages/setup-cli/src/model.ts";
import { billHeader, planInstall, planLines } from "../../../../packages/setup-cli/src/plan.ts";
import { afterVolumes, saveBillStep } from "../../../../packages/setup-cli/src/saved.ts";
import { SetupError } from "../../../../packages/setup-cli/src/tui.ts";

/** The page's bill names the image repository as a placeholder; the panel starts from ket-setup's default. */
export const startBill = (text: string) => text.replace("ghcr.io/<owner>/ket", IMAGE_REPO);

export type BillReport =
  | { ok: true; name: string; image: string; lines: string[] }
  | { ok: false; message: string; exit: number; line?: number; column?: number };

export function checkBill(text: string): BillReport {
  try {
    const a = fromBill(text);
    // as the dry run: no secret exists yet, so each is a placeholder that only goes on stdin
    for (const s of Object.values(a.secrets)) s.value = "<secret>";
    const steps = afterVolumes(planInstall(a, VERSION), [saveBillStep(a.name, a.image, text)]);
    return {
      ok: true,
      name: a.name,
      image: a.image,
      lines: [billHeader(a, VERSION, true), ...planLines(steps)],
    };
  } catch (e) {
    if (!(e instanceof SetupError)) throw e;
    const at = /line (\d+), column (\d+)/.exec(e.message);
    return {
      ok: false,
      message: e.text,
      exit: e.exit,
      ...(at ? { line: Number(at[1]), column: Number(at[2]) } : {}),
    };
  }
}
