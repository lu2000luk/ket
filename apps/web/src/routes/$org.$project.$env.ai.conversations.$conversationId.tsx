// One AI conversation (08 §2.5 `/ai/conversations/$conversationId`, 04 §9, §13.5): totals (turns, tokens, cost,
// mean satisfaction), the turn timeline from ai_requests.list `conversation_id` (oldest first, model switches marked,
// each turn's satisfaction estimate from ai_satisfaction.get_estimates, a click opens the request), and the
// override editor (ai_conversations.set_override / clear_override) in the sidebar. A conversation derived from the
// request log ("Store conversations" off) has no overrides: the facts say how it was identified and where it is
// pinned.
import { createFileRoute } from "@tanstack/react-router";
import { ArrowRightLeft } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ModelCombobox } from "@/components/ai/model-combobox";
import {
  Ago,
  aiBase,
  Cost,
  DetailLayout,
  FactsPanel,
  IdentifiedBy,
  Mono,
  Pinned,
  QLink,
  RequestDrawer,
} from "@/components/ai-obs/parts";
import { Choice, PropList } from "@/components/data/parts";
import { formatKpi, KpiCard, KpiStrip } from "@/components/kpi";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { EmptyState, ListSkeleton, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  type AiRequest,
  type Conversation,
  type Estimate,
  fmtCost,
  fmtCostExact,
  fmtMs,
  requestStatus,
  tokensOf,
} from "@/lib/ai-obs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/ai/conversations/$conversationId")({
  component: ConversationPage,
});

const EFFORTS = ["none", "minimal", "low", "medium", "high", "xhigh", "max"] as const;

/** Turns oldest first, each flagged when its upstream model differs from the turn before. */
export function timeline(requests: AiRequest[]) {
  const asc = [...requests].sort((a, b) => (a.ts ?? "").localeCompare(b.ts ?? ""));
  return asc.map((r, i) => ({
    r,
    switched: i > 0 && !!r.upstream_model && r.upstream_model !== asc[i - 1].upstream_model,
  }));
}

/** A 0..1 satisfaction score as a badge tone and 1-5 stars text. */
const scoreTone = (s: number) => (s >= 0.66 ? "success" : s >= 0.4 ? "warning" : "error");

function ConversationPage() {
  const { org, project, env } = Route.useRouteContext();
  const { conversationId } = Route.useParams();
  const base = aiBase(org, project, env);
  const [open, setOpen] = useState<AiRequest | null>(null);
  const q = useOpQuery<Conversation>("ai_conversations.get", {
    env_id: env.id,
    conversation: conversationId,
  });
  const reqs = useOpQuery<{ requests?: AiRequest[] }>("ai_requests.list", {
    env_id: env.id,
    conversation_id: conversationId,
    limit: 200,
  });
  const est = useOpQuery<{ estimates?: Estimate[] }>("ai_satisfaction.get_estimates", {
    env_id: env.id,
    conversation_id: conversationId,
    limit: 200,
  });

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data) return <PageSkeleton />;
  const c = q.data;
  const byMessage = new Map((est.data?.estimates ?? []).map((e) => [e.message_id, e]));
  const scores = (est.data?.estimates ?? [])
    .map((e) => e.score)
    .filter((s) => s != null) as number[];
  const mean = scores.length ? scores.reduce((a, b) => a + b, 0) / scores.length : null;
  const turns = timeline(reqs.data?.requests ?? []);

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("aio.conversations_title"), href: `${base}/conversations` },
          { label: c.external_id ?? c.id },
        ]}
        title={c.external_id ?? c.id}
        meta={
          <>
            {c.stored === false ? (
              <StatusBadge tone="neutral" label={t("aio.not_stored")} />
            ) : c.ended_at ? (
              <StatusBadge status="closed" label={t("aio.ended")} />
            ) : (
              <StatusBadge status="active" />
            )}
            <span>
              {t("aio.started")} <Ago iso={c.first_seen_at} />
            </span>
            <span>
              {t("aio.last_seen")} <Ago iso={c.last_seen_at} />
            </span>
          </>
        }
      />
      <KpiStrip label={t("aio.conversation_totals")} className="grid-cols-2 lg:grid-cols-4">
        <KpiCard label={t("aio.turns")} value={c.turns ?? 0} compare={false} />
        <KpiCard label={t("aio.tokens")} value={c.usage?.tokens ?? 0} compare={false} />
        <KpiCard
          label={t("aio.cost")}
          value={c.usage?.cost_micros ?? 0}
          format={(n) => fmtCost(n)}
          exact={(n) => fmtCostExact(n)}
          compare={false}
        />
        <KpiCard
          label={t("aio.satisfaction")}
          value={mean}
          format={(n) => `${Math.round(n * 100)}%`}
          exact={(n) => n.toFixed(3)}
          loading={est.isPending}
          compare={false}
          footer={
            <span className="text-meta text-muted-foreground">
              {t("aio.estimates_n", { n: scores.length })}
            </span>
          }
        />
      </KpiStrip>
      <DetailLayout
        main={
          <Section title={t("aio.timeline")} description={t("aio.timeline_body")}>
            <Panel>
              {reqs.isError ? (
                <QueryError error={reqs.error} retry={() => reqs.refetch()} className="m-3" />
              ) : reqs.isPending ? (
                <div className="p-4">
                  <ListSkeleton rows={6} />
                </div>
              ) : turns.length === 0 ? (
                <EmptyState
                  variant="no-results"
                  title={t("aio.timeline_empty")}
                  description={t("aio.timeline_empty_body")}
                />
              ) : (
                <ol className="flex flex-col">
                  {turns.map(({ r, switched }, i) => {
                    const e = r.message_id ? byMessage.get(r.message_id) : undefined;
                    return (
                      <li key={r.id} className="relative flex gap-3 px-4 py-3 not-last:border-b">
                        <span
                          aria-hidden
                          className={cn(
                            "mt-1 flex size-6 shrink-0 items-center justify-center rounded-full border text-micro tabular-nums",
                            switched && "border-brand text-brand-text",
                          )}
                        >
                          {i + 1}
                        </span>
                        <button
                          type="button"
                          onClick={() => setOpen(r)}
                          className="flex min-w-0 flex-1 flex-col gap-1 rounded-md text-start outline-none focus-visible:ring-2 focus-visible:ring-ring"
                        >
                          <span className="flex min-w-0 flex-wrap items-center gap-2">
                            <span className="truncate font-medium">
                              {r.upstream_model ?? r.requested_model}
                            </span>
                            {switched && (
                              <span className="inline-flex items-center gap-1 text-brand-text text-meta">
                                <ArrowRightLeft aria-hidden className="size-3.5" />
                                {t("aio.model_switch")}
                              </span>
                            )}
                            <StatusBadge status={requestStatus(r)} />
                            {e?.score != null && (
                              <StatusBadge
                                tone={scoreTone(e.score)}
                                label={t("aio.sat_score", { score: Math.round(e.score * 100) })}
                                title={t("aio.sat_detail", {
                                  rating: e.predicted_rating ?? "?",
                                  confidence: Math.round((e.confidence ?? 0) * 100),
                                })}
                              />
                            )}
                          </span>
                          <span className="flex flex-wrap gap-x-4 text-meta text-muted-foreground tabular-nums">
                            <Ago iso={r.ts} />
                            <span>{t("aio.n_tokens", { n: formatKpi(tokensOf(r.usage)) })}</span>
                            <span>{fmtCost(r.cost_micros)}</span>
                            <span>{fmtMs(r.latency_ms)}</span>
                            {(r.usage?.cache_read ?? 0) > 0 && (
                              <span>
                                {t("aio.cached_n", { n: formatKpi(r.usage?.cache_read ?? 0) })}
                              </span>
                            )}
                          </span>
                        </button>
                      </li>
                    );
                  })}
                </ol>
              )}
              {!reqs.isPending && !reqs.isError && turns.length < (c.turns ?? 0) && (
                <p className="border-t px-4 py-2 text-meta text-muted-foreground">
                  {t("aio.turns_partial", {
                    shown: formatNumber(turns.length),
                    total: formatNumber(c.turns ?? 0),
                  })}
                </p>
              )}
            </Panel>
          </Section>
        }
        side={
          <>
            {c.stored !== false && (
              <Overrides c={c} envId={env.id} canWrite={can(project, "ai:write")} />
            )}
            <FactsPanel
              title={t("aio.details")}
              items={[
                [t("aio.conversation"), <Mono key="id">{c.id}</Mono>],
                // the page title is the app's own thread id when it sent one
                [
                  t("aio.external_id"),
                  c.external_id ? <Mono key="ext">{c.external_id}</Mono> : null,
                ],
                [
                  t("aio.user"),
                  c.user_id ? (
                    <QLink
                      key="k226"
                      href={`${base}/conversations?user_id=${encodeURIComponent(c.user_id)}`}
                      className="truncate font-mono text-mono underline-offset-4 hover:underline"
                    >
                      {c.user_id}
                    </QLink>
                  ) : null,
                ],
                [t("aio.identified_by"), <IdentifiedBy key="idb" value={c.identified_by} />],
                [
                  t("aio.pinned_to"),
                  c.provider || c.upstream_model ? <Pinned key="pin" c={c} /> : null,
                ],
                [
                  t("aio.cache_hits"),
                  t("aio.cache_hits_of", {
                    hits: formatNumber(c.cache_hits ?? 0),
                    turns: formatNumber(c.turns ?? 0),
                  }),
                ],
                [
                  t("aio.cache_saved"),
                  c.cache_savings_micros != null ? (
                    <Cost key="sv" micros={c.cache_savings_micros} />
                  ) : null,
                ],
                [t("aio.messages"), c.messages == null ? null : formatNumber(c.messages)],
                [t("aio.tok_input"), formatNumber(c.usage?.input_tokens ?? 0)],
                [t("aio.tok_output"), formatNumber(c.usage?.output_tokens ?? 0)],
                [t("aio.tok_cache_read"), formatNumber(c.usage?.cache_read_tokens ?? 0)],
                [t("aio.cost"), <Cost key="c" micros={c.usage?.cost_micros} />],
              ]}
            >
              <QLink
                href={`${base}/requests?conversation_id=${encodeURIComponent(c.id)}`}
                className="mt-2 self-start text-body underline-offset-4 hover:underline"
              >
                {t("aio.view_in_log")}
              </QLink>
            </FactsPanel>
            {c.metadata && Object.keys(c.metadata).length > 0 && (
              <Panel className="flex flex-col gap-3 p-4">
                <h2 className="text-section">{t("aio.metadata")}</h2>
                <PropList props={c.metadata} label={t("aio.metadata")} />
              </Panel>
            )}
          </>
        }
      />
      <RequestDrawer
        request={open}
        href={(id) => `${base}/requests/${id}`}
        onClose={() => setOpen(null)}
      />
    </Page>
  );
}

function Overrides({ c, envId, canWrite }: { c: Conversation; envId: string; canWrite: boolean }) {
  const [model, setModel] = useState(c.model_override ?? "");
  const [effort, setEffort] = useState(c.effort_override ?? "");
  const p = (c.params_override ?? {}) as { temperature?: number; maxTokens?: number };
  const [temperature, setTemperature] = useState(p.temperature?.toString() ?? "");
  const [maxTokens, setMaxTokens] = useState(p.maxTokens?.toString() ?? "");
  const set = useOpMutation("ai_conversations.set_override", {
    onSuccess: () => toast.success(t("aio.override_saved")),
    onError: (e) => toast.error(e),
  });
  const clear = useOpMutation("ai_conversations.clear_override", {
    onSuccess: () => {
      setModel("");
      setEffort("");
      setTemperature("");
      setMaxTokens("");
      toast.success(t("aio.override_cleared"));
    },
    onError: (e) => toast.error(e),
  });
  const active = !!(c.model_override || c.effort_override || Object.keys(p).length);
  const temp = temperature === "" ? undefined : Number(temperature);
  const max = maxTokens === "" ? undefined : Number(maxTokens);
  const invalid =
    (temp !== undefined && (Number.isNaN(temp) || temp < 0 || temp > 2)) ||
    (max !== undefined && (!Number.isInteger(max) || max < 1));

  const submit = (e: FormEvent) => {
    e.preventDefault();
    const params = {
      ...(temp !== undefined ? { temperature: temp } : {}),
      ...(max !== undefined ? { maxTokens: max } : {}),
    };
    set.mutate({
      env_id: envId,
      conversation: c.id,
      ...(model.trim() ? { model: model.trim() } : {}),
      ...(effort ? { effort } : {}),
      ...(Object.keys(params).length ? { params } : {}),
    });
  };

  return (
    <Panel className="flex flex-col gap-3 p-4">
      <div className="flex items-center justify-between gap-2">
        <h2 className="text-section">{t("aio.overrides")}</h2>
        {active ? <StatusBadge tone="brand" label={t("aio.active")} /> : null}
      </div>
      <p className="text-meta text-muted-foreground">{t("aio.overrides_body")}</p>
      <form className="flex flex-col gap-3" onSubmit={submit}>
        <Field>
          <FieldLabel>{t("aio.model")}</FieldLabel>
          <ModelCombobox
            size="sm"
            label={t("aio.model")}
            value={model}
            disabled={!canWrite}
            placeholder={t("aio.model_placeholder")}
            onChange={setModel}
          />
        </Field>
        <Field>
          <FieldLabel>{t("aio.effort")}</FieldLabel>
          <Choice
            label={t("aio.effort")}
            value={effort || "unset"}
            className="w-full"
            options={[
              { value: "unset", label: t("aio.unset") },
              ...EFFORTS.map((x) => ({ value: x, label: x })),
            ]}
            onChange={(v) => setEffort(v === "unset" ? "" : v)}
          />
        </Field>
        <div className="grid grid-cols-2 gap-3">
          <Field>
            <FieldLabel>{t("aio.temperature")}</FieldLabel>
            <Input
              size="sm"
              inputMode="decimal"
              value={temperature}
              disabled={!canWrite}
              onChange={(e) => setTemperature(e.target.value)}
            />
          </Field>
          <Field>
            <FieldLabel>{t("aio.max_tokens")}</FieldLabel>
            <Input
              size="sm"
              inputMode="numeric"
              value={maxTokens}
              disabled={!canWrite}
              onChange={(e) => setMaxTokens(e.target.value)}
            />
          </Field>
        </div>
        {invalid && (
          <p className="text-destructive-foreground text-xs">{t("aio.override_invalid")}</p>
        )}
        {canWrite ? (
          <div className="flex gap-2">
            <Button type="submit" size="sm" loading={set.isPending} disabled={invalid}>
              {t("aio.save_override")}
            </Button>
            {active && (
              <Button
                type="button"
                size="sm"
                variant="ghost"
                loading={clear.isPending}
                onClick={() => clear.mutate({ env_id: envId, conversation: c.id })}
              >
                {t("aio.clear_override")}
              </Button>
            )}
          </div>
        ) : (
          <p className="text-meta text-muted-foreground">{t("aio.needs_write")}</p>
        )}
      </form>
    </Panel>
  );
}
