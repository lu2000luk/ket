// SQL editor (08 §2.5 `/sql`, 02 §10.7, §10.9, 11 §13): KetQL or the backend's raw SQL over the env's `ket_sql` views with schema
// browser and completion (sql.schema, sql.column_values), estimate, async run with progress and cancel
// (sql.query async → sql.query_result / sql.query_cancel), translated SQL, history, CSV/JSON download, typed
// `{name:Type}` params and KetQL variables, table or chart, and saved SQL insights / views (insights.*).
// `?insight=ins_…` opens a saved one, so the insights list can link here. The dialect toggle offers KetQL and the
// active backend's raw dialect only (`sql.schema` → `dialect`); a saved raw query of another backend (after
// `ket migrate`) opens as KetQL under a `needs_rewrite` banner.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import {
  CircleAlert,
  Download,
  Ellipsis,
  Gauge,
  Play,
  Save,
  Square,
  Trash2,
  TriangleAlert,
} from "lucide-react";
import { lazy, Suspense, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { PageHeader } from "@/components/page";
import { isMac } from "@/components/shell/hotkeys";
import { HistoryList, SavedList, SchemaBrowser } from "@/components/sql/panels";
import { ResultsTable } from "@/components/sql/results-table";
import { SaveDialog, type SaveValues } from "@/components/sql/save-dialog";
import type { EditorHandle } from "@/components/sql/sql-editor";
import { NoAccess } from "@/components/states";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Kbd } from "@/components/ui/kbd";
import { Label } from "@/components/ui/label";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Progress } from "@/components/ui/progress";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { Spinner } from "@/components/ui/spinner";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { ApiError, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import {
  activeDialect,
  asDialect,
  DIALECT_LABEL,
  type Dialect,
  defaultViz,
  editorDialect,
  type HistoryRun,
  type Insight,
  isNumericType,
  isSqlInsight,
  needsRewrite,
  type QueryHandle,
  queryParams,
  queryVariables,
  rawRunnable,
  type SqlInsightQuery,
  type SqlResult,
  type SqlSchema,
  saveFile,
  sqlInput,
  type Variables,
  type Viz,
} from "@/lib/sql";
import { errorMessage, toast } from "@/lib/toast";

// Monaco and uPlot stay lazy chunks loaded by this route only (08 §2.4, §2.2)
const SqlEditor = lazy(() => import("@/components/sql/sql-editor"));
const ResultChart = lazy(() => import("@/components/sql/result-chart"));

/** Async run knobs: the first answer waits `waitMs` server side, then the handle is polled every `pollMs`. */
export const sqlTiming = { waitMs: 2000, pollMs: 500 };

const INTERVALS = ["minute", "hour", "day", "week", "month", "year"] as const;
const intervalLabel = (i: (typeof INTERVALS)[number]) => t(`sql.interval_${i}`);
const DEFAULT_QUERY =
  "SELECT event, count() AS n\nFROM events\nWHERE timestamp >= now() - INTERVAL 7 DAY\nGROUP BY event\nORDER BY n DESC\nLIMIT 100";

export const Route = createFileRoute("/$org/$project/$env/sql")({
  validateSearch: (s: Record<string, unknown>): { insight?: string } =>
    typeof s.insight === "string" && s.insight.startsWith("ins_") ? { insight: s.insight } : {},
  component: SqlPage,
});

type RunState =
  | { status: "idle" }
  | { status: "running"; queryId?: string; progress?: QueryHandle["progress"] }
  | { status: "done"; result: SqlResult }
  | { status: "error"; error: unknown }
  | { status: "cancelled" };

type Estimate = { rows: number; marks: number; parts: number };
type Translated = { sql: string; params: Record<string, unknown>; referenced_views: string[] };

interface Draft {
  query: string;
  dialect: Dialect;
}

const draftKey = (envId: string) => `ket:sql:draft:${envId}`;
function readDraft(envId: string): Draft | null {
  try {
    const d = JSON.parse(localStorage.getItem(draftKey(envId)) ?? "null");
    return d && typeof d.query === "string"
      ? { query: d.query, dialect: asDialect(d.dialect) }
      : null;
  } catch {
    return null;
  }
}
function writeDraft(envId: string, d: Draft) {
  try {
    localStorage.setItem(draftKey(envId), JSON.stringify(d));
  } catch {
    // private mode / blocked storage: the draft is a convenience only
  }
}

const wait = (ms: number, signal: AbortSignal) =>
  new Promise<void>((resolve, reject) => {
    const id = setTimeout(resolve, ms);
    signal.addEventListener("abort", () => {
      clearTimeout(id);
      reject(new DOMException("aborted", "AbortError"));
    });
  });

function SqlPage() {
  const { project, env } = Route.useRouteContext();
  if (!can(project, "sql:read")) return <NoAccess />;
  // sql.query / sql.download refuse raw rows without pii:read; say so instead of a page whose every run fails
  if (!can(project, "pii:read")) return <NoAccess description={t("sql.no_pii")} />;
  return <SqlWorkspace key={env.id} />;
}

function SqlWorkspace() {
  const { project, env } = Route.useRouteContext();
  const search = Route.useSearch();
  const navigate = useNavigate({ from: Route.fullPath });
  const api = useApi();
  const qc = useQueryClient();
  const envId = env.id;

  const [initial] = useState(() => readDraft(envId));
  const [query, setQuery] = useState(initial?.query ?? DEFAULT_QUERY);
  // the dialect as stored (draft, saved query, history); `dialect` below is what the editor runs it as
  const [stored, setDialect] = useState<Dialect>(initial?.dialect ?? "ketql");
  const schemaQ = useOpQuery<SqlSchema>("sql.schema", { env_id: envId }, { staleTime: 5 * 60_000 });
  const active = activeDialect(schemaQ.data);
  const dialect = editorDialect(stored, active);
  const rawLabel = DIALECT_LABEL[active];
  const [params, setParams] = useState<Record<string, string>>({});
  const [variables, setVariables] = useState<Variables>({});
  const [viz, setViz] = useState<Viz>({ type: "table" });
  const [current, setCurrent] = useState<Insight | null>(null);
  const [run, setRun] = useState<RunState>({ status: "idle" });
  const [estimateAt, setEstimate] = useState<(Estimate & { key: string }) | null>(null);
  const [translatedAt, setTranslated] = useState<(Translated & { key: string }) | null>(null);
  const [aux, setAux] = useState<{ busy?: "estimate" | "translate" | "download"; error?: unknown }>(
    {},
  );
  const [saveOpen, setSaveOpen] = useState(false);
  const [deleteOpen, setDeleteOpen] = useState(false);
  const [tab, setTab] = useState<string>("schema");
  const [resultTab, setResultTab] = useState<string>("table");

  const editor = useRef<EditorHandle | null>(null);
  const runCtl = useRef<AbortController | null>(null);
  // the ClickHouse query of the run in flight, killed when the run is superseded or the page goes away
  const runId = useRef<string | null>(null);
  const stopRun = useCallback(() => {
    runCtl.current?.abort();
    const id = runId.current;
    runId.current = null;
    if (id) api.op("sql.query_cancel", { env_id: envId, query_id: id }).catch(() => {});
  }, [api, envId]);
  useEffect(() => stopRun, [stopRun]);

  useEffect(() => {
    const id = setTimeout(() => writeDraft(envId, { query, dialect: stored }), 500);
    return () => clearTimeout(id);
  }, [envId, query, stored]);

  /** Outside edits (saved query, history, new) go to the editor imperatively; typing only flows out. */
  const setText = useCallback((q: string) => {
    setQuery(q);
    editor.current?.setText(q);
  }, []);

  // a saved query from the URL (deep link or the Saved panel)
  const insightQ = useOpQuery<Insight>(
    "insights.get",
    { project_id: project.id, id: search.insight ?? "" },
    { enabled: !!search.insight },
  );
  const loaded = insightQ.data;
  useEffect(() => {
    if (!loaded || !search.insight || loaded.id !== search.insight || !isSqlInsight(loaded)) return;
    const q = loaded.query;
    setCurrent(loaded);
    setText(q.query);
    setDialect(asDialect(q.dialect));
    setParams(
      Object.fromEntries(Object.entries(q.params ?? {}).map(([k, v]) => [k, v.default ?? ""])),
    );
    const v = q.viz?.type === "line" || q.viz?.type === "bar" ? q.viz : { type: "table" as const };
    setViz(v);
    setResultTab(v.type === "table" ? "table" : "chart");
  }, [loaded, search.insight, setText]);

  const paramDefs = useMemo(() => queryParams(query), [query]);
  const usedVars = useMemo(
    () => (dialect === "ketql" ? queryVariables(query) : []),
    [query, dialect],
  );
  const input = useCallback(
    () =>
      sqlInput(envId, { query, dialect, params, variables: dialect === "ketql" ? variables : {} }),
    [envId, query, dialect, params, variables],
  );
  // estimate and translation describe the input they ran on; an edit hides them
  const inputKey = JSON.stringify(input());

  const marker = useMemo(() => {
    if (run.status !== "error" || !(run.error instanceof ApiError)) return null;
    const { line, column } = run.error.details as { line?: unknown; column?: unknown };
    return typeof line === "number"
      ? { line, column: typeof column === "number" ? column : 1, message: run.error.message }
      : null;
  }, [run]);

  async function runQuery(refresh = false) {
    if (!query.trim()) return;
    stopRun();
    const ctl = new AbortController();
    runCtl.current = ctl;
    const { signal } = ctl;
    setRun({ status: "running" });
    try {
      // not aborted with the run: a run cancelled during the first wait still learns its query_id to kill it
      let res = await api.op<SqlResult | QueryHandle>("sql.query", {
        ...input(),
        async: true,
        wait_ms: sqlTiming.waitMs,
        ...(refresh ? { refresh: true } : {}),
      });
      if (signal.aborted) {
        if (!("columns" in res) && res.status === "running")
          api.op("sql.query_cancel", { env_id: envId, query_id: res.query_id }).catch(() => {});
        return;
      }
      let result: SqlResult | null = null;
      while (!result) {
        if ("columns" in res) {
          result = res;
          break;
        }
        const h = res as QueryHandle;
        if (h.status === "done" && h.result) {
          result = h.result;
          break;
        }
        if (h.status === "failed")
          throw new ApiError(
            422,
            h.error?.code ?? "query_failed",
            h.error?.message ?? t("error.unknown"),
            h.error?.details ?? {},
          );
        if (h.status === "cancelled") {
          if (!signal.aborted) setRun({ status: "cancelled" });
          return;
        }
        if (signal.aborted) return;
        runId.current = h.query_id;
        setRun({ status: "running", queryId: h.query_id, progress: h.progress });
        await wait(sqlTiming.pollMs, signal);
        res = await api.op<QueryHandle>(
          "sql.query_result",
          { env_id: envId, query_id: h.query_id },
          { signal },
        );
      }
      if (signal.aborted) return;
      setRun({ status: "done", result });
      if (viz.type !== "table" && !result.columns.some((c) => c.name === viz.x))
        setViz({ type: "table" });
    } catch (e) {
      if (signal.aborted) return;
      setRun({ status: "error", error: e });
    } finally {
      if (runCtl.current === ctl) {
        runCtl.current = null;
        runId.current = null;
      }
      void qc.invalidateQueries({ queryKey: ["sql.history"] });
    }
  }

  async function cancel() {
    const id = runId.current;
    runId.current = null;
    runCtl.current?.abort();
    setRun({ status: "cancelled" });
    if (id) {
      try {
        await api.op("sql.query_cancel", { env_id: envId, query_id: id });
      } catch (e) {
        toast.error(e);
      }
    }
  }

  async function aside<T>(kind: "estimate" | "translate" | "download", f: () => Promise<T>) {
    setAux({ busy: kind });
    try {
      await f();
      setAux({});
    } catch (e) {
      setAux({ error: e });
    }
  }

  const doEstimate = () =>
    aside("estimate", async () =>
      setEstimate({ ...(await api.op<Estimate>("sql.estimate", input())), key: inputKey }),
    );
  const doTranslate = () =>
    aside("translate", async () => {
      setTranslated({ ...(await api.op<Translated>("sql.translate", input())), key: inputKey });
      setResultTab("sql");
    });
  const doDownload = (format: "csv" | "json") =>
    aside("download", async () => {
      const r = await api.op<{
        content: string;
        content_type?: string;
        truncated: boolean;
        rows: number;
      }>("sql.download", { ...input(), format });
      const base = (current?.view_name || current?.name || "ket-sql").replace(/[^\w.-]+/g, "_");
      saveFile(
        r.content,
        r.content_type ?? (format === "csv" ? "text/csv" : "application/json"),
        `${base}.${format}`,
      );
      if (r.truncated) toast.success(t("sql.download_truncated", { n: formatNumber(r.rows) }));
      void qc.invalidateQueries({ queryKey: ["sql.history"] });
    });

  const create = useOpMutation<Insight>("insights.create");
  const update = useOpMutation<Insight>("insights.update");
  const remove = useOpMutation("insights.delete");

  function savedQuery(): SqlInsightQuery {
    const types = Object.fromEntries(paramDefs.map((p) => [p.name, p.type]));
    return {
      kind: "sql",
      dialect,
      query,
      ...(paramDefs.length
        ? {
            params: Object.fromEntries(
              paramDefs.map((p) => [
                p.name,
                { type: types[p.name], default: params[p.name] ?? "" },
              ]),
            ),
          }
        : {}),
      viz,
      ...(current && isSqlInsight(current) && current.query.transform
        ? { transform: current.query.transform }
        : {}),
    };
  }

  function save(v: SaveValues) {
    const body = {
      project_id: project.id,
      name: v.name,
      description: v.description,
      query: savedQuery(),
      view_name: dialect === "ketql" ? v.view_name : "",
    };
    const done = (i: Insight) => {
      setSaveOpen(false);
      setCurrent(i);
      qc.setQueryData(["insights.get", { project_id: project.id, id: i.id }], i);
      toast.success(t("sql.saved_toast", { name: i.name }));
      if (search.insight !== i.id) void navigate({ search: { insight: i.id } });
    };
    if (current && !v.asNew) update.mutate({ ...body, id: current.id }, { onSuccess: done });
    else create.mutate(body, { onSuccess: done });
  }

  function del() {
    if (!current) return;
    remove.mutate(
      { project_id: project.id, id: current.id },
      {
        onSuccess: () => {
          setDeleteOpen(false);
          toast.success(t("sql.deleted_toast", { name: current.name }));
          setCurrent(null);
          void navigate({ search: {} });
        },
        onError: (e) => toast.error(e),
      },
    );
  }

  function openSaved(i: Insight) {
    if (i.id === search.insight && loaded?.id === i.id && isSqlInsight(loaded)) {
      // same insight again: reload its text
      setCurrent(loaded);
      setText(loaded.query.query);
      return;
    }
    void navigate({ search: { insight: i.id } });
  }

  function newQuery() {
    setCurrent(null);
    setText("");
    setParams({});
    setViz({ type: "table" });
    setRun({ status: "idle" });
    void navigate({ search: {} });
    editor.current?.focus();
  }

  function openRun(r: HistoryRun) {
    setText(r.query);
    setDialect(asDialect(r.dialect));
    editor.current?.focus();
  }

  const estimate = estimateAt?.key === inputKey ? estimateAt : null;
  const translated = translatedAt?.key === inputKey ? translatedAt : null;
  const canWrite = can(project, "insights:write");
  const running = run.status === "running";
  const result = run.status === "done" ? run.result : null;
  const chartViz =
    viz.type === "table" && result ? defaultViz(result.columns) : viz.type !== "table" ? viz : null;

  return (
    <div className="flex min-h-0 flex-col gap-4 p-6 lg:flex-row">
      <aside className="flex w-full shrink-0 flex-col gap-2 lg:w-72" aria-label={t("sql.side")}>
        <Tabs value={tab} onValueChange={(v) => setTab(String(v))}>
          <TabsList className="w-full">
            <TabsTab value="schema">{t("sql.schema")}</TabsTab>
            <TabsTab value="saved">{t("sql.saved")}</TabsTab>
            <TabsTab value="history">{t("sql.history")}</TabsTab>
          </TabsList>
          <TabsPanel value="schema">
            <SchemaBrowser
              schema={schemaQ.data}
              error={schemaQ.error ?? undefined}
              retry={() => schemaQ.refetch()}
              envId={envId}
              onInsert={(text) => editor.current?.insert(text)}
            />
          </TabsPanel>
          <TabsPanel value="saved">
            {can(project, "insights:read") ? (
              <SavedList
                projectId={project.id}
                current={current?.id}
                active={active}
                onOpen={openSaved}
              />
            ) : (
              <NoAccess />
            )}
          </TabsPanel>
          <TabsPanel value="history">
            <HistoryList envId={envId} onOpen={openRun} />
          </TabsPanel>
        </Tabs>
      </aside>

      <section className="flex min-w-0 flex-1 flex-col gap-3" aria-labelledby="sql-title">
        <PageHeader
          title={
            <>
              {current ? current.name : t("sql.title")}
              {current?.view_name && (
                <Badge variant="outline" className="ms-2 align-middle font-mono">
                  {t("sql.view_badge", { name: current.view_name })}
                </Badge>
              )}
            </>
          }
          description={current?.description ?? undefined}
          actions={
            <div className="flex flex-wrap items-center gap-2">
              <SegmentedControl role="group" aria-label={t("sql.dialect")}>
                {(["ketql", active] as const).map((d) => (
                  <SegmentedControlItem
                    key={d}
                    aria-pressed={dialect === d}
                    data-pressed={dialect === d ? "" : undefined}
                    disabled={d !== "ketql" && !rawRunnable(active)}
                    onClick={() => setDialect(d)}
                  >
                    {DIALECT_LABEL[d]}
                  </SegmentedControlItem>
                ))}
              </SegmentedControl>
              <Button variant="outline" onClick={newQuery}>
                {t("sql.new")}
              </Button>
              {canWrite && (
                <Button
                  variant="outline"
                  onClick={() => setSaveOpen(true)}
                  disabled={!query.trim()}
                >
                  <Save aria-hidden />
                  {current ? t("sql.save") : t("sql.save_ellipsis")}
                </Button>
              )}
              {canWrite && current && (
                // destructive actions live in the ⋯ menu (DESIGN.md update), not as loose red buttons
                <Menu>
                  <MenuTrigger
                    render={<Button variant="outline" size="icon" aria-label={t("sql.more")} />}
                  >
                    <Ellipsis aria-hidden />
                  </MenuTrigger>
                  <MenuPopup align="end">
                    <MenuItem variant="destructive" onClick={() => setDeleteOpen(true)}>
                      <Trash2 aria-hidden />
                      {t("sql.delete")}
                    </MenuItem>
                  </MenuPopup>
                </Menu>
              )}
            </div>
          }
        />
        {search.insight && insightQ.isError && (
          <Alert variant="error">
            <CircleAlert aria-hidden />
            <AlertTitle>{t("sql.open_failed")}</AlertTitle>
            <AlertDescription>{errorMessage(insightQ.error)}</AlertDescription>
          </Alert>
        )}
        {loaded && search.insight === loaded.id && !isSqlInsight(loaded) && (
          <Alert variant="warning">
            <CircleAlert aria-hidden />
            <AlertTitle>{t("sql.not_sql")}</AlertTitle>
          </Alert>
        )}
        {current && isSqlInsight(current) && needsRewrite(current, active) && (
          <Alert variant="warning">
            <TriangleAlert aria-hidden />
            <AlertTitle>{t("sql.needs_rewrite_title")}</AlertTitle>
            <AlertDescription>
              {t("sql.needs_rewrite_body", {
                from: DIALECT_LABEL[current.query.dialect],
                to: rawLabel,
              })}
            </AlertDescription>
          </Alert>
        )}

        <div className="h-72 overflow-hidden rounded-md border">
          <Suspense fallback={<Skeleton className="h-full w-full" />}>
            <SqlEditor
              value={query}
              onChange={setQuery}
              // a second Ctrl/Cmd+Enter while running is a no-op, not a second ClickHouse query
              onRun={() => {
                if (!running) void runQuery();
              }}
              schema={schemaQ.data}
              dialect={dialect}
              active={active}
              error={marker}
              label={t("sql.editor")}
              onReady={(h) => {
                editor.current = h;
              }}
            />
          </Suspense>
        </div>
        <p className="-mt-1 text-muted-foreground text-xs">
          {t("sql.tab_hint", { keys: isMac() ? "Ctrl+Shift+M" : "Ctrl+M" })}
        </p>

        {(paramDefs.length > 0 || usedVars.length > 0) && (
          <fieldset className="flex flex-wrap items-end gap-3 rounded-md border p-3">
            <legend className="px-1 text-muted-foreground text-sm">{t("sql.inputs")}</legend>
            {paramDefs.map((p) => (
              <Field key={p.name} className="w-48 min-w-0">
                <FieldLabel className="min-w-0 flex-wrap">
                  <span className="break-all font-mono">{p.name}</span>
                  <span className="break-all text-muted-foreground text-xs">{p.type}</span>
                </FieldLabel>
                <Input
                  size="sm"
                  value={params[p.name] ?? ""}
                  onChange={(e) => setParams((s) => ({ ...s, [p.name]: e.target.value }))}
                />
              </Field>
            ))}
            {usedVars.includes("date_from") && (
              <Field className="w-44">
                <FieldLabel>{t("sql.date_from")}</FieldLabel>
                <Input
                  size="sm"
                  type="date"
                  value={variables.date_from ?? ""}
                  onChange={(e) => setVariables((s) => ({ ...s, date_from: e.target.value }))}
                />
              </Field>
            )}
            {usedVars.includes("date_to") && (
              <Field className="w-44">
                <FieldLabel>{t("sql.date_to")}</FieldLabel>
                <Input
                  size="sm"
                  type="date"
                  value={variables.date_to ?? ""}
                  onChange={(e) => setVariables((s) => ({ ...s, date_to: e.target.value }))}
                />
              </Field>
            )}
            {usedVars.includes("interval") && (
              <Field className="w-36">
                <FieldLabel>{t("sql.interval")}</FieldLabel>
                <Select
                  items={INTERVALS.map((i) => ({ value: i, label: intervalLabel(i) }))}
                  value={variables.interval ?? "day"}
                  onValueChange={(v) => setVariables((s) => ({ ...s, interval: String(v) }))}
                >
                  <SelectTrigger size="sm" aria-label={t("sql.interval")}>
                    <SelectValue />
                  </SelectTrigger>
                  <SelectPopup>
                    {INTERVALS.map((i) => (
                      <SelectItem key={i} value={i}>
                        {intervalLabel(i)}
                      </SelectItem>
                    ))}
                  </SelectPopup>
                </Select>
              </Field>
            )}
          </fieldset>
        )}

        <div
          className="flex flex-wrap items-center gap-2"
          role="toolbar"
          aria-label={t("sql.actions")}
        >
          {running ? (
            <Button variant="destructive" onClick={() => void cancel()}>
              <Square aria-hidden />
              {t("sql.cancel")}
            </Button>
          ) : (
            <Button onClick={() => void runQuery()} disabled={!query.trim()}>
              <Play aria-hidden />
              {t("sql.run")}
              <Kbd className="ms-1">{isMac() ? "⌘ ↵" : "Ctrl ↵"}</Kbd>
            </Button>
          )}
          <Button
            variant="outline"
            onClick={() => void runQuery(true)}
            disabled={running || !query.trim()}
          >
            {t("sql.run_fresh")}
          </Button>
          <Button
            variant="outline"
            onClick={doEstimate}
            disabled={!query.trim()}
            loading={aux.busy === "estimate"}
          >
            <Gauge aria-hidden />
            {t("sql.estimate")}
          </Button>
          <Button
            variant="outline"
            onClick={doTranslate}
            disabled={!query.trim()}
            loading={aux.busy === "translate"}
          >
            {t("sql.translate", { dialect: rawLabel })}
          </Button>
          <Menu>
            <MenuTrigger
              render={
                <Button
                  variant="outline"
                  disabled={!query.trim()}
                  loading={aux.busy === "download"}
                />
              }
            >
              <Download aria-hidden />
              {t("sql.download")}
            </MenuTrigger>
            <MenuPopup>
              <MenuItem onClick={() => doDownload("csv")}>{t("sql.download_csv")}</MenuItem>
              <MenuItem onClick={() => doDownload("json")}>{t("sql.download_json")}</MenuItem>
            </MenuPopup>
          </Menu>
          {estimate && (
            <span className="text-muted-foreground text-sm" role="status">
              {t("sql.estimate_result", {
                rows: formatNumber(estimate.rows),
                marks: formatNumber(estimate.marks),
                parts: formatNumber(estimate.parts),
              })}
            </span>
          )}
        </div>
        {aux.error != null && (
          <p role="alert" className="text-destructive-foreground text-sm">
            {errorMessage(aux.error)}
          </p>
        )}

        <RunStatus run={run} rawLabel={rawLabel} />

        <Tabs value={resultTab} onValueChange={(v) => setResultTab(String(v))}>
          <TabsList>
            <TabsTab value="table">{t("sql.tab_table")}</TabsTab>
            <TabsTab value="chart">{t("sql.tab_chart")}</TabsTab>
            <TabsTab value="sql">{t("sql.tab_sql", { dialect: rawLabel })}</TabsTab>
          </TabsList>
          <TabsPanel value="table" className="h-[28rem]">
            {result ? (
              result.columns.length === 0 ? (
                <p className="text-muted-foreground text-sm">{t("sql.no_columns")}</p>
              ) : result.rows.length === 0 ? (
                <p className="text-muted-foreground text-sm">{t("sql.no_rows")}</p>
              ) : (
                <ResultsTable result={result} label={t("sql.results")} />
              )
            ) : (
              <p className="text-muted-foreground text-sm">{t("sql.run_hint")}</p>
            )}
          </TabsPanel>
          <TabsPanel value="chart">
            {result ? (
              <ChartPanel result={result} viz={viz} setViz={setViz} chartViz={chartViz} />
            ) : (
              <p className="text-muted-foreground text-sm">{t("sql.run_hint")}</p>
            )}
          </TabsPanel>
          <TabsPanel value="sql">
            {translated ? (
              <div className="flex flex-col gap-2">
                <pre className="max-h-96 overflow-auto whitespace-pre-wrap rounded-md border bg-muted p-3 font-mono text-xs">
                  {translated.sql}
                </pre>
                <p className="text-muted-foreground text-sm">
                  {t("sql.referenced_views", {
                    views: translated.referenced_views.join(", ") || "—",
                  })}
                </p>
                {Object.keys(translated.params).length > 0 && (
                  <pre className="overflow-auto rounded-md border bg-muted p-3 font-mono text-xs">
                    {JSON.stringify(translated.params, null, 2)}
                  </pre>
                )}
              </div>
            ) : result?.sql ? (
              <pre className="max-h-96 overflow-auto whitespace-pre-wrap rounded-md border bg-muted p-3 font-mono text-xs">
                {result.sql}
              </pre>
            ) : (
              <p className="text-muted-foreground text-sm">
                {t("sql.translate_hint", { dialect: rawLabel })}
              </p>
            )}
          </TabsPanel>
        </Tabs>
      </section>

      <SaveDialog
        open={saveOpen}
        onOpenChange={(o) => {
          setSaveOpen(o);
          if (!o) {
            create.reset();
            update.reset();
          }
        }}
        current={current}
        dialect={dialect}
        onSave={save}
        pending={create.isPending || update.isPending}
        error={create.error ?? update.error}
      />
      <AlertDialog open={deleteOpen} onOpenChange={setDeleteOpen}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>
              {t("sql.delete_title", { name: current?.name ?? "" })}
            </AlertDialogTitle>
            <AlertDialogDescription>
              {current?.view_name
                ? t("sql.delete_view_body", { name: current.view_name })
                : t("sql.delete_body")}
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button variant="destructive" onClick={del} loading={remove.isPending}>
              {t("sql.delete")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </div>
  );
}

function RunStatus({ run, rawLabel }: { run: RunState; rawLabel: string }) {
  if (run.status === "running") {
    const p = run.progress;
    const pct = p?.fraction != null ? Math.round(p.fraction * 100) : null;
    return (
      <div className="flex items-center gap-3">
        <Spinner aria-hidden />
        {/* announced once; the row counts beside it change on every poll and would chatter */}
        <span className="sr-only" role="status">
          {t("sql.running")}
        </span>
        <span className="text-sm" aria-hidden>
          {p?.read_rows != null
            ? t("sql.progress", {
                rows: formatNumber(p.read_rows),
                total: formatNumber(p.total_rows_approx ?? 0),
              })
            : t("sql.running")}
        </span>
        {pct != null && <Progress value={pct} className="w-48" aria-label={t("sql.running")} />}
      </div>
    );
  }
  if (run.status === "cancelled")
    return (
      <p className="text-muted-foreground text-sm" role="status">
        {t("sql.cancelled")}
      </p>
    );
  if (run.status === "error")
    return (
      <Alert variant="error">
        <CircleAlert aria-hidden />
        <AlertTitle>{t("sql.failed")}</AlertTitle>
        <AlertDescription>
          <p className="whitespace-pre-wrap font-mono text-xs">{errorMessage(run.error)}</p>
          {run.error instanceof ApiError && run.error.code === "invalid_input" && (
            <p className="text-sm">{t("sql.raw_hint", { dialect: rawLabel })}</p>
          )}
        </AlertDescription>
      </Alert>
    );
  if (run.status === "done") {
    const m = run.result.meta;
    return (
      <p
        className="flex flex-wrap items-center gap-x-3 gap-y-1 text-muted-foreground text-sm"
        role="status"
      >
        <span>{t("sql.n_rows", { n: formatNumber(run.result.rows.length) })}</span>
        {m.query_ms != null && <span>{m.query_ms} ms</span>}
        {m.rows_read != null && <span>{t("sql.rows_read", { n: formatNumber(m.rows_read) })}</span>}
        {m.bytes_read != null && (
          <span>{t("sql.bytes_read", { n: formatNumber(m.bytes_read) })}</span>
        )}
        {m.cached && <Badge variant="secondary">{t("sql.cached")}</Badge>}
        {m.truncated && (
          <Badge variant="warning">
            {t("sql.truncated", { n: formatNumber(m.row_limit ?? run.result.rows.length) })}
          </Badge>
        )}
      </p>
    );
  }
  return null;
}

function ChartPanel({
  result,
  viz,
  setViz,
  chartViz,
}: {
  result: SqlResult;
  viz: Viz;
  setViz(v: Viz): void;
  chartViz: Viz | null;
}) {
  const numeric = result.columns.filter((c) => isNumericType(c.type)).map((c) => c.name);
  const active = viz.type === "table" ? chartViz : viz;
  const pick = (patch: Partial<Viz>) => {
    const base = active ?? { type: "line" as const, x: result.columns[0]?.name, y: [] };
    setViz({ ...base, type: base.type === "table" ? "line" : base.type, ...patch });
  };
  const TYPES = [
    { value: "line", label: t("sql.chart_line") },
    { value: "bar", label: t("sql.chart_bar") },
  ];
  const X = result.columns.map((c) => ({ value: c.name, label: c.name }));
  return (
    <div className="flex flex-col gap-3">
      <div className="flex flex-wrap items-end gap-3">
        <Field className="w-32">
          <FieldLabel>{t("sql.chart_type")}</FieldLabel>
          <Select
            items={TYPES}
            value={active?.type ?? "line"}
            onValueChange={(v) => pick({ type: v === "bar" ? "bar" : "line" })}
          >
            <SelectTrigger size="sm" aria-label={t("sql.chart_type")}>
              <SelectValue />
            </SelectTrigger>
            <SelectPopup>
              {TYPES.map((o) => (
                <SelectItem key={o.value} value={o.value}>
                  {o.label}
                </SelectItem>
              ))}
            </SelectPopup>
          </Select>
        </Field>
        <Field className="w-48">
          <FieldLabel>{t("sql.chart_x")}</FieldLabel>
          <Select items={X} value={active?.x ?? ""} onValueChange={(v) => pick({ x: String(v) })}>
            <SelectTrigger size="sm" aria-label={t("sql.chart_x")}>
              <SelectValue />
            </SelectTrigger>
            <SelectPopup>
              {X.map((o) => (
                <SelectItem key={o.value} value={o.value}>
                  {o.label}
                </SelectItem>
              ))}
            </SelectPopup>
          </Select>
        </Field>
        <fieldset className="flex flex-wrap items-center gap-3">
          <legend className="mb-1 font-medium text-sm">{t("sql.chart_y")}</legend>
          {numeric.map((n) => (
            <Label key={n} className="flex items-center gap-1.5 font-mono text-sm">
              <Checkbox
                checked={active?.y?.includes(n) ?? false}
                onCheckedChange={(on) => {
                  const y = active?.y ?? [];
                  pick({ y: on ? [...y.filter((v) => v !== n), n] : y.filter((v) => v !== n) });
                }}
              />
              {n}
            </Label>
          ))}
        </fieldset>
        {viz.type !== "table" && (
          <Button variant="ghost" size="sm" onClick={() => setViz({ type: "table" })}>
            {t("sql.chart_reset")}
          </Button>
        )}
      </div>
      {active?.x && active.y && active.y.length > 0 ? (
        <Suspense fallback={<Skeleton className="h-[300px] w-full" />}>
          <ResultChart
            result={result}
            viz={active}
            label={t("sql.chart_label", { y: active.y.join(", "), x: active.x })}
          />
        </Suspense>
      ) : (
        <p className="text-muted-foreground text-sm">{t("sql.chart_hint")}</p>
      )}
    </div>
  );
}
