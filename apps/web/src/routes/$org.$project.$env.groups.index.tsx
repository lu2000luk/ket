// `/groups` (08 §2.5, 02 §7.3): B2B group analytics. The project's group types (groups.list_types, display names
// editable with groups.update_type), the chosen type's groups by last activity (groups.list: key search, group
// property filters, paging) and the type's property keys (groups.property_definitions).
import { createFileRoute, Link } from "@tanstack/react-router";
import { Pencil } from "lucide-react";
import { type FormEvent, useDeferredValue, useState } from "react";
import { Choice, LoadMore, PageHeader } from "@/components/data/parts";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { NoAccess, QueryError } from "@/components/states";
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
import { useOpMutation, useOpQuery } from "@/lib/api";
import { type Rule, showValue, useOpPages } from "@/lib/data";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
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

function Groups() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const allowed = can(project, "users:read");
  const types = useOpQuery<{ group_types: GroupType[] }>(
    "groups.list_types",
    { env_id: env.id },
    { enabled: allowed },
  );
  const [chosen, setChosen] = useState("");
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
  const defs = useOpQuery<{ key: string; type: string; groups: number }[]>(
    "groups.property_definitions",
    { env_id: env.id, group_type: type?.name ?? "" },
    { enabled: allowed && !!type },
  );
  if (!allowed) return <NoAccess />;
  if (types.isError) return <QueryError error={types.error} retry={() => types.refetch()} />;
  const rows = q.data?.pages.flatMap((p) => p.groups) ?? [];
  const label = (g: GroupType) => g.display_name_plural || g.display_name || g.name;

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader
        title={t("groups.title")}
        actions={
          type && (
            <>
              <Choice
                label={t("groups.type")}
                value={type.name}
                onChange={setChosen}
                options={list.map((g) => ({ value: g.name, label: label(g) }))}
              />
              {can(project, "users:write") && (
                <Button variant="outline" onClick={() => setRenaming(true)}>
                  <Pencil aria-hidden />
                  {t("groups.rename")}
                </Button>
              )}
            </>
          )
        }
      />
      {types.isPending ? (
        <Skeleton className="h-48 w-full" />
      ) : !type ? (
        <p className="text-muted-foreground text-sm">{t("groups.no_types")}</p>
      ) : (
        <>
          <Card>
            <CardPanel className="flex flex-col gap-4">
              <Field className="max-w-md">
                <FieldLabel>{t("groups.search")}</FieldLabel>
                <Input type="search" value={search} onChange={(e) => setSearch(e.target.value)} />
              </Field>
              <RulesEditor
                label={t("groups.filters")}
                rules={rules}
                onChange={setRules}
                scopes={["group"]}
              />
            </CardPanel>
          </Card>
          {q.isPending ? (
            <Skeleton className="h-48 w-full" />
          ) : q.isError ? (
            <QueryError error={q.error} retry={() => q.refetch()} />
          ) : rows.length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("groups.empty")}</p>
          ) : (
            <Table aria-label={label(type)}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("groups.key")}</TableHead>
                  <TableHead>{t("users.last_seen")}</TableHead>
                  <TableHead className="text-end">{t("users.events")}</TableHead>
                  <TableHead className="text-end">{t("groups.users")}</TableHead>
                  <TableHead>{t("user.properties")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {rows.map((g) => (
                  <TableRow key={g.group_key}>
                    <TableCell className="font-mono">
                      <Link
                        to={
                          `${base}/groups/${encodeURIComponent(type.name)}/${encodeURIComponent(g.group_key)}` as "/"
                        }
                      >
                        {g.group_key}
                      </Link>
                    </TableCell>
                    <TableCell>{formatDateTime(g.last_seen)}</TableCell>
                    <TableCell className="text-end tabular-nums">
                      {formatNumber(g.event_count)}
                    </TableCell>
                    <TableCell className="text-end tabular-nums">{formatNumber(g.users)}</TableCell>
                    <TableCell
                      className="max-w-96 truncate font-mono text-xs"
                      title={Object.entries(g.properties)
                        .map(([k, v]) => `${k}=${showValue(v)}`)
                        .join(" · ")}
                    >
                      {Object.entries(g.properties)
                        .map(([k, v]) => `${k}=${showValue(v)}`)
                        .join(" · ")}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
          <LoadMore q={q} />
          <Card>
            <CardHeader>
              <CardTitle>{t("groups.property_keys")}</CardTitle>
            </CardHeader>
            <CardPanel>
              {defs.isPending ? (
                <Skeleton className="h-16 w-full" />
              ) : defs.isError ? (
                <QueryError error={defs.error} retry={() => defs.refetch()} />
              ) : defs.data.length === 0 ? (
                <p className="text-muted-foreground text-sm">{t("data.none")}</p>
              ) : (
                <Table aria-label={t("groups.property_keys")}>
                  <TableHeader>
                    <TableRow>
                      <TableHead>{t("props.key")}</TableHead>
                      <TableHead>{t("props.type")}</TableHead>
                      <TableHead className="text-end">{t("groups.with_key")}</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {defs.data.map((d) => (
                      <TableRow key={d.key}>
                        <TableCell className="font-mono">{d.key}</TableCell>
                        <TableCell>{d.type}</TableCell>
                        <TableCell className="text-end tabular-nums">
                          {formatNumber(d.groups)}
                        </TableCell>
                      </TableRow>
                    ))}
                  </TableBody>
                </Table>
              )}
            </CardPanel>
          </Card>
          {renaming && (
            <RenameDialog projectId={project.id} type={type} onClose={() => setRenaming(false)} />
          )}
        </>
      )}
    </div>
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
              <p role="alert" className="text-destructive-foreground text-sm">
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
