// /scripts (08 §2.5): the project's scripts with what runs in this env (stable, canary, paused), URL-synced search
// and filters, the hook registry of this env, a new-script dialog, and the script settings sheet (ctx capture rate
// of this env, the project's network egress).
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import {
  FileCode2,
  GitBranch,
  History,
  Pause,
  Play,
  Plus,
  Search,
  Settings2,
  SquareTerminal,
  Trash2,
  TriangleAlert,
  Workflow,
} from "lucide-react";
import { type FormEvent, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, type FilterDef, useUrlFilter } from "@/components/filter-bar";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { HideWhenEmpty, Page, PageHeader, Section } from "@/components/page";
import { Ago, AllCapsBadge, EnvLink, Mono, useBase } from "@/components/scripts/parts";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription } from "@/components/ui/alert";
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
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { bpToPercent, type Deployment, type Out, runtimeLabel, type Script } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/scripts/")({ component: ScriptsPage });

type State = "live" | "canary" | "paused" | "not_deployed";
interface Row {
  script: Script;
  stable?: Deployment;
  canary?: Deployment;
  state: State;
}

const stateOf = (stable?: Deployment, canary?: Deployment): State =>
  stable?.status === "paused" ? "paused" : canary ? "canary" : stable ? "live" : "not_deployed";

function ScriptsPage() {
  const { project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const base = useBase();
  const [creating, setCreating] = useState(false);
  const [settings, setSettings] = useState(false);
  const [q, setQ] = useUrlFilter("q");
  const [runtime] = useUrlFilter("runtime");
  const [origin] = useUrlFilter("origin");
  const [state] = useUrlFilter("state");

  const needle = useDebounced((q ?? "").trim(), 250);
  const scripts = useOpPages<Out<"scripts.list">>("scripts.list", {
    project_id: project.id,
    limit: 100,
    ...(needle ? { q: needle } : {}),
    ...(runtime ? { runtime } : {}),
    ...(origin ? { origin } : {}),
  });
  // the header's counts and the first-run state are the project's, whatever the filters
  const unfiltered = useOpQuery<Out<"scripts.list">>("scripts.list", {
    project_id: project.id,
    limit: 1,
  });
  const active = useOpQuery<Out<"script_deployments.list">>("script_deployments.list", {
    env_id: env.id,
    status: "active",
    limit: 200,
  });
  const paused = useOpQuery<Out<"script_deployments.list">>("script_deployments.list", {
    env_id: env.id,
    status: "paused",
    limit: 200,
  });
  const deployments = [...(active.data?.deployments ?? []), ...(paused.data?.deployments ?? [])];
  const stable = new Map(
    deployments.filter((d) => d.track !== "canary").map((d) => [d.script_id, d]),
  );
  const canary = new Map(
    deployments.filter((d) => d.track === "canary").map((d) => [d.script_id, d]),
  );
  const all: Row[] | undefined = scripts.data?.pages
    .flatMap((p) => p.scripts ?? [])
    .map((s) => {
      const st = stable.get(s.id);
      const ca = canary.get(s.id);
      return { script: s, stable: st, canary: ca, state: stateOf(st, ca) };
    });
  // shortcut: the deploy state comes from this env's deployments, so its chip narrows the loaded pages; search,
  // runtime and origin are exact on the server
  const rows = all?.filter((r) => !state || r.state === state);
  const filtered = !!(needle || runtime || origin || state);
  // live and canary counts come from the env's deployments (every one, not the loaded scripts)
  const liveCount = new Set(deployments.map((d) => d.script_id)).size;
  const canaryCount = canary.size;
  const writable = can(project, "scripts:write");
  const deploy = can(project, "scripts:deploy");
  const pause = useOpMutation("scripts.pause", {
    onSuccess: () => toast.success(t("scripts.paused")),
    onError: (e) => toast.error(e),
  });
  const resume = useOpMutation("scripts.resume", {
    onSuccess: () => toast.success(t("scripts.resumed")),
    onError: (e) => toast.error(e),
  });
  const remove = useOpMutation("scripts.delete", {
    onSuccess: () => toast.success(t("scripts.deleted")),
    onError: (e) => toast.error(e),
  });

  const filters: FilterDef[] = [
    {
      key: "state",
      label: t("scripts.state"),
      options: (["live", "canary", "paused", "not_deployed"] as const).map((v) => ({
        value: v,
        label: t(`scripts.state_${v}`),
      })),
    },
    {
      key: "runtime",
      label: t("scripts.runtime"),
      options: [
        { value: "js", label: "JavaScript / TypeScript" },
        { value: "elixir", label: "Elixir" },
        { value: "external", label: t("scripts.external") },
      ],
    },
    {
      key: "origin",
      label: t("scripts.origin"),
      options: ["dashboard", "cli", "agent", "template", "git"].map((v) => ({
        value: v,
        label: v,
      })),
    },
  ];

  const columns: Column<Row>[] = [
    {
      id: "script",
      header: t("scripts.name"),
      title: (r) => r.script.description ?? r.script.name,
      cell: (r) => (
        <span className="flex min-w-0 flex-col">
          <EnvLink
            to={`/scripts/${r.script.slug ?? r.script.id}`}
            className="truncate rounded-sm font-medium outline-none hover:underline focus-visible:underline"
          >
            {r.script.name}
          </EnvLink>
          <span className="truncate font-mono text-mono text-muted-foreground">
            {r.script.slug}
          </span>
        </span>
      ),
    },
    {
      id: "state",
      header: t("scripts.live_in", { env: env.name }),
      label: t("scripts.state"),
      hideable: false,
      className: "w-44",
      cell: (r) => (
        <span className="flex items-center gap-2">
          <StatusBadge
            status={r.state === "not_deployed" ? undefined : r.state}
            tone={
              r.state === "live"
                ? "success"
                : r.state === "canary"
                  ? "info"
                  : r.state === "paused"
                    ? "warning"
                    : "neutral"
            }
            label={
              r.state === "canary"
                ? t("scripts.canary_at", { percent: bpToPercent(r.canary?.rollout_bp) })
                : t(`scripts.state_${r.state}`)
            }
          />
          <AllCapsBadge caps={r.stable?.granted_caps} />
        </span>
      ),
    },
    {
      id: "version",
      header: t("deployments.version"),
      className: "w-56",
      title: (r) => r.stable?.version_id,
      cell: (r) => <Mono>{r.stable?.version_id}</Mono>,
    },
    {
      id: "runtime",
      header: t("scripts.runtime"),
      className: "w-28",
      cell: (r) => <Badge variant="outline">{runtimeLabel(r.script.runtime)}</Badge>,
    },
    {
      id: "origin",
      header: t("scripts.origin"),
      className: "w-28",
      defaultHidden: true,
      cell: (r) => <span className="text-muted-foreground">{r.script.origin}</span>,
    },
    {
      id: "updated",
      header: t("scripts.updated"),
      className: "w-36",
      cell: (r) => <Ago at={r.script.updated_at} className="text-muted-foreground" />,
    },
  ];

  return (
    <Page>
      <PageHeader
        loading={scripts.isPending}
        title={t("scripts.title")}
        meta={
          all &&
          all.length > 0 && (
            <>
              <span className="tabular-nums">
                {t("scripts.count", { n: formatNumber(all.length) })}
              </span>
              <span className="tabular-nums">
                {t("scripts.live_count", { n: formatNumber(liveCount), env: env.name })}
              </span>
              {canaryCount > 0 && (
                <span className="tabular-nums">
                  {t("scripts.canary_count", { n: formatNumber(canaryCount) })}
                </span>
              )}
            </>
          )
        }
        actions={
          <>
            <Button variant="ghost" onClick={() => setSettings(true)}>
              <Settings2 aria-hidden />
              {t("scripts.settings")}
            </Button>
            <Button variant="outline" render={<Link to={`${base}/scratchpad` as "/"} />}>
              <SquareTerminal aria-hidden />
              {t("scratch.title")}
            </Button>
            {/* the first-run empty state carries the one primary action instead */}
            {writable && all?.length !== 0 && (
              <HideWhenEmpty>
                <Button onClick={() => setCreating(true)}>
                  <Plus aria-hidden />
                  {t("scripts.new")}
                </Button>
              </HideWhenEmpty>
            )}
          </>
        }
      />
      {/* shortcut: the deployments come in one page of 200 per status; page them once an env runs that many */}
      {!!(active.data?.next || paused.data?.next) && (
        <Alert variant="warning">
          <TriangleAlert aria-hidden />
          <AlertDescription>{t("scripts.list_truncated")}</AlertDescription>
        </Alert>
      )}
      {scripts.isError ? (
        <QueryError error={scripts.error} retry={() => scripts.refetch()} className="" />
      ) : unfiltered.data?.total === 0 ? (
        <EmptyState
          firstRun
          icon={<FileCode2 aria-hidden />}
          title={t("scripts.empty_title")}
          description={t("scripts.empty")}
          action={
            writable ? (
              <div className="flex flex-wrap justify-center gap-2">
                <Button onClick={() => setCreating(true)}>
                  <Plus aria-hidden />
                  {t("scripts.new")}
                </Button>
                <Button variant="outline" render={<Link to={`${base}/git` as "/"} />}>
                  <GitBranch aria-hidden />
                  {t("repo.title")}
                </Button>
              </div>
            ) : undefined
          }
        />
      ) : (
        <DataGrid
          id="scripts"
          label={t("scripts.title")}
          columns={columns}
          rows={rows}
          loading={scripts.isPending}
          paging={scripts}
          rowKey={(r) => r.script.id ?? r.script.slug ?? ""}
          onOpen={(r) => void navigate({ href: `${base}/scripts/${r.script.slug ?? r.script.id}` })}
          rowActions={(r) => [
            {
              id: "invocations",
              label: t("scripts.tab_invocations"),
              icon: <History aria-hidden />,
              href: `${base}/scripts/${r.script.slug ?? r.script.id}/invocations`,
            },
            deploy &&
              !!r.stable && {
                id: "pause",
                label: r.stable.status === "paused" ? t("scripts.resume") : t("scripts.pause"),
                icon: r.stable.status === "paused" ? <Play aria-hidden /> : <Pause aria-hidden />,
                onSelect: () =>
                  (r.stable?.status === "paused" ? resume : pause).mutate({
                    env_id: env.id,
                    script_id: r.script.id,
                  }),
              },
            writable && {
              id: "delete",
              label: t("scripts.delete"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: {
                title: t("scripts.delete_title", { name: r.script.name ?? "" }),
                description: t("scripts.delete_body"),
                typed: r.script.name ?? "",
              },
              onSelect: () => remove.mutateAsync({ project_id: project.id, id: r.script.id }),
            },
          ]}
          toolbar={
            <FilterBar filters={filters}>
              <div className="relative w-full sm:w-64">
                <Search
                  aria-hidden
                  className="pointer-events-none absolute start-2.5 top-1/2 z-10 size-3.5 -translate-y-1/2 text-muted-foreground"
                />
                <Input
                  size="sm"
                  type="search"
                  aria-label={t("scripts.search")}
                  placeholder={t("scripts.search")}
                  className="ps-7"
                  value={q ?? ""}
                  onChange={(e) => setQ(e.target.value || undefined)}
                />
              </div>
            </FilterBar>
          }
          empty={
            filtered ? (
              <EmptyState
                variant="no-results"
                title={t("scripts.no_match")}
                description={t("scripts.no_match_body")}
              />
            ) : undefined
          }
        />
      )}
      {all?.length !== 0 && <Hooks envId={env.id} />}
      <NewScript open={creating} onOpenChange={setCreating} />
      <SettingsSheet open={settings} onOpenChange={setSettings} />
    </Page>
  );
}

interface HookRow {
  hook: string;
  family?: string;
  variant?: string;
  handlers?: { script?: string; priority?: number; stable?: unknown; canary?: unknown }[];
}

/** The hook registry of this env: which hooks have code and the scripts that handle them, in priority order. */
function Hooks({ envId }: { envId: string }) {
  const q = useOpQuery<{ version?: number; hooks?: HookRow[] }>("script_handlers.list", {
    env_id: envId,
  });
  const columns: Column<HookRow>[] = [
    {
      id: "hook",
      header: t("invocations.hook"),
      title: (h) => h.hook,
      cell: (h) => <span className="font-mono text-mono">{h.hook}</span>,
    },
    {
      id: "scripts",
      header: t("scripts.handled_by"),
      className: "w-[40%]",
      cell: (h) => (
        <span className="flex min-w-0 items-center gap-1.5 overflow-hidden">
          {(h.handlers ?? []).map((x, i) => (
            <EnvLink
              // biome-ignore lint/suspicious/noArrayIndexKey: a script may handle a hook twice (priorities)
              key={`${x.script}-${i}`}
              to={`/scripts/${x.script}`}
              className="inline-flex h-5 items-center gap-1 rounded-sm border px-1.5 font-mono text-micro outline-none hover:bg-muted focus-visible:ring-2 focus-visible:ring-ring"
            >
              {x.script}
              {x.canary ? (
                <span className="text-info-foreground">{t("scripts.canary")}</span>
              ) : null}
            </EnvLink>
          ))}
        </span>
      ),
    },
    {
      id: "count",
      header: t("scripts.handlers"),
      numeric: true,
      className: "w-28",
      cell: (h) => formatNumber((h.handlers ?? []).length),
    },
  ];
  return (
    <Section title={t("scripts.hooks")}>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="script-hooks"
          label={t("scripts.hooks")}
          columns={columns}
          rows={q.data?.hooks}
          loading={q.isPending}
          rowKey={(h) => h.hook}
          controls={false}
          empty={
            <p className="px-3 py-6 text-center text-muted-foreground">{t("scripts.no_hooks")}</p>
          }
        />
      )}
    </Section>
  );
}

const lines = (s: string) =>
  s
    .split("\n")
    .map((x) => x.trim())
    .filter(Boolean);

/** Script settings (a sheet: they are rarely changed and would crowd the list). */
function SettingsSheet({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const { project, env } = Route.useRouteContext();
  const settings = useOpQuery<Out<"script_settings.get">>(
    "script_settings.get",
    { env_id: env.id },
    { enabled: open },
  );
  const egress = useOpQuery<Out<"script_egress.get">>(
    "script_egress.get",
    { project_id: project.id },
    { enabled: open },
  );
  const saveRate = useOpMutation("script_settings.update", {
    onSuccess: () => toast.success(t("scripts.settings_saved")),
    onError: (e) => toast.error(e),
  });
  const saveEgress = useOpMutation("script_egress.update", {
    onSuccess: () => toast.success(t("scripts.settings_saved")),
    onError: (e) => toast.error(e),
  });
  const [rate, setRate] = useState<string | null>(null);
  const [allow, setAllow] = useState<string | null>(null);
  const [deny, setDeny] = useState<string | null>(null);
  // script_settings.update needs scripts:deploy, script_egress.update scripts:admin (the server checks the same)
  const rateWritable = can(project, "scripts:deploy");
  const egressWritable = can(project, "scripts:admin");

  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetPopup className="[--sheet-w:32rem]">
        <SheetHeader>
          <SheetTitle>{t("scripts.settings")}</SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-8">
          {(settings.isError || egress.isError) && (
            <QueryError error={settings.error ?? egress.error} className="" />
          )}
          <form
            className="flex flex-col gap-3"
            onSubmit={(e: FormEvent) => {
              e.preventDefault();
              const v = (rate ?? "").trim();
              saveRate.mutate({ env_id: env.id, capture_ok_rate: v === "" ? null : Number(v) });
            }}
          >
            <h3 className="text-section">{t("scripts.settings_env", { env: env.name })}</h3>
            <Field>
              <FieldLabel>{t("scripts.capture_rate")}</FieldLabel>
              <Input
                type="number"
                min={0}
                max={1}
                step={0.001}
                value={rate ?? String(settings.data?.capture_ok_rate ?? "")}
                onChange={(e) => setRate(e.target.value)}
                disabled={!rateWritable}
              />
              <FieldDescription>{t("scripts.capture_rate_body")}</FieldDescription>
            </Field>
            {rateWritable && (
              <div>
                <Button type="submit" variant="outline" size="sm" loading={saveRate.isPending}>
                  {t("common.save")}
                </Button>
              </div>
            )}
          </form>
          <form
            className="flex flex-col gap-3"
            onSubmit={(e: FormEvent) => {
              e.preventDefault();
              saveEgress.mutate({
                project_id: project.id,
                ...(allow !== null ? { allow_hosts: lines(allow) } : {}),
                ...(deny !== null ? { deny_hosts: lines(deny) } : {}),
              });
            }}
          >
            <h3 className="text-section">{t("scripts.settings_egress")}</h3>
            <Field className="w-full">
              <FieldLabel>{t("scripts.allow_hosts")}</FieldLabel>
              <Textarea
                rows={3}
                className="font-mono text-mono"
                value={allow ?? (egress.data?.allow_hosts ?? []).join("\n")}
                onChange={(e) => setAllow(e.target.value)}
                disabled={!egressWritable}
              />
            </Field>
            <Field className="w-full">
              <FieldLabel>{t("scripts.deny_hosts")}</FieldLabel>
              <Textarea
                rows={3}
                className="font-mono text-mono"
                value={deny ?? (egress.data?.deny_hosts ?? []).join("\n")}
                onChange={(e) => setDeny(e.target.value)}
                disabled={!egressWritable}
              />
              <FieldDescription>{t("scripts.hosts_body")}</FieldDescription>
            </Field>
            <div className="flex items-center gap-2 text-body">
              <Switch
                checked={!!egress.data?.block_private_network}
                disabled={!egressWritable || egress.isPending}
                onCheckedChange={(v) =>
                  saveEgress.mutate({ project_id: project.id, block_private_network: v })
                }
                aria-label={t("scripts.block_private")}
              />
              {t("scripts.block_private")}
            </div>
            {egressWritable && (
              <div>
                <Button type="submit" variant="outline" size="sm" loading={saveEgress.isPending}>
                  {t("common.save")}
                </Button>
              </div>
            )}
          </form>
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

function NewScript({ open, onOpenChange }: { open: boolean; onOpenChange: (o: boolean) => void }) {
  const { project } = Route.useRouteContext();
  const navigate = useNavigate();
  const base = useBase();
  const [name, setName] = useState("");
  const [slug, setSlug] = useState("");
  const [description, setDescription] = useState("");
  const [runtime, setRuntime] = useState<"js" | "external">("js");
  const create = useOpMutation<Script>("scripts.create", {
    onSuccess: (s) => {
      onOpenChange(false);
      void navigate({ href: `${base}/scripts/${s.slug}` });
    },
    onError: (e) => toast.error(e),
  });
  const autoSlug = name
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, "-")
    .replace(/^-+|-+$/g, "");

  function submit(e: FormEvent) {
    e.preventDefault();
    create.mutate({
      project_id: project.id,
      name,
      slug: slug || autoSlug,
      ...(description ? { description } : {}),
      ...(runtime === "external" ? { runtime } : {}),
    });
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("scripts.new")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("scripts.name")}</FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} required />
              {slug === "" && autoSlug !== "" && (
                <FieldDescription className="font-mono">{autoSlug}</FieldDescription>
              )}
            </Field>
            <Field>
              <FieldLabel>{t("scripts.runs")}</FieldLabel>
              <Tabs
                value={runtime}
                onValueChange={(v) => setRuntime(v === "external" ? "external" : "js")}
              >
                <TabsList variant="segmented" aria-label={t("scripts.runs")}>
                  <TabsTab value="js">
                    <FileCode2 aria-hidden />
                    {t("scripts.runs_js")}
                  </TabsTab>
                  <TabsTab value="external">
                    <Workflow aria-hidden />
                    {t("scripts.runs_external")}
                  </TabsTab>
                </TabsList>
              </Tabs>
            </Field>
            <OptionalFields>
              <OptionalField label={t("scripts.slug")}>
                <Field>
                  <FieldLabel>{t("scripts.slug")}</FieldLabel>
                  <Input
                    value={slug}
                    placeholder={autoSlug}
                    onChange={(e) => setSlug(e.target.value)}
                    pattern="[a-z0-9_-]+"
                    className="font-mono"
                  />
                  <FieldDescription>{t("scripts.slug_body")}</FieldDescription>
                </Field>
              </OptionalField>
              <OptionalField label={t("scripts.description_label")}>
                <Field>
                  <FieldLabel>{t("scripts.description_label")}</FieldLabel>
                  <Input value={description} onChange={(e) => setDescription(e.target.value)} />
                </Field>
              </OptionalField>
            </OptionalFields>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={create.isPending}>
              {t("scripts.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
