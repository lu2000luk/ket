// One piece of feedback (08 §2.5 `/feedback/$feedbackId`): message, screenshot (a 1 h link from feedback.get),
// sentiment frozen at submit time, AI triage, links to the crash, user, cluster and survey, metadata; and the triage
// panel (status, assignee, priority, category, tags, re-classified sentiment) through feedback.update.

import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link, useLocation } from "@tanstack/react-router";
import { ArrowLeft, ExternalLink, X } from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { Choice, PropList } from "@/components/data/parts";
import {
  SentimentBadge,
  StatusBadge,
  useFeedbackSettings,
  useMembers,
} from "@/components/feedback/parts";
import { PageHeader } from "@/components/page";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Tip } from "@/components/ui/tooltip";
import { ApiError, opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { type FeedbackItem, memberName, STATUSES } from "@/lib/feedback";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import type { InboxState } from "./$org.$project.$env.feedback.index";

export const Route = createFileRoute("/$org/$project/$env/feedback/$feedbackId")({
  head: () => ({ meta: [{ title: `${t("fb.title")} · Ket` }] }),
  component: FeedbackPage,
});

function FeedbackPage() {
  const { project } = Route.useRouteContext();
  if (!can(project, "feedback:read")) return <NoAccess />;
  return <FeedbackDetail />;
}

function FeedbackDetail() {
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const input = { env_id: env.id, id: params.feedbackId };
  const q = useOpQuery<FeedbackItem>("feedback.get", input, { staleTime: 0 });
  const listSearch = useLocation({ select: (l) => (l.state as InboxState).feedbackList });
  const back = (
    <Button
      variant="ghost"
      size="sm"
      render={<Link to="/$org/$project/$env/feedback" params={params} search={listSearch ?? {}} />}
    >
      <ArrowLeft aria-hidden />
      {t("fb.back")}
    </Button>
  );
  if (q.isPending) return <PageSkeleton />;
  if (q.isError)
    return (
      <div className="flex flex-col gap-2 p-6">
        <div>{back}</div>
        <QueryError
          error={q.error}
          retry={
            q.error instanceof ApiError && q.error.status === 404 ? undefined : () => q.refetch()
          }
        />
      </div>
    );
  const f = q.data;
  return (
    <div className="flex flex-col gap-4 p-6">
      <div>{back}</div>
      <PageHeader
        title={t("fb.detail_title", { kind: f.kind })}
        meta={
          <div className="flex flex-wrap items-center gap-2">
            <StatusBadge status={f.status} />
            <SentimentBadge f={f} />
            <Badge variant="outline">{t(`fb.source_${f.source}` as MessageKey) ?? f.source}</Badge>
            {f.priority != null && <Badge variant="warning">P{f.priority}</Badge>}
            <span className="text-muted-foreground text-sm">
              <time dateTime={f.inserted_at}>{formatDateTime(f.inserted_at)}</time>
            </span>
            {f.session_id && (
              <div className="ms-auto">
                <OpenInScratchpad
                  kind="session"
                  id={f.session_id}
                  label={t("scratch.open_session_in")}
                />
              </div>
            )}
          </div>
        }
      />
      <div className="grid gap-4 lg:grid-cols-[minmax(0,1fr)_20rem]">
        <div className="flex min-w-0 flex-col gap-4">
          <Card>
            <CardPanel>
              <blockquote className="whitespace-pre-wrap break-words text-base">
                {f.message || <span className="text-muted-foreground">{t("fb.no_message")}</span>}
              </blockquote>
            </CardPanel>
          </Card>
          {f.has_screenshot && <Screenshot f={f} />}
          {f.ai_triaged_at && f.ai && <AiTriage f={f} />}
          <Links f={f} />
          <Card>
            <CardHeader>
              <CardTitle>
                <h2>{t("fb.metadata")}</h2>
              </CardTitle>
            </CardHeader>
            <CardPanel>
              <PropList props={f.metadata ?? {}} label={t("fb.metadata")} />
            </CardPanel>
          </Card>
        </div>
        <aside aria-label={t("fb.triage_panel")} className="flex flex-col gap-4">
          {can(project, "feedback:write") ? (
            <TriagePanel f={f} input={input} />
          ) : (
            <ReadOnlyPanel f={f} />
          )}
        </aside>
      </div>
    </div>
  );
}

function Screenshot({ f }: { f: FeedbackItem }) {
  return (
    <Card>
      <CardHeader>
        <CardTitle>
          <h2>{t("fb.screenshot")}</h2>
        </CardTitle>
      </CardHeader>
      <CardPanel>
        {f.screenshot_url ? (
          <a
            href={f.screenshot_url}
            target="_blank"
            rel="noreferrer"
            className="block overflow-hidden rounded-lg border bg-muted"
          >
            <img
              src={f.screenshot_url}
              alt={t("fb.screenshot_alt")}
              className="max-h-[32rem] w-full object-contain"
              loading="lazy"
            />
          </a>
        ) : (
          <p className="text-muted-foreground text-sm">{t("fb.screenshot_missing")}</p>
        )}
      </CardPanel>
    </Card>
  );
}

function AiTriage({ f }: { f: FeedbackItem }) {
  const ai = f.ai;
  if (!ai) return null;
  return (
    <Card>
      <CardHeader>
        <CardTitle>
          <h2>{t("fb.ai_triage")}</h2>
        </CardTitle>
      </CardHeader>
      <CardPanel className="flex flex-col gap-3">
        {ai.summary && <p className="text-sm">{ai.summary}</p>}
        <Facts
          label={t("fb.ai_triage")}
          rows={[
            [t("fb.ai_category"), ai.category],
            [
              t("fb.ai_sentiment"),
              ai.sentiment_value &&
                `${ai.sentiment_value}${ai.sentiment_score != null ? ` (${ai.sentiment_score})` : ""}`,
            ],
            [t("fb.ai_urgency"), ai.urgency != null ? `${ai.urgency}/5` : null],
            [t("fb.ai_language"), ai.language],
            [t("fb.triaged_at"), f.ai_triaged_at && formatDateTime(f.ai_triaged_at)],
          ]}
        />
      </CardPanel>
    </Card>
  );
}

function Facts({ label, rows }: { label: string; rows: [string, ReactNode][] }) {
  const shown = rows.filter(([, v]) => v != null && v !== "");
  if (shown.length === 0) return null;
  return (
    <dl
      aria-label={label}
      className="grid grid-cols-[minmax(7rem,auto)_1fr] gap-x-4 gap-y-1.5 text-sm"
    >
      {shown.map(([k, v]) => (
        <div key={k} className="contents">
          <dt className="text-muted-foreground">{k}</dt>
          <dd className="min-w-0 break-all">{v}</dd>
        </div>
      ))}
    </dl>
  );
}

function Links({ f }: { f: FeedbackItem }) {
  const params = Route.useParams();
  const { project } = Route.useRouteContext();
  const hidden = <span className="text-muted-foreground">{t("fb.hidden")}</span>;
  // the Op returns null both when masked and when absent: "hidden" only for members without pii:read
  const pii = (v: string | null) => (v === null && !can(project, "pii:read") ? hidden : v);
  return (
    <Card>
      <CardHeader>
        <CardTitle>
          <h2>{t("fb.context")}</h2>
        </CardTitle>
      </CardHeader>
      <CardPanel>
        <Facts
          label={t("fb.context")}
          rows={[
            [
              t("fb.url"),
              f.url && (
                <a
                  href={f.url}
                  target="_blank"
                  rel="noreferrer"
                  className="inline-flex items-center gap-1 underline-offset-2 hover:underline"
                >
                  {f.url}
                  <ExternalLink className="size-3" aria-hidden />
                </a>
              ),
            ],
            [
              t("fb.user"),
              f.user_id && can(project, "users:read") ? (
                <Link
                  key="user"
                  to="/$org/$project/$env/users/$userId"
                  params={{ ...params, userId: f.user_id }}
                  className="font-mono underline-offset-2 hover:underline"
                >
                  {f.app_user_id ?? f.user_id}
                </Link>
              ) : (
                f.user_id
              ),
            ],
            [t("fb.app_user_id"), pii(f.app_user_id)],
            [t("fb.anonymous_id"), pii(f.anonymous_id)],
            [t("fb.email"), pii(f.email)],
            [t("fb.verified"), f.identity_verified ? t("fb.yes") : null],
            [
              t("fb.crash"),
              f.crash_id &&
                (can(project, "crashes:read") ? (
                  <Link
                    to="/$org/$project/$env/crashes/$crashId"
                    params={{ ...params, crashId: f.crash_id }}
                    className="font-mono underline-offset-2 hover:underline"
                  >
                    {f.crash_id}
                  </Link>
                ) : (
                  f.crash_id
                )),
            ],
            [t("fb.issue"), f.issue_id],
            [
              t("fb.cluster"),
              f.cluster_id && (
                <Link
                  to="/$org/$project/$env/feedback"
                  params={params}
                  search={{ cluster_id: f.cluster_id }}
                  className="font-mono underline-offset-2 hover:underline"
                >
                  {f.cluster_id}
                </Link>
              ),
            ],
            [
              t("fb.survey"),
              f.survey_id &&
                (can(project, "surveys:read") ? (
                  <Link
                    to="/$org/$project/$env/surveys/$surveyId"
                    params={{ ...params, surveyId: f.survey_id }}
                    className="font-mono underline-offset-2 hover:underline"
                  >
                    {f.survey_id}
                  </Link>
                ) : (
                  f.survey_id
                )),
            ],
            [t("fb.rating"), f.rating != null ? `${f.rating}/${f.rating_scale ?? "?"}` : null],
            [t("fb.ai_conversation"), f.ai_conversation_id],
            [t("fb.ai_message"), f.ai_message_id],
            [t("fb.ai_request"), f.ai_request_id],
            [t("fb.session"), f.session_id],
            [t("fb.event"), f.event_id],
            [
              t("fb.id"),
              <span key="id" className="font-mono">
                {f.id}
              </span>,
            ],
          ]}
        />
      </CardPanel>
    </Card>
  );
}

function ReadOnlyPanel({ f }: { f: FeedbackItem }) {
  const { org } = Route.useRouteContext();
  const members = useMembers(org.id);
  return (
    <Card>
      <CardPanel>
        <Facts
          label={t("fb.triage_panel")}
          rows={[
            [t("fb.status"), <StatusBadge key="s" status={f.status} />],
            [
              t("fb.assignee"),
              f.assignee_member_id &&
                memberName(members.get(f.assignee_member_id), f.assignee_member_id),
            ],
            [t("fb.priority"), f.priority != null ? `P${f.priority}` : null],
            [t("fb.category"), f.category],
            [t("fb.tags"), f.tags.join(", ")],
          ]}
        />
      </CardPanel>
    </Card>
  );
}

const NONE = "none";

function TriagePanel({ f, input }: { f: FeedbackItem; input: { env_id: string; id: string } }) {
  const { org, project, env, me } = Route.useRouteContext();
  const api = useApi();
  const qc = useQueryClient();
  const members = useMembers(org.id);
  const settings = useFeedbackSettings(project.id, env.id);
  const update = useOpMutation<FeedbackItem>("feedback.update", {
    onSuccess: (row) => {
      // keep the 1 h screenshot link the get gave; update does not mint one
      qc.setQueryData(opQuery(api, "feedback.get", input).queryKey, {
        ...row,
        screenshot_url: f.screenshot_url,
      });
      toast.success(t("fb.saved"));
    },
    onError: (e) => toast.error(e),
  });
  const save = (patch: Record<string, unknown>) => update.mutate({ ...input, ...patch });

  const assignees = [
    { value: NONE, label: t("fb.unassigned") },
    ...[...members.values()].map((m) => ({ value: m.id, label: memberName(m, m.id) })),
  ];
  for (const id of [f.assignee_member_id, me.member.id])
    if (id && !assignees.some((a) => a.value === id))
      assignees.push({
        value: id,
        label: id === me.member.id ? memberName(me.member, id) : id,
      });

  const options = settings.data?.effective.sentiment_options ?? [];
  const sentiments = [
    ...(f.sentiment && !options.some((o) => o.value === f.sentiment?.value)
      ? [{ value: f.sentiment.value, label: t("fb.removed_option", { label: f.sentiment.label }) }]
      : []),
    ...options.map((o) => ({ value: o.value, label: o.label })),
  ];

  return (
    <Card>
      <CardHeader>
        <CardTitle>
          <h2>{t("fb.triage_panel")}</h2>
        </CardTitle>
      </CardHeader>
      <CardPanel className="flex flex-col gap-4">
        <Field>
          <FieldLabel>{t("fb.status")}</FieldLabel>
          <Choice
            className="w-full"
            label={t("fb.status")}
            value={f.status}
            options={STATUSES.map((s) => ({ value: s, label: t(`fb.status_${s}` as MessageKey) }))}
            onChange={(status) => status !== f.status && save({ status })}
          />
        </Field>
        <Field>
          <FieldLabel>{t("fb.assignee")}</FieldLabel>
          <Choice
            className="w-full"
            label={t("fb.assignee")}
            value={f.assignee_member_id ?? NONE}
            options={assignees}
            onChange={(v) =>
              v !== (f.assignee_member_id ?? NONE) &&
              save({ assignee_member_id: v === NONE ? null : v })
            }
          />
          {f.assignee_member_id !== me.member.id && (
            <Button
              size="xs"
              variant="link"
              className="self-start px-0"
              onClick={() => save({ assignee_member_id: me.member.id })}
            >
              {t("fb.assign_me")}
            </Button>
          )}
        </Field>
        <Field>
          <FieldLabel>{t("fb.priority")}</FieldLabel>
          <Choice
            className="w-full"
            label={t("fb.priority")}
            value={f.priority == null ? NONE : String(f.priority)}
            options={[
              { value: NONE, label: t("fb.no_priority") },
              ...[1, 2, 3, 4, 5].map((p) => ({
                value: String(p),
                label: t(`fb.priority_${p}` as MessageKey),
              })),
            ]}
            onChange={(v) => {
              const priority = v === NONE ? null : Number(v);
              if (priority !== f.priority) save({ priority });
            }}
          />
        </Field>
        <Field>
          <FieldLabel>{t("fb.sentiment")}</FieldLabel>
          <Choice
            className="w-full"
            label={t("fb.sentiment")}
            value={f.sentiment?.value ?? NONE}
            options={[
              ...(f.sentiment ? [] : [{ value: NONE, label: t("fb.no_sentiment") }]),
              ...sentiments,
            ]}
            onChange={(v) => v !== NONE && v !== f.sentiment?.value && save({ sentiment: v })}
          />
          <p className="text-muted-foreground text-xs">{t("fb.reclassify_help")}</p>
        </Field>
        <CategoryField
          key={f.category ?? ""}
          value={f.category}
          onSave={(category) => save({ category })}
        />
        <TagsField tags={f.tags} onSave={(tags) => save({ tags })} />
      </CardPanel>
    </Card>
  );
}

function CategoryField({
  value,
  onSave,
}: {
  value: string | null;
  onSave: (v: string | null) => void;
}) {
  const [draft, setDraft] = useState(value ?? "");
  const commit = () => {
    const v = draft.trim() || null;
    if (v !== value) onSave(v);
  };
  return (
    <Field>
      <FieldLabel>{t("fb.category")}</FieldLabel>
      <Input
        value={draft}
        maxLength={64}
        placeholder={t("fb.category_placeholder")}
        onChange={(e) => setDraft(e.target.value)}
        onBlur={commit}
        onKeyDown={(e) => {
          if (e.key === "Enter") {
            e.preventDefault();
            commit();
          }
        }}
      />
    </Field>
  );
}

function TagsField({ tags, onSave }: { tags: string[]; onSave: (tags: string[]) => void }) {
  const [draft, setDraft] = useState("");
  function add(e: FormEvent) {
    e.preventDefault();
    const tag = draft.trim();
    if (!tag || tags.includes(tag) || tags.length >= 32) return;
    onSave([...tags, tag]);
    setDraft("");
  }
  return (
    <div className="flex flex-col gap-2">
      <form className="flex flex-col gap-2" onSubmit={add}>
        <Field>
          <FieldLabel>{t("fb.tags")}</FieldLabel>
          <div className="flex gap-2">
            <Input
              value={draft}
              maxLength={64}
              placeholder={t("fb.tag_placeholder")}
              onChange={(e) => setDraft(e.target.value)}
            />
            <Button type="submit" variant="outline" disabled={!draft.trim()}>
              {t("fb.add_tag")}
            </Button>
          </div>
        </Field>
      </form>
      {tags.length > 0 && (
        <ul aria-label={t("fb.tags")} className="flex flex-wrap gap-1.5">
          {tags.map((tag) => (
            <li key={tag}>
              <Badge variant="secondary" size="lg" className="gap-1 ps-2">
                {tag}
                <Tip label={t("fb.remove_tag", { tag })}>
                  <button
                    type="button"
                    className="rounded-sm p-0.5 hover:bg-accent"
                    aria-label={t("fb.remove_tag", { tag })}
                    onClick={() => onSave(tags.filter((x) => x !== tag))}
                  >
                    <X className="size-3" aria-hidden />
                  </button>
                </Tip>
              </Badge>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}
