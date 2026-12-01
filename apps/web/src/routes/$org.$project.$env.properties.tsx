// `/properties` (08 §2.5, 02 §3.8, §13): the project's property registry (events.list_properties) on the house
// DataGrid: type, PII policy (hash or drop at ingest; also masks values for members without pii:read, OD-26; edited
// inline, confirmed first), description, hidden and last seen; search (`?q=`), a PII filter chip (`?pii=`) and the
// hidden view in the toolbar; the pencil (or a row) edits description, tags and hidden (events.update_property).
import { createFileRoute } from "@tanstack/react-router";
import { Pencil } from "lucide-react";
import { type FormEvent, useDeferredValue, useState } from "react";
import { Choice, Confirm } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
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
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import { useOffsetPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/properties")({ component: Properties });

interface Property {
  key: string;
  type?: string | null;
  pii?: "hash" | "drop" | null;
  description?: string | null;
  tags?: string[];
  hidden?: boolean;
  last_seen?: string | null;
}

function Properties() {
  const { project } = Route.useRouteContext();
  const [q0, setQ] = useUrlFilter("q");
  const [search, setSearch] = useState(q0 ?? "");
  const [pii] = useUrlFilter("pii");
  const [hidden, setHidden] = useState(false);
  const [editing, setEditing] = useState<Property | null>(null);
  // a PII policy change waits for confirmation: drop loses data at ingest, none unmasks the values
  const [change, setChange] = useState<{ key: string; pii: string } | null>(null);
  const s = useDeferredValue(search.trim());
  const write = can(project, "events:write");
  const q = useOffsetPages<{ properties: Property[]; total?: number | null }>(
    "events.list_properties",
    {
      project_id: project.id,
      limit: 200,
      ...(s ? { search: s } : {}),
      ...(pii === "pii" || pii === "plain" ? { pii: pii === "pii" } : {}),
      ...(hidden ? { hidden: true } : {}),
    },
    (p) => p.properties.length,
    { enabled: can(project, "events:read") },
  );
  const tag = useOpMutation("events.update_property", {
    onSuccess: () => {
      toast.success(t("props.saved"));
      setChange(null);
    },
    onError: (e) => toast.error(e),
  });
  // while the change saves, the select shows the new value instead of snapping back until the refetch lands
  const shown = (p: Property) =>
    tag.isPending && change?.key === p.key ? change.pii : (p.pii ?? "none");
  if (!can(project, "events:read")) return <NoAccess />;
  const narrowed = !!s || !!pii || hidden;

  const columns: Column<Property>[] = [
    {
      id: "key",
      header: t("props.key"),
      title: (p) => p.key,
      className: "w-auto min-w-48 max-w-80",
      cell: (p) => (
        <span className="flex min-w-0 items-center gap-2">
          <span className="truncate font-mono text-mono">{p.key}</span>
          {p.hidden && <StatusBadge tone="neutral" label={t("defs.hidden")} />}
        </span>
      ),
    },
    {
      id: "type",
      header: t("props.type"),
      cell: (p) => <span className="font-mono text-mono">{p.type ?? "—"}</span>,
    },
    {
      id: "pii",
      header: t("props.pii"),
      className: "max-w-none overflow-visible",
      cell: (p) =>
        write ? (
          <Choice
            size="sm"
            label={t("props.pii_of", { key: p.key })}
            value={shown(p)}
            onChange={(v) => v !== (p.pii ?? "none") && setChange({ key: p.key, pii: v })}
            options={["none", "hash", "drop"].map((v) => ({
              value: v,
              label: t(`props.pii_${v}` as "props.pii_none"),
            }))}
            className="min-w-36"
          />
        ) : p.pii ? (
          <StatusBadge tone="warning" label={t(`props.pii_${p.pii}` as "props.pii_none")} />
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "description",
      header: t("defs.description"),
      title: (p) => p.description ?? undefined,
      className: "w-full max-w-0",
      cell: (p) => p.description ?? <span className="text-muted-foreground">—</span>,
    },
    { id: "last_seen", header: t("defs.last_seen"), cell: (p) => <Ago iso={p.last_seen} /> },
    ...(write
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("data.actions")}</span>,
            label: t("data.actions"),
            hideable: false,
            className: "w-px text-end",
            cell: (p: Property) => (
              <Button
                size="icon-xs"
                variant="ghost"
                aria-label={t("props.edit_label", { key: p.key })}
                title={t("props.edit_label", { key: p.key })}
                onClick={() => setEditing(p)}
              >
                <Pencil aria-hidden />
              </Button>
            ),
          },
        ]
      : []),
  ];

  return (
    <Page>
      <PageHeader title={t("props.title")} />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="properties"
          label={t("props.title")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.properties)}
          paging={q}
          rowKey={(p) => p.key}
          loading={q.isPending}
          toolbar={
            <FilterBar
              filters={[
                {
                  key: "pii",
                  label: t("props.pii_filter"),
                  options: [
                    { value: "pii", label: t("props.filter_pii") },
                    { value: "plain", label: t("props.filter_plain") },
                  ],
                },
              ]}
            >
              <Input
                type="search"
                size="sm"
                aria-label={t("props.search")}
                placeholder={t("props.search")}
                className="order-first max-w-xs"
                value={search}
                onChange={(e) => {
                  setSearch(e.target.value);
                  setQ(e.target.value.trim() || undefined);
                }}
              />
              <Label className="flex items-center gap-2 font-normal text-body">
                <Switch checked={hidden} onCheckedChange={setHidden} />
                {t("defs.hidden_only")}
              </Label>
            </FilterBar>
          }
          empty={
            <EmptyState
              variant={narrowed ? "no-results" : "first-run"}
              title={narrowed ? t("props.empty") : t("props.none")}
              description={narrowed ? t("props.empty_body") : t("props.none_body")}
            />
          }
        />
      )}
      <Confirm
        open={!!change}
        onOpenChange={(o) => !o && setChange(null)}
        title={t("props.pii_confirm_title", { key: change?.key ?? "" })}
        description={t(`props.pii_confirm_${change?.pii ?? "none"}` as "props.pii_confirm_none")}
        action={t("props.pii_confirm_action")}
        loading={tag.isPending}
        onConfirm={() => change && tag.mutate({ project_id: project.id, ...change })}
      />
      {editing && (
        <PropertyDialog projectId={project.id} prop={editing} onClose={() => setEditing(null)} />
      )}
    </Page>
  );
}

function PropertyDialog({
  projectId,
  prop,
  onClose,
}: {
  projectId: string;
  prop: Property;
  onClose: () => void;
}) {
  const [hidden, setHidden] = useState(!!prop.hidden);
  const [error, setError] = useState<string | null>(null);
  const save = useOpMutation("events.update_property", {
    onSuccess: () => {
      toast.success(t("props.saved"));
      onClose();
    },
    onError: (e) => setError(errorMessage(e)),
  });
  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    setError(null);
    save.mutate({
      project_id: projectId,
      key: prop.key,
      description: String(f.get("description") ?? ""),
      tags: String(f.get("tags") ?? "")
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean),
      hidden,
    });
  }
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-lg">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle className="font-mono">{prop.key}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("defs.description")}</FieldLabel>
              <Textarea name="description" rows={2} defaultValue={prop.description ?? ""} />
            </Field>
            <OptionalFields>
              <OptionalField label={t("defs.tags")} set={(prop.tags ?? []).length > 0}>
                <Field>
                  <FieldLabel>{t("defs.tags")}</FieldLabel>
                  <Input name="tags" defaultValue={(prop.tags ?? []).join(", ")} />
                </Field>
              </OptionalField>
              <OptionalField
                label={t("def.hidden")}
                set={!!prop.hidden}
                onOpen={() => setHidden(true)}
              >
                <Label className="flex items-start gap-2 font-normal text-body">
                  <Switch
                    checked={hidden}
                    onCheckedChange={setHidden}
                    aria-label={t("defs.hidden")}
                  />
                  {t("def.hidden_help")}
                </Label>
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
