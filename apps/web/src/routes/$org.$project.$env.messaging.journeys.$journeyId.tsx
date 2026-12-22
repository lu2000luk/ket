// The journey builder (08 `/messaging/journeys/$journeyId`, 05 §11.9): the free canvas with the node palette, the
// settings side sheet, keyboard, Tidy up, validation and live stats overlays, and test mode with the execution
// view. The draft saves itself (`journeys.update_draft` with `expected_rev`); publish, pause, resume and archive
// go through their Ops.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Archive, FlaskConical, History, Pause, Play } from "lucide-react";
import { lazy, Suspense, useCallback, useEffect, useRef, useState } from "react";
import { useDebounced } from "@/components/flags/kex-input";
import type { ChangeKind } from "@/components/journeys/canvas";
import { ExecutionView, type TraceEntry } from "@/components/journeys/execution-view";
import { NodeSheet } from "@/components/journeys/node-sheet";
import { F, useScope } from "@/components/marketing/shared";
import { Page, PageHeader } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import {
  commit,
  emptyGraph,
  history,
  type Journey,
  type JourneyGraph,
  type NodeTypeDef,
  redo,
  type Stats,
  TRIGGER,
  undo,
  type Validation,
} from "@/lib/journeys";
import { STATUS_TONE } from "@/lib/marketing";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/messaging/journeys/$journeyId")({
  head: () => ({ meta: [{ title: `${t("journeys.title")} · Ket` }] }),
  component: JourneyPage,
});

// @xyflow/react and dagre load with the builder only
const JourneyCanvas = lazy(() =>
  import("@/components/journeys/canvas").then((m) => ({ default: m.JourneyCanvas })),
);

function JourneyPage() {
  const { journeyId } = Route.useParams();
  const { env, project } = useScope();
  const q = useOpQuery<Journey>("journeys.get", { env_id: env.id, id: journeyId });
  const types = useOpQuery<{ node_types: NodeTypeDef[] }>(
    "journeys.node_types",
    { env_id: env.id },
    { staleTime: 30_000 },
  );
  // a remount drops the local draft and history: only after a save conflict ("Reload")
  const [epoch, setEpoch] = useState(0);
  if (!can(project, "messaging:read")) return <NoAccess />;
  if (q.error) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data)
    return (
      <Page>
        <Skeleton className="h-8 w-64" />
        <Skeleton className="h-[calc(100dvh-12rem)] min-h-[28rem] w-full" />
      </Page>
    );
  return (
    <Builder
      key={`${q.data.id}:${epoch}`}
      journey={q.data}
      defs={types.data?.node_types ?? []}
      reload={() => q.refetch().then(() => setEpoch((e) => e + 1))}
    />
  );
}

const normalize = (g: JourneyGraph | null | undefined): JourneyGraph => {
  const base = g && typeof g === "object" ? g : emptyGraph();
  return { ...base, schema: 1, nodes: base.nodes ?? {} };
};

type SaveState = "saved" | "saving" | "dirty" | "conflict";

function Builder({
  journey: j,
  defs,
  reload,
}: {
  journey: Journey;
  defs: NodeTypeDef[];
  reload: () => void;
}) {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const write = can(project, "messaging:write") && j.status !== "archived";
  const send = can(project, "messaging:send");
  const [h, setH] = useState(() => history(normalize(j.draft)));
  const graph = h.present;
  const [selected, setSelected] = useState<string[]>([]);
  const [panel, setPanel] = useState<{ kind: "node"; id: string } | { kind: "run" } | null>(null);
  const [showStats, setShowStats] = useState(j.live_version != null);
  const [testing, setTesting] = useState(false);
  const [publishing, setPublishing] = useState(false);
  const [archiving, setArchiving] = useState(false);
  const [run, setRun] = useState<string | null>(null);

  // --- edits and history: typing in one field within a second is one undo step
  const last = useRef<{ key: string; at: number } | null>(null);
  const change = useCallback((next: JourneyGraph, kind: ChangeKind = "step") => {
    last.current = null;
    setH((x) => commit(x, next, kind !== "live"));
  }, []);
  const sheetChange = useCallback((next: JourneyGraph, key: string) => {
    const now = Date.now();
    const same = last.current?.key === key && now - last.current.at < 1000;
    last.current = { key, at: now };
    setH((x) => commit(x, next, !same));
  }, []);
  const checkpoint = useCallback(
    () =>
      setH((x) => ({ past: [...x.past, x.present].slice(-100), present: x.present, future: [] })),
    [],
  );

  // --- autosave
  const rev = useRef(j.draft_rev);
  const saved = useRef<JourneyGraph>(h.present);
  const [save, setSave] = useState<SaveState>("saved");
  const update = useOpMutation<Journey>("journeys.update_draft");
  const pending = useDebounced(graph, 800);
  // the graph in flight, and the last one that failed (not retried until it changes)
  const inflight = useRef<JourneyGraph | null>(null);
  const failed = useRef<JourneyGraph | null>(null);
  const { mutate } = update;
  useEffect(() => {
    if (!write || save === "conflict" || inflight.current) return;
    if (pending === saved.current || pending === failed.current) return;
    const sent = pending;
    inflight.current = sent;
    setSave("saving");
    mutate(
      { env_id: env.id, id: j.id, draft: sent, expected_rev: rev.current },
      {
        onSuccess: (r) => {
          rev.current = r.draft_rev;
          saved.current = sent;
          setSave("saved");
        },
        onError: (e) => {
          failed.current = sent;
          const conflict = (e as { code?: string }).code === "conflict";
          setSave(conflict ? "conflict" : "dirty");
          toast.error(conflict ? t("journeys.save_conflict") : e);
        },
        onSettled: () => {
          inflight.current = null;
        },
      },
    );
  }, [pending, write, save, mutate, env.id, j.id]);
  const dirty = graph !== saved.current;

  // --- overlays
  const checked = useDebounced(graph, 600);
  const validation = useOpQuery<Validation>(
    "journeys.validate",
    { env_id: env.id, id: j.id, graph: checked },
    { placeholderData: (prev) => prev, staleTime: Number.POSITIVE_INFINITY, retry: false },
  );
  const stats = useOpQuery<Stats>(
    "journeys.stats",
    { env_id: env.id, id: j.id },
    { enabled: j.live_version != null && showStats, staleTime: 30_000 },
  );
  const runQ = useOpQuery<{ state?: string; trace?: TraceEntry[] }>(
    "journeys.test_run",
    { env_id: env.id, id: run ?? "" },
    {
      enabled: !!run,
      refetchInterval: (q) =>
        ["completed", "failed", "exited"].includes(
          (q.state.data as { state?: string } | undefined)?.state ?? "",
        )
          ? false
          : 1000,
    },
  );

  const pause = useSave("journeys.pause", undefined, t("mk.paused"));
  const resume = useSave("journeys.resume", undefined, t("journeys.resumed"));
  const archive = useSave(
    "journeys.archive",
    () =>
      navigate({
        to: "/$org/$project/$env/messaging/journeys",
        params: { org: org.slug, project: project.slug, env: env.slug },
      }),
    t("mk.archived"),
  );

  const openNode = (id: string) => setPanel({ kind: "node", id });
  const sheetId =
    panel?.kind === "node" && (panel.id === TRIGGER || graph.nodes[panel.id]) ? panel.id : null;
  const nodeIssues = (validation.data?.errors ?? []).filter((i) => (i.node ?? TRIGGER) === sheetId);
  const nErrors = validation.data?.errors.length ?? 0;
  const saveText: Record<SaveState, MessageKey> = {
    saved: "journeys.saved",
    saving: "journeys.saving",
    dirty: "journeys.unsaved",
    conflict: "journeys.conflict_short",
  };

  return (
    <Page className="gap-4">
      <PageHeader
        title={j.name}
        breadcrumb={[
          {
            label: t("journeys.title"),
            href: `/${org.slug}/${project.slug}/${env.slug}/messaging/journeys`,
          },
          { label: j.name },
        ]}
        meta={
          <>
            <StatusBadge
              tone={STATUS_TONE[j.status]}
              label={t(`journeys.status_${j.status}` as MessageKey)}
            />
            {j.live_version != null && <span>{t("journeys.version", { v: j.live_version })}</span>}
            <span className="font-mono">{j.key}</span>
            {write && (
              <span aria-live="polite">
                {t(saveText[dirty && save === "saved" ? "dirty" : save])}
              </span>
            )}
            {save === "conflict" && (
              <Button size="xs" variant="ghost" onClick={reload}>
                {t("journeys.reload")}
              </Button>
            )}
          </>
        }
        actions={
          <>
            {write && (
              <Button
                variant="outline"
                onClick={() => setTesting(true)}
                disabled={dirty || nErrors > 0}
              >
                <FlaskConical aria-hidden />
                {t("journeys.test")}
              </Button>
            )}
            {write && send && (
              <Button onClick={() => setPublishing(true)} disabled={dirty || nErrors > 0}>
                {t("journeys.publish")}
              </Button>
            )}
          </>
        }
        overflow={
          write
            ? [
                !!run && {
                  id: "run",
                  label: t("journeys.last_run"),
                  icon: <History aria-hidden />,
                  onSelect: () => setPanel({ kind: "run" }),
                },
                j.status === "live" && {
                  id: "pause",
                  label: t("mk.pause"),
                  icon: <Pause aria-hidden />,
                  onSelect: () => pause.mutate({ env_id: env.id, id: j.id }),
                },
                j.status === "paused" && {
                  id: "resume",
                  label: t("journeys.resume"),
                  icon: <Play aria-hidden />,
                  onSelect: () => resume.mutate({ env_id: env.id, id: j.id }),
                },
                {
                  id: "archive",
                  label: t("mk.archive"),
                  icon: <Archive aria-hidden />,
                  destructive: true,
                  confirm: "dialog",
                  onSelect: () => setArchiving(true),
                },
              ]
            : undefined
        }
      />
      <div className="relative flex h-[calc(100dvh-11.5rem)] min-h-[28rem] min-w-0 overflow-hidden rounded-lg border">
        <div className="min-w-0 flex-1">
          <Suspense fallback={<Skeleton className="size-full rounded-none" />}>
            <JourneyCanvas
              graph={graph}
              defs={defs}
              readOnly={!write}
              onChange={change}
              onCheckpoint={checkpoint}
              onUndo={() => setH(undo)}
              onRedo={() => setH(redo)}
              canUndo={h.past.length > 0}
              canRedo={h.future.length > 0}
              selected={selected}
              onSelect={setSelected}
              onOpen={openNode}
              errors={validation.data?.errors}
              warnings={validation.data?.warnings}
              stats={stats.data}
              showStats={showStats}
              onToggleStats={j.live_version != null ? () => setShowStats((s) => !s) : undefined}
              trace={panel?.kind === "run" ? runQ.data?.trace : null}
            />
          </Suspense>
        </div>
        {panel && (
          <div className="absolute inset-y-0 end-0 z-20 w-[min(100%,24rem)] lg:static lg:w-96 lg:shrink-0">
            {sheetId ? (
              <NodeSheet
                id={sheetId}
                graph={graph}
                defs={defs}
                kind={j.kind}
                issues={nodeIssues}
                readOnly={!write}
                onChange={sheetChange}
                onClose={() => setPanel(null)}
              />
            ) : panel.kind === "run" ? (
              <aside
                aria-label={t("journeys.test_run")}
                className="flex h-full flex-col border-s bg-background"
              >
                <header className="flex h-12 shrink-0 items-center gap-2 border-b px-4">
                  <h2 className="min-w-0 flex-1 truncate font-medium text-body">
                    {t("journeys.test_run")}
                  </h2>
                  {runQ.data?.state && <StatusBadge status={runQ.data.state} />}
                  <Button size="sm" variant="ghost" onClick={() => setPanel(null)}>
                    {t("common.close")}
                  </Button>
                </header>
                <div className="min-h-0 flex-1 overflow-y-auto overscroll-contain p-4">
                  <ExecutionView
                    trace={runQ.data?.trace}
                    names={Object.fromEntries(
                      defs.map((d) => [d.type, d.name] as const).filter(([k]) => k !== "custom"),
                    )}
                  />
                </div>
              </aside>
            ) : null}
          </div>
        )}
      </div>
      {testing && (
        <TestDialog
          journey={j}
          onClose={() => setTesting(false)}
          onStarted={(id) => {
            setTesting(false);
            setRun(id);
            setPanel({ kind: "run" });
          }}
        />
      )}
      {publishing && <PublishDialog journey={j} onClose={() => setPublishing(false)} />}
      <ConfirmDialog
        open={archiving}
        onOpenChange={setArchiving}
        destructive
        title={t("journeys.archive_title", { name: j.name })}
        description={t("journeys.archive_body")}
        confirmLabel={t("mk.archive")}
        pending={archive.isPending}
        onConfirm={() => archive.mutate({ env_id: env.id, id: j.id })}
      />
    </Page>
  );
}

function TestDialog({
  journey: j,
  onClose,
  onStarted,
}: {
  journey: Journey;
  onClose: () => void;
  onStarted: (enrollment: string) => void;
}) {
  const { env } = useScope();
  const [user, setUser] = useState("");
  const [event, setEvent] = useState("");
  const [bad, setBad] = useState(false);
  const test = useSave<{ enrollment_id: string; to: string | null }>(
    "journeys.test",
    (r) => onStarted(r.enrollment_id),
    t("journeys.test_started"),
  );
  const tr = j.draft?.trigger as { type?: string; event?: string } | undefined;
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="sm">
        <form
          onSubmit={(e) => {
            e.preventDefault();
            let props: unknown;
            try {
              props = event.trim() ? JSON.parse(event) : undefined;
            } catch {
              setBad(true);
              return;
            }
            const u = user.trim();
            test.mutate({
              env_id: env.id,
              id: j.id,
              user: u.startsWith("usr_") ? u : { app_id: u },
              ...(props !== undefined && tr?.type === "event"
                ? { event: { name: tr.event, props } }
                : {}),
            });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("journeys.test_title")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <p className="text-body text-muted-foreground">{t("journeys.test_body")}</p>
            <F label={t("journeys.test_user")}>
              <Input
                autoFocus
                required
                className="font-mono"
                placeholder="user-42"
                value={user}
                onChange={(e) => setUser(e.target.value)}
              />
            </F>
            {tr?.type === "event" && (
              <F
                label={t("journeys.test_event_props")}
                hint={bad ? t("journeys.json_invalid") : undefined}
              >
                <Textarea
                  rows={3}
                  className="font-mono text-mono"
                  placeholder='{"plan": "pro"}'
                  value={event}
                  aria-invalid={bad || undefined}
                  onChange={(e) => {
                    setEvent(e.target.value);
                    setBad(false);
                  }}
                />
              </F>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!user.trim()} loading={test.isPending}>
              {t("journeys.run_test")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

function PublishDialog({ journey: j, onClose }: { journey: Journey; onClose: () => void }) {
  const { env } = useScope();
  const dry = useOpQuery<{
    estimate?: { audience?: number | null; entries_per_day?: number | null };
  }>(
    "journeys.publish",
    { env_id: env.id, id: j.id, dry_run: true },
    { retry: false, staleTime: 0 },
  );
  const publish = useSave("journeys.publish", onClose, t("journeys.published"));
  const est = dry.data?.estimate;
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="sm">
        <DialogHeader>
          <DialogTitle>{t("journeys.publish_title", { name: j.name })}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-3">
          <p className="text-body text-muted-foreground">{t("journeys.publish_body")}</p>
          {dry.error ? (
            <QueryError error={dry.error} retry={() => dry.refetch()} />
          ) : (
            <dl className="grid grid-cols-2 gap-3">
              <div className="flex flex-col gap-0.5">
                <dt className="text-meta text-muted-foreground">{t("journeys.audience_size")}</dt>
                <dd className="tabular-nums">
                  {est?.audience != null ? formatNumber(est.audience) : dry.isPending ? "…" : "—"}
                </dd>
              </div>
              <div className="flex flex-col gap-0.5">
                <dt className="text-meta text-muted-foreground">{t("journeys.entries_per_day")}</dt>
                <dd className="tabular-nums">
                  {est?.entries_per_day != null
                    ? formatNumber(est.entries_per_day)
                    : dry.isPending
                      ? "…"
                      : "—"}
                </dd>
              </div>
            </dl>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
          <Button
            disabled={!!dry.error || dry.isPending}
            loading={publish.isPending}
            onClick={() => publish.mutate({ env_id: env.id, id: j.id })}
          >
            {t("journeys.publish")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
