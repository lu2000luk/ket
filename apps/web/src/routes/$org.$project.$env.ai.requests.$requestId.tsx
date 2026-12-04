// One AI request (08 §2.5 `/ai/requests/$requestId`, 04 §18.2): route (requested model → alias → provider and
// upstream model, route reason, attempts, formats, abort action), the timing split, usage and cost breakdown
// (billed, provider, upstream, insured), and the stored bodies with their redaction markers (ai_requests.get_body,
// masked without pii:read). The sidebar holds the ids that link the request to keys, users and conversations.
import { createFileRoute } from "@tanstack/react-router";
import { ShieldAlert } from "lucide-react";
import {
  Ago,
  aiBase,
  CodeBlock,
  DetailLayout,
  type Fact,
  FactsPanel,
  Mono,
  QLink,
  RouteLine,
  TimingBar,
  UsageTable,
} from "@/components/ai-obs/parts";
import { PropList } from "@/components/data/parts";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { RequestTraceLink } from "@/components/requests/parts";
import { EmptyState, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Skeleton } from "@/components/ui/skeleton";
import { type AiBody, type AiRequest, requestStatus } from "@/lib/ai-obs";
import { ApiError, retryQuery, useOpQuery } from "@/lib/api";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/ai/requests/$requestId")({
  component: RequestPage,
});

const B32 = "0123456789abcdefghjkmnpqrstvwxyz";

/** When an `air_` id was made: it is a UUIDv7, whose first 10 base32 characters are its Unix time in ms. */
export function idTime(id: string): number {
  return [...id.slice(4, 14)].reduce((n, c) => n * 32 + B32.indexOf(c), 0);
}

/** The log writer flushes every second: a request made in the last 30 s may not be readable yet, so retry it. */
export const retryFresh = (id: string) => (count: number, err: unknown) =>
  err instanceof ApiError && err.code === "not_found"
    ? Date.now() - idTime(id) < 30_000
    : retryQuery(count, err);

function RequestPage() {
  const { org, project, env } = Route.useRouteContext();
  const { requestId } = Route.useParams();
  const base = aiBase(org, project, env);
  const q = useOpQuery<AiRequest>(
    "ai_requests.get",
    { env_id: env.id, request_id: requestId },
    { retry: retryFresh(requestId), retryDelay: 1000 },
  );

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data) return <PageSkeleton />;
  const r = q.data;
  const scoped = (key: string, value: string) =>
    `${base}/requests?${key}=${encodeURIComponent(value)}`;
  const link = (href: string, text: string) => (
    <QLink
      href={href}
      className="min-w-0 truncate font-mono text-mono underline-offset-4 hover:underline"
      title={text}
    >
      {text}
    </QLink>
  );

  const ids: Fact[] = [
    ["Request", <Mono key="id">{r.id}</Mono>],
    [t("aio.key"), r.key_id ? link(scoped("key_id", r.key_id), r.key_id) : null],
    [t("aio.key_kind"), r.key_kind ?? null],
    [t("aio.user"), r.user_id ? link(scoped("user_id", r.user_id), r.user_id) : null],
    [t("aio.app_user"), r.app_user_id ? <Mono key="k60">{r.app_user_id}</Mono> : null],
    [
      t("aio.conversation"),
      r.conversation_id
        ? link(`${base}/conversations/${encodeURIComponent(r.conversation_id)}`, r.conversation_id)
        : null,
    ],
    [t("aio.message"), r.message_id ? <Mono key="k67">{r.message_id}</Mono> : null],
    [
      t("aio.trace"),
      r.trace_id && can(project, "analytics:read") && /^[0-9a-f]{32}$/i.test(r.trace_id) ? (
        link(
          `/${org.slug}/${project.slug}/${env.slug}/traces/${r.trace_id.toLowerCase()}`,
          r.trace_id,
        )
      ) : r.trace_id ? (
        <Mono key="k68">{r.trace_id}</Mono>
      ) : null,
    ],
    [t("aio.app"), r.app ? link(scoped("app", r.app), r.app) : null],
    [t("aio.client"), r.client ?? null],
  ];

  return (
    <Page>
      <PageHeader
        breadcrumb={[{ label: t("aio.requests_title"), href: `${base}/requests` }, { label: r.id }]}
        title={r.requested_model ?? r.id}
        meta={
          <>
            <StatusBadge status={requestStatus(r)} />
            {r.http_status != null && <span className="tabular-nums">HTTP {r.http_status}</span>}
            {r.ts && (
              <span title={formatDateTime(r.ts)}>
                <Ago iso={r.ts} />
              </span>
            )}
            {r.stream && <span>{t("aio.streamed")}</span>}
          </>
        }
        actions={<RequestTraceLink requestId={r.id} />}
      />
      <DetailLayout
        main={
          <>
            <Section title={t("aio.route")} bordered>
              <div className="flex flex-col gap-4 p-4">
                <RouteLine r={r} />
                <dl className="grid grid-cols-2 gap-x-6 gap-y-3 sm:grid-cols-4">
                  {(
                    [
                      [t("aio.alias"), r.alias ?? "—"],
                      [t("aio.route_reason"), r.route_reason ?? "—"],
                      [t("aio.attempts"), formatNumber(r.attempts ?? 1)],
                      [t("aio.kind"), r.model_kind ?? "chat"],
                      [t("aio.ingress"), r.ingress_format ?? "—"],
                      [t("aio.egress"), r.egress_format ?? "—"],
                      [t("aio.finish_reason"), r.finish_reason ?? "—"],
                      [t("aio.abort_action"), r.abort_action ?? "—"],
                    ] as const
                  ).map(([l, v]) => (
                    <div key={l} className="flex min-w-0 flex-col gap-0.5">
                      <dt className="text-meta text-muted-foreground">{l}</dt>
                      <dd className="truncate font-mono text-mono" title={v}>
                        {v}
                      </dd>
                    </div>
                  ))}
                </dl>
                {r.error_code && (
                  <Alert variant="error">
                    <AlertTitle>{t("aio.error_code")}</AlertTitle>
                    <AlertDescription>
                      <Mono>{r.error_code}</Mono>
                      {r.error_message && <p className="break-words">{r.error_message}</p>}
                    </AlertDescription>
                  </Alert>
                )}
              </div>
            </Section>
            <Section title={t("aio.timing")} bordered>
              <div className="p-4">
                <TimingBar r={r} />
              </div>
            </Section>
            <Section title={t("aio.usage_cost")} bordered>
              <div className="p-4">
                <UsageTable r={r} />
              </div>
            </Section>
            <Bodies envId={env.id} r={r} />
          </>
        }
        side={
          <>
            <FactsPanel title={t("aio.ids")} items={ids} />
            <FactsPanel
              title={t("aio.logging")}
              items={[
                [t("aio.log_level"), r.log_level ?? null],
                [t("aio.log_source"), r.log_level_source ?? null],
                [t("aio.bodies"), r.has_body ? t("aio.stored") : t("aio.not_stored")],
              ]}
            />
            {r.properties && Object.keys(r.properties).length > 0 && (
              <Panel className="flex flex-col gap-3 p-4">
                <h2 className="text-section">{t("aio.properties")}</h2>
                <PropList props={r.properties} label={t("aio.properties")} />
              </Panel>
            )}
          </>
        }
      />
    </Page>
  );
}

function Bodies({ envId, r }: { envId: string; r: AiRequest }) {
  const q = useOpQuery<AiBody>(
    "ai_requests.get_body",
    { env_id: envId, request_id: r.id },
    { enabled: !!r.has_body },
  );
  return (
    <Section title={t("aio.bodies")} description={t("aio.bodies_body")}>
      {!r.has_body ? (
        <Panel>
          <EmptyState
            title={t("aio.no_body")}
            description={t("aio.no_body_body", { level: r.log_level ?? "metadata" })}
          />
        </Panel>
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : !q.data ? (
        <Skeleton className="h-64 w-full rounded-xl" />
      ) : (
        <div className="flex flex-col gap-4">
          {q.data.masked && (
            <Alert variant="warning">
              <ShieldAlert aria-hidden />
              <AlertTitle>{t("aio.masked")}</AlertTitle>
              <AlertDescription>{t("aio.masked_body")}</AlertDescription>
            </Alert>
          )}
          {q.data.redactions && Object.keys(q.data.redactions).length > 0 && (
            <p className="text-meta text-muted-foreground">
              {t("aio.redactions", {
                list: Object.entries(q.data.redactions)
                  .map(([k, v]) => `${k} × ${v}`)
                  .join(", "),
              })}
            </p>
          )}
          <div className="flex min-w-0 flex-col gap-4">
            <div className="flex min-w-0 flex-col gap-2">
              <h3 className="text-meta text-muted-foreground">{t("aio.request_body")}</h3>
              <CodeBlock value={q.data.request ?? null} label={t("aio.request_body")} />
            </div>
            <div className="flex min-w-0 flex-col gap-2">
              <h3 className="text-meta text-muted-foreground">
                {t("aio.response_body")}
                {q.data.response_kind === "sse" && ` · ${t("aio.sse")}`}
              </h3>
              <CodeBlock value={q.data.response ?? null} label={t("aio.response_body")} />
            </div>
          </div>
        </div>
      )}
    </Section>
  );
}
