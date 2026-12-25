// /hooks (08 §2.5, 03 §6, §13): the hook registry of this env (sync and `.background` variants listed apart,
// R-5) with per-hook metrics, the hooks list (every hook point plus what live scripts register, `?tab=list`),
// circuit breakers (reset), registry reload, and the Elixir hook modules admin (build, load/unload on every node,
// dry-run test, delete), and the custom journey nodes scripts register (`?tab=nodes`).
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Download, FlaskConical, RotateCcw, Trash2, Upload } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { useUrlFilter } from "@/components/filter-bar";
import { NodeTypes } from "@/components/journeys/node-types";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { HooksList } from "@/components/scripts/hooks-list";
import {
  Json,
  JsonField,
  Page,
  PageHeader,
  parseJson,
  StatusBadge,
  When,
} from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { ActionRow, copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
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
import { invalidateOp, useOpMutation, useOpQuery } from "@/lib/api";
import { useOpAll } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { formatUs, type Out, parseHookId } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/hooks")({ component: HooksPage });

interface Handler {
  script?: string;
  priority?: number;
  stable?: { deployment_id?: string; version_key?: string } | null;
  canary?: { deployment_id?: string; rollout_bp?: number } | null;
  [k: string]: unknown;
}
interface HookEntry {
  hook: string;
  family?: string;
  variant?: string;
  handlers?: Handler[];
}
interface Stats {
  hooks?: Record<
    string,
    { counts?: Record<string, number>; p50?: Record<string, { p50_us?: number; samples?: number }> }
  >;
}
interface Breaker {
  deployment_id: string;
  hook: string;
  nodes?: Record<
    string,
    { state?: string; consecutive_failures?: number; open_for_ms?: number; window_calls?: number }
  >;
}

function HooksPage() {
  const { project } = Route.useRouteContext();
  const [tab, setTab] = useUrlFilter("tab");
  return (
    <Page>
      <PageHeader title={t("hooks.title")} />
      <Tabs
        value={tab ?? "registry"}
        onValueChange={(v: string) => setTab(v === "registry" ? undefined : v)}
      >
        <TabsList>
          <TabsTab value="registry">{t("hooks.registry")}</TabsTab>
          <TabsTab value="list">{t("hooks.list")}</TabsTab>
          <TabsTab value="breakers">{t("hooks.breakers")}</TabsTab>
          {can(project, "scripts:read") && <TabsTab value="elixir">{t("hooks.elixir")}</TabsTab>}
          {can(project, "messaging:read") && (
            <TabsTab value="nodes">{t("journeys.nodes_tab")}</TabsTab>
          )}
        </TabsList>
        <TabsPanel value="registry">
          <Registry />
        </TabsPanel>
        <TabsPanel value="list">
          <HooksList />
        </TabsPanel>
        <TabsPanel value="breakers">
          <Breakers />
        </TabsPanel>
        <TabsPanel value="nodes">
          <NodeTypes />
        </TabsPanel>
        <TabsPanel value="elixir">
          <ElixirHooks />
        </TabsPanel>
      </Tabs>
    </Page>
  );
}

function Registry() {
  const { project, env } = Route.useRouteContext();
  const qc = useQueryClient();
  const q = useOpQuery<{ version?: number; hooks?: HookEntry[] }>("script_handlers.list", {
    env_id: env.id,
  });
  const stats = useOpQuery<Stats>("script_handlers.stats", { env_id: env.id }, { staleTime: 0 });
  const reload = useOpMutation<{ version?: number; hooks?: number }>("script_handlers.reload", {
    onSuccess: async (r) => {
      await invalidateOp(qc, "script_handlers.list");
      toast.success(t("hooks.reloaded", { n: r.hooks ?? 0 }));
    },
    onError: (e) => toast.error(e),
  });
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data) return <Skeleton className="h-40 w-full" />;
  const hooks = q.data.hooks ?? [];
  const groups = [
    {
      label: t("hooks.sync"),
      none: t("hooks.none_sync"),
      rows: hooks.filter((h) => !parseHookId(h.hook).background),
    },
    {
      label: t("hooks.background"),
      none: t("hooks.none_background"),
      rows: hooks.filter((h) => parseHookId(h.hook).background),
    },
  ];
  return (
    <div className="flex flex-col gap-4">
      <div className="flex items-center justify-between">
        <p className="text-muted-foreground text-sm">
          {t("hooks.registry_version", { v: q.data.version ?? 0 })}
        </p>
        {can(project, "scripts:deploy") && (
          <Button
            variant="outline"
            loading={reload.isPending}
            onClick={() => reload.mutate({ env_id: env.id })}
          >
            {t("hooks.reload")}
          </Button>
        )}
      </div>
      {groups.map((g) =>
        g.rows.length === 0 ? (
          // an empty group is one line, not a card
          <p key={g.label} className="text-muted-foreground text-sm">
            {g.none}
          </p>
        ) : (
          <Card key={g.label}>
            <CardHeader>
              <CardTitle>{g.label}</CardTitle>
            </CardHeader>
            <CardPanel>
              <Table aria-label={g.label}>
                <TableHeader>
                  <TableRow>
                    <TableHead>{t("hooks.hook")}</TableHead>
                    <TableHead>{t("hooks.handlers")}</TableHead>
                    <TableHead>{t("hooks.counts")}</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {g.rows.map((h) => {
                    const s = stats.data?.hooks?.[h.hook];
                    return (
                      <ActionRow
                        key={h.hook}
                        menu={[copyAction("copy-name", t("menu.copy_name"), h.hook)]}
                      >
                        <TableCell className="font-mono text-xs">{h.hook}</TableCell>
                        <TableCell>
                          <ul className="flex flex-col gap-1 text-xs">
                            {(h.handlers ?? []).map((x) => {
                              const p50 = x.stable?.deployment_id
                                ? s?.p50?.[x.stable.deployment_id]?.p50_us
                                : undefined;
                              return (
                                <li key={x.script}>
                                  <code>{x.script}</code> · {t("hooks.priority")} {x.priority ?? 0}
                                  {x.canary && ` · ${t("hooks.has_canary")}`}
                                  {p50 !== undefined && ` · p50 ${formatUs(p50)}`}
                                </li>
                              );
                            })}
                          </ul>
                        </TableCell>
                        <TableCell className="text-xs">
                          {Object.entries(s?.counts ?? {})
                            .map(([k, n]) => `${k} ${formatNumber(n)}`)
                            .join(" · ") || "—"}
                        </TableCell>
                      </ActionRow>
                    );
                  })}
                </TableBody>
              </Table>
            </CardPanel>
          </Card>
        ),
      )}
    </div>
  );
}

function Breakers() {
  const { project, env } = Route.useRouteContext();
  const qc = useQueryClient();
  const q = useOpQuery<{ breakers?: Breaker[] }>(
    "script_breakers.list",
    { env_id: env.id },
    { staleTime: 0 },
  );
  const reset = useOpMutation("script_breakers.reset", {
    onSuccess: async () => {
      await invalidateOp(qc, "script_breakers.list");
      toast.success(t("hooks.breaker_reset"));
    },
    onError: (e) => toast.error(e),
  });
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data) return <Skeleton className="h-40 w-full" />;
  const rows = q.data.breakers ?? [];
  if (rows.length === 0)
    return <p className="text-muted-foreground text-sm">{t("hooks.no_breakers")}</p>;
  return (
    <Table aria-label={t("hooks.breakers")}>
      <TableHeader>
        <TableRow>
          <TableHead>{t("hooks.hook")}</TableHead>
          <TableHead>{t("hooks.deployment")}</TableHead>
          <TableHead>{t("hooks.nodes")}</TableHead>
          <TableHead>
            <span className="sr-only">{t("versions.actions")}</span>
          </TableHead>
        </TableRow>
      </TableHeader>
      <TableBody>
        {rows.map((b) => (
          <ActionRow
            key={`${b.deployment_id}-${b.hook}`}
            actions={[
              can(project, "scripts:deploy") && {
                id: "reset",
                label: t("hooks.reset"),
                icon: <RotateCcw aria-hidden />,
                onSelect: () =>
                  reset.mutate({ env_id: env.id, deployment_id: b.deployment_id, hook: b.hook }),
              },
            ]}
            menu={[
              copyAction("copy-name", t("menu.copy_name"), b.hook),
              copyAction("copy-id", t("menu.copy_id"), b.deployment_id),
            ]}
          >
            <TableCell className="font-mono text-xs">{b.hook}</TableCell>
            <TableCell className="font-mono text-xs">{b.deployment_id}</TableCell>
            <TableCell>
              <ul className="flex flex-col gap-1 text-xs">
                {Object.entries(b.nodes ?? {}).map(([node, n]) => (
                  <li key={node} className="flex items-center gap-2">
                    {node} <StatusBadge status={n.state} />
                    {t("hooks.failures", { n: n.consecutive_failures ?? 0 })}
                  </li>
                ))}
              </ul>
            </TableCell>
          </ActionRow>
        ))}
      </TableBody>
    </Table>
  );
}

type ElixirVersion = Out<"elixir_hooks.get">;

function ElixirHooks() {
  const { project, env } = Route.useRouteContext();
  const qc = useQueryClient();
  const q = useOpAll<Out<"elixir_hooks.list">>("elixir_hooks.list", {
    project_id: project.id,
    limit: 100,
  });
  const [creating, setCreating] = useState(false);
  const [testing, setTesting] = useState<ElixirVersion | null>(null);
  const done = (msg: string) => ({
    onSuccess: async () => {
      await invalidateOp(qc, "elixir_hooks.list");
      toast.success(msg);
    },
    onError: (e: unknown) => toast.error(e),
  });
  const load = useOpMutation("elixir_hooks.load", done(t("elixir.loaded")));
  const unload = useOpMutation("elixir_hooks.unload", done(t("elixir.unloaded")));
  const remove = useOpMutation("elixir_hooks.delete", done(t("elixir.deleted")));
  const admin = can(project, "scripts:deploy");

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  return (
    <div className="flex flex-col gap-4">
      <div className="flex items-center justify-between">
        <p className="text-muted-foreground text-sm">{t("elixir.body")}</p>
        {admin && <Button onClick={() => setCreating(true)}>{t("elixir.new")}</Button>}
      </div>
      {!q.data ? (
        <Skeleton className="h-40 w-full" />
      ) : (q.data.versions ?? []).length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("elixir.empty")}</p>
      ) : (
        <Table aria-label={t("hooks.elixir")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("elixir.slug")}</TableHead>
              <TableHead>#</TableHead>
              <TableHead>{t("versions.status")}</TableHead>
              <TableHead>{t("elixir.loaded_col")}</TableHead>
              <TableHead>{t("elixir.module")}</TableHead>
              <TableHead>{t("versions.created")}</TableHead>
              <TableHead>
                <span className="sr-only">{t("versions.actions")}</span>
              </TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {(q.data.versions ?? []).map((v) => (
              <ActionRow
                key={v.id}
                actions={[
                  v.status === "ready" && {
                    id: "test",
                    label: t("elixir.test"),
                    icon: <FlaskConical aria-hidden />,
                    onSelect: () => setTesting(v),
                  },
                  admin &&
                    v.status === "ready" &&
                    !v.loaded && {
                      id: "load",
                      label: t("elixir.load"),
                      icon: <Upload aria-hidden />,
                      onSelect: () => load.mutate({ project_id: project.id, id: v.id }),
                    },
                  admin &&
                    !!v.loaded && {
                      id: "unload",
                      label: t("elixir.unload"),
                      icon: <Download aria-hidden />,
                      onSelect: () => unload.mutate({ project_id: project.id, id: v.id }),
                    },
                  admin &&
                    !v.loaded && {
                      id: "delete",
                      label: t("elixir.delete"),
                      icon: <Trash2 aria-hidden />,
                      destructive: true,
                      confirm: {
                        title: t("elixir.delete_title", { name: `${v.slug} v${v.number}` }),
                        description: t("elixir.delete_body"),
                      },
                      onSelect: () => remove.mutate({ project_id: project.id, id: v.id }),
                    },
                ]}
                menu={[
                  copyAction("copy-name", t("menu.copy_name"), v.slug ?? ""),
                  copyAction("copy-id", t("menu.copy_id"), v.id ?? ""),
                ]}
              >
                <TableCell className="font-mono text-xs">{v.slug}</TableCell>
                <TableCell>v{v.number}</TableCell>
                <TableCell>
                  <StatusBadge status={v.status} />
                </TableCell>
                <TableCell>{v.loaded ? t("elixir.yes") : t("elixir.no")}</TableCell>
                <TableCell className="max-w-56 truncate font-mono text-xs">
                  {v.elixir_module}
                </TableCell>
                <TableCell>
                  <When at={v.created_at} />
                </TableCell>
              </ActionRow>
            ))}
          </TableBody>
        </Table>
      )}
      <NewElixirHook open={creating} onOpenChange={setCreating} />
      {testing && (
        <TestElixirHook version={testing} envId={env.id} onClose={() => setTesting(null)} />
      )}
    </div>
  );
}

function NewElixirHook({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const { project } = Route.useRouteContext();
  const qc = useQueryClient();
  const [slug, setSlug] = useState("");
  const [file, setFile] = useState("hooks.ex");
  const [source, setSource] = useState(
    'defmodule Hooks do\n  def handle("crash.report", _ctx), do: %{priority: 1}\nend\n',
  );
  const [message, setMessage] = useState("");
  const [result, setResult] = useState<ElixirVersion | null>(null);
  const create = useOpMutation<ElixirVersion>("elixir_hooks.create", {
    onSuccess: async (v) => {
      setResult(v);
      await invalidateOp(qc, "elixir_hooks.list");
      if (v.status === "ready") {
        toast.success(t("elixir.built", { n: v.number ?? 0 }));
        onOpenChange(false);
      }
    },
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    setResult(null);
    create.mutate({
      project_id: project.id,
      slug,
      files: { [file]: source },
      ...(message ? { message } : {}),
    });
  }
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-3xl">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("elixir.new")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-3">
            <Field>
              <FieldLabel>{t("elixir.slug")}</FieldLabel>
              <Input value={slug} onChange={(e) => setSlug(e.target.value)} required />
            </Field>
            <Field className="w-full">
              <FieldLabel>{t("elixir.source")}</FieldLabel>
              <Textarea
                className="w-full font-mono text-xs"
                rows={14}
                value={source}
                onChange={(e) => setSource(e.target.value)}
                spellCheck={false}
              />
            </Field>
            <OptionalFields>
              <OptionalField label={t("elixir.file")}>
                <Field>
                  <FieldLabel>{t("elixir.file")}</FieldLabel>
                  <Input value={file} onChange={(e) => setFile(e.target.value)} required />
                </Field>
              </OptionalField>
              <OptionalField label={t("editor.message")}>
                <Field className="w-full">
                  <FieldLabel>{t("editor.message")}</FieldLabel>
                  <Input value={message} onChange={(e) => setMessage(e.target.value)} />
                </Field>
              </OptionalField>
            </OptionalFields>
            {result && result.status !== "ready" && <Json value={result.diagnostics ?? []} />}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={create.isPending}>
              {t("elixir.build")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

function TestElixirHook({
  version,
  envId,
  onClose,
}: {
  version: ElixirVersion;
  envId: string;
  onClose: () => void;
}) {
  const hooks = ((version.manifest as { hooks?: { id?: string }[] })?.hooks ?? [])
    .map((h) => h.id)
    .filter(Boolean) as string[];
  const [hook, setHook] = useState(hooks[0] ?? "");
  const [ctx, setCtx] = useState("{}");
  const [err, setErr] = useState<string | null>(null);
  const run = useOpMutation<Out<"elixir_hooks.test">>("elixir_hooks.test");
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-2xl">
        <DialogHeader>
          <DialogTitle>{t("elixir.test_title", { slug: version.slug ?? "" })}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-3">
          <Field className="w-full">
            <FieldLabel>{t("test.hook")}</FieldLabel>
            <Input value={hook} onChange={(e) => setHook(e.target.value)} required />
          </Field>
          <JsonField label={t("elixir.ctx")} value={ctx} onChange={setCtx} error={err} />
          {run.isError && <ErrorFix error={run.error} className="text-sm" />}
          {run.data && (
            <div className="flex flex-col gap-2 text-sm">
              <p className="flex items-center gap-2">
                <StatusBadge status={run.data.status} /> {formatUs(run.data.duration_us)}
              </p>
              <Json value={{ result: run.data.result, error: run.data.error }} />
              {(run.data.would_do ?? []).length > 0 && <Json value={run.data.would_do} />}
              {(run.data.logs ?? []).length > 0 && <Json value={run.data.logs} />}
            </div>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="outline" />}>{t("common.close")}</DialogClose>
          <Button
            loading={run.isPending}
            onClick={() => {
              const p = parseJson(ctx, {});
              if (!p.ok) return setErr(p.error);
              setErr(null);
              run.mutate({ env_id: envId, id: version.id, hook, ctx: p.value });
            }}
          >
            {t("test.run")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
