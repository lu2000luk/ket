// "Export to Grafana JSON" (26 §19.1): `dashboards.export_grafana` as a file or to paste into Grafana's import page.
// It asks which data sources the panels name, and, when the dashboard has insights, which plugin draws them.
import { Check, Copy, Download } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import { ChartSkeleton, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { CodeBlock } from "@/components/ui/code-block";
import { writeClipboard } from "@/components/ui/copy-value";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldLabel } from "@/components/ui/field";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { useOpQuery } from "@/lib/api";
import type { Dashboard } from "@/lib/dashboards";
import { downloadText } from "@/lib/data";
import { type MessageKey, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { cn, popIn } from "@/lib/utils";

interface Exported {
  dashboard: Record<string, unknown>;
  filename: string;
  notes: { tile_id: string; title: string; note: string }[];
}

/** `key`, or `key_one` for one. */
export const count = (key: string, n: number, vars: Record<string, string | number> = {}) =>
  t((n === 1 ? `${key}_one` : key) as MessageKey, { n, ...vars });

export function GrafanaExportDialog({
  dashboard,
  envId,
  onClose,
}: {
  /** the dashboard to export; null closes the dialog */
  dashboard: Pick<Dashboard, "id" | "project_id" | "tiles"> | null;
  envId: string;
  onClose: () => void;
}) {
  return (
    <Dialog open={!!dashboard} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-2xl">
        {dashboard && <ExportForm dashboard={dashboard} envId={envId} />}
      </DialogPopup>
    </Dialog>
  );
}

const INSIGHT_TILES = ["insight", "stat", "query", "view", "widget"];

function ExportForm({
  dashboard: d,
  envId,
}: {
  dashboard: Pick<Dashboard, "id" | "project_id" | "tiles">;
  envId: string;
}) {
  const [datasource, setDatasource] = useState("inputs");
  const [plugin, setPlugin] = useState("infinity");
  const [copied, setCopied] = useState(false);
  useEffect(() => {
    if (!copied) return;
    const id = setTimeout(() => setCopied(false), 1500);
    return () => clearTimeout(id);
  }, [copied]);
  const q = useOpQuery<Exported>(
    "dashboards.export_grafana",
    { project_id: d.project_id, id: d.id, env_id: envId, datasource, target_plugin: plugin },
    { staleTime: 0, placeholderData: (prev) => prev },
  );
  const text = q.data ? JSON.stringify(q.data.dashboard, null, 2) : "";
  const notes = q.data?.notes ?? [];
  const ready = !!q.data && !q.isPlaceholderData;
  return (
    <>
      <DialogHeader>
        <DialogTitle>{t("gjson.export_title")}</DialogTitle>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-4">
        <div className="flex flex-wrap gap-x-8 gap-y-3">
          <Switcher
            label={t("gjson.datasources")}
            value={datasource}
            onChange={setDatasource}
            options={[
              ["inputs", t("gjson.ds_inputs")],
              ["provisioned", t("gjson.ds_provisioned")],
            ]}
          />
          {d.tiles.some((x) => INSIGHT_TILES.includes(x.type)) && (
            <Switcher
              label={t("gjson.plugin")}
              value={plugin}
              onChange={setPlugin}
              options={[
                ["infinity", t("gjson.plugin_infinity")],
                ["ket", t("gjson.plugin_ket")],
              ]}
            />
          )}
        </div>
        <div className="h-72">
          {q.isError ? (
            <QueryError error={q.error} retry={() => void q.refetch()} className="m-0" />
          ) : q.data ? (
            <CodeBlock
              label={q.data.filename}
              text={text}
              copyButton={false}
              className={cn(
                "h-72 max-h-72 transition-opacity spring-gentle",
                q.isPlaceholderData && "opacity-50",
              )}
            />
          ) : (
            <ChartSkeleton height={280} />
          )}
        </div>
        {notes.length > 0 && (
          <Disclosure title={count("gjson.differs", notes.length)}>
            <ul className="flex max-h-40 flex-col gap-1.5 overflow-y-auto text-meta">
              {notes.map((n) => (
                <li key={`${n.tile_id}:${n.note}`}>
                  <span className="font-medium">{n.title}</span>{" "}
                  <span className="text-muted-foreground">{n.note}</span>
                </li>
              ))}
            </ul>
          </Disclosure>
        )}
      </DialogPanel>
      <DialogFooter>
        <Button
          variant="outline"
          disabled={!ready}
          onClick={() =>
            void writeClipboard(text).then(
              () => setCopied(true),
              () => toast.error(new Error(t("json.copy_failed"))),
            )
          }
        >
          {copied ? <Check aria-hidden className={popIn} /> : <Copy aria-hidden />}
          {t("gjson.copy")}
        </Button>
        <Button
          disabled={!ready}
          onClick={() => q.data && downloadText(q.data.filename, text, "application/json")}
        >
          <Download aria-hidden />
          {t("gjson.download")}
        </Button>
        <span role="status" className="sr-only">
          {copied ? t("copy.copied") : ""}
        </span>
      </DialogFooter>
    </>
  );
}

/** A labelled segmented control. */
export function Switcher({
  label,
  value,
  options,
  onChange,
}: {
  label: string;
  value: string;
  options: [string, ReactNode][];
  onChange: (v: string) => void;
}) {
  return (
    <Field>
      <FieldLabel render={<span />}>{label}</FieldLabel>
      <SegmentedControl aria-label={label} role="group">
        {options.map(([v, l]) => (
          <SegmentedControlItem
            key={v}
            type="button"
            aria-pressed={value === v}
            data-pressed={value === v ? "" : undefined}
            onClick={() => onChange(v)}
          >
            {l}
          </SegmentedControlItem>
        ))}
      </SegmentedControl>
    </Field>
  );
}
