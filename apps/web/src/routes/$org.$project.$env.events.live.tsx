// `/events/live` (08 §2.5, §2.7): the env's live tail over the `events.tail` SSE stream (filters run server side:
// event names, a user, property filters). A 10k-row ring buffer, render coalesced per animation frame; pause
// freezes the view and keeps buffering. The `/socket` channel variant joins when the socket exists.
import { createFileRoute } from "@tanstack/react-router";
import { Pause, Play, Trash2 } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { EventTable } from "@/components/data/event-table";
import { PageHeader } from "@/components/data/parts";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { NoAccess } from "@/components/states";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardPanel } from "@/components/ui/card";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { type EventRow, type Rule, tailUrl } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/events/live")({ component: Live });

const MAX_ROWS = 10_000;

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
  const buffer = useRef<EventRow[]>([]);
  const pausedRef = useRef(paused);
  pausedRef.current = paused;
  const allowed = can(project, "events:read");

  const events = names
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  const props = completeRules(rules);
  const url = tailUrl(env.id, { events, user: user.trim(), props });

  useEffect(() => {
    if (!allowed || typeof EventSource === "undefined") return;
    let frame = 0;
    const flush = () => {
      frame = 0;
      if (!pausedRef.current) setRows([...buffer.current]);
    };
    const src = new EventSource(url, { withCredentials: true });
    setStatus("connecting");
    src.onopen = () => setStatus("live");
    src.onerror = () => setStatus("error");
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
      if ((msg as MessageEvent).data) setStatus("error");
    });
    return () => {
      src.close();
      if (frame) cancelAnimationFrame(frame);
    };
  }, [url, allowed]);

  if (!allowed) return <NoAccess />;

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader
        title={t("live.title")}
        description={t("live.body")}
        actions={
          <>
            <Badge
              variant={status === "live" ? "success" : status === "error" ? "error" : "outline"}
              aria-live="polite"
            >
              {t(`live.status_${status}` as MessageKey)}
            </Badge>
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
              variant="outline"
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
      <Card>
        <CardPanel className="flex flex-col gap-4">
          <div className="flex flex-wrap items-end gap-4">
            <Field className="w-72">
              <FieldLabel>{t("user.event_names")}</FieldLabel>
              <Input
                value={names}
                onChange={(e) => setNames(e.target.value)}
                placeholder="$pageview, signup"
              />
            </Field>
            <Field className="w-72">
              <FieldLabel>{t("live.user")}</FieldLabel>
              <Input
                value={user}
                onChange={(e) => setUser(e.target.value)}
                placeholder={t("live.user_placeholder")}
              />
            </Field>
          </div>
          <RulesEditor
            label={t("live.filters")}
            rules={rules}
            onChange={setRules}
            scopes={["event"]}
          />
        </CardPanel>
      </Card>
      {status === "error" && (
        <Alert variant="error">
          <AlertTitle>{t("live.error")}</AlertTitle>
          <AlertDescription>{t("live.error_body")}</AlertDescription>
        </Alert>
      )}
      <p className="text-muted-foreground text-sm" aria-live="polite">
        {t("live.counts", {
          shown: formatNumber(rows.length),
          dropped: formatNumber(stats.dropped),
          sampled: formatNumber(stats.sampled),
        })}
        {paused && ` ${t("live.buffering", { n: formatNumber(buffer.current.length) })}`}
      </p>
      {rows.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("live.waiting")}</p>
      ) : (
        <EventTable rows={rows} label={t("live.title")} base={base} />
      )}
    </div>
  );
}
