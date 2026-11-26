// The agent side panel (07 §5.13): a right-hand docked panel from 1024 px (a sheet below), toggled with ⌘J or the
// top-bar button, its open state and run remembered per viewer. Pages reach it through `useAgent().ask(...)`;
// the top bar adds "Explain this chart" on an insight and "Ask for an insight" on the insights pages.
// shortcut: those two start an agent run (or fill the composer) instead of #113's NL→insight / explain Ops; switch
// to them when #113 lands on this branch.
import { useQuery } from "@tanstack/react-query";
import { Link, useLocation } from "@tanstack/react-router";
import { ChartLine, History, Maximize2, Plus, Sparkles, X } from "lucide-react";
import {
  createContext,
  type ReactNode,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { isMac } from "@/components/shell/hotkeys";
import { Button } from "@/components/ui/button";
import { Kbd } from "@/components/ui/kbd";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { Sheet, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { type AgentRun, formatMicros, pageContext, prefs } from "@/lib/agent";
import { opQuery, useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can, type Me, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import { cn } from "@/lib/utils";
import { Conversation, type Seed } from "./conversation";
import { Ago, RunStatusBadge } from "./parts";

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

  const setOpen = useCallback((v: boolean) => {
    setOpenState(v);
    prefs.setOpen(v);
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
        if (helper.current) return helper.current();
        setOpenState((o) => {
          prefs.setOpen(!o);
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

  // a quick action elsewhere still opens the side panel: only the toggle goes to the helper
  const toggle = useCallback(
    (v: boolean) => (helper.current ? helper.current() : setOpen(v)),
    [setOpen],
  );
  const value = useMemo<AgentApi>(
    () => ({ open, setOpen, toggle, runId, setRunId, ask, seed, embedded, embed }),
    [open, setOpen, toggle, runId, setRunId, ask, seed, embedded, embed],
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

/** The docked panel (≥ 1024 px) or the right sheet (below); renders nothing while closed. */
export function AgentDock({ scope }: { scope: AgentScope }) {
  const agent = useAgent();
  const narrow = useNarrow();
  // the full run page shows the same conversation: no second copy beside it
  const onAgentPage = useLocation({ select: (l) => /\/agent(\/|$)/.test(l.pathname) });
  if (!agent || !scope.env || !scope.project || !scope.org || agent.embedded) return null;
  const body = <PanelBody scope={scope as Required<AgentScope>} />;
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
          className="w-[min(100vw,420px)] max-w-none p-0"
        >
          <SheetTitle className="sr-only">{t("agent.panel_title")}</SheetTitle>
          {body}
        </SheetPopup>
      </Sheet>
    );
  if (!agent.open || onAgentPage) return null;
  return (
    <aside
      aria-label={t("agent.panel_title")}
      className="flex w-(--agent-w,400px) shrink-0 flex-col border-s bg-background"
    >
      {body}
    </aside>
  );
}

function PanelBody({ scope }: { scope: Required<AgentScope> }) {
  const agent = useAgent();
  const { org, project, env, me } = scope;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const pathname = useLocation({ select: (l) => l.pathname });
  const context = pageContext(pathname, base);
  if (!agent) return null;
  return (
    <div className="flex h-full min-h-0 flex-col">
      <PanelHeader base={base} env={env} />
      <Conversation
        key={agent.runId ?? `new-${agent.seed?.n ?? 0}`}
        env={env}
        project={project}
        memberId={me.member.id}
        runId={agent.runId}
        onRunCreated={(r) => agent.setRunId(r.id)}
        context={context}
        seed={agent.runId ? undefined : agent.seed}
        compact
        header={(run) => run && <RunLine run={run} />}
      />
    </div>
  );
}

function RunLine({ run }: { run: AgentRun }) {
  return (
    <div className="mb-4 flex min-w-0 items-center gap-2 text-meta text-muted-foreground">
      <RunStatusBadge status={run.status} />
      <span className="tabular-nums" title={t("agent.fact_cost")}>
        {formatMicros(run.cost_micros)}
      </span>
      <span aria-hidden>·</span>
      <Ago iso={run.updated_at} />
    </div>
  );
}

function PanelHeader({ base, env }: { base: string; env: MeEnv }) {
  const agent = useAgent();
  const api = useApi();
  const runs = useQuery({
    ...opQuery<{ runs: AgentRun[] }>(api, "agent.runs_list", { env_id: env.id, limit: 20 }),
    enabled: !!agent?.open,
  });
  if (!agent) return null;
  const current = runs.data?.runs.find((r) => r.id === agent.runId);
  return (
    <header className="flex h-(--topbar-h) shrink-0 items-center gap-1 border-b px-3">
      <Sparkles aria-hidden className="size-4 shrink-0 text-muted-foreground" />
      <h2 className="min-w-0 flex-1 truncate ps-1 text-section" title={current?.title ?? undefined}>
        {agent.runId ? (current?.title ?? t("agent.panel_title")) : t("agent.new")}
      </h2>
      <Button
        size="icon-sm"
        variant="ghost"
        aria-label={t("agent.new")}
        title={t("agent.new")}
        onClick={() => agent.setRunId(null)}
      >
        <Plus aria-hidden className="size-4" />
      </Button>
      <Menu>
        <MenuTrigger
          render={
            <Button
              size="icon-sm"
              variant="ghost"
              aria-label={t("agent.history")}
              title={t("agent.history")}
            />
          }
        >
          <History aria-hidden className="size-4" />
        </MenuTrigger>
        <MenuPopup align="end" className="w-72">
          {(runs.data?.runs ?? []).length === 0 ? (
            <p className="px-2 py-1.5 text-meta text-muted-foreground">
              {t("agent.history_empty")}
            </p>
          ) : (
            runs.data?.runs.map((r) => (
              <MenuItem key={r.id} onClick={() => agent.setRunId(r.id)}>
                <span className="flex min-w-0 flex-1 flex-col">
                  <span className="truncate">{r.title || t("agent.untitled")}</span>
                  <span className="text-meta text-muted-foreground">
                    {t(`agent.run.${r.status}`)} · <Ago iso={r.updated_at} />
                  </span>
                </span>
              </MenuItem>
            ))
          )}
          <MenuSeparator />
          <MenuItem render={<Link to={`${base}/agent` as "/"} />}>{t("agent.recent")}</MenuItem>
        </MenuPopup>
      </Menu>
      {agent.runId && (
        <Button
          size="icon-sm"
          variant="ghost"
          aria-label={t("agent.open_page")}
          title={t("agent.open_page")}
          render={<Link to={`${base}/agent/${agent.runId}` as "/"} />}
        >
          <Maximize2 aria-hidden className="size-4" />
        </Button>
      )}
      <Button
        size="icon-sm"
        variant="ghost"
        aria-label={t("agent.close")}
        title={`${t("agent.close")} (${isMac() ? "⌘" : "Ctrl+"}J)`}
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
        aria-keyshortcuts="Meta+J Control+J"
        title={`${t("agent.toggle")} (${isMac() ? "⌘" : "Ctrl+"}J)`}
        className={cn("shrink-0", (!agent.open || agent.embedded) && "text-muted-foreground")}
        onClick={() => agent.toggle(!agent.open)}
      >
        <Sparkles aria-hidden className="size-4" />
        <span className="hidden lg:inline">{t("agent.open")}</span>
        <Kbd className="hidden lg:inline-flex">{isMac() ? "⌘J" : "Ctrl J"}</Kbd>
      </Button>
    </>
  );
}
