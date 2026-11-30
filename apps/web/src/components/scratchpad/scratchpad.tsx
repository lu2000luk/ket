// The scratchpad (08 §13, 03 §22, R-23): write a script, run it once with your own permissions, watch its console
// live. Read-only unless the write switch says Writes; writes in production need a confirmation (sent as
// `confirm: true`). Nothing is stored server side but an audit row; recent scratches stay in this browser (per env).
// Used by the `/scratchpad` page and the command-palette overlay, so it takes its scope as props.
//
// Layout (owner 2026-11-30, research in ui_research/scratchpad.md): one toolbar on the editor (files, write mode,
// More: language, timeout, recent, save; Run), the arguments as a second file beside the source, and one output surface: a Chrome-style
// console with one filter, real offsets from the run's start, the returned value as its last row and the outcome
// once, in the output header.
import { useNavigate } from "@tanstack/react-router";
import {
  ArrowLeft,
  ArrowUpRight,
  CircleX,
  Ellipsis,
  History,
  Lock,
  PenLine,
  Play,
  Sparkles,
  Square,
  TriangleAlert,
  Undo2,
  X,
} from "lucide-react";
import { memo, type ReactNode, useCallback, useEffect, useRef, useState } from "react";
import { AgentHelper, canUseHelper } from "@/components/agent/helper";
import type { AgentWorkspace, HelperSuggestion } from "@/components/agent/workspace";
import { CodeEditor } from "@/components/scripts/editor-loader";
import { GenerateWand } from "@/components/scripts/generate-wand";
import { ConfirmDialog, parseJson } from "@/components/scripts/parts";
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
import { JsonInspector, JsonLeaf, JsonText } from "@/components/ui/json-inspector";
import { Kbd } from "@/components/ui/kbd";
import {
  Menu,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuPopup,
  MenuRadioGroup,
  MenuRadioItem,
  MenuSeparator,
  MenuSub,
  MenuSubPopup,
  MenuSubTrigger,
  MenuTrigger,
} from "@/components/ui/menu";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Tip } from "@/components/ui/tooltip";
import type { AgentEvent } from "@/lib/agent";
import { ApiError, useApi } from "@/lib/api";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import {
  agentScratch,
  callDur,
  clearRecent,
  DEFAULT_TIMEOUT_MS,
  doneStatus,
  doneTimes,
  type Entry,
  entryText,
  formatOffset,
  loadRecent,
  prefill,
  pushRecent,
  type Recent,
  SCRATCH_OPS,
  SCRATCH_PERMISSION,
  type ScratchContext,
  scratchRunId,
  streamPath,
  toEntry,
} from "@/lib/scratchpad";
import type { Out } from "@/lib/scripts";
import { can, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

type Status = "idle" | "starting" | "running" | "cancelling" | "done" | "error" | "cancelled";
const LIVE = new Set<Status>(["starting", "running", "cancelling"]);
// the console keeps the newest 5,000 events and renders the last 500 of them
const ENTRY_MAX = 5000;
const RENDER_MAX = 500;
/** the timeouts offered (s); 30 s is the Op's maximum */
const TIMEOUTS = [1, 5, 10, 30];
type Filter = "all" | "log" | "call" | "error";
const FILTERS: Filter[] = ["all", "log", "call", "error"];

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
const SIDE_KEY = "ket.scratchpad.side";
type Side = "output" | "agent";
const loadSide = (): Side => (loadDraft(SIDE_KEY) === "agent" ? "agent" : "output");
const saveSide = (s: Side) => {
  try {
    localStorage.setItem(SIDE_KEY, s);
  } catch {
    // blocked storage: the choice lasts for this page only
  }
};

export function Scratchpad({
  org,
  project,
  env,
  initialContext,
  className,
  memberId,
}: {
  org: MeOrg;
  project: MeProject;
  env: MeEnv;
  initialContext?: ScratchContext;
  /** the height on wide screens (the page fills the window, the palette overlay a fixed share) */
  className?: string;
  /** the signed-in member: shows the agent helper beside the console (the page, not the palette overlay) */
  memberId?: string;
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
  const [timeoutS, setTimeoutS] = useState(DEFAULT_TIMEOUT_MS / 1000);
  const [args, setArgs] = useState("");
  const [file, setFile] = useState<"source" | "args">("source");
  const [status, setStatus] = useState<Status>("idle");
  const [problem, setProblem] = useState<string | null>(null);
  const [entries, setEntries] = useState<Entry[]>([]);
  const [runId, setRunId] = useState<string | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [recent, setRecent] = useState<Recent[]>(() => loadRecent(env.id));
  const [promoting, setPromoting] = useState(false);
  const helper = !!memberId && canUseHelper(project);
  const [side, setSideState] = useState<Side>(() => (helper ? loadSide() : "output"));
  const setSide = (v: Side) => {
    setSideState(v);
    saveSide(v);
  };
  // the source the agent last ran is in the editor; `mine` is the member's text it replaced (Restore)
  const [byAgent, setByAgent] = useState(false);
  const mine = useRef<string | null>(null);
  const agentCalls = useRef(new Map<string, number>());
  const stream = useRef<AbortController | null>(null);
  const statusRef = useRef(status);
  statusRef.current = status;
  const runIdRef = useRef(runId);
  runIdRef.current = runId;
  const alive = useRef(true);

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
  const parsedArgs = parseJson(args, undefined);
  const done = [...entries].reverse().find((e) => e.kind === "done");
  const blocked = !allowed
    ? t("scratch.no_permission")
    : !parsedArgs.ok
      ? t("scratch.args_invalid", { error: parsedArgs.error })
      : null;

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
      if (!e) return null;
      buf.push(e);
      if (!frame) frame = requestAnimationFrame(flush);
      return e;
    };
    try {
      for await (const m of api.sse(streamPath(env.id, id), {
        signal: ctl.signal,
        reconnect: true,
        maxReconnects: 5,
      })) {
        const e = add(m.event, m.data);
        if (e?.kind === "done") {
          flush();
          const outcome = doneStatus(e.data);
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
    if (live || blocked || !source.trim()) return;
    if (allowWrites && prod && !confirmed) return setConfirming(true);
    setConfirming(false);
    setProblem(null);
    setEntries([]);
    setRunId(null);
    setStatus("starting");
    const input: Record<string, unknown> = {
      env_id: env.id,
      source,
      lang,
      timeout_ms: timeoutS * 1000,
    };
    if (context) input.context = context;
    if (allowWrites) input.allow_writes = true;
    if (allowWrites && prod) input.confirm = true;
    if (parsedArgs.ok && parsedArgs.value !== undefined) input.args = parsedArgs.value;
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

  // the agent's work, as it happens (08 §13): each scratch it runs goes into the editor, and its run's events into
  // the console (the run belongs to this member, so its stream is ours to read)
  function onAgentEvents(fresh: AgentEvent[]) {
    for (const e of fresh) {
      const callId = String(e.payload.call_id ?? "");
      if (e.type === "tool.start") {
        const args = agentScratch(e.payload);
        if (!args) continue;
        agentCalls.current.set(callId, e.at);
        if (!byAgent && mine.current === null) mine.current = source;
        setSource(String(args.source));
        setLang(args.lang === "js" ? "js" : "ts");
        setFile("source");
        setByAgent(true);
      } else if (e.type === "tool.result" && agentCalls.current.has(callId) && e.payload.ok) {
        const id = scratchRunId(e.payload.content);
        if (!id || LIVE.has(statusRef.current)) continue;
        setProblem(null);
        setEntries([]);
        setRunId(id);
        setStatus("running");
        void follow(id, agentCalls.current.get(callId) ?? Date.now());
      }
    }
  }

  function restoreMine() {
    if (mine.current !== null) setSource(mine.current);
    mine.current = null;
    setByAgent(false);
  }

  // biome-ignore lint/correctness/useExhaustiveDependencies: setSide only sets state and storage
  const focusHelper = useCallback(() => setSide("agent"), []);

  const lines = source.split(/\n/).length;
  const workspace: AgentWorkspace = {
    kind: "scratch",
    label: t("helper.scratch_attached", { n: lines }),
    snapshot: () => ({
      kind: "scratch",
      source,
      lang,
      allow_writes: allowWrites,
      ...(context ? { context } : {}),
    }),
    preview: (p) =>
      p.op === SCRATCH_OPS.run && typeof p.input.source === "string" ? (
        <div className="flex min-w-0 flex-col gap-1.5">
          <p className="text-meta text-warning-foreground">
            {t(prod ? "helper.writes_card_production" : "helper.writes_card", { env: env.name })}
          </p>
          <pre className="max-h-64 overflow-auto rounded-lg border bg-muted px-3 py-2 font-mono text-mono">
            {p.input.source}
          </pre>
        </div>
      ) : null,
    approveLabel: (p) => (p.op === SCRATCH_OPS.run ? t("helper.run_with_writes") : undefined),
  };
  const suggestions: HelperSuggestion[] = [
    {
      label: t("helper.scratch_suggest_users"),
      text: t("helper.scratch_suggest_users"),
      send: true,
    },
    {
      label: t("helper.scratch_suggest_explain"),
      text: t("helper.scratch_suggest_explain"),
      send: true,
    },
    { label: t("helper.scratch_suggest_write"), text: t("helper.scratch_suggest_write_seed") },
  ];

  function restore(r: Recent) {
    if (live) return;
    setSource(r.source);
    setLang(r.lang === "js" ? "js" : "ts");
    setContext(r.context);
    setFile("source");
    setByAgent(false);
    mine.current = null;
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
  const times = done ? doneTimes(done.data) : null;
  const outcome = done ? doneStatus(done.data) : null;
  const sourceFile = lang === "js" ? "scratch.js" : "scratch.ts";

  return (
    <div
      className={cn(
        "grid min-h-0 gap-4 lg:grid-cols-[minmax(0,8fr)_minmax(0,7fr)] lg:grid-rows-[minmax(0,1fr)]",
        className,
      )}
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
        className="@container flex h-[60vh] max-h-[36rem] min-h-80 min-w-0 flex-col overflow-hidden rounded-xl border bg-card lg:h-auto lg:max-h-none lg:min-h-0"
      >
        <div className="flex h-11 shrink-0 items-center gap-2 border-b ps-3 pe-2">
          <Tabs value={file} onValueChange={(v) => setFile(v === "args" ? "args" : "source")}>
            <TabsList aria-label={t("scratch.files")} className="h-11 border-b-0">
              <TabsTab value="source" className="h-11 font-mono text-mono font-normal">
                {sourceFile}
              </TabsTab>
              <TabsTab value="args" className="h-11 font-mono text-mono font-normal">
                args.json
                {!parsedArgs.ok && (
                  <span
                    role="img"
                    aria-label={t("scratch.args_invalid_short")}
                    className="size-1.5 rounded-full bg-destructive"
                  />
                )}
              </TabsTab>
            </TabsList>
          </Tabs>
          {file === "args" && (
            <GenerateWand
              label={t("wand.generate_for", { field: t("scratch.args") })}
              disabled={!can(project, "scripts:write") || live}
              onGenerate={async (instruction) => {
                const out = await api.op<Out<"scripts.generate_test_input">>(
                  "scripts.generate_test_input",
                  {
                    env_id: env.id,
                    target: "args",
                    source,
                    ...(parsedArgs.ok && parsedArgs.value !== undefined
                      ? { current: { ctx: parsedArgs.value } }
                      : {}),
                    ...(instruction ? { instruction } : {}),
                  },
                );
                const before = args;
                setArgs(JSON.stringify(out.ctx ?? null, null, 2));
                toast.undo(t("wand.applied", { field: t("scratch.args") }), () => setArgs(before));
              }}
            />
          )}
          <div className="ms-auto flex shrink-0 items-center gap-1.5">
            <SegmentedControl size="sm" aria-label={t("scratch.write_mode")}>
              <Tip label={t("scratch.writes_off")}>
                <SegmentedControlItem
                  aria-pressed={!allowWrites}
                  data-pressed={allowWrites ? undefined : ""}
                  disabled={live}
                  onClick={() => setAllowWrites(false)}
                >
                  <Lock aria-hidden className="size-3" />
                  {/* a narrow editor keeps the icons; the tooltips name them */}
                  <span className="sr-only @[32rem]:not-sr-only">{t("scratch.read_only")}</span>
                </SegmentedControlItem>
              </Tip>
              <Tip
                label={t(prod ? "scratch.writes_on_production" : "scratch.writes_on", {
                  env: env.name,
                })}
              >
                <SegmentedControlItem
                  aria-pressed={allowWrites}
                  data-pressed={allowWrites ? "" : undefined}
                  disabled={live}
                  onClick={() => setAllowWrites(true)}
                  className={cn(
                    allowWrites &&
                      (prod
                        ? "text-destructive-foreground data-pressed:text-destructive-foreground"
                        : "text-warning-foreground data-pressed:text-warning-foreground"),
                  )}
                >
                  <PenLine aria-hidden className="size-3" />
                  <span className="sr-only @[32rem]:not-sr-only">{t("scratch.writes")}</span>
                </SegmentedControlItem>
              </Tip>
            </SegmentedControl>
            <Menu>
              <MenuTrigger
                render={<Button size="icon-sm" variant="ghost" aria-label={t("scratch.more")} />}
              >
                <Ellipsis aria-hidden />
              </MenuTrigger>
              <MenuPopup align="end">
                <MenuGroup>
                  <MenuGroupLabel>{t("scratch.lang")}</MenuGroupLabel>
                  <MenuRadioGroup
                    value={lang}
                    onValueChange={(v: string) => setLang(v === "js" ? "js" : "ts")}
                  >
                    <MenuRadioItem value="ts">TypeScript</MenuRadioItem>
                    <MenuRadioItem value="js">JavaScript</MenuRadioItem>
                  </MenuRadioGroup>
                </MenuGroup>
                <MenuSeparator />
                <MenuGroup>
                  <MenuGroupLabel>{t("scratch.timeout")}</MenuGroupLabel>
                  <MenuRadioGroup
                    value={String(timeoutS)}
                    onValueChange={(v: string) => setTimeoutS(Number(v))}
                  >
                    {TIMEOUTS.map((s) => (
                      <MenuRadioItem key={s} value={String(s)}>
                        {t("scratch.seconds", { n: s })}
                      </MenuRadioItem>
                    ))}
                  </MenuRadioGroup>
                </MenuGroup>
                <MenuSeparator />
                <RecentSub
                  recent={recent}
                  disabled={live}
                  onPick={restore}
                  onClear={() => {
                    clearRecent(env.id);
                    setRecent([]);
                  }}
                />
                <MenuItem
                  disabled={!can(project, "scripts:write") || !source.trim()}
                  onClick={() => setPromoting(true)}
                >
                  {t("scratch.save_as_script")}
                </MenuItem>
              </MenuPopup>
            </Menu>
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
                disabled={!!blocked || !source.trim()}
                tooltip={blocked ?? t("scratch.run")}
                shortcut="run"
              >
                <Play aria-hidden />
                {t("scratch.run")}
              </Button>
            )}
          </div>
        </div>
        {allowWrites && (
          // the one consequence line: what Writes means here (read-only needs none, the switch says it)
          <p
            className={cn(
              "flex shrink-0 items-center gap-2 border-b px-3 py-1.5 text-meta",
              prod
                ? "bg-destructive/8 text-destructive-foreground"
                : "bg-warning/8 text-warning-foreground",
            )}
          >
            <PenLine aria-hidden className="size-3 shrink-0" />
            {t(prod ? "scratch.writes_on_production" : "scratch.writes_on", { env: env.name })}
          </p>
        )}
        {context && (
          <p className="flex min-w-0 shrink-0 items-center gap-2 border-b px-3 py-1.5 text-meta">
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
        {byAgent && (
          <p className="flex min-w-0 shrink-0 items-center gap-2 border-b bg-gray-200 px-3 py-1.5 text-meta">
            <Sparkles aria-hidden className="size-3 shrink-0 text-muted-foreground" />
            <span className="min-w-0 flex-1 truncate">{t("helper.written_by_agent")}</span>
            {mine.current !== null && (
              <Button size="xs" variant="ghost" onClick={restoreMine} disabled={live}>
                <Undo2 aria-hidden />
                {t("helper.restore_mine")}
              </Button>
            )}
          </p>
        )}
        <div className="min-h-0 flex-1">
          {file === "source" ? (
            <CodeEditor
              root={`scratch/${env.id}`}
              path={sourceFile}
              value={source}
              onChange={(v) => {
                setSource(v);
                // the member's own edit makes it theirs again
                if (byAgent) {
                  setByAgent(false);
                  mine.current = null;
                }
              }}
              label={t("scratch.source")}
            />
          ) : (
            <CodeEditor
              root={`scratch/${env.id}`}
              path="args.json"
              value={args}
              onChange={setArgs}
              label={t("scratch.args")}
            />
          )}
        </div>
        {file === "args" && !parsedArgs.ok && (
          <p
            role="alert"
            className="shrink-0 border-t px-3 py-1.5 text-meta text-destructive-foreground"
          >
            {parsedArgs.error}
          </p>
        )}
      </section>

      <section
        aria-label={side === "agent" ? t("helper.title") : t("scratch.output")}
        className="@container flex h-[60vh] max-h-[36rem] min-h-80 min-w-0 flex-col overflow-hidden rounded-xl border bg-card lg:h-auto lg:max-h-none lg:min-h-0"
      >
        <div
          className="flex h-11 shrink-0 items-center gap-3 border-b ps-3 pe-3 text-meta"
          aria-live="polite"
        >
          {helper ? (
            <Tabs value={side} onValueChange={(v) => setSide(v === "agent" ? "agent" : "output")}>
              <TabsList className="h-11 border-b-0">
                <TabsTab value="output" className="h-11">
                  {t("scratch.console")}
                  {side === "agent" && live && (
                    <span aria-hidden className="size-1.5 rounded-full bg-info" />
                  )}
                </TabsTab>
                <TabsTab value="agent" className="h-11">
                  <Sparkles aria-hidden className="size-4" />
                  {t("helper.title")}
                </TabsTab>
              </TabsList>
            </Tabs>
          ) : (
            <span className="font-medium text-body">{t("scratch.console")}</span>
          )}
          {status !== "idle" && (
            <span className="ms-auto flex min-w-0 items-center gap-2">
              {outcome && outcome !== "ok" && outcome !== "cancelled" && (
                <span className="truncate text-destructive-foreground">{outcome}</span>
              )}
              {times?.wall !== undefined && (
                <span
                  className="hidden whitespace-nowrap text-muted-foreground tabular-nums @[28rem]:inline"
                  title={runId ? t("scratch.run_id", { id: runId }) : undefined}
                >
                  {t("scratch.times", {
                    wall: formatOffset(times.wall),
                    cpu: formatOffset(times.cpu ?? 0),
                  })}
                </span>
              )}
              <StatusBadge
                tone={tone}
                label={t(`scratch.status_${status}` as MessageKey)}
                title={
                  times?.wall !== undefined
                    ? t("scratch.times", {
                        wall: formatOffset(times.wall),
                        cpu: formatOffset(times.cpu ?? 0),
                      })
                    : undefined
                }
              />
            </span>
          )}
        </div>
        {helper && memberId && (
          // mounted while hidden: the agent's runs keep reaching the editor and console from the Console tab
          <div hidden={side !== "agent"} className="min-h-0 flex-1">
            <AgentHelper
              org={org}
              project={project}
              env={env}
              memberId={memberId}
              workspace={workspace}
              storageKey="scratch"
              context={null}
              suggestions={suggestions}
              introTitle={t("helper.scratch_title")}
              introBody={t("helper.scratch_body")}
              onFresh={onAgentEvents}
              onFocusRequest={focusHelper}
            />
          </div>
        )}
        <div hidden={side !== "output"} className="flex min-h-0 flex-1 flex-col">
          {problem && (
            <p
              role="alert"
              className="flex shrink-0 gap-2 break-words border-b bg-destructive/8 px-3 py-2 text-body text-destructive-foreground"
            >
              <CircleX aria-hidden className="mt-0.5 size-3.5 shrink-0" />
              {problem}
            </p>
          )}
          <Console entries={entries} live={live} />
        </div>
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

const matches = (f: Filter, e: Entry) => e.kind !== "done" && (f === "all" || e.kind === f);

/** The run's console: one filter, then the lines (Chrome-style rows), the returned value last. */
function Console({ entries, live }: { entries: Entry[]; live: boolean }) {
  const [filter, setFilter] = useState<Filter>("all");
  const list = useRef<HTMLDivElement>(null);
  const stick = useRef(true);
  const matching = entries.filter((e) => matches(filter, e));
  const shown = matching.length > RENDER_MAX ? matching.slice(-RENDER_MAX) : matching;
  const older = matching.length - shown.length;
  const count = (f: Filter) => entries.filter((e) => matches(f, e)).length;
  const done = entries.find((e) => e.kind === "done");
  const dropped = Number(done?.data.dropped ?? 0);

  // follow the tail unless the reader scrolled up
  // biome-ignore lint/correctness/useExhaustiveDependencies: re-run per new line
  useEffect(() => {
    const el = list.current;
    if (el && stick.current) el.scrollTop = el.scrollHeight;
  }, [entries, filter]);

  if (entries.length === 0)
    return (
      <div className="flex flex-1 flex-col items-center justify-center gap-2 px-4 text-center text-body text-muted-foreground">
        <p>{live ? t("scratch.waiting") : t("scratch.console_empty")}</p>
        {!live && (
          <p className="flex items-center gap-1 text-meta">
            <Kbd>{isMac() ? "⌘" : "Ctrl"}</Kbd>
            <Kbd>Enter</Kbd>
            {t("scratch.run_hint")}
          </p>
        )}
      </div>
    );

  return (
    <>
      <div className="flex shrink-0 items-center border-b px-3 py-2">
        <SegmentedControl size="sm" aria-label={t("scratch.filters")}>
          {FILTERS.map((f) => (
            <SegmentedControlItem
              key={f}
              aria-pressed={filter === f}
              data-pressed={filter === f ? "" : undefined}
              onClick={() => setFilter(f)}
            >
              {t(`scratch.kind_${f}` as MessageKey)}
              {f !== "all" && (
                <span className="text-muted-foreground tabular-nums">{count(f)}</span>
              )}
            </SegmentedControlItem>
          ))}
        </SegmentedControl>
      </div>
      {/* a div: role=log on an <ol> would orphan its items; live=off so a logging loop does not flood readers */}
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
        className="min-h-0 flex-1 overflow-auto font-mono text-mono outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset"
      >
        {older > 0 && (
          <p className="border-b px-3 py-1 text-muted-foreground">
            {t("scratch.console_older", { n: older })}
          </p>
        )}
        {shown.length === 0 ? (
          <p className="px-3 py-3 font-sans text-body text-muted-foreground">
            {t("scratch.filter_empty")}
          </p>
        ) : (
          shown.map((e) => <Line key={e.seq} e={e} />)
        )}
        {dropped > 0 && filter === "all" && (
          <p className="px-3 py-1 text-muted-foreground">{t("scratch.dropped", { n: dropped })}</p>
        )}
      </div>
    </>
  );
}

/** One console row: offset, an icon for the kind or level, the content. Warnings and errors tint the row. */
// memo: entries never change, so a console flush re-renders only the new rows
const Line = memo(function Line({ e }: { e: Entry }) {
  const d = e.data;
  const level = e.kind === "log" ? String(d.level ?? "info") : null;
  const warn = level === "warn";
  const error = e.kind === "error" || level === "error";
  const icon: ReactNode = error ? (
    <CircleX aria-hidden className="size-3" />
  ) : warn ? (
    <TriangleAlert aria-hidden className="size-3" />
  ) : e.kind === "call" ? (
    <ArrowUpRight aria-hidden className="size-3 text-muted-foreground" />
  ) : e.kind === "result" ? (
    <ArrowLeft aria-hidden className="size-3 text-muted-foreground" />
  ) : null;
  return (
    <div
      data-kind={e.kind}
      data-level={level ?? undefined}
      className={cn(
        "grid grid-cols-[4.25rem_0.75rem_minmax(0,1fr)] gap-x-2 border-b px-3 py-1 last:border-b-0",
        warn && "bg-warning/8 text-warning-foreground",
        error && "bg-destructive/8 text-destructive-foreground",
        level === "debug" && "text-muted-foreground",
      )}
    >
      <time
        className="text-end text-muted-foreground tabular-nums"
        dateTime={new Date(e.at).toISOString()}
        title={formatDateTime(new Date(e.at).toISOString())}
      >
        {formatOffset(e.t)}
      </time>
      <span className="flex h-lh items-center">
        {icon}
        {level && level !== "info" && level !== "log" && <span className="sr-only">{level}</span>}
      </span>
      <div className="min-w-0 whitespace-pre-wrap [overflow-wrap:anywhere]">
        <LineBody e={e} />
      </div>
    </div>
  );
});

/** A console row's content: a log's message (JSON in it as trees), a call with its time, the returned value, an
 * error with its stack. */
function LineBody({ e }: { e: Entry }) {
  const d = e.data;
  switch (e.kind) {
    case "log":
      return typeof d.message === "string" ? (
        <JsonText text={d.message} attrs={d.attrs} label={t("scratch.logged_value")} />
      ) : (
        <JsonInspector
          value={d.args ?? d.value ?? d}
          label={t("scratch.logged_value")}
          framed={false}
        />
      );
    case "call": {
      const st = String(d.outcome ?? d.status ?? "ok");
      return (
        <span className={st === "ok" ? "text-muted-foreground" : "text-warning-foreground"}>
          {entryText(e)}
          <span className="text-muted-foreground tabular-nums"> · {formatOffset(callDur(d))}</span>
        </span>
      );
    }
    case "result": {
      const v = "value" in d ? d.value : d;
      return (
        <>
          {v !== null && typeof v === "object" ? (
            <JsonInspector value={v} label={t("scratch.result")} framed={false} expandDepth={1} />
          ) : (
            <JsonLeaf value={v} />
          )}
          {d.truncated ? (
            <span className="block font-sans text-meta text-warning-foreground">
              {t("scratch.result_truncated")}
            </span>
          ) : null}
        </>
      );
    }
    case "error": {
      const stack = d.stack ?? (d.details as { stack?: unknown } | undefined)?.stack;
      return (
        <>
          {entryText(e)}
          {typeof stack === "string" && <span className="block">{stack}</span>}
        </>
      );
    }
    default:
      return null;
  }
}

/** The recent scratches of this env (kept in this browser), a submenu of the toolbar's More menu. */
function RecentSub({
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
  return (
    <MenuSub>
      <MenuSubTrigger disabled={disabled}>
        <History aria-hidden />
        {t("scratch.recent")}
      </MenuSubTrigger>
      <MenuSubPopup className="w-80">
        {recent.length === 0 ? (
          <MenuItem disabled>{t("scratch.recent_empty")}</MenuItem>
        ) : (
          <>
            {recent.map((r) => (
              <MenuItem
                key={`${r.at}-${r.source.length}`}
                onClick={() => onPick(r)}
                className="h-auto flex-col items-start gap-0 py-1.5"
              >
                <span className="w-full truncate font-mono text-mono">
                  {r.source.split("\n").find((l) => l.trim()) ?? ""}
                </span>
                <span className="w-full truncate text-meta text-muted-foreground">
                  {formatAgo(new Date(r.at).toISOString())}
                  {r.context ? ` · ${r.context.kind}: ${r.context.id}` : ""}
                </span>
              </MenuItem>
            ))}
            <MenuSeparator />
            <MenuItem onClick={onClear}>{t("scratch.recent_clear")}</MenuItem>
          </>
        )}
      </MenuSubPopup>
    </MenuSub>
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
