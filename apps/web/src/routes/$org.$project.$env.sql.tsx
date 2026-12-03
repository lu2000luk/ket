// SQL editor (08 §2.5 `/sql`, 02 §10.7, §10.9), laid out as a workbench: the schema / saved / history panel on the
// left, the editor panel (dialect, estimate, translate, download, run) and the result panel (table, chart, SQL, run
// facts) on the right (11 §13). KetQL or the backend's raw SQL over the env's `ket_sql` views with schema
// browser and completion (sql.schema, sql.column_values), estimate, async run with progress and cancel
// (sql.query async → sql.query_result / sql.query_cancel), translated SQL, history, CSV/JSON download, typed
// `{name:Type}` params and KetQL variables, table or chart, and saved SQL insights / views (insights.*).
// `?insight=ins_…` opens a saved one, so the insights list can link here. The dialect toggle offers KetQL and the
// active backend's raw dialect only (`sql.schema` → `dialect`); a saved raw query of another backend (after
// `ket migrate`) opens as KetQL under a `needs_rewrite` banner. "Builder | SQL" tabs (15 §7.4–§7.7): the Builder tab
// edits a query builder state (`components/sql/query-builder.tsx`), each change builds it (`sql.build`, debounced) and
// previews it (≤ 100 rows, cancelled by the next change); switching to SQL opens the built KetQL, switching back
// reads the SQL with `sql.unbuild` (kept as is when unchanged) or shows it read-only with the first reason it does
// not fit. A saved SQL insight made in the builder keeps its `builder` state and opens on the Builder tab.

import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import {
  ChevronDown,
  CircleAlert,
  Code,
  Download,
  Ellipsis,
  FilePlus2,
  Gauge,
  LayoutDashboard,
  Play,
  RefreshCw,
  Save,
  Square,
  Trash2,
  TriangleAlert,
  WandSparkles,
} from "lucide-react";
import {
  lazy,
  type ReactNode,
  type RefObject,
  Suspense,
  useCallback,
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
} from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { CreateWithAgent } from "@/components/agent/create-with-agent";
import { WORKSPACE_PROPOSE } from "@/components/agent/parts";
import { useRegisterPageWorkspace } from "@/components/agent/workspace";
import {
  AddToDashboardDialog,
  type DashboardCandidate,
} from "@/components/dashboards/add-to-dashboard";
import { ExportMenu } from "@/components/exports/export-menu";
import { EntityIconButton } from "@/components/icons/icon-picker";
import { FilterList } from "@/components/insights/filters";
import { KindLabel } from "@/components/insights/kinds";
import { useVocab } from "@/components/insights/vocab";
import { kindOptions } from "@/components/kind-label";
import { BuilderLayout, Page, PageHeader, Panel } from "@/components/page";
import { isMac } from "@/components/shell/hotkeys";
import {
  type AssistDialect,
  AssistMenu,
  type AssistTask,
  BuilderAskBar,
  EditorAssistPanel,
  useSqlAssist,
  WorkspaceProposalPreview,
} from "@/components/sql/assist";
import { HistoryList, SavedList, SchemaBrowser } from "@/components/sql/panels";
import { BuilderConfig } from "@/components/sql/query-builder";
import { ResultsTable } from "@/components/sql/results-table";
import { SaveDialog, type SaveValues } from "@/components/sql/save-dialog";
import { ChartControls, SqlChart, vizLabel } from "@/components/sql/sql-chart";
import type { EditorHandle } from "@/components/sql/sql-editor";
import { NoAccess } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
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
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Kbd } from "@/components/ui/kbd";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { Progress } from "@/components/ui/progress";
import {
  Select,
  SelectIconValue,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { Spinner } from "@/components/ui/spinner";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { shortcutText } from "@/lib/actions";
import { ApiError, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { type ExportTarget, withoutEnv } from "@/lib/exports";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { editorContext, schemaLines, useInsertTarget } from "@/lib/insert-target";
import { usePageActions } from "@/lib/page-actions";
import {
  type BuilderState,
  type Built,
  builderTiming,
  defaultState,
  HEAVY_ROWS,
  previewQuery,
  type Relation,
  readyState,
  stubVariables,
  type Unbuilt,
} from "@/lib/query-builder";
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
  VIZ_TYPES,
  type Viz,
  vizFits,
  vizKey,
  vizReady,
} from "@/lib/sql";
import { errorMessage, toast } from "@/lib/toast";

// Monaco stays a lazy chunk loaded by this route only (08 §2.4)
const SqlEditor = lazy(() => import("@/components/sql/sql-editor"));

/** Async run knobs: the first answer waits `waitMs` server side, then the handle is polled every `pollMs`. */
export const sqlTiming = { waitMs: 2000, pollMs: 500 };
// agent.runs_create / messages_send cap `query` and `generated_query` at 256 KiB (Ket.Ops.Agent.Schemas)
const SNAPSHOT_MAX = 262_144;

const INTERVALS = ["minute", "hour", "day", "week", "month", "year"] as const;
const intervalLabel = (i: (typeof INTERVALS)[number]) => t(`sql.interval_${i}`);
const DIALECTS: { value: Dialect; label: string; icon: ReactNode }[] = kindOptions("sql_dialect");
const DEFAULT_QUERY =
  "SELECT event, count() AS n\nFROM events\nWHERE timestamp >= now() - INTERVAL 7 DAY\nGROUP BY event\nORDER BY n DESC\nLIMIT 100";

export const Route = createFileRoute("/$org/$project/$env/sql")({
  validateSearch: (s: Record<string, unknown>): { insight?: string } =>
    typeof s.insight === "string" && s.insight.startsWith("ins_") ? { insight: s.insight } : {},
  component: SqlPage,
});

type RunState =
  | { status: "idle" }
  | {
      status: "running";
      queryId?: string;
      progress?: QueryHandle["progress"];
      /** a builder preview keeps the last result on screen while the next one runs */
      prev?: SqlResult;
    }
  | { status: "done"; result: SqlResult }
  | { status: "error"; error: unknown }
  | { status: "cancelled" };

type Estimate = { rows: number; marks: number; parts: number };
type Translated = { sql: string; params: Record<string, unknown>; referenced_views: string[] };

type Mode = "sql" | "builder";

interface Draft {
  query: string;
  dialect: Dialect;
  /** the chart picked by hand, so it survives leaving the page */
  viz?: Viz;
  mode?: Mode;
  builder?: BuilderState;
}

const draftKey = (envId: string) => `ket:sql:draft:${envId}`;
function readDraft(envId: string): Draft | null {
  try {
    const d = JSON.parse(localStorage.getItem(draftKey(envId)) ?? "null");
    return d && typeof d.query === "string"
      ? {
          query: d.query,
          dialect: asDialect(d.dialect),
          viz: knownViz(d.viz),
          mode: d.mode === "builder" ? "builder" : "sql",
          builder:
            d.builder && typeof d.builder === "object" && typeof d.builder.source === "string"
              ? (d.builder as BuilderState)
              : undefined,
        }
      : null;
  } catch {
    return null;
  }
}
/** A stored viz when its type is one this build draws, else "no chart chosen". */
function knownViz(v: unknown): Viz {
  const type = (v as Viz | null)?.type;
  return type && (VIZ_TYPES as readonly string[]).concat("stacked").includes(type)
    ? (v as Viz)
    : { type: "table" };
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
  const { org, project, env } = Route.useRouteContext();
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
  const dialects = DIALECTS.filter((d) => d.value === "ketql" || d.value === active);
  const [params, setParams] = useState<Record<string, string>>({});
  const [variables, setVariables] = useState<Variables>({});
  const [viz, setViz] = useState<Viz>(initial?.viz ?? { type: "table" });
  const [current, setCurrent] = useState<Insight | null>(null);
  const [run, setRun] = useState<RunState>({ status: "idle" });
  const [estimateAt, setEstimate] = useState<(Estimate & { key: string }) | null>(null);
  const [translatedAt, setTranslated] = useState<(Translated & { key: string }) | null>(null);
  const [aux, setAux] = useState<{ busy?: "estimate" | "translate" | "download"; error?: unknown }>(
    {},
  );
  const [saveOpen, setSaveOpen] = useState(false);
  const [deleteOpen, setDeleteOpen] = useState(false);
  const [adding, setAdding] = useState<{ candidate: DashboardCandidate; viz?: Viz } | null>(null);
  const [tab, setTab] = useState<string>("schema");
  // the builder opens on the chart of a summary (the automatic chart for its shape)
  const [resultTab, setResultTab] = useState<string>(
    initial?.mode === "builder" && initial.builder?.summarize ? "chart" : "table",
  );
  const chartRef = useRef<HTMLDivElement>(null);

  // the Builder tab (15 §7)
  const [mode, setMode] = useState<Mode>(initial?.mode ?? "sql");
  const [bstate, setBstate] = useState<BuilderState>(() => initial?.builder ?? defaultState());
  const [built, setBuilt] = useState<(Built & { key: string }) | null>(null);
  const [buildError, setBuildError] = useState<string | null>(null);
  const [relations, setRelations] = useState<{ source: string; list: Relation[] }>({
    source: "",
    list: [],
  });
  const [notFit, setNotFit] = useState<{
    query: string;
    reason?: Unbuilt["reasons"][number];
  } | null>(null);
  const [unbuilding, setUnbuilding] = useState(false);
  const [heavy, setHeavy] = useState<number | null>(null);
  const [announce, setAnnounce] = useState("");
  const [qbMenu, setQbMenu] = useState<string | null>(null);
  // the SQL text the builder last wrote or read: switching back to the builder with it unchanged keeps the state
  const synced = useRef<string | null>(null);
  const readyKey = useMemo(() => JSON.stringify(readyState(bstate)), [bstate]);
  const builtNow = built?.key === readyKey ? built : null;
  const builder = mode === "builder";

  const editor = useRef<EditorHandle | null>(null);
  // inline query help (15 §8.1): proposals open as a diff above the editor; applying one only changes the text
  const assist = useSqlAssist(envId);
  const canAssist = can(project, "agent:read");
  const [writing, setWriting] = useState(false);
  const tabHintId = useId();
  const tabHint = t("sql.tab_hint", { keys: isMac() ? "Ctrl+Shift+M" : "Ctrl+M" });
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
    const id = setTimeout(
      () => writeDraft(envId, { query, dialect: stored, viz, mode, builder: bstate }),
      500,
    );
    return () => clearTimeout(id);
  }, [envId, query, stored, viz, mode, bstate]);

  /** Outside edits (saved query, history, new) go to the editor imperatively; typing only flows out. */
  const setText = useCallback((q: string) => {
    setQuery(q);
    editor.current?.setText(q);
  }, []);

  // "Create with agent": the agent's SQL blocks insert here; it reads the dialect, views and current text
  const agentTarget = useId();
  useInsertTarget({
    id: agentTarget,
    language: "sql",
    label: t("sql.editor"),
    get: () => query,
    set: (s) => (editor.current ? editor.current.setText(s) : setQuery(s)),
    context: () =>
      editorContext({
        purpose: current ? `SQL insight "${current.name}"` : "SQL query",
        dialect,
        language: "sql",
        text: query,
        schema: schemaLines(schemaQ.data),
      }),
  });

  // a saved query from the URL (deep link or the Saved panel)
  const insightQ = useOpQuery<Insight>(
    "insights.get",
    { project_id: project.id, id: search.insight ?? "" },
    { enabled: !!search.insight },
  );
  const loaded = insightQ.data;
  useEffect(() => {
    if (!loaded || !search.insight || loaded.id !== search.insight) return;
    // a builder (AST) insight linked here opens in the builder instead of leaving the editor unchanged
    if (!isSqlInsight(loaded)) {
      void navigate({
        href: `/${org.slug}/${project.slug}/${env.slug}/insights/${encodeURIComponent(loaded.id)}`,
        replace: true,
      });
      return;
    }
    const q = loaded.query;
    setCurrent(loaded);
    setText(q.query);
    setDialect(asDialect(q.dialect));
    // made in the builder: open there with its state
    if (q.builder) {
      setBstate(q.builder);
      setNotFit(null);
      synced.current = q.query;
      setMode("builder");
    }
    setParams(
      Object.fromEntries(Object.entries(q.params ?? {}).map(([k, v]) => [k, v.default ?? ""])),
    );
    const v = knownViz(q.viz);
    setViz(v);
    setResultTab(v.type !== "table" || q.builder?.summarize ? "chart" : "table");
  }, [loaded, search.insight, setText, navigate, org.slug, project.slug, env.slug]);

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

  function pickAssist(task: AssistTask, to?: AssistDialect) {
    if (task === "write") {
      assist.dismiss();
      setWriting(true);
      return;
    }
    setWriting(false);
    const selection = task === "explain" ? editor.current?.selection?.() : undefined;
    const error =
      task === "fix" && run.status === "error"
        ? {
            message: errorMessage(run.error),
            ...(marker ? { line: marker.line, column: marker.column } : {}),
          }
        : undefined;
    void assist.ask({
      task,
      query,
      dialect,
      ...(to ? { to_dialect: to } : {}),
      ...(selection?.trim() ? { selection } : {}),
      ...(error ? { error } : {}),
    });
  }

  /** The sql.* input of a built KetQL query: dashboard variables it reads default to the last 7 days. */
  const builderInput = (text: string) =>
    sqlInput(envId, { query: text, dialect: "ketql", params: {}, variables: stubVariables(text) });

  /**
   * Runs the editor's query, or (`over`) a query the builder built: a preview keeps the last result on screen while
   * it runs and the builder's live region announces the row count after each run.
   */
  async function runQuery(refresh = false, over?: { text: string; preview?: boolean }) {
    if (!(over?.text ?? query).trim()) return;
    stopRun();
    const ctl = new AbortController();
    runCtl.current = ctl;
    const { signal } = ctl;
    const keep = (r: RunState) =>
      !over?.preview
        ? undefined
        : r.status === "done"
          ? r.result
          : r.status === "running"
            ? r.prev
            : undefined;
    setRun((r) => ({ status: "running", prev: keep(r) }));
    try {
      // not aborted with the run: a run cancelled during the first wait still learns its query_id to kill it
      let res = await api.op<SqlResult | QueryHandle>("sql.query", {
        ...(over ? builderInput(over.text) : input()),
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
        setRun((r) => ({
          status: "running",
          queryId: h.query_id,
          progress: h.progress,
          prev: r.status === "running" ? r.prev : undefined,
        }));
        await wait(sqlTiming.pollMs, signal);
        res = await api.op<QueryHandle>(
          "sql.query_result",
          { env_id: envId, query_id: h.query_id },
          { signal },
        );
      }
      if (signal.aborted) return;
      setRun({ status: "done", result });
      if (over)
        setAnnounce(
          t(over.preview ? "qb.preview_rows" : "qb.full_rows", {
            n: formatNumber(result.rows.length),
          }),
        );
      if (viz.type !== "table" && !vizFits(viz, result.columns)) setViz({ type: "table" });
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

  // every builder change: cancel the preview in flight, then (debounced) build and preview the new state
  // biome-ignore lint/correctness/useExhaustiveDependencies: keyed on the ready state; runQuery reads the latest render
  useEffect(() => {
    if (!builder || notFit || unbuilding) return;
    let live = true;
    stopRun();
    const id = setTimeout(async () => {
      try {
        const b = await api.op<Built>("sql.build", { env_id: envId, state: JSON.parse(readyKey) });
        if (!live) return;
        setBuilt({ ...b, key: readyKey });
        setRelations({ source: b.state.source, list: b.relations });
        setBuildError(null);
        setHeavy(null);
        const text = previewQuery(b.query);
        // a preview that would read more than a billion rows waits for "Run anyway"
        const est = await api.op<Estimate>("sql.estimate", builderInput(text)).catch(() => null);
        if (!live) return;
        if (est && est.rows > HEAVY_ROWS) {
          setHeavy(est.rows);
          setRun((r) =>
            r.status === "running" && r.prev ? { status: "done", result: r.prev } : r,
          );
          return;
        }
        void runQuery(false, { text, preview: true });
      } catch (e) {
        if (!live) return;
        setBuildError(errorMessage(e));
        setRun((r) =>
          r.status === "running"
            ? r.prev
              ? { status: "done", result: r.prev }
              : { status: "idle" }
            : r,
        );
      }
    }, builderTiming.debounceMs);
    return () => {
      live = false;
      clearTimeout(id);
    };
  }, [builder, notFit, unbuilding, readyKey, envId, api]);

  /** The builder's state as KetQL now (the debounced build may not have answered yet). */
  async function buildNow(): Promise<Built | null> {
    if (builtNow) return builtNow;
    try {
      const b = await api.op<Built>("sql.build", { env_id: envId, state: JSON.parse(readyKey) });
      setBuilt({ ...b, key: readyKey });
      return b;
    } catch (e) {
      toast.error(e);
      return null;
    }
  }

  /** Builder → SQL: always; the SQL tab opens on the built KetQL. A query that did not fit stays as it was. */
  async function toSql() {
    if (!builder) return;
    if (!notFit) {
      const b = await buildNow();
      if (!b) return;
      setText(b.query);
      setDialect("ketql");
      synced.current = b.query;
    }
    setNotFit(null);
    setMode("sql");
  }

  /** SQL → builder: the SQL is read back with `sql.unbuild`, unless it is still what the builder wrote. */
  async function toBuilder() {
    if (builder) return;
    // the editor unmounts; text set while it is away seeds it when it comes back
    editor.current = null;
    setMode("builder");
    setResultTab(readyState(bstate).summarize ? "chart" : "table");
    if (!query.trim() || query === synced.current) return;
    setUnbuilding(true);
    try {
      const u = await api.op<Unbuilt>("sql.unbuild", { env_id: envId, query, dialect });
      if (u.fits && u.state) {
        setBstate(u.state);
        setNotFit(null);
        synced.current = query;
        setResultTab(u.state.summarize ? "chart" : "table");
      } else {
        setNotFit({ query, reason: u.reasons[0] });
        setResultTab("table");
      }
    } catch (e) {
      toast.error(e);
      setNotFit({ query });
    } finally {
      setUnbuilding(false);
    }
  }

  function startOver() {
    setBstate(defaultState("events", schemaQ.data));
    setNotFit(null);
  }

  function runFull() {
    void buildNow().then((b) => b && runQuery(false, { text: b.query }));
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
  const setIcon = useOpMutation<Insight>("insights.update");
  const remove = useOpMutation("insights.delete");
  const saveChart = useOpMutation<Insight>("insights.update");
  // the saved insight's chart, to show the chart's unsaved state against
  const savedViz = current && isSqlInsight(current) ? knownViz(current.query.viz) : null;
  const chartDirty = !!savedViz && vizKey(savedViz) !== vizKey(viz);

  /** Saves the chart alone into the saved insight's viz (the query text keeps its own Save). */
  function saveChartViz(active: Viz) {
    if (!current || !isSqlInsight(current)) return;
    saveChart.mutate(
      { project_id: project.id, id: current.id, query: { ...current.query, viz: active } },
      {
        onSuccess: (i) => {
          setCurrent(i);
          setViz(active);
          qc.setQueryData(["insights.get", { project_id: project.id, id: i.id }], i);
          toast.success(t("sql.chart_saved"));
        },
        onError: (e) => toast.error(e),
      },
    );
  }

  /** The chart row's buttons: save the chart (as a new insight, or into the open one) and add it to a dashboard. */
  const chartActions = (active: Viz) => (
    <>
      {current ? (
        chartDirty && (
          <>
            <span className="self-center text-meta text-muted-foreground" aria-live="polite">
              {t("sql.chart_unsaved")}
            </span>
            <Button variant="ghost" size="sm" onClick={() => savedViz && setViz(savedViz)}>
              {t("sql.chart_discard")}
            </Button>
            <Button size="sm" loading={saveChart.isPending} onClick={() => saveChartViz(active)}>
              <Save aria-hidden />
              {t("sql.save")}
            </Button>
          </>
        )
      ) : (
        <Button
          variant="outline"
          size="sm"
          onClick={() => {
            setViz(active);
            setSaveOpen(true);
          }}
        >
          <Save aria-hidden />
          {t("sql.save_as_insight")}
        </Button>
      )}
      <Button
        variant="outline"
        size="sm"
        onClick={() =>
          setAdding(
            current
              ? {
                  candidate: current as unknown as DashboardCandidate,
                  viz: chartDirty ? active : undefined,
                }
              : {
                  candidate: {
                    name: "",
                    query: { ...savedQuery(), viz: active } as DashboardCandidate["query"],
                  },
                },
          )
        }
      >
        <LayoutDashboard aria-hidden />
        {t("dash.add_to_ellipsis")}
      </Button>
    </>
  );

  function savedQuery(): SqlInsightQuery {
    // made in the builder: the built KetQL plus the state it came from (the server keeps it while it prints the text)
    if (builder && builtNow)
      return { kind: "sql", dialect: "ketql", query: builtNow.query, viz, builder: builtNow.state };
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
      view_name: builder || dialect === "ketql" ? v.view_name : "",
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
    if (builder) {
      setBstate(defaultState("events", schemaQ.data));
      setNotFit(null);
      synced.current = null;
    }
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
  const result =
    run.status === "done" ? run.result : run.status === "running" ? (run.prev ?? null) : null;
  const canSave = builder ? !!builtNow && !notFit : !!query.trim();

  const hasInputs = paramDefs.length > 0 || usedVars.length > 0;
  // Export runs the editor's query as it stands, with the chart as drawn (a visible chart only)
  const exportText = builder ? (notFit ? null : builtNow?.query) : query.trim() ? query : null;
  const exportTarget: ExportTarget | null = exportText
    ? {
        envId,
        source: { sql: withoutEnv(builder ? builderInput(exportText) : input()) },
        title: current?.name ?? t("sql.title"),
        ...(viz.type !== "table" ? { viz } : {}),
        chart: () => (chartRef.current?.clientWidth ? chartRef.current : null),
      }
    : null;
  const iconAction = "text-muted-foreground";

  const resultPanel = (
    <Panel className="flex flex-col">
      <Tabs value={resultTab} onValueChange={(v) => setResultTab(String(v))}>
        <div className="flex min-h-11 flex-wrap items-center gap-x-4 gap-y-1 border-b ps-2 pe-4">
          <TabsList variant="underline">
            <TabsTab value="table">{t("sql.tab_table")}</TabsTab>
            <TabsTab value="chart">{t("sql.tab_chart")}</TabsTab>
            <TabsTab value="sql">{t("sql.tab_sql", { dialect: rawLabel })}</TabsTab>
          </TabsList>
          <div className="ms-auto min-w-0">
            <RunStatus run={run} />
          </div>
        </div>
        <TabsPanel value="table" className="h-[28rem] p-3">
          {run.status === "error" ? (
            <RunError
              error={run.error}
              rawLabel={rawLabel}
              onFix={canAssist && query.trim() ? () => pickAssist("fix") : undefined}
            />
          ) : result ? (
            result.columns.length === 0 ? (
              <ResultNote text={t("sql.no_columns")} />
            ) : result.rows.length === 0 ? (
              <ResultNote text={t("sql.no_rows")} />
            ) : (
              <ResultsTable result={result} label={t("sql.results")} />
            )
          ) : (
            <ResultNote text={running ? t("sql.running") : t("sql.run_hint")} />
          )}
        </TabsPanel>
        <TabsPanel value="chart" className="p-3">
          {result ? (
            <ChartPanel
              result={result}
              viz={viz}
              setViz={setViz}
              actions={canWrite ? chartActions : undefined}
              chartRef={chartRef}
            />
          ) : (
            <ResultNote text={t("sql.run_hint")} />
          )}
        </TabsPanel>
        <TabsPanel value="sql" className="p-3">
          {translated ? (
            <div className="flex flex-col gap-2">
              <pre className="max-h-96 overflow-auto whitespace-pre-wrap rounded-lg border bg-muted p-3 font-mono text-mono">
                {translated.sql}
              </pre>
              <p className="text-meta text-muted-foreground">
                {t("sql.referenced_views", {
                  views: translated.referenced_views.join(", ") || "—",
                })}
              </p>
              {Object.keys(translated.params).length > 0 && (
                <JsonInspector value={translated.params} label={t("sql.params")} />
              )}
            </div>
          ) : result?.sql ? (
            <pre className="max-h-96 overflow-auto whitespace-pre-wrap rounded-lg border bg-muted p-3 font-mono text-mono">
              {result.sql}
            </pre>
          ) : (
            <ResultNote text={t("sql.translate_hint", { dialect: rawLabel })} />
          )}
        </TabsPanel>
      </Tabs>
    </Panel>
  );

  // the agent helper (15 §8.2): the side panel attaches the editor or the builder to every message, and a
  // `workspace_propose` card the member accepts lands here; nothing is saved or run
  const runError =
    run.status === "error"
      ? {
          message: errorMessage(run.error).slice(0, 4000),
          ...(marker ? { line: marker.line, column: marker.column } : {}),
        }
      : undefined;
  function acceptProposal(input: Record<string, unknown>) {
    if (input.state && typeof input.state === "object") {
      const next = input.state as BuilderState;
      setBstate(next);
      setNotFit(null);
      setResultTab(next.summarize ? "chart" : "table");
      if (!builder) {
        // the editor unmounts; the builder builds the accepted state
        editor.current = null;
        setMode("builder");
      }
      return;
    }
    if (typeof input.text !== "string") return;
    if (builder) {
      setNotFit(null);
      setMode("sql");
    }
    // while the builder is open the editor is away: the text seeds it when it mounts
    setText(input.text);
    if (typeof input.dialect === "string") setDialect(asDialect(input.dialect));
  }
  useRegisterPageWorkspace(
    canAssist
      ? {
          kind: builder ? "query_builder" : "sql",
          label: builder
            ? t("sqla.attached_builder")
            : t("sqla.attached_editor", { n: query.split("\n").length }),
          snapshot: () => {
            if (builder)
              return {
                kind: "query_builder",
                state: bstate,
                ...(builtNow ? { generated_query: builtNow.query.slice(0, SNAPSHOT_MAX) } : {}),
                ...(buildError
                  ? { error: { message: buildError.slice(0, 4000) } }
                  : runError
                    ? { error: runError }
                    : {}),
              };
            const selection = editor.current?.selection?.()?.slice(0, 65_536);
            return {
              kind: "sql",
              query: query.slice(0, SNAPSHOT_MAX),
              dialect,
              ...(selection?.trim() ? { selection } : {}),
              ...(runError ? { error: runError } : {}),
              ...(result
                ? {
                    last_result_meta: {
                      columns: result.columns.slice(0, 50).map((c) => `${c.name} ${c.type}`),
                      rows: result.rows.length,
                      truncated: !!result.meta?.truncated,
                    },
                  }
                : {}),
            };
          },
          preview: (p) =>
            p.op === WORKSPACE_PROPOSE ? (
              <WorkspaceProposalPreview
                input={p.input}
                accepted={p.status === "applied"}
                current={query}
                state={bstate as unknown as Record<string, unknown>}
              />
            ) : null,
          approveLabel: (p) =>
            p.op === WORKSPACE_PROPOSE
              ? t(p.input.state ? "sqla.accept_builder" : "sqla.accept_editor")
              : undefined,
          accept: (p) => {
            if (p.op === WORKSPACE_PROPOSE) acceptProposal(p.input);
          },
        }
      : null,
  );

  // ⌘K lists the builder's actions while the Builder tab is open (15 §7.7)
  const sections = [
    ["filter:", "filter"],
    ...(readyState(bstate).summarize ? [] : [["columns", "columns"]]),
    ["measures", "summarize"],
    ["sort", "sort"],
  ];
  usePageActions(
    builder && !notFit
      ? [
          ...sections.map(([id, s]) => ({
            id: `qb:add:${id}`,
            label: t("qb.action_add", { section: t(`qb.${s}` as MessageKey) }),
            run: () => setQbMenu(id),
          })),
          { id: "qb:run", label: t("qb.action_run"), hint: shortcutText("run"), run: runFull },
          { id: "qb:sql", label: t("qb.action_to_sql"), run: () => void toSql() },
        ]
      : [],
  );

  return (
    <Page>
      <div className="flex flex-col gap-4">
        <PageHeader
          icon={
            current && (
              <EntityIconButton
                icon={current.icon}
                kind="insight"
                disabled={!canWrite}
                onChange={(icon) =>
                  setIcon
                    .mutateAsync({ project_id: project.id, id: current.id, icon })
                    .then((i) => {
                      setCurrent((c) => (c && c.id === i.id ? { ...c, icon: i.icon } : c));
                      return i;
                    })
                }
              />
            )
          }
          title={current ? current.name : t("sql.title")}
          description={current?.description || undefined}
          meta={
            current && (
              <>
                <KindLabel kind="sql" />
                {current.view_name && (
                  <Badge variant="outline" className="font-mono">
                    {t("sql.view_badge", { name: current.view_name })}
                  </Badge>
                )}
                <time dateTime={current.updated_at} title={formatDateTime(current.updated_at)}>
                  {t("dash.updated_ago", { ago: formatAgo(current.updated_at) })}
                </time>
              </>
            )
          }
          actions={
            <>
              <ExportMenu target={exportTarget} size="default" />
              <Button variant="ghost" onClick={newQuery}>
                <FilePlus2 aria-hidden />
                {t("sql.new")}
              </Button>
              {canWrite && (
                <Button variant="outline" onClick={() => setSaveOpen(true)} disabled={!canSave}>
                  <Save aria-hidden />
                  {current ? t("sql.save") : t("sql.save_ellipsis")}
                </Button>
              )}
              {canWrite && current && (
                <Menu>
                  <MenuTrigger
                    render={
                      <Button variant="ghost" size="icon" aria-label={t("sql.more_actions")} />
                    }
                  >
                    <Ellipsis aria-hidden />
                  </MenuTrigger>
                  <MenuPopup align="end">
                    <MenuItem
                      onClick={() =>
                        setAdding({ candidate: current as unknown as DashboardCandidate })
                      }
                    >
                      <LayoutDashboard aria-hidden />
                      {t("dash.add_to_ellipsis")}
                    </MenuItem>
                    <MenuSeparator />
                    <MenuItem variant="destructive" onClick={() => setDeleteOpen(true)}>
                      <Trash2 aria-hidden />
                      {t("sql.delete")}
                    </MenuItem>
                  </MenuPopup>
                </Menu>
              )}
            </>
          }
        />
        <Tabs value={mode} onValueChange={(v) => void (v === "builder" ? toBuilder() : toSql())}>
          <TabsList variant="underline" aria-label={t("qb.mode")} className="w-full border-b">
            <TabsTab value="builder">{t("qb.tab_builder")}</TabsTab>
            <TabsTab value="sql">{t("qb.tab_sql")}</TabsTab>
          </TabsList>
        </Tabs>
      </div>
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
      {loaded && search.insight === loaded.id && <AgentChangeLine type="insights" id={loaded.id} />}

      {builder ? (
        <BuilderLayout
          config={
            notFit ? (
              <NotFit notFit={notFit} onEdit={() => void toSql()} onStartOver={startOver} />
            ) : unbuilding ? (
              <Skeleton className="h-72 w-full rounded-xl" />
            ) : (
              <div className="flex min-w-0 flex-col gap-4">
                {canAssist && (
                  <BuilderAskBar
                    envId={envId}
                    state={bstate as unknown as Record<string, unknown>}
                    onApply={(s) => setBstate(s as unknown as BuilderState)}
                  />
                )}
                <BuilderConfig
                  state={bstate}
                  onChange={setBstate}
                  schema={schemaQ.data}
                  relations={relations.source === bstate.source ? relations.list : []}
                  error={buildError}
                  onRun={runFull}
                  menu={qbMenu}
                  onMenu={setQbMenu}
                />
              </div>
            )
          }
          result={
            <>
              {/* one persistent live region: the row count after each preview or run */}
              <p className="sr-only" role="status" aria-live="polite">
                {announce}
              </p>
              <div className="flex flex-wrap items-center justify-end gap-2">
                {running ? (
                  <Button variant="destructive" size="sm" onClick={() => void cancel()}>
                    <Square aria-hidden />
                    {t("sql.cancel")}
                  </Button>
                ) : (
                  <Button size="sm" onClick={runFull} disabled={!!notFit}>
                    <Play aria-hidden />
                    {t("qb.run_full")}
                    <Kbd className="ms-1">{shortcutText("run")}</Kbd>
                  </Button>
                )}
              </div>
              {heavy != null && (
                <Alert variant="warning">
                  <TriangleAlert aria-hidden />
                  <AlertTitle>{t("qb.heavy", { n: formatNumber(heavy) })}</AlertTitle>
                  <AlertDescription>
                    <Button
                      variant="outline"
                      size="sm"
                      onClick={() => {
                        setHeavy(null);
                        if (builtNow)
                          void runQuery(false, {
                            text: previewQuery(builtNow.query),
                            preview: true,
                          });
                      }}
                    >
                      {t("qb.run_anyway")}
                    </Button>
                  </AlertDescription>
                </Alert>
              )}
              {resultPanel}
            </>
          }
        />
      ) : (
        <div className="grid items-start gap-6 lg:grid-cols-[17rem_minmax(0,1fr)]">
          <aside aria-label={t("sql.side")} className="min-w-0 lg:sticky lg:top-0">
            <Panel className="flex flex-col">
              <Tabs value={tab} onValueChange={(v) => setTab(String(v))}>
                <TabsList variant="underline" className="w-full border-b px-2">
                  <TabsTab value="schema">{t("sql.schema")}</TabsTab>
                  <TabsTab value="saved">{t("sql.saved")}</TabsTab>
                  <TabsTab value="history">{t("sql.history")}</TabsTab>
                </TabsList>
                <TabsPanel value="schema" className="p-3">
                  <SchemaBrowser
                    schema={schemaQ.data}
                    error={schemaQ.error ?? undefined}
                    retry={() => schemaQ.refetch()}
                    envId={envId}
                    onInsert={(text) => editor.current?.insert(text)}
                  />
                </TabsPanel>
                <TabsPanel value="saved" className="p-3">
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
                <TabsPanel value="history" className="p-3">
                  <HistoryList envId={envId} onOpen={openRun} />
                </TabsPanel>
              </Tabs>
            </Panel>
          </aside>

          <div className="flex min-w-0 flex-col gap-4">
            <Panel className="flex flex-col overflow-hidden">
              <div
                className="flex min-h-12 flex-wrap items-center gap-2 border-b px-3 py-2"
                role="toolbar"
                aria-label={t("sql.actions")}
              >
                <Select
                  items={dialects}
                  value={dialect}
                  onValueChange={(v) => setDialect(asDialect(v))}
                >
                  <SelectTrigger size="sm" aria-label={t("sql.dialect")} className="w-36">
                    <SelectIconValue items={dialects} />
                  </SelectTrigger>
                  <SelectPopup>
                    {dialects.map((d) => (
                      <SelectItem
                        key={d.value}
                        value={d.value}
                        icon={d.icon}
                        disabled={d.value !== "ketql" && !rawRunnable(active)}
                      >
                        {d.label}
                      </SelectItem>
                    ))}
                  </SelectPopup>
                </Select>
                <div className="ms-auto flex flex-wrap items-center gap-1">
                  <CreateWithAgent target={agentTarget} prompt={t("agent.prompt_sql")} />
                  {canAssist && (
                    <AssistMenu
                      dialect={dialect}
                      hasQuery={!!query.trim()}
                      canFix={run.status === "error" && !!query.trim()}
                      onPick={pickAssist}
                    />
                  )}
                  <Button
                    variant="ghost"
                    size="sm"
                    className={iconAction}
                    onClick={doEstimate}
                    disabled={!query.trim()}
                    loading={aux.busy === "estimate"}
                  >
                    <Gauge aria-hidden />
                    {t("sql.estimate")}
                  </Button>
                  <Button
                    variant="ghost"
                    size="sm"
                    className={iconAction}
                    onClick={doTranslate}
                    disabled={!query.trim()}
                    loading={aux.busy === "translate"}
                  >
                    <Code aria-hidden />
                    {t("sql.translate", { dialect: rawLabel })}
                  </Button>
                  <Menu>
                    <MenuTrigger
                      render={
                        <Button
                          variant="ghost"
                          size="sm"
                          className={iconAction}
                          disabled={!query.trim()}
                          loading={aux.busy === "download"}
                        />
                      }
                    >
                      <Download aria-hidden />
                      {t("sql.download")}
                    </MenuTrigger>
                    <MenuPopup align="end">
                      <MenuItem onClick={() => doDownload("csv")}>{t("sql.download_csv")}</MenuItem>
                      <MenuItem onClick={() => doDownload("json")}>
                        {t("sql.download_json")}
                      </MenuItem>
                    </MenuPopup>
                  </Menu>
                  {running ? (
                    <Button variant="destructive" size="sm" onClick={() => void cancel()}>
                      <Square aria-hidden />
                      {t("sql.cancel")}
                    </Button>
                  ) : (
                    <Button size="sm" onClick={() => void runQuery()} disabled={!query.trim()}>
                      <Play aria-hidden />
                      {t("sql.run")}
                      <Kbd className="ms-1">{shortcutText("run")}</Kbd>
                    </Button>
                  )}
                  <Menu>
                    <MenuTrigger
                      render={
                        <Button
                          variant="outline"
                          size="icon-sm"
                          aria-label={t("sql.run_options")}
                          disabled={running || !query.trim()}
                        />
                      }
                    >
                      <ChevronDown aria-hidden />
                    </MenuTrigger>
                    <MenuPopup align="end">
                      <MenuItem onClick={() => void runQuery(true)}>
                        <RefreshCw aria-hidden />
                        {t("sql.run_fresh")}
                      </MenuItem>
                    </MenuPopup>
                  </Menu>
                </div>
              </div>

              {canAssist && (
                <EditorAssistPanel
                  assist={assist}
                  current={query}
                  writing={writing}
                  onCloseWrite={() => setWriting(false)}
                  onWrite={(prompt) => {
                    setWriting(false);
                    void assist.ask({
                      task: "write",
                      prompt,
                      dialect,
                      ...(query.trim() ? { query } : {}),
                    });
                  }}
                  onApply={(q, d) => {
                    setText(q);
                    setDialect(asDialect(d));
                  }}
                />
              )}

              <div className="group/editor relative h-80">
                {/* shown only while the editor has focus, over its corner so nothing moves; announced via describedBy */}
                <span className="pointer-events-none absolute end-3 bottom-2 z-10">
                  <span
                    id={tabHintId}
                    className="sr-only rounded-md bg-background/90 px-1.5 py-0.5 text-meta text-muted-foreground group-focus-within/editor:not-sr-only"
                  >
                    {tabHint}
                  </span>
                </span>
                <Suspense fallback={<Skeleton className="h-full w-full rounded-none" />}>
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
                    describedBy={tabHintId}
                    onReady={(h) => {
                      editor.current = h;
                    }}
                  />
                </Suspense>
              </div>

              {hasInputs && (
                <fieldset className="flex flex-wrap items-end gap-3 border-t bg-muted/40 px-3 py-3">
                  <legend className="sr-only">{t("sql.inputs")}</legend>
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
                  {usedVars.includes("filters") && (
                    <SqlFilters
                      value={variables.filters}
                      onChange={(filters) => setVariables((s) => ({ ...s, filters }))}
                    />
                  )}
                </fieldset>
              )}
              {(estimate || aux.error != null) && (
                <div className="flex flex-wrap items-center gap-3 border-t px-3 py-2 text-meta">
                  {estimate && (
                    <span className="text-muted-foreground tabular-nums" role="status">
                      {t("sql.estimate_result", {
                        rows: formatNumber(estimate.rows),
                        marks: formatNumber(estimate.marks),
                        parts: formatNumber(estimate.parts),
                      })}
                    </span>
                  )}
                  {aux.error != null && (
                    <p role="alert" className="text-destructive-foreground">
                      {errorMessage(aux.error)}
                    </p>
                  )}
                </div>
              )}
            </Panel>

            {resultPanel}
          </div>
        </div>
      )}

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
      <AddToDashboardDialog
        insight={adding?.candidate ?? null}
        viz={adding?.viz as Record<string, unknown> | undefined}
        projectId={project.id}
        onClose={() => setAdding(null)}
      />
    </Page>
  );
}

/** The `{filters}` variable: the insight filter builder (vocabulary loaded only when the query uses it). */
function SqlFilters({
  value,
  onChange,
}: {
  value: Variables["filters"];
  onChange: (f: NonNullable<Variables["filters"]>) => void;
}) {
  const { project, env } = Route.useRouteContext();
  const vocab = useVocab(project, env);
  return (
    <div className="flex w-full flex-col gap-1">
      <span className="font-medium text-sm">{t("sql.filters")}</span>
      <FilterList label={t("sql.filters")} filters={value} vocab={vocab} onChange={onChange} />
    </div>
  );
}

/** The Builder tab for SQL it cannot show: the query read-only, the first reason, and the ways out. */
function NotFit({
  notFit,
  onEdit,
  onStartOver,
}: {
  notFit: { query: string; reason?: Unbuilt["reasons"][number] };
  onEdit: () => void;
  onStartOver: () => void;
}) {
  const r = notFit.reason;
  return (
    <div className="flex flex-col gap-3">
      <Alert variant="warning">
        <TriangleAlert aria-hidden />
        <AlertTitle>{t("qb.not_fit_title")}</AlertTitle>
        {r && (
          <AlertDescription>
            {r.line != null
              ? t("qb.not_fit_at", { line: r.line, column: r.column ?? 1, message: r.message })
              : r.message}
          </AlertDescription>
        )}
      </Alert>
      <pre className="max-h-96 overflow-auto whitespace-pre-wrap rounded-lg border bg-muted p-3 font-mono text-mono">
        {notFit.query}
      </pre>
      <div className="flex flex-wrap gap-2">
        <Button variant="outline" size="sm" onClick={onEdit}>
          <Code aria-hidden />
          {t("qb.edit_in_sql")}
        </Button>
        <Button variant="ghost" size="sm" onClick={onStartOver}>
          {t("qb.start_over")}
        </Button>
      </div>
    </div>
  );
}

function ResultNote({ text }: { text: string }) {
  return (
    <div className="flex h-full min-h-32 items-center justify-center rounded-lg border border-dashed px-6 text-center text-muted-foreground text-sm">
      {text}
    </div>
  );
}

function RunError({
  error,
  rawLabel,
  onFix,
}: {
  error: unknown;
  rawLabel: string;
  /** asks `sql.assist` to fix the query; the proposal opens above the editor */
  onFix?: () => void;
}) {
  return (
    <Alert variant="error">
      <CircleAlert aria-hidden />
      <AlertTitle>{t("sql.failed")}</AlertTitle>
      <AlertDescription>
        <p className="whitespace-pre-wrap font-mono text-mono">{errorMessage(error)}</p>
        {error instanceof ApiError && error.code === "invalid_input" && (
          <p className="text-sm">{t("sql.raw_hint", { dialect: rawLabel })}</p>
        )}
        {onFix && (
          <Button variant="outline" size="xs" className="self-start" onClick={onFix}>
            <WandSparkles aria-hidden />
            {t("sqla.fix")}
          </Button>
        )}
      </AlertDescription>
    </Alert>
  );
}

function RunStatus({ run }: { run: RunState }) {
  if (run.status === "running") {
    const p = run.progress;
    const pct = p?.fraction != null ? Math.round(p.fraction * 100) : null;
    return (
      <div className="flex items-center gap-3 text-meta">
        <Spinner aria-hidden />
        {/* announced once; the row counts beside it change on every poll and would chatter */}
        <span className="sr-only" role="status">
          {t("sql.running")}
        </span>
        <span className="tabular-nums" aria-hidden>
          {p?.read_rows != null
            ? t("sql.progress", {
                rows: formatNumber(p.read_rows),
                total: formatNumber(p.total_rows_approx ?? 0),
              })
            : t("sql.running")}
        </span>
        {pct != null && <Progress value={pct} className="w-32" aria-label={t("sql.running")} />}
      </div>
    );
  }
  if (run.status === "cancelled")
    return (
      <p className="text-meta text-muted-foreground" role="status">
        {t("sql.cancelled")}
      </p>
    );
  if (run.status === "error") return <StatusBadge tone="error" label={t("sql.failed_short")} />;
  if (run.status === "done") {
    const m = run.result.meta;
    return (
      <p
        className="flex flex-wrap items-center gap-x-3 gap-y-1 text-meta text-muted-foreground tabular-nums"
        role="status"
      >
        <span className="font-medium text-foreground">
          {t("sql.n_rows", { n: formatNumber(run.result.rows.length) })}
        </span>
        {m.query_ms != null && <span>{m.query_ms} ms</span>}
        {m.rows_read != null && <span>{t("sql.rows_read", { n: formatNumber(m.rows_read) })}</span>}
        {m.bytes_read != null && (
          <span>{t("sql.bytes_read", { n: formatNumber(m.bytes_read) })}</span>
        )}
        {m.cached && <StatusBadge tone="info" label={t("sql.cached")} />}
        {m.truncated && (
          <StatusBadge
            tone="warning"
            label={t("sql.truncated", { n: formatNumber(m.row_limit ?? run.result.rows.length) })}
          />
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
  actions,
  chartRef,
}: {
  result: SqlResult;
  viz: Viz;
  setViz(v: Viz): void;
  chartRef?: RefObject<HTMLDivElement | null>;
  /** the row's buttons for the chart as drawn */
  actions?: (active: Viz) => ReactNode;
}) {
  // "table" means no chart picked yet: draw the default for the result's shape
  const picked = viz.type !== "table";
  const active = picked
    ? viz
    : (defaultViz(result.columns, result.rows) ?? { type: "bar" as const });
  return (
    <div className="flex flex-col gap-4">
      <ChartControls
        result={result}
        viz={active}
        onChange={setViz}
        onReset={picked ? () => setViz({ type: "table" }) : undefined}
        actions={actions?.(active)}
      />
      {vizReady(active) ? (
        <div ref={chartRef}>
          <SqlChart result={result} viz={active} label={vizLabel(active)} />
        </div>
      ) : (
        <ResultNote text={t("sql.chart_hint")} />
      )}
    </div>
  );
}
