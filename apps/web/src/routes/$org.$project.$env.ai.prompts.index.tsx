// Prompts (08 §2.5 `/ai/prompts`, 04 §15): the project's prompts through ai_prompts.list with their type, latest
// version and the labels this environment points at; "New prompt" creates a managed prompt (messages on a model) or
// a basic one (a text that system prompts include) with its first version (ai_prompts.create) and opens it.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Plus } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ModelCombobox } from "@/components/ai/model-combobox";
import { Ago, aiBase } from "@/components/ai-obs/parts";

import { type Column, DataGrid } from "@/components/data-grid";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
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
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Textarea } from "@/components/ui/textarea";
import { type Prompt, type PromptType, promptPlaceholder, SLUG } from "@/lib/ai-obs";
import { useOpMutation } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/ai/prompts/")({ component: PromptsPage });

function PromptsPage() {
  const { org, project, env } = Route.useRouteContext();
  const base = aiBase(org, project, env);
  const navigate = useNavigate();
  const [create, setCreate] = useState(false);
  const q = useOpPages<{ prompts: Prompt[]; next: string | null }>("ai_prompts.list", {
    project_id: project.id,
    limit: 100,
  });
  const rows = q.data?.pages.flatMap((p) => p.prompts ?? []);
  const open = (p: Prompt) => void navigate({ to: `${base}/prompts/${p.slug}` as "/" });
  const canWrite = can(project, "ai:write");

  const columns: Column<Prompt>[] = [
    {
      id: "slug",
      header: t("aio.prompt"),
      cell: (p) => (
        <span className="flex min-w-0 items-baseline gap-2">
          <CopyValue value={p.slug} />
          {p.description && (
            <span className="truncate font-normal text-meta text-muted-foreground">
              {p.description}
            </span>
          )}
        </span>
      ),
      title: (p) => p.description ?? p.slug,
    },
    {
      id: "type",
      header: t("aio.prompt_type"),
      cell: (p) => (
        <span className="text-muted-foreground">
          {p.type === "basic" ? t("aio.prompt_basic") : t("aio.prompt_managed")}
        </span>
      ),
      className: "w-28",
    },
    {
      id: "labels",
      header: t("aio.labels_here", { env: env.name }),
      cell: (p) => {
        const here = (p.labels ?? []).filter((l) => l.env_id === env.id);
        return here.length === 0 ? (
          <span className="text-muted-foreground">—</span>
        ) : (
          <span className="flex flex-wrap gap-1">
            {here.map((l) => (
              <span
                key={l.label}
                className="inline-flex h-5 items-center rounded-sm border px-1.5 font-medium text-micro"
              >
                {l.label}
                <span className="ms-1 text-muted-foreground tabular-nums">v{l.version}</span>
              </span>
            ))}
          </span>
        );
      },
      className: "w-64",
    },
    {
      id: "latest",
      header: t("aio.latest_version"),
      numeric: true,
      cell: (p) => (p.latest_version ? `v${p.latest_version}` : "—"),
    },
    {
      id: "updated",
      header: t("aio.updated"),
      cell: (p) => <Ago iso={p.updated_at} className="text-muted-foreground" />,
      className: "w-32",
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("aio.prompts_title")}
        actions={
          canWrite && (
            <HideWhenEmpty>
              <Button onClick={() => setCreate(true)}>
                <Plus aria-hidden />
                {t("aio.new_prompt")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError && !rows ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-prompts"
          label={t("aio.prompts_title")}
          columns={columns}
          rows={rows}
          rowKey={(p) => p.id}
          loading={q.isPending}
          onOpen={open}
          empty={
            <EmptyState
              firstRun
              title={t("aio.prompts_empty")}
              description={t("aio.prompts_empty_body")}
              action={
                canWrite ? (
                  <Button size="sm" onClick={() => setCreate(true)}>
                    {t("aio.new_prompt")}
                  </Button>
                ) : undefined
              }
            />
          }
          paging={q}
        />
      )}
      <CreatePrompt
        open={create}
        onOpenChange={setCreate}
        projectId={project.id}
        onCreated={(slug) => void navigate({ to: `${base}/prompts/${slug}` as "/" })}
      />
    </Page>
  );
}

function CreatePrompt({
  open,
  onOpenChange,
  projectId,
  onCreated,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  projectId: string;
  onCreated: (slug: string) => void;
}) {
  const [type, setType] = useState<PromptType>("managed");
  const [slug, setSlug] = useState("");
  const [description, setDescription] = useState("");
  const [text, setText] = useState("");
  const [model, setModel] = useState("");
  const [system, setSystem] = useState("");
  const [user, setUser] = useState("{{question}}");
  const [touched, setTouched] = useState(false);
  const create = useOpMutation<{ prompt?: Prompt; version?: { warnings?: string[] } }>(
    "ai_prompts.create",
    {
      onSuccess: (r) => {
        toast.success(t("aio.prompt_created"), r.version?.warnings?.join(" · "));
        onOpenChange(false);
        onCreated(r.prompt?.slug ?? slug);
      },
      onError: (e) => toast.error(e),
    },
  );
  const slugBad = !SLUG.test(slug);
  const submit = (e: FormEvent) => {
    e.preventDefault();
    setTouched(true);
    if (slugBad) return;
    const template = [
      ...(system.trim() ? [{ role: "system", content: system }] : []),
      { role: "user", content: user },
    ];
    create.mutate({
      project_id: projectId,
      slug,
      type,
      ...(description.trim() ? { description: description.trim() } : {}),
      ...(type === "basic"
        ? text.trim()
          ? { content: text }
          : {}
        : model.trim()
          ? { model: model.trim(), template }
          : {}),
    });
  };
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="sm:max-w-lg">
        <form onSubmit={submit} className="contents">
          <DialogHeader>
            <DialogTitle>{t("aio.new_prompt")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel id="prompt-type">{t("aio.prompt_type")}</FieldLabel>
              <SegmentedControl role="group" aria-labelledby="prompt-type">
                {(["managed", "basic"] as const).map((v) => (
                  <SegmentedControlItem
                    key={v}
                    aria-pressed={type === v}
                    data-pressed={type === v ? "" : undefined}
                    onClick={() => setType(v)}
                  >
                    {v === "basic" ? t("aio.prompt_basic") : t("aio.prompt_managed")}
                  </SegmentedControlItem>
                ))}
              </SegmentedControl>
              <FieldDescription>
                {type === "basic"
                  ? t("aio.prompt_basic_hint", { placeholder: promptPlaceholder(slug || "slug") })
                  : t("aio.prompt_managed_hint", { slug: slug || "slug" })}
              </FieldDescription>
            </Field>
            <Field>
              <FieldLabel>{t("aio.slug")}</FieldLabel>
              <Input
                value={slug}
                autoFocus
                placeholder="support-answer"
                aria-invalid={(touched && slugBad) || undefined}
                onBlur={() => setTouched(true)}
                onChange={(e) => setSlug(e.target.value.toLowerCase())}
              />
              <FieldDescription
                className={touched && slugBad ? "text-destructive-foreground" : undefined}
              >
                {touched && slugBad ? t("aio.slug_bad") : t("aio.slug_hint")}
              </FieldDescription>
            </Field>
            <Field>
              <FieldLabel>
                {t("aio.description")}{" "}
                <span className="text-muted-foreground">{t("aio.optional")}</span>
              </FieldLabel>
              <Input value={description} onChange={(e) => setDescription(e.target.value)} />
            </Field>
            {type === "basic" ? (
              <Field>
                <FieldLabel>{t("aio.prompt_text")}</FieldLabel>
                <Textarea
                  rows={6}
                  className="font-mono text-mono"
                  value={text}
                  onChange={(e) => setText(e.target.value)}
                />
              </Field>
            ) : (
              <Field>
                <FieldLabel>
                  {t("aio.model")}{" "}
                  <span className="text-muted-foreground">{t("aio.optional")}</span>
                </FieldLabel>
                <ModelCombobox
                  label={t("aio.model")}
                  value={model}
                  placeholder={t("aio.model_placeholder")}
                  onChange={setModel}
                />
                <FieldDescription>{t("aio.first_version_hint")}</FieldDescription>
              </Field>
            )}
            {type === "managed" && model.trim() && (
              <>
                <Field>
                  <FieldLabel>{t("aio.system_message")}</FieldLabel>
                  <Textarea rows={3} value={system} onChange={(e) => setSystem(e.target.value)} />
                </Field>
                <Field>
                  <FieldLabel>{t("aio.user_message")}</FieldLabel>
                  <Textarea rows={3} value={user} onChange={(e) => setUser(e.target.value)} />
                </Field>
              </>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={create.isPending}>
              {t("aio.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
