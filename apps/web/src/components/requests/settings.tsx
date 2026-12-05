// Request trace settings (13 §16.1, §19): what is kept (on/off, percent, errors, slow, TTL, head ratio, budget, span
// cap, capture switches) through SettingsForm, and the keep expression in the KEX editor: autocomplete from
// request_trace_settings.variables, compile errors underlined as you type, and "Test" against the kept requests of
// the last 24 hours. The instance set (`/admin/requests/settings`) has no variables or test Op: its editor checks on
// save.
import { Link } from "@tanstack/react-router";
import { FlaskConical } from "lucide-react";
import { useEffect, useMemo, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { CodeEditor } from "@/components/editor";
import type { EditorMarker, KexCompletion } from "@/components/editor/monaco";
import { useDebounced } from "@/components/flags/kex-input";
import type { PageTab } from "@/components/page";
import {
  type FieldSpec,
  Loaded,
  Section,
  SettingsForm,
  SettingsPage,
  useSave,
} from "@/components/settings/kit";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { JsonInspector } from "@/components/ui/json-inspector";
import { ApiError, type OpName, useOpMutation, useOpQuery } from "@/lib/api";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import type { ExprError, ExprTest, TraceSettingsView, TraceVariable } from "@/lib/requests";

const fields = (): FieldSpec[] => [
  { name: "enabled", label: t("reqtrace.set.enabled"), kind: "bool" },
  { name: "always_keep_errors", label: t("reqtrace.set.always_keep_errors"), kind: "bool" },
  {
    name: "percent",
    label: t("reqtrace.set.percent"),
    kind: "number",
    min: 0,
    max: 100,
    help: t("reqtrace.set.percent_help"),
  },
  { name: "ttl_days", label: t("reqtrace.set.ttl_days"), kind: "number", min: 1, max: 90 },
  {
    name: "slow_ms",
    label: t("reqtrace.set.slow_ms"),
    kind: "number",
    min: 1,
    nullable: true,
    optional: true,
    help: t("reqtrace.set.slow_ms_help"),
  },
  {
    name: "record_ratio",
    label: t("reqtrace.set.record_ratio"),
    kind: "number",
    min: 0,
    max: 1,
    optional: true,
    help: t("reqtrace.set.record_ratio_help"),
  },
  {
    name: "max_per_s",
    label: t("reqtrace.set.max_per_s"),
    kind: "number",
    min: 1,
    max: 10_000,
    optional: true,
    help: t("reqtrace.set.max_per_s_help"),
  },
  {
    name: "max_spans",
    label: t("reqtrace.set.max_spans"),
    kind: "number",
    min: 64,
    max: 2048,
    optional: true,
  },
  { name: "capture_db_statements", label: t("reqtrace.set.db_statements"), kind: "bool" },
  { name: "capture_script_logs", label: t("reqtrace.set.script_logs"), kind: "bool" },
];

/** The form's flat value (capture switches as two fields) and back. */
const flat = (v: TraceSettingsView) => {
  const { capture, ...rest } = v.settings;
  return {
    ...rest,
    capture_db_statements: capture.db_statements,
    capture_script_logs: capture.script_logs,
  } as Record<string, unknown>;
};

function unflat(changes: Record<string, unknown>, v: TraceSettingsView) {
  const { capture_db_statements: db, capture_script_logs: logs, ...rest } = changes;
  if (db === undefined && logs === undefined) return rest;
  return {
    ...rest,
    capture: {
      db_statements: db ?? v.settings.capture.db_statements,
      script_logs: logs ?? v.settings.capture.script_logs,
    },
  };
}

/** The compile error of a failed save (`invalid_input` with `errors[].line/col`), if any. */
function saveError(e: unknown): ExprError | null {
  if (!(e instanceof ApiError)) return null;
  const list = (e.details?.errors ?? []) as Partial<ExprError & { path: string }>[];
  const x = list.find((r) => r.path === "expression" && typeof r.line === "number");
  return x
    ? { line: x.line ?? 1, col: x.col ?? 1, message: x.message ?? "", hint: x.hint ?? null }
    : null;
}

const errText = (e: ExprError) =>
  `${t("flags.expr_error_at", { line: e.line, col: e.col, message: e.message })}${e.hint ? ` — ${e.hint}` : ""}`;

export function TraceSettingsPage({
  get,
  update,
  scope,
  tabs,
  canWrite,
  envTools,
  requestHref,
}: {
  get: Extract<OpName, "request_trace_settings.get" | "request_trace_settings.get_instance">;
  update: Extract<
    OpName,
    "request_trace_settings.update" | "request_trace_settings.update_instance"
  >;
  scope: Record<string, unknown>;
  tabs: PageTab[];
  canWrite: boolean;
  /** env scope: autocomplete and the stored-request test */
  envTools: boolean;
  requestHref: (id: string) => string;
}) {
  const q = useOpQuery<TraceSettingsView>(get, scope, { staleTime: 0 });
  const save = useSave(update);
  return (
    <SettingsPage title={t("reqtrace.title")} tabs={tabs}>
      <Loaded q={q}>
        {(v) => (
          <>
            {(!v.node.traces || v.expression_disabled_until) && (
              <Alert variant="warning" className="col-span-full">
                <AlertDescription>
                  {!v.node.traces
                    ? t("reqtrace.node_off")
                    : t("reqtrace.expr_paused", {
                        until: formatDateTime(v.expression_disabled_until as string),
                      })}
                </AlertDescription>
              </Alert>
            )}
            <Section wide variant="flush">
              <SettingsForm
                key={JSON.stringify(v.settings)}
                fields={fields()}
                value={flat(v)}
                disabled={!canWrite}
                pending={save.isPending}
                onSave={(changes) => save.mutate({ ...scope, ...unflat(changes, v) })}
              />
            </Section>
            <ExpressionSection
              key={v.settings.expression}
              view={v}
              scope={scope}
              update={update}
              canWrite={canWrite}
              envTools={envTools}
              requestHref={requestHref}
            />
          </>
        )}
      </Loaded>
    </SettingsPage>
  );
}

function ExpressionSection({
  view,
  scope,
  update,
  canWrite,
  envTools,
  requestHref,
}: {
  view: TraceSettingsView;
  scope: Record<string, unknown>;
  update: OpName;
  canWrite: boolean;
  envTools: boolean;
  requestHref: (id: string) => string;
}) {
  const stored = view.settings.expression;
  const [draft, setDraft] = useState(stored);
  const debounced = useDebounced(draft.trim(), 400);
  const save = useSave(update);
  const test = useOpMutation<ExprTest>("request_trace_settings.test");
  const vars = useOpQuery<{ variables: TraceVariable[] }>(
    "request_trace_settings.variables",
    scope,
    { enabled: envTools, staleTime: Number.POSITIVE_INFINITY },
  );
  // a compile check as you type: one empty sample, nothing stored is read
  const check = useOpQuery<ExprTest>(
    "request_trace_settings.test",
    { ...scope, expression: debounced, samples: [{}] },
    { enabled: envTools && debounced !== "", staleTime: Number.POSITIVE_INFINITY, retry: false },
  );
  const completions = useMemo<KexCompletion[] | undefined>(
    () =>
      vars.data?.variables.map((x) => ({
        label: x.name,
        detail: x.type,
        documentation: x.description,
      })),
    [vars.data],
  );
  const compileError =
    (debounced === draft.trim() && debounced !== "" ? check.data?.error : null) ??
    saveError(save.error) ??
    (draft === stored ? view.expression_error : null);
  const markers = useMemo<EditorMarker[]>(
    () =>
      compileError
        ? [{ line: compileError.line, col: compileError.col, message: compileError.message }]
        : [],
    [compileError],
  );
  // a new draft drops the last test (it was for another expression)
  // biome-ignore lint/correctness/useExhaustiveDependencies: reset on edit only
  useEffect(() => test.reset(), [draft]);

  const dirty = draft !== stored;
  return (
    <Section
      wide
      variant="flush"
      title={t("reqtrace.expression")}
      description={t("reqtrace.expression_help")}
    >
      <div className="flex flex-col">
        <CodeEditor
          language="kex"
          label={t("reqtrace.expression")}
          value={draft}
          onChange={setDraft}
          bare
          grow={{ min: 4 * 18 + 16, max: 16 * 18 + 16 }}
          completions={completions}
          markers={markers}
        />
        <div
          className="flex min-h-12 flex-wrap items-center gap-x-3 gap-y-2 border-t bg-gray-200 px-4 py-2"
          aria-live="polite"
        >
          <span className="min-w-0 flex-1 text-meta">
            {compileError ? (
              <span role="alert" className="text-destructive-foreground">
                {errText(compileError)}
              </span>
            ) : draft.trim() === "" ? (
              <span className="text-muted-foreground">{t("reqtrace.expr_empty")}</span>
            ) : envTools && check.data && debounced === draft.trim() ? (
              <span className="text-success-foreground">{t("flags.expr_valid")}</span>
            ) : null}
          </span>
          {envTools && (
            <Button
              variant="outline"
              size="sm"
              loading={test.isPending}
              onClick={() => test.mutate({ ...scope, expression: draft, limit: 50 })}
            >
              <FlaskConical aria-hidden />
              {t("reqtrace.test")}
            </Button>
          )}
          {canWrite && (
            <>
              {dirty && (
                <Button variant="ghost" size="sm" onClick={() => setDraft(stored)}>
                  {t("settings.reset")}
                </Button>
              )}
              <Button
                size="sm"
                disabled={!dirty || !!compileError}
                loading={save.isPending}
                onClick={() => save.mutate({ ...scope, expression: draft })}
              >
                {t("reqtrace.save_expression")}
              </Button>
            </>
          )}
        </div>
        {test.data && <TestResults result={test.data} requestHref={requestHref} />}
      </div>
    </Section>
  );
}

type Result = ExprTest["results"][number];

function TestResults({
  result,
  requestHref,
}: {
  result: ExprTest;
  requestHref: (id: string) => string;
}) {
  if (result.error) return null;
  const columns: Column<Result>[] = [
    {
      id: "request",
      header: t("reqtrace.request"),
      cell: (r) =>
        r.request_id ? (
          <Link
            to={requestHref(r.request_id) as "/"}
            className="truncate font-mono text-mono underline-offset-2 hover:underline"
          >
            {r.request_id}
          </Link>
        ) : (
          `#${r.index + 1}`
        ),
    },
    {
      id: "match",
      header: t("reqtrace.test_match"),
      className: "w-28",
      cell: (r) =>
        r.error ? (
          <StatusBadge tone="error" label={t("reqtrace.test_error")} title={r.error} />
        ) : (
          <StatusBadge
            tone={r.match ? "success" : "neutral"}
            label={r.match ? t("reqtrace.test_kept") : t("reqtrace.test_dropped")}
          />
        ),
    },
    {
      id: "values",
      header: t("reqtrace.test_values"),
      cell: (r) =>
        r.values && Object.keys(r.values).length > 0 ? (
          <JsonInspector value={r.values} label={t("reqtrace.test_values")} framed={false} />
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
  ];
  return (
    <div className="flex flex-col gap-2 border-t px-4 py-3">
      <p className="text-meta text-muted-foreground" aria-live="polite">
        {result.results.length === 0
          ? t("reqtrace.test_none")
          : t("reqtrace.test_summary", {
              n: formatNumber(result.matches),
              total: formatNumber(result.results.length),
            })}
      </p>
      {result.results.length > 0 && (
        <DataGrid
          id="request-trace-test"
          label={t("reqtrace.test")}
          columns={columns}
          rows={result.results}
          rowKey={(r) => String(r.index)}
          controls={false}
          maxHeight="24rem"
        />
      )}
    </div>
  );
}
