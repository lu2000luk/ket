// Small pieces of the agent UI (07 §5.13): risk badge, the agent's markdown, JSON blocks, a proposal's preview
// (diff or Op preview), the cost meter and the run's facts list.
import {
  ArrowDownToLine,
  ArrowUpRight,
  BookOpen,
  Check,
  CircleAlert,
  Eye,
  FileWarning,
  PencilLine,
  Replace,
  ShieldAlert,
  Trash2,
  Undo2,
} from "lucide-react";
import { type ReactNode, useEffect, useId, useMemo, useState } from "react";
import { renderMarkdown } from "@/components/git/highlight";
import { RequestTraceLink } from "@/components/requests/parts";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { JsonInspector } from "@/components/ui/json-inspector";
import {
  type AgentRun,
  formatMicros,
  type ProposalStatus,
  type ProposalView,
  type Risk,
  type RunStatus,
} from "@/lib/agent";
import { isOpName } from "@/lib/api";
import { OPS } from "@/lib/api/ops.gen";
import { hunks, lineDiff } from "@/lib/diff";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { type InsertTarget, splitCode, targetFor, useInsertTargets } from "@/lib/insert-target";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { useWorkspace } from "./workspace";

const RISK_ICON: Record<Risk, typeof Eye> = {
  read: Eye,
  write: PencilLine,
  destructive: Trash2,
  egress: ArrowUpRight,
  irreversible: ShieldAlert,
};
const RISK_TONE: Record<Risk, string> = {
  read: "text-muted-foreground",
  write: "text-info-foreground",
  destructive: "text-destructive-foreground",
  egress: "text-warning-foreground",
  irreversible: "text-destructive-foreground",
};

/** Risk as icon + text (never color alone, 07 §5.13). */
export function RiskBadge({ risk, className }: { risk: Risk; className?: string }) {
  const Icon = RISK_ICON[risk] ?? Eye;
  return (
    <span
      data-risk={risk}
      className={cn(
        "inline-flex h-5 shrink-0 items-center gap-1 rounded-sm border px-1.5 font-medium text-micro",
        RISK_TONE[risk],
        className,
      )}
    >
      <Icon aria-hidden className="size-3 shrink-0" />
      {t(`agent.risk.${risk}` as MessageKey)}
    </span>
  );
}

/** The Op's one-line summary from the registry (`flags.archive` → "Archive a flag"). */
/** The card op of `workspace_propose` (15 §8.2): a change to the page's query, not a registry Op. */
export const WORKSPACE_PROPOSE = "workspace.propose";

export const opSummary = (op: string) =>
  op === WORKSPACE_PROPOSE ? t("agent.workspace_change") : isOpName(op) ? OPS[op][2] : op;

/** The model's copy of a tool result is wrapped in `<untrusted>`: the data inside, parsed when it is JSON. */
export function untrustedValue(s: string): unknown {
  const m = /^<untrusted source="[^"]*">([\s\S]*)<\/untrusted>/.exec(s);
  const inner = m ? m[1].replace(/\\u003c/g, "<") : s;
  try {
    return JSON.parse(inner);
  } catch {
    return inner;
  }
}

const num = (v: unknown) => (typeof v === "number" ? v : 0);
const clip = (s: string, n = 80) => (s.length > n ? `${s.slice(0, n - 1)}…` : s);

/**
 * One line on what an authoring tool call found (08 §13 helpers): a scratch run's outcome and result, a test run's
 * pass count, a type check's errors. Null for other tools and failed calls.
 */
export function toolDigest(op: string, content?: string): { text: string; tone: Tone } | null {
  if (!content) return null;
  const v = untrustedValue(content);
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  switch (op) {
    case "scripts.scratch_run":
      return {
        text: t(o.read_only === false ? "agent.digest_started_writes" : "agent.digest_started"),
        tone: "info",
      };
    case "scripts.scratch_stream": {
      const evs = Array.isArray(o.events) ? (o.events as Record<string, unknown>[]) : [];
      const data = (e?: Record<string, unknown>) => (e?.data ?? {}) as Record<string, unknown>;
      const err = evs.find((e) => e.event === "error");
      const res = evs.find((e) => e.event === "result");
      if (err) return { text: clip(String(data(err).message ?? o.status)), tone: "error" };
      if (res)
        return {
          text: clip(JSON.stringify(data(res).value) ?? "undefined"),
          tone: o.status === "ok" ? "success" : "neutral",
        };
      return o.done === false
        ? { text: t("agent.digest_running"), tone: "info" }
        : { text: String(o.status ?? ""), tone: o.status === "ok" ? "success" : "neutral" };
    }
    case "scripts.test_cases": {
      const bad = num(o.errored) + num(o.timed_out);
      return {
        text: t("agent.digest_tests", { passed: num(o.passed), cases: num(o.cases), bad }),
        tone: bad > 0 ? "error" : num(o.passed) > 0 ? "success" : "neutral",
      };
    }
    case "scripts.typecheck": {
      const diags = Array.isArray(o.diagnostics) ? o.diagnostics.length : 0;
      return o.ok === true
        ? { text: t("agent.digest_typecheck_ok"), tone: "success" }
        : { text: t("agent.digest_typecheck_errors", { n: diags }), tone: "error" };
    }
    default:
      return null;
  }
}

export interface DocsCitation {
  title: string;
  href: string;
}

// a docs path as the instance serves it raw (`/docs/<path>`): relative, no scheme, never leaving the tree
const SAFE_DOCS_PATH = /^(?!.*\.\.)(?!.*:)[\w./-]+$/;

/**
 * The docs pages a `docs.read` or `docs.search` answer cites (30 §14.2): the docs site page when the answer carries
 * one (an http(s) `url`), else the raw page this instance serves at `/docs/<path>`. Remote answers are untrusted,
 * so other URLs and odd paths are dropped. At most 5, in answer order, one per page.
 */
export function docsCitations(op: string, content?: string): DocsCitation[] {
  if (!content || (op !== "docs.read" && op !== "docs.search")) return [];
  const v = untrustedValue(content);
  if (!v || typeof v !== "object") return [];
  const o = v as Record<string, unknown>;
  const hits = (op === "docs.read" ? [o] : Array.isArray(o.results) ? o.results : []) as Record<
    string,
    unknown
  >[];
  const out: DocsCitation[] = [];
  for (const h of hits) {
    const path = typeof h.path === "string" ? h.path.replace(/^\/+/, "") : "";
    const url = typeof h.url === "string" && /^https?:\/\//i.test(h.url) ? h.url : null;
    const href = url ?? (SAFE_DOCS_PATH.test(path) ? `/docs/${path}` : null);
    if (!href || out.some((c) => c.href === href)) continue;
    const title = typeof h.title === "string" && h.title.trim() ? h.title.trim() : path || href;
    out.push({ title: clip(title, 60), href });
    if (out.length === 5) break;
  }
  return out;
}

/** The pages a docs answer cites, as links under its tool card (opens the docs site in a new tab). */
export function DocsCitations({ citations }: { citations: DocsCitation[] }) {
  if (!citations.length) return null;
  return (
    <ul
      aria-label={t("agent.docs_sources")}
      className="flex min-w-0 flex-wrap gap-x-3 gap-y-1 px-1"
    >
      {citations.map((c) => (
        <li key={c.href} className="min-w-0">
          <a
            href={c.href}
            target="_blank"
            rel="noreferrer"
            className="inline-flex max-w-full items-center gap-1 text-meta text-muted-foreground underline-offset-2 hover:text-foreground hover:underline focus-visible:rounded-sm focus-visible:outline-2 focus-visible:outline-ring"
          >
            <BookOpen aria-hidden className="size-3 shrink-0" />
            <span className="truncate">{c.title}</span>
          </a>
        </li>
      ))}
    </ul>
  );
}

const RUN_TONE: Record<RunStatus, Tone> = {
  running: "info",
  awaiting_approval: "warning",
  awaiting_input: "warning",
  completed: "success",
  stopped_limit: "warning",
  cancelled: "neutral",
  failed: "error",
  interrupted: "warning",
};

export function RunStatusBadge({ status }: { status: RunStatus }) {
  return (
    <StatusBadge
      status={status}
      tone={RUN_TONE[status]}
      label={t(`agent.run.${status}` as MessageKey)}
    />
  );
}

const PROPOSAL_TONE: Record<ProposalStatus, Tone> = {
  pending: "warning",
  applied: "success",
  rejected: "neutral",
  failed: "error",
  expired: "neutral",
  undone: "neutral",
  undo_failed: "error",
};

export function ProposalStatusBadge({ status }: { status: ProposalStatus }) {
  return (
    <StatusBadge
      status={status}
      tone={PROPOSAL_TONE[status]}
      label={t(`agent.status.${status}` as MessageKey)}
    />
  );
}

/**
 * The agent's text: sanitized markdown, no raw HTML, no remote images (07 §5.11, §5.14). A code block in the language
 * of an editor on the page (an insert target) gets Insert / Replace actions.
 */
export function AgentMarkdown({ text }: { text: string }) {
  const targets = useInsertTargets();
  const parts = useMemo(
    () => (targets.length ? splitCode(text, (tag) => !!targetFor(targets, tag)) : null),
    [text, targets],
  );
  if (!parts?.some((p) => p.kind === "code")) return <Markdown text={text} />;
  return (
    <div className="flex min-w-0 flex-col gap-3">
      {parts.map((p, i) =>
        p.kind === "md" ? (
          // biome-ignore lint/suspicious/noArrayIndexKey: segments are positional
          <Markdown key={i} text={p.text} />
        ) : (
          <CodeInsert
            // biome-ignore lint/suspicious/noArrayIndexKey: segments are positional
            key={i}
            code={p.code}
            raw={p.raw}
            target={targetFor(targets, p.tag)}
          />
        ),
      )}
    </div>
  );
}

/** A code block with Insert into editor / Replace editor; once applied, what changed, with Undo. */
function CodeInsert({ code, raw, target }: { code: string; raw: string; target?: InsertTarget }) {
  const [applied, setApplied] = useState<{ before: string; after: string; replaced: boolean }>();
  const [open, setOpen] = useState(false);
  const diffId = useId();
  const apply = (replace: boolean) => {
    if (!target) return;
    const before = target.get();
    const block = code.replace(/\s+$/, "");
    const after = replace || !before.trim() ? block : `${before.replace(/\s+$/, "")}\n\n${block}`;
    target.set(after);
    setApplied({ before, after, replaced: replace && !!before.trim() });
    setOpen(false);
  };
  const undo = () => {
    if (!target || !applied) return;
    // edited since: Ctrl+Z in the editor still steps back; never overwrite the member's own edits
    if (target.get() !== applied.after) return toast.error(new Error(t("agent.insert_stale")));
    target.set(applied.before);
    setApplied(undefined);
  };
  return (
    <div className="flex min-w-0 flex-col gap-1.5">
      <Markdown text={raw} />
      {target &&
        (applied ? (
          <div className="flex min-w-0 flex-col gap-1.5">
            <div className="flex min-w-0 flex-wrap items-center gap-1 text-meta text-muted-foreground">
              <Check aria-hidden className="size-3.5 shrink-0 text-success-foreground" />
              <span className="me-1 min-w-0 truncate" role="status">
                {t(applied.replaced ? "agent.insert_replaced" : "agent.insert_inserted", {
                  target: target.label,
                })}
              </span>
              <Button
                size="xs"
                variant="ghost"
                aria-expanded={open}
                aria-controls={diffId}
                onClick={() => setOpen((o) => !o)}
              >
                {t(open ? "agent.change_hide" : "agent.change_show")}
              </Button>
              <Button size="xs" variant="ghost" onClick={undo}>
                <Undo2 aria-hidden />
                {t("agent.undo")}
              </Button>
            </div>
            {open && (
              <div id={diffId}>
                <UnifiedDiff diff={hunks(lineDiff(applied.before, applied.after))} />
              </div>
            )}
          </div>
        ) : (
          <div className="flex flex-wrap gap-1.5">
            <Button size="xs" variant="outline" onClick={() => apply(false)}>
              <ArrowDownToLine aria-hidden />
              {t("agent.insert_into")}
            </Button>
            <Button size="xs" variant="outline" onClick={() => apply(true)}>
              <Replace aria-hidden />
              {t("agent.insert_replace")}
            </Button>
          </div>
        ))}
    </div>
  );
}

function Markdown({ text }: { text: string }) {
  const [html, setHtml] = useState<string | null>(null);
  useEffect(() => {
    let live = true;
    renderMarkdown(text, { images: false })
      .then((h) => live && setHtml(h))
      .catch(() => live && setHtml(null));
    return () => {
      live = false;
    };
  }, [text]);
  if (html === null) return <p className="whitespace-pre-wrap break-words text-body">{text}</p>;
  return (
    <div
      className="markdown agent-markdown min-w-0 break-words text-body"
      // biome-ignore lint/security/noDangerouslySetInnerHtml: sanitized by DOMPurify in renderMarkdown
      dangerouslySetInnerHTML={{ __html: html }}
    />
  );
}

const show = (v: unknown) =>
  v === null || v === undefined ? "—" : typeof v === "string" ? v : JSON.stringify(v, null, 2);

/** A value in a table cell: objects and arrays as a collapsed tree, the rest as text. */
const Cell = ({ v, label }: { v: unknown; label: string }) =>
  v !== null && typeof v === "object" ? (
    <JsonInspector value={v} label={label} framed={false} />
  ) : (
    show(v)
  );

/** A JSON value as a tree (text as text), scrolling inside its box. */
export function JsonBlock({ value, className }: { value: unknown; className?: string }) {
  if (value !== null && typeof value === "object")
    return <JsonInspector value={value} label={t("agent.tool_result")} className={className} />;
  return (
    <pre
      className={cn(
        "max-h-64 min-w-0 overflow-auto whitespace-pre-wrap break-all rounded-lg border bg-muted px-3 py-2 font-mono text-mono",
        className,
      )}
    >
      {show(value)}
    </pre>
  );
}

type Change = { field: string; before: unknown; after: unknown };

/** A dry run's changes in the shapes Ops return them: `{field: [old, new]}` or `[{path, old, new}]`. */
export function changesOf(dry: Record<string, unknown> | null): Change[] | null {
  const c = dry?.changes;
  if (Array.isArray(c))
    return c.map((x) => {
      const r = (x ?? {}) as Record<string, unknown>;
      return { field: String(r.path ?? r.field ?? ""), before: r.old, after: r.new };
    });
  if (c && typeof c === "object")
    return Object.entries(c).map(([field, pair]) =>
      Array.isArray(pair)
        ? { field, before: pair[0], after: pair[1] }
        : { field, before: undefined, after: pair },
    );
  return null;
}

/** A unified diff (script sources) with added and removed lines marked by sign and tone. */
export function UnifiedDiff({ diff, className }: { diff: string; className?: string }) {
  return (
    <pre
      className={cn(
        "max-h-80 overflow-auto rounded-lg border bg-muted py-2 font-mono text-mono",
        className,
      )}
    >
      {diff.split("\n").map((line, i) => (
        <div
          // biome-ignore lint/suspicious/noArrayIndexKey: diff lines are positional
          key={i}
          className={cn(
            "whitespace-pre-wrap break-all px-3",
            line.startsWith("+") &&
              !line.startsWith("+++") &&
              "bg-success/8 text-success-foreground",
            line.startsWith("-") &&
              !line.startsWith("---") &&
              "bg-destructive/8 text-destructive-foreground",
            line.startsWith("@@") && "text-muted-foreground",
          )}
        >
          {line || " "}
        </div>
      ))}
    </pre>
  );
}

/** Before → after rows of a change list. */
export function ChangeTable({ changes }: { changes: Change[] }) {
  return (
    <div className="overflow-x-auto rounded-lg border">
      {/* fixed layout: a long "after" never squeezes "before" to a letter per line */}
      <table className="w-full min-w-0 table-fixed border-collapse text-body">
        <thead>
          <tr className="h-8 border-b bg-muted text-left text-micro text-muted-foreground">
            <th className="w-[28%] px-3 font-medium">{t("agent.diff_field")}</th>
            <th className="px-3 font-medium">{t("agent.diff_before")}</th>
            <th className="px-3 font-medium">{t("agent.diff_after")}</th>
          </tr>
        </thead>
        <tbody>
          {changes.map((c) => (
            <tr key={c.field} className="border-b align-top last:border-0">
              <td className="break-all px-3 py-2 font-mono text-mono">{c.field}</td>
              <td className="px-3 py-2">
                <span className="whitespace-pre-wrap break-all font-mono text-destructive-foreground text-mono">
                  <span aria-hidden>− </span>
                  <Cell v={c.before} label={`${c.field} ${t("agent.diff_before")}`} />
                </span>
              </td>
              <td className="px-3 py-2">
                <span className="whitespace-pre-wrap break-all font-mono text-mono text-success-foreground">
                  <span aria-hidden>+ </span>
                  <Cell v={c.after} label={`${c.field} ${t("agent.diff_after")}`} />
                </span>
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

/** The input of a call as `key  value` rows (the Op preview when the Op has no dry run). */
export function InputTable({ input }: { input: Record<string, unknown> }) {
  const rows = Object.entries(input).filter(
    ([k]) => !["org_id", "project_id", "env_id"].includes(k),
  );
  if (rows.length === 0) return null;
  return (
    <dl className="grid min-w-0 grid-cols-[minmax(6rem,max-content)_1fr] gap-x-4 gap-y-1.5 rounded-lg border bg-muted px-3 py-2">
      {rows.map(([k, v]) => (
        <div key={k} className="contents">
          <dt className="truncate font-mono text-mono text-muted-foreground">{k}</dt>
          <dd className="min-w-0 whitespace-pre-wrap break-all font-mono text-mono">
            <Cell v={v} label={k} />
          </dd>
        </div>
      ))}
    </dl>
  );
}

/** What a card would do: the dry run's diff when there is one, else the Op and its input. */
export function ProposalPreview({ proposal }: { proposal: ProposalView }) {
  const own = useWorkspace()?.preview?.(proposal);
  if (own) return own;
  const dry = proposal.dryRun;
  const changes = changesOf(dry);
  if (dry?.truncated)
    return (
      <p className="flex items-center gap-2 text-meta text-muted-foreground">
        <FileWarning aria-hidden className="size-3.5 shrink-0" />
        {t("agent.preview_truncated")}
      </p>
    );
  if (typeof dry?.diff === "string") return <UnifiedDiff diff={dry.diff} />;
  if (changes && changes.length > 0) return <ChangeTable changes={changes} />;
  return (
    <div className="flex min-w-0 flex-col gap-1.5">
      <p className="text-meta text-muted-foreground">
        {t("agent.preview_input", { op: proposal.op })}
      </p>
      <InputTable input={proposal.input} />
      {dry && Object.keys(dry).length > 0 && (
        <>
          <p className="pt-1 text-meta text-muted-foreground">{t("agent.preview_dry_run")}</p>
          <JsonBlock value={dry} />
        </>
      )}
    </div>
  );
}

/** Cost so far against the run's budget (07 §5.13 run header `Meter`). */
export function CostMeter({ run }: { run: Pick<AgentRun, "cost_micros" | "budget_micros"> }) {
  const pct =
    run.budget_micros > 0 ? Math.min(100, (run.cost_micros / run.budget_micros) * 100) : 0;
  return (
    <div className="flex min-w-0 flex-col gap-1.5">
      <span className="text-body tabular-nums">
        {t("agent.fact_budget", {
          cost: formatMicros(run.cost_micros),
          budget: formatMicros(run.budget_micros),
        })}
      </span>
      {/* the line above states the same numbers; the bar is its picture */}
      <div aria-hidden className="h-1.5 overflow-hidden rounded-full bg-gray-300">
        <div
          className={cn("h-full rounded-full", pct >= 90 ? "bg-warning" : "bg-brand")}
          style={{ width: `${pct}%` }}
        />
      </div>
    </div>
  );
}

/** A labelled value of a facts list. */
export function Fact({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="flex min-w-0 flex-col gap-0.5" data-copy-row>
      <dt className="text-meta text-muted-foreground">{label}</dt>
      <dd className="min-w-0 break-words text-body">{children}</dd>
    </div>
  );
}

/** A relative time with the absolute one on hover. */
export function Ago({ iso }: { iso: string }) {
  return (
    <time dateTime={iso} title={formatDateTime(iso)} className="tabular-nums">
      {formatAgo(iso)}
    </time>
  );
}

/** The run's facts (07 §5.13 run header), the 320 px sidebar of the full page. */
export function RunFacts({ run, children }: { run: AgentRun; children?: ReactNode }) {
  return (
    <dl className="flex min-w-0 flex-col gap-4">
      <Fact label={t("agent.fact_status")}>
        <RunStatusBadge status={run.status} />
        {run.error?.message && (
          <span className="mt-1 flex items-start gap-1.5 text-meta text-destructive-foreground">
            <CircleAlert aria-hidden className="mt-0.5 size-3 shrink-0" />
            {run.error.message}
          </span>
        )}
      </Fact>
      <Fact label={t("agent.fact_mode")}>
        {t(`agent.mode.${run.mode}` as MessageKey)}
        {run.plan_first && (
          <span className="text-muted-foreground"> · {t("agent.plan_first")}</span>
        )}
      </Fact>
      <Fact label={t("agent.fact_model")}>
        {t(`agent.model.${run.model_mode}` as MessageKey)}
        <span className="block font-mono text-mono text-muted-foreground">{run.model_alias}</span>
      </Fact>
      <Fact label={t("agent.fact_cost")}>
        <CostMeter run={run} />
      </Fact>
      <Fact label={t("agent.fact_tokens")}>
        <span className="tabular-nums">
          {t("agent.fact_tokens_value", {
            input: formatNumber(run.input_tokens),
            output: formatNumber(run.output_tokens),
          })}
        </span>
      </Fact>
      <div className="grid grid-cols-2 gap-4">
        <Fact label={t("agent.fact_turns")}>
          <span className="tabular-nums">{formatNumber(run.turns)}</span>
        </Fact>
        <Fact label={t("agent.fact_tools")}>
          <span className="tabular-nums">{formatNumber(run.tool_calls)}</span>
        </Fact>
      </div>
      <div className="grid grid-cols-2 gap-4">
        <Fact label={t("agent.fact_started")}>
          <Ago iso={run.inserted_at} />
        </Fact>
        <Fact label={t("agent.fact_updated")}>
          <Ago iso={run.updated_at} />
        </Fact>
      </div>
      {run.request_id && (
        <div className="flex">
          <RequestTraceLink requestId={run.request_id} />
        </div>
      )}
      <Fact label={t("agent.fact_id")}>
        <CopyValue value={run.id} label={t("agent.fact_id")} />
      </Fact>
      {children}
    </dl>
  );
}
