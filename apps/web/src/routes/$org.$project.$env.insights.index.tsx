// `/insights` (08 §2.5): the project's saved insights — filter by kind, search by name, open, duplicate, delete —
// and "New insight" per kind (plus the web and revenue dashboards, which are their own pages).
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Copy, Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import { ConfirmDialog } from "@/components/insights/dialogs";
import { ChoiceField } from "@/components/insights/fields";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Empty, EmptyDescription, EmptyHeader, EmptyTitle } from "@/components/ui/empty";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { opQuery, useOpMutation, useOpQuery } from "@/lib/api";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { KINDS } from "@/lib/insights/ast";
import type { SavedInsight } from "@/lib/insights/types";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/insights/")({
  loader: ({ context }) =>
    can(context.project, "insights:read")
      ? context.queryClient.ensureQueryData(
          opQuery(context.api, "insights.list", { project_id: context.project.id }),
        )
      : undefined,
  component: InsightsList,
});

const kindLabel = (k: string) => (k === "sql" ? t("kind.sql") : t(`kind.${k}` as MessageKey));

function InsightsList() {
  const { org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const [kind, setKind] = useState("all");
  const [search, setSearch] = useState("");
  const [deleting, setDeleting] = useState<SavedInsight | null>(null);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const canWrite = can(project, "insights:write");
  const list = useOpQuery<{ insights: SavedInsight[] }>(
    "insights.list",
    { project_id: project.id },
    { enabled: can(project, "insights:read") },
  );
  const duplicate = useOpMutation<SavedInsight>("insights.create", {
    onSuccess: (ins) => toast.success(t("insights.duplicated", { name: ins.name })),
    onError: (e) => toast.error(e),
  });
  const del = useOpMutation("insights.delete", {
    onSuccess: () => {
      setDeleting(null);
      toast.success(t("insights.deleted"));
    },
    onError: (e) => toast.error(e),
  });

  if (!can(project, "insights:read")) return <NoAccess />;
  const needle = search.trim().toLowerCase();
  const rows = (list.data?.insights ?? []).filter(
    (i) =>
      (kind === "all" || i.query.kind === kind) &&
      (!needle ||
        i.name.toLowerCase().includes(needle) ||
        i.description?.toLowerCase().includes(needle)),
  );

  return (
    <div className="flex flex-col gap-4 p-6">
      <header className="flex items-center justify-between gap-3">
        <div>
          <h1 className="font-semibold text-2xl">{t("insights.title")}</h1>
          <p className="text-muted-foreground text-sm">{t("insights.subtitle")}</p>
        </div>
        <Menu>
          <MenuTrigger render={<Button />}>
            <Plus aria-hidden />
            {t("insights.new")}
          </MenuTrigger>
          <MenuPopup align="end">
            {KINDS.map((k) => (
              <MenuItem
                key={k}
                onClick={() => void navigate({ to: `${base}/insights/new`, search: { kind: k } })}
              >
                {kindLabel(k)}
              </MenuItem>
            ))}
          </MenuPopup>
        </Menu>
      </header>

      <div className="flex flex-wrap items-end gap-3">
        <ChoiceField
          label={t("insights.filter_kind")}
          value={kind}
          options={[
            { value: "all", label: t("insights.all_kinds") },
            ...[...KINDS, "sql"].map((k) => ({ value: k, label: kindLabel(k) })),
          ]}
          onChange={setKind}
          className="w-48"
        />
        <div className="flex w-72 flex-col gap-1">
          <span className="text-muted-foreground text-xs">{t("insights.search")}</span>
          <Input
            size="sm"
            type="search"
            aria-label={t("insights.search")}
            value={search}
            onChange={(e) => setSearch(e.target.value)}
          />
        </div>
      </div>

      {list.isError ? (
        <QueryError error={list.error} retry={() => list.refetch()} />
      ) : list.isPending ? (
        <Skeleton className="h-48 w-full" />
      ) : rows.length === 0 ? (
        <Empty>
          <EmptyHeader>
            <EmptyTitle>{t("insights.empty")}</EmptyTitle>
            <EmptyDescription>{t("insights.empty_body")}</EmptyDescription>
          </EmptyHeader>
        </Empty>
      ) : (
        <Table aria-label={t("insights.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("insights.name")}</TableHead>
              <TableHead>{t("insights.kind")}</TableHead>
              <TableHead>{t("insights.updated")}</TableHead>
              <TableHead className="text-end">{t("insights.actions")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {rows.map((i) => (
              <TableRow key={i.id}>
                <TableCell>
                  <Link
                    to="/$org/$project/$env/insights/$insightId"
                    params={{
                      org: org.slug,
                      project: project.slug,
                      env: env.slug,
                      insightId: i.id,
                    }}
                    className="font-medium hover:underline"
                  >
                    {i.name}
                  </Link>
                  {i.description && (
                    <p className="line-clamp-1 text-muted-foreground text-xs">{i.description}</p>
                  )}
                </TableCell>
                <TableCell>
                  <Badge variant="outline">{kindLabel(i.query.kind)}</Badge>
                </TableCell>
                <TableCell className="text-muted-foreground text-sm">
                  {formatDateTime(i.updated_at)}
                </TableCell>
                <TableCell className="text-end">
                  {canWrite && (
                    <div className="flex justify-end gap-1">
                      <Button
                        variant="ghost"
                        size="icon-sm"
                        aria-label={t("insights.duplicate_named", { name: i.name })}
                        onClick={() =>
                          duplicate.mutate({
                            project_id: project.id,
                            name: t("insights.copy_of", { name: i.name }),
                            ...(i.description ? { description: i.description } : {}),
                            query: i.query,
                          })
                        }
                      >
                        <Copy aria-hidden />
                      </Button>
                      <Button
                        variant="ghost"
                        size="icon-sm"
                        aria-label={t("insights.delete_named", { name: i.name })}
                        onClick={() => setDeleting(i)}
                      >
                        <Trash2 aria-hidden />
                      </Button>
                    </div>
                  )}
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}

      <ConfirmDialog
        open={!!deleting}
        title={t("insights.delete_title", { name: deleting?.name ?? "" })}
        body={t("insights.delete_body")}
        action={t("insights.delete")}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && del.mutate({ project_id: project.id, id: deleting.id })}
      />
    </div>
  );
}
