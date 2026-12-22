// `/events/warnings` (02 §5.3, §13): what ingestion warned about (ingest.list_warnings) on the house DataGrid:
// code, event, SDKs, count, first and last seen over the URL time range (top right), filterable by code, event and
// SDK; a row (or its sample button) opens the latest sample in a drawer.
import { createFileRoute } from "@tanstack/react-router";
import { FileJson } from "lucide-react";
import { useDeferredValue, useMemo, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { rangeBounds, TimeRangePicker, useRange } from "@/components/filter-bar";
import { Facts, Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Ago } from "@/components/time";
import { Button } from "@/components/ui/button";
import { CodeBlock } from "@/components/ui/code-block";
import { Input } from "@/components/ui/input";
import { JsonInspector, parseJsonish } from "@/components/ui/json-inspector";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { useOpQuery } from "@/lib/api";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/events/warnings")({
  component: Warnings,
});

interface Warning {
  code: string;
  event: string;
  count: number;
  libs: string[];
  first_seen: string;
  last_seen: string;
  sample: string;
}

function Warnings() {
  const { project, env } = Route.useRouteContext();
  const [range] = useRange("24h");
  const [event, setEvent] = useState("");
  const [lib, setLib] = useState("");
  const [code, setCode] = useState("");
  const [open, setOpen] = useState<Warning | null>(null);
  const from = useMemo(() => rangeBounds(range).from, [range]);
  const ev = useDeferredValue(event.trim());
  const lb = useDeferredValue(lib.trim());
  const cd = useDeferredValue(code.trim());
  const q = useOpQuery<{ warnings: Warning[] }>(
    "ingest.list_warnings",
    {
      env_id: env.id,
      from,
      limit: 1000,
      ...(ev ? { event: ev } : {}),
      ...(lb ? { lib: lb } : {}),
      ...(cd ? { code: cd.split(",").map((s) => s.trim()) } : {}),
    },
    { enabled: can(project, "events:read"), staleTime: 0 },
  );
  if (!can(project, "events:read")) return <NoAccess />;
  const narrowed = !!(ev || lb || cd);

  const columns: Column<Warning>[] = [
    {
      id: "code",
      header: t("warnings.code"),
      title: (w) => w.code,
      className: "w-auto max-w-64",
      cell: (w) => <StatusBadge tone="warning" label={w.code} />,
    },
    {
      id: "event",
      header: t("events.event"),
      title: (w) => w.event,
      className: "w-full max-w-0",
      cell: (w) => <span className="font-mono text-mono">{w.event || "—"}</span>,
    },
    { id: "count", header: t("user.count"), numeric: true, cell: (w) => formatNumber(w.count) },
    {
      id: "libs",
      header: t("warnings.lib"),
      title: (w) => w.libs.join(", "),
      cell: (w) => <span className="font-mono text-mono">{w.libs.join(", ") || "—"}</span>,
    },
    {
      id: "first_seen",
      header: t("users.first_seen"),
      defaultHidden: true,
      cell: (w) => <Ago iso={w.first_seen} />,
    },
    { id: "last_seen", header: t("users.last_seen"), cell: (w) => <Ago iso={w.last_seen} /> },
    {
      id: "sample",
      header: <span className="sr-only">{t("warnings.sample")}</span>,
      label: t("warnings.sample"),
      hideable: false,
      className: "w-px text-end",
      cell: (w) => (
        <Button
          size="icon-xs"
          variant="ghost"
          disabled={!w.sample}
          aria-haspopup="dialog"
          aria-label={t("warnings.sample_of", { code: w.code })}
          title={w.sample ? t("warnings.sample_of", { code: w.code }) : t("warnings.no_sample")}
          onClick={() => setOpen(w)}
        >
          <FileJson aria-hidden />
        </Button>
      ),
    },
  ];

  return (
    <Page>
      <PageHeader title={t("warnings.title")} actions={<TimeRangePicker fallback="24h" />} />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ingest-warnings"
          label={t("warnings.title")}
          columns={columns}
          rows={q.data?.warnings}
          rowKey={(w) => `${w.code}:${w.event}`}
          loading={q.isPending}
          onOpen={setOpen}
          canOpen={(w) => !!w.sample}
          toolbar={
            <>
              <Input
                size="sm"
                aria-label={t("warnings.code")}
                placeholder={t("warnings.code_placeholder")}
                className="max-w-48 font-mono"
                value={code}
                onChange={(e) => setCode(e.target.value)}
              />
              <Input
                size="sm"
                aria-label={t("events.event")}
                placeholder={t("events.event")}
                className="max-w-48 font-mono"
                value={event}
                onChange={(e) => setEvent(e.target.value)}
              />
              <Input
                size="sm"
                aria-label={t("warnings.lib")}
                placeholder={t("warnings.lib_placeholder")}
                className="max-w-40 font-mono"
                value={lib}
                onChange={(e) => setLib(e.target.value)}
              />
            </>
          }
          empty={
            <EmptyState
              variant={narrowed ? "no-results" : "first-run"}
              title={narrowed ? t("warnings.empty_filtered") : t("warnings.empty")}
              description={narrowed ? t("warnings.empty_filtered_body") : t("warnings.empty_body")}
            />
          }
        />
      )}
      <Sheet open={!!open} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup side="right" className="[--sheet-w:36rem]">
          {open && (
            <>
              <SheetHeader>
                <SheetTitle className="font-mono">{open.code}</SheetTitle>
                <SheetDescription>{t("warnings.sample_body")}</SheetDescription>
              </SheetHeader>
              <SheetBody className="flex flex-col gap-6">
                <Facts
                  items={[
                    [
                      t("events.event"),
                      <span key="e" className="font-mono text-mono">
                        {open.event || "—"}
                      </span>,
                    ],
                    [
                      t("user.count"),
                      <span key="c" className="tabular-nums">
                        {formatNumber(open.count)}
                      </span>,
                    ],
                    [t("warnings.lib"), open.libs.join(", ") || null],
                    [t("users.first_seen"), formatDateTime(open.first_seen)],
                    [t("users.last_seen"), formatDateTime(open.last_seen)],
                  ]}
                />
                {(() => {
                  const v = parseJsonish(open.sample);
                  return v !== null && typeof v === "object" ? (
                    <JsonInspector
                      value={v}
                      label={t("warnings.sample")}
                      expandDepth={2}
                      maxHeight="60vh"
                    />
                  ) : (
                    <CodeBlock
                      label={t("warnings.sample")}
                      text={open.sample ?? ""}
                      className="max-h-[60vh] whitespace-pre-wrap"
                    />
                  );
                })()}
              </SheetBody>
            </>
          )}
        </SheetPopup>
      </Sheet>
    </Page>
  );
}
