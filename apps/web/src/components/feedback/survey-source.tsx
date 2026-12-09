// The Source tab of a survey (14 §10, §12): native until linked to a form of a `survey_source` integration
// (`forms.list`, `forms.preview_mapping`, `surveys.link_form`); linked, it shows the push state, the mapping editor
// (`surveys.update_mapping`), import runs (`surveys.import_runs`, `surveys.import_now`), the per-user link builder
// (`surveys.link`) and unlink (`surveys.unlink_form`).
import type { Schemas } from "@ket/api";
import { Link } from "@tanstack/react-router";
import { ExternalLink, Plug } from "lucide-react";
import { type ReactNode, useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { statText } from "@/components/settings/integrations";
import { Ago, Facts, Section, StatusBadge, useSave } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge as Badge, type Tone } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useApi, useOpQuery } from "@/lib/api";
import { useOpAll, useOpPages } from "@/lib/data";
import type { Survey } from "@/lib/feedback";
import {
  type External,
  isMapped,
  type MappingEntry,
  mappingInput,
  mappingProblems,
  platformName,
  type Respondent,
  respondentProblem,
  slug,
  typesFor,
} from "@/lib/forms";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

type Run = Schemas["IntegrationRun"];

export interface SourcePlace {
  orgId: string;
  projectId: string;
  envId: string;
  /** route params of the survey page (the integrations settings link) */
  params: { org: string; project: string; env: string };
  writable: boolean;
  /** integrations:read: listing forms needs it */
  integrations: boolean;
}

interface Preview {
  form: { id: string; title?: string | null; url?: string | null; hidden?: string[] };
  mapping: MappingEntry[];
  respondent: Respondent;
}

export function SurveySource({ s, place }: { s: Survey; place: SourcePlace }) {
  return s.external ? (
    <Linked key={JSON.stringify(s.external.mapping)} s={s} ext={s.external} place={place} />
  ) : (
    <Unlinked s={s} place={place} />
  );
}

// --- not linked: pick a form --------------------------------------------------------------------------------------

function Unlinked({ s, place }: { s: Survey; place: SourcePlace }) {
  const installs = useOpAll<Schemas["IntegrationsListOutput"]>(
    "integrations.list",
    {
      org_id: place.orgId,
      project_id: place.projectId,
      capability: "survey_source",
      limit: 200,
    },
    { enabled: place.integrations },
  );
  const list = installs.data?.integrations ?? [];
  const [picked, setPicked] = useState("");
  const [formId, setFormId] = useState("");
  const integration = picked || list[0]?.id || "";
  const forms = useOpQuery<{ forms: { id: string; title?: string | null }[] }>(
    "forms.list",
    { project_id: place.projectId, integration },
    { enabled: integration !== "" },
  );
  const preview = useOpQuery<Preview>(
    "forms.preview_mapping",
    { project_id: place.projectId, integration, form_id: formId },
    { enabled: integration !== "" && formId !== "" },
  );

  if (installs.isError)
    return <QueryError error={installs.error} retry={() => installs.refetch()} className="" />;
  if (installs.isPending && place.integrations)
    return <Skeleton className="h-24 w-full max-w-[640px]" />;
  if (list.length === 0)
    return (
      <EmptyState
        variant="first-run"
        icon={<Plug aria-hidden />}
        title={t("sf.no_installs")}
        action={
          place.integrations && (
            <Button
              variant="outline"
              render={<Link to="/$org/$project/$env/settings/integrations" params={place.params} />}
            >
              {t("sf.connect")}
            </Button>
          )
        }
      />
    );

  const kindOf = (id: string) => list.find((i) => i.id === id)?.kind;
  return (
    <div className="flex flex-col gap-6">
      <Section>
        <div className="flex flex-wrap items-end gap-3">
          <Field>
            <FieldLabel>{t("sf.platform")}</FieldLabel>
            <Choice
              className="w-56"
              label={t("sf.platform")}
              value={integration}
              options={list.map((i) => ({
                value: i.id ?? "",
                label:
                  list.filter((x) => x.kind === i.kind).length > 1
                    ? `${platformName(i.kind)} · ${i.name}`
                    : platformName(i.kind),
              }))}
              onChange={(v) => {
                if (v === integration) return;
                setPicked(v);
                setFormId("");
              }}
            />
          </Field>
          <Field>
            <FieldLabel>{t("sf.form")}</FieldLabel>
            {forms.isPending ? (
              <Skeleton className="h-8 w-72" />
            ) : (
              <Choice
                className="w-72"
                label={t("sf.form")}
                value={formId}
                options={[
                  ...(formId ? [] : [{ value: "", label: t("sf.pick_form") }]),
                  ...(forms.data?.forms ?? []).map((f) => ({
                    value: f.id,
                    label: f.title || f.id,
                  })),
                ]}
                // the Select reports "" when the placeholder option leaves the list
                onChange={(v) => v && setFormId(v)}
              />
            )}
          </Field>
        </div>
        {forms.isError && (
          <QueryError error={forms.error} retry={() => forms.refetch()} className="mt-3" />
        )}
        {forms.data && forms.data.forms.length === 0 && (
          <p className="mt-3 text-muted-foreground text-sm">{t("sf.no_forms")}</p>
        )}
      </Section>
      {preview.isError && (
        <QueryError error={preview.error} retry={() => preview.refetch()} className="" />
      )}
      {formId && preview.isPending && <Skeleton className="h-48 w-full" />}
      {preview.data && (
        <LinkDraft
          key={`${integration}/${formId}`}
          s={s}
          place={place}
          integration={integration}
          kind={kindOf(integration)}
          preview={preview.data}
        />
      )}
    </div>
  );
}

function LinkDraft({
  s,
  place,
  integration,
  kind,
  preview,
}: {
  s: Survey;
  place: SourcePlace;
  integration: string;
  kind: string | undefined;
  preview: Preview;
}) {
  const [mapping, setMapping] = useState(preview.mapping);
  const [respondent, setRespondent] = useState(preview.respondent);
  const [prefill, setPrefill] = useState("");
  const [backfill, setBackfill] = useState(true);
  const link = useSave<Survey>("surveys.link_form", undefined, t("sf.linked"));
  const problems = mappingProblems(mapping);
  const blocked =
    !!problems.mapping ||
    Object.keys(problems.entries).length > 0 ||
    !!respondentProblem(respondent);
  return (
    <Section title={t("sf.mapping")} wide>
      <div className="flex flex-col gap-5">
        <MappingEditor value={mapping} onChange={setMapping} writable={place.writable} />
        <SourceOptions
          kind={kind}
          respondent={respondent}
          onRespondent={setRespondent}
          prefill={prefill}
          onPrefill={setPrefill}
          writable={place.writable}
        />
        {place.writable && (
          <div className="flex flex-wrap items-center gap-4">
            <Button
              loading={link.isPending}
              disabled={blocked}
              onClick={() =>
                link.mutate({
                  project_id: place.projectId,
                  id: s.id,
                  integration,
                  form_id: preview.form.id,
                  mapping: mappingInput(mapping),
                  respondent,
                  backfill,
                  ...(prefill.trim() ? { prefill_url: prefill.trim() } : {}),
                })
              }
            >
              {t("sf.link")}
            </Button>
            {/* biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label */}
            <label className="flex items-center gap-2 text-sm">
              <Switch checked={backfill} onCheckedChange={setBackfill} />
              {t("sf.backfill")}
            </label>
            {s.questions.length > 0 && (
              <span className="text-muted-foreground text-xs">{t("sf.replace_questions")}</span>
            )}
          </div>
        )}
      </div>
    </Section>
  );
}

// --- the mapping editor ---------------------------------------------------------------------------------------------

const typeLabel = (type: string) =>
  type === "respondent" || type === "skip"
    ? t(`sf.type_${type}` as MessageKey)
    : t(`fb.qtype_${type}` as MessageKey);

/** One row per platform question: what it imports as and its Ket id; problems show under the row and above. */
export function MappingEditor({
  value,
  onChange,
  writable,
  flagged = {},
}: {
  value: MappingEntry[];
  onChange: (next: MappingEntry[]) => void;
  writable: boolean;
  /** the refs the platform added or changed since the mapping was saved, with their flag */
  flagged?: Record<string, string>;
}) {
  const problems = mappingProblems(value);
  const mapped = value.filter(isMapped).length;
  const set = (ref: string, patch: Partial<MappingEntry>) =>
    onChange(value.map((e) => (e.ref === ref ? { ...e, ...patch } : e)));
  const retype = (e: MappingEntry, type: string) => {
    const taken = new Set(
      value.filter((x) => x.ref !== e.ref && isMapped(x)).map((x) => x.id ?? ""),
    );
    const id = e.id && !taken.has(e.id) ? e.id : slug(e.title, taken);
    set(e.ref, { type, id });
  };
  return (
    <div className="flex flex-col gap-3">
      {problems.mapping && (
        <p role="alert" className="text-destructive-foreground text-sm">
          {problems.mapping}
        </p>
      )}
      <Table aria-label={t("sf.mapping")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("sf.question")}</TableHead>
            <TableHead className="w-48">{t("sf.type")}</TableHead>
            <TableHead className="w-52">{t("sf.id")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {value.map((e) => {
            const problem = problems.entries[e.ref];
            const title = e.title || e.ref;
            return (
              <TableRow key={e.ref} data-flagged={flagged[e.ref] ? "" : undefined}>
                <TableCell className="max-w-0 align-top">
                  <div className="flex min-w-0 flex-col gap-0.5 py-1">
                    <span className="truncate" title={title}>
                      {title}
                    </span>
                    <span className="truncate text-muted-foreground text-xs">
                      {[e.kind, e.low != null && e.high != null ? `${e.low}-${e.high}` : null]
                        .filter(Boolean)
                        .join(" · ")}
                      {flagged[e.ref] && (
                        <span className="ms-1.5 text-warning-foreground">{flagged[e.ref]}</span>
                      )}
                    </span>
                    {problem && (
                      <span role="alert" className="text-destructive-foreground text-xs">
                        {problem}
                      </span>
                    )}
                  </div>
                </TableCell>
                <TableCell className="align-top">
                  <Choice
                    className="w-44"
                    size="sm"
                    label={t("sf.type_of", { title })}
                    value={e.type}
                    options={typesFor(e).map((x) => ({ value: x, label: typeLabel(x) }))}
                    onChange={(v) => writable && retype(e, v)}
                  />
                </TableCell>
                <TableCell className="align-top">
                  {isMapped(e) && (
                    <Input
                      size="sm"
                      className="w-48 font-mono"
                      aria-label={t("sf.id_of", { title })}
                      aria-invalid={!!problem || undefined}
                      readOnly={!writable}
                      value={e.id ?? ""}
                      onChange={(ev) => set(e.ref, { id: ev.target.value })}
                    />
                  )}
                </TableCell>
              </TableRow>
            );
          })}
        </TableBody>
      </Table>
      <p className="text-muted-foreground text-xs tabular-nums">
        {t("sf.mapped_count", { n: formatNumber(mapped), total: formatNumber(value.length) })}
      </p>
    </div>
  );
}

function SourceOptions({
  kind,
  respondent,
  onRespondent,
  prefill,
  onPrefill,
  writable,
  email,
}: {
  kind: string | undefined;
  respondent: Respondent;
  onRespondent: (r: Respondent) => void;
  prefill: string;
  onPrefill: (v: string) => void;
  writable: boolean;
  email?: { value: boolean; onChange: (v: boolean) => void };
}) {
  const problem = respondentProblem(respondent);
  return (
    <div className="flex flex-col gap-4">
      <Field className="max-w-xs">
        <FieldLabel>{t("sf.respondent_param")}</FieldLabel>
        <Input
          className="font-mono"
          readOnly={!writable}
          value={respondent.param}
          aria-invalid={!!problem || undefined}
          onChange={(e) => onRespondent({ ...respondent, param: e.target.value })}
        />
        {problem ? (
          <p role="alert" className="text-destructive-foreground text-xs">
            {problem}
          </p>
        ) : (
          <FieldDescription>{t("sf.respondent_param_help")}</FieldDescription>
        )}
      </Field>
      {kind === "google_forms" && (
        <Field className="max-w-xl">
          <FieldLabel>{t("sf.prefill_url")}</FieldLabel>
          <Input
            readOnly={!writable}
            value={prefill}
            placeholder="https://docs.google.com/forms/d/e/…/viewform?usp=pp_url&entry.123=ket-respondent"
            onChange={(e) => onPrefill(e.target.value)}
          />
          <FieldDescription>{t("sf.prefill_url_help")}</FieldDescription>
        </Field>
      )}
      {email && (
        // biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label
        <label className="flex items-center gap-2 text-sm">
          <Switch checked={email.value} disabled={!writable} onCheckedChange={email.onChange} />
          {t("sf.store_email")}
        </label>
      )}
    </div>
  );
}

// --- linked ---------------------------------------------------------------------------------------------------------

const PUSH_TONE: Record<string, Tone> = { registered: "success", failed: "error" };

function Linked({ s, ext, place }: { s: Survey; ext: External; place: SourcePlace }) {
  const push = ext.push ?? { status: "none" };
  const flagged: Record<string, string> = {
    ...Object.fromEntries((ext.pending ?? []).map((r) => [r, t("sf.flag_new")])),
    ...Object.fromEntries((ext.changed ?? []).map((r) => [r, t("sf.flag_changed")])),
  };
  return (
    <div className="flex flex-col gap-6">
      <Section>
        <Facts
          items={[
            [t("sf.platform"), platformName(ext.kind)],
            [
              t("sf.form"),
              ext.url ? (
                <a
                  key="form"
                  href={ext.url}
                  target="_blank"
                  rel="noreferrer"
                  className="inline-flex items-center gap-1.5 underline-offset-2 hover:underline"
                >
                  {ext.title || ext.form_id}
                  <ExternalLink aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
                </a>
              ) : (
                ext.title || ext.form_id
              ),
            ],
            [
              t("sf.pushes"),
              <span key="push" className="inline-flex flex-wrap items-center gap-2">
                <Badge
                  tone={PUSH_TONE[push.status] ?? "neutral"}
                  label={t(`sf.push_${push.status}` as MessageKey) ?? push.status}
                />
                {push.error && <span className="text-muted-foreground text-xs">{push.error}</span>}
              </span>,
            ],
            ...(push.status === "manual" && push.url
              ? [
                  [t("sf.webhook_url"), <CopyValue key="url" value={push.url} />] as [
                    string,
                    ReactNode,
                  ],
                ]
              : []),
            [t("sf.last_response"), <Ago key="last" at={ext.last_response_at} />],
            ...(ext.last_error
              ? [
                  [
                    t("sf.last_error"),
                    <span key="err" className="text-destructive-foreground">
                      {ext.last_error}
                    </span>,
                  ] as [string, ReactNode],
                ]
              : []),
          ]}
        />
      </Section>
      {Object.keys(flagged).length > 0 && (
        <Alert variant="warning">
          <AlertTitle>{t("sf.form_changed")}</AlertTitle>
          <AlertDescription>
            {[
              ext.pending?.length ? t("sf.form_new_body") : null,
              ext.changed?.length ? t("sf.form_changed_body") : null,
            ]
              .filter(Boolean)
              .join(" ")}
          </AlertDescription>
        </Alert>
      )}
      <MappingSection s={s} ext={ext} place={place} flagged={flagged} />
      <Imports s={s} place={place} />
      <LinkBuilder s={s} place={place} />
    </div>
  );
}

function MappingSection({
  s,
  ext,
  place,
  flagged,
}: {
  s: Survey;
  ext: External;
  place: SourcePlace;
  flagged: Record<string, string>;
}) {
  const [mapping, setMapping] = useState(ext.mapping);
  const [respondent, setRespondent] = useState(ext.respondent);
  const [prefill, setPrefill] = useState(ext.prefill_url ?? "");
  const [email, setEmail] = useState(!!ext.store_respondent_email);
  const save = useSave<Survey>("surveys.update_mapping", undefined, t("sf.mapping_saved"));
  const problems = mappingProblems(mapping);
  const blocked =
    !!problems.mapping ||
    Object.keys(problems.entries).length > 0 ||
    !!respondentProblem(respondent);
  return (
    <Section title={t("sf.mapping")} wide>
      <div className="flex flex-col gap-5">
        <MappingEditor
          value={mapping}
          onChange={setMapping}
          writable={place.writable}
          flagged={flagged}
        />
        <SourceOptions
          kind={ext.kind}
          respondent={respondent}
          onRespondent={setRespondent}
          prefill={prefill}
          onPrefill={setPrefill}
          writable={place.writable}
          email={{ value: email, onChange: setEmail }}
        />
        {place.writable && (
          <div>
            <Button
              loading={save.isPending}
              disabled={blocked}
              onClick={() =>
                save.mutate({
                  project_id: place.projectId,
                  id: s.id,
                  mapping: mappingInput(mapping),
                  respondent,
                  store_respondent_email: email,
                  ...(ext.kind === "google_forms" ? { prefill_url: prefill.trim() || null } : {}),
                })
              }
            >
              {t("sf.save_mapping")}
            </Button>
          </div>
        )}
      </div>
    </Section>
  );
}

function duration(r: Run): string {
  if (!r.finished_at || !r.started_at) return "—";
  const ms = new Date(r.finished_at).getTime() - new Date(r.started_at).getTime();
  return ms < 1000 ? `${formatNumber(ms)} ms` : `${formatNumber(Math.round(ms / 100) / 10)} s`;
}

function Imports({ s, place }: { s: Survey; place: SourcePlace }) {
  const runs = useOpPages<Schemas["SurveysImportRunsOutput"]>("surveys.import_runs", {
    project_id: place.projectId,
    id: s.id,
    env_id: place.envId,
    limit: 20,
  });
  const start = useSave<Run>(
    "surveys.import_now",
    () => void runs.refetch(),
    t("sf.import_started"),
  );
  const rows = runs.data?.pages.flatMap((p) => p.runs ?? []);
  const running = rows?.some((r) => r.status === "running");
  const columns: Column<Run>[] = [
    {
      id: "kind",
      header: t("integrations.run_kind"),
      cell: (r) => t(`integrations.run.${r.kind}` as MessageKey) ?? r.kind,
    },
    {
      id: "status",
      header: t("integrations.status"),
      cell: (r) => <StatusBadge status={r.status} />,
    },
    { id: "started", header: t("integrations.started"), cell: (r) => <Ago at={r.started_at} /> },
    { id: "duration", header: t("integrations.duration"), numeric: true, cell: duration },
    {
      id: "result",
      header: t("integrations.stats"),
      className: "max-w-96",
      title: (r) => r.error ?? undefined,
      cell: (r) =>
        r.error ? (
          <span className="block truncate text-destructive-foreground">{r.error}</span>
        ) : (
          <span className="block truncate text-muted-foreground tabular-nums">
            {Object.entries(r.stats ?? {})
              .filter(([, v]) => v !== 0)
              .map(([k, v]) => statText(k, v))
              .join(" · ") || "—"}
          </span>
        ),
    },
  ];
  const go = (backfill: boolean) =>
    start.mutate({ env_id: place.envId, survey_id: s.id, ...(backfill ? { backfill: true } : {}) });
  return (
    <Section
      title={t("sf.imports")}
      variant="bare"
      actions={
        place.writable && (
          <div className="flex gap-2">
            <Button variant="ghost" disabled={running} onClick={() => go(true)}>
              {t("sf.reimport")}
            </Button>
            <Button
              variant="outline"
              loading={start.isPending}
              disabled={running}
              onClick={() => go(false)}
            >
              {t("sf.import_now")}
            </Button>
          </div>
        )
      }
    >
      {runs.isError && !runs.data ? (
        <QueryError error={runs.error} retry={() => runs.refetch()} className="" />
      ) : (
        <DataGrid
          id="survey-import-runs"
          label={t("sf.imports")}
          columns={columns}
          rows={rows}
          paging={runs}
          loading={runs.isPending}
          rowKey={(r) => r.id ?? ""}
          controls={false}
          empty={<EmptyState title={t("sf.no_runs")} level={2} />}
        />
      )}
    </Section>
  );
}

function LinkBuilder({ s, place }: { s: Survey; place: SourcePlace }) {
  const api = useApi();
  const [user, setUser] = useState("");
  const [anon, setAnon] = useState("");
  const [extra, setExtra] = useState("");
  const [url, setUrl] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  async function build() {
    setBusy(true);
    try {
      const params = Object.fromEntries(new URLSearchParams(extra.trim().replace(/^\?/, "")));
      const r = await api.op<{ url: string }>("surveys.link", {
        env_id: place.envId,
        survey_id: s.id,
        ...(user.trim() ? { app_user_id: user.trim() } : {}),
        ...(anon.trim() ? { anonymous_id: anon.trim() } : {}),
        ...(Object.keys(params).length ? { params } : {}),
      });
      setUrl(r.url);
    } catch (e) {
      toast.error(e as Error);
    } finally {
      setBusy(false);
    }
  }
  return (
    <Section title={t("sf.link_builder")}>
      <form
        className="flex flex-col gap-4"
        onSubmit={(e) => {
          e.preventDefault();
          void build();
        }}
      >
        <div className="flex flex-wrap gap-3">
          <Field className="w-56">
            <FieldLabel>{t("sf.app_user_id")}</FieldLabel>
            <Input value={user} onChange={(e) => setUser(e.target.value)} />
          </Field>
          <Field className="w-56">
            <FieldLabel>{t("sf.anonymous_id")}</FieldLabel>
            <Input value={anon} onChange={(e) => setAnon(e.target.value)} />
          </Field>
          <Field className="w-72">
            <FieldLabel>{t("sf.extra_params")}</FieldLabel>
            <Input className="font-mono" value={extra} onChange={(e) => setExtra(e.target.value)} />
            <FieldDescription>{t("sf.extra_params_help")}</FieldDescription>
          </Field>
        </div>
        <div>
          <Button type="submit" variant="outline" loading={busy}>
            {t("sf.build_link")}
          </Button>
        </div>
        {url && <CopyValue value={url} className="max-w-full" />}
      </form>
    </Section>
  );
}
