// One survey (08 §2.5 `/surveys/$surveyId`, 06 §3.5): results in this environment (`surveys.results`: NPS, CSAT,
// averages, distributions, stored sentiment; test responses only when shown), the question editor with its live
// preview (`components/feedback/survey-editor.tsx`, owner item 3h), and targeting per environment
// (`surveys.set_state`: status, KEX condition, percentage, window); "Take test survey" runs the real renderer
// against this environment (`surveys.submit_test`); archive and delete. Source (14 §12): the form platform the
// survey imports from (`components/feedback/survey-source.tsx`).

import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Play, Trash2, Unlink } from "lucide-react";
import { useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { Bars } from "@/components/charts/bars";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { Choice, Confirm } from "@/components/data/parts";
import { useFeedbackSettings } from "@/components/feedback/parts";
import { SurveyEditor } from "@/components/feedback/survey-editor";
import { TestSurveyDialog } from "@/components/feedback/survey-run";
import { SurveySource } from "@/components/feedback/survey-source";
import { KexInput } from "@/components/flags/kex-input";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { type Crumb, Page, PageHeader, Panel, Section } from "@/components/page";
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
import { ApiError, useOpMutation, useOpQuery } from "@/lib/api";
import {
  BUILTIN_OPTIONS,
  distributionRows,
  type Question,
  type QuestionResult,
  type SentimentOption,
  type Survey,
  type SurveyResults,
  type SurveyState,
  type SurveyStatus,
} from "@/lib/feedback";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can, envSwitch } from "@/lib/session";
import { toast } from "@/lib/toast";

const TABS = ["results", "questions", "targeting", "source"] as const;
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
  const { org, project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const { tab = "results" } = Route.useSearch();
  const navigate = useNavigate({ from: Route.fullPath });
  const q = useOpQuery<Survey>("surveys.get", { project_id: project.id, id: params.surveyId });
  // unsaved question edits: "Take test survey" runs the saved survey and says so
  const [dirty, setDirty] = useState(false);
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
  return (
    <Page>
      <SurveyHeader s={s} dirty={dirty} breadcrumb={crumbs(s.name)} />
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
          <TabsTab value="source">{t("sf.tab")}</TabsTab>
        </TabsList>
        <TabsPanel value="results">
          <Results s={s} />
        </TabsPanel>
        <TabsPanel value="questions">
          {/* keyed on the questions, not updated_at: archive/restore must not discard unsaved edits */}
          <Builder key={JSON.stringify(s.questions)} s={s} onDirty={setDirty} />
        </TabsPanel>
        <TabsPanel value="targeting">
          <Targeting s={s} />
        </TabsPanel>
        <TabsPanel value="source">
          <SurveySource
            s={s}
            place={{
              orgId: org.id,
              projectId: project.id,
              envId: env.id,
              params: { org: params.org, project: params.project, env: params.env },
              writable: can(project, "surveys:write"),
              integrations: can(project, "integrations:read"),
            }}
          />
        </TabsPanel>
      </Tabs>
    </Page>
  );
}

function SurveyHeader({
  s,
  dirty,
  breadcrumb,
}: {
  s: Survey;
  dirty: boolean;
  breadcrumb: Crumb[];
}) {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const [confirm, setConfirm] = useState(false);
  const [unlinking, setUnlinking] = useState(false);
  const unlink = useOpMutation<Survey>("surveys.unlink_form", {
    onSuccess: () => {
      toast.success(t("sf.unlinked"));
      setUnlinking(false);
    },
    onError: (e) => toast.error(e),
  });
  const archive = useOpMutation<Survey>("surveys.update", {
    onSuccess: (r) => toast.success(r.archived ? t("fb.survey_archived") : t("fb.survey_restored")),
    onError: (e) => toast.error(e),
  });
  const [testing, setTesting] = useState(false);
  const settings = useFeedbackSettings(project.id, env.id);
  const del = useOpMutation<Survey>("surveys.delete", {
    onSuccess: () => {
      toast.success(t("fb.survey_deleted"));
      void navigate({ to: "/$org/$project/$env/surveys", params });
    },
    onError: (e) => toast.error(e),
  });
  const here = s.states?.find((x) => x.env_id === env.id);
  const write = can(project, "surveys:write");
  return (
    <>
      <PageHeader
        breadcrumb={breadcrumb}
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
        actions={
          write && (
            <>
              <Button variant="outline" onClick={() => setTesting(true)}>
                <Play aria-hidden />
                {t("fb.take_test")}
              </Button>
              <Button
                variant="outline"
                loading={archive.isPending}
                onClick={() =>
                  archive.mutate({ project_id: project.id, id: s.id, archived: !s.archived })
                }
              >
                {s.archived ? t("fb.restore") : t("fb.archive")}
              </Button>
            </>
          )
        }
        overflow={
          write
            ? [
                s.external && {
                  id: "unlink",
                  label: t("sf.unlink"),
                  icon: <Unlink aria-hidden />,
                  onSelect: () => setUnlinking(true),
                },
                {
                  id: "delete",
                  label: t("fb.delete"),
                  icon: <Trash2 aria-hidden />,
                  destructive: true,
                  confirm: "dialog",
                  onSelect: () => setConfirm(true),
                },
              ]
            : undefined
        }
      />
      <TestSurveyDialog
        s={s}
        envId={env.id}
        look={settings.data?.effective.look}
        open={testing}
        unsaved={dirty}
        onOpenChange={setTesting}
      />
      <Confirm
        open={confirm}
        onOpenChange={setConfirm}
        title={t("fb.delete_survey_title", { name: s.name })}
        description={t("fb.delete_survey_body")}
        action={t("fb.delete")}
        loading={del.isPending}
        onConfirm={() => del.mutate({ project_id: project.id, id: s.id })}
      />
      <Confirm
        open={unlinking}
        onOpenChange={setUnlinking}
        title={t("sf.unlink_title", { name: s.name })}
        description={t("sf.unlink_body")}
        action={t("sf.unlink")}
        loading={unlink.isPending}
        onConfirm={() => unlink.mutate({ project_id: project.id, id: s.id })}
      />
    </>
  );
}

// --- results ----------------------------------------------------------------------------------------------------

function Results({ s }: { s: Survey }) {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const [withTest, setWithTest] = useState(false);
  const q = useOpQuery<SurveyResults>(
    "surveys.results",
    { env_id: env.id, survey_id: s.id, ...(withTest ? { include_test: true } : {}) },
    { staleTime: 0, placeholderData: (prev) => prev },
  );
  const settings = useFeedbackSettings(project.id, env.id);
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  if (q.isPending) return <KpiStripSkeleton count={3} />;
  const r = q.data;
  const byId = new Map(s.questions.map((x) => [x.id, x]));
  const nps = r.questions.find((x) => x.type === "nps");
  const csat = r.questions.find((x) => x.type === "csat");
  const tests = r.test_responses ?? 0;
  return (
    <div className="flex flex-col gap-8">
      <KpiStrip label={t("fb.results")}>
        <KpiCard
          label={t("fb.responses_in", { env: env.name })}
          value={r.responses}
          footer={
            <div className="flex flex-wrap items-center gap-x-3 gap-y-1 empty:hidden">
              {can(project, "feedback:read") && r.responses > 0 && (
                <Link
                  to="/$org/$project/$env/feedback"
                  params={params}
                  search={withTest ? { survey_id: s.id, include_test: "yes" } : { survey_id: s.id }}
                  className="text-meta text-brand-text underline-offset-2 hover:underline"
                >
                  {t("fb.view_responses")}
                </Link>
              )}
              {(tests > 0 || withTest) && (
                <div className="flex items-center gap-2 text-meta text-muted-foreground">
                  <Switch
                    aria-label={t("fb.show_test", { n: formatNumber(tests) })}
                    checked={withTest}
                    onCheckedChange={setWithTest}
                  />
                  <span aria-hidden>{t("fb.show_test", { n: formatNumber(tests) })}</span>
                </div>
              )}
            </div>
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
  const rows = distributionRows(q, r, { other: t("fb.choice_other"), none: t("fb.choice_none") });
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

function Builder({ s, onDirty }: { s: Survey; onDirty: (dirty: boolean) => void }) {
  const { project, env } = Route.useRouteContext();
  const settings = useFeedbackSettings(project.id, env.id);
  return (
    <SurveyEditor
      s={s}
      projectId={project.id}
      writable={can(project, "surveys:write")}
      defaults={settings.data?.effective.sentiment_options ?? BUILTIN_OPTIONS}
      look={settings.data?.effective.look}
      onDirty={onDirty}
    />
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
    status === "active" && state?.status !== "active" && envSwitch(env, "confirm_changes");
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
