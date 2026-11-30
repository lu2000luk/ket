// `/groups` (08 §2.5, 02 §7.3): B2B group analytics. The project's group types as tabs (groups.list_types,
// `?type=`, display names editable with groups.update_type), the chosen type's groups by last activity on the house
// DataGrid (groups.list: key search, group-property filters, paging) and the type's property keys
// (groups.property_definitions).
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Pencil } from "lucide-react";
import { type FormEvent, useDeferredValue, useState } from "react";
import { LoadMore } from "@/components/data/parts";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { type Column, DataGrid } from "@/components/data-grid";
import { useUrlFilter } from "@/components/filter-bar";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Page, PageHeader, Section } from "@/components/page";
import { EmptyState, NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { Ago } from "@/components/time";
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
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { type Rule, showValue, useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/groups/")({ component: Groups });

interface GroupType {
  name: string;
  index: number;
  display_name?: string | null;
  display_name_plural?: string | null;
}

interface GroupRow {
  group_type: string;
  group_key: string;
  first_seen: string;
  last_seen: string;
  event_count: number;
  users: number;
  properties: Record<string, unknown>;
}

interface PropDef {
  key: string;
  type: string;
  groups: number;
}

const summary = (p: Record<string, unknown>) =>
  Object.entries(p)
    .map(([k, v]) => `${k}=${showValue(v)}`)
    .join(" · ");

function Groups() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const navigate = useNavigate();
  const allowed = can(project, "users:read");
  const types = useOpQuery<{ group_types: GroupType[] }>(
    "groups.list_types",
    { env_id: env.id },
    { enabled: allowed },
  );
  const [chosen, setChosen] = useUrlFilter("type");
  const [search, setSearch] = useState("");
  const [rules, setRules] = useState<Rule[]>([]);
  const [renaming, setRenaming] = useState(false);
  const list = types.data?.group_types ?? [];
  const type = list.find((x) => x.name === chosen) ?? list[0];
  const s = useDeferredValue(search.trim());
  const properties = completeRules(rules).map((r) => ({ prop: r.prop, op: r.op, value: r.value }));
  const q = useOpPages<{ groups: GroupRow[]; next?: string | null }>(
    "groups.list",
    {
      env_id: env.id,
      group_type: type?.name ?? "",
      limit: 100,
      ...(s ? { search: s } : {}),
      ...(properties.length ? { properties } : {}),
    },
    { enabled: allowed && !!type, staleTime: 0 },
  );
  const defs = useOpQuery<PropDef[]>(
    "groups.property_definitions",
    { env_id: env.id, group_type: type?.name ?? "" },
    { enabled: allowed && !!type },
  );
  if (!allowed) return <NoAccess />;
  if (types.isError) return <QueryError error={types.error} retry={() => types.refetch()} />;
  if (types.isPending) return <PageSkeleton />;
  const rows = q.data?.pages.flatMap((p) => p.groups);
  const label = (g: GroupType) => g.display_name_plural || g.display_name || g.name;
  const href = (g: GroupRow) =>
    `${base}/groups/${encodeURIComponent(g.group_type)}/${encodeURIComponent(g.group_key)}`;
  const narrowed = !!s || properties.length > 0;

  const columns: Column<GroupRow>[] = [
    {
      id: "key",
      header: t("groups.key"),
      title: (g) => g.group_key,
      className: "w-auto max-w-72",
      cell: (g) => (
        <Link
          to={href(g) as "/"}
          className="rounded-sm font-mono text-mono hover:underline focus-visible:outline-2 focus-visible:outline-ring"
        >
          {g.group_key}
        </Link>
      ),
    },
    {
      id: "properties",
      header: t("user.properties"),
      title: (g) => summary(g.properties),
      className: "w-full max-w-0",
      cell: (g) => (
        <span className="font-mono font-normal text-mono text-muted-foreground">
          {summary(g.properties) || "—"}
        </span>
      ),
    },
    { id: "users", header: t("groups.users"), numeric: true, cell: (g) => formatNumber(g.users) },
    {
      id: "events",
      header: t("users.events"),
      numeric: true,
      cell: (g) => formatNumber(g.event_count),
    },
    {
      id: "first_seen",
      header: t("users.first_seen"),
      defaultHidden: true,
      cell: (g) => <Ago iso={g.first_seen} />,
    },
    { id: "last_seen", header: t("users.last_seen"), cell: (g) => <Ago iso={g.last_seen} /> },
  ];
  const defColumns: Column<PropDef>[] = [
    {
      id: "key",
      header: t("props.key"),
      title: (d) => d.key,
      cell: (d) => <span className="font-mono text-mono">{d.key}</span>,
    },
    {
      id: "type",
      header: t("props.type"),
      cell: (d) => <span className="font-mono text-mono">{d.type}</span>,
    },
    {
      id: "groups",
      header: t("groups.with_key"),
      numeric: true,
      cell: (d) => formatNumber(d.groups),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("groups.title")}
        actions={
          type &&
          can(project, "users:write") && (
            <Button variant="outline" onClick={() => setRenaming(true)}>
              <Pencil aria-hidden />
              {t("groups.rename")}
            </Button>
          )
        }
      />
      {!type ? (
        <EmptyState
          title={t("groups.no_types_title")}
          description={t("groups.no_types")}
          action={
            <Button
              size="sm"
              variant="outline"
              render={<Link to={`${base}/settings/ingest` as "/"} />}
            >
              {t("overview.setup_ingest")}
            </Button>
          }
        />
      ) : (
        <>
          {list.length > 1 && (
            <Tabs
              value={type.name}
              onValueChange={(v) => {
                setChosen(v === list[0].name ? undefined : String(v));
                setRules([]);
              }}
            >
              <TabsList variant="underline" aria-label={t("groups.type")} className="border-b">
                {list.map((g) => (
                  <TabsTab key={g.name} value={g.name}>
                    {label(g)}
                  </TabsTab>
                ))}
              </TabsList>
            </Tabs>
          )}
          {q.isError ? (
            <QueryError error={q.error} retry={() => q.refetch()} className="" />
          ) : (
            <DataGrid
              id="groups"
              label={label(type)}
              columns={columns}
              rows={q.isPending ? undefined : rows}
              rowKey={(g) => g.group_key}
              loading={q.isPending}
              onOpen={(g) => void navigate({ href: href(g) })}
              toolbar={
                <div className="flex min-w-0 flex-1 flex-col gap-2">
                  <Input
                    type="search"
                    size="sm"
                    aria-label={t("groups.search")}
                    placeholder={t("groups.search")}
                    className="max-w-xs"
                    value={search}
                    onChange={(e) => setSearch(e.target.value)}
                  />
                  <RulesEditor
                    label={t("groups.filters")}
                    rules={rules}
                    onChange={setRules}
                    scopes={["group"]}
                  />
                </div>
              }
              empty={
                <EmptyState
                  variant={narrowed ? "no-results" : "first-run"}
                  title={t("groups.empty")}
                  description={narrowed ? t("groups.empty_filtered") : t("groups.empty_body")}
                />
              }
              footer={<LoadMore q={q} />}
            />
          )}
          <Section title={t("groups.property_keys")} description={t("groups.property_keys_body")}>
            {defs.isError ? (
              <QueryError error={defs.error} retry={() => defs.refetch()} className="" />
            ) : (
              <DataGrid
                id="group-property-keys"
                controls={false}
                label={t("groups.property_keys")}
                columns={defColumns}
                rows={defs.data}
                rowKey={(d) => d.key}
                loading={defs.isPending}
                maxHeight="24rem"
                empty={<EmptyState title={t("groups.no_property_keys")} />}
              />
            )}
          </Section>
          {renaming && (
            <RenameDialog projectId={project.id} type={type} onClose={() => setRenaming(false)} />
          )}
        </>
      )}
    </Page>
  );
}

function RenameDialog({
  projectId,
  type,
  onClose,
}: {
  projectId: string;
  type: GroupType;
  onClose: () => void;
}) {
  const [error, setError] = useState<string | null>(null);
  const save = useOpMutation("groups.update_type", {
    onSuccess: () => {
      toast.success(t("groups.renamed"));
      onClose();
    },
    onError: (e) => setError(errorMessage(e)),
  });
  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    save.mutate({
      project_id: projectId,
      group_type: type.name,
      display_name: String(f.get("display_name") ?? ""),
      display_name_plural: String(f.get("display_name_plural") ?? ""),
    });
  }
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-md">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("groups.rename_title", { type: type.name })}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("groups.display_name")}</FieldLabel>
              <Input
                name="display_name"
                defaultValue={type.display_name ?? ""}
                placeholder="Company"
              />
            </Field>
            <OptionalFields>
              <OptionalField
                label={t("groups.display_name_plural")}
                set={!!type.display_name_plural}
              >
                <Field>
                  <FieldLabel>{t("groups.display_name_plural")}</FieldLabel>
                  <Input
                    name="display_name_plural"
                    defaultValue={type.display_name_plural ?? ""}
                    placeholder="Companies"
                  />
                </Field>
              </OptionalField>
            </OptionalFields>
            {error && (
              <p role="alert" className="text-body text-destructive-foreground">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={save.isPending}>
              {t("common.save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
