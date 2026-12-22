// /nodes/profiles (26 §5.2, §26, #557): the env's config profiles in precedence order (a node applies its profiles in
// its own order; this order breaks ties in lists), each opening a sheet with the same schema form as a node's
// Config tab: only the keys a profile sets are stored. Which nodes use a profile shows in the list and the sheet.
import { ArrowDown, ArrowUp, Layers, Plus, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ConfirmDelete } from "@/components/ai/parts";
import { type Column, DataGrid, Truncate } from "@/components/data-grid";
import { ProfileConfigEditor, problemsOf } from "@/components/nodes/config-editor";
import { nodeTabs } from "@/components/nodes/nodes-list";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { Ago, useScope } from "@/components/scripts/parts";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { Profile } from "@/lib/nodes";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

type Obj = Record<string, unknown>;

/** How many leaf keys a partial config sets. */
export function keyCount(config: unknown): number {
  if (!config || typeof config !== "object" || Array.isArray(config))
    return config === undefined ? 0 : 1;
  return Object.values(config as Obj).reduce<number>((n, v) => n + keyCount(v), 0);
}

export function ProfilesPage() {
  const { org, project, env } = useScope();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const read = can(project, "monitors:read");
  const write = can(project, "monitors:write");
  const q = useOpQuery<{ profiles: Profile[] }>(
    "krm_profiles.list",
    { env_id: env.id, limit: 100 },
    { enabled: read },
  );
  const [open, setOpen] = useState<Profile | "new" | null>(null);
  const reorder = useOpMutation("krm_profiles.reorder", { onError: (e) => toast.error(e) });
  const remove = useOpMutation("krm_profiles.delete", {
    onSuccess: () => toast.success(t("nodes.profile_deleted")),
    onError: (e) => toast.error(e),
  });
  if (!read) return <NoAccess />;
  const rows = q.data?.profiles;
  const move = (i: number, by: number) => {
    const ids = (rows ?? []).map((p) => p.id ?? "");
    const [x] = ids.splice(i, 1);
    ids.splice(i + by, 0, x);
    reorder.mutate({ env_id: env.id, profile_ids: ids });
  };
  const columns: Column<Profile>[] = [
    {
      id: "position",
      header: "#",
      // the grid widens its first column for a name: this one holds a digit
      className: "w-10 min-w-0 max-w-none",
      cell: (p) => (
        <span className="text-muted-foreground tabular-nums">{(p.position ?? 0) + 1}</span>
      ),
    },
    {
      id: "name",
      header: t("nodes.name"),
      // takes the free width the grid would give its first column
      className: "w-full min-w-48 max-w-0",
      cell: (p) => <Truncate>{p.name}</Truncate>,
    },
    {
      id: "description",
      header: t("nodes.description"),
      cell: (p) => <Truncate>{p.description || "—"}</Truncate>,
    },
    {
      id: "keys",
      header: t("nodes.keys_set"),
      numeric: true,
      className: "w-24",
      cell: (p) => keyCount(p.config),
    },
    {
      id: "nodes",
      header: t("nodes.tab_nodes"),
      numeric: true,
      className: "w-24",
      cell: (p) => (p.monitor_ids ?? []).length,
    },
    {
      id: "updated",
      header: t("nodes.updated"),
      className: "w-28",
      cell: (p) => <Ago at={p.updated_at} />,
    },
    ...(write
      ? [
          {
            id: "order",
            header: "",
            className: "w-20",
            cell: (p: Profile) => {
              const i = (rows ?? []).indexOf(p);
              return (
                <span className="flex justify-end gap-0.5">
                  <Button
                    size="icon-xs"
                    variant="ghost"
                    aria-label={t("nodes.move_up", { name: p.name ?? "" })}
                    disabled={i <= 0 || reorder.isPending}
                    onClick={(e) => {
                      e.stopPropagation();
                      move(i, -1);
                    }}
                  >
                    <ArrowUp aria-hidden />
                  </Button>
                  <Button
                    size="icon-xs"
                    variant="ghost"
                    aria-label={t("nodes.move_down", { name: p.name ?? "" })}
                    disabled={i >= (rows ?? []).length - 1 || reorder.isPending}
                    onClick={(e) => {
                      e.stopPropagation();
                      move(i, 1);
                    }}
                  >
                    <ArrowDown aria-hidden />
                  </Button>
                </span>
              );
            },
          },
        ]
      : []),
  ];
  const add = write && (
    <Button onClick={() => setOpen("new")}>
      <Plus aria-hidden />
      {t("nodes.new_profile")}
    </Button>
  );
  return (
    <Page>
      <PageHeader
        title={t("nodes.title")}
        actions={add && <HideWhenEmpty>{add}</HideWhenEmpty>}
        tabs={nodeTabs(base)}
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="node-profiles"
          label={t("nodes.tab_profiles")}
          columns={columns}
          rows={rows}
          loading={q.isPending}
          rowKey={(p) => p.id ?? ""}
          onOpen={(p) => setOpen(p)}
          rowActions={(p) => [
            write && {
              id: "up",
              label: t("nodes.move_up_short"),
              icon: <ArrowUp aria-hidden />,
              disabled: p === rows?.[0],
              onSelect: () => move((rows ?? []).indexOf(p), -1),
            },
            write && {
              id: "down",
              label: t("nodes.move_down_short"),
              icon: <ArrowDown aria-hidden />,
              disabled: p === rows?.at(-1),
              onSelect: () => move((rows ?? []).indexOf(p), 1),
            },
            write && {
              id: "delete",
              label: t("nodes.delete"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: {
                title: t("nodes.delete_profile_title", { name: p.name ?? "" }),
                description: (p.monitor_ids ?? []).length
                  ? t("nodes.delete_profile_used", { n: (p.monitor_ids ?? []).length })
                  : t("nodes.delete_profile_body"),
              },
              onSelect: () => remove.mutateAsync({ env_id: env.id, profile: p.id }),
            },
          ]}
          empty={
            <EmptyState
              firstRun
              icon={<Layers aria-hidden />}
              title={t("nodes.no_profiles_yet")}
              action={add}
            />
          }
        />
      )}
      <Sheet open={open != null} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup className="[--sheet-w:52rem]">
          {open != null && (
            <ProfileForm
              key={open === "new" ? "new" : open.id}
              profile={open === "new" ? null : open}
              readOnly={!write}
              onDone={() => setOpen(null)}
            />
          )}
        </SheetPopup>
      </Sheet>
    </Page>
  );
}

function ProfileForm({
  profile,
  readOnly,
  onDone,
}: {
  profile: Profile | null;
  readOnly: boolean;
  onDone: () => void;
}) {
  const { org, env } = useScope();
  const [name, setName] = useState(profile?.name ?? "");
  const [description, setDescription] = useState(profile?.description ?? "");
  const [config, setConfig] = useState<Obj>((profile?.config as Obj | undefined) ?? {});
  const [errors, setErrors] = useState<Map<string, string>>(new Map());
  const [deleting, setDeleting] = useState(false);
  const monitors = useOpQuery<{ monitors?: { id?: string; name?: string }[] }>(
    "krm_monitors.list",
    { org_id: org.id, env_id: env.id, profile_id: profile?.id ?? "", limit: 100 },
    { enabled: !!profile?.id && (profile.monitor_ids ?? []).length > 0 },
  );
  const opts = {
    onSuccess: () => {
      toast.success(t("nodes.saved"));
      onDone();
    },
    onError: (e: Error) => {
      setErrors(problemsOf(e));
      toast.error(e);
    },
  };
  const create = useOpMutation("krm_profiles.create", opts);
  const update = useOpMutation("krm_profiles.update", opts);
  const del = useOpMutation("krm_profiles.delete", {
    onSuccess: () => {
      toast.success(t("nodes.profile_deleted"));
      onDone();
    },
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    const body = {
      env_id: env.id,
      name: name.trim(),
      description: description.trim() || null,
      config,
    };
    if (profile?.id) update.mutate({ ...body, profile: profile.id });
    else create.mutate(body);
  }
  const used = profile?.monitor_ids ?? [];
  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <SheetHeader>
        <SheetTitle>{profile ? profile.name : t("nodes.new_profile")}</SheetTitle>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-6">
        <div className="grid gap-4 sm:grid-cols-2">
          <Field>
            <FieldLabel>{t("nodes.name")}</FieldLabel>
            <Input
              value={name}
              onChange={(e) => setName(e.target.value)}
              required
              maxLength={100}
              disabled={readOnly}
              placeholder="linux-web"
            />
          </Field>
          <Field>
            <FieldLabel>{t("nodes.description")}</FieldLabel>
            <Textarea
              rows={1}
              value={description}
              onChange={(e) => setDescription(e.target.value)}
              disabled={readOnly}
            />
          </Field>
        </div>
        {used.length > 0 && (
          <p className="text-meta text-muted-foreground">
            {t("nodes.used_by", { n: used.length })}
            {monitors.data?.monitors && (
              <span className="ms-1 text-foreground">
                {monitors.data.monitors
                  .slice(0, 12)
                  .map((m) => m.name)
                  .join(", ")}
                {used.length > 12 ? ` +${used.length - 12}` : ""}
              </span>
            )}
          </p>
        )}
        <ProfileConfigEditor
          envId={env.id}
          config={config}
          onChange={setConfig}
          errors={errors}
          readOnly={readOnly}
        />
      </SheetBody>
      {!readOnly && (
        <SheetFooter>
          {profile?.id && (
            <Button
              variant="destructive-outline"
              className="me-auto"
              onClick={() => setDeleting(true)}
            >
              {t("nodes.delete")}
            </Button>
          )}
          <Button variant="outline" onClick={onDone}>
            {t("common.cancel")}
          </Button>
          <Button type="submit" loading={create.isPending || update.isPending}>
            {t("common.save")}
          </Button>
        </SheetFooter>
      )}
      {profile?.id && (
        <ConfirmDelete
          open={deleting}
          onOpenChange={setDeleting}
          title={t("nodes.delete_profile_title", { name: profile.name ?? "" })}
          description={
            used.length
              ? t("nodes.delete_profile_used", { n: used.length })
              : t("nodes.delete_profile_body")
          }
          confirmLabel={t("nodes.delete")}
          pending={del.isPending}
          error={del.error}
          onConfirm={() => del.mutate({ env_id: env.id, profile: profile.id })}
        />
      )}
    </form>
  );
}
