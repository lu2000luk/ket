// The agent side panel (07 §5.13): a right-hand docked panel from 1024 px (a sheet below), toggled with ⌘J or the
// top-bar button, its open state and run remembered per viewer. Pages reach it through `useAgent().ask(...)` and
// `openRun(id)`; the top bar adds "Explain this chart" on an insight and "Ask for an insight" on the insights pages.
// The agent has no page of its own (owner item 3c): the history is the header's menu, and Expand turns the panel
// into a wide view of the run (Conversation, Timeline, Audit) in the content area's place.
// shortcut: those two start an agent run (or fill the composer) instead of #113's NL→insight / explain Ops; switch
// to them when #113 lands on this branch.
import { useLocation } from "@tanstack/react-router";
import { ChartLine, Maximize2, Minimize2, Plus, Sparkles, X } from "lucide-react";
import {
  createContext,
  lazy,
  type ReactNode,
  Suspense,
  useCallback,
  useContext,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { Button } from "@/components/ui/button";
import { Kbd } from "@/components/ui/kbd";
import { Sheet, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { Spinner } from "@/components/ui/spinner";
import { Tip } from "@/components/ui/tooltip";
import { shortcutText } from "@/lib/actions";
import { type AgentRun, formatMicros, pageContext, prefs, useRun } from "@/lib/agent";
import { holdHeights } from "@/lib/held-heights";
import { t } from "@/lib/i18n";
import { can, type Me, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import { cn } from "@/lib/utils";
import { Conversation, type Seed } from "./conversation";
import { RunHistory } from "./history";
import { Ago, RunStatusBadge } from "./parts";
import type { RunTab } from "./wide";
import { usePageWorkspace, WorkspaceProvider } from "./workspace";

// its Timeline and Audit tabs (two data grids) load only when a run is expanded, not with every page
const WideRun = lazy(() => import("./wide").then((m) => ({ default: m.WideRun })));

interface AgentScope {
  me: Me;
  org?: MeOrg;
  project?: MeProject;
  env?: MeEnv;
}

interface AgentApi {
  open: boolean;
  setOpen: (v: boolean) => void;
  /** the top-bar button: an embedded helper when the page has one, else the side panel */
  toggle: (v: boolean) => void;
  runId: string | null;
  setRunId: (id: string | null) => void;
  /**
   * opens the panel on a run; `wide` opens the wide view on `tab` (links to a run, the old run URLs), over the page
   * at `at` (default: the current one)
   */
  openRun: (id: string, o?: { wide?: boolean; tab?: RunTab; at?: string }) => void;
  /** the wide view: the panel in the content area's place, with the run's Timeline and Audit tabs; it belongs to
   * the page it opened over, so navigating leaves it */
  wide: boolean;
  setWide: (v: boolean) => void;
  tab: RunTab;
  setTab: (tab: RunTab) => void;
  /** opens the panel on a new conversation with `text` in the composer, or sent at once with `send` */
  ask: (s: Omit<Seed, "n">) => void;
  seed?: Seed;
  /**
   * A page with its own agent helper (the scratchpad, the script editor; 08 §13): while one is mounted the side
   * panel stays closed and ⌘J / the top-bar button bring up that helper instead.
   */
  embedded: boolean;
  embed: (focus: (() => void) | null) => void;
}

const AgentContext = createContext<AgentApi | null>(null);

/** The panel's controls (null outside an environment or without agent:read). */
export const useAgent = () => useContext(AgentContext);

export function AgentProvider({ scope, children }: { scope: AgentScope; children: ReactNode }) {
  const env = scope.env;
  const enabled = !!env && can(scope.project, "agent:read");
  const [open, setOpenState] = useState(prefs.open);
  const [runId, setRunIdState] = useState<string | null>(() =>
    env ? prefs.panelRun(env.id) : null,
  );
  const [seed, setSeed] = useState<Seed>();
  const pathname = useLocation({ select: (l) => l.pathname });
  const [wideAt, setWideAt] = useState<string | null>(null);
  const [tab, setTab] = useState<RunTab>("conversation");
  const helper = useRef<(() => void) | null>(null);
  const [embedded, setEmbedded] = useState(false);
  const embed = useCallback((focus: (() => void) | null) => {
    helper.current = focus;
    setEmbedded(!!focus);
  }, []);

  // the run belongs to the environment: switching env shows that env's last run
  useEffect(() => {
    if (env) setRunIdState(prefs.panelRun(env.id));
  }, [env]);
  // another page (the sidebar, a link) leaves the wide view, so the page shows; only on a real change, not on mount,
  // where a child (the old run URL) may just have opened it over the page it navigates to
  const lastPath = useRef(pathname);
  useEffect(() => {
    if (lastPath.current === pathname) return;
    lastPath.current = pathname;
    setWideAt((w) => (w === pathname ? w : null));
  }, [pathname]);
  const setWide = useCallback((v: boolean) => setWideAt(v ? pathname : null), [pathname]);

  const setOpen = useCallback((v: boolean) => {
    setOpenState(v);
    prefs.setOpen(v);
    // closing leaves the wide view: the next open is the side panel again
    if (!v) setWideAt(null);
  }, []);
  const setRunId = useCallback(
    (id: string | null) => {
      setRunIdState(id);
      if (env) prefs.setPanelRun(env.id, id);
    },
    [env],
  );

  // ⌘J / Ctrl+J (07 §5.13); no motion on keyboard toggles
  useEffect(() => {
    if (!enabled) return;
    const onKey = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "j") {
        e.preventDefault();
        if (helper.current) {
          setWideAt(null);
          return helper.current();
        }
        setOpenState((o) => {
          prefs.setOpen(!o);
          if (o) setWideAt(null);
          return !o;
        });
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [enabled]);

  const ask = useCallback(
    (s: Omit<Seed, "n">) => {
      setRunId(null);
      setSeed((prev) => ({ ...s, n: (prev?.n ?? 0) + 1 }));
      setOpen(true);
    },
    [setOpen, setRunId],
  );

  const openRun = useCallback(
    (id: string, o: { wide?: boolean; tab?: RunTab; at?: string } = {}) => {
      setRunId(id);
      setTab(o.tab ?? "conversation");
      setOpen(true);
      setWideAt(o.wide ? (o.at ?? pathname) : null);
    },
    [setOpen, setRunId, pathname],
  );

  // a quick action elsewhere still opens the side panel: only the toggle goes to the helper
  const toggle = useCallback(
    (v: boolean) => {
      if (!helper.current) return setOpen(v);
      setWideAt(null);
      helper.current();
    },
    [setOpen],
  );
  // the wide view belongs to a run: a new conversation leaves it
  const wide = wideAt === pathname && open && !!runId;
  const value = useMemo<AgentApi>(
    () => ({
      open,
      setOpen,
      toggle,
      runId,
      setRunId,
      openRun,
      wide,
      setWide,
      tab,
      setTab,
      ask,
      seed,
      embedded,
      embed,
    }),
    [
      open,
      setOpen,
      toggle,
      runId,
      setRunId,
      openRun,
      wide,
      setWide,
      tab,
      ask,
      seed,
      embedded,
      embed,
    ],
  );
  if (!enabled) return children;
  return <AgentContext.Provider value={value}>{children}</AgentContext.Provider>;
}

function useNarrow() {
  const q = "(max-width: 1023px)";
  const [narrow, setNarrow] = useState(
    () => typeof matchMedia === "function" && matchMedia(q).matches,
  );
  useEffect(() => {
    if (typeof matchMedia !== "function") return;
    const m = matchMedia(q);
    const on = () => setNarrow(m.matches);
    m.addEventListener("change", on);
    return () => m.removeEventListener("change", on);
  }, []);
  return narrow;
}

/**
 * The docked panel (≥ 1024 px) or the right sheet (below); renders nothing while closed. The wide view takes the
 * content panel's place (the shell hides it next to `data-agent-wide`), also over a page with an embedded helper,
 * whose own Expand opens it.
 */
export function AgentDock({ scope }: { scope: AgentScope }) {
  const agent = useAgent();
  const narrow = useNarrow();
  const wideRef = useRef<HTMLElement>(null);
  const wide = !!agent?.wide && !narrow;
  // the page (and the control that had focus) is hidden: focus moves to the wide view unless it is already in it
  useEffect(() => {
    const el = wideRef.current;
    if (wide && el && !el.contains(document.activeElement)) el.focus();
  }, [wide]);
  if (!agent || !scope.env || !scope.project || !scope.org) return null;
  if (agent.embedded && !agent.wide) return null;
  const body = <PanelBody scope={scope as Required<AgentScope>} narrow={narrow} />;
  if (narrow)
    return (
      <Sheet open={agent.open} onOpenChange={agent.setOpen}>
        <SheetPopup
          side="right"
          showCloseButton={false}
          // focus the composer on open, not the header's first button
          initialFocus={() =>
            document.querySelector<HTMLElement>('[data-slot="sheet-popup"] textarea') ?? true
          }
          className={cn("max-w-none p-0", agent.wide ? "w-screen" : "w-[min(100vw,420px)]")}
        >
          <SheetTitle className="sr-only">{t("agent.panel_title")}</SheetTitle>
          {body}
        </SheetPopup>
      </Sheet>
    );
  if (!agent.open) return null;
  return (
    <aside
      ref={wideRef}
      aria-label={t("agent.panel_title")}
      data-agent-wide={agent.wide || undefined}
      // the skip link's target while the content panel (#main) is hidden
      id={agent.wide ? "agent-wide" : undefined}
      tabIndex={agent.wide ? -1 : undefined}
      className={cn(
        "flex shrink-0 flex-col bg-background outline-none",
        // wide: in the floating content panel's frame (inset 8, radius 12, hairline border)
        agent.wide
          ? "my-2 me-2 min-w-0 flex-1 overflow-hidden rounded-3xl border"
          : "w-(--agent-w,400px) border-s",
      )}
    >
      {body}
    </aside>
  );
}

function PanelBody({ scope, narrow }: { scope: Required<AgentScope>; narrow: boolean }) {
  const agent = useAgent();
  const { org, project, env, me } = scope;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const pathname = useLocation({ select: (l) => l.pathname });
  const context = pageContext(pathname, base);
  // the SQL editor or builder on the page (15 §8.2): attached to every message, its cards accepted into the page
  const workspace = usePageWorkspace();
  const root = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => (root.current ? holdHeights(root.current, "agent") : undefined), []);
  if (!agent) return null;
  const conversation = (
    <WorkspaceProvider value={workspace}>
      <Conversation
        key={agent.runId ?? `new-${agent.seed?.n ?? 0}`}
        env={env}
        project={project}
        memberId={me.member.id}
        runId={agent.runId}
        onRunCreated={(r) => agent.setRunId(r.id)}
        // the wide view hides the page, so it is no context for the run
        context={agent.wide ? null : context}
        seed={agent.runId ? undefined : agent.seed}
        compact
        // the wide view shows the run's facts beside the thread
        header={agent.wide ? undefined : (run) => run && <RunLine run={run} />}
      />
    </WorkspaceProvider>
  );
  return (
    <div ref={root} className="flex h-full min-h-0 flex-col">
      <PanelHeader env={env} />
      {agent.wide && agent.runId ? (
        <Suspense
          fallback={
            <div className="flex flex-1 items-center justify-center">
              <Spinner />
            </div>
          }
        >
          <WideRun
            orgId={org.id}
            envId={env.id}
            memberId={me.member.id}
            runId={agent.runId}
            tab={agent.tab}
            onTab={agent.setTab}
            narrow={narrow}
          >
            {conversation}
          </WideRun>
        </Suspense>
      ) : (
        conversation
      )}
    </div>
  );
}

function RunLine({ run }: { run: AgentRun }) {
  return (
    <div className="mb-4 flex min-w-0 items-center gap-2 text-meta text-muted-foreground">
      <RunStatusBadge status={run.status} />
      <Tip label={t("agent.fact_cost")}>
        <span className="tabular-nums">{formatMicros(run.cost_micros)}</span>
      </Tip>
      <span aria-hidden>·</span>
      <Ago iso={run.updated_at} />
    </div>
  );
}

function RunTitle({ envId, runId }: { envId: string; runId: string }) {
  const title = useRun(envId, runId).data?.title;
  return (
    <h2 className="min-w-0 flex-1 truncate ps-1 text-section" title={title ?? undefined}>
      {title || t("agent.untitled")}
    </h2>
  );
}

function PanelHeader({ env }: { env: MeEnv }) {
  const agent = useAgent();
  if (!agent) return null;
  return (
    <header className="flex h-(--topbar-h) shrink-0 items-center gap-1 border-b px-3">
      <Sparkles aria-hidden className="size-4 shrink-0 text-muted-foreground" />
      {agent.runId ? (
        <RunTitle envId={env.id} runId={agent.runId} />
      ) : (
        <h2 className="min-w-0 flex-1 truncate ps-1 text-section">{t("agent.new")}</h2>
      )}
      <Button
        size="icon-sm"
        variant="ghost"
        aria-label={t("agent.new")}
        onClick={() => agent.setRunId(null)}
      >
        <Plus aria-hidden className="size-4" />
      </Button>
      <RunHistory
        envId={env.id}
        current={agent.runId}
        // a pick keeps the view: the wide view shows the picked run
        onPick={(r) => agent.openRun(r.id, { wide: agent.wide, tab: agent.tab })}
      />
      {agent.runId && (
        <Button
          size="icon-sm"
          variant="ghost"
          aria-label={agent.wide ? t("agent.collapse") : t("agent.expand")}
          aria-pressed={agent.wide}
          onClick={() => agent.setWide(!agent.wide)}
        >
          {agent.wide ? (
            <Minimize2 aria-hidden className="size-4" />
          ) : (
            <Maximize2 aria-hidden className="size-4" />
          )}
        </Button>
      )}
      <Button
        size="icon-sm"
        variant="ghost"
        aria-label={t("agent.close")}
        shortcut="agent"
        onClick={() => agent.setOpen(false)}
      >
        <X aria-hidden className="size-4" />
      </Button>
    </header>
  );
}

/** Top-bar buttons: the panel toggle and the page's agent quick actions. */
export function AgentTopBar({ scope }: { scope: AgentScope }) {
  const agent = useAgent();
  const pathname = useLocation({ select: (l) => l.pathname });
  if (!agent || !scope.org || !scope.project || !scope.env) return null;
  const base = `/${scope.org.slug}/${scope.project.slug}/${scope.env.slug}`;
  const ctx = pageContext(pathname, base);
  // with the panel open its suggestions carry these
  const onInsight = !agent.open && ctx?.entity_type === "insight";
  const onInsights =
    !agent.open && ctx?.entity_type !== "insight" && /^\/insights(\/new)?$/.test(ctx?.route ?? "");
  return (
    <>
      {onInsight && (
        <Button
          size="sm"
          variant="ghost"
          className="hidden md:inline-flex"
          onClick={() => agent.ask({ text: t("agent.explain_prompt"), send: true, context: ctx })}
        >
          <ChartLine aria-hidden className="size-4" />
          {t("agent.explain_chart")}
        </Button>
      )}
      {onInsights && (
        <Button
          size="sm"
          variant="ghost"
          className="hidden md:inline-flex"
          onClick={() => agent.ask({ text: t("agent.ask_insight_seed"), context: ctx })}
        >
          <ChartLine aria-hidden className="size-4" />
          {t("agent.ask_insight")}
        </Button>
      )}
      <Button
        size="sm"
        variant={agent.open && !agent.embedded ? "secondary" : "outline"}
        aria-pressed={agent.open && !agent.embedded}
        tooltip={t("agent.toggle")}
        shortcut="agent"
        className={cn("shrink-0", (!agent.open || agent.embedded) && "text-muted-foreground")}
        onClick={() => agent.toggle(!agent.open)}
      >
        <Sparkles aria-hidden className="size-4" />
        <span className="hidden lg:inline">{t("agent.open")}</span>
        <Kbd className="hidden lg:inline-flex">{shortcutText("agent")}</Kbd>
      </Button>
    </>
  );
}
