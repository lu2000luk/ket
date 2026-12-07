// Templates (08 `/messaging/templates`, 05 §11.5, R-28): the project's message templates (stored ones edited here,
// repo ones read from the env's branch) with filters by channel, category and source, create and archive.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { FolderGit2, Mail, Plus } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, Mono } from "@/components/detail";
import {
  derivedKey,
  F,
  label,
  NameKeyFields,
  RowMenu,
  useScope,
} from "@/components/marketing/shared";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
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
import { Input } from "@/components/ui/input";
import { MenuItem, MenuSeparator } from "@/components/ui/menu";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import {
  CATEGORIES,
  type Category,
  CHANNELS,
  type Channel,
  KEY_RE,
  type Template,
} from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/templates/")({
  head: () => ({ meta: [{ title: `${t("mk.templates")} · Ket` }] }),
  component: TemplatesPage,
});

const ALL = "all";

function TemplatesPage() {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const write = can(project, "messaging:write");
  const [channel, setChannel] = useState(ALL);
  const [category, setCategory] = useState(ALL);
  const [source, setSource] = useState(ALL);
  const [creating, setCreating] = useState(false);
  const [archiving, setArchiving] = useState<Template | null>(null);
  const q = useOpPages<{ templates: Template[]; next: string | null }>("templates.list", {
    project_id: project.id,
    limit: 100,
    ...(channel !== ALL ? { channel } : {}),
    ...(category !== ALL ? { category } : {}),
    ...(source !== ALL ? { source } : {}),
  });
  const archive = useSave("templates.archive", () => setArchiving(null), t("mk.template_archived"));
  if (!can(project, "messaging:read")) return <NoAccess />;
  const rows = q.data?.pages.flatMap((p) => p.templates);
  const open = (tp: Template) =>
    navigate({
      to: "/$org/$project/$env/messaging/templates/$templateId",
      params: { org: org.slug, project: project.slug, env: env.slug, templateId: tp.key },
    });
  const filtered = channel !== ALL || category !== ALL || source !== ALL;

  const columns: Column<Template>[] = [
    {
      id: "name",
      header: t("mk.name"),
      title: (tp) => tp.name,
      cell: (tp) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{tp.name}</span>
          <span className="truncate font-mono text-meta text-muted-foreground">{tp.key}</span>
        </span>
      ),
    },
    { id: "channel", header: t("mk.channel"), cell: (tp) => label("channel", tp.channel) },
    {
      id: "category",
      header: t("mk.category"),
      hideable: true,
      cell: (tp) => label("category", tp.category),
    },
    {
      id: "source",
      header: t("mk.source"),
      cell: (tp) =>
        tp.source === "repo" ? (
          <span className="inline-flex items-center gap-1.5">
            <FolderGit2 aria-hidden className="size-3.5 text-muted-foreground" />
            {t("mk.source_repo")}
          </span>
        ) : (
          t("mk.source_stored")
        ),
    },
    {
      id: "version",
      header: t("mk.version"),
      numeric: true,
      hideable: true,
      cell: (tp) =>
        tp.source === "repo" && tp.version?.commit ? (
          <Mono copy={false}>{tp.version.commit.slice(0, 7)}</Mono>
        ) : (
          `v${tp.current_version}`
        ),
    },
    {
      id: "updated",
      header: t("mk.updated"),
      className: "whitespace-nowrap",
      hideable: true,
      cell: (tp) => <Ago iso={tp.updated_at} />,
    },
    {
      id: "menu",
      header: <span className="sr-only">{t("mk.actions")}</span>,
      className: "w-10",
      cell: (tp) =>
        write && (
          <RowMenu label={t("mk.actions_of", { name: tp.name })}>
            <MenuItem onClick={() => open(tp)}>{t("mk.open")}</MenuItem>
            <MenuSeparator />
            <MenuItem variant="destructive" onClick={() => setArchiving(tp)}>
              {t("mk.archive")}
            </MenuItem>
          </RowMenu>
        ),
    },
  ];

  const filter = (
    l: string,
    v: string,
    set: (v: string) => void,
    values: string[],
    prefix: string,
  ) => (
    <Choice
      label={l}
      size="sm"
      value={v}
      onChange={set}
      options={[
        { value: ALL, label: l },
        ...values.map((x) => ({ value: x, label: label(prefix, x) })),
      ]}
    />
  );

  return (
    <Page>
      <PageHeader
        title={t("mk.templates")}
        actions={
          write && (
            <HideWhenEmpty>
              <Button onClick={() => setCreating(true)}>
                <Plus aria-hidden />
                {t("mk.new_template")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-templates"
          lines={2}
          label={t("mk.templates")}
          columns={columns}
          rows={rows}
          rowKey={(tp) => tp.id}
          loading={q.isPending}
          onOpen={open}
          paging={q}
          toolbar={
            <HideWhenEmpty>
              <div className="flex flex-wrap items-center gap-2">
                {filter(t("mk.all_channels"), channel, setChannel, CHANNELS, "channel")}
                {filter(t("mk.all_categories"), category, setCategory, CATEGORIES, "category")}
                {filter(t("mk.all_sources"), source, setSource, ["stored", "repo"], "source")}
              </div>
            </HideWhenEmpty>
          }
          empty={
            filtered ? (
              <EmptyState title={t("mk.no_match")} />
            ) : (
              <EmptyState
                firstRun
                icon={<Mail aria-hidden />}
                title={t("mk.templates_empty")}
                action={
                  write && (
                    <Button onClick={() => setCreating(true)}>
                      <Plus aria-hidden />
                      {t("mk.new_template")}
                    </Button>
                  )
                }
              />
            )
          }
        />
      )}
      {creating && (
        <CreateTemplate
          onClose={() => setCreating(false)}
          onCreated={(tp) => {
            setCreating(false);
            open(tp);
          }}
        />
      )}
      <ConfirmDialog
        open={!!archiving}
        onOpenChange={(o) => !o && setArchiving(null)}
        destructive
        title={t("mk.archive_template", { name: archiving?.name ?? "" })}
        description={t("mk.archive_template_body")}
        confirmLabel={t("mk.archive")}
        pending={archive.isPending}
        onConfirm={() =>
          archiving && archive.mutate({ project_id: project.id, key: archiving.key })
        }
      />
    </Page>
  );
}

/** The first body of a new template, so the editor and preview have something to show. */
function starter(channel: Channel, mjml: boolean): Record<string, string> {
  switch (channel) {
    case "email":
      return mjml
        ? {
            subject: "Hello {{ user.props.first_name }}",
            mjml: "<mjml>\n  <mj-body>\n    <mj-section>\n      <mj-column>\n        <mj-text>Hi {{ user.props.first_name }},</mj-text>\n      </mj-column>\n    </mj-section>\n  </mj-body>\n</mjml>\n",
          }
        : {
            subject: "Hello {{ user.props.first_name }}",
            html: "<p>Hi {{ user.props.first_name }},</p>\n",
          };
    case "webhook":
    case "in_app":
      return { json: '{\n  "user": "{{ user.id }}"\n}\n' };
    default:
      return { text: "Hi {{ user.props.first_name }}" };
  }
}

function CreateTemplate({
  onClose,
  onCreated,
}: {
  onClose: () => void;
  onCreated: (tp: Template) => void;
}) {
  const { project } = useScope();
  const [name, setName] = useState("");
  const [key, setKey] = useState("");
  const [touched, setTouched] = useState(false);
  const [channel, setChannel] = useState<Channel>("email");
  const [category, setCategory] = useState<Category>("transactional");
  const [source, setSource] = useState<"stored" | "repo">("stored");
  const [body, setBody] = useState("");
  const [text, setText] = useState("");
  const create = useSave<Template>("templates.create", onCreated, t("mk.template_created"));
  const k = derivedKey(name, key, touched);
  const ok = name.trim() !== "" && KEY_RE.test(k) && (source === "stored" || body.trim() !== "");
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (!ok) return;
            create.mutate({
              project_id: project.id,
              key: k,
              name: name.trim(),
              channel,
              category,
              source,
              ...(source === "repo"
                ? {
                    repo_paths: {
                      default_locale: "en",
                      locales: {
                        en: { body: body.trim(), ...(text.trim() ? { text: text.trim() } : {}) },
                      },
                    },
                  }
                : { content: { default_locale: "en", locales: { en: starter(channel, true) } } }),
            });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("mk.new_template")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="grid gap-4 sm:grid-cols-2">
            <div className="flex flex-col gap-4 sm:col-span-2">
              <NameKeyFields
                name={name}
                setName={setName}
                keyValue={key}
                setKey={setKey}
                touched={touched}
                setTouched={setTouched}
              />
            </div>
            <F label={t("mk.channel")}>
              <Choice
                label={t("mk.channel")}
                className="w-full"
                value={channel}
                onChange={(v) => setChannel(v as Channel)}
                options={CHANNELS.map((c) => ({ value: c, label: label("channel", c) }))}
              />
            </F>
            <F label={t("mk.category")}>
              <Choice
                label={t("mk.category")}
                className="w-full"
                value={category}
                onChange={(v) => setCategory(v as Category)}
                options={CATEGORIES.map((c) => ({ value: c, label: label("category", c) }))}
              />
            </F>
            <F label={t("mk.source")} wide hint={source === "repo" ? t("mk.repo_hint") : undefined}>
              <Choice
                label={t("mk.source")}
                className="w-full"
                value={source}
                onChange={(v) => setSource(v as "stored" | "repo")}
                options={[
                  { value: "stored", label: t("mk.source_stored") },
                  { value: "repo", label: t("mk.source_repo") },
                ]}
              />
            </F>
            {source === "repo" && (
              <>
                <F label={t("mk.repo_body")} wide>
                  <Input
                    value={body}
                    required
                    className="font-mono"
                    placeholder={`messages/${k || "receipt"}.mjml`}
                    onChange={(e) => setBody(e.target.value)}
                  />
                </F>
                {channel === "email" && (
                  <F label={t("mk.repo_text")} wide>
                    <Input
                      value={text}
                      className="font-mono"
                      placeholder={`messages/${k || "receipt"}.txt`}
                      onChange={(e) => setText(e.target.value)}
                    />
                  </F>
                )}
              </>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ok} loading={create.isPending}>
              {t("mk.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
