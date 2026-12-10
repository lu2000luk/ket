// `/settings/product-metrics` (21 §5.4, #406): the env's product metrics (`product_metrics.list`) with their
// exported family, source, guard numbers (series of max, folded) and last computation; optimistic enable toggles,
// create / edit in the <MetricSheet> (with a preview), a values sheet (`product_metrics.values`, what the
// /obs/v1/metrics scrape serves) and delete.
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Ellipsis, Gauge, List, Pencil, Plus } from "lucide-react";
import { useState } from "react";
import { Confirm } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import {
  draftOf,
  duration,
  emptyDraft,
  type inputOf,
  MetricSheet,
  type ProductMetric,
  type Series,
  type Source,
  seriesLabel,
  seriesValue,
} from "@/components/otel/product-metric-editor";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { Ago } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/settings/product-metrics")({
  head: () => ({ meta: [{ title: `${t("nav.product_metrics")} · Ket` }] }),
  component: ProductMetricsPage,
});

type Values = { metrics: { name: string; series: Series[] }[] };

function ProductMetricsPage() {
  const { project } = Route.useRouteContext();
  if (!can(project, "analytics:read")) return <NoAccess />;
  return <ProductMetrics />;
}

function ProductMetrics() {
  const api = useApi();
  const { project, env } = Route.useRouteContext();
  const writable = can(project, "analytics:write");
  const [editing, setEditing] = useState<ProductMetric | "new" | null>(null);
  const [deleting, setDeleting] = useState<ProductMetric | null>(null);
  const [showing, setShowing] = useState<ProductMetric | null>(null);
  const input = { env_id: env.id, limit: 200 };
  const q = useInfiniteQuery({
    queryKey: ["product_metrics.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ metrics: ProductMetric[]; next: string | null }>(
        "product_metrics.list",
        { ...input, after: pageParam },
        { signal },
      ),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
  });
  const sources = useOpQuery<{ sources: Source[] }>("product_metrics.sources", { env_id: env.id });
  const onSaved = {
    onSuccess: () => {
      setEditing(null);
      toast.success(t("pm.saved"));
    },
  };
  const create = useOpMutation<ProductMetric>("product_metrics.create", onSaved);
  const update = useOpMutation<ProductMetric>("product_metrics.update", onSaved);
  const toggle = useOpMutation<ProductMetric, { env_id: string; id: string; enabled: boolean }>(
    "product_metrics.update",
    { onError: (e) => toast.error(e) },
  );
  const del = useOpMutation<unknown>("product_metrics.delete", {
    onSuccess: () => {
      setDeleting(null);
      toast.success(t("pm.deleted"));
    },
    onError: (e) => toast.error(e),
  });
  const save = editing && editing !== "new" ? update : create;
  const catalog = sources.data?.sources ?? [];
  const titleOf = (m: ProductMetric) => {
    const s = catalog.find((x) => x.key === m.source);
    const ms = s?.measures.find((x) => x.key === m.measure);
    return s && ms ? `${s.title} · ${ms.title}` : `${m.source}.${m.measure}`;
  };

  function open(target: ProductMetric | "new") {
    create.reset();
    update.reset();
    setEditing(target);
  }

  function submit(i: ReturnType<typeof inputOf>) {
    if (editing && editing !== "new") update.mutate({ env_id: env.id, id: editing.id, ...i });
    else create.mutate({ env_id: env.id, ...i });
  }

  const rows = q.data?.pages.flatMap((p) => p.metrics);
  const columns: Column<ProductMetric>[] = [
    {
      id: "name",
      header: t("pm.name"),
      title: (m) => m.description ?? m.family,
      cell: (m) => (
        <span className="flex min-w-0 max-w-48 flex-col py-1.5 lg:max-w-64">
          <span className="truncate font-medium">{m.name}</span>
          <span className="truncate font-mono font-normal text-meta text-muted-foreground">
            {m.family}
          </span>
        </span>
      ),
    },
    {
      id: "source",
      header: t("pm.source"),
      // below xl the status columns need the width (the name's title still tells the source)
      className: "max-xl:hidden",
      title: (m) => titleOf(m),
      cell: (m) => (
        <span className="flex min-w-0 max-w-72 flex-col py-1.5">
          <span className="truncate">{titleOf(m)}</span>
          <span className="truncate text-meta text-muted-foreground">
            {t(`pm.kind.${m.kind}` as MessageKey)} · {duration(m.interval_s)}
            {m.labels.length > 0 && ` · ${m.labels.join(", ")}`}
          </span>
        </span>
      ),
    },
    {
      id: "series",
      header: t("pm.series"),
      cell: (m) => (
        <span className="flex flex-col py-1.5">
          <span className="tabular-nums">
            {m.labels.length > 0
              ? t("pm.series_of", {
                  n: formatNumber(m.series_count),
                  max: formatNumber(m.max_series),
                })
              : formatNumber(m.series_count)}
          </span>
          {m.dropped_total > 0 && (
            <span className="text-meta text-muted-foreground tabular-nums">
              {t("pm.dropped", { n: formatNumber(m.dropped_total) })}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "computed",
      header: t("pm.computed"),
      cell: (m) =>
        m.last_error ? (
          <StatusBadge
            tone="error"
            label={m.last_error}
            title={m.last_error}
            className="max-w-56"
          />
        ) : (
          <Ago at={m.computed_at} />
        ),
    },
    {
      id: "enabled",
      header: t("pm.enabled"),
      hideable: false,
      cell: (m) => {
        // optimistic: the switch shows the new value while the update is in flight, the old one if it fails
        const pending = toggle.isPending && toggle.variables?.id === m.id;
        return (
          <Switch
            aria-label={t("pm.enable_named", { name: m.name })}
            checked={pending ? !!toggle.variables?.enabled : m.enabled}
            disabled={!writable || pending}
            onCheckedChange={(enabled) => toggle.mutate({ env_id: env.id, id: m.id, enabled })}
          />
        );
      },
    },
    {
      id: "row_actions",
      header: <span className="sr-only">{t("pm.row_actions")}</span>,
      label: t("pm.row_actions"),
      hideable: false,
      sticky: true,
      cell: (m: ProductMetric) => (
        <span className="flex justify-end gap-1">
          {writable && (
            <Button
              variant="ghost"
              size="icon-sm"
              aria-label={t("pm.edit_named", { name: m.name })}
              title={t("pm.edit")}
              onClick={() => open(m)}
            >
              <Pencil aria-hidden />
            </Button>
          )}
          <Menu>
            <MenuTrigger
              render={
                <Button
                  variant="ghost"
                  size="icon-sm"
                  aria-label={t("pm.actions_named", { name: m.name })}
                  title={t("pm.row_actions")}
                />
              }
            >
              <Ellipsis aria-hidden />
            </MenuTrigger>
            <MenuPopup align="end">
              <MenuItem onClick={() => setShowing(m)}>
                <List aria-hidden />
                {t("pm.values")}
              </MenuItem>
              {writable && (
                <>
                  <MenuSeparator />
                  <MenuItem variant="destructive" onClick={() => setDeleting(m)}>
                    {t("pm.delete")}
                  </MenuItem>
                </>
              )}
            </MenuPopup>
          </Menu>
        </span>
      ),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("nav.product_metrics")}
        actions={
          writable && (
            <HideWhenEmpty>
              <Button onClick={() => open("new")} disabled={!sources.data}>
                <Plus aria-hidden />
                {t("pm.new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="product-metrics"
          label={t("nav.product_metrics")}
          columns={columns}
          rows={rows}
          rowKey={(m) => m.id}
          loading={q.isPending}
          controls={false}
          empty={
            <EmptyState
              firstRun
              icon={<Gauge aria-hidden />}
              title={t("pm.empty")}
              action={
                writable && (
                  <Button size="sm" onClick={() => open("new")} disabled={!sources.data}>
                    <Plus aria-hidden />
                    {t("pm.new")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      <MetricSheet
        open={editing != null}
        onOpenChange={(o) => !o && setEditing(null)}
        initial={editing && editing !== "new" ? draftOf(editing) : emptyDraft()}
        editing={editing && editing !== "new" ? editing : null}
        envId={env.id}
        projectId={project.id}
        sources={catalog}
        onSubmit={submit}
        pending={save.isPending}
        error={save.error}
      />
      <ValuesSheet metric={showing} envId={env.id} onOpenChange={(o) => !o && setShowing(null)} />
      <Confirm
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("pm.delete_title", { name: deleting?.name ?? "" })}
        description={t("pm.delete_body")}
        action={t("pm.delete")}
        loading={del.isPending}
        onConfirm={() => deleting && del.mutate({ env_id: env.id, id: deleting.id })}
      />
    </Page>
  );
}

function ValuesSheet({
  metric,
  envId,
  onOpenChange,
}: {
  metric: ProductMetric | null;
  envId: string;
  onOpenChange: (o: boolean) => void;
}) {
  const q = useOpQuery<Values>(
    "product_metrics.values",
    { env_id: envId, name: metric?.name },
    { enabled: !!metric },
  );
  const series = q.data?.metrics[0]?.series ?? [];
  return (
    <Sheet open={!!metric} onOpenChange={onOpenChange}>
      <SheetPopup className="[--sheet-w:35rem]">
        <SheetHeader>
          <SheetTitle className="font-mono">{metric?.family}</SheetTitle>
        </SheetHeader>
        <SheetBody>
          {q.isError ? (
            <QueryError error={q.error} retry={() => q.refetch()} className="" />
          ) : q.isPending ? (
            <div className="flex flex-col gap-2" aria-busy="true">
              <Skeleton className="h-4 w-full" />
              <Skeleton className="h-4 w-full" />
              <Skeleton className="h-4 w-full" />
            </div>
          ) : series.length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("pm.no_values")}</p>
          ) : (
            <table className="w-full text-sm">
              <thead className="text-left text-meta text-muted-foreground">
                <tr>
                  <th className="py-1 font-medium">{t("pm.series")}</th>
                  <th className="py-1 text-right font-medium">{t("pm.value")}</th>
                </tr>
              </thead>
              <tbody>
                {series.map((s) => (
                  <tr key={seriesLabel(s.labels)} className="border-t">
                    <td
                      className="w-full max-w-0 truncate py-1.5 font-mono text-meta"
                      title={seriesLabel(s.labels)}
                    >
                      {seriesLabel(s.labels)}
                    </td>
                    <td className="w-px whitespace-nowrap py-1.5 pl-4 text-right tabular-nums">
                      {seriesValue(s)}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}
