// Flags list (08 §2.5 `/flags`): the project's flags with their state in every env (matrix), the kill switch for
// this env, search, archived flags, remote config (json flags, 05 §9) and the stale report (05 §7.2).

import { useInfiniteQuery, useQueries } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Plus } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Choice } from "@/components/flags/choice";
import { useToggle } from "@/components/flags/use-flag";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge, toneFromVariant } from "@/components/status-badge";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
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
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import {
  defaultVariants,
  type EnvFlag,
  FLAG_KEY,
  parseIds,
  VALUE_TYPES,
  type ValueType,
} from "@/lib/flags";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

type View = "all" | "config" | "stale";
const VIEWS: View[] = ["all", "config", "stale"];

export const Route = createFileRoute("/$org/$project/$env/flags/")({
  validateSearch: (s: Record<string, unknown>): { view?: View } =>
    VIEWS.includes(s.view as View) && s.view !== "all" ? { view: s.view as View } : {},
  component: FlagsPage,
});

interface Stale {
  key: string;
  status: string;
  lifecycle: string;
  exposures_30d: number;
  dominant_variant: string | null;
  last_change_at: string;
  code_refs: number;
  safe_to_archive: boolean;
  no_data: boolean;
}

const STATUSES = ["new", "active", "launched", "inactive", "expired", "stale"] as const;
const statusVariant = (s: string) =>
  s === "stale" || s === "expired" ? "warning" : s === "launched" ? "success" : "secondary";

function FlagsPage() {
  const { project } = Route.useRouteContext();
  const { view = "all" } = Route.useSearch();
  const navigate = useNavigate();
  const [create, setCreate] = useState(false);

  return (
    <Page>
      <PageHeader
        title={t("flags.title")}
        actions={
          can(project, "flags:write") && (
            <Button className="ms-auto" onClick={() => setCreate(true)}>
              <Plus aria-hidden />
              {t("flags.new")}
            </Button>
          )
        }
      />
      <Tabs
        value={view}
        onValueChange={(v) =>
          void navigate({ to: ".", search: v === "all" ? {} : { view: v as View } })
        }
      >
        <TabsList aria-label={t("flags.views")}>
          <TabsTab value="all">{t("flags.view_all")}</TabsTab>
          <TabsTab value="config">{t("flags.view_config")}</TabsTab>
          <TabsTab value="stale">{t("flags.view_stale")}</TabsTab>
        </TabsList>
      </Tabs>
      {view === "stale" ? <StaleReport /> : <FlagList configOnly={view === "config"} />}
      <CreateDialog open={create} onOpenChange={setCreate} />
    </Page>
  );
}

function FlagList({ configOnly }: { configOnly: boolean }) {
  const { org, project, env } = Route.useRouteContext();
  const api = useApi();
  const [search, setSearch] = useState("");
  const [archived, setArchived] = useState(false);
  const toggle = useToggle(env.id);
  const canWrite = can(project, "flags:write");
  const input = { env_id: env.id, limit: 200, ...(archived ? { archived: true } : {}) };

  const list = useInfiniteQuery({
    queryKey: ["flags.list", input, "pages"],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ flags: EnvFlag[]; next: string | null }>(
        "flags.list",
        { ...input, ...(pageParam ? { after: pageParam } : {}) },
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
  });
  // shortcut: the other envs' column shows their first 200 flags; page them too once projects get that big
  const others = project.environments.filter((e) => e.id !== env.id);
  const matrix = useQueries({
    queries: others.map((e) =>
      opQuery<{ flags: EnvFlag[] }>(api, "flags.list", { env_id: e.id, limit: 200 }),
    ),
  });
  const stale = useOpQuery<{ flags: Stale[] }>("flags.stale_report", { project_id: project.id });
  const status = new Map((stale.data?.flags ?? []).map((s) => [s.key, s.status]));

  const needle = search.trim().toLowerCase();
  const flags = (list.data?.pages.flatMap((p) => p.flags) ?? []).filter(
    (f) =>
      (!configOnly || f.value_type === "json") &&
      (needle === "" ||
        f.key.includes(needle) ||
        f.name?.toLowerCase().includes(needle) ||
        f.tags?.some((x) => x.toLowerCase().includes(needle))),
  );
  const base = `/${org.slug}/${project.slug}/${env.slug}/flags`;
  const statusOf = (f: EnvFlag) => (f.archived_at ? "archived" : status.get(f.key));
  const onOff = (on: boolean) => (
    <StatusBadge tone={on ? "success" : "neutral"} label={on ? t("flags.on") : t("flags.off")} />
  );

  const columns: Column<EnvFlag>[] = [
    {
      id: "flag",
      header: t("flags.flag"),
      title: (f) => f.name || f.key,
      cell: (f) => (
        <Link
          to={`${base}/${encodeURIComponent(f.key)}` as "/"}
          className="flex min-w-0 flex-col outline-none hover:underline focus-visible:underline"
        >
          <span className="truncate font-medium">{f.name || f.key}</span>
          <span className="truncate font-mono text-muted-foreground text-xs" title={f.key}>
            {f.key}
          </span>
        </Link>
      ),
    },
    {
      id: "type",
      header: t("flags.type"),
      cell: (f) => <Badge variant="outline">{t(`flags.type_${f.value_type}` as MessageKey)}</Badge>,
    },
    // columns no row has a value for are left out
    ...(flags.some(statusOf)
      ? [
          {
            id: "status",
            header: t("flags.status"),
            cell: (f: EnvFlag) => {
              const st = statusOf(f);
              return st ? (
                <StatusBadge
                  tone={toneFromVariant(st === "archived" ? "warning" : statusVariant(st))}
                  label={t(
                    `flags.${st === "archived" ? "archived" : `status_${st}`}` as MessageKey,
                  )}
                />
              ) : null;
            },
          },
        ]
      : []),
    {
      id: "env",
      header: env.name,
      hideable: false,
      cell: (f) => {
        const pending = toggle.isPending && toggle.variables?.key === f.key;
        return (
          <Switch
            aria-label={t("flags.toggle_in", { key: f.key, env: env.name })}
            checked={pending ? !!toggle.variables?.enabled : f.enabled}
            disabled={!canWrite || !!f.archived_at || pending}
            onCheckedChange={(enabled) => toggle.mutate({ env_id: env.id, key: f.key, enabled })}
          />
        );
      },
    },
    ...others.map((e, i) => ({
      id: `env-${e.id}`,
      header: e.name,
      cell: (f: EnvFlag) => {
        const s = matrix[i].data?.flags.find((x) => x.key === f.key);
        return s ? onOff(s.enabled) : <span className="text-muted-foreground">—</span>;
      },
    })),
    ...(flags.some((f) => f.tags?.length)
      ? [
          {
            id: "tags",
            header: t("flags.tags"),
            cell: (f: EnvFlag) => (
              <div className="flex max-w-60 flex-wrap gap-1">
                {f.tags?.map((x) => (
                  <Badge key={x} variant="secondary" className="max-w-40" title={x}>
                    <span className="truncate">{x}</span>
                  </Badge>
                ))}
              </div>
            ),
          },
        ]
      : []),
  ];

  return (
    <div className="flex flex-col gap-3">
      {list.isError ? (
        <QueryError error={list.error} retry={() => list.refetch()} />
      ) : (
        <DataGrid
          id="flags"
          label={configOnly ? t("flags.view_config") : t("flags.title")}
          columns={columns}
          rows={list.isPending ? undefined : flags}
          rowKey={(f) => f.key}
          loading={list.isPending}
          toolbar={
            <>
              <Input
                type="search"
                aria-label={t("flags.search")}
                placeholder={t("flags.search")}
                className="max-w-sm"
                value={search}
                onChange={(e) => setSearch(e.target.value)}
              />
              <Label className="flex items-center gap-2">
                <Switch checked={archived} onCheckedChange={setArchived} />
                {t("flags.show_archived")}
              </Label>
            </>
          }
          empty={
            <EmptyState
              variant={needle ? "no-results" : "first-run"}
              title={
                needle
                  ? t("flags.none_match")
                  : configOnly
                    ? t("flags.no_configs")
                    : t("flags.none")
              }
            />
          }
        />
      )}
      {list.hasNextPage && (
        <div>
          <Button
            variant="outline"
            size="sm"
            loading={list.isFetchingNextPage}
            onClick={() => list.fetchNextPage()}
          >
            {t("flags.load_more")}
          </Button>
        </div>
      )}
    </div>
  );
}

function StaleReport() {
  const { org, project, env } = Route.useRouteContext();
  const [filter, setFilter] = useState<"all" | (typeof STATUSES)[number]>("stale");
  const [archive, setArchive] = useState<string | null>(null);
  const q = useOpQuery<{ flags: Stale[] }>("flags.stale_report", {
    project_id: project.id,
    ...(filter === "all" ? {} : { status: filter }),
  });
  const archiveOp = useOpMutation("flags.archive", {
    onSuccess: () => {
      toast.success(t("flags.archived_done"));
      setArchive(null);
    },
  });
  const base = `/${org.slug}/${project.slug}/${env.slug}/flags`;
  const canWrite = can(project, "flags:write");

  return (
    <div className="flex flex-col gap-3">
      <div className="flex items-center gap-3">
        <p className="text-muted-foreground text-sm">{t("flags.stale_help")}</p>
        <Choice
          label={t("flags.status_filter")}
          className="ms-auto max-w-48"
          value={filter}
          options={[
            ["all", t("flags.status_all")],
            ...STATUSES.map((s): [(typeof STATUSES)[number], string] => [
              s,
              t(`flags.status_${s}` as MessageKey),
            ]),
          ]}
          onChange={setFilter}
        />
      </div>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.isPending ? (
        <Skeleton className="h-48 w-full" />
      ) : q.data.flags.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("flags.stale_none")}</p>
      ) : (
        <Table aria-label={t("flags.view_stale")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("flags.flag")}</TableHead>
              <TableHead>{t("flags.status")}</TableHead>
              <TableHead>{t("flags.lifecycle")}</TableHead>
              <TableHead className="text-end">{t("flags.exposures_30d")}</TableHead>
              <TableHead>{t("flags.dominant")}</TableHead>
              <TableHead>{t("flags.last_change")}</TableHead>
              <TableHead className="text-end">{t("flags.code_refs")}</TableHead>
              <TableHead />
            </TableRow>
          </TableHeader>
          <TableBody>
            {q.data.flags.map((s) => (
              <TableRow key={s.key}>
                <TableCell>
                  <Link
                    to={`${base}/${encodeURIComponent(s.key)}/usage` as "/"}
                    className="font-mono hover:underline"
                  >
                    {s.key}
                  </Link>
                </TableCell>
                <TableCell>
                  <Badge variant={statusVariant(s.status)}>
                    {t(`flags.status_${s.status}` as MessageKey)}
                  </Badge>
                  {s.no_data && (
                    <span className="ms-2 text-muted-foreground text-xs">{t("flags.no_data")}</span>
                  )}
                </TableCell>
                <TableCell>{t(`flags.${s.lifecycle}` as MessageKey)}</TableCell>
                <TableCell className="text-end tabular-nums">
                  {formatNumber(s.exposures_30d)}
                </TableCell>
                <TableCell className="font-mono">{s.dominant_variant ?? "—"}</TableCell>
                <TableCell className="text-xs">{formatDateTime(s.last_change_at)}</TableCell>
                <TableCell className="text-end tabular-nums">{s.code_refs}</TableCell>
                <TableCell>
                  {s.safe_to_archive && (
                    <Badge variant="success">{t("flags.safe_to_archive")}</Badge>
                  )}
                  {canWrite && (
                    <Button
                      size="xs"
                      variant="ghost"
                      className="ms-2"
                      aria-label={t("flags.archive_key", { key: s.key })}
                      onClick={() => setArchive(s.key)}
                    >
                      {t("flags.archive")}
                    </Button>
                  )}
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
      <AlertDialog open={archive !== null} onOpenChange={(o) => !o && setArchive(null)}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>{t("flags.archive_title", { key: archive ?? "" })}</AlertDialogTitle>
            <AlertDialogDescription>{t("flags.archive_help")}</AlertDialogDescription>
          </AlertDialogHeader>
          {archiveOp.isError && (
            <p role="alert" className="px-6 text-destructive-foreground text-sm">
              {errorMessage(archiveOp.error)}
            </p>
          )}
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant="destructive"
              loading={archiveOp.isPending}
              onClick={() => archive && archiveOp.mutate({ project_id: project.id, key: archive })}
            >
              {t("flags.archive")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </div>
  );
}

const slug = (name: string) =>
  name
    .toLowerCase()
    .replace(/[^a-z0-9_.-]+/g, "-")
    .replace(/^[^a-z0-9]+/, "")
    .replace(/-+$/, "")
    .slice(0, 100);

function CreateDialog({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const { org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const [name, setName] = useState("");
  const [key, setKey] = useState("");
  const [keyEdited, setKeyEdited] = useState(false);
  const [type, setType] = useState<ValueType>("boolean");
  const [description, setDescription] = useState("");
  const [members, setMembers] = useState("small\nmedium\nlarge");
  const [permanent, setPermanent] = useState(false);
  const [clientVisible, setClientVisible] = useState(true);

  const create = useOpMutation<{ key: string }>("flags.create", {
    onSuccess: (f) => {
      onOpenChange(false);
      toast.success(t("flags.created", { key: f.key }));
      void navigate({
        href: `/${org.slug}/${project.slug}/${env.slug}/flags/${encodeURIComponent(f.key)}`,
      });
    },
  });
  const enumValues = parseIds(members);
  const effectiveKey = keyEdited ? key : slug(name);
  // A name that derives no valid key (e.g. "日本語") opens the Key field so the disabled Create has a visible cause.
  const keyInvalid = name.trim() !== "" && !FLAG_KEY.test(effectiveKey);
  const ok =
    name.trim() !== "" && FLAG_KEY.test(effectiveKey) && (type !== "enum" || enumValues.length > 0);

  function submit() {
    const variants = defaultVariants(type, enumValues);
    create.mutate({
      project_id: project.id,
      key: effectiveKey,
      name: name.trim(),
      value_type: type,
      ...(description ? { description } : {}),
      ...(variants ? { variants } : {}),
      ...(type === "enum" ? { enum_values: enumValues } : {}),
      lifecycle: permanent ? "permanent" : "temporary",
      client_visible: clientVisible,
    });
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-lg">
        <DialogHeader>
          <DialogTitle>{t("flags.new")}</DialogTitle>
          <DialogDescription>{t("flags.new_body")}</DialogDescription>
        </DialogHeader>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (ok) submit();
          }}
        >
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("flags.name")}</FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} autoFocus />
              {!keyEdited && effectiveKey !== "" && (
                <FieldDescription className="font-mono">{effectiveKey}</FieldDescription>
              )}
            </Field>
            <Field>
              <FieldLabel>{t("flags.type")}</FieldLabel>
              <Choice
                label={t("flags.type")}
                value={type}
                options={VALUE_TYPES.map((v) => [v, t(`flags.type_${v}` as MessageKey)])}
                onChange={setType}
              />
              {/* the other types say it in their name */}
              {type === "json" && <FieldDescription>{t("flags.type_json_help")}</FieldDescription>}
            </Field>
            {type === "enum" && (
              <Field>
                <FieldLabel>{t("flags.enum_members")}</FieldLabel>
                <Textarea
                  className="font-mono"
                  rows={3}
                  value={members}
                  onChange={(e) => setMembers(e.target.value)}
                />
                <FieldDescription>{t("flags.enum_members_help")}</FieldDescription>
              </Field>
            )}
            <OptionalFields>
              <OptionalField label={t("flags.key")} set={keyInvalid}>
                <Field>
                  <FieldLabel>{t("flags.key")}</FieldLabel>
                  <Input
                    className="font-mono"
                    value={effectiveKey}
                    aria-invalid={keyInvalid || undefined}
                    onChange={(e) => {
                      setKeyEdited(true);
                      setKey(e.target.value);
                    }}
                  />
                  <FieldDescription>{t("flags.key_help")}</FieldDescription>
                </Field>
              </OptionalField>
              <OptionalField label={t("flags.description")}>
                <Field>
                  <FieldLabel>{t("flags.description")}</FieldLabel>
                  <Textarea
                    rows={2}
                    value={description}
                    onChange={(e) => setDescription(e.target.value)}
                  />
                </Field>
              </OptionalField>
              <OptionalField label={t("flags.permanent_flag")} onOpen={() => setPermanent(true)}>
                <Label className="flex items-center gap-2">
                  <Switch checked={permanent} onCheckedChange={setPermanent} />
                  {t("flags.permanent_flag")}
                </Label>
              </OptionalField>
              <OptionalField label={t("flags.server_only")} onOpen={() => setClientVisible(false)}>
                <Label className="flex items-center gap-2">
                  <Switch checked={clientVisible} onCheckedChange={setClientVisible} />
                  {t("flags.client_visible")}
                </Label>
              </OptionalField>
            </OptionalFields>
            {create.isError && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {errorMessage(create.error)}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ok} loading={create.isPending}>
              {t("flags.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
