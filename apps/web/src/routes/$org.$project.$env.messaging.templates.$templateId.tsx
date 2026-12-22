// One template (08 `/messaging/templates/$templateId`, 05 §11.5, R-28): the editor beside a live preview, its
// versions (any can be loaded back into the draft) and its settings. A repo template is read-only here: it shows its
// files, the commit each env serves and a link to edit it in the repo browser.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Archive, FolderGit2, History, Send } from "lucide-react";
import { useEffect, useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, Mono, SearchTabs } from "@/components/detail";
import { useMembers } from "@/components/feedback/parts";
import { F, label, useScope } from "@/components/marketing/shared";
import {
  type PreviewAs,
  renderInput,
  TemplateEditor,
  TemplatePreview,
} from "@/components/marketing/template-editor";
import { Page, PageHeader, Panel } from "@/components/page";
import { type FieldSpec, SettingsForm, useSave } from "@/components/settings/kit";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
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
import { Input } from "@/components/ui/input";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { memberName } from "@/lib/feedback";
import { t } from "@/lib/i18n";
import {
  CATEGORIES,
  type Connection,
  type Template,
  type TemplateCaps,
  type TemplateContent,
  type TemplateVersion,
  type Topic,
} from "@/lib/marketing";
import { can } from "@/lib/session";

type Tab = "editor" | "versions" | "settings";
const TABS: Tab[] = ["editor", "versions", "settings"];

export const Route = createFileRoute("/$org/$project/$env/messaging/templates/$templateId")({
  validateSearch: (s: Record<string, unknown>): { tab?: Tab } =>
    TABS.includes(s.tab as Tab) && s.tab !== "editor" ? { tab: s.tab as Tab } : {},
  component: TemplatePage,
});

const EMPTY: TemplateContent = { default_locale: "en", locales: { en: {} } };

function TemplatePage() {
  const { org, project, env } = useScope();
  const { templateId: key } = Route.useParams();
  const { tab = "editor" } = Route.useSearch();
  const navigate = useNavigate();
  const q = useOpQuery<Template>("templates.get", {
    project_id: project.id,
    key,
    env_id: env.id,
  });
  const caps = useOpQuery<TemplateCaps>(
    "templates.capabilities",
    { project_id: project.id },
    { staleTime: 300_000 },
  );
  const tpl = q.data;
  const [draft, setDraft] = useState<TemplateContent | null>(null);
  const [locale, setLocale] = useState("en");
  const [as, setAs] = useState<PreviewAs>({ user: "", vars: "", event: "" });
  const [testing, setTesting] = useState(false);
  const [loaded, setLoaded] = useState<number | null>(null);
  // the draft starts from the saved content; a save or a loaded version replaces it
  useEffect(() => {
    if (!tpl || draft) return;
    const c = tpl.version?.content ?? EMPTY;
    setDraft(c);
    setLocale(c.default_locale ?? Object.keys(c.locales ?? {})[0] ?? "en");
  }, [tpl, draft]);
  const save = useSave<Template>(
    "templates.update",
    (saved) => {
      setDraft(saved.version?.content ?? draft);
      setLoaded(null);
    },
    t("mk.template_saved"),
  );
  const archive = useSave(
    "templates.archive",
    () =>
      navigate({
        to: "/$org/$project/$env/messaging/templates",
        params: { org: org.slug, project: project.slug, env: env.slug },
      }),
    t("mk.template_archived"),
  );

  if (!can(project, "messaging:read")) return <NoAccess />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!tpl || !draft) return <PageSkeleton />;
  const repo = tpl.source === "repo";
  const write = can(project, "messaging:write");
  const dirty = !repo && JSON.stringify(draft) !== JSON.stringify(tpl.version?.content ?? EMPTY);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("mk.templates"), href: `${base}/messaging/templates` },
          { label: tpl.name },
        ]}
        title={tpl.name}
        meta={
          <>
            <Mono>{tpl.key}</Mono>
            <span>{label("channel", tpl.channel)}</span>
            <span>{label("category", tpl.category)}</span>
            {repo ? (
              <span className="inline-flex items-center gap-1.5">
                <FolderGit2 aria-hidden className="size-3.5" />
                {tpl.version?.commit ? (
                  <Mono copy={false}>{tpl.version.commit.slice(0, 7)}</Mono>
                ) : (
                  t("mk.source_repo")
                )}
              </span>
            ) : (
              <span className="tabular-nums">
                {loaded != null ? t("mk.loaded_version", { v: loaded }) : `v${tpl.current_version}`}
              </span>
            )}
            <span>
              {t("mk.updated")} <Ago iso={tpl.updated_at} />
            </span>
          </>
        }
        actions={
          write && (
            <>
              <Button variant="outline" onClick={() => setTesting(true)}>
                <Send aria-hidden />
                {t("mk.send_test")}
              </Button>
              {!repo && (
                <Button
                  disabled={!dirty}
                  loading={save.isPending}
                  onClick={() => save.mutate({ project_id: project.id, key, content: draft })}
                >
                  {t("mk.save")}
                </Button>
              )}
            </>
          )
        }
        overflow={
          write
            ? [
                {
                  id: "archive",
                  label: t("mk.archive"),
                  icon: <Archive aria-hidden />,
                  destructive: true,
                  confirm: {
                    title: t("mk.archive_template", { name: key }),
                    description: t("mk.archive_template_body"),
                  },
                  onSelect: () => archive.mutateAsync({ project_id: project.id, key }),
                },
              ]
            : undefined
        }
      />
      <SearchTabs
        label={t("mk.template")}
        tabs={TABS.map((x) => ({
          label: t(`mk.tab_${x}`),
          search: x === "editor" ? {} : { tab: x },
          active: tab === x,
        }))}
      />
      {tab === "editor" && (
        <div className="grid min-w-0 gap-6 xl:grid-cols-2">
          <div className="flex min-w-0 flex-col gap-6">
            <TemplateEditor
              template={tpl}
              caps={caps.data}
              draft={draft}
              setDraft={setDraft}
              locale={locale}
              setLocale={setLocale}
            />
            {repo && <RepoCommits template={tpl} />}
          </div>
          <TemplatePreview template={tpl} draft={draft} locale={locale} as={as} setAs={setAs} />
        </div>
      )}
      {tab === "versions" && (
        <Versions
          template={tpl}
          onLoad={(v) => {
            setDraft(v.content);
            setLoaded(v.version);
            navigate({ to: ".", search: {} });
          }}
        />
      )}
      {tab === "settings" && <TemplateSettings template={tpl} />}
      {testing && (
        <SendTest
          template={tpl}
          content={repo ? undefined : draft}
          locale={locale}
          as={as}
          onClose={() => setTesting(false)}
        />
      )}
    </Page>
  );
}

/** The commit each env serves a repo template from (`templates.get` per env reads that env's branch). */
function RepoCommits({ template: tpl }: { template: Template }) {
  const { project } = useScope();
  return (
    <Panel className="flex flex-col divide-y">
      <h2 className="px-4 py-2.5 font-medium text-body">{t("mk.commit_per_env")}</h2>
      {project.environments.map((e) => (
        <EnvCommit key={e.id} envId={e.id} envName={e.name} tplKey={tpl.key} />
      ))}
    </Panel>
  );
}

function EnvCommit({ envId, envName, tplKey }: { envId: string; envName: string; tplKey: string }) {
  const { project } = useScope();
  const q = useOpQuery<Template>("templates.get", {
    project_id: project.id,
    key: tplKey,
    env_id: envId,
  });
  const v = q.data?.version;
  return (
    <div className="flex min-w-0 items-center justify-between gap-3 px-4 py-2.5 text-body">
      <span className="truncate">{envName}</span>
      {q.isPending ? (
        <span className="text-muted-foreground">…</span>
      ) : v?.commit ? (
        <span className="flex items-center gap-3">
          <Mono copy={false}>{v.commit.slice(0, 7)}</Mono>
          {v.warnings.length > 0 && (
            <StatusBadge tone="warning" label={t("mk.n_warnings", { n: v.warnings.length })} />
          )}
        </span>
      ) : (
        <span className="text-muted-foreground">{t("mk.not_on_branch")}</span>
      )}
    </div>
  );
}

function Versions({
  template: tpl,
  onLoad,
}: {
  template: Template;
  onLoad: (v: TemplateVersion) => void;
}) {
  const { org, project } = useScope();
  const members = useMembers(org.id);
  const [opening, setOpening] = useState<number | null>(null);
  const q = useOpPages<{ versions: Omit<TemplateVersion, "content">[]; next: string | null }>(
    "templates.versions",
    { project_id: project.id, key: tpl.key, limit: 50 },
  );
  // a version's content comes from templates.get {version}
  const v = useOpQuery<Template>(
    "templates.get",
    { project_id: project.id, key: tpl.key, version: opening ?? 0 },
    { enabled: opening != null },
  );
  useEffect(() => {
    if (opening != null && v.data?.version?.version === opening) {
      onLoad(v.data.version);
      setOpening(null);
    }
  }, [opening, v.data, onLoad]);
  const columns: Column<Omit<TemplateVersion, "content">>[] = [
    {
      id: "version",
      header: t("mk.version"),
      cell: (r) => (
        <span className="flex items-center gap-2 tabular-nums">
          v{r.version}
          {r.version === tpl.current_version && (
            <span className="rounded-sm bg-muted px-1.5 text-micro text-muted-foreground">
              {t("mk.current")}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "commit",
      header: t("mk.commit"),
      hideable: true,
      cell: (r) =>
        r.commit ? (
          <Mono copy={false}>{r.commit.slice(0, 7)}</Mono>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "warnings",
      header: t("mk.warnings"),
      hideable: true,
      cell: (r) =>
        r.warnings.length ? (
          <span className="truncate text-warning-foreground" title={r.warnings.join("\n")}>
            {r.warnings[0]}
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "by",
      header: t("mk.by"),
      hideable: true,
      cell: (r) => memberName(members.get(r.created_by), r.created_by),
    },
    {
      id: "at",
      header: t("mk.created"),
      className: "whitespace-nowrap",
      cell: (r) => <Ago iso={r.created_at} />,
    },
    {
      id: "open",
      header: <span className="sr-only">{t("mk.actions")}</span>,
      className: "w-24 text-right",
      cell: (r) => (
        <Button
          size="sm"
          variant="ghost"
          loading={opening === r.version}
          onClick={(e) => {
            e.stopPropagation();
            setOpening(r.version);
          }}
        >
          {t("mk.load")}
        </Button>
      ),
    },
  ];
  return (
    <DataGrid
      id="mk-template-versions"
      label={t("mk.versions")}
      columns={columns}
      rows={q.data?.pages.flatMap((p) => p.versions)}
      rowKey={(r) => String(r.version)}
      rowActions={(r) => [
        {
          id: "load",
          label: t("mk.load"),
          icon: <History aria-hidden />,
          onSelect: () => setOpening(r.version),
        },
      ]}
      loading={q.isPending}
      paging={q}
    />
  );
}

function TemplateSettings({ template: tpl }: { template: Template }) {
  const { project } = useScope();
  const write = can(project, "messaging:write");
  const topics = useOpQuery<{ topics: Topic[] }>("topics.list", {
    project_id: project.id,
    limit: 200,
  });
  const save = useSave<Template>("templates.update");
  const fields: FieldSpec[] = [
    { name: "name", label: t("mk.name"), kind: "text", required: true },
    {
      name: "category",
      label: t("mk.category"),
      kind: "select",
      options: CATEGORIES.map((c) => ({ value: c, label: label("category", c) })),
    },
    {
      name: "topic",
      label: t("mk.topic"),
      kind: "select",
      nullable: true,
      options: [
        { value: "", label: t("mk.no_topic") },
        ...(topics.data?.topics ?? []).map((tp) => ({ value: tp.key, label: tp.name })),
      ],
    },
    {
      name: "vars_schema",
      label: t("mk.vars_schema"),
      kind: "json",
      wide: true,
      help: t("mk.vars_schema_help"),
    },
  ];
  return (
    <Panel className="p-5">
      <SettingsForm
        key={`${tpl.updated_at}-${topics.isSuccess}`}
        layout="plain"
        disabled={!write || tpl.source === "repo"}
        fields={fields}
        value={tpl as unknown as Record<string, unknown>}
        pending={save.isPending}
        onSave={(changes) => save.mutate({ project_id: project.id, key: tpl.key, ...changes })}
      />
    </Panel>
  );
}

/** `templates.send_test`: the draft, rendered for the preview's user, to the member (or the chosen connection). */
function SendTest({
  template: tpl,
  content,
  locale,
  as,
  onClose,
}: {
  template: Template;
  content: TemplateContent | undefined;
  locale: string;
  as: PreviewAs;
  onClose: () => void;
}) {
  const { env, me } = useScope();
  const [connection, setConnection] = useState("");
  const [user, setUser] = useState(as.user);
  const [result, setResult] = useState<{
    ok: boolean;
    error: string | null;
    to: string | null;
  } | null>(null);
  const conns = useOpQuery<{ connections: Connection[] }>("channels.list", {
    env_id: env.id,
    limit: 100,
  });
  const send = useSave<{ ok: boolean; error: string | null; to: string | null }>(
    "templates.send_test",
    setResult,
    null,
  );
  const options = (conns.data?.connections ?? []).filter((c) => c.channel === tpl.channel);
  const input = renderInput({ ...as, user }, locale, content ?? {});
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            setResult(null);
            const { content: c, ...rest } = input;
            send.mutate({
              env_id: env.id,
              key: tpl.key,
              ...rest,
              ...(content ? { content: c } : {}),
              ...(connection ? { connection_id: connection } : {}),
            });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("mk.send_test")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            {tpl.channel === "email" && me.member?.email && (
              <p className="text-body text-muted-foreground">
                {t("mk.test_goes_to", { email: me.member.email })}
              </p>
            )}
            <F label={t("mk.preview_as")} hint={t("mk.preview_as_hint")}>
              <Input
                value={user}
                className="font-mono"
                placeholder={t("mk.preview_as_placeholder")}
                onChange={(e) => setUser(e.target.value)}
              />
            </F>
            {tpl.channel !== "in_app" && (
              <F label={t("mk.connection")}>
                <Choice
                  label={t("mk.connection")}
                  className="w-full"
                  value={connection}
                  onChange={setConnection}
                  options={[
                    { value: "", label: t("mk.default_connection") },
                    ...options.map((c) => ({ value: c.id, label: c.name })),
                  ]}
                />
              </F>
            )}
            {result && (
              <p
                role="status"
                className={
                  result.ok
                    ? "text-body text-success-foreground"
                    : "text-body text-destructive-foreground"
                }
              >
                {result.ok
                  ? t("mk.test_sent_to", { to: result.to ?? "" })
                  : (result.error ?? t("mk.test_failed"))}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.close")}</DialogClose>
            <Button type="submit" loading={send.isPending}>
              {t("mk.send")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
