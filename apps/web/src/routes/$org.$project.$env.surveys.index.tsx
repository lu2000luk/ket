// Surveys (08 §2.5 `/surveys`, 06 §3.5): the project's survey definitions (`surveys.list`, archived ones on their
// own tab) and "New survey" from a template (`surveys.create`), which opens the builder.

import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { ClipboardList, Plus } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Choice } from "@/components/data/parts";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Page, PageHeader } from "@/components/page";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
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
import {
  Empty,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useApi, useOpMutation } from "@/lib/api";
import { keyFromName, type Question, type Survey } from "@/lib/feedback";
import { formatAgo, type MessageKey, t } from "@/lib/i18n";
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
  const params = Route.useParams();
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
      <nav aria-label={t("fb.surveys")}>
        <SegmentedControl>
          <SegmentedControlItem
            aria-current={!archived ? "page" : undefined}
            render={<Link to="/$org/$project/$env/surveys" params={params} search={{}} />}
          >
            {t("fb.surveys_current")}
          </SegmentedControlItem>
          <SegmentedControlItem
            aria-current={archived ? "page" : undefined}
            render={
              <Link to="/$org/$project/$env/surveys" params={params} search={{ archived: true }} />
            }
          >
            {t("fb.surveys_archived")}
          </SegmentedControlItem>
        </SegmentedControl>
      </nav>
      <SurveyTable archived={archived} />
      {creating && <NewSurvey onClose={() => setCreating(false)} />}
    </Page>
  );
}

function SurveyTable({ archived }: { archived: boolean }) {
  const api = useApi();
  const { project } = Route.useRouteContext();
  const params = Route.useParams();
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
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <Skeleton className="h-48 w-full" />;
  const rows = q.data.pages.flatMap((p) => p.surveys);
  if (rows.length === 0)
    return (
      <Empty>
        <EmptyHeader>
          <EmptyMedia variant="icon">
            <ClipboardList aria-hidden />
          </EmptyMedia>
          <EmptyTitle>{t("fb.surveys_empty")}</EmptyTitle>
          <EmptyDescription>{t("fb.surveys_empty_body")}</EmptyDescription>
        </EmptyHeader>
      </Empty>
    );
  return (
    <>
      <Table aria-label={t("fb.surveys")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("fb.survey_name")}</TableHead>
            <TableHead>{t("fb.survey_key")}</TableHead>
            <TableHead>{t("fb.survey_type")}</TableHead>
            <TableHead className="text-end">{t("fb.questions")}</TableHead>
            <TableHead>{t("fb.updated")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {rows.map((s) => (
            <TableRow key={s.id}>
              <TableCell className="max-w-md">
                <Link
                  to="/$org/$project/$env/surveys/$surveyId"
                  params={{ ...params, surveyId: s.id }}
                  className="block truncate font-medium underline-offset-2 hover:underline focus-visible:underline"
                >
                  {s.name}
                </Link>
                {s.description && (
                  <span className="block truncate text-muted-foreground text-xs">
                    {s.description}
                  </span>
                )}
              </TableCell>
              <TableCell className="font-mono text-xs">{s.key}</TableCell>
              <TableCell>
                {s.type && <Badge variant="outline">{t(`fb.qtype_${s.type}` as MessageKey)}</Badge>}
              </TableCell>
              <TableCell className="text-end tabular-nums">{s.questions.length}</TableCell>
              <TableCell className="whitespace-nowrap text-sm">
                <time dateTime={s.updated_at}>{formatAgo(s.updated_at)}</time>
              </TableCell>
            </TableRow>
          ))}
        </TableBody>
      </Table>
      {q.hasNextPage && (
        <div>
          <Button
            variant="outline"
            loading={q.isFetchingNextPage}
            onClick={() => void q.fetchNextPage()}
          >
            {t("fb.load_more")}
          </Button>
        </div>
      )}
    </>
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
