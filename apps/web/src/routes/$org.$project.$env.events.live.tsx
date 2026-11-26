// `/events/live` (08 §2.5, §2.7): the env's live tail over the `events.tail` SSE stream (filters run server side:
// event names, a user, property filters). A 10k-row ring buffer, render coalesced per animation frame; pause
// freezes the view and keeps buffering. The header carries the stream state and Pause / Clear; a stats line under
// the toolbar counts rows shown, dropped and sampled out. No motion on the rows (DESIGN.md: live data). The
// `/socket` channel variant joins when the socket exists.
import { createFileRoute } from "@tanstack/react-router";
import { Pause, Play, Trash2 } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { EventTable } from "@/components/data/event-table";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { type EventRow, type Rule, tailUrl, useDebounced } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/events/live")({ component: Live });

const MAX_ROWS = 10_000;
// the operators `events.tail` accepts (`Ket.Ingest.Tail`); the others answer 422
const TAIL_OPS = ["eq", "neq", "contains", "gt", "gte", "lt", "lte", "is_set", "is_not_set"];

interface Frame {
  rows: Partial<EventRow>[];
  dropped: number;
  sampled_out: number;
}

function Live() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const [names, setNames] = useState("");
  const [user, setUser] = useState("");
  const [rules, setRules] = useState<Rule[]>([]);
  const [paused, setPaused] = useState(false);
  const [rows, setRows] = useState<EventRow[]>([]);
  const [stats, setStats] = useState({ dropped: 0, sampled: 0 });
  const [status, setStatus] = useState<"connecting" | "live" | "error">("connecting");
  const [problem, setProblem] = useState<string | null>(null);
  const buffer = useRef<EventRow[]>([]);
  const pausedRef = useRef(paused);
  pausedRef.current = paused;
  const allowed = can(project, "events:read");

  const events = names
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  const props = completeRules(rules);
  // typed filters reconnect once typing stops, not per keystroke (each connect takes one of the 5 tail slots)
  const url = useDebounced(tailUrl(env.id, { events, user: user.trim(), props }));

  useEffect(() => {
    if (!allowed || typeof EventSource === "undefined") return;
    // new filters: rows of the old ones do not belong in the view
    buffer.current = [];
    setRows([]);
    setStats({ dropped: 0, sampled: 0 });
    setProblem(null);
    let frame = 0;
    const ctl = new AbortController();
    const flush = () => {
      frame = 0;
      if (!pausedRef.current) setRows([...buffer.current]);
    };
    const src = new EventSource(url, { withCredentials: true });
    setStatus("connecting");
    src.onopen = () => setStatus("live");
    src.onerror = () => {
      // still CONNECTING: the browser reconnects on its own, so this is a reconnect, not a failure
      if (src.readyState !== 2) return setStatus("connecting");
      setStatus("error");
      // a refused connect (401/403/422/429) closes for good; read why from the same URL once
      void fetch(url, { credentials: "include", signal: ctl.signal })
        .then(async (res) => {
          if (res.ok) return ctl.abort();
          const body = (await res.json().catch(() => null)) as { title?: string } | null;
          setProblem(body?.title ?? `HTTP ${res.status}`);
        })
        .catch(() => undefined);
    };
    src.addEventListener("rows", (msg) => {
      const f = JSON.parse((msg as MessageEvent).data) as Frame;
      const fresh = f.rows.map(
        (r, i) =>
          ({
            ...r,
            uuid: r.uuid ?? `${Date.now()}-${i}`,
            properties: r.properties ?? {},
          }) as EventRow,
      );
      // newest first, oldest dropped past the cap
      buffer.current = [...fresh.reverse(), ...buffer.current].slice(0, MAX_ROWS);
      setStats((s) => ({ dropped: s.dropped + f.dropped, sampled: s.sampled + f.sampled_out }));
      setStatus("live");
      if (!frame) frame = requestAnimationFrame(flush);
    });
    src.addEventListener("error", (msg) => {
      const data = (msg as MessageEvent).data;
      if (!data) return;
      setStatus("error");
      try {
        setProblem((JSON.parse(data) as { message?: string }).message ?? null);
      } catch {
        // not JSON: keep the generic text
      }
    });
    return () => {
      ctl.abort();
      src.close();
      if (frame) cancelAnimationFrame(frame);
    };
  }, [url, allowed]);

  if (!allowed) return <NoAccess />;

  return (
    <Page>
      <PageHeader
        title={t("live.title")}
        description={t("live.body")}
        actions={
          <>
            <span aria-live="polite">
              <StatusBadge
                tone={
                  status === "live"
                    ? paused
                      ? "warning"
                      : "success"
                    : status === "error"
                      ? "error"
                      : "info"
                }
                label={
                  paused && status === "live"
                    ? t("live.status_paused")
                    : t(`live.status_${status}` as MessageKey)
                }
              />
            </span>
            <Button
              variant="outline"
              onClick={() => {
                if (paused) setRows([...buffer.current]);
                setPaused(!paused);
              }}
            >
              {paused ? <Play aria-hidden /> : <Pause aria-hidden />}
              {paused ? t("live.resume") : t("live.pause")}
            </Button>
            <Button
              variant="ghost"
              onClick={() => {
                buffer.current = [];
                setRows([]);
                setStats({ dropped: 0, sampled: 0 });
              }}
            >
              <Trash2 aria-hidden />
              {t("live.clear")}
            </Button>
          </>
        }
      />
      <div className="flex flex-col gap-2">
        <div className="flex min-w-0 flex-wrap items-center gap-2">
          <Input
            size="sm"
            aria-label={t("user.event_names")}
            placeholder={t("explore.names_placeholder")}
            className="max-w-xs"
            value={names}
            onChange={(e) => setNames(e.target.value)}
          />
          <Input
            size="sm"
            aria-label={t("live.user")}
            placeholder={t("live.user_placeholder")}
            className="max-w-xs font-mono"
            value={user}
            onChange={(e) => setUser(e.target.value)}
          />
        </div>
        <RulesEditor
          label={t("live.filters")}
          rules={rules}
          onChange={setRules}
          scopes={["event"]}
          ops={TAIL_OPS}
        />
      </div>
      {status === "error" && (
        <Alert variant="error">
          <AlertTitle>{t("live.error")}</AlertTitle>
          <AlertDescription>{problem ?? t("live.error_body")}</AlertDescription>
        </Alert>
      )}
      <div className="flex flex-col gap-2">
        {/* not a live region: the counts change ~10 times a second; the status badge announces state */}
        <p className="text-meta text-muted-foreground tabular-nums">
          {t("live.counts", {
            shown: formatNumber(rows.length),
            dropped: formatNumber(stats.dropped),
            sampled: formatNumber(stats.sampled),
          })}
          {paused && ` ${t("live.buffering", { n: formatNumber(buffer.current.length) })}`}
        </p>
        {rows.length === 0 ? (
          <div className="rounded-xl border bg-card">
            <EmptyState
              variant="first-run"
              title={t("live.waiting")}
              description={t("live.waiting_body")}
            />
          </div>
        ) : (
          <EventTable rows={rows} label={t("live.title")} base={base} virtual />
        )}
      </div>
    </Page>
  );
}
