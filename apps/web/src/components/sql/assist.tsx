// Inline query help (15 §8.1): `sql.assist` writes, explains, fixes, optimizes or converts the editor's query, and
// the builder's Ask bar turns a sentence into builder state. Every answer is a change shown against what is there
// now (a line diff, or added / removed / changed builder rows) to apply or dismiss; nothing runs. Below 0.6
// confidence or on failure the hand-off opens the agent panel with the attempt.
import { WandSparkles, X } from "lucide-react";
import { type FormEvent, type ReactNode, useCallback, useRef, useState } from "react";
import { useAgent } from "@/components/agent/panel";
import { UnifiedDiff } from "@/components/agent/parts";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { Spinner } from "@/components/ui/spinner";
import { useApi } from "@/lib/api";
import { hunks, lineDiff } from "@/lib/diff";
import { formatNumber, t } from "@/lib/i18n";
import { DIALECT_LABEL, type Dialect } from "@/lib/sql";
import { errorMessage } from "@/lib/toast";

export type AssistTask = "write" | "explain" | "fix" | "optimize" | "convert";
export type AssistDialect = Dialect;
export type BuilderState = Record<string, unknown>;

export interface AssistEstimate {
  rows: number;
  marks: number;
  parts: number;
}

export interface AssistRequest {
  task: AssistTask;
  target?: "editor" | "builder";
  prompt?: string;
  query?: string;
  dialect?: AssistDialect;
  to_dialect?: AssistDialect;
  selection?: string;
  error?: { message: string; line?: number; column?: number };
  state?: BuilderState;
}

export interface AssistResult {
  task: AssistTask;
  status: "ok" | "low_confidence" | "failed";
  query: string | null;
  dialect?: AssistDialect;
  state?: BuilderState | null;
  summary?: string | null;
  explanation: { from_line: number; to_line: number; text: string }[];
  confidence: number;
  validated: boolean;
  errors: { message: string; line?: number; column?: number }[];
  estimate?: AssistEstimate | null;
  baseline_estimate?: AssistEstimate | null;
  escalation?: string | null;
  handoff?: { message: string } | null;
}

interface AssistState {
  busy?: AssistRequest;
  request?: AssistRequest;
  result?: AssistResult;
  error?: unknown;
}

/** One `sql.assist` call at a time; a newer one or a dismiss drops the answer of the one before. */
export function useSqlAssist(envId: string) {
  const api = useApi();
  const [s, setS] = useState<AssistState>({});
  const seq = useRef(0);
  const ask = useCallback(
    async (req: AssistRequest) => {
      const n = ++seq.current;
      setS({ busy: req, request: req });
      try {
        const result = await api.op<AssistResult>("sql.assist", { env_id: envId, ...req });
        if (n === seq.current) setS({ request: req, result });
      } catch (error) {
        if (n === seq.current) setS({ request: req, error });
      }
    },
    [api, envId],
  );
  const dismiss = useCallback(() => {
    seq.current++;
    setS({});
  }, []);
  return { ...s, ask, dismiss };
}

export type SqlAssist = ReturnType<typeof useSqlAssist>;

/** The editor toolbar's Assist menu. `fix` is offered while the last run failed. */
export function AssistMenu({
  dialect,
  hasQuery,
  canFix,
  onPick,
}: {
  dialect: AssistDialect;
  hasQuery: boolean;
  canFix: boolean;
  onPick: (task: AssistTask, to?: AssistDialect) => void;
}) {
  const targets = (Object.keys(DIALECT_LABEL) as AssistDialect[]).filter((d) => d !== dialect);
  return (
    <Menu>
      <MenuTrigger render={<Button variant="ghost" size="sm" aria-label={t("sqla.assist")} />}>
        <WandSparkles aria-hidden />
        {/* the label gives way to the icon on narrow toolbars, so Run stays on the first row */}
        <span className="max-lg:hidden">{t("sqla.assist")}</span>
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuItem onClick={() => onPick("write")}>{t("sqla.write")}</MenuItem>
        {canFix && <MenuItem onClick={() => onPick("fix")}>{t("sqla.fix")}</MenuItem>}
        <MenuItem disabled={!hasQuery} onClick={() => onPick("explain")}>
          {t("sqla.explain")}
        </MenuItem>
        <MenuItem disabled={!hasQuery} onClick={() => onPick("optimize")}>
          {t("sqla.optimize")}
        </MenuItem>
        <MenuSeparator />
        {targets.map((d) => (
          <MenuItem key={d} disabled={!hasQuery} onClick={() => onPick("convert", d)}>
            {t("sqla.convert_to", { dialect: DIALECT_LABEL[d] })}
          </MenuItem>
        ))}
      </MenuPopup>
    </Menu>
  );
}

/**
 * Between the editor toolbar and the editor: the Write prompt, the call in flight, and the answer as a diff against
 * `current` with Apply / Dismiss.
 */
export function EditorAssistPanel({
  assist,
  current,
  writing,
  onWrite,
  onCloseWrite,
  onApply,
}: {
  assist: SqlAssist;
  current: string;
  writing: boolean;
  onWrite: (prompt: string) => void;
  onCloseWrite: () => void;
  onApply: (query: string, dialect: AssistDialect) => void;
}) {
  const { busy, result, error, dismiss } = assist;
  if (!writing && !busy && !result && error == null) return null;
  return (
    <section className="flex flex-col gap-3 border-b px-3 py-3" aria-label={t("sqla.assist")}>
      {writing && !busy && !result && (
        <AskForm
          label={t("sqla.write")}
          placeholder={t("sqla.write_placeholder")}
          submit={t("sqla.write_submit")}
          onSubmit={onWrite}
          onClose={onCloseWrite}
        />
      )}
      <AssistBody
        assist={assist}
        onDismiss={dismiss}
        change={
          result?.query != null ? (
            <UnifiedDiff diff={hunks(lineDiff(current, result.query))} />
          ) : null
        }
        onApply={
          result?.query != null && result.status !== "failed"
            ? () => {
                onApply(result.query as string, result.dialect ?? "ketql");
                dismiss();
              }
            : undefined
        }
      />
      {error != null && !busy && (
        <Alert variant="error">
          <AlertTitle>{t("sqla.failed")}</AlertTitle>
          <AlertDescription>
            <p>{errorMessage(error)}</p>
            <Button variant="ghost" size="xs" className="self-start" onClick={dismiss}>
              {t("sqla.dismiss")}
            </Button>
          </AlertDescription>
        </Alert>
      )}
    </section>
  );
}

function AskForm({
  label,
  placeholder,
  submit,
  onSubmit,
  onClose,
  busy,
}: {
  label: string;
  placeholder: string;
  submit: string;
  onSubmit: (text: string) => void;
  onClose?: () => void;
  busy?: boolean;
}) {
  const [text, setText] = useState("");
  const send = (e: FormEvent) => {
    e.preventDefault();
    if (text.trim()) onSubmit(text.trim());
  };
  return (
    <form className="flex min-w-0 items-center gap-2" onSubmit={send}>
      <Input
        size="sm"
        aria-label={label}
        placeholder={placeholder}
        value={text}
        maxLength={2000}
        autoFocus={!!onClose}
        onChange={(e) => setText(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Escape" && onClose) onClose();
        }}
        className="min-w-0 flex-1"
      />
      <Button type="submit" variant="outline" size="sm" disabled={!text.trim()} loading={busy}>
        <WandSparkles aria-hidden />
        {submit}
      </Button>
      {onClose && (
        <Button
          type="button"
          variant="ghost"
          size="icon-sm"
          aria-label={t("sqla.close")}
          onClick={onClose}
        >
          <X aria-hidden />
        </Button>
      )}
    </form>
  );
}

/** The call in flight, then the answer: summary, the change, estimate, confidence, hand-off, Apply / Dismiss. */
function AssistBody({
  assist,
  change,
  onApply,
  onDismiss,
}: {
  assist: SqlAssist;
  change: ReactNode;
  onApply?: () => void;
  onDismiss: () => void;
}) {
  const agent = useAgent();
  const { busy, result } = assist;
  if (busy)
    return (
      <p className="flex items-center gap-2 text-muted-foreground text-sm" role="status">
        <Spinner className="size-4" />
        {t(`sqla.busy_${busy.task}` as const)}
      </p>
    );
  if (!result) return null;
  const failed = result.status === "failed";
  const handoff = result.handoff && agent ? result.handoff : null;
  return (
    <div className="flex min-w-0 flex-col gap-2" role="status">
      {failed ? (
        <Alert variant="error">
          <AlertTitle>{t("sqla.invalid")}</AlertTitle>
          <AlertDescription>
            <ul className="list-disc ps-4 font-mono text-mono">
              {result.errors.map((e, i) => (
                // biome-ignore lint/suspicious/noArrayIndexKey: errors are positional
                <li key={i}>
                  {e.line ? `${e.line}:${e.column ?? 1} ` : ""}
                  {e.message}
                </li>
              ))}
            </ul>
          </AlertDescription>
        </Alert>
      ) : (
        result.summary && <p className="text-sm">{result.summary}</p>
      )}
      {result.task === "explain" && result.explanation.length > 0 && (
        <ol className="flex flex-col gap-1.5 text-sm">
          {result.explanation.map((e) => (
            <li key={`${e.from_line}-${e.to_line}-${e.text}`} className="flex gap-3">
              <span className="w-20 shrink-0 text-muted-foreground tabular-nums">
                {e.from_line === e.to_line
                  ? t("sqla.line", { n: e.from_line })
                  : t("sqla.lines", { from: e.from_line, to: e.to_line })}
              </span>
              <span className="min-w-0">{e.text}</span>
            </li>
          ))}
        </ol>
      )}
      {!failed && change}
      <div className="flex flex-wrap items-center gap-2">
        {result.status === "low_confidence" && (
          <Badge variant="warning">{t("sqla.low_confidence")}</Badge>
        )}
        {!failed && result.query != null && !result.validated && (
          <span className="text-meta text-muted-foreground">
            {t("sqla.unchecked", { dialect: DIALECT_LABEL[result.dialect ?? "ketql"] })}
          </span>
        )}
        {result.estimate && (
          <span className="text-meta text-muted-foreground tabular-nums">
            {result.baseline_estimate
              ? t("sqla.estimate_vs", {
                  rows: formatNumber(result.estimate.rows),
                  was: formatNumber(result.baseline_estimate.rows),
                })
              : t("sqla.estimate", { rows: formatNumber(result.estimate.rows) })}
          </span>
        )}
        <div className="ms-auto flex items-center gap-2">
          {handoff && (
            <Button
              variant="ghost"
              size="sm"
              onClick={() => {
                agent?.ask({ text: handoff.message });
                onDismiss();
              }}
            >
              {t("sqla.continue_agent")}
            </Button>
          )}
          <Button variant="ghost" size="sm" onClick={onDismiss}>
            {t("sqla.dismiss")}
          </Button>
          {onApply && (
            <Button variant="outline" size="sm" onClick={onApply}>
              {t("sqla.apply")}
            </Button>
          )}
        </div>
      </div>
    </div>
  );
}

// ---- the builder's Ask bar ----

type Section =
  | "source"
  | "joins"
  | "columns"
  | "filters"
  | "measures"
  | "group_by"
  | "bucket"
  | "having"
  | "sort"
  | "limit"
  | "viz";

export interface StateChange {
  kind: "added" | "removed" | "changed";
  section: Section;
  text: string;
}

const SINGLE: Section[] = ["source", "bucket", "limit", "viz"];

const obj = (v: unknown): Record<string, unknown> =>
  v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
const list = (v: unknown): unknown[] => (Array.isArray(v) ? v : []);
const str = (v: unknown) => (typeof v === "string" ? v : JSON.stringify(v));

/** One builder row as text: a condition, a column, a measure, a join, a sort key. */
export function describeItem(v: unknown): string {
  const o = obj(v);
  const as = typeof o.as === "string" ? ` as ${o.as}` : "";
  if (typeof o.op === "string")
    return `${str(o.ref ?? "")} ${o.op}${o.value === undefined ? "" : ` ${str(o.value)}`}`;
  if (typeof o.fn === "string") return `${o.fn}(${o.ref === undefined ? "" : str(o.ref)})${as}`;
  if (typeof o.formula === "string") return `${o.formula}${as}`;
  if (typeof o.relation === "string")
    return `${o.relation}${typeof o.type === "string" ? ` (${o.type})` : ""}`;
  if (typeof o.dir === "string") return `${str(o.ref)} ${o.dir}`;
  if (typeof o.ref === "string" && typeof o.unit === "string") return `${o.ref} ${o.unit}`;
  if (typeof o.ref === "string") return `${o.ref}${as}`;
  if (typeof o.type === "string" && Object.keys(o).length > 0) return o.type;
  return str(v);
}

// the leaf conditions of nested `all` / `any` groups
function conditions(v: unknown): unknown[] {
  const o = obj(v);
  const group = Array.isArray(o.all) ? o.all : Array.isArray(o.any) ? o.any : null;
  return group ? group.flatMap(conditions) : Object.keys(o).length ? [o] : [];
}

function rows(state: BuilderState | null | undefined): Record<Section, string[]> {
  const s = obj(state);
  const sum = obj(s.summarize);
  const one = (v: unknown) => (v === undefined || v === null ? [] : [describeItem(v)]);
  return {
    source: one(s.source),
    joins: list(s.joins).map(describeItem),
    columns: list(s.columns).map(describeItem),
    filters: conditions(s.filters).map(describeItem),
    measures: list(sum.measures).map(describeItem),
    group_by: list(sum.group_by).map(describeItem),
    bucket: one(sum.bucket),
    having: list(sum.having).map(describeItem),
    sort: list(s.sort).map(describeItem),
    limit: one(s.limit),
    viz: one(s.viz),
  };
}

/** Builder rows added, removed and changed from `a` to `b`, section by section in the builder's order. */
export function stateDiff(a: BuilderState | null | undefined, b: BuilderState | null | undefined) {
  const x = rows(a);
  const y = rows(b);
  const out: StateChange[] = [];
  for (const section of Object.keys(x) as Section[]) {
    const [before, after] = [x[section], y[section]];
    if (SINGLE.includes(section) && before.length && after.length) {
      if (before[0] !== after[0])
        out.push({ kind: "changed", section, text: `${before[0]} → ${after[0]}` });
      continue;
    }
    const left = [...after];
    for (const r of before) {
      const i = left.indexOf(r);
      if (i >= 0) left.splice(i, 1);
      else out.push({ kind: "removed", section, text: r });
    }
    for (const r of left) out.push({ kind: "added", section, text: r });
  }
  return out;
}

const MARK = { added: "+", removed: "−", changed: "~" } as const;
const TONE = {
  added: "text-success-foreground",
  removed: "text-destructive-foreground",
  changed: "text-muted-foreground",
} as const;

function StateDiffList({ changes }: { changes: StateChange[] }) {
  if (!changes.length)
    return <p className="text-muted-foreground text-sm">{t("sqla.no_change")}</p>;
  return (
    <ul
      className="flex flex-col rounded-lg border bg-muted py-1 font-mono text-mono"
      aria-label={t("sqla.changes")}
    >
      {changes.map((c) => (
        <li key={`${c.kind}-${c.section}-${c.text}`} className="flex min-w-0 gap-3 px-3 py-0.5">
          <span className={TONE[c.kind]} aria-hidden>
            {MARK[c.kind]}
          </span>
          <span className="sr-only">{t(`sqla.k_${c.kind}` as const)}</span>
          <span className="w-20 shrink-0 text-muted-foreground">
            {t(`sqla.s_${c.section}` as const)}
          </span>
          <span className="min-w-0 break-all">{c.text}</span>
        </li>
      ))}
    </ul>
  );
}

/**
 * The builder's Ask bar: a sentence → builder state (`task: write, target: builder`), shown as row changes
 * against `state` to apply or dismiss.
 */
export function BuilderAskBar({
  envId,
  state,
  onApply,
}: {
  envId: string;
  state: BuilderState;
  onApply: (state: BuilderState) => void;
}) {
  const assist = useSqlAssist(envId);
  const { result, error, busy, dismiss } = assist;
  const proposed = result?.status !== "failed" ? result?.state : null;
  return (
    <div className="flex flex-col gap-3">
      <AskForm
        label={t("sqla.ask")}
        placeholder={t("sqla.ask_placeholder")}
        submit={t("sqla.ask")}
        busy={!!busy}
        onSubmit={(prompt) => void assist.ask({ task: "write", target: "builder", prompt, state })}
      />
      <AssistBody
        assist={{ ...assist, busy: undefined }}
        change={proposed ? <StateDiffList changes={stateDiff(state, proposed)} /> : null}
        onApply={
          proposed
            ? () => {
                onApply(proposed);
                dismiss();
              }
            : undefined
        }
        onDismiss={dismiss}
      />
      {error != null && (
        <p role="alert" className="text-destructive-foreground text-sm">
          {errorMessage(error)}
        </p>
      )}
    </div>
  );
}

/**
 * The agent helper's `workspace_propose` card on the SQL page (15 §8.2): the proposed editor text as a line diff
 * against the editor, or the proposed builder state as row changes against the builder; once accepted, one line.
 */
export function WorkspaceProposalPreview({
  input,
  accepted,
  current,
  state,
}: {
  input: Record<string, unknown>;
  accepted: boolean;
  /** the editor's text now */
  current: string;
  /** the builder's state now */
  state: BuilderState;
}) {
  const proposed =
    input.state && typeof input.state === "object" ? (input.state as BuilderState) : null;
  const text = typeof input.text === "string" ? input.text : null;
  if (accepted)
    return (
      <p className="text-meta text-success-foreground">
        {t(proposed ? "sqla.accepted_builder" : "sqla.accepted_editor")}
      </p>
    );
  const summary = typeof input.summary === "string" ? input.summary : "";
  return (
    <div className="flex min-w-0 flex-col gap-2">
      {summary && <p className="text-body">{summary}</p>}
      {proposed ? (
        <StateDiffList changes={stateDiff(state, proposed)} />
      ) : text != null ? (
        current === text ? (
          <p className="text-muted-foreground text-sm">{t("sqla.no_text_change")}</p>
        ) : (
          <UnifiedDiff diff={hunks(lineDiff(current, text))} className="max-h-64" />
        )
      ) : null}
    </div>
  );
}
