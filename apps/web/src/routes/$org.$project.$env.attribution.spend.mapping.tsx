// Ad spend mapping (22 §10.2, #423): manual campaign maps (rule 1, before utm_id, normalized names and the platform
// fallback), what a map matches, and suggestions for spend no touchpoint maps to.
import { createFileRoute } from "@tanstack/react-router";
import { Plus, Waypoints } from "lucide-react";
import { useState } from "react";
import { DataTable } from "@/components/charts/chart-frame";
import { type Column, DataGrid } from "@/components/data-grid";
import {
  type CampaignMap,
  money,
  platformName,
  spendCrumbs,
  spendTabs,
} from "@/components/marketing/ad-spend";
import { useScope } from "@/components/marketing/shared";
import { Page, PageHeader, Section } from "@/components/page";
import { ConfirmButton, type FieldSpec, SettingsForm, useSave } from "@/components/settings/kit";
import { EmptyState, ListSkeleton, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/attribution/spend/mapping")({
  head: () => ({ meta: [{ title: `${t("mk.spend_mapping")} · Ket` }] }),
  component: MappingPage,
});

const PLATFORMS = [
  "google_ads",
  "meta_ads",
  "linkedin_ads",
  "microsoft_ads",
  "tiktok_ads",
  "reddit_ads",
  "snapchat_ads",
  "pinterest_ads",
  "x_ads",
];

const SELECTORS = [
  "platform",
  "campaign_id",
  "campaign_pattern",
  "utm_source",
  "utm_medium",
  "utm_campaign",
  "utm_id",
] as const;

interface Suggestion {
  platform: string;
  campaign_id: string | null;
  campaign_name: string;
  spend: number;
  utm_campaign: string;
  sessions: number;
  score: number;
}

interface Preview {
  currency: string;
  spend: number;
  sessions: number;
  campaigns: {
    platform: string;
    campaign_id: string | null;
    campaign_name: string;
    spend: number;
  }[];
  touches: {
    utm_source: string;
    utm_medium: string;
    utm_campaign: string;
    utm_id: string | null;
    sessions: number;
  }[];
}

const fields = (): FieldSpec[] => [
  { name: "name", label: t("mk.map_name"), kind: "text", placeholder: "Brand search" },
  {
    name: "platform",
    label: t("mk.map_platform"),
    kind: "select",
    placeholder: t("mk.map_platform_pick"),
    options: PLATFORMS.map((p) => ({ value: p, label: platformName(p) })),
  },
  { name: "campaign_id", label: t("mk.map_campaign_id"), kind: "text", placeholder: "1234567890" },
  {
    name: "campaign_pattern",
    label: t("mk.map_campaign_pattern"),
    kind: "text",
    placeholder: "brand*",
    optional: true,
  },
  { name: "source", label: t("mk.map_source"), kind: "text", optional: true },
  { name: "utm_source", label: t("mk.map_utm_source"), kind: "text", placeholder: "google" },
  { name: "utm_medium", label: t("mk.map_utm_medium"), kind: "text", optional: true },
  { name: "utm_campaign", label: t("mk.map_utm_campaign"), kind: "text", placeholder: "brand_*" },
  { name: "utm_id", label: t("mk.map_utm_id"), kind: "text", optional: true },
];

/** "platform · id" and "utm_source · utm_campaign": a map's two selectors in one line each. */
const spendSide = (m: CampaignMap) =>
  [m.platform && platformName(m.platform), m.campaign_id, m.campaign_pattern, m.source_id]
    .filter(Boolean)
    .join(" · ") || "—";
const touchSide = (m: CampaignMap) =>
  [m.utm_source, m.utm_medium, m.utm_campaign, m.utm_id && `utm_id=${m.utm_id}`]
    .filter(Boolean)
    .join(" · ") || "—";

function MappingPage() {
  const { org, project, env } = useScope();
  const allowed = can(project, "ad_spend:read");
  const write = can(project, "ad_spend:write");
  const [creating, setCreating] = useState(false);
  const [open, setOpen] = useState<CampaignMap | null>(null);
  const q = useOpPages<{ maps: CampaignMap[]; next?: string | null }>(
    "ad_campaign_maps.list",
    { env_id: env.id, limit: 200 },
    { enabled: allowed },
  );
  const create = useSave("ad_campaign_maps.create", () => setCreating(false));
  if (!allowed) return <NoAccess />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const columns: Column<CampaignMap>[] = [
    {
      id: "name",
      header: t("mk.map_name"),
      title: (m) => m.name ?? m.id,
      cell: (m) => <span className="truncate font-medium">{m.name || m.id}</span>,
    },
    { id: "spend", header: t("mk.map_spend_side"), title: spendSide, cell: spendSide },
    { id: "touch", header: t("mk.map_touch_side"), title: touchSide, cell: touchSide },
    {
      id: "enabled",
      header: t("mk.status"),
      cell: (m) => (
        <StatusBadge
          status={m.enabled ? "active" : "paused"}
          label={m.enabled ? t("mk.map_on") : t("mk.map_off")}
        />
      ),
    },
  ];
  return (
    <Page>
      <PageHeader
        title={t("mk.ad_spend")}
        tabs={spendTabs(base)}
        breadcrumb={spendCrumbs(base)}
        actions={
          write && (
            <Button onClick={() => setCreating(true)}>
              <Plus aria-hidden />
              {t("mk.map_new")}
            </Button>
          )
        }
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-spend-maps"
          label={t("mk.spend_mapping")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.maps ?? [])}
          paging={q}
          rowKey={(m) => m.id}
          loading={q.isPending}
          onOpen={setOpen}
          empty={<EmptyState icon={<Waypoints aria-hidden />} title={t("mk.map_empty")} />}
        />
      )}
      <Suggestions write={write} />
      <Sheet open={creating} onOpenChange={setCreating}>
        <SheetPopup className="[--sheet-w:32rem]">
          <SheetHeader>
            <SheetTitle>{t("mk.map_new")}</SheetTitle>
          </SheetHeader>
          <SheetBody>
            <SettingsForm
              layout="plain"
              value={{}}
              pending={create.isPending}
              saveLabel={t("mk.map_create")}
              fields={fields()}
              onSave={(c) => create.mutate({ env_id: env.id, ...c })}
            />
          </SheetBody>
        </SheetPopup>
      </Sheet>
      <Sheet open={!!open} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup className="[--sheet-w:40rem]">
          {open && <MapSheet map={open} write={write} onDone={() => setOpen(null)} />}
        </SheetPopup>
      </Sheet>
    </Page>
  );
}

function MapSheet({
  map,
  write,
  onDone,
}: {
  map: CampaignMap;
  write: boolean;
  onDone: () => void;
}) {
  const { env, project } = useScope();
  const selectors = Object.fromEntries(
    SELECTORS.flatMap((k) => (map[k] ? [[k, map[k]]] : [])),
  ) as Record<string, string>;
  const preview = useOpQuery<Preview>(
    "ad_campaign_maps.preview",
    {
      env_id: env.id,
      ...selectors,
      date_range: { from: "-30d", timezone: project.timezone },
    },
    { enabled: can(project, "ad_spend:read") },
  );
  const update = useSave("ad_campaign_maps.update", onDone);
  const remove = useSave("ad_campaign_maps.delete", onDone, t("mk.map_deleted"));
  const p = preview.data;
  return (
    <>
      <SheetHeader>
        <SheetTitle>{map.name || map.id}</SheetTitle>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-6">
        {write && (
          <div className="flex flex-wrap gap-2">
            <Button
              size="sm"
              variant="outline"
              disabled={update.isPending}
              onClick={() => update.mutate({ env_id: env.id, id: map.id, enabled: !map.enabled })}
            >
              {map.enabled ? t("mk.map_pause") : t("mk.map_resume")}
            </Button>
            <ConfirmButton
              label={t("mk.map_delete")}
              title={t("mk.map_delete_title")}
              description={t("mk.map_delete_body")}
              pending={remove.isPending}
              onConfirm={() => remove.mutate({ env_id: env.id, id: map.id })}
            />
          </div>
        )}
        {preview.isError ? (
          <QueryError error={preview.error} retry={() => preview.refetch()} className="" />
        ) : !p ? (
          <ListSkeleton rows={4} />
        ) : (
          <>
            <Section
              title={t("mk.map_matched_spend")}
              description={t("mk.map_last_30d", { v: money(p.spend, p.currency) })}
            >
              <DataTable
                caption={t("mk.map_matched_spend")}
                columns={[t("mk.campaign"), t("mk.kpi_spend")]}
                rows={p.campaigns.map((c) => [
                  `${c.campaign_name || c.campaign_id || "—"} · ${platformName(c.platform)}`,
                  money(c.spend, p.currency),
                ])}
              />
            </Section>
            <Section
              title={t("mk.map_matched_touches")}
              description={t("mk.map_sessions", { n: formatNumber(p.sessions) })}
            >
              <DataTable
                caption={t("mk.map_matched_touches")}
                columns={[t("mk.map_utm_campaign"), t("mk.map_utm_source"), t("mk.sessions")]}
                numeric={(i) => i === 2}
                rows={p.touches.map((x) => [
                  x.utm_campaign || "—",
                  x.utm_source || "—",
                  formatNumber(x.sessions),
                ])}
              />
            </Section>
          </>
        )}
      </SheetBody>
    </>
  );
}

function Suggestions({ write }: { write: boolean }) {
  const { env, project } = useScope();
  const q = useOpQuery<{ currency: string; suggestions: Suggestion[] }>(
    "ad_campaign_maps.suggest",
    {
      env_id: env.id,
      date_range: { from: "-30d", timezone: project.timezone },
    },
  );
  const create = useSave("ad_campaign_maps.create", undefined, t("mk.map_created"));
  const columns: Column<Suggestion>[] = [
    {
      id: "campaign",
      header: t("mk.campaign"),
      title: (s) => s.campaign_name,
      cell: (s) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{s.campaign_name || s.campaign_id}</span>
          <span className="truncate text-meta text-muted-foreground">
            {platformName(s.platform)}
          </span>
        </span>
      ),
    },
    {
      id: "spend",
      header: t("mk.map_unattributed"),
      numeric: true,
      cell: (s) => money(s.spend, q.data?.currency ?? "USD"),
    },
    {
      id: "utm",
      header: t("mk.map_utm_campaign"),
      title: (s) => s.utm_campaign,
      cell: (s) => <span className="truncate font-mono text-mono">{s.utm_campaign}</span>,
    },
    {
      id: "sessions",
      header: t("mk.sessions"),
      numeric: true,
      cell: (s) => formatNumber(s.sessions),
    },
    {
      id: "score",
      header: t("mk.map_score"),
      numeric: true,
      cell: (s) => `${Math.round(s.score * 100)}%`,
    },
    ...(write
      ? ([
          {
            id: "create",
            header: <span className="sr-only">{t("mk.actions")}</span>,
            label: t("mk.actions"),
            sticky: true,
            hideable: false,
            cell: (s) => (
              <Button
                size="xs"
                variant="outline"
                disabled={create.isPending}
                onClick={() =>
                  create.mutate({
                    env_id: env.id,
                    name: s.campaign_name || s.utm_campaign,
                    platform: s.platform,
                    ...(s.campaign_id
                      ? { campaign_id: s.campaign_id }
                      : { campaign_pattern: s.campaign_name }),
                    utm_campaign: s.utm_campaign,
                  })
                }
              >
                {t("mk.map_create")}
              </Button>
            ),
          },
        ] as Column<Suggestion>[])
      : []),
  ];
  if (q.isError) return null;
  if (q.data && q.data.suggestions.length === 0) return null;
  return (
    <Section title={t("mk.map_suggestions")}>
      <DataGrid
        id="mk-spend-suggestions"
        label={t("mk.map_suggestions")}
        columns={columns}
        rows={q.data?.suggestions}
        rowKey={(s) => `${s.platform}:${s.campaign_id ?? s.campaign_name}:${s.utm_campaign}`}
        loading={q.isPending}
        controls={false}
      />
    </Section>
  );
}
