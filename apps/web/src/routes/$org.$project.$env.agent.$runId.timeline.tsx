// `/agent/$runId/timeline` (07 §5.13, #111 run timeline): every persisted event of the run in order, its time since
// the first message, what it was and how long tool calls took (a bar scaled to the slowest call).
import { createFileRoute } from "@tanstack/react-router";
import {
  Bot,
  CircleAlert,
  CircleDot,
  CircleHelp,
  Gauge,
  ListTodo,
  MessageSquare,
  ShieldQuestion,
  Stamp,
  Wrench,
} from "lucide-react";
import { useMemo } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Section } from "@/components/page";
import { QueryError } from "@/components/states";
import { type AgentEvent, formatMicros, opOf, useRunEvents } from "@/lib/agent";
import { useApi } from "@/lib/api";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/agent/$runId/timeline")({
  component: Timeline,
});

const KIND: Record<string, [MessageKey, typeof Bot]> = {
  "msg.user": ["agent.ev.msg_user", MessageSquare],
  "text.done": ["agent.ev.text", Bot],
  "tool.start": ["agent.ev.tool", Wrench],
  "tool.result": ["agent.ev.tool_result", Wrench],
  "proposal.created": ["agent.ev.proposal", ShieldQuestion],
  "proposal.resolved": ["agent.ev.decision", Stamp],
  "plan.updated": ["agent.ev.plan", ListTodo],
  ask: ["agent.ev.ask", CircleHelp],
  usage: ["agent.ev.usage", Gauge],
  error: ["agent.ev.error", CircleAlert],
  "run.status": ["agent.ev.status", CircleDot],
};

const s = (v: unknown) => (typeof v === "string" ? v : "");
const n = (v: unknown) => (typeof v === "number" ? v : 0);

/** One line about an event (no raw tool payloads: the conversation tab shows those). */
function eventDetail(e: AgentEvent): string {
  const p = e.payload ?? {};
  switch (e.type) {
    case "msg.user":
    case "text.done":
      return s(p.text)
        .replace(/[*_`#>]/g, "")
        .slice(0, 160);
    case "tool.start": {
      const input = (p.input ?? {}) as Record<string, unknown>;
      return opOf(s(p.tool), input);
    }
    case "tool.result":
      return s(p.summary);
    case "proposal.created": {
      const pr = (p.proposal ?? {}) as Record<string, unknown>;
      const risk = s(pr.risk) || "write";
      return risk === "write" ? s(pr.op) : `${s(pr.op)} · ${t(`agent.risk.${risk}` as MessageKey)}`;
    }
    case "proposal.resolved":
      return t(`agent.status.${s(p.status) || "applied"}` as MessageKey);
    case "plan.updated":
      return Array.isArray(p.items) ? t("agent.plan_steps", { n: p.items.length }) : "";
    case "ask":
      return s(p.text).slice(0, 160);
    case "usage":
      return t("agent.usage_detail", {
        model: s(p.upstream_model) || "—",
        input: formatNumber(n(p.input_tokens)),
        output: formatNumber(n(p.output_tokens)),
        cost: formatMicros(n(p.cost_micros)),
      });
    case "error":
      return `${s(p.code)}: ${s(p.message)}`;
    case "run.status":
      return [t(`agent.run.${s(p.status) || "running"}` as MessageKey), s(p.reason)]
        .filter(Boolean)
        .join(" · ");
    default:
      return "";
  }
}

const offset = (ms: number) =>
  ms < 60_000
    ? `+${(ms / 1000).toFixed(1)}s`
    : `+${Math.floor(ms / 60_000)}m ${Math.round((ms % 60_000) / 1000)}s`;

function Timeline() {
  const { env } = Route.useRouteContext();
  const { runId } = Route.useParams();
  const live = useRunEvents(useApi(), env.id, runId);
  // agent_plan's own call and result are the "Plan updated" row; a proposed change's call is its proposal row
  const rows = useMemo(() => {
    const plan = new Set(
      live.events
        .filter((e) => e.type === "tool.start" && e.payload.tool === "agent_plan")
        .map((e) => e.payload.call_id),
    );
    const proposed = new Set(
      live.events
        .filter((e) => e.type === "proposal.created")
        .map((e) => (e.payload.proposal as Record<string, unknown> | undefined)?.call_id),
    );
    return live.events.filter(
      (e) =>
        !(e.type.startsWith("tool.") && plan.has(e.payload.call_id)) &&
        !(e.type === "tool.start" && proposed.has(e.payload.call_id)),
    );
  }, [live.events]);
  const t0 = live.events[0]?.at ?? 0;
  const slowest = useMemo(
    () =>
      Math.max(
        1,
        ...live.events.filter((e) => e.type === "tool.result").map((e) => n(e.payload.ms)),
      ),
    [live.events],
  );

  const columns: Column<AgentEvent>[] = [
    {
      id: "time",
      header: t("agent.tl_time"),
      cell: (e) => (
        <time
          dateTime={new Date(e.at).toISOString()}
          title={formatDateTime(new Date(e.at).toISOString())}
          className="font-mono text-mono tabular-nums"
        >
          {offset(e.at - t0)}
        </time>
      ),
      // a time, not the name column: never squeezed to "+0…"; the detail takes the free width instead
      className: "w-24 max-w-none font-normal",
    },
    {
      id: "event",
      header: t("agent.tl_event"),
      hideable: false,
      cell: (e) => {
        const [label, Icon] = KIND[e.type] ?? (["agent.ev.status", CircleDot] as const);
        return (
          <span className="inline-flex items-center gap-1.5">
            <Icon aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
            {t(label)}
          </span>
        );
      },
      className: "w-44",
    },
    {
      id: "detail",
      header: t("agent.tl_detail"),
      cell: (e) => (
        <span className={e.type === "tool.start" ? "font-mono text-mono" : undefined}>
          {eventDetail(e)}
        </span>
      ),
      title: eventDetail,
      className: "w-full max-w-0",
    },
    {
      id: "duration",
      header: t("agent.tl_duration"),
      unit: "ms",
      numeric: true,
      cell: (e) =>
        e.type === "tool.result" ? (
          <span className="inline-flex items-center justify-end gap-2">
            <span aria-hidden className="h-1.5 w-16 overflow-hidden rounded-full bg-gray-300">
              <span
                className="block h-full rounded-full bg-brand"
                style={{ width: `${Math.max(4, (n(e.payload.ms) / slowest) * 100)}%` }}
              />
            </span>
            {formatNumber(n(e.payload.ms))}
          </span>
        ) : null,
      className: "w-40",
    },
  ];

  return (
    <Section>
      {live.error && live.events.length === 0 ? (
        <QueryError error={live.error} retry={live.refresh} className="" />
      ) : (
        <DataGrid
          id="agent-timeline"
          label={t("agent.timeline_title")}
          columns={columns}
          rows={live.run ? rows : undefined}
          rowKey={(e) => String(e.seq)}
          loading={!live.run}
        />
      )}
    </Section>
  );
}
