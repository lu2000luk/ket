// AI evals (08 §2.5 `/ai/evals`, 04 §26, #168): four views in `?view=`.
// - runs: eval runs with status, progress and cost against the cap (ai_eval_runs.list); "New run" picks a dataset,
//   1–4 subjects, evaluators, a cost cap and an item limit (ai_eval_runs.create); a row opens the run;
// - datasets: the project's datasets (ai_eval_datasets.list / create); a row opens the items;
// - evaluators: list and a per-kind editor (ai_evaluators.list / create / update / delete);
// - online: sampled live evaluations with an optimistic enable toggle, sample rate, models and evaluators
//   (ai_online_evals.*), and a drawer with the score and pass-rate over time (ai_eval_results.list online_eval_id).
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Plus, Power, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ModelCombobox } from "@/components/ai/model-combobox";
import { ModelListField } from "@/components/ai/parts";
import { Ago, aiBase, Cost, Meter, Mono } from "@/components/ai-obs/parts";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { TimeSeries } from "@/components/charts/time-series";
import { Choice, Confirm } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { ChartSkeleton, EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import {
  cleanTargets,
  type Dataset,
  EVALUATOR_KINDS,
  type EvalResult,
  type EvalRun,
  type Evaluator,
  type EvaluatorKind,
  type OnlineEval,
  SLUG,
  subjectName,
} from "@/lib/ai-obs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

type View = "runs" | "datasets" | "evaluators" | "online";
const VIEWS: View[] = ["runs", "datasets", "evaluators", "online"];

export const Route = createFileRoute("/$org/$project/$env/ai/evals/")({
  validateSearch: (s: Record<string, unknown>): { view?: View } =>
    VIEWS.includes(s.view as View) && s.view !== "runs" ? { view: s.view as View } : {},
  component: EvalsPage,
});

function EvalsPage() {
  const { project } = Route.useRouteContext();
  const { view = "runs" } = Route.useSearch();
  const navigate = useNavigate();
  const [create, setCreate] = useState(false);
  const canWrite = can(project, "ai:write");
  const NEW: Record<View, MessageKey> = {
    runs: "aio.new_run",
    datasets: "aio.new_dataset",
    evaluators: "aio.new_evaluator",
    online: "aio.new_online",
  };
  return (
    <Page>
      <PageHeader
        title={t("aio.evals_title")}
        actions={
          canWrite && (
            <HideWhenEmpty>
              <Button onClick={() => setCreate(true)}>
                <Plus aria-hidden />
                {t(NEW[view])}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      <Tabs
        value={view}
        onValueChange={(v) =>
          void navigate({ to: ".", search: v === "runs" ? {} : { view: v as View } })
        }
      >
        <TabsList aria-label={t("aio.views")}>
          <TabsTab value="runs">{t("aio.runs")}</TabsTab>
          <TabsTab value="datasets">{t("aio.datasets")}</TabsTab>
          <TabsTab value="evaluators">{t("aio.evaluators")}</TabsTab>
          <TabsTab value="online">{t("aio.online")}</TabsTab>
        </TabsList>
      </Tabs>
      {view === "runs" && <Runs create={create} setCreate={setCreate} />}
      {view === "datasets" && <Datasets create={create} setCreate={setCreate} />}
      {view === "evaluators" && <Evaluators create={create} setCreate={setCreate} />}
      {view === "online" && <Online create={create} setCreate={setCreate} />}
    </Page>
  );
}

interface CreateProps {
  create: boolean;
  setCreate: (o: boolean) => void;
}

function useLookups() {
  const { project } = Route.useRouteContext();
  const datasets = useOpQuery<{ datasets?: Dataset[] }>("ai_eval_datasets.list", {
    project_id: project.id,
    limit: 200,
  });
  const evaluators = useOpQuery<{ evaluators?: Evaluator[] }>("ai_evaluators.list", {
    project_id: project.id,
    limit: 200,
  });
  return {
    datasets: datasets.data?.datasets ?? [],
    evaluators: evaluators.data?.evaluators ?? [],
    evaluatorName: (id: string) => {
      const e = evaluators.data?.evaluators?.find((x) => x.id === id);
      return e?.name ?? e?.slug ?? id;
    },
    datasetName: (id?: string) => {
      const d = datasets.data?.datasets?.find((x) => x.id === id);
      return d?.name ?? d?.slug ?? id ?? "—";
    },
  };
}

// --- runs ------------------------------------------------------------------------------------------------------

function Runs({ create, setCreate }: CreateProps) {
  const { org, project, env } = Route.useRouteContext();
  const base = aiBase(org, project, env);
  const navigate = useNavigate();
  const lookups = useLookups();
  const q = useOpPages<{ runs: EvalRun[]; next: string | null }>(
    "ai_eval_runs.list",
    { env_id: env.id, limit: 50 },
    // running runs move: refresh while any is in flight
    { refetchInterval: 10_000 },
  );
  const rows = q.data?.pages.flatMap((p) => p.runs ?? []);
  const columns: Column<EvalRun>[] = [
    {
      id: "name",
      header: t("aio.run_col"),
      cell: (r) => (
        <span className="flex min-w-0 items-baseline gap-2">
          <span className="max-w-full shrink-0 truncate">{r.name ?? r.id}</span>
          <span className="hidden truncate font-normal text-meta text-muted-foreground lg:inline">
            {(r.subjects ?? []).map(subjectName).join(" · ")}
          </span>
        </span>
      ),
      title: (r) => `${r.name ?? r.id}: ${(r.subjects ?? []).map(subjectName).join(", ")}`,
      className: "min-w-48",
    },
    { id: "status", header: t("aio.status"), cell: (r) => <StatusBadge status={r.status} /> },
    {
      id: "dataset",
      header: t("aio.dataset"),
      cell: (r) => lookups.datasetName(r.dataset_id),
      // below lg the dataset and progress columns give their room to cost and start time
      className: "hidden w-40 lg:table-cell",
    },
    {
      id: "progress",
      header: t("aio.progress"),
      cell: (r) => (
        <Meter
          value={r.items_done ?? 0}
          total={r.items_total ?? 0}
          label={t("aio.progress")}
          className="w-40"
        />
      ),
      className: "hidden w-48 lg:table-cell",
    },
    {
      id: "cost",
      header: t("aio.cost"),
      numeric: true,
      unit: "USD",
      cell: (r) => (
        <span>
          <Cost micros={r.cost_micros ?? 0} />
          <span className="text-muted-foreground"> / </span>
          <span className="text-muted-foreground">
            <Cost micros={r.cost_cap_micros} />
          </span>
        </span>
      ),
    },
    {
      id: "at",
      header: t("aio.started"),
      cell: (r) => <Ago iso={r.started_at ?? r.inserted_at} className="text-muted-foreground" />,
      className: "w-32",
    },
  ];
  return (
    <>
      {q.isError && !rows ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-eval-runs"
          label={t("aio.runs")}
          columns={columns}
          rows={rows}
          rowKey={(r) => r.id}
          loading={q.isPending}
          onOpen={(r) => void navigate({ to: `${base}/evals/runs/${r.id}` as "/" })}
          empty={
            <EmptyState
              firstRun
              title={t("aio.runs_empty")}
              description={t("aio.runs_empty_body")}
              action={
                can(project, "ai:write") ? (
                  <Button size="sm" onClick={() => setCreate(true)}>
                    {t("aio.new_run")}
                  </Button>
                ) : undefined
              }
            />
          }
          paging={q}
        />
      )}
      {create && (
        <NewRun
          lookups={lookups}
          onClose={() => setCreate(false)}
          onCreated={(id) => void navigate({ to: `${base}/evals/runs/${id}` as "/" })}
        />
      )}
    </>
  );
}

function NewRun({
  lookups,
  onClose,
  onCreated,
}: {
  lookups: ReturnType<typeof useLookups>;
  onClose: () => void;
  onCreated: (id: string) => void;
}) {
  const { env } = Route.useRouteContext();
  const [name, setName] = useState("");
  const [dataset, setDataset] = useState("");
  const [subjects, setSubjects] = useState<string[]>([""]);
  const [evals, setEvals] = useState<string[]>([]);
  const [cap, setCap] = useState("1.00");
  const [maxItems, setMaxItems] = useState("");
  const create = useOpMutation<EvalRun>("ai_eval_runs.create", {
    onSuccess: (r) => {
      onClose();
      onCreated(r.id);
    },
    onError: (e) => toast.error(e),
  });
  const ds = dataset || lookups.datasets[0]?.slug || "";
  const clean = cleanTargets(subjects);
  const capN = Number(cap);
  const capBad = !(capN > 0);
  const ready = !!ds && clean.length > 0 && evals.length > 0 && !capBad;
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (!ready) return;
    create.mutate({
      env_id: env.id,
      dataset: ds,
      subjects: clean.map((m) => {
        // `prompt@label` names a managed prompt subject; anything else is a model
        const [prompt, label] = m.split("@");
        return label ? { prompt, label } : { model: m };
      }),
      evaluators: evals,
      cost_cap_micros: Math.round(capN * 1e6),
      ...(name.trim() ? { name: name.trim() } : {}),
      ...(maxItems ? { max_items: Number(maxItems) } : {}),
    });
  };
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="sm:max-w-lg">
        <form onSubmit={submit} className="contents">
          <DialogHeader>
            <DialogTitle>{t("aio.new_run")}</DialogTitle>
            <DialogDescription>{t("aio.new_run_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>
                {t("aio.name")} <span className="text-muted-foreground">{t("aio.optional")}</span>
              </FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} />
            </Field>
            <Field>
              <FieldLabel>{t("aio.dataset")}</FieldLabel>
              {lookups.datasets.length ? (
                <Choice
                  label={t("aio.dataset")}
                  value={ds}
                  className="w-full"
                  options={lookups.datasets.map((d) => ({
                    value: d.slug,
                    label: `${d.name ?? d.slug} (${formatNumber(d.item_count ?? 0)})`,
                  }))}
                  onChange={setDataset}
                />
              ) : (
                <FieldDescription>{t("aio.no_datasets")}</FieldDescription>
              )}
            </Field>
            <fieldset className="flex flex-col gap-2">
              <legend className="mb-1 font-medium text-body">{t("aio.subjects")}</legend>
              {subjects.map((s, i) => (
                // biome-ignore lint/suspicious/noArrayIndexKey: subject slots are positional
                <div key={i} className="flex items-center gap-2">
                  <Input
                    size="sm"
                    className="font-mono text-mono"
                    value={s}
                    placeholder={i === 0 ? "chat-fast" : "support-answer@production"}
                    aria-label={t("aio.subject_n", { n: i + 1 })}
                    onChange={(e) =>
                      setSubjects(subjects.map((x, j) => (j === i ? e.target.value : x)))
                    }
                  />
                  {subjects.length > 1 && (
                    <Button
                      type="button"
                      size="icon-xs"
                      variant="ghost"
                      aria-label={t("aio.remove_target", { n: i + 1 })}
                      onClick={() => setSubjects(subjects.filter((_, j) => j !== i))}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  )}
                </div>
              ))}
              {subjects.length < 4 && (
                <Button
                  type="button"
                  size="sm"
                  variant="ghost"
                  className="self-start"
                  onClick={() => setSubjects([...subjects, ""])}
                >
                  <Plus aria-hidden />
                  {t("aio.add_subject")}
                </Button>
              )}
              <p className="text-muted-foreground text-xs">{t("aio.subjects_hint")}</p>
            </fieldset>
            <fieldset className="flex flex-col gap-2">
              <legend className="mb-1 font-medium text-body">{t("aio.evaluators")}</legend>
              {lookups.evaluators.length === 0 && (
                <p className="text-muted-foreground text-xs">{t("aio.no_evaluators")}</p>
              )}
              {lookups.evaluators.map((e) => (
                <Label key={e.id} className="flex font-normal items-center gap-2">
                  <Checkbox
                    checked={evals.includes(e.id)}
                    onCheckedChange={(on) =>
                      setEvals(on ? [...evals, e.id] : evals.filter((x) => x !== e.id))
                    }
                  />
                  {e.name ?? e.slug}
                  <span className="text-meta text-muted-foreground">{e.kind}</span>
                </Label>
              ))}
            </fieldset>
            <div className="grid grid-cols-2 gap-3">
              <Field>
                <FieldLabel>{t("aio.cost_cap")}</FieldLabel>
                <Input
                  inputMode="decimal"
                  value={cap}
                  aria-invalid={capBad || undefined}
                  onChange={(e) => setCap(e.target.value)}
                />
                <FieldDescription className={capBad ? "text-destructive-foreground" : undefined}>
                  {capBad ? t("aio.cost_cap_bad") : t("aio.cost_cap_hint")}
                </FieldDescription>
              </Field>
              <Field>
                <FieldLabel>
                  {t("aio.max_items")}{" "}
                  <span className="text-muted-foreground">{t("aio.optional")}</span>
                </FieldLabel>
                <Input
                  inputMode="numeric"
                  value={maxItems}
                  onChange={(e) => setMaxItems(e.target.value.replace(/\D/g, ""))}
                />
              </Field>
            </div>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ready} loading={create.isPending}>
              {t("aio.start_run")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

// --- datasets --------------------------------------------------------------------------------------------------

function Datasets({ create, setCreate }: CreateProps) {
  const { org, project, env } = Route.useRouteContext();
  const base = aiBase(org, project, env);
  const navigate = useNavigate();
  const q = useOpPages<{ datasets: Dataset[]; next: string | null }>("ai_eval_datasets.list", {
    project_id: project.id,
    limit: 100,
  });
  const rows = q.data?.pages.flatMap((p) => p.datasets ?? []);
  const [slug, setSlug] = useState("");
  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  const add = useOpMutation<Dataset>("ai_eval_datasets.create", {
    onSuccess: (d) => {
      setCreate(false);
      void navigate({ to: `${base}/evals/datasets/${d.slug}` as "/" });
    },
    onError: (e) => toast.error(e),
  });
  const columns: Column<Dataset>[] = [
    {
      id: "name",
      header: t("aio.dataset"),
      cell: (d) => (
        <span className="flex min-w-0 items-baseline gap-2">
          <span className="max-w-full shrink-0 truncate">{d.name ?? d.slug}</span>
          <span className="truncate font-mono font-normal text-meta text-muted-foreground">
            {d.slug}
          </span>
        </span>
      ),
    },
    {
      id: "description",
      header: t("aio.description"),
      cell: (d) => d.description ?? <span className="text-muted-foreground">—</span>,
      title: (d) => d.description ?? undefined,
    },
    {
      id: "items",
      header: t("aio.items"),
      numeric: true,
      cell: (d) => formatNumber(d.item_count ?? 0),
    },
    {
      id: "updated",
      header: t("aio.updated"),
      cell: (d) => <Ago iso={d.updated_at} className="text-muted-foreground" />,
      className: "w-32",
    },
  ];
  const slugBad = !SLUG.test(slug);
  return (
    <>
      {q.isError && !rows ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-eval-datasets"
          label={t("aio.datasets")}
          columns={columns}
          rows={rows}
          rowKey={(d) => d.id}
          loading={q.isPending}
          onOpen={(d) => void navigate({ to: `${base}/evals/datasets/${d.slug}` as "/" })}
          empty={
            <EmptyState
              title={t("aio.datasets_empty")}
              description={t("aio.datasets_empty_body")}
            />
          }
          paging={q}
        />
      )}
      <Dialog open={create} onOpenChange={setCreate}>
        <DialogPopup className="sm:max-w-md">
          <form
            className="contents"
            onSubmit={(e) => {
              e.preventDefault();
              if (!slugBad)
                add.mutate({
                  project_id: project.id,
                  slug,
                  ...(name.trim() ? { name: name.trim() } : {}),
                  ...(description.trim() ? { description: description.trim() } : {}),
                });
            }}
          >
            <DialogHeader>
              <DialogTitle>{t("aio.new_dataset")}</DialogTitle>
              <DialogDescription>{t("aio.new_dataset_body")}</DialogDescription>
            </DialogHeader>
            <DialogPanel className="flex flex-col gap-4">
              <Field>
                <FieldLabel>{t("aio.slug")}</FieldLabel>
                <Input
                  value={slug}
                  autoFocus
                  onChange={(e) => setSlug(e.target.value.toLowerCase())}
                />
                <FieldDescription>{t("aio.slug_hint")}</FieldDescription>
              </Field>
              <Field>
                <FieldLabel>
                  {t("aio.name")} <span className="text-muted-foreground">{t("aio.optional")}</span>
                </FieldLabel>
                <Input value={name} onChange={(e) => setName(e.target.value)} />
              </Field>
              <Field>
                <FieldLabel>
                  {t("aio.description")}{" "}
                  <span className="text-muted-foreground">{t("aio.optional")}</span>
                </FieldLabel>
                <Input value={description} onChange={(e) => setDescription(e.target.value)} />
              </Field>
            </DialogPanel>
            <DialogFooter>
              <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
              <Button type="submit" disabled={slugBad} loading={add.isPending}>
                {t("aio.create")}
              </Button>
            </DialogFooter>
          </form>
        </DialogPopup>
      </Dialog>
    </>
  );
}

// --- evaluators ------------------------------------------------------------------------------------------------

/** One line about an evaluator's config (the list's second column). */
export function configSummary(e: Evaluator): string {
  const c = e.config ?? {};
  switch (e.kind) {
    case "regex":
      return `/${String(c.pattern ?? "")}/`;
    case "contains":
      return `${c.mode === "any" ? "any" : "all"} of ${Array.isArray(c.values) ? c.values.length : 0}`;
    case "llm_judge":
      return `${String(c.model ?? "ket.judge")} · ${String(c.rubric ?? "").slice(0, 60)}`;
    case "json_schema":
      return t("aio.schema_set");
    case "exact":
      return c.case_sensitive === false ? t("aio.case_insensitive") : t("aio.case_sensitive");
    default:
      return Object.keys(c).length ? JSON.stringify(c).slice(0, 60) : "—";
  }
}

function Evaluators({ create, setCreate }: CreateProps) {
  const { project } = Route.useRouteContext();
  const q = useOpPages<{ evaluators: Evaluator[]; next: string | null }>("ai_evaluators.list", {
    project_id: project.id,
    limit: 100,
  });
  const rows = q.data?.pages.flatMap((p) => p.evaluators ?? []);
  const [edit, setEdit] = useState<Evaluator | null>(null);
  const remove = useOpMutation("ai_evaluators.delete", { onError: (e) => toast.error(e) });
  const columns: Column<Evaluator>[] = [
    {
      id: "name",
      header: t("aio.evaluator"),
      cell: (e) => (
        <span className="flex min-w-0 items-baseline gap-2">
          <span className="max-w-full shrink-0 truncate">{e.name ?? e.slug}</span>
          <span className="truncate font-mono font-normal text-meta text-muted-foreground">
            {e.slug}
          </span>
        </span>
      ),
    },
    {
      id: "kind",
      header: t("aio.kind"),
      cell: (e) => (
        <span className="inline-flex h-5 items-center rounded-sm border px-1.5 font-medium text-micro">
          {t(`aio.kind_${e.kind ?? "exact"}` as MessageKey)}
        </span>
      ),
      className: "w-36",
    },
    {
      id: "config",
      header: t("aio.config"),
      cell: (e) => <Mono copy={false}>{configSummary(e)}</Mono>,
      title: configSummary,
    },
    {
      id: "updated",
      header: t("aio.updated"),
      cell: (e) => <Ago iso={e.updated_at} className="text-muted-foreground" />,
      className: "w-32",
    },
  ];
  return (
    <>
      {q.isError && !rows ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-evaluators"
          label={t("aio.evaluators")}
          columns={columns}
          rows={rows}
          rowKey={(e) => e.id}
          loading={q.isPending}
          onOpen={setEdit}
          rowActions={(e) => [
            can(project, "ai:write") && {
              id: "delete",
              label: t("aio.delete"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: {
                title: t("aio.delete_evaluator", { name: e.name ?? e.slug }),
                description: t("aio.delete_evaluator_body"),
              },
              onSelect: () => remove.mutateAsync({ project_id: project.id, evaluator: e.slug }),
            },
          ]}
          empty={
            <EmptyState
              title={t("aio.evaluators_empty")}
              description={t("aio.evaluators_empty_body")}
            />
          }
          paging={q}
        />
      )}
      {(create || edit) && (
        <EvaluatorSheet
          evaluator={edit}
          onClose={() => {
            setEdit(null);
            setCreate(false);
          }}
        />
      )}
    </>
  );
}

/** The config object of the per-kind form fields, or an error message. */
export function buildConfig(
  kind: EvaluatorKind,
  f: Record<string, string | boolean>,
): Record<string, unknown> | string {
  switch (kind) {
    case "exact":
      return { case_sensitive: !!f.case_sensitive };
    case "contains": {
      const values = String(f.values ?? "")
        .split("\n")
        .map((v) => v.trim())
        .filter(Boolean);
      if (values.length === 0) return t("aio.values_needed");
      return { values, mode: f.mode === "any" ? "any" : "all", case_sensitive: !!f.case_sensitive };
    }
    case "regex":
      return String(f.pattern ?? "") ? { pattern: String(f.pattern) } : t("aio.pattern_needed");
    case "llm_judge": {
      if (!String(f.rubric ?? "").trim()) return t("aio.rubric_needed");
      const th =
        f.pass_threshold === "" || f.pass_threshold === undefined
          ? undefined
          : Number(f.pass_threshold);
      if (th !== undefined && !(th >= 0 && th <= 1)) return t("aio.threshold_bad");
      return {
        rubric: String(f.rubric),
        ...(String(f.model ?? "").trim() ? { model: String(f.model).trim() } : {}),
        ...(th !== undefined ? { pass_threshold: th } : {}),
      };
    }
    default:
      try {
        const v = JSON.parse(String(f.json ?? "{}"));
        if (kind === "json_schema") return { schema: v };
        return v && typeof v === "object" ? v : t("aio.params_object");
      } catch {
        return t("aio.params_json");
      }
  }
}

function fieldsOf(e: Evaluator | null): Record<string, string | boolean> {
  const c = e?.config ?? {};
  return {
    case_sensitive: c.case_sensitive !== false,
    values: Array.isArray(c.values) ? c.values.join("\n") : "",
    mode: c.mode === "any" ? "any" : "all",
    pattern: String(c.pattern ?? ""),
    rubric: String(c.rubric ?? ""),
    model: String(c.model ?? ""),
    pass_threshold: c.pass_threshold == null ? "" : String(c.pass_threshold),
    json: JSON.stringify(e?.kind === "json_schema" ? (c.schema ?? {}) : c, null, 2),
  };
}

function EvaluatorSheet({
  evaluator,
  onClose,
}: {
  evaluator: Evaluator | null;
  onClose: () => void;
}) {
  const { project } = Route.useRouteContext();
  const [slug, setSlug] = useState(evaluator?.slug ?? "");
  const [name, setName] = useState(evaluator?.name ?? "");
  const [kind, setKind] = useState<EvaluatorKind>(evaluator?.kind ?? "contains");
  const [f, setF] = useState(() => fieldsOf(evaluator));
  const [confirm, setConfirm] = useState(false);
  const set = (k: string, v: string | boolean) => setF({ ...f, [k]: v });
  const config = buildConfig(kind, f);
  const done = {
    onSuccess: () => {
      toast.success(t("aio.saved"));
      onClose();
    },
    onError: (e: Error) => toast.error(e),
  };
  const create = useOpMutation("ai_evaluators.create", done);
  const update = useOpMutation("ai_evaluators.update", done);
  const del = useOpMutation("ai_evaluators.delete", done);
  const canWrite = can(project, "ai:write");
  const slugBad = !evaluator && !SLUG.test(slug);
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (typeof config === "string" || slugBad) return;
    const body = {
      project_id: project.id,
      kind,
      config,
      ...(name.trim() ? { name: name.trim() } : {}),
    };
    if (evaluator) update.mutate({ ...body, evaluator: evaluator.slug });
    else create.mutate({ ...body, slug });
  };
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" className="[--sheet-w:30rem]">
        <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
          <SheetHeader>
            <SheetTitle>
              {evaluator ? (evaluator.name ?? evaluator.slug) : t("aio.new_evaluator")}
            </SheetTitle>
            <SheetDescription>{t("aio.evaluator_body")}</SheetDescription>
          </SheetHeader>
          <SheetBody className="flex flex-col gap-4">
            {!evaluator && (
              <Field>
                <FieldLabel>{t("aio.slug")}</FieldLabel>
                <Input value={slug} onChange={(e) => setSlug(e.target.value.toLowerCase())} />
                <FieldDescription>{t("aio.slug_hint")}</FieldDescription>
              </Field>
            )}
            <Field>
              <FieldLabel>
                {t("aio.name")} <span className="text-muted-foreground">{t("aio.optional")}</span>
              </FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} />
            </Field>
            <Field>
              <FieldLabel>{t("aio.kind")}</FieldLabel>
              <Choice
                label={t("aio.kind")}
                value={kind}
                className="w-full"
                options={EVALUATOR_KINDS.map((k) => ({
                  value: k,
                  label: t(`aio.kind_${k}` as MessageKey),
                }))}
                onChange={(k) => setKind(k as EvaluatorKind)}
              />
              <FieldDescription>{t(`aio.kind_${kind}_hint` as MessageKey)}</FieldDescription>
            </Field>
            {(kind === "exact" || kind === "contains") && (
              <Label className="flex font-normal items-center gap-2">
                <Checkbox
                  checked={!!f.case_sensitive}
                  onCheckedChange={(v) => set("case_sensitive", !!v)}
                />
                {t("aio.case_sensitive")}
              </Label>
            )}
            {kind === "contains" && (
              <>
                <Field>
                  <FieldLabel>{t("aio.values")}</FieldLabel>
                  <Textarea
                    rows={4}
                    value={String(f.values)}
                    onChange={(e) => set("values", e.target.value)}
                  />
                  <FieldDescription>{t("aio.values_hint")}</FieldDescription>
                </Field>
                <Choice
                  label={t("aio.match")}
                  value={String(f.mode)}
                  options={[
                    { value: "all", label: t("aio.match_all") },
                    { value: "any", label: t("aio.match_any") },
                  ]}
                  onChange={(v) => set("mode", v)}
                />
              </>
            )}
            {kind === "regex" && (
              <Field>
                <FieldLabel>{t("aio.pattern")}</FieldLabel>
                <Input
                  className="font-mono text-mono"
                  value={String(f.pattern)}
                  onChange={(e) => set("pattern", e.target.value)}
                />
              </Field>
            )}
            {kind === "llm_judge" && (
              <>
                <Field>
                  <FieldLabel>{t("aio.rubric")}</FieldLabel>
                  <Textarea
                    rows={6}
                    value={String(f.rubric)}
                    onChange={(e) => set("rubric", e.target.value)}
                  />
                </Field>
                <div className="grid grid-cols-2 gap-3">
                  <Field>
                    <FieldLabel>
                      {t("aio.judge_model")}{" "}
                      <span className="text-muted-foreground">{t("aio.optional")}</span>
                    </FieldLabel>
                    <ModelCombobox
                      label={t("aio.judge_model")}
                      value={String(f.model)}
                      placeholder="ket.judge"
                      onChange={(v) => set("model", v)}
                    />
                  </Field>
                  <Field>
                    <FieldLabel>
                      {t("aio.pass_threshold")}{" "}
                      <span className="text-muted-foreground">{t("aio.optional")}</span>
                    </FieldLabel>
                    <Input
                      inputMode="decimal"
                      value={String(f.pass_threshold)}
                      onChange={(e) => set("pass_threshold", e.target.value)}
                    />
                  </Field>
                </div>
              </>
            )}
            {(kind === "json_schema" || kind === "script") && (
              <Field>
                <FieldLabel>
                  {kind === "json_schema" ? t("aio.schema") : t("aio.config")}
                </FieldLabel>
                <Textarea
                  rows={10}
                  className="font-mono text-mono"
                  value={String(f.json)}
                  onChange={(e) => set("json", e.target.value)}
                />
              </Field>
            )}
            {typeof config === "string" && (
              <p className="text-destructive-foreground text-meta">{config}</p>
            )}
          </SheetBody>
          {canWrite && (
            <SheetFooter className="flex items-center gap-2 border-t">
              {evaluator && (
                <Button
                  type="button"
                  variant="destructive-outline"
                  className="me-auto"
                  onClick={() => setConfirm(true)}
                >
                  {t("aio.delete")}
                </Button>
              )}
              <Button type="button" variant="ghost" onClick={onClose}>
                {t("common.cancel")}
              </Button>
              <Button
                type="submit"
                disabled={typeof config === "string" || slugBad}
                loading={create.isPending || update.isPending}
              >
                {evaluator ? t("aio.save") : t("aio.create")}
              </Button>
            </SheetFooter>
          )}
        </form>
        {evaluator && (
          <Confirm
            open={confirm}
            onOpenChange={setConfirm}
            title={t("aio.delete_evaluator", { name: evaluator.name ?? evaluator.slug })}
            description={t("aio.delete_evaluator_body")}
            action={t("aio.delete")}
            loading={del.isPending}
            onConfirm={() => del.mutate({ project_id: project.id, evaluator: evaluator.slug })}
          />
        )}
      </SheetPopup>
    </Sheet>
  );
}

// --- online ----------------------------------------------------------------------------------------------------

function Online({ create, setCreate }: CreateProps) {
  const { env, project } = Route.useRouteContext();
  const lookups = useLookups();
  const q = useOpPages<{ online_evals: OnlineEval[]; next: string | null }>(
    "ai_online_evals.list",
    {
      env_id: env.id,
      limit: 100,
    },
  );
  const rows = q.data?.pages.flatMap((p) => p.online_evals ?? []);
  const [open, setOpen] = useState<OnlineEval | null>(null);
  const [pending, setPending] = useState<Record<string, boolean>>({});
  const enable = (o: OnlineEval, on: boolean) => {
    // optimistic: the switch moves now and rolls back on error (onSettled drops the override)
    setPending({ ...pending, [o.id]: on });
    toggle.mutate({ env_id: env.id, id: o.id, enabled: on });
  };
  const toggle = useOpMutation<OnlineEval, { env_id: string; id: string; enabled: boolean }>(
    "ai_online_evals.update",
    {
      // drop the optimistic value only once the list shows the saved one, so the switch does not flick back
      onSuccess: async (_d, v) => {
        await q.refetch();
        setPending(({ [v.id]: _, ...rest }) => rest);
      },
      onError: (e, v) => {
        setPending(({ [v.id]: _, ...rest }) => rest);
        toast.error(e);
      },
    },
  );
  const canWrite = can(project, "ai:write");
  const columns: Column<OnlineEval>[] = [
    { id: "name", header: t("aio.name"), cell: (o) => o.name ?? o.id },
    {
      id: "enabled",
      header: t("aio.enabled"),
      cell: (o) => (
        <Switch
          aria-label={t("aio.toggle_online", { name: o.name ?? o.id })}
          checked={pending[o.id] ?? !!o.enabled}
          disabled={!canWrite}
          onCheckedChange={(on) => enable(o, on)}
        />
      ),
      className: "w-24",
    },
    {
      id: "rate",
      header: t("aio.sample_rate"),
      numeric: true,
      cell: (o) => `${Math.round((o.sample_rate ?? 0) * 1000) / 10}%`,
    },
    {
      id: "models",
      header: t("aio.models"),
      cell: (o) => (o.models?.length ? o.models.join(", ") : t("aio.all_models")),
      title: (o) => o.models?.join(", "),
    },
    {
      id: "evaluators",
      header: t("aio.evaluators"),
      cell: (o) => (o.evaluator_ids ?? []).map(lookups.evaluatorName).join(", "),
    },
  ];
  return (
    <>
      {q.isError && !rows ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-online-evals"
          label={t("aio.online")}
          columns={columns}
          rows={rows}
          rowKey={(o) => o.id}
          loading={q.isPending}
          onOpen={setOpen}
          rowActions={(o) => [
            canWrite && {
              id: "toggle",
              label: (pending[o.id] ?? o.enabled) ? t("palette.turn_off") : t("palette.turn_on"),
              icon: <Power aria-hidden />,
              onSelect: () => enable(o, !(pending[o.id] ?? o.enabled)),
            },
          ]}
          empty={
            <EmptyState title={t("aio.online_empty")} description={t("aio.online_empty_body")} />
          }
          paging={q}
        />
      )}
      {create && <NewOnline lookups={lookups} onClose={() => setCreate(false)} />}
      <OnlineDrawer online={open} onClose={() => setOpen(null)} />
    </>
  );
}

function NewOnline({
  lookups,
  onClose,
}: {
  lookups: ReturnType<typeof useLookups>;
  onClose: () => void;
}) {
  const { env } = Route.useRouteContext();
  const [name, setName] = useState("");
  const [rate, setRate] = useState("5");
  const [models, setModels] = useState<string[]>([]);
  const [evals, setEvals] = useState<string[]>([]);
  const create = useOpMutation("ai_online_evals.create", {
    onSuccess: () => {
      toast.success(t("aio.saved"));
      onClose();
    },
    onError: (e) => toast.error(e),
  });
  const r = Number(rate);
  const rateBad = !(r > 0 && r <= 100);
  const ready = !!name.trim() && evals.length > 0 && !rateBad;
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="sm:max-w-md">
        <form
          className="contents"
          onSubmit={(e) => {
            e.preventDefault();
            if (!ready) return;
            const ms = [...new Set(models.map((m) => m.trim()).filter(Boolean))];
            create.mutate({
              env_id: env.id,
              name: name.trim(),
              sample_rate: r / 100,
              evaluators: evals,
              ...(ms.length ? { models: ms } : {}),
              enabled: true,
            });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("aio.new_online")}</DialogTitle>
            <DialogDescription>{t("aio.new_online_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("aio.name")}</FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} />
            </Field>
            <Field>
              <FieldLabel>{t("aio.sample_rate_pct")}</FieldLabel>
              <Input
                inputMode="decimal"
                className="w-28"
                value={rate}
                onChange={(e) => setRate(e.target.value)}
              />
              {rateBad && (
                <FieldDescription className="text-destructive-foreground">
                  {t("aio.rate_bad")}
                </FieldDescription>
              )}
            </Field>
            <ModelListField
              label={t("aio.models")}
              value={models}
              onChange={setModels}
              placeholder="chat-fast"
              hint={t("aio.models_hint")}
            />
            <fieldset className="flex flex-col gap-2">
              <legend className="mb-1 font-medium text-body">{t("aio.evaluators")}</legend>
              {lookups.evaluators.map((e) => (
                <Label key={e.id} className="flex font-normal items-center gap-2">
                  <Checkbox
                    checked={evals.includes(e.id)}
                    onCheckedChange={(on) =>
                      setEvals(on ? [...evals, e.id] : evals.filter((x) => x !== e.id))
                    }
                  />
                  {e.name ?? e.slug}
                </Label>
              ))}
            </fieldset>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ready} loading={create.isPending}>
              {t("aio.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

/** Daily mean score and pass rate of results (online eval charts). */
export function dailyScores(results: EvalResult[]) {
  const m = new Map<number, { sum: number; n: number; passed: number; judged: number }>();
  for (const r of results) {
    if (!r.ts) continue;
    const day = Math.floor(new Date(r.ts).getTime() / 86_400_000) * 86_400;
    const c = m.get(day) ?? { sum: 0, n: 0, passed: 0, judged: 0 };
    if (r.score != null) {
      c.sum += r.score;
      c.n++;
    }
    if (r.passed != null) {
      c.judged++;
      if (r.passed) c.passed++;
    }
    m.set(day, c);
  }
  const xs = [...m.keys()].sort((a, b) => a - b);
  return {
    xs,
    ys: [
      xs.map((x) => {
        const c = m.get(x);
        return c?.n ? c.sum / c.n : null;
      }),
      xs.map((x) => {
        const c = m.get(x);
        return c?.judged ? c.passed / c.judged : null;
      }),
    ],
    labels: [t("aio.mean_score"), t("aio.pass_rate")],
  };
}

function OnlineDrawer({ online, onClose }: { online: OnlineEval | null; onClose: () => void }) {
  const { env, project } = Route.useRouteContext();
  const q = useOpQuery<{ results?: EvalResult[] }>(
    "ai_eval_results.list",
    { env_id: env.id, online_eval_id: online?.id ?? "", limit: 200 },
    { enabled: !!online },
  );
  const cols = dailyScores(q.data?.results ?? []);
  return (
    <Sheet open={!!online} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" className="[--sheet-w:36rem]">
        {online && (
          <>
            <SheetHeader>
              <SheetTitle>{online.name ?? online.id}</SheetTitle>
              <SheetDescription>
                {t("aio.online_drawer_body", {
                  rate: `${Math.round((online.sample_rate ?? 0) * 1000) / 10}%`,
                })}
              </SheetDescription>
            </SheetHeader>
            <SheetBody className="flex flex-col gap-6">
              {q.isError ? (
                <QueryError error={q.error} retry={() => q.refetch()} className="" />
              ) : q.isPending ? (
                <ChartSkeleton height={200} />
              ) : cols.xs.length === 0 ? (
                <EmptyState variant="no-results" title={t("aio.online_no_results")} />
              ) : (
                <ChartFrame
                  label={t("aio.online_chart")}
                  title={t("aio.online_chart")}
                  timeZone={project.timezone}
                  summary={t("aio.online_summary", { n: q.data?.results?.length ?? 0 })}
                  table={() => (
                    <DataTable
                      caption={t("aio.online_chart")}
                      columns={["", t("aio.mean_score"), t("aio.pass_rate")]}
                      rows={cols.xs.map((x, i) => [
                        new Date(x * 1000).toISOString().slice(0, 10),
                        cols.ys[0][i]?.toFixed(2),
                        cols.ys[1][i] == null ? null : `${Math.round((cols.ys[1][i] ?? 0) * 100)}%`,
                      ])}
                    />
                  )}
                >
                  {(describedBy) => (
                    <TimeSeries
                      cols={cols}
                      height={200}
                      label={t("aio.online_chart")}
                      describedBy={describedBy}
                      interval="day"
                      timeZone={project.timezone}
                      format={(n) => n.toFixed(2)}
                    />
                  )}
                </ChartFrame>
              )}
              <ul className="flex flex-col divide-y rounded-xl border">
                {(q.data?.results ?? []).slice(0, 20).map((r, i) => (
                  // biome-ignore lint/suspicious/noArrayIndexKey: results have no id
                  <li key={i} className="flex min-w-0 items-center gap-3 px-3 py-2">
                    <span className="min-w-0 flex-1 truncate" title={r.output}>
                      {r.output || r.reason || "—"}
                    </span>
                    <StatusBadge
                      tone={
                        r.error
                          ? "error"
                          : r.passed === false
                            ? "error"
                            : r.passed
                              ? "success"
                              : "neutral"
                      }
                      label={r.error ? t("aio.failed") : r.score != null ? r.score.toFixed(2) : "—"}
                    />
                    <Ago iso={r.ts} className="text-meta text-muted-foreground" />
                  </li>
                ))}
              </ul>
            </SheetBody>
          </>
        )}
      </SheetPopup>
    </Sheet>
  );
}
