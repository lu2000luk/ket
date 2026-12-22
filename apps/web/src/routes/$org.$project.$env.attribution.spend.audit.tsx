// Ad spend UTM audit (22 §10.6, #544): typed issues of the range with their samples and fixes, filtered by issue
// chips, and the two-list map picker (a spend campaign and a utm_campaign value make a map).
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { ListChecks } from "lucide-react";
import { type ReactNode, useState } from "react";
import { DataTable } from "@/components/charts/chart-frame";
import { Choice } from "@/components/data/parts";
import {
  count,
  money,
  platformName,
  SPEND_RANGES,
  spendTabs,
} from "@/components/marketing/ad-spend";
import {
  type Fix,
  FixRow,
  SafeBatch,
  tn,
  useApplyFix,
} from "@/components/marketing/ad-spend-fixes";
import { label, useScope } from "@/components/marketing/shared";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { useSave } from "@/components/settings/kit";
import { EmptyState, ListSkeleton, NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { cn } from "@/lib/utils";

const TYPES = [
  "not_linked",
  "name_collision",
  "missing_source",
  "unknown_source",
  "source_mismatch",
  "untagged_spend",
] as const;
type IssueType = (typeof TYPES)[number];

interface Search {
  range?: (typeof SPEND_RANGES)[number];
  issue?: IssueType;
}

export const Route = createFileRoute("/$org/$project/$env/attribution/spend/audit")({
  head: () => ({ meta: [{ title: `${t("as.audit")} · Ket` }] }),
  validateSearch: (s: Record<string, unknown>): Search => ({
    range: SPEND_RANGES.includes(s.range as never) ? (s.range as Search["range"]) : undefined,
    issue: TYPES.includes(s.issue as never) ? (s.issue as IssueType) : undefined,
  }),
  component: AuditPage,
});

type Row = Record<string, unknown>;

interface Issue {
  type: IssueType;
  count: number;
  spend: number | null;
  sessions: number | null;
  samples: Row[];
  fixes: Fix[];
}

interface SpendCampaign {
  platform: string;
  campaign_id: string | null;
  campaign_name: string;
  spend: number;
  linked: boolean;
}

interface UtmCampaign {
  utm_campaign: string;
  sessions: number;
  sources: string[];
  matched: boolean;
  platform: string | null;
}

interface Audit {
  currency: string;
  issues: Issue[];
  counts: Record<IssueType, number>;
  spend_campaigns: SpendCampaign[];
  utm_campaigns: UtmCampaign[];
  coverage: number | null;
}

function AuditPage() {
  const { org, project, env } = useScope();
  const search = Route.useSearch();
  const navigate = useNavigate();
  const set = (patch: Partial<Search>) =>
    navigate({ to: ".", search: ((s: Search) => ({ ...s, ...patch })) as never, replace: true });
  const allowed = can(project, "ad_spend:read") && can(project, "insights:read");
  const write = can(project, "ad_spend:write");
  const days = Number.parseInt(search.range ?? "30d", 10);
  const q = useOpQuery<Audit>(
    "ad_spend.audit",
    { env_id: env.id, date_range: { from: `-${days}d`, timezone: project.timezone } },
    { enabled: allowed },
  );
  const applier = useApplyFix();
  if (!allowed) return <NoAccess />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const a = q.data;
  const total = a ? a.issues.reduce((n, i) => n + i.count, 0) : 0;
  const shown = a?.issues.filter((i) => !search.issue || i.type === search.issue) ?? [];
  return (
    <Page>
      <PageHeader
        loading={q.isPending}
        title={t("mk.ad_spend")}
        tabs={spendTabs(base)}
        description={
          a
            ? [
                tn("as.issues_n", total),
                a.coverage != null && t("as.mapped_pct", { n: Math.round(a.coverage * 100) }),
              ]
                .filter(Boolean)
                .join(" · ")
            : undefined
        }
        actions={
          a && (
            <SafeBatch fixes={a.issues.flatMap((i) => i.fixes)} write={write} applier={applier} />
          )
        }
      />
      <div className="flex flex-wrap items-end gap-2">
        <Choice
          label={t("mk.range")}
          size="sm"
          value={search.range ?? "30d"}
          onChange={(v) => set({ range: v as Search["range"] })}
          options={SPEND_RANGES.map((x) => ({ value: x, label: label("range", x) }))}
        />
      </div>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : !a ? (
        <ListSkeleton rows={6} />
      ) : (
        <>
          <fieldset className="flex min-w-0 flex-wrap gap-2" aria-label={t("as.issue_filter")}>
            {TYPES.map((type) => {
              const n = a.counts[type] ?? 0;
              const on = search.issue === type;
              return (
                <Button
                  key={type}
                  size="sm"
                  variant={on ? "secondary" : "outline"}
                  aria-pressed={on}
                  disabled={n === 0 && !on}
                  onClick={() => set({ issue: on ? undefined : type })}
                >
                  {t(`as.issue_${type}`)}
                  <span className="text-muted-foreground tabular-nums">{formatNumber(n)}</span>
                </Button>
              );
            })}
          </fieldset>
          {shown.length === 0 ? (
            <EmptyState icon={<ListChecks aria-hidden />} title={t("as.no_issues")} />
          ) : (
            shown.map((i) => (
              <IssuePanel
                key={i.type}
                issue={i}
                currency={a.currency}
                write={write}
                applier={applier}
              />
            ))
          )}
          <MapPicker audit={a} write={write} />
        </>
      )}
    </Page>
  );
}

/** The sample columns of each issue type. */
function sampleTable(
  i: Issue,
  currency: string,
): { columns: string[]; rows: string[][]; numeric: number[] } {
  const s = i.samples;
  const p = (v: unknown) => platformName(v as string | null);
  switch (i.type) {
    case "not_linked":
      return {
        columns: [t("mk.campaign"), t("mk.map_platform"), t("mk.kpi_spend")],
        rows: s.map((x) => [
          String(x.campaign_name || x.campaign_id),
          p(x.platform),
          money(x.spend as number, currency),
        ]),
        numeric: [2],
      };
    case "name_collision":
      return {
        columns: [t("as.col_name"), t("as.col_campaigns"), t("mk.kpi_spend")],
        rows: s.map((x) => [
          String(x.name),
          (x.campaigns as SpendCampaign[])
            .map((c) => `${c.campaign_name} · ${platformName(c.platform)}`)
            .join(", "),
          money(x.spend as number, currency),
        ]),
        numeric: [2],
      };
    case "missing_source":
      return {
        columns: [t("mk.map_utm_campaign"), t("as.col_platform_guess"), t("mk.sessions")],
        rows: s.map((x) => [String(x.utm_campaign), p(x.platform), count(x.sessions as number)]),
        numeric: [2],
      };
    case "unknown_source":
      return {
        columns: [t("mk.map_utm_source"), t("as.col_utm_campaigns"), t("mk.sessions")],
        rows: s.map((x) => [
          String(x.utm_source),
          ((x.utm_campaigns as string[]) ?? []).join(", ") || "—",
          count(x.sessions as number),
        ]),
        numeric: [2],
      };
    case "source_mismatch":
      return {
        columns: [
          t("mk.map_utm_source"),
          t("mk.map_utm_campaign"),
          t("mk.campaign"),
          t("mk.sessions"),
        ],
        rows: s.map((x) => [
          `${x.utm_source} · ${p(x.source_platform)}`,
          String(x.utm_campaign),
          `${x.campaign} · ${p(x.campaign_platform)}`,
          count(x.sessions as number),
        ]),
        numeric: [3],
      };
    default:
      return {
        columns: [t("mk.map_platform"), t("as.col_campaigns"), t("mk.kpi_spend")],
        rows: s.map((x) => [
          p(x.platform),
          count(x.campaigns as number),
          money(x.spend as number, currency),
        ]),
        numeric: [1, 2],
      };
  }
}

function IssuePanel({
  issue: i,
  currency,
  write,
  applier,
}: {
  issue: Issue;
  currency: string;
  write: boolean;
  applier: ReturnType<typeof useApplyFix>;
}) {
  const table = sampleTable(i, currency);
  const facts = [
    tn("as.issue_count", i.count),
    i.spend != null && money(i.spend, currency),
    i.sessions != null && t("as.sessions_n", { n: formatNumber(i.sessions) }),
  ]
    .filter(Boolean)
    .join(" · ");
  const hint = i.samples.some((x) => x.hint === "tracking_template");
  return (
    <Section title={t(`as.issue_${i.type}`)} description={facts}>
      <div className="flex flex-col gap-3">
        <DataTable
          caption={t(`as.issue_${i.type}`)}
          columns={table.columns}
          rows={table.rows}
          numeric={(c) => table.numeric.includes(c)}
        />
        {hint && (
          <p className="text-meta text-muted-foreground">{t("as.hint_tracking_template")}</p>
        )}
        {i.fixes.length > 0 && (
          <div className="flex flex-col gap-3">
            {i.fixes.map((f) => (
              <FixRow key={f.id} fix={f} write={write} applier={applier} />
            ))}
          </div>
        )}
      </div>
    </Section>
  );
}

/** Two lists side by side: pick a spend campaign and a utm_campaign value, then make a map of the pair. */
function MapPicker({ audit: a, write }: { audit: Audit; write: boolean }) {
  const { env } = useScope();
  const [campaign, setCampaign] = useState<SpendCampaign | null>(null);
  const [utm, setUtm] = useState<UtmCampaign | null>(null);
  const [filter, setFilter] = useState("");
  const create = useSave(
    "ad_campaign_maps.create",
    () => {
      setCampaign(null);
      setUtm(null);
    },
    t("mk.map_created"),
  );
  const f = filter.trim().toLowerCase();
  const camps = a.spend_campaigns.filter(
    (c) => !f || `${c.campaign_name} ${c.campaign_id ?? ""}`.toLowerCase().includes(f),
  );
  const utms = a.utm_campaigns.filter((u) => !f || u.utm_campaign.toLowerCase().includes(f));
  const key = (c: SpendCampaign) => `${c.platform}:${c.campaign_id ?? c.campaign_name}`;
  return (
    <Section
      title={t("as.picker")}
      actions={
        write && (
          <Button
            size="sm"
            disabled={!campaign || !utm || create.isPending}
            onClick={() =>
              campaign &&
              utm &&
              create.mutate({
                env_id: env.id,
                name: campaign.campaign_name || utm.utm_campaign,
                platform: campaign.platform,
                ...(campaign.campaign_id
                  ? { campaign_id: campaign.campaign_id }
                  : { campaign_pattern: campaign.campaign_name }),
                utm_campaign: utm.utm_campaign,
              })
            }
          >
            {t("mk.map_create")}
          </Button>
        )
      }
    >
      <Input
        aria-label={t("as.picker_filter")}
        placeholder={t("as.picker_filter")}
        value={filter}
        onChange={(e) => setFilter(e.target.value)}
        className="max-w-xs"
      />
      <div className="grid min-w-0 gap-3 md:grid-cols-2">
        <PickList
          title={t("as.picker_spend")}
          items={camps}
          itemKey={key}
          selected={campaign && key(campaign)}
          onSelect={setCampaign}
          render={(c) => (
            <>
              <span className="flex min-w-0 flex-col">
                <span className="truncate">{c.campaign_name || c.campaign_id}</span>
                <span className="truncate text-meta text-muted-foreground">
                  {[platformName(c.platform), !c.linked && t("as.not_linked")]
                    .filter(Boolean)
                    .join(" · ")}
                </span>
              </span>
              <span className="shrink-0 text-meta tabular-nums">{money(c.spend, a.currency)}</span>
            </>
          )}
        />
        <PickList
          title={t("as.picker_utm")}
          items={utms}
          itemKey={(u) => u.utm_campaign}
          selected={utm?.utm_campaign ?? null}
          onSelect={setUtm}
          render={(u) => (
            <>
              <span className="flex min-w-0 flex-col">
                <span className="truncate font-mono text-mono">{u.utm_campaign}</span>
                <span className="truncate text-meta text-muted-foreground">
                  {[u.sources.join(", "), !u.matched && t("as.unmatched")]
                    .filter(Boolean)
                    .join(" · ") || "—"}
                </span>
              </span>
              <span className="shrink-0 text-meta tabular-nums">
                {t("as.sessions_n", { n: formatNumber(u.sessions) })}
              </span>
            </>
          )}
        />
      </div>
    </Section>
  );
}

function PickList<T>({
  title,
  items,
  itemKey,
  selected,
  onSelect,
  render,
}: {
  title: string;
  items: T[];
  itemKey: (x: T) => string;
  selected: string | null;
  onSelect: (x: T) => void;
  render: (x: T) => ReactNode;
}) {
  return (
    <Panel className="flex min-w-0 flex-col">
      <h3 className="border-b px-3 py-2 font-medium text-meta text-muted-foreground">{title}</h3>
      {items.length === 0 ? (
        <p className="px-3 py-6 text-center text-meta text-muted-foreground">
          {t("as.picker_none")}
        </p>
      ) : (
        <ul className="max-h-80 overflow-y-auto p-1" aria-label={title}>
          {items.map((x) => {
            const k = itemKey(x);
            const on = k === selected;
            return (
              <li key={k}>
                <button
                  type="button"
                  aria-pressed={on}
                  onClick={() => onSelect(x)}
                  className={cn(
                    "flex h-12 w-full min-w-0 items-center justify-between gap-3 rounded-md px-2 text-left text-body outline-none hover:bg-muted focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset",
                    on && "bg-accent text-accent-foreground hover:bg-accent",
                  )}
                >
                  {render(x)}
                </button>
              </li>
            );
          })}
        </ul>
      )}
    </Panel>
  );
}
