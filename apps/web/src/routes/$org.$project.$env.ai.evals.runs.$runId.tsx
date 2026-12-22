// One eval run (04 §26, #168): status and progress (refreshing while it runs), cost against the cap, cancel, the
// side-by-side comparison of mean score and pass rate per subject × evaluator (best per column marked), and the
// per-item results (ai_eval_results.list run_id) with subject / evaluator / failed-only filters and a drawer showing
// the output, the evaluator's reason and any error.
import { createFileRoute } from "@tanstack/react-router";
import { Trophy } from "lucide-react";
import { useState } from "react";
import { Ago, aiBase, Cost, Facts, Meter, Mono } from "@/components/ai-obs/parts";
import { Choice, Confirm } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { EmptyState, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Label } from "@/components/ui/label";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import {
  bestPerColumn,
  type Dataset,
  type EvalResult,
  type EvalRun,
  type Evaluator,
  fmtMs,
  subjectName,
  summaryMatrix,
} from "@/lib/ai-obs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/ai/evals/runs/$runId")({
  component: RunPage,
});

const ACTIVE = new Set(["queued", "running"]);
const pct = (n: number | null) => (n == null ? "–" : `${Math.round(n * 100)}%`);

function RunPage() {
  const { org, project, env } = Route.useRouteContext();
  const { runId } = Route.useParams();
  const base = aiBase(org, project, env);
  const [cancel, setCancel] = useState(false);
  const q = useOpQuery<EvalRun>(
    "ai_eval_runs.get",
    { env_id: env.id, id: runId },
    {
      refetchInterval: (query) =>
        ACTIVE.has(String((query.state.data as EvalRun | undefined)?.status)) ? 3000 : false,
    },
  );
  const evaluators = useOpQuery<{ evaluators?: Evaluator[] }>("ai_evaluators.list", {
    project_id: project.id,
    limit: 200,
  });
  const datasets = useOpQuery<{ datasets?: Dataset[] }>("ai_eval_datasets.list", {
    project_id: project.id,
    limit: 200,
  });
  const stop = useOpMutation("ai_eval_runs.cancel", {
    onSuccess: () => {
      setCancel(false);
      toast.success(t("aio.run_canceled"));
    },
    onError: (e) => toast.error(e),
  });

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data) return <PageSkeleton />;
  const r = q.data;
  const evName = (id: string) => {
    const e = evaluators.data?.evaluators?.find((x) => x.id === id);
    return e?.name ?? e?.slug ?? id;
  };
  const ds = datasets.data?.datasets?.find((d) => d.id === r.dataset_id);
  const matrix = summaryMatrix(r);
  const best = bestPerColumn(matrix);
  const active = ACTIVE.has(r.status ?? "");

  return (
    <Page>
      <PageHeader
        loading={datasets.isPending}
        breadcrumb={[
          { label: t("aio.evals_title"), href: `${base}/evals` },
          { label: r.name ?? r.id },
        ]}
        title={r.name ?? r.id}
        meta={
          <>
            <StatusBadge status={r.status} />
            <span>
              {t("aio.dataset")}:{" "}
              {datasets.isPending ? (
                <Skeleton className="inline-block h-3 w-20 align-middle" />
              ) : (
                (ds?.name ?? ds?.slug ?? r.dataset_id)
              )}
            </span>
            <span>
              {t("aio.started")} <Ago iso={r.started_at ?? r.inserted_at} />
            </span>
          </>
        }
        actions={
          active &&
          can(project, "ai:write") && (
            <Button variant="outline" onClick={() => setCancel(true)}>
              {t("aio.cancel_run")}
            </Button>
          )
        }
      />
      {r.error && (
        <Alert variant={r.status === "capped" ? "warning" : "error"}>
          <AlertTitle>
            {r.status === "capped" ? t("aio.run_capped") : t("aio.run_failed")}
          </AlertTitle>
          <AlertDescription>{r.error}</AlertDescription>
        </Alert>
      )}
      <Panel className="grid gap-6 p-4 sm:grid-cols-3">
        <div className="flex flex-col gap-2">
          <span className="text-meta text-muted-foreground">{t("aio.progress")}</span>
          <Meter value={r.items_done ?? 0} total={r.items_total ?? 0} label={t("aio.progress")} />
        </div>
        <div className="flex flex-col gap-2">
          <span className="text-meta text-muted-foreground">{t("aio.cost_vs_cap")}</span>
          <span className="flex items-center gap-2">
            <Meter
              value={Math.round((r.cost_micros ?? 0) / 10_000)}
              total={Math.round((r.cost_cap_micros ?? 0) / 10_000)}
              tone={(r.cost_micros ?? 0) >= (r.cost_cap_micros ?? 1) ? "error" : "brand"}
              label={t("aio.cost_vs_cap")}
              className="[&>span:last-child]:hidden"
            />
            <span className="shrink-0 text-meta tabular-nums">
              <Cost micros={r.cost_micros ?? 0} /> / <Cost micros={r.cost_cap_micros} />
            </span>
          </span>
        </div>
        <Facts
          className="-my-2"
          items={[
            [t("aio.subjects"), formatNumber(r.subjects?.length ?? 0)],
            [t("aio.evaluators"), formatNumber(r.evaluator_ids?.length ?? 0)],
          ]}
        />
      </Panel>
      <Section title={t("aio.comparison")}>
        <div className="overflow-x-auto rounded-xl border bg-card">
          <table className="w-full border-collapse text-body" aria-label={t("aio.comparison")}>
            <thead>
              <tr>
                <th className="h-8 border-b bg-muted px-3 text-start font-medium text-micro text-muted-foreground">
                  {t("aio.subject")}
                </th>
                {(r.evaluator_ids ?? []).map((e) => (
                  <th
                    key={e}
                    className="h-8 border-b bg-muted px-3 text-end font-medium text-micro text-muted-foreground"
                  >
                    {evName(e)}
                  </th>
                ))}
              </tr>
            </thead>
            <tbody>
              {matrix.map((row) => (
                <tr key={row.index} className="border-b last:border-0">
                  <td className="px-3 py-2.5 font-medium">
                    <Mono>{row.subject}</Mono>
                  </td>
                  {row.cells.map((c, i) => (
                    <td key={c.evaluator} className="px-3 py-2.5 text-end tabular-nums">
                      <span className="inline-flex flex-col items-end">
                        <span
                          className={cn(
                            "inline-flex items-center gap-1 font-medium",
                            best[i] === row.index && "text-success-foreground",
                          )}
                        >
                          {best[i] === row.index && (
                            <Trophy aria-label={t("aio.best")} className="size-3.5" />
                          )}
                          {c.mean == null ? "–" : c.mean.toFixed(2)}
                        </span>
                        <span className="text-meta text-muted-foreground">
                          {t("aio.pass_n", { pct: pct(c.passRate), n: formatNumber(c.count) })}
                        </span>
                      </span>
                    </td>
                  ))}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </Section>
      <Results run={r} evName={evName} active={active} />
      <Confirm
        open={cancel}
        onOpenChange={setCancel}
        title={t("aio.cancel_run")}
        description={t("aio.cancel_run_body")}
        action={t("aio.cancel_run")}
        loading={stop.isPending}
        onConfirm={() => stop.mutate({ env_id: env.id, id: r.id })}
      />
    </Page>
  );
}

function Results({
  run,
  evName,
  active,
}: {
  run: EvalRun;
  evName: (id: string) => string;
  active: boolean;
}) {
  const { env } = Route.useRouteContext();
  const [subject, setSubject] = useState("all");
  const [evaluator, setEvaluator] = useState("all");
  const [failed, setFailed] = useState(false);
  const [open, setOpen] = useState<EvalResult | null>(null);
  const q = useOpPages<{ results: EvalResult[]; next: string | null }>(
    "ai_eval_results.list",
    { env_id: env.id, run_id: run.id, limit: 200 },
    { refetchInterval: active ? 5000 : false },
  );
  const all = q.data?.pages.flatMap((p) => p.results ?? []);
  const rows = all?.filter(
    (r) =>
      (subject === "all" || String(r.subject_index) === subject) &&
      (evaluator === "all" || r.evaluator_id === evaluator) &&
      (!failed || r.passed === false || !!r.error),
  );
  const columns: Column<EvalResult>[] = [
    {
      id: "output",
      header: t("aio.output"),
      cell: (r) => r.output || <span className="text-muted-foreground">—</span>,
      title: (r) => r.output,
    },
    {
      id: "subject",
      header: t("aio.subject"),
      cell: (r) => <Mono>{r.subject}</Mono>,
      className: "w-48",
    },
    {
      id: "evaluator",
      header: t("aio.evaluator"),
      cell: (r) => evName(r.evaluator_id ?? ""),
      className: "w-40",
    },
    {
      id: "result",
      header: t("aio.result"),
      cell: (r) =>
        r.error ? (
          <StatusBadge status="error" />
        ) : (
          <StatusBadge
            tone={r.passed === false ? "error" : r.passed ? "success" : "neutral"}
            label={
              r.passed === false ? t("aio.failed") : r.passed ? t("aio.passed") : t("aio.scored")
            }
          />
        ),
      className: "w-28",
    },
    {
      id: "score",
      header: t("aio.score"),
      numeric: true,
      cell: (r) => (r.score == null ? "–" : r.score.toFixed(2)),
    },
    {
      id: "latency",
      header: t("aio.latency"),
      numeric: true,
      cell: (r) => fmtMs(r.latency_ms),
      defaultHidden: true,
    },
    {
      id: "cost",
      header: t("aio.cost"),
      numeric: true,
      unit: "USD",
      cell: (r) => <Cost micros={(r.subject_cost_micros ?? 0) + (r.eval_cost_micros ?? 0)} />,
    },
  ];
  return (
    <Section title={t("aio.results")}>
      {q.isError && !all ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-eval-results"
          label={t("aio.results")}
          columns={columns}
          rows={rows}
          rowKey={(r) => `${r.item_id}-${r.subject_index}-${r.evaluator_id}`}
          loading={q.isPending}
          onOpen={setOpen}
          toolbar={
            <>
              <Choice
                label={t("aio.subject")}
                value={subject}
                options={[
                  { value: "all", label: t("aio.all_subjects") },
                  ...(run.subjects ?? []).map((s, i) => ({
                    value: String(i),
                    label: subjectName(s),
                  })),
                ]}
                onChange={setSubject}
              />
              <Choice
                label={t("aio.evaluator")}
                value={evaluator}
                options={[
                  { value: "all", label: t("aio.all_evaluators") },
                  ...(run.evaluator_ids ?? []).map((e) => ({ value: e, label: evName(e) })),
                ]}
                onChange={setEvaluator}
              />
              <Label className="flex font-normal items-center gap-2 text-meta text-muted-foreground">
                <Switch
                  checked={failed}
                  onCheckedChange={setFailed}
                  aria-label={t("aio.failed_only")}
                />
                <span aria-hidden>{t("aio.failed_only")}</span>
              </Label>
            </>
          }
          empty={
            <EmptyState
              variant={all?.length ? "no-results" : "first-run"}
              title={all?.length ? t("aio.results_none_match") : t("aio.results_empty")}
            />
          }
          paging={q}
        />
      )}
      <Sheet open={!!open} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup side="right" className="[--sheet-w:34rem]">
          {open && (
            <>
              <SheetHeader>
                <SheetTitle>{evName(open.evaluator_id ?? "")}</SheetTitle>
                <SheetDescription>
                  <Mono>{open.subject}</Mono>
                </SheetDescription>
              </SheetHeader>
              <SheetBody className="flex flex-col gap-4">
                <Facts
                  items={[
                    [t("aio.score"), open.score == null ? "–" : open.score.toFixed(3)],
                    [
                      t("aio.result"),
                      open.passed == null ? "—" : open.passed ? t("aio.passed") : t("aio.failed"),
                    ],
                    [t("aio.latency"), fmtMs(open.latency_ms)],
                    [t("aio.cost_subject"), <Cost key="s" micros={open.subject_cost_micros} />],
                    [t("aio.cost_eval"), <Cost key="e" micros={open.eval_cost_micros} />],
                    [t("aio.item"), open.item_id ? <Mono key="k377">{open.item_id}</Mono> : null],
                  ]}
                />
                {open.error && (
                  <Alert variant="error">
                    <AlertTitle>{t("aio.error")}</AlertTitle>
                    <AlertDescription>{open.error}</AlertDescription>
                  </Alert>
                )}
                {open.reason && (
                  <section className="flex flex-col gap-1">
                    <h3 className="text-meta text-muted-foreground">{t("aio.reason")}</h3>
                    <p className="whitespace-pre-wrap text-body">{open.reason}</p>
                  </section>
                )}
                <section className="flex flex-col gap-1">
                  <h3 className="text-meta text-muted-foreground">{t("aio.output")}</h3>
                  <p className="whitespace-pre-wrap break-words rounded-xl border bg-muted/50 p-3 text-body">
                    {open.output || "—"}
                  </p>
                </section>
              </SheetBody>
            </>
          )}
        </SheetPopup>
      </Sheet>
    </Section>
  );
}
