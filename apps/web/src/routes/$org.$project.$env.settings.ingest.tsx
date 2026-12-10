// `/settings/ingest` (08 §2.5, E): how the edge treats this environment's events (ingest.get_settings /
// ingest.update_settings, in three forms that each save their own fields) and the recent ingest warnings
// (ingest.list_warnings).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { sourceLabel, useImportSources } from "@/components/insights/vocab";
import {
  Ago,
  Facts,
  type FieldSpec,
  JsonView,
  Loaded,
  OpSettings,
  Section,
  SettingsPage,
} from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/ingest")({
  component: IngestSettings,
});

type Warning = Schemas["IngestListWarningsOutput"]["warnings"][number];

const GROUPS: {
  title: () => string;
  description?: () => string;
  /** `sources`: the env's event-import sources; the primary source shows only with one (or a saved value) */
  fields: (sources: string[]) => FieldSpec[];
}[] = [
  {
    title: () => t("settings.ingest_collection"),
    fields: (sources) => [
      {
        name: "store_ip",
        label: t("settings.store_ip"),
        kind: "select",
        options: [
          { value: "none", label: t("settings.ip_none") },
          { value: "truncated", label: t("settings.ip_truncated") },
          { value: "full", label: t("settings.ip_full") },
        ],
      },
      {
        name: "bot_policy",
        label: t("settings.bot_policy"),
        kind: "select",
        options: [
          { value: "tag", label: t("settings.bot_tag") },
          { value: "drop", label: t("settings.bot_drop") },
        ],
      },
      ...(sources.length > 0
        ? [
            {
              name: "primary_source",
              label: t("settings.primary_source"),
              kind: "select",
              options: [...new Set(["sdk", "all", ...sources])].map((s) => ({
                value: s,
                label: sourceLabel(s),
              })),
              help: t("settings.primary_source_help"),
            } satisfies FieldSpec,
          ]
        : []),
      {
        name: "strict_schema",
        label: t("settings.strict_schema"),
        kind: "bool",
        help: t("settings.strict_schema_help"),
      },
    ],
  },
  {
    title: () => t("settings.ingest_filtering"),
    description: () => t("settings.ingest_filtering_body"),
    fields: () => [
      {
        name: "blocked_events",
        label: t("settings.blocked_events"),
        kind: "lines",
        help: t("settings.lines_help"),
      },
      {
        name: "event_allowlist",
        label: t("settings.event_allowlist"),
        kind: "lines",
        help: t("settings.allowlist_help"),
      },
      {
        name: "property_allowlist",
        label: t("settings.property_allowlist"),
        kind: "lines",
        help: t("settings.allowlist_help"),
      },
    ],
  },
  {
    title: () => t("settings.ingest_advanced"),
    description: () => t("settings.ingest_advanced_body"),
    fields: () => [
      {
        name: "pii_props",
        label: t("settings.pii_props"),
        kind: "json",
        help: t("settings.pii_props_help"),
      },
      {
        name: "key_settings",
        label: t("settings.key_settings"),
        kind: "json",
        help: t("settings.key_settings_help"),
      },
    ],
  },
];

function IngestSettings() {
  const { org, project, env } = Route.useRouteContext();
  const sources = useImportSources(org, project, env);
  const q = useOpQuery<Schemas["IngestSettings"]>("ingest.get_settings", { env_id: env.id });
  const w = useOpQuery<Schemas["IngestListWarningsOutput"]>(
    "ingest.list_warnings",
    { env_id: env.id, limit: 100 },
    { staleTime: 0 },
  );
  const [open, setOpen] = useState<Warning | null>(null);
  const columns: Column<Warning>[] = [
    {
      id: "code",
      header: t("settings.code"),
      cell: (x) => <span className="font-mono font-normal text-mono">{x.code}</span>,
    },
    {
      id: "event",
      header: t("settings.event"),
      cell: (x) => <span className="font-mono text-mono">{x.event ?? "—"}</span>,
    },
    {
      id: "count",
      header: t("settings.count"),
      numeric: true,
      cell: (x) => formatNumber(x.count ?? 0),
    },
    { id: "seen", header: t("settings.last_seen"), cell: (x) => <Ago at={x.last_seen} /> },
    {
      id: "sample",
      header: t("settings.sample"),
      title: (x) => x.sample ?? undefined,
      className: "max-w-96",
      cell: (x) => <span className="font-mono text-mono">{x.sample ?? "—"}</span>,
    },
  ];
  return (
    <SettingsPage
      title={t("nav.ingest")}
      agentChange={{ type: "ingest", op: "ingest.update_settings" }}
    >
      <Section
        variant="bare"
        title={t("settings.ingest_warnings")}
        description={t("settings.last_24h")}
      >
        {w.isError && !w.data ? (
          <QueryError error={w.error} retry={() => w.refetch()} className="" />
        ) : (
          <DataGrid
            id="ingest-warnings"
            label={t("settings.ingest_warnings")}
            columns={columns}
            rows={w.data?.warnings}
            loading={w.isPending}
            rowKey={(x) => `${x.code}-${x.event}`}
            controls={false}
            onOpen={setOpen}
            empty={<EmptyState title={t("settings.no_warnings")} />}
          />
        )}
      </Section>
      {GROUPS.map((g) => (
        <Section key={g.title()} title={g.title()} description={g.description?.()}>
          <Loaded q={q}>
            {(s) => (
              <OpSettings
                value={s}
                update="ingest.update_settings"
                input={{ env_id: env.id }}
                canWrite={can(project, "events:write")}
                fields={g.fields(withSaved(sources, s.primary_source))}
              />
            )}
          </Loaded>
        </Section>
      ))}
      {open && <WarningSheet warning={open} onClose={() => setOpen(null)} />}
    </SettingsPage>
  );
}

/** One warning with its sample payload, formatted. */
function WarningSheet({ warning: w, onClose }: { warning: Warning; onClose: () => void }) {
  let sample: unknown = w.sample;
  try {
    sample = w.sample ? JSON.parse(w.sample) : null;
  } catch {
    // not JSON (a truncated sample): shown as text
  }
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" className="[--sheet-w:36rem]">
        <SheetHeader>
          <SheetTitle className="font-mono">{w.code}</SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-4">
          <Facts
            items={[
              [t("settings.event"), w.event, true],
              [t("settings.count"), formatNumber(w.count ?? 0)],
              [t("settings.last_seen"), <Ago key="seen" at={w.last_seen} />],
            ]}
          />
          {w.sample != null && <JsonView value={sample} label={t("settings.sample")} />}
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

/** The import sources plus a saved `import:<kind>` whose install is gone, so it stays visible and changeable. */
function withSaved(sources: string[], saved: string | null | undefined): string[] {
  return saved?.startsWith("import:") && !sources.includes(saved) ? [...sources, saved] : sources;
}
