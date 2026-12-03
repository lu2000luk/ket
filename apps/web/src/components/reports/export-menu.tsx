// Export menu of a report run (15 §6.8): `reports.export` writes the file from the run's frozen results within the
// call, then the browser downloads its signed link. Without `runId` the latest run with results is exported.
import { Download, FileArchive, FileImage, FileSpreadsheet } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { toastManager } from "@/components/ui/toast";
import { type Api, useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";

export type ReportExportFormat = "xlsx" | "csv" | "svg";

/** Exports a run and starts its download; a toast covers the wait and any error. */
export async function exportRun(
  api: Api,
  input: { envId: string; reportId: string; runId?: string; format: ReportExportFormat },
  go: (url: string) => void = (url) => globalThis.location.assign(url),
) {
  const toast = toastManager.add({ type: "loading", title: t("export.running"), timeout: 0 });
  try {
    const r = await api.op<{ url: string; name: string }>("reports.export", {
      env_id: input.envId,
      id: input.reportId,
      ...(input.runId ? { run_id: input.runId } : {}),
      format: input.format,
    });
    toastManager.close(toast);
    go(r.url);
  } catch (e) {
    toastManager.update(toast, {
      type: "error",
      title: t("error.title"),
      description: errorMessage(e),
      timeout: 8000,
    });
  }
}

export function ReportExportMenu({
  envId,
  reportId,
  runId,
}: {
  envId: string;
  reportId: string;
  runId?: string;
}) {
  const api = useApi();
  const run = (format: ReportExportFormat) =>
    void exportRun(api, { envId, reportId, runId, format });
  return (
    <Menu>
      <MenuTrigger
        render={
          <Button
            variant="outline"
            aria-label={runId ? t("reports.export") : t("reports.export_latest")}
          />
        }
      >
        <Download aria-hidden />
        {t("reports.export")}
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuItem onClick={() => run("xlsx")}>
          <FileSpreadsheet aria-hidden />
          {t("export.xlsx")}
        </MenuItem>
        <MenuItem onClick={() => run("csv")}>
          <FileArchive aria-hidden />
          {t("reports.export_csv")}
        </MenuItem>
        <MenuItem onClick={() => run("svg")}>
          <FileImage aria-hidden />
          {t("reports.export_image")}
        </MenuItem>
      </MenuPopup>
    </Menu>
  );
}
