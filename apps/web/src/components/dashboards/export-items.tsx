// Export items of a dashboard's or view's ⋯ menu (15 §6.10): `dashboards.export` runs in the background, a toast
// follows it (`exports.get_adhoc`) and offers the file when it is written; it is also listed on the exports page.
import { FileImage, FileSpreadsheet } from "lucide-react";
import { MenuItem } from "@/components/ui/menu";
import { toastManager } from "@/components/ui/toast";
import { type Api, useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";

type Format = "xlsx" | "svg";
interface Queued {
  export_id: string;
  name: string;
}
interface Adhoc {
  status: "pending" | "running" | "succeeded" | "failed" | "cancelled";
  error?: string | null;
}

const POLL_MS = 1500;
// shortcut: the toast stops following after 10 minutes; the file still lands on the exports page
const MAX_POLLS = 400;

/** Waits for export `id` to be written and returns its download link. */
export async function exportLink(
  api: Api,
  envId: string,
  id: string,
  wait = (ms: number) => new Promise((r) => setTimeout(r, ms)),
): Promise<string> {
  for (let i = 0; i < MAX_POLLS; i++) {
    const x = await api.op<Adhoc>("exports.get_adhoc", { env_id: envId, id });
    if (x.status === "succeeded") {
      const d = await api.op<{ url?: string }>("exports.download", { env_id: envId, id });
      if (d.url) return d.url;
    }
    if (x.status === "failed" || x.status === "cancelled")
      throw new Error(x.error ?? t("dash_export.failed"));
    await wait(POLL_MS);
  }
  throw new Error(t("dash_export.slow"));
}

/** Starts an export of dashboard or view `id` and follows it in a toast. */
export async function startExport(
  api: Api,
  input: { envId: string; id: string; format: Format; variables?: Record<string, unknown> },
) {
  const toast = toastManager.add({ type: "loading", title: t("dash_export.running"), timeout: 0 });
  try {
    const q = await api.op<Queued>("dashboards.export", {
      env_id: input.envId,
      id: input.id,
      format: input.format,
      ...(input.variables ? { variables: input.variables } : {}),
    });
    const url = await exportLink(api, input.envId, q.export_id);
    toastManager.update(toast, {
      type: "success",
      title: t("dash_export.ready"),
      description: q.name,
      timeout: 15_000,
      actionProps: {
        children: t("exports.download"),
        onClick: () => {
          toastManager.close(toast);
          globalThis.location.assign(url);
        },
      },
    });
  } catch (e) {
    toastManager.update(toast, {
      type: "error",
      title: t("error.title"),
      description: errorMessage(e),
      timeout: 8000,
    });
  }
}

/** "Export XLSX" and "Export image" for a dashboard (`dsh_` id) or a view (its key). */
export function ExportItems({
  envId,
  id,
  variables,
}: {
  envId: string;
  id: string;
  variables?: Record<string, unknown>;
}) {
  const api = useApi();
  const run = (format: Format) => void startExport(api, { envId, id, format, variables });
  return (
    <>
      <MenuItem onClick={() => run("xlsx")}>
        <FileSpreadsheet aria-hidden />
        {t("dash_export.xlsx")}
      </MenuItem>
      <MenuItem onClick={() => run("svg")}>
        <FileImage aria-hidden />
        {t("dash_export.image")}
      </MenuItem>
    </>
  );
}
