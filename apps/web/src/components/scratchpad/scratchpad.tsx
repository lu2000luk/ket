// The scratchpad (08 §13, 03 §22, R-23): write a script, run it once with your own permissions, watch its console
// live. Read-only unless "Allow writes" is on; writes in production need a confirmation (sent as `confirm: true`).
// Nothing is stored server side but an audit row; recent scratches stay in this browser (per env).
// Used by the `/scratchpad` page and the command-palette overlay, so it takes its scope as props.
import { useNavigate } from "@tanstack/react-router";
import { Braces, Play, Square, Timer, X } from "lucide-react";
import { useEffect, useId, useRef, useState } from "react";
import { CodeEditor } from "@/components/scripts/editor-loader";
import { ConfirmDialog, JsonField, parseJson } from "@/components/scripts/parts";
import { Spans } from "@/components/scripts/test-panel";
import { isMac } from "@/components/shell/hotkeys";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Kbd } from "@/components/ui/kbd";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { ApiError, useApi } from "@/lib/api";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
import {
  callDur,
  callSpans,
  clearRecent,
  DEFAULT_TIMEOUT_MS,
  type Entry,
  type EntryKind,
  entryText,
  loadRecent,
  MAX_TIMEOUT_MS,
  prefill,
  pushRecent,
  type Recent,
  SCRATCH_OPS,
  SCRATCH_PERMISSION,
  type ScratchContext,
  streamPath,
  toEntry,
} from "@/lib/scratchpad";
import { formatUs } from "@/lib/scripts";
import { can, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { JsonTree } from "./json-tree";

type Status = "idle" | "starting" | "running" | "cancelling" | "done" | "error" | "cancelled";
const LIVE = new Set<Status>(["starting", "running", "cancelling"]);
const KINDS: EntryKind[] = ["log", "call", "result", "error", "done"];
// the console keeps the newest 5,000 events and renders the last 500 of them
const ENTRY_MAX = 5000;
const RENDER_MAX = 500;

// a context scratch keeps its own draft, so an overlay closed by Esc or an outside click loses nothing
const draftKey = (envId: string, ctx?: ScratchContext) =>
  `ket.scratchpad.draft.${envId}${ctx ? `.${ctx.kind}.${ctx.id}` : ""}`;
function loadDraft(key: string): string | null {
  try {
    return localStorage.getItem(key);
  } catch {
    return null;
  }
}

export function Scratchpad({
  org,
  project,
  env,
  initialContext,
  className,
}: {
  org: MeOrg;
  project: MeProject;
  env: MeEnv;
  initialContext?: ScratchContext;
  className?: string;
}) {
  const api = useApi();
  const navigate = useNavigate();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const prod = env.kind === "production";
  const [context, setContext] = useState<ScratchContext | undefined>(initialContext);
  // a page context prefills its loader line; otherwise the last unsent draft of this env comes back
  const draft = draftKey(env.id, initialContext);
  const [source, setSource] = useState(() => loadDraft(draft) ?? prefill(initialContext));
  const [lang, setLang] = useState<"ts" | "js">("ts");
  const [allowWrites, setAllowWrites] = useState(false);
  const [timeoutS, setTimeoutS] = useState(String(DEFAULT_TIMEOUT_MS / 1000));
  const [args, setArgs] = useState("");
  const [status, setStatus] = useState<Status>("idle");
  const [problem, setProblem] = useState<string | null>(null);
  const [entries, setEntries] = useState<Entry[]>([]);
  const [runId, setRunId] = useState<string | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [tab, setTab] = useState("console");
  const [recent, setRecent] = useState<Recent[]>(() => loadRecent(env.id));
  const [promoting, setPromoting] = useState(false);
  const stream = useRef<AbortController | null>(null);
  const statusRef = useRef(status);
  statusRef.current = status;
  const runIdRef = useRef(runId);
  runIdRef.current = runId;
  const alive = useRef(true);
  const writesHelp = useId();

  // leaving mid-run (overlay closed, navigation) cancels the run: nobody would see it or be able to stop it
  // biome-ignore lint/correctness/useExhaustiveDependencies: unmount only
  useEffect(() => {
    alive.current = true;
    return () => {
      alive.current = false;
      stream.current?.abort();
      const id = runIdRef.current;
      if (id && LIVE.has(statusRef.current))
        api.op(SCRATCH_OPS.cancel, { env_id: env.id, run_id: id }).catch(() => {});
    };
  }, []);
  useEffect(() => {
    try {
      localStorage.setItem(draft, source);
    } catch {
      // blocked storage: the draft just is not kept
    }
  }, [draft, source]);

  const allowed = can(project, SCRATCH_PERMISSION);
  const live = LIVE.has(status);
  const timeoutMs = Math.round(Number(timeoutS) * 1000);
  const timeoutBad = !Number.isFinite(timeoutMs) || timeoutMs < 100 || timeoutMs > MAX_TIMEOUT_MS;
  const parsedArgs = parseJson(args, undefined);
  const last = (k: EntryKind) => [...entries].reverse().find((e) => e.kind === k);
  const result = last("result");
  const done = last("done");

  async function follow(id: string, startedAt: number) {
    stream.current?.abort();
    const ctl = new AbortController();
    stream.current = ctl;
    let seq = 0;
    // events are buffered and flushed once per frame: a logging loop must not re-render per line
    let buf: Entry[] = [];
    let frame = 0;
    const flush = () => {
      cancelAnimationFrame(frame);
      frame = 0;
      if (!buf.length || ctl.signal.aborted) return;
      const batch = buf;
      buf = [];
      setEntries((xs) => {
        const all = xs.concat(batch);
        return all.length > ENTRY_MAX ? all.slice(-ENTRY_MAX) : all;
      });
    };
    const add = (event: string, data: unknown) => {
      const e = toEntry(seq++, event, data, startedAt);
      if (!e) return;
      buf.push(e);
      if (!frame) frame = requestAnimationFrame(flush);
    };
    try {
      for await (const m of api.sse(streamPath(env.id, id), {
        signal: ctl.signal,
        reconnect: true,
        maxReconnects: 5,
      })) {
        add(m.event, m.data);
        if (m.event === "done") {
          flush();
          const outcome = (m.data as { outcome?: string } | null)?.outcome;
          // timeout, memory/cpu limit, killed... are failures, not a green Done
          setStatus(
            outcome === "cancelled" || statusRef.current === "cancelling"
              ? "cancelled"
              : outcome && outcome !== "ok"
                ? "error"
                : "done",
          );
          return;
        }
      }
      flush();
      if (LIVE.has(statusRef.current)) setStatus("done");
    } catch (e) {
      if (ctl.signal.aborted) return;
      // a script error arrives as the stream's `error` event; a dropped stream as a network error
      const err = e instanceof ApiError ? e : null;
      add("error", {
        code: err?.code ?? "stream_failed",
        message: errorMessage(e),
        details: err?.details,
      });
      flush();
      setStatus(statusRef.current === "cancelling" ? "cancelled" : "error");
    }
  }

  async function run(confirmed = false) {
    if (live || !allowed || timeoutBad || !parsedArgs.ok || !source.trim()) return;
    if (allowWrites && prod && !confirmed) return setConfirming(true);
    setConfirming(false);
    setProblem(null);
    setEntries([]);
    setRunId(null);
    setStatus("starting");
    const input: Record<string, unknown> = { env_id: env.id, source, lang, timeout_ms: timeoutMs };
    if (context) input.context = context;
    if (allowWrites) input.allow_writes = true;
    if (allowWrites && prod) input.confirm = true;
    if (parsedArgs.value !== undefined) input.args = parsedArgs.value;
    const startedAt = Date.now();
    try {
      const out = await api.op<{ run_id: string }>(SCRATCH_OPS.run, input);
      if (!alive.current) {
        // unmounted while starting: nobody follows this run
        api.op(SCRATCH_OPS.cancel, { env_id: env.id, run_id: out.run_id }).catch(() => {});
        return;
      }
      setRunId(out.run_id);
      setStatus("running");
      setRecent(pushRecent(env.id, { source, lang, context, at: startedAt }));
      void follow(out.run_id, startedAt);
    } catch (e) {
      setStatus("error");
      if (e instanceof ApiError && e.code === "confirmation_required") return setConfirming(true);
      setProblem(
        e instanceof ApiError && e.details?.reason === "scratch_read_only"
          ? t("scratch.read_only_refused")
          : errorMessage(e),
      );
    }
  }

  async function cancel() {
    if (!runId || !live) return;
    setStatus("cancelling");
    try {
      await api.op(SCRATCH_OPS.cancel, { env_id: env.id, run_id: runId });
    } catch (e) {
      // the run may have finished meanwhile: the stream's `done` settles the status
      toast.error(e);
      if (statusRef.current === "cancelling") setStatus("running");
    }
  }

  function restore(r: Recent) {
    if (live) return;
    setSource(r.source);
    setLang(r.lang === "js" ? "js" : "ts");
    setContext(r.context);
    setTab("console");
  }

  const tone: Tone =
    status === "error"
      ? "error"
      : status === "done"
        ? "success"
        : status === "cancelled"
          ? "warning"
          : live
            ? "info"
            : "neutral";
  const statusBadge = (
    <StatusBadge tone={tone} label={t(`scratch.status_${status}` as MessageKey)} />
  );

  return (
    <div
      className={cn("grid min-h-0 gap-4 lg:grid-cols-[minmax(0,3fr)_minmax(0,2fr)]", className)}
      onKeyDownCapture={(e) => {
        // Mod+Enter runs from anywhere in the scratchpad, Monaco included (it would insert a line), but not from
        // its dialogs (their portals bubble through this tree)
        if (
          e.key === "Enter" &&
          (e.metaKey || e.ctrlKey) &&
          !(e.target as Element).closest?.("[role=dialog],[role=alertdialog]")
        ) {
          e.preventDefault();
          e.stopPropagation();
          void run();
        }
      }}
    >
      <section
        aria-label={t("scratch.editor")}
        className="flex min-h-0 min-w-0 flex-col overflow-hidden rounded-xl border bg-card"
      >
        <div className="flex min-h-11 shrink-0 flex-wrap items-center gap-2 border-b px-2 py-1.5">
          {live ? (
            <Button
              size="sm"
              variant="destructive-outline"
              onClick={() => void cancel()}
              loading={status === "cancelling"}
              disabled={!runId}
            >
              <Square aria-hidden />
              {t("scratch.cancel")}
            </Button>
          ) : (
            <Button
              size="sm"
              onClick={() => void run()}
              disabled={!allowed || timeoutBad || !parsedArgs.ok || !source.trim()}
              aria-keyshortcuts="Meta+Enter Control+Enter"
              title={`${isMac() ? "⌘" : "Ctrl"}+Enter`}
            >
              <Play aria-hidden />
              {t("scratch.run")}
            </Button>
          )}
          <Select
            items={[
              { value: "ts", label: "TypeScript" },
              { value: "js", label: "JavaScript" },
            ]}
            value={lang}
            onValueChange={(v) => setLang(v === "js" ? "js" : "ts")}
          >
            <SelectTrigger size="sm" aria-label={t("scratch.lang")} className="w-28">
              <SelectValue />
            </SelectTrigger>
            <SelectPopup>
              <SelectItem value="ts">TypeScript</SelectItem>
              <SelectItem value="js">JavaScript</SelectItem>
            </SelectPopup>
          </Select>
          {/* biome-ignore lint/a11y/noLabelWithoutControl: the Input renders the control inside the label */}
          <label
            className="flex items-center gap-1.5 text-meta text-muted-foreground"
            title={t("scratch.timeout")}
          >
            <Timer aria-hidden className="size-3.5" />
            <span className="sr-only">{t("scratch.timeout")}</span>
            <Input
              size="sm"
              type="number"
              min={0.1}
              max={MAX_TIMEOUT_MS / 1000}
              step={1}
              value={timeoutS}
              aria-invalid={timeoutBad || undefined}
              onChange={(e) => setTimeoutS(e.target.value)}
              className="w-16"
            />
          </label>
          {/* biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label */}
          <label className="flex cursor-pointer items-center gap-2 text-body">
            <Switch
              checked={allowWrites}
              onCheckedChange={setAllowWrites}
              disabled={live}
              aria-describedby={writesHelp}
            />
            {t("scratch.allow_writes")}
          </label>
          {/* the Run shortcut is in its title and the empty output state, not here: the toolbar stays one row */}
          <Button
            size="sm"
            variant="ghost"
            className="ms-auto"
            onClick={() => setPromoting(true)}
            disabled={!can(project, "scripts:write") || !source.trim()}
          >
            {t("scratch.save_as_script")}
          </Button>
        </div>
        <p
          id={writesHelp}
          className={cn(
            "border-b px-3 py-1.5 text-meta",
            allowWrites && prod
              ? "bg-destructive/8 text-destructive-foreground"
              : allowWrites
                ? "bg-warning/8 text-warning-foreground"
                : "text-muted-foreground",
          )}
        >
          {allowWrites
            ? t(prod ? "scratch.writes_on_production" : "scratch.writes_on", { env: env.name })
            : t("scratch.writes_off")}
        </p>
        {!allowed && (
          <p role="alert" className="border-b px-3 py-1.5 text-body text-destructive-foreground">
            {t("scratch.no_permission")}
          </p>
        )}
        {context && (
          <p className="flex min-w-0 items-center gap-2 border-b px-3 py-1.5 text-meta">
            <span className="text-muted-foreground">{t("scratch.context")}</span>
            <Badge
              variant="outline"
              className="min-w-0 shrink font-mono"
              title={`${context.kind}: ${context.id}`}
            >
              <span className="truncate">
                {context.kind}: {context.id}
              </span>
            </Badge>
            <Button
              size="icon-xs"
              variant="ghost"
              aria-label={t("scratch.context_remove")}
              onClick={() => setContext(undefined)}
              disabled={live}
            >
              <X aria-hidden />
            </Button>
          </p>
        )}
        <div className="h-[55vh] min-h-64">
          <CodeEditor
            root={`scratch/${env.id}`}
            path={lang === "js" ? "scratch.js" : "scratch.ts"}
            value={source}
            onChange={setSource}
            label={t("scratch.source")}
          />
        </div>
        <details className="border-t text-body">
          <summary className="flex h-9 w-full cursor-pointer items-center gap-2 px-3 text-meta text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring">
            <Braces aria-hidden className="size-3.5" />
            {t("scratch.args")}
          </summary>
          <div className="px-3 pb-3">
            <JsonField
              label={t("scratch.args_json")}
              value={args}
              onChange={setArgs}
              rows={4}
              error={parsedArgs.ok ? null : parsedArgs.error}
            />
          </div>
        </details>
      </section>

      <section
        aria-label={t("scratch.output")}
        className="flex min-h-0 min-w-0 flex-col overflow-hidden rounded-xl border bg-card"
      >
        <div
          className="flex min-h-11 shrink-0 flex-wrap items-center gap-2 border-b px-3 py-1.5 text-meta"
          aria-live="polite"
        >
          {statusBadge}
          {status === "error" && done && typeof done.data.outcome === "string" && (
            <span className="text-destructive-foreground">{done.data.outcome}</span>
          )}
          {runId && (
            <code
              className="min-w-0 max-w-full truncate font-mono text-mono text-muted-foreground"
              title={runId}
            >
              {runId}
            </code>
          )}
          {done && typeof done.data.wall_us === "number" && (
            <span className="ms-auto text-muted-foreground tabular-nums">
              {t("scratch.times", {
                cpu: formatUs(Number(done.data.cpu_us ?? 0)),
                wall: formatUs(Number(done.data.wall_us ?? 0)),
              })}
            </span>
          )}
        </div>
        {problem && (
          <p
            role="alert"
            className="break-words border-b px-3 py-2 text-body text-destructive-foreground"
          >
            {problem}
          </p>
        )}
        <Tabs
          value={tab}
          onValueChange={(v) => setTab(String(v))}
          className="flex min-h-0 flex-1 flex-col gap-0 p-3"
        >
          <TabsList className="w-fit">
            <TabsTab value="console">{t("scratch.console")}</TabsTab>
            <TabsTab value="result">{t("scratch.result")}</TabsTab>
            <TabsTab value="timeline">{t("scratch.timeline")}</TabsTab>
            <TabsTab value="recent">{t("scratch.recent")}</TabsTab>
          </TabsList>
          <TabsPanel value="console" className="mt-3">
            <Console entries={entries} />
          </TabsPanel>
          <TabsPanel value="result" className="mt-3">
            {result?.data.truncated ? (
              <p role="note" className="mb-2 text-sm text-warning-foreground">
                {t("scratch.result_truncated")}
              </p>
            ) : null}
            {result ? (
              <JsonTree
                value={"value" in result.data ? result.data.value : result.data}
                label={t("scratch.result")}
              />
            ) : (
              <p className="text-muted-foreground text-sm">{t("scratch.no_result")}</p>
            )}
          </TabsPanel>
          <TabsPanel value="timeline" className="mt-3">
            <Timeline entries={entries} />
          </TabsPanel>
          <TabsPanel value="recent" className="mt-3">
            <RecentList
              recent={recent}
              disabled={live}
              onPick={restore}
              onClear={() => {
                clearRecent(env.id);
                setRecent([]);
              }}
            />
          </TabsPanel>
        </Tabs>
      </section>

      <ConfirmDialog
        open={confirming}
        onOpenChange={setConfirming}
        title={t("scratch.confirm_title", { env: env.name })}
        body={t("scratch.confirm_body")}
        confirm={t("scratch.confirm_run")}
        production
        pending={false}
        onConfirm={() => void run(true)}
      />
      <PromoteDialog
        open={promoting}
        onOpenChange={setPromoting}
        onSave={async (name) => {
          const out = await api.op<{ id?: string; script?: { id: string } }>(SCRATCH_OPS.promote, {
            env_id: env.id,
            source,
            lang,
            name,
          });
          const id = out.script?.id ?? out.id;
          toast.success(t("scratch.promoted", { name }));
          setPromoting(false);
          if (id) void navigate({ href: `${base}/scripts/${encodeURIComponent(id)}` });
        }}
      />
    </div>
  );
}

const fmtT = (us: number) =>
  us < 1000 ? `+${Math.round(us)} µs` : `+${(us / 1000).toFixed(1)} ms`;

function Console({ entries }: { entries: Entry[] }) {
  const [hidden, setHidden] = useState<Set<EntryKind>>(() => new Set());
  const list = useRef<HTMLDivElement>(null);
  const stick = useRef(true);
  const matching = entries.filter((e) => !hidden.has(e.kind));
  const shown = matching.length > RENDER_MAX ? matching.slice(-RENDER_MAX) : matching;
  const older = matching.length - shown.length;
  const counts = Object.fromEntries(KINDS.map((k) => [k, 0])) as Record<EntryKind, number>;
  for (const e of entries) counts[e.kind]++;

  // follow the tail unless the reader scrolled up
  // biome-ignore lint/correctness/useExhaustiveDependencies: re-run per new line
  useEffect(() => {
    const el = list.current;
    if (el && stick.current) el.scrollTop = el.scrollHeight;
  }, [entries, hidden]);

  return (
    <div className="flex flex-col gap-2">
      <fieldset className="flex flex-wrap gap-1.5">
        <legend className="sr-only">{t("scratch.filters")}</legend>
        {KINDS.map((k) => (
          <Button
            key={k}
            size="xs"
            variant={hidden.has(k) ? "ghost" : "outline"}
            aria-pressed={!hidden.has(k)}
            onClick={() =>
              setHidden((h) => {
                const n = new Set(h);
                if (!n.delete(k)) n.add(k);
                return n;
              })
            }
          >
            {t(`scratch.kind_${k}` as MessageKey)}
            <span className="text-muted-foreground tabular-nums">{counts[k]}</span>
          </Button>
        ))}
      </fieldset>
      {entries.length === 0 ? (
        <div className="flex flex-col items-center gap-2 rounded-xl border border-dashed px-4 py-10 text-center text-body text-muted-foreground">
          <p>{t("scratch.console_empty")}</p>
          <p className="flex items-center gap-1 text-meta">
            <Kbd>{isMac() ? "⌘" : "Ctrl"}</Kbd>
            <Kbd>Enter</Kbd>
            {t("scratch.run_hint")}
          </p>
        </div>
      ) : (
        // a div: role=log on an <ol> would orphan its items; live=off so a logging loop does not flood readers
        <div
          ref={list}
          role="log"
          aria-live="off"
          // biome-ignore lint/a11y/noNoninteractiveTabindex: a scrollable box must be keyboard scrollable
          tabIndex={0}
          aria-label={t("scratch.console")}
          onScroll={(e) => {
            const el = e.currentTarget;
            stick.current = el.scrollHeight - el.scrollTop - el.clientHeight < 24;
          }}
          className="flex max-h-[50vh] flex-col overflow-auto rounded-xl border bg-background py-1 font-mono text-mono outline-none focus-visible:ring-2 focus-visible:ring-ring"
        >
          {older > 0 && (
            <p className="px-2 py-0.5 text-muted-foreground">
              {t("scratch.console_older", { n: older })}
            </p>
          )}
          {shown.map((e) => (
            <div
              key={e.seq}
              data-kind={e.kind}
              className={cn(
                "grid grid-cols-[5.5rem_3.5rem_1fr] gap-2 px-2 py-0.5 hover:bg-muted",
                e.kind === "error" && "text-destructive-foreground",
                e.kind === "call" && "text-info-foreground",
                e.kind === "log" && e.data.level === "warn" && "text-warning-foreground",
              )}
            >
              <time
                className="text-muted-foreground tabular-nums"
                dateTime={new Date(e.at).toISOString()}
                title={formatDateTime(new Date(e.at).toISOString())}
              >
                {fmtT(e.t)}
              </time>
              <span className="truncate text-muted-foreground">
                {e.kind === "log" ? String(e.data.level ?? "log") : e.kind}
              </span>
              <span className="min-w-0 whitespace-pre-wrap break-all">
                {entryText(e)}
                {e.kind === "call" && (
                  <span className="text-muted-foreground"> · {formatUs(callDur(e.data))}</span>
                )}
                {e.kind === "error" &&
                  typeof (e.data.details as { stack?: unknown })?.stack === "string" && (
                    <span className="block text-muted-foreground">
                      {String((e.data.details as { stack: string }).stack)}
                    </span>
                  )}
              </span>
            </div>
          ))}
        </div>
      )}
    </div>
  );
}

/** Bridge calls as a waterfall, with the run's milestones (result, errors, done) listed after it. */
function Timeline({ entries }: { entries: Entry[] }) {
  const spans = callSpans(entries);
  const marks = entries.filter(
    (e) => e.kind === "result" || e.kind === "error" || e.kind === "done",
  );
  if (spans.length === 0 && marks.length === 0)
    return <p className="text-muted-foreground text-sm">{t("scratch.timeline_empty")}</p>;
  return (
    <div className="flex flex-col gap-3">
      {spans.length > 0 ? (
        <Spans spans={spans} />
      ) : (
        <p className="text-muted-foreground text-sm">{t("scratch.no_calls")}</p>
      )}
      <ol aria-label={t("scratch.milestones")} className="flex flex-col gap-1 text-xs">
        {marks.map((e) => (
          <li key={e.seq} className="flex gap-2">
            <span className="w-20 text-muted-foreground tabular-nums">{fmtT(e.t)}</span>
            <span className={cn(e.kind === "error" && "text-destructive-foreground")}>
              {entryText(e)}
            </span>
          </li>
        ))}
      </ol>
    </div>
  );
}

function RecentList({
  recent,
  disabled,
  onPick,
  onClear,
}: {
  recent: Recent[];
  disabled: boolean;
  onPick: (r: Recent) => void;
  onClear: () => void;
}) {
  if (recent.length === 0)
    return <p className="text-muted-foreground text-sm">{t("scratch.recent_empty")}</p>;
  return (
    <div className="flex flex-col gap-2">
      <p className="text-muted-foreground text-xs">{t("scratch.recent_body")}</p>
      <ul className="flex flex-col gap-1">
        {recent.map((r) => (
          <li key={`${r.at}-${r.source.length}`}>
            <button
              type="button"
              disabled={disabled}
              onClick={() => onPick(r)}
              className="flex w-full min-w-0 flex-col items-start gap-0.5 rounded-lg border px-3 py-2 text-start outline-none hover:bg-muted focus-visible:ring-2 focus-visible:ring-ring disabled:opacity-64"
            >
              <span className="w-full truncate font-mono text-mono">
                {r.source.split("\n").find((l) => l.trim()) ?? ""}
              </span>
              <span className="w-full truncate text-meta text-muted-foreground">
                {formatDateTime(new Date(r.at).toISOString())} · {r.lang}
                {r.context ? ` · ${r.context.kind}: ${r.context.id}` : ""}
              </span>
            </button>
          </li>
        ))}
      </ul>
      <div>
        <Button size="xs" variant="ghost" onClick={onClear}>
          {t("scratch.recent_clear")}
        </Button>
      </div>
    </div>
  );
}

function PromoteDialog({
  open,
  onOpenChange,
  onSave,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  onSave: (name: string) => Promise<void>;
}) {
  const [name, setName] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => {
    if (open) setError(null);
  }, [open]);
  return (
    <Dialog open={open} onOpenChange={(o) => !busy && onOpenChange(o)}>
      <DialogPopup>
        <form
          onSubmit={async (e) => {
            e.preventDefault();
            if (!name.trim()) return;
            setBusy(true);
            setError(null);
            try {
              await onSave(name.trim());
            } catch (err) {
              setError(errorMessage(err));
            } finally {
              setBusy(false);
            }
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("scratch.save_as_script")}</DialogTitle>
            <DialogDescription>{t("scratch.promote_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <Field>
              <FieldLabel>{t("scratch.script_name")}</FieldLabel>
              <Input
                value={name}
                onChange={(e) => setName(e.target.value)}
                maxLength={200}
                required
              />
            </Field>
            {error && (
              <p role="alert" className="mt-2 break-words text-destructive-foreground text-sm">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <Button
              variant="outline"
              type="button"
              onClick={() => onOpenChange(false)}
              disabled={busy}
            >
              {t("common.cancel")}
            </Button>
            <Button type="submit" loading={busy} disabled={!name.trim()}>
              {t("scratch.promote")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
