// `/agent/$runId/audit` (07 §5.7 audit, #111): from the org's audit log, what the agent changed on the member's
// behalf (actor = the run) and every command on the run (start, messages, decisions, undo: resource = the run),
// newest first. Needs audit:read.
import { useQuery } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Bot, ScrollText, User } from "lucide-react";
import { Ago } from "@/components/agent/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Section } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { ApiError, opQuery, useApi } from "@/lib/api";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/agent/$runId/audit")({
  component: Audit,
});

interface Entry {
  id: string;
  op: string;
  actor_kind: string;
  actor_id: string | null;
  on_behalf_of?: string | null;
  resource_type?: string | null;
  resource_id?: string | null;
  request_id?: string | null;
  changes?: Record<string, unknown> | null;
  at: string;
}

const brief = (v: unknown) =>
  v === null || v === undefined ? "—" : typeof v === "string" ? v : JSON.stringify(v);

/** The new values of an entry's changes, `field: value` (run and proposal ids are in other columns). */
function changeLine(e: Entry): string {
  return Object.entries(e.changes ?? {})
    .filter(([k]) => k !== "run_id")
    .map(([k, v]) => `${k}: ${brief(Array.isArray(v) ? v[1] : v)}`)
    .join(" · ");
}

function Audit() {
  const { org } = Route.useRouteContext();
  const { runId } = Route.useParams();
  const api = useApi();
  const byAgent = useQuery(
    opQuery<{ entries: Entry[] }>(api, "audit.list", {
      org_id: org.id,
      actor_id: runId,
      limit: 200,
    }),
  );
  const onRun = useQuery(
    opQuery<{ entries: Entry[] }>(api, "audit.list", {
      org_id: org.id,
      resource_id: runId,
      limit: 200,
    }),
  );
  const error = byAgent.error ?? onRun.error;

  const seen = new Set<string>();
  const rows =
    byAgent.data && onRun.data
      ? [...byAgent.data.entries, ...onRun.data.entries]
          .filter((e) => !seen.has(e.id) && seen.add(e.id))
          .sort((a, b) => b.at.localeCompare(a.at))
      : undefined;

  const columns: Column<Entry>[] = [
    {
      id: "op",
      header: t("agent.audit_op"),
      cell: (e) => <code className="font-mono text-mono">{e.op}</code>,
      // the change takes the free width and truncates, so the resource column is never cut off at 1280
      className: "w-56 max-w-none",
    },
    { id: "at", header: t("agent.audit_when"), cell: (e) => <Ago iso={e.at} /> },
    {
      id: "actor",
      header: t("agent.audit_actor"),
      cell: (e) =>
        e.actor_kind === "agent" ? (
          <span className="inline-flex items-center gap-1.5">
            <Bot aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
            {t("agent.audit_actor_agent")}
          </span>
        ) : (
          <span className="inline-flex items-center gap-1.5">
            <User aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
            {t("agent.audit_actor_member")}
          </span>
        ),
    },
    {
      id: "change",
      header: t("agent.audit_change"),
      cell: (e) => <span className="font-mono text-mono">{changeLine(e) || "—"}</span>,
      title: (e) => changeLine(e) || undefined,
      className: "w-full max-w-0",
    },
    {
      id: "resource",
      header: t("agent.audit_resource"),
      cell: (e) => (
        <span className="font-mono text-mono text-muted-foreground">
          {[e.resource_type, e.resource_id].filter(Boolean).join(" · ") || "—"}
        </span>
      ),
      title: (e) => e.resource_id ?? undefined,
      className: "max-w-64",
    },
  ];
  // shortcut: the latest 200 of each list; page with `after` when runs grow past that
  const truncated =
    (byAgent.data?.entries.length ?? 0) >= 200 || (onRun.data?.entries.length ?? 0) >= 200;

  if (error instanceof ApiError && error.status === 403)
    return <NoAccess description={t("agent.audit_body")} />;

  return (
    <Section>
      {error ? (
        <QueryError
          error={error}
          retry={() => {
            void byAgent.refetch();
            void onRun.refetch();
          }}
          className=""
        />
      ) : (
        <>
          {truncated && (
            <p className="text-meta text-muted-foreground">{t("agent.audit_truncated")}</p>
          )}
          <DataGrid
            id="agent-audit"
            label={t("agent.audit_title")}
            columns={columns}
            rows={rows}
            rowKey={(e) => e.id}
            loading={!rows}
            empty={
              <EmptyState
                variant="first-run"
                level={2}
                icon={<ScrollText aria-hidden />}
                title={t("agent.audit_empty")}
              />
            }
          />
        </>
      )}
    </Section>
  );
}
