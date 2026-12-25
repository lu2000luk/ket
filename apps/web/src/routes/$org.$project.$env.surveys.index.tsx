// Surveys (08 §2.5 `/surveys`, 06 §3.5): the project's survey definitions (`surveys.list`, archived ones on their
// own tab) and "New survey" from a template (`surveys.create`), which opens the builder.

import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Archive, ArchiveRestore, ClipboardList, Plus, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, SearchTabs } from "@/components/detail";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { useApi, useOpMutation } from "@/lib/api";
import { keyFromName, type Question, type Survey } from "@/lib/feedback";
import { type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/surveys/")({
  validateSearch: (s: Record<string, unknown>): { archived?: boolean } =>
    s.archived === true || s.archived === "true" ? { archived: true } : {},
  head: () => ({ meta: [{ title: `${t("fb.surveys")} · Ket` }] }),
  component: SurveysPage,
});

/** Starting questions per template; the prompts are editable in the builder. */
export const TEMPLATES: Record<string, () => Question[]> = {
  nps: () => [
    {
      id: "nps",
      type: "nps",
      prompt: t("fb.tpl_nps_prompt"),
      required: true,
      low_label: t("fb.tpl_nps_low"),
      high_label: t("fb.tpl_nps_high"),
    },
    { id: "why", type: "open_text", prompt: t("fb.tpl_why_prompt"), required: false },
  ],
  csat: () => [
    { id: "csat", type: "csat", prompt: t("fb.tpl_csat_prompt"), required: true },
    { id: "why", type: "open_text", prompt: t("fb.tpl_why_prompt"), required: false },
  ],
  ces: () => [{ id: "ces", type: "ces", prompt: t("fb.tpl_ces_prompt"), required: true }],
  open_text: () => [
    { id: "feedback", type: "open_text", prompt: t("fb.tpl_open_prompt"), required: true },
  ],
};

function SurveysPage() {
  const { project } = Route.useRouteContext();
  const { archived = false } = Route.useSearch();
  const [creating, setCreating] = useState(false);
  if (!can(project, "surveys:read")) return <NoAccess />;
  return (
    <Page>
      <PageHeader
        title={t("fb.surveys")}
        actions={
          can(project, "surveys:write") && (
            <Button onClick={() => setCreating(true)}>
              <Plus aria-hidden />
              {t("fb.new_survey")}
            </Button>
          )
        }
      />
      <SearchTabs
        label={t("fb.surveys_views")}
        tabs={[
          { label: t("fb.surveys_current"), search: {}, active: !archived },
          { label: t("fb.surveys_archived"), search: { archived: true }, active: archived },
        ]}
      />
      <SurveyTable archived={archived} />
      {creating && <NewSurvey onClose={() => setCreating(false)} />}
    </Page>
  );
}

function SurveyTable({ archived }: { archived: boolean }) {
  const api = useApi();
  const { project } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const input = { project_id: project.id, ...(archived ? { archived: true } : {}), limit: 50 };
  const q = useInfiniteQuery({
    queryKey: ["surveys.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ surveys: Survey[]; next: string | null }>(
        "surveys.list",
        { ...input, after: pageParam },
        { signal },
      ),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
  });
  const archive = useOpMutation<Survey>("surveys.update", {
    onSuccess: (r) => toast.success(r.archived ? t("fb.survey_archived") : t("fb.survey_restored")),
    onError: (e) => toast.error(e),
  });
  const remove = useOpMutation("surveys.delete", {
    onSuccess: () => toast.success(t("fb.survey_deleted")),
    onError: (e) => toast.error(e),
  });
  const write = can(project, "surveys:write");
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const columns: Column<Survey>[] = [
    {
      id: "name",
      header: t("fb.survey_name"),
      title: (s) => s.name,
      cell: (s) => (
        <span className="flex min-w-0 flex-col gap-0.5 py-1.5">
          <Link
            to="/$org/$project/$env/surveys/$surveyId"
            params={{ ...params, surveyId: s.id }}
            className="truncate font-medium outline-none hover:underline focus-visible:underline"
          >
            {s.name}
          </Link>
          {s.description && (
            <span className="truncate font-normal text-meta text-muted-foreground">
              {s.description}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "states",
      header: t("fb.live_in"),
      cell: (s) => <LiveIn s={s} />,
    },
    {
      id: "type",
      header: t("fb.survey_type"),
      cell: (s) => (s.type ? t(`fb.qtype_${s.type}` as MessageKey) : "—"),
    },
    {
      id: "key",
      header: t("fb.survey_key"),
      cell: (s) => <span className="text-mono">{s.key}</span>,
    },
    { id: "questions", header: t("fb.questions"), numeric: true, cell: (s) => s.questions.length },
    {
      id: "updated",
      header: t("fb.updated"),
      className: "whitespace-nowrap",
      cell: (s) => <Ago iso={s.updated_at} />,
    },
  ];
  return (
    <DataGrid
      id="surveys"
      label={t("fb.surveys")}
      columns={columns}
      rows={q.data?.pages.flatMap((p) => p.surveys)}
      rowKey={(s) => s.id}
      loading={q.isPending}
      controls={false}
      onOpen={(s) =>
        void navigate({
          to: "/$org/$project/$env/surveys/$surveyId",
          params: { ...params, surveyId: s.id },
        })
      }
      rowActions={(s) => [
        write && {
          id: "archive",
          label: s.archived ? t("fb.restore") : t("fb.archive"),
          icon: s.archived ? <ArchiveRestore aria-hidden /> : <Archive aria-hidden />,
          onSelect: () =>
            archive.mutate({ project_id: project.id, id: s.id, archived: !s.archived }),
        },
        write && {
          id: "delete",
          label: t("fb.delete"),
          icon: <Trash2 aria-hidden />,
          destructive: true,
          confirm: {
            title: t("fb.delete_survey_title", { name: s.name }),
            description: t("fb.delete_survey_body"),
          },
          onSelect: () => remove.mutateAsync({ project_id: project.id, id: s.id }),
        },
      ]}
      empty={
        <EmptyState
          icon={<ClipboardList aria-hidden />}
          variant={archived ? "no-results" : "first-run"}
          title={t("fb.surveys_empty")}
          description={t("fb.surveys_empty_body")}
        />
      }
      paging={q}
    />
  );
}

/** The environments the survey is active in, as status badges; "draft" when it runs nowhere. */
function LiveIn({ s }: { s: Survey }) {
  const { project } = Route.useRouteContext();
  const names = new Map(project.environments.map((e) => [e.id, e.name]));
  const shown = (s.states ?? []).filter((x) => x.status !== "draft");
  if (shown.length === 0) return <StatusBadge tone="neutral" label={t("fb.sstatus_draft")} />;
  return (
    <span className="flex flex-wrap gap-1">
      {shown.map((x) => (
        <StatusBadge
          key={x.env_id}
          tone={x.status === "active" ? "success" : x.status === "paused" ? "warning" : "neutral"}
          label={`${names.get(x.env_id) ?? x.env_id}: ${t(`fb.sstatus_${x.status}` as MessageKey)}`}
        />
      ))}
    </span>
  );
}

function NewSurvey({ onClose }: { onClose: () => void }) {
  const { project } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const [name, setName] = useState("");
  const [key, setKey] = useState("");
  const [keyTouched, setKeyTouched] = useState(false);
  const [template, setTemplate] = useState("nps");
  const create = useOpMutation<Survey>("surveys.create", {
    onSuccess: (s) => {
      toast.success(t("fb.survey_created"));
      onClose();
      void navigate({
        to: "/$org/$project/$env/surveys/$surveyId",
        params: { ...params, surveyId: s.id },
        search: { tab: "questions" },
      });
    },
    onError: (e) => toast.error(e),
  });
  const shownKey = keyTouched ? key : keyFromName(name);
  // A name that derives no valid key (e.g. "123 survey") opens the Key field so the disabled Create has a cause.
  const keyInvalid = name.trim() !== "" && !/^[a-z][a-z0-9_-]{0,63}$/.test(shownKey);
  function submit(e: FormEvent) {
    e.preventDefault();
    create.mutate({
      project_id: project.id,
      key: shownKey,
      name: name.trim(),
      questions: TEMPLATES[template](),
    });
  }
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("fb.new_survey")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-3">
            <Field>
              <FieldLabel>{t("fb.survey_name")}</FieldLabel>
              <Input
                value={name}
                required
                maxLength={200}
                onChange={(e) => setName(e.target.value)}
              />
              {!keyTouched && shownKey !== "" && (
                <FieldDescription className="font-mono">{shownKey}</FieldDescription>
              )}
            </Field>
            <Field>
              <FieldLabel>{t("fb.template")}</FieldLabel>
              <Choice
                className="w-full"
                label={t("fb.template")}
                value={template}
                options={Object.keys(TEMPLATES).map((k) => ({
                  value: k,
                  label: t(`fb.tpl_${k}` as MessageKey),
                }))}
                onChange={setTemplate}
              />
            </Field>
            <OptionalFields>
              <OptionalField label={t("fb.survey_key")} set={keyInvalid}>
                <Field>
                  <FieldLabel>{t("fb.survey_key")}</FieldLabel>
                  <Input
                    value={shownKey}
                    required
                    aria-invalid={keyInvalid || undefined}
                    className="font-mono"
                    pattern="[a-z][a-z0-9_\-]{0,63}"
                    onChange={(e) => {
                      setKeyTouched(true);
                      setKey(e.target.value);
                    }}
                  />
                  <FieldDescription>{t("fb.survey_key_help")}</FieldDescription>
                </Field>
              </OptionalField>
            </OptionalFields>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={create.isPending} disabled={!name.trim() || !shownKey}>
              {t("fb.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
