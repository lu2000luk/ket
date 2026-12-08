// The ad spend insight builder (22 §10.3, #423; `/insights/new?kind=ad_spend`, a saved `ad_spend` insight): the
// group-by dimensions, the sources and the range on the left; the spend rows (ad_spend.query, the same shape
// insights.run returns for a saved one) as a table on the right. Save / Save as new / Delete go through
// insights.create / update / delete like every insight.
import { useNavigate } from "@tanstack/react-router";
import { Copy, Ellipsis, LayoutDashboard, RefreshCw, Save, Trash2 } from "lucide-react";
import { useEffect, useState } from "react";
import { DataTable } from "@/components/charts/chart-frame";
import { AddToDashboardDialog } from "@/components/dashboards/add-to-dashboard";
import { ConfirmDialog, SaveDialog } from "@/components/insights/dialogs";
import { ChoiceField } from "@/components/insights/fields";
import { Section } from "@/components/insights/options";
import { Page, PageHeader, Panel } from "@/components/page";
import { ChartSkeleton, EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Label } from "@/components/ui/label";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import type { SavedInsight } from "@/lib/insights/types";
import { can, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import { toast } from "@/lib/toast";

export const SPEND_DIMS = ["date", "platform", "source", "campaign", "ad_group", "ad"] as const;
const RANGES = ["7d", "30d", "90d"] as const;
const DAY_MS = 86_400_000;
const DEBOUNCE_MS = 300;
const MEASURES = ["spend", "clicks", "impressions", "platform_conversions"];

export interface SpendQuery {
  kind: "ad_spend";
  group_by?: string[];
  sources?: string[];
  range?: (typeof RANGES)[number];
  viz?: Record<string, unknown>;
}

type Row = Record<string, string | number | null>;

/** The new-insight builder's starting query (`?kind=ad_spend`). */
export const blankSpendQuery = (): SpendQuery => ({
  kind: "ad_spend",
  group_by: ["date", "platform"],
  range: "30d",
});

/** The table columns of spend rows: the group columns as the Op names them, then the measures. */
export function spendColumns(rows: Row[]) {
  const dims = Object.keys(rows[0] ?? {}).filter(
    (k) => !MEASURES.includes(k) && !k.endsWith("_micros") && !k.startsWith("platform_conv"),
  );
  return { dims, columns: [...dims, ...MEASURES] };
}

const isoDay = (ms: number) => new Date(ms).toISOString().slice(0, 10);

export function SpendInsightEditor({
  org,
  project,
  env,
  initial,
  saved,
}: {
  org: MeOrg;
  project: MeProject;
  env: MeEnv;
  initial: SpendQuery;
  saved?: SavedInsight;
}) {
  const navigate = useNavigate();
  const [q, setQ] = useState<SpendQuery>(initial);
  const [run, setRun] = useState<SpendQuery>(initial);
  const [dialog, setDialog] = useState<"save" | "save_as" | "delete" | null>(null);
  const [adding, setAdding] = useState(false);
  const canWrite = can(project, "insights:write");
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const set = (patch: Partial<SpendQuery>) => setQ((cur) => ({ ...cur, ...patch }));

  useEffect(() => {
    const h = setTimeout(() => setRun(q), DEBOUNCE_MS);
    return () => clearTimeout(h);
  }, [q]);

  const sources = useOpQuery<{ sources: { id: string; name: string; kind: string }[] }>(
    "ad_spend_sources.list",
    { env_id: env.id, limit: 100 },
  );
  // the window insights.run uses: the range back from today, today included
  const today = Math.floor(Date.now() / DAY_MS) * DAY_MS;
  const days = Number.parseInt(run.range ?? "30d", 10);
  const result = useOpQuery<{ rows: Row[] }>("ad_spend.query", {
    env_id: env.id,
    from: isoDay(today - days * DAY_MS),
    to: isoDay(today),
    group_by: run.group_by ?? [],
    ...(run.sources?.length ? { sources: run.sources } : {}),
  });

  const toggle = (key: "group_by" | "sources", v: string, on: boolean) => {
    const cur = q[key] ?? [];
    const next = on ? [...cur, v] : cur.filter((x) => x !== v);
    // keep the dimension order the Op uses so the stored query is stable
    set({ [key]: key === "group_by" ? SPEND_DIMS.filter((d) => next.includes(d)) : next });
  };
  const stored = (): SpendQuery => {
    const { sources: src, group_by, ...rest } = q;
    return {
      ...rest,
      ...(group_by?.length ? { group_by } : {}),
      ...(src?.length ? { sources: src } : {}),
    };
  };

  const create = useOpMutation<SavedInsight>("insights.create");
  const update = useOpMutation<SavedInsight>("insights.update", {
    onSuccess: () => toast.success(t("insights.saved")),
  });
  const del = useOpMutation("insights.delete", {
    onSuccess: () => {
      toast.success(t("insights.deleted"));
      void navigate({ to: `${base}/insights` });
    },
    onError: (e) => toast.error(e),
  });

  const title = saved?.name ?? t("ads.new_insight");
  const rows = result.data?.rows ?? [];
  const { dims, columns } = spendColumns(rows);
  const list = sources.data?.sources ?? [];

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("insights.title"), href: `${base}/insights` },
          { label: saved?.name ?? t("insights.new"), icon: saved?.icon, kind: "insight" },
        ]}
        title={title}
        description={saved?.description ?? undefined}
        meta={
          saved && (
            <time dateTime={saved.updated_at} title={formatDateTime(saved.updated_at)}>
              {t("dash.updated_ago", { ago: formatAgo(saved.updated_at) })}
            </time>
          )
        }
        actions={
          <>
            {saved && canWrite && (
              <Button variant="outline" size="sm" onClick={() => setAdding(true)}>
                <LayoutDashboard aria-hidden />
                {t("dash.add_to")}
              </Button>
            )}
            {canWrite && saved && (
              <Menu>
                <MenuTrigger
                  render={
                    <Button
                      variant="ghost"
                      size="icon-sm"
                      aria-label={t("insights.more_actions")}
                    />
                  }
                >
                  <Ellipsis aria-hidden />
                </MenuTrigger>
                <MenuPopup align="end">
                  <MenuItem onClick={() => setDialog("save_as")}>
                    <Copy aria-hidden />
                    {t("insights.save_as")}
                  </MenuItem>
                  <MenuSeparator />
                  <MenuItem variant="destructive" onClick={() => setDialog("delete")}>
                    <Trash2 aria-hidden />
                    {t("insights.delete")}
                  </MenuItem>
                </MenuPopup>
              </Menu>
            )}
            {canWrite && (
              <Button size="sm" onClick={() => setDialog("save")}>
                <Save aria-hidden />
                {t("common.save")}
              </Button>
            )}
          </>
        }
      />

      <div className="grid items-start gap-6 lg:grid-cols-[20rem_minmax(0,1fr)] xl:grid-cols-[22.5rem_minmax(0,1fr)]">
        <aside aria-label={t("insights.builder")} className="min-w-0 lg:sticky lg:top-0">
          <Panel className="flex flex-col">
            <Section title={t("ads.group_by")}>
              <div className="grid grid-cols-2 gap-2">
                {SPEND_DIMS.map((d) => (
                  <Label key={d} className="flex items-center gap-2 font-normal">
                    <Checkbox
                      checked={(q.group_by ?? []).includes(d)}
                      onCheckedChange={(v) => toggle("group_by", d, v === true)}
                    />
                    {t(`ads.dim_${d}` as MessageKey)}
                  </Label>
                ))}
              </div>
            </Section>
            <Section title={t("ads.sources")}>
              {!sources.isPending && list.length === 0 ? (
                <p className="text-meta text-muted-foreground">{t("ads.no_sources")}</p>
              ) : (
                <div className="flex flex-col gap-2">
                  {list.map((s) => (
                    <Label key={s.id} className="flex min-w-0 items-center gap-2 font-normal">
                      <Checkbox
                        checked={(q.sources ?? []).includes(s.id)}
                        onCheckedChange={(v) => toggle("sources", s.id, v === true)}
                      />
                      <span className="truncate">{s.name}</span>
                    </Label>
                  ))}
                </div>
              )}
            </Section>
            <Section title={t("range.label")}>
              <ChoiceField
                label={t("range.label")}
                value={q.range ?? "30d"}
                options={RANGES.map((r) => ({ value: r, label: t(`range.${r}`) }))}
                onChange={(r) => set({ range: r })}
              />
            </Section>
          </Panel>
        </aside>

        <section
          aria-label={t("insights.result")}
          aria-busy={result.isFetching}
          className="min-w-0"
        >
          <Panel className="flex flex-col">
            <div className="flex min-h-12 flex-wrap items-center gap-x-4 gap-y-2 border-b px-4 py-2">
              <span className="text-meta text-muted-foreground">{t("insights.result")}</span>
              <Button
                variant="ghost"
                size="sm"
                className="ms-auto"
                onClick={() => void result.refetch()}
                disabled={result.isFetching}
              >
                <RefreshCw aria-hidden />
                {t("insights.refresh")}
              </Button>
            </div>
            <div className="flex min-w-0 flex-col gap-3 p-4">
              {result.isError ? (
                <QueryError error={result.error} retry={() => result.refetch()} className="" />
              ) : !result.data ? (
                <ChartSkeleton height={320} />
              ) : rows.length === 0 ? (
                <EmptyState variant="no-results" title={t("ads.no_spend")} />
              ) : (
                <div className={result.isFetching ? "opacity-60" : undefined}>
                  <DataTable
                    caption={title}
                    columns={columns}
                    rows={rows.map((r) => columns.map((c) => r[c] ?? null))}
                    numeric={(i) => i >= dims.length}
                  />
                </div>
              )}
            </div>
          </Panel>
        </section>
      </div>

      <SaveDialog
        open={dialog === "save" || dialog === "save_as"}
        title={t(dialog === "save_as" || !saved ? "insights.save_new" : "insights.save_title")}
        name={
          dialog === "save_as"
            ? t("insights.copy_of", { name: saved?.name ?? "" })
            : (saved?.name ?? t("mk.ad_spend"))
        }
        description={saved?.description ?? ""}
        onClose={() => setDialog(null)}
        onSave={async ({ name, description }) => {
          if (saved && dialog === "save") {
            await update.mutateAsync({
              project_id: project.id,
              id: saved.id,
              name,
              description,
              query: stored(),
            });
            setDialog(null);
            return;
          }
          const ins = await create.mutateAsync({
            project_id: project.id,
            name,
            ...(description ? { description } : {}),
            query: stored(),
          });
          setDialog(null);
          toast.success(t("insights.saved"));
          void navigate({ to: `${base}/insights/${ins.id}` });
        }}
      />
      <ConfirmDialog
        open={dialog === "delete"}
        title={t("insights.delete_title", { name: saved?.name ?? "" })}
        body={t("insights.delete_body")}
        action={t("insights.delete")}
        onClose={() => setDialog(null)}
        onConfirm={() => saved && del.mutate({ project_id: project.id, id: saved.id })}
      />
      <AddToDashboardDialog
        insight={adding && saved ? saved : null}
        projectId={project.id}
        onClose={() => setAdding(false)}
      />
    </Page>
  );
}
