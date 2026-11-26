// `/properties` (08 §2.5, 02 §3.8, §13): the project's property registry (events.list_properties): type, PII
// policy (hash or drop at ingest; also masks values for members without pii:read, OD-26), description, tags and
// hidden, edited with events.update_property.
import { createFileRoute } from "@tanstack/react-router";
import { Pencil } from "lucide-react";
import { type FormEvent, useDeferredValue, useState } from "react";
import { Choice, Confirm, PageHeader } from "@/components/data/parts";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardPanel } from "@/components/ui/card";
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
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatDateTime, t } from "@/lib/i18n";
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

const PII_FILTERS = ["all", "pii", "plain"];

function Properties() {
  const { project } = Route.useRouteContext();
  const [search, setSearch] = useState("");
  const [pii, setPii] = useState("all");
  const [hidden, setHidden] = useState(false);
  const [editing, setEditing] = useState<Property | null>(null);
  // a PII policy change waits for confirmation: drop loses data at ingest, none unmasks the values
  const [change, setChange] = useState<{ key: string; pii: string } | null>(null);
  const s = useDeferredValue(search.trim());
  const write = can(project, "events:write");
  const q = useOpQuery<{ properties: Property[] }>(
    "events.list_properties",
    {
      project_id: project.id,
      limit: 1000,
      ...(s ? { search: s } : {}),
      ...(pii !== "all" ? { pii: pii === "pii" } : {}),
      ...(hidden ? { hidden: true } : {}),
    },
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

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader title={t("props.title")} />
      <Card>
        <CardPanel className="flex flex-wrap items-end gap-4">
          <Field className="w-72">
            <FieldLabel>{t("props.search")}</FieldLabel>
            <Input type="search" value={search} onChange={(e) => setSearch(e.target.value)} />
          </Field>
          <Choice
            label={t("props.pii_filter")}
            value={pii}
            onChange={setPii}
            options={PII_FILTERS.map((p) => ({
              value: p,
              label: t(`props.filter_${p}` as "props.filter_all"),
            }))}
          />
          <Label className="flex cursor-pointer items-center font-normal gap-2 pb-2 text-sm">
            <Switch
              checked={hidden}
              onCheckedChange={setHidden}
              aria-label={t("defs.hidden_only")}
            />
            {t("defs.hidden_only")}
          </Label>
        </CardPanel>
      </Card>
      {q.isPending ? (
        <Skeleton className="h-64 w-full" />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.data.properties.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("props.empty")}</p>
      ) : (
        <Table aria-label={t("props.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("props.key")}</TableHead>
              <TableHead>{t("props.type")}</TableHead>
              <TableHead>{t("props.pii")}</TableHead>
              <TableHead>{t("defs.description")}</TableHead>
              <TableHead>{t("defs.last_seen")}</TableHead>
              {write && (
                <TableHead>
                  <span className="sr-only">{t("data.actions")}</span>
                </TableHead>
              )}
            </TableRow>
          </TableHeader>
          <TableBody>
            {q.data.properties.map((p) => (
              <TableRow key={p.key}>
                <TableCell className="font-mono">
                  {p.key}
                  {p.hidden && (
                    <Badge variant="secondary" className="ms-2">
                      {t("defs.hidden")}
                    </Badge>
                  )}
                </TableCell>
                <TableCell>{p.type ?? "—"}</TableCell>
                <TableCell>
                  {write ? (
                    <Choice
                      label={t("props.pii_of", { key: p.key })}
                      value={shown(p)}
                      onChange={(v) => v !== (p.pii ?? "none") && setChange({ key: p.key, pii: v })}
                      options={["none", "hash", "drop"].map((v) => ({
                        value: v,
                        label: t(`props.pii_${v}` as "props.pii_none"),
                      }))}
                    />
                  ) : p.pii ? (
                    <Badge variant="warning">{t(`props.pii_${p.pii}` as "props.pii_none")}</Badge>
                  ) : (
                    "—"
                  )}
                </TableCell>
                <TableCell className="max-w-80 truncate" title={p.description ?? undefined}>
                  {p.description ?? "—"}
                </TableCell>
                <TableCell>{p.last_seen ? formatDateTime(p.last_seen) : "—"}</TableCell>
                {write && (
                  <TableCell className="text-end">
                    <Button
                      size="icon-sm"
                      variant="ghost"
                      aria-label={t("props.edit_label", { key: p.key })}
                      onClick={() => setEditing(p)}
                    >
                      <Pencil aria-hidden />
                    </Button>
                  </TableCell>
                )}
              </TableRow>
            ))}
          </TableBody>
        </Table>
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
    </div>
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
                <Label className="flex cursor-pointer items-center font-normal gap-2 text-sm">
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
