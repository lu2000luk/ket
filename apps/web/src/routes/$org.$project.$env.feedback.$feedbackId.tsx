// One piece of feedback (08 §2.5 `/feedback/$feedbackId`): message, screenshot (a 1 h link from feedback.get),
// sentiment frozen at submit time, AI triage, links to the crash, user, cluster and survey, metadata; and the triage
// panel (status, assignee, priority, category, tags, re-classified sentiment) through feedback.update, with an AI
// wand (feedback.suggest_triage) whose proposal is applied or discarded.

import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link, useLocation } from "@tanstack/react-router";
import { ArrowRight, ExternalLink, Plus, X } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Choice, PropList } from "@/components/data/parts";
import { Ago, AsideSection, DetailLayout, Facts } from "@/components/detail";
import {
  SentimentBadge,
  StatusBadge,
  useFeedbackSettings,
  useMembers,
} from "@/components/feedback/parts";
import { GenerateWand } from "@/components/generate-wand";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge as Badge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Tip } from "@/components/ui/tooltip";
import { ApiError, opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { type FeedbackItem, memberName, STATUSES } from "@/lib/feedback";
import { platformName } from "@/lib/forms";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import type { InboxState } from "./$org.$project.$env.feedback.index";

export const Route = createFileRoute("/$org/$project/$env/feedback/$feedbackId")({
  head: () => ({ meta: [{ title: `${t("fb.title")} · Ket` }] }),
  component: FeedbackPage,
});

/** The form platform a survey response was imported from (`metadata.import.platform`). */
const importedFrom = (m: Record<string, unknown> | undefined) => {
  const imp = m?.import as { platform?: string } | undefined;
  return imp?.platform ? platformName(imp.platform) : "";
};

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
  const crumbs = [
    {
      label: t("fb.back"),
      href: `/${params.org}/${params.project}/${params.env}/feedback`,
      search: listSearch ?? {},
    },
    { label: params.feedbackId },
  ];
  if (q.isPending) return <PageSkeleton />;
  if (q.isError)
    return (
      <Page>
        <PageHeader breadcrumb={crumbs} title={t("fb.title")} />
        <QueryError
          className=""
          error={q.error}
          retry={
            q.error instanceof ApiError && q.error.status === 404 ? undefined : () => q.refetch()
          }
        />
      </Page>
    );
  const f = q.data;
  return (
    <Page>
      <PageHeader
        breadcrumb={crumbs}
        title={t("fb.detail_title", { kind: f.kind })}
        meta={
          <>
            <StatusBadge status={f.status} />
            <SentimentBadge f={f} />
            <span>{t(`fb.source_${f.source}` as MessageKey) ?? f.source}</span>
            {importedFrom(f.metadata) && (
              <span>{t("sf.imported_from", { platform: importedFrom(f.metadata) })}</span>
            )}
            {f.priority != null && <Badge tone="warning" label={`P${f.priority}`} />}
            <Ago iso={f.inserted_at} />
          </>
        }
        actions={
          f.session_id && (
            <OpenInScratchpad
              kind="session"
              id={f.session_id}
              label={t("scratch.open_session_in")}
            />
          )
        }
      />
      <DetailLayout
        asideLabel={t("fb.triage_panel")}
        aside={
          can(project, "feedback:write") ? (
            <TriagePanel f={f} input={input} />
          ) : (
            <ReadOnlyPanel f={f} />
          )
        }
      >
        <blockquote className="whitespace-pre-wrap break-words border-brand border-s-2 ps-4 font-normal text-section leading-6">
          {f.message || <span className="text-muted-foreground">{t("fb.no_message")}</span>}
        </blockquote>
        {f.has_screenshot && <Screenshot f={f} />}
        {f.ai_triaged_at && f.ai && <AiTriage f={f} />}
        <Links f={f} />
        <Section title={t("fb.metadata")}>
          <Panel className="p-4">
            <PropList props={f.metadata ?? {}} label={t("fb.metadata")} />
          </Panel>
        </Section>
      </DetailLayout>
    </Page>
  );
}

function Screenshot({ f }: { f: FeedbackItem }) {
  return (
    <Section title={t("fb.screenshot")}>
      {f.screenshot_url ? (
        <a
          href={f.screenshot_url}
          target="_blank"
          rel="noreferrer"
          className="block overflow-hidden rounded-xl border bg-muted outline-none focus-visible:ring-2 focus-visible:ring-ring"
        >
          <img
            src={f.screenshot_url}
            alt={t("fb.screenshot_alt")}
            className="max-h-[32rem] w-full object-contain"
            loading="lazy"
          />
        </a>
      ) : (
        <p className="text-body text-muted-foreground">{t("fb.screenshot_missing")}</p>
      )}
    </Section>
  );
}

function AiTriage({ f }: { f: FeedbackItem }) {
  const ai = f.ai;
  if (!ai) return null;
  return (
    <Section title={t("fb.ai_triage")}>
      <Panel className="flex flex-col gap-3 p-4">
        {ai.summary && <p className="text-body">{ai.summary}</p>}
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
      </Panel>
    </Section>
  );
}

function Links({ f }: { f: FeedbackItem }) {
  const params = Route.useParams();
  const { project } = Route.useRouteContext();
  const hidden = <span className="text-muted-foreground">{t("fb.hidden")}</span>;
  // the Op returns null both when masked and when absent: "hidden" only for members without pii:read
  const pii = (v: string | null) => (v === null && !can(project, "pii:read") ? hidden : v);
  return (
    <Section title={t("fb.context")}>
      <Panel className="p-4">
        <Facts
          label={t("fb.context")}
          rows={[
            [
              t("fb.url"),
              // end-user supplied: only http(s) becomes a link, anything else (javascript:, data:) stays text
              f.url &&
                (/^https?:\/\//i.test(f.url) ? (
                  <a
                    href={f.url}
                    target="_blank"
                    rel="noreferrer"
                    className="inline-flex items-center gap-1 underline-offset-2 hover:underline"
                  >
                    {f.url}
                    <ExternalLink className="size-3" aria-hidden />
                  </a>
                ) : (
                  <span className="break-all">{f.url}</span>
                )),
            ],
            [
              t("fb.user"),
              f.user_id && can(project, "users:read") ? (
                <Link
                  key="user"
                  to="/$org/$project/$env/users/$userId"
                  params={{ ...params, userId: f.user_id }}
                  className="text-mono underline-offset-2 hover:underline"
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
                    className="text-mono underline-offset-2 hover:underline"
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
                  className="text-mono underline-offset-2 hover:underline"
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
                    className="text-mono underline-offset-2 hover:underline"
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
              <span key="id" className="text-mono">
                {f.id}
              </span>,
            ],
          ]}
        />
      </Panel>
    </Section>
  );
}

function ReadOnlyPanel({ f }: { f: FeedbackItem }) {
  const { org } = Route.useRouteContext();
  const members = useMembers(org.id);
  return (
    <AsideSection title={t("fb.triage_panel")}>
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
    </AsideSection>
  );
}

const NONE = "none";

type Triage = {
  status: string;
  assignee_member_id: string | null;
  priority: number | null;
  sentiment: string | null;
  category: string | null;
  tags: string[];
};
type Suggestion = Triage & { reason?: string };
const TRIAGE_KEYS = [
  "status",
  "assignee_member_id",
  "priority",
  "sentiment",
  "category",
  "tags",
] as const;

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
  const [suggestion, setSuggestion] = useState<Suggestion | null>(null);
  async function suggest(instruction: string) {
    setSuggestion(
      await api.op<Suggestion>("feedback.suggest_triage", {
        ...input,
        ...(instruction ? { instruction } : {}),
      }),
    );
  }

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

  const current: Triage = {
    status: f.status,
    assignee_member_id: f.assignee_member_id,
    priority: f.priority,
    sentiment: f.sentiment?.value ?? null,
    category: f.category,
    tags: f.tags,
  };
  const show = (key: keyof Triage, v: Triage[keyof Triage]): string => {
    if (key === "status") return t(`fb.status_${v}` as MessageKey);
    if (key === "assignee_member_id")
      return typeof v === "string" ? memberName(members.get(v), v) : t("fb.unassigned");
    if (key === "priority") return v == null ? t("fb.no_priority") : `P${v}`;
    if (key === "sentiment")
      return v == null
        ? t("fb.no_sentiment")
        : (sentiments.find((o) => o.value === v)?.label ?? String(v));
    if (key === "tags") return (v as string[]).join(", ") || "–";
    return (v as string | null) ?? "–";
  };

  return (
    <AsideSection
      title={t("fb.triage_panel")}
      actions={
        <GenerateWand label={t("fb.suggest")} tooltip={t("fb.suggest")} onGenerate={suggest} />
      }
    >
      <div className="flex flex-col gap-4">
        {suggestion && (
          <TriageProposal
            current={current}
            suggestion={suggestion}
            show={show}
            onDiscard={() => setSuggestion(null)}
            onApply={(patch) => {
              save(patch);
              setSuggestion(null);
            }}
          />
        )}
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
          <p className="text-meta text-muted-foreground">{t("fb.reclassify_help")}</p>
        </Field>
        <CategoryField
          key={f.category ?? ""}
          value={f.category}
          onSave={(category) => save({ category })}
        />
        <TagsField tags={f.tags} onSave={(tags) => save({ tags })} />
      </div>
    </AsideSection>
  );
}

const triageLabel: Record<keyof Triage, MessageKey> = {
  status: "fb.status",
  assignee_member_id: "fb.assignee",
  priority: "fb.priority",
  sentiment: "fb.sentiment",
  category: "fb.category",
  tags: "fb.tags",
};

/** The wand's answer: the fields it would change (current → suggested), applied in one feedback.update. */
function TriageProposal({
  current,
  suggestion,
  show,
  onApply,
  onDiscard,
}: {
  current: Triage;
  suggestion: Suggestion;
  show: (key: keyof Triage, v: Triage[keyof Triage]) => string;
  onApply: (patch: Partial<Triage>) => void;
  onDiscard: () => void;
}) {
  const changed = TRIAGE_KEYS.filter(
    (k) => JSON.stringify(current[k]) !== JSON.stringify(suggestion[k]),
  );
  return (
    <section
      aria-label={t("fb.suggestion")}
      className="flex flex-col gap-2 rounded-lg border border-brand/40 p-3"
    >
      {suggestion.reason && <p className="text-body">{suggestion.reason}</p>}
      {changed.length === 0 ? (
        <p className="text-meta text-muted-foreground">{t("wand.no_change")}</p>
      ) : (
        <dl className="flex flex-col gap-1.5">
          {changed.map((k) => (
            <div key={k} className="flex flex-col">
              <dt className="text-meta text-muted-foreground">{t(triageLabel[k])}</dt>
              <dd className="flex min-w-0 flex-wrap items-center gap-1 text-body">
                <span className="text-muted-foreground">{show(k, current[k])}</span>
                <ArrowRight className="size-3 shrink-0 text-muted-foreground" aria-hidden />
                <span className="break-words">{show(k, suggestion[k])}</span>
              </dd>
            </div>
          ))}
        </dl>
      )}
      <div className="flex justify-end gap-2">
        <Button size="xs" variant="ghost" onClick={onDiscard}>
          {t("wand.discard")}
        </Button>
        {changed.length > 0 && (
          <Button
            size="xs"
            onClick={() => onApply(Object.fromEntries(changed.map((k) => [k, suggestion[k]])))}
          >
            {t("fb.apply")}
          </Button>
        )}
      </div>
    </section>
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
          <div className="flex w-full gap-2">
            <Input
              value={draft}
              maxLength={64}
              placeholder={t("fb.tag_placeholder")}
              onChange={(e) => setDraft(e.target.value)}
            />
            <Button type="submit" variant="outline" disabled={!draft.trim()}>
              <Plus aria-hidden />
              {t("fb.add_tag")}
            </Button>
          </div>
        </Field>
      </form>
      {tags.length > 0 && (
        <ul aria-label={t("fb.tags")} className="flex flex-wrap gap-1.5">
          {tags.map((tag) => (
            <li key={tag}>
              <span className="inline-flex h-6 items-center gap-1 rounded-md border bg-muted ps-2 pe-0.5 text-body">
                {tag}
                <Tip label={t("fb.remove_tag", { tag })}>
                  <button
                    type="button"
                    className="rounded-sm p-1 text-muted-foreground outline-none hover:bg-accent hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                    aria-label={t("fb.remove_tag", { tag })}
                    onClick={() => onSave(tags.filter((x) => x !== tag))}
                  >
                    <X className="size-3" aria-hidden />
                  </button>
                </Tip>
              </span>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}
