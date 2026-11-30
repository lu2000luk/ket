// One survey (08 §2.5 `/surveys/$surveyId`, 06 §3.5): results in this environment (`surveys.results`: NPS, CSAT,
// averages, distributions, stored sentiment), the question builder (`surveys.update`, per-question sentiment option
// overrides on rating/csat questions, 06 §3.6), and targeting per environment (`surveys.set_state`: status, KEX
// condition, percentage, window); archive and delete.

import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { ArrowDown, ArrowUp, Ellipsis, Plus, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { Bars } from "@/components/charts/bars";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { Choice, Confirm } from "@/components/data/parts";
import { OptionsEditor, useFeedbackSettings } from "@/components/feedback/parts";
import { KexInput } from "@/components/flags/kex-input";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { ConfirmButton } from "@/components/settings/kit";
import {
  EmptyState,
  KpiStripSkeleton,
  NoAccess,
  PageSkeleton,
  QueryError,
} from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Switch } from "@/components/ui/switch";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { ApiError, useOpMutation, useOpQuery } from "@/lib/api";
import {
  BUILTIN_OPTIONS,
  cleanQuestion,
  distributionRows,
  newQuestion,
  nextQuestionId,
  QUESTION_TYPES,
  type Question,
  type QuestionResult,
  type QuestionType,
  questionsProblem,
  type SentimentOption,
  type Survey,
  type SurveyResults,
  type SurveyState,
  type SurveyStatus,
  scaleOf,
} from "@/lib/feedback";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

const TABS = ["results", "questions", "targeting"] as const;
type Tab = (typeof TABS)[number];

export const Route = createFileRoute("/$org/$project/$env/surveys/$surveyId")({
  validateSearch: (s: Record<string, unknown>): { tab?: Tab } => {
    const tab = TABS.find((x) => x === s.tab);
    return tab && tab !== "results" ? { tab } : {};
  },
  head: () => ({ meta: [{ title: `${t("fb.surveys")} · Ket` }] }),
  component: SurveyPage,
});

function SurveyPage() {
  const { project } = Route.useRouteContext();
  if (!can(project, "surveys:read")) return <NoAccess />;
  return <SurveyDetail />;
}

function SurveyDetail() {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const { tab = "results" } = Route.useSearch();
  const navigate = useNavigate({ from: Route.fullPath });
  const q = useOpQuery<Survey>("surveys.get", { project_id: project.id, id: params.surveyId });
  const crumbs = (last: string) => [
    { label: t("fb.surveys"), href: `/${params.org}/${params.project}/${params.env}/surveys` },
    { label: last },
  ];
  if (q.isPending) return <PageSkeleton />;
  if (q.isError)
    return (
      <Page>
        <PageHeader breadcrumb={crumbs(params.surveyId)} title={t("fb.surveys")} />
        <QueryError
          className=""
          error={q.error}
          retry={
            q.error instanceof ApiError && q.error.status === 404 ? undefined : () => q.refetch()
          }
        />
      </Page>
    );
  const s = q.data;
  const here = s.states?.find((x) => x.env_id === env.id);
  return (
    <Page width="reading">
      <PageHeader
        breadcrumb={crumbs(s.name)}
        title={s.name}
        description={s.description || undefined}
        meta={
          <>
            <StatusBadge
              tone={
                here?.status === "active"
                  ? "success"
                  : here?.status === "paused"
                    ? "warning"
                    : "neutral"
              }
              label={t(`fb.sstatus_${here?.status ?? "draft"}` as MessageKey)}
            />
            <span className="text-mono">{s.key}</span>
            {s.archived && <StatusBadge tone="neutral" label={t("fb.archived")} />}
          </>
        }
        actions={can(project, "surveys:write") && <SurveyActions s={s} />}
      />
      <AgentChangeLine type="surveys" id={s.id} />
      <Tabs
        value={tab}
        className="gap-6"
        onValueChange={(v) => void navigate({ search: v === "results" ? {} : { tab: v as Tab } })}
      >
        <TabsList>
          <TabsTab value="results">{t("fb.results")}</TabsTab>
          <TabsTab value="questions">{t("fb.questions")}</TabsTab>
          <TabsTab value="targeting">{t("fb.targeting")}</TabsTab>
        </TabsList>
        <TabsPanel value="results">
          <Results s={s} />
        </TabsPanel>
        <TabsPanel value="questions">
          {/* keyed on the questions, not updated_at: archive/restore must not discard unsaved edits */}
          <Builder key={JSON.stringify(s.questions)} s={s} />
        </TabsPanel>
        <TabsPanel value="targeting">
          <Targeting s={s} />
        </TabsPanel>
      </Tabs>
    </Page>
  );
}

function SurveyActions({ s }: { s: Survey }) {
  const { project } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const [confirm, setConfirm] = useState(false);
  const archive = useOpMutation<Survey>("surveys.update", {
    onSuccess: (r) => toast.success(r.archived ? t("fb.survey_archived") : t("fb.survey_restored")),
    onError: (e) => toast.error(e),
  });
  const del = useOpMutation<Survey>("surveys.delete", {
    onSuccess: () => {
      toast.success(t("fb.survey_deleted"));
      void navigate({ to: "/$org/$project/$env/surveys", params });
    },
    onError: (e) => toast.error(e),
  });
  return (
    <div className="flex gap-2">
      <Button
        variant="outline"
        loading={archive.isPending}
        onClick={() => archive.mutate({ project_id: project.id, id: s.id, archived: !s.archived })}
      >
        {s.archived ? t("fb.restore") : t("fb.archive")}
      </Button>
      <Menu>
        <MenuTrigger
          render={
            <Button
              size="icon"
              variant="ghost"
              aria-label={t("cohort.more")}
              title={t("cohort.more")}
            />
          }
        >
          <Ellipsis aria-hidden />
        </MenuTrigger>
        <MenuPopup align="end">
          <MenuItem variant="destructive" onClick={() => setConfirm(true)}>
            <Trash2 aria-hidden />
            {t("fb.delete")}
          </MenuItem>
        </MenuPopup>
      </Menu>
      <Confirm
        open={confirm}
        onOpenChange={setConfirm}
        title={t("fb.delete_survey_title", { name: s.name })}
        description={t("fb.delete_survey_body")}
        action={t("fb.delete")}
        loading={del.isPending}
        onConfirm={() => del.mutate({ project_id: project.id, id: s.id })}
      />
    </div>
  );
}

// --- results ----------------------------------------------------------------------------------------------------

function Results({ s }: { s: Survey }) {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const q = useOpQuery<SurveyResults>(
    "surveys.results",
    { env_id: env.id, survey_id: s.id },
    { staleTime: 0 },
  );
  const settings = useFeedbackSettings(project.id, env.id);
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  if (q.isPending) return <KpiStripSkeleton count={3} />;
  const r = q.data;
  const byId = new Map(s.questions.map((x) => [x.id, x]));
  const nps = r.questions.find((x) => x.type === "nps");
  const csat = r.questions.find((x) => x.type === "csat");
  return (
    <div className="flex flex-col gap-8">
      <KpiStrip label={t("fb.results")}>
        <KpiCard
          label={t("fb.responses_in", { env: env.name })}
          value={r.responses}
          footer={
            can(project, "feedback:read") &&
            r.responses > 0 && (
              <Link
                to="/$org/$project/$env/feedback"
                params={params}
                search={{ survey_id: s.id }}
                className="text-meta text-brand-text underline-offset-2 hover:underline"
              >
                {t("fb.view_responses")}
              </Link>
            )
          }
        />
        {nps && <KpiCard label={t("fb.nps")} value={nps.nps ?? null} format={(n) => num(n)} />}
        {csat && (
          <KpiCard label={t("fb.csat")} value={csat.csat ?? null} format={(n) => `${num(n)} %`} />
        )}
        {r.sentiment.average_score != null && (
          <KpiCard
            label={t("fb.average_score")}
            value={r.sentiment.average_score}
            format={(n) => num(n, 2)}
          />
        )}
      </KpiStrip>
      {r.responses === 0 ? (
        <EmptyState variant="first-run" title={t("fb.no_responses")} />
      ) : (
        <>
          {r.questions.map((qr) => (
            <QuestionCard key={qr.id} q={byId.get(qr.id)} r={qr} />
          ))}
          <SentimentCard
            r={r}
            options={[
              ...s.questions.flatMap((x) => x.sentiment_options ?? []),
              ...(settings.data?.effective.sentiment_options ?? []),
            ]}
          />
        </>
      )}
    </div>
  );
}

function Stat({ label, value }: { label: string; value: string }) {
  return (
    <div className="flex flex-col gap-0.5">
      <span className="text-meta text-muted-foreground">{label}</span>
      <span className="text-title tabular-nums">{value}</span>
    </div>
  );
}

const num = (n: number | null | undefined, digits = 1) =>
  n == null ? "—" : formatNumber(Number(n.toFixed(digits)));

function QuestionCard({ q, r }: { q: Question | undefined; r: QuestionResult }) {
  const rows = distributionRows(q, r);
  const title = q?.prompt ?? r.id;
  return (
    <Section
      title={title}
      description={`${t(`fb.qtype_${r.type}` as MessageKey)} · ${t("fb.answered", { n: formatNumber(r.answered) })}`}
    >
      <Panel className="flex flex-col gap-4 p-4">
        <div className="flex flex-wrap gap-8 empty:hidden">
          {r.type === "nps" && (
            <>
              <Stat label={t("fb.nps")} value={num(r.nps)} />
              <Stat label={t("fb.promoters")} value={formatNumber(r.promoters ?? 0)} />
              <Stat label={t("fb.passives")} value={formatNumber(r.passives ?? 0)} />
              <Stat label={t("fb.detractors")} value={formatNumber(r.detractors ?? 0)} />
            </>
          )}
          {r.type === "csat" && <Stat label={t("fb.csat")} value={`${num(r.csat)} %`} />}
          {r.average !== undefined && <Stat label={t("fb.average")} value={num(r.average, 2)} />}
        </div>
        {r.type === "open_text" && (
          <p className="text-muted-foreground text-sm">{t("fb.open_text_hint")}</p>
        )}
        {r.type === "nps" && r.answered > 0 && <NpsBar r={r} />}
        {rows.length > 0 && r.type !== "open_text" && (
          <ChartFrame
            label={t("fb.distribution_of", { title })}
            summary={rows.map(([k, n]) => `${k}: ${n}`).join(", ")}
            table={() => (
              <DataTable
                caption={t("fb.distribution_of", { title })}
                columns={[t("fb.answer"), t("fb.count")]}
                rows={rows}
              />
            )}
          >
            {(describedBy) => (
              <Bars
                label={t("fb.distribution_of", { title })}
                describedBy={describedBy}
                categories={rows.map(([k]) => k)}
                series={[{ label: t("fb.count"), values: rows.map(([, n]) => n) }]}
                height={140}
              />
            )}
          </ChartFrame>
        )}
      </Panel>
    </Section>
  );
}

/** Detractors / passives / promoters as one stacked bar, with the counts in text. */
function NpsBar({ r }: { r: QuestionResult }) {
  const parts = [
    { key: "detractors", n: r.detractors ?? 0, cls: "bg-destructive" },
    { key: "passives", n: r.passives ?? 0, cls: "bg-gray-600" },
    { key: "promoters", n: r.promoters ?? 0, cls: "bg-success" },
  ];
  const total = parts.reduce((a, p) => a + p.n, 0) || 1;
  return (
    <div className="flex h-2 w-full gap-0.5 overflow-hidden rounded-full" aria-hidden>
      {parts.map((p) => (
        <div key={p.key} className={p.cls} style={{ width: `${(p.n * 100) / total}%` }} />
      ))}
    </div>
  );
}

function SentimentCard({ r, options }: { r: SurveyResults; options: SentimentOption[] }) {
  const counts = Object.entries(r.sentiment.counts);
  if (counts.length === 0 && r.sentiment.average_score == null) return null;
  const label = (v: string) => options.find((o) => o.value === v)?.label;
  return (
    <Section title={t("fb.sentiment")} description={t("fb.sentiment_results_help")}>
      <Panel className="flex flex-col gap-3 p-4">
        <Stat label={t("fb.average_score")} value={num(r.sentiment.average_score, 2)} />
        <Table aria-label={t("fb.sentiment_counts")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("fb.opt_value")}</TableHead>
              <TableHead className="text-end">{t("fb.count")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {counts.map(([v, n]) => (
              <TableRow key={v}>
                <TableCell>
                  {label(v) ?? (
                    // removed options still appear, greyed (06 §3.6)
                    <span className="text-muted-foreground">
                      {t("fb.removed_value", { value: v })}
                    </span>
                  )}
                </TableCell>
                <TableCell className="text-end tabular-nums">{formatNumber(n)}</TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      </Panel>
    </Section>
  );
}

// --- builder ----------------------------------------------------------------------------------------------------

const PROBLEMS: Record<string, MessageKey> = {
  count: "fb.q_err_count",
  id: "fb.q_err_id",
  prompt: "fb.q_err_prompt",
  choices: "fb.q_err_choices",
  sentiment: "fb.q_err_sentiment",
};

function Builder({ s }: { s: Survey }) {
  const { project, env } = Route.useRouteContext();
  const settings = useFeedbackSettings(project.id, env.id);
  const writable = can(project, "surveys:write");
  const [name, setName] = useState(s.name);
  const [description, setDescription] = useState(s.description ?? "");
  const [questions, setQuestions] = useState<Question[]>(s.questions);
  const [addType, setAddType] = useState<QuestionType>("open_text");
  const [shown, setShown] = useState(false);
  const save = useOpMutation<Survey>("surveys.update", {
    onSuccess: () => toast.success(t("fb.saved")),
    onError: (e) => toast.error(e),
  });
  const problem = questionsProblem(questions);
  const set = (i: number, q: Question) => setQuestions((qs) => qs.map((x, j) => (j === i ? q : x)));
  const move = (i: number, by: number) =>
    setQuestions((qs) => {
      const next = [...qs];
      const [q] = next.splice(i, 1);
      next.splice(i + by, 0, q);
      return next;
    });

  function submit(e: FormEvent) {
    e.preventDefault();
    setShown(true);
    if (problem || !name.trim()) return;
    save.mutate({
      project_id: project.id,
      id: s.id,
      name: name.trim(),
      description: description.trim() || null,
      questions: questions.map(cleanQuestion),
    });
  }

  const defaults = settings.data?.effective.sentiment_options ?? BUILTIN_OPTIONS;
  return (
    <form className="flex flex-col gap-4" onSubmit={submit} aria-label={t("fb.builder")}>
      <fieldset className="flex flex-col gap-4" disabled={!writable}>
        <Panel className="flex flex-col gap-4 p-4">
          <Field>
            <FieldLabel>{t("fb.survey_name")}</FieldLabel>
            <Input
              value={name}
              required
              maxLength={200}
              onChange={(e) => setName(e.target.value)}
            />
          </Field>
          <OptionalFields>
            <OptionalField label={t("fb.survey_description")} set={!!s.description}>
              <Field>
                <FieldLabel>{t("fb.survey_description")}</FieldLabel>
                <Textarea
                  value={description}
                  rows={2}
                  maxLength={2000}
                  onChange={(e) => setDescription(e.target.value)}
                />
              </Field>
            </OptionalField>
          </OptionalFields>
        </Panel>
        {questions.map((q, i) => (
          <QuestionEditor
            // biome-ignore lint/suspicious/noArrayIndexKey: positional rows; an id edit must keep focus
            key={i}
            q={q}
            n={i + 1}
            total={questions.length}
            defaults={defaults}
            error={shown && problem?.index === i ? t(PROBLEMS[problem.problem]) : undefined}
            onChange={(next) => set(i, next)}
            onMove={(by) => move(i, by)}
            onRemove={() => setQuestions((qs) => qs.filter((_, j) => j !== i))}
          />
        ))}
      </fieldset>
      {shown && problem?.index === -1 && (
        <p role="alert" className="text-destructive-foreground text-sm">
          {t(PROBLEMS.count)}
        </p>
      )}
      {writable && (
        <div className="flex flex-wrap items-end gap-2">
          <Choice
            label={t("fb.new_question_type")}
            value={addType}
            options={QUESTION_TYPES.map((x) => ({
              value: x,
              label: t(`fb.qtype_${x}` as MessageKey),
            }))}
            onChange={(v) => setAddType(v as QuestionType)}
          />
          <Button
            type="button"
            variant="outline"
            disabled={questions.length >= 20}
            onClick={() => setQuestions((qs) => [...qs, newQuestion(addType, nextQuestionId(qs))])}
          >
            <Plus aria-hidden />
            {t("fb.add_question")}
          </Button>
          <div className="flex-1" />
          <Button type="submit" loading={save.isPending}>
            {t("fb.save_survey")}
          </Button>
        </div>
      )}
    </form>
  );
}

function QuestionEditor({
  q,
  n,
  total,
  defaults,
  error,
  onChange,
  onMove,
  onRemove,
}: {
  q: Question;
  n: number;
  total: number;
  defaults: SentimentOption[];
  error?: string;
  onChange: (q: Question) => void;
  onMove: (by: number) => void;
  onRemove: () => void;
}) {
  const set = (patch: Partial<Question>) => onChange({ ...q, ...patch });
  const scored = scaleOf(q) !== null;
  const choice = q.type === "single_choice" || q.type === "multi_choice";
  const overridable = q.type === "rating" || q.type === "csat";
  return (
    <section aria-label={t("fb.question_n", { n })}>
      <Panel>
        <div className="flex flex-wrap items-center gap-1 border-b px-4 py-2">
          <h3 className="flex-1 font-semibold text-body">{t("fb.question_n", { n })}</h3>
          <Button
            type="button"
            size="icon-sm"
            variant="ghost"
            aria-label={t("fb.q_up", { n })}
            disabled={n === 1}
            onClick={() => onMove(-1)}
          >
            <ArrowUp aria-hidden />
          </Button>
          <Button
            type="button"
            size="icon-sm"
            variant="ghost"
            aria-label={t("fb.q_down", { n })}
            disabled={n === total}
            onClick={() => onMove(1)}
          >
            <ArrowDown aria-hidden />
          </Button>
          <Button
            type="button"
            size="icon-sm"
            variant="ghost"
            aria-label={t("fb.q_remove", { n })}
            disabled={total <= 1}
            onClick={onRemove}
          >
            <Trash2 aria-hidden />
          </Button>
        </div>
        <div className="flex flex-col gap-4 p-4">
          <div className="grid gap-3 sm:grid-cols-[1fr_12rem]">
            <Field>
              <FieldLabel>{t("fb.q_prompt")}</FieldLabel>
              <Input
                value={q.prompt}
                maxLength={500}
                onChange={(e) => set({ prompt: e.target.value })}
              />
            </Field>
            <Field>
              <FieldLabel>{t("fb.question_type")}</FieldLabel>
              <Choice
                className="w-full"
                label={t("fb.question_type")}
                value={q.type}
                options={QUESTION_TYPES.map((x) => ({
                  value: x,
                  label: t(`fb.qtype_${x}` as MessageKey),
                }))}
                onChange={(v) => {
                  const type = v as QuestionType;
                  const fresh = newQuestion(type, q.id);
                  onChange({
                    ...fresh,
                    ...q,
                    type,
                    choices: q.choices ?? fresh.choices,
                    scale: q.scale ?? fresh.scale,
                  });
                }}
              />
            </Field>
          </div>
          <div className="flex items-center gap-2 text-sm">
            <Switch
              aria-label={t("fb.q_required_n", { n })}
              checked={!!q.required}
              onCheckedChange={(c) => set({ required: c })}
            />
            <span aria-hidden>{t("fb.q_required")}</span>
          </div>
          {q.type === "rating" && (
            <Field className="w-32">
              <FieldLabel>{t("fb.q_scale")}</FieldLabel>
              <Input
                type="number"
                min={2}
                max={10}
                value={String(q.scale ?? 5)}
                onChange={(e) =>
                  set({ scale: Math.min(10, Math.max(2, Math.round(Number(e.target.value) || 5))) })
                }
              />
            </Field>
          )}
          {choice && <ChoicesEditor q={q} n={n} onChange={(choices) => set({ choices })} />}
          <OptionalFields>
            <OptionalField label={t("fb.q_id")} set={!!error}>
              <Field>
                <FieldLabel>{t("fb.q_id")}</FieldLabel>
                <Input
                  value={q.id}
                  className="font-mono"
                  maxLength={32}
                  onChange={(e) => set({ id: e.target.value })}
                />
              </Field>
            </OptionalField>
            {scored && (
              <OptionalField label={t("fb.q_low_label")} set={!!q.low_label}>
                <Field>
                  <FieldLabel>{t("fb.q_low_label")}</FieldLabel>
                  <Input
                    value={q.low_label ?? ""}
                    maxLength={60}
                    onChange={(e) => set({ low_label: e.target.value })}
                  />
                </Field>
              </OptionalField>
            )}
            {scored && (
              <OptionalField label={t("fb.q_high_label")} set={!!q.high_label}>
                <Field>
                  <FieldLabel>{t("fb.q_high_label")}</FieldLabel>
                  <Input
                    value={q.high_label ?? ""}
                    maxLength={60}
                    onChange={(e) => set({ high_label: e.target.value })}
                  />
                </Field>
              </OptionalField>
            )}
            {overridable && (
              <OptionalField
                label={t("fb.q_override")}
                set={!!q.sentiment_options}
                onOpen={() => set({ sentiment_options: defaults.map((o) => ({ ...o })) })}
              >
                <div className="flex flex-col gap-3 rounded-lg border p-3">
                  <div className="flex items-center gap-2 text-sm">
                    <Switch
                      aria-label={t("fb.q_override_n", { n })}
                      checked={!!q.sentiment_options}
                      onCheckedChange={(c) =>
                        set({ sentiment_options: c ? defaults.map((o) => ({ ...o })) : undefined })
                      }
                    />
                    <span aria-hidden>{t("fb.q_override")}</span>
                  </div>
                  <p className="text-muted-foreground text-xs">{t("fb.q_override_help")}</p>
                  {q.sentiment_options && (
                    <OptionsEditor
                      label={t("fb.q_options_n", { n })}
                      value={q.sentiment_options}
                      onChange={(sentiment_options) => set({ sentiment_options })}
                    />
                  )}
                </div>
              </OptionalField>
            )}
          </OptionalFields>
          {error && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {error}
            </p>
          )}
        </div>
      </Panel>
    </section>
  );
}

function ChoicesEditor({
  q,
  n,
  onChange,
}: {
  q: Question;
  n: number;
  onChange: (c: { value: string; label: string }[]) => void;
}) {
  const cs = q.choices ?? [];
  const set = (i: number, patch: Partial<{ value: string; label: string }>) =>
    onChange(cs.map((c, j) => (j === i ? { ...c, ...patch } : c)));
  return (
    <fieldset className="flex flex-col gap-2" aria-label={t("fb.q_choices_n", { n })}>
      <legend className="mb-1 font-medium text-sm">{t("fb.q_choices")}</legend>
      {cs.map((c, i) => (
        // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
        <div key={i} className="grid grid-cols-[8rem_1fr_auto] gap-2">
          <Input
            aria-label={t("fb.choice_value_n", { n: i + 1 })}
            className="font-mono"
            value={c.value}
            maxLength={32}
            onChange={(e) => set(i, { value: e.target.value })}
          />
          <Input
            aria-label={t("fb.choice_label_n", { n: i + 1 })}
            value={c.label}
            maxLength={100}
            onChange={(e) => set(i, { label: e.target.value })}
          />
          <Button
            type="button"
            size="icon-sm"
            variant="ghost"
            aria-label={t("fb.choice_remove_n", { n: i + 1 })}
            disabled={cs.length <= 2}
            onClick={() => onChange(cs.filter((_, j) => j !== i))}
          >
            <Trash2 aria-hidden />
          </Button>
        </div>
      ))}
      <div>
        <Button
          type="button"
          size="sm"
          variant="outline"
          disabled={cs.length >= 20}
          onClick={() => {
            const used = new Set(cs.map((c) => c.value));
            let k = cs.length + 1;
            while (used.has(`choice_${k}`)) k++;
            onChange([...cs, { value: `choice_${k}`, label: "" }]);
          }}
        >
          <Plus aria-hidden />
          {t("fb.add_choice")}
        </Button>
      </div>
    </fieldset>
  );
}

// --- targeting --------------------------------------------------------------------------------------------------

const SURVEY_STATUSES: SurveyStatus[] = ["draft", "active", "paused", "completed"];

// datetime-local wants local wall time without zone
const toLocalInput = (s?: string | null) => {
  if (!s) return "";
  const d = new Date(s);
  return new Date(d.getTime() - d.getTimezoneOffset() * 60_000).toISOString().slice(0, 16);
};
const fromLocalInput = (s: string) => (s ? new Date(s).toISOString() : null);

function Targeting({ s }: { s: Survey }) {
  const { project, env } = Route.useRouteContext();
  const states = s.states ?? [];
  const mine = states.find((x) => x.env_id === env.id);
  const names = new Map(project.environments.map((e) => [e.id, e.name]));
  return (
    <div className="flex flex-col gap-4">
      <TargetingForm key={mine?.updated_at ?? "none"} s={s} state={mine} />
      {states.length > 0 && (
        <Section title={t("fb.all_envs")}>
          <Panel className="overflow-hidden">
            <Table aria-label={t("fb.all_envs")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("fb.environment")}</TableHead>
                  <TableHead>{t("fb.status")}</TableHead>
                  <TableHead>{t("fb.when")}</TableHead>
                  <TableHead className="text-end">{t("fb.percentage")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {states.map((x) => (
                  <TableRow key={x.env_id}>
                    <TableCell>{names.get(x.env_id) ?? x.env_id}</TableCell>
                    <TableCell>
                      <StatusBadge
                        tone={
                          x.status === "active"
                            ? "success"
                            : x.status === "paused"
                              ? "warning"
                              : "neutral"
                        }
                        label={t(`fb.sstatus_${x.status}` as MessageKey)}
                      />
                    </TableCell>
                    <TableCell className="max-w-xs truncate font-mono text-xs">
                      {x.targeting?.when || t("fb.everyone")}
                    </TableCell>
                    <TableCell className="text-end tabular-nums">
                      {x.targeting?.percentage ?? 100} %
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </Panel>
        </Section>
      )}
    </div>
  );
}

function TargetingForm({ s, state }: { s: Survey; state: SurveyState | undefined }) {
  const { project, env } = Route.useRouteContext();
  const writable = can(project, "surveys:write");
  const [status, setStatus] = useState<SurveyStatus>(state?.status ?? "draft");
  const [when, setWhen] = useState(state?.targeting?.when ?? "");
  const [pct, setPct] = useState(String(state?.targeting?.percentage ?? 100));
  const [starts, setStarts] = useState(toLocalInput(state?.starts_at));
  const [ends, setEnds] = useState(toLocalInput(state?.ends_at));
  const [valid, setValid] = useState(true);
  const save = useOpMutation<SurveyState>("surveys.set_state", {
    onSuccess: () => toast.success(t("fb.saved")),
    onError: (e) => toast.error(e),
  });
  const percentage = Number(pct);
  const pctOk =
    pct.trim() !== "" && Number.isFinite(percentage) && percentage >= 0 && percentage <= 100;
  const windowOk = !starts || !ends || new Date(starts) < new Date(ends);

  function send() {
    const w = when.trim();
    save.mutate({
      env_id: env.id,
      survey_id: s.id,
      status,
      targeting: w === "" && percentage === 100 ? null : { when: w || null, percentage },
      starts_at: fromLocalInput(starts),
      ends_at: fromLocalInput(ends),
    });
  }

  // activating in production asks first; Enter in the form does not skip that
  const confirmFirst =
    status === "active" && state?.status !== "active" && env.kind === "production";
  const blocked = !valid || !pctOk || !windowOk;
  const saveButton = confirmFirst ? (
    <ConfirmButton
      variant="default"
      label={t("fb.save_targeting")}
      title={t("fb.activate_title", { name: s.name, env: env.name })}
      description={t("fb.activate_body")}
      confirmLabel={t("fb.activate")}
      pending={save.isPending}
      disabled={blocked}
      onConfirm={send}
    />
  ) : (
    <Button loading={save.isPending} disabled={blocked} onClick={send}>
      {t("fb.save_targeting")}
    </Button>
  );

  return (
    <Section title={t("fb.targeting_in", { env: env.name })} description={t("fb.targeting_help")}>
      <Panel className="max-w-[640px] p-4">
        <form
          className="flex flex-col gap-4"
          aria-label={t("fb.targeting")}
          onSubmit={(e) => {
            e.preventDefault();
            if (!confirmFirst && !blocked) send();
          }}
        >
          <fieldset className="flex flex-col gap-4" disabled={!writable}>
            <Field className="w-48">
              <FieldLabel>{t("fb.status")}</FieldLabel>
              <Choice
                className="w-full"
                label={t("fb.status")}
                value={status}
                options={SURVEY_STATUSES.map((x) => ({
                  value: x,
                  label: t(`fb.sstatus_${x}` as MessageKey),
                }))}
                onChange={(v) => setStatus(v as SurveyStatus)}
              />
            </Field>
            <Field>
              <FieldLabel>{t("fb.when")}</FieldLabel>
              <KexInput
                projectId={project.id}
                label={t("fb.when")}
                value={when}
                onChange={setWhen}
                onValidity={setValid}
              />
              <FieldDescription>{t("fb.when_help")}</FieldDescription>
            </Field>
            <Field className="w-40">
              <FieldLabel>{t("fb.percentage")}</FieldLabel>
              <Input
                type="number"
                min={0}
                max={100}
                step="any"
                value={pct}
                aria-invalid={!pctOk || undefined}
                onChange={(e) => setPct(e.target.value)}
              />
            </Field>
            <div className="flex flex-wrap gap-3">
              <Field className="w-56">
                <FieldLabel>{t("fb.starts_at")}</FieldLabel>
                <Input
                  type="datetime-local"
                  value={starts}
                  onChange={(e) => setStarts(e.target.value)}
                />
              </Field>
              <Field className="w-56">
                <FieldLabel>{t("fb.ends_at")}</FieldLabel>
                <Input
                  type="datetime-local"
                  value={ends}
                  onChange={(e) => setEnds(e.target.value)}
                />
              </Field>
            </div>
            {!windowOk && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {t("fb.window_error")}
              </p>
            )}
            {state?.updated_at && (
              <p className="text-muted-foreground text-xs">
                {t("fb.state_updated", { at: formatDateTime(state.updated_at) })}
              </p>
            )}
          </fieldset>
        </form>
        {writable && <div className="mt-4">{saveButton}</div>}
      </Panel>
    </Section>
  );
}
