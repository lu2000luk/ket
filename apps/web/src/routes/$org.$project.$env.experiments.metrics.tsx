// Experiment metrics of the project (05 §8.2): what experiments and guarded rollouts measure. A list with kind,
// source event and direction; a row opens the editor (`metrics.update`), "New metric" creates one (`metrics.create`):
// conversion, mean and quantile from fields, ratio and funnel as their JSON definition. Delete asks first.

import { createFileRoute } from "@tanstack/react-router";
import { Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { MetricSheet } from "@/components/experiments/metric-sheet";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { useOpMutation } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import type { Metric } from "@/lib/experiments";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/experiments/metrics")({
  component: Metrics,
});

/** "purchase", "avg(amount) of purchase", "p50(latency_ms) of request" for the list. */
function source(m: Metric): string {
  const d = m.definition as Record<string, unknown>;
  const ev = String(d.event ?? d.source ?? "");
  if (m.kind === "mean")
    return d.agg && d.agg !== "count" ? `${d.agg}(${d.property}) · ${ev}` : `count · ${ev}`;
  if (m.kind === "quantile")
    return `p${Math.round(Number(d.quantile ?? 0.5) * 100)}(${d.property}) · ${ev}`;
  if (m.kind === "ratio") {
    const n = d.numerator as { event?: string } | undefined;
    const dn = d.denominator as { event?: string } | undefined;
    return `${n?.event ?? "?"} / ${dn?.event ?? "?"}`;
  }
  if (m.kind === "funnel")
    return ((d.steps as { event?: string }[] | undefined) ?? []).map((s) => s.event).join(" → ");
  return ev;
}

function Metrics() {
  const { org, project, env } = Route.useRouteContext();
  const [open, setOpen] = useState<Metric | "new" | null>(null);
  const q = useOpPages<{ metrics: Metric[]; next?: string | null }>("metrics.list", {
    project_id: project.id,
    limit: 200,
  });
  const canWrite = can(project, "experiments:write");
  const remove = useOpMutation("metrics.delete", {
    onSuccess: () => toast.success(t("exp.metric_deleted")),
    onError: (e) => toast.error(e),
  });

  const columns: Column<Metric>[] = [
    {
      id: "metric",
      header: t("exp.metric"),
      title: (m) => m.name,
      cell: (m) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{m.name}</span>
          <span className="truncate text-mono text-muted-foreground">{m.key}</span>
        </span>
      ),
    },
    {
      id: "kind",
      header: t("exp.metric_kind"),
      cell: (m) => (
        <span className="text-muted-foreground">{t(`exp.kind_${m.kind}` as MessageKey)}</span>
      ),
    },
    {
      id: "source",
      header: t("exp.metric_source"),
      title: source,
      cell: (m) => <span className="truncate text-mono">{source(m)}</span>,
    },
    {
      id: "direction",
      header: t("exp.metric_direction"),
      cell: (m) => (m.direction === "decrease" ? t("exp.lower_better") : t("exp.higher_better")),
    },
    {
      id: "created",
      header: t("exp.metric_created"),
      cell: (m) =>
        m.created_at ? (
          <time dateTime={m.created_at} title={formatDateTime(m.created_at)}>
            {formatAgo(m.created_at)}
          </time>
        ) : (
          "—"
        ),
    },
  ];

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("exp.title"), href: `/${org.slug}/${project.slug}/${env.slug}/experiments` },
          { label: t("exp.metrics") },
        ]}
        title={t("exp.metrics")}
        actions={
          canWrite && (
            <HideWhenEmpty>
              <Button onClick={() => setOpen("new")}>
                <Plus aria-hidden />
                {t("exp.metric_new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="metrics"
          label={t("exp.metrics")}
          columns={columns}
          rows={q.isPending ? undefined : q.data.pages.flatMap((p) => p.metrics ?? [])}
          paging={q}
          rowKey={(m) => m.id}
          loading={q.isPending}
          onOpen={canWrite ? setOpen : undefined}
          rowActions={(m) => [
            canWrite && {
              id: "delete",
              label: t("exp.metric_delete"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: {
                title: t("exp.metric_delete_title", { name: m.name }),
                description: t("exp.metric_delete_body"),
              },
              onSelect: () => remove.mutateAsync({ project_id: project.id, id: m.id }),
            },
          ]}
          empty={
            <EmptyState
              firstRun
              title={t("exp.metrics_none")}
              description={t("exp.metrics_none_body")}
              action={
                canWrite && (
                  <Button variant="outline" onClick={() => setOpen("new")}>
                    {t("exp.metric_new")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {open && (
        <MetricSheet
          projectId={project.id}
          metric={open === "new" ? null : open}
          onClose={() => setOpen(null)}
        />
      )}
    </Page>
  );
}
