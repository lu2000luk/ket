// /connectors (08 §2.5, 03 §12): app-DB connectors of the project with this env's status; create one.

import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Database, Plus } from "lucide-react";
import { type FormEvent, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { KindLabel, kindOptions } from "@/components/kind-label";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { HideWhenEmpty } from "@/components/page";
import { ChoiceField, EnvLink, Page, PageHeader, useBase, When } from "@/components/scripts/parts";
import { EmptyState, QueryError } from "@/components/states";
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
import { invalidateOp, useOpMutation } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/connectors/")({ component: Connectors });

type Connector = NonNullable<Out<"connectors.list">["connectors"]>[number];

function Connectors() {
  const { project } = Route.useRouteContext();
  const q = useOpPages<Out<"connectors.list">>("connectors.list", {
    project_id: project.id,
    limit: 200,
  });
  const [creating, setCreating] = useState(false);
  const canWrite = can(project, "connectors:write");
  const navigate = useNavigate();
  const base = useBase();
  const rows = q.data?.pages.flatMap((p) => p.connectors ?? []) ?? [];
  const columns: Column<Connector>[] = [
    {
      id: "name",
      header: t("connectors.name"),
      title: (c) => c.name,
      cell: (c) => <EnvLink to={`/connectors/${c.id}`}>{c.name}</EnvLink>,
    },
    {
      id: "kind",
      header: t("connectors.kind"),
      cell: (c) => <KindLabel set="connector" value={c.kind} />,
    },
    // an optional column nobody filled in takes no room
    ...(rows.some((c) => c.description)
      ? [
          {
            id: "description",
            header: t("scripts.description_label"),
            title: (c: Connector) => c.description ?? undefined,
            cell: (c: Connector) => (
              <span className="text-muted-foreground">{c.description || "—"}</span>
            ),
          },
        ]
      : []),
    {
      id: "updated",
      header: t("scripts.updated"),
      className: "w-0 whitespace-nowrap",
      cell: (c) => <When at={c.updated_at} />,
    },
  ];
  return (
    <Page>
      <PageHeader
        title={t("connectors.title")}
        actions={
          canWrite && (
            <HideWhenEmpty>
              <Button onClick={() => setCreating(true)}>
                <Plus aria-hidden />
                {t("connectors.new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="connectors"
          label={t("connectors.title")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.connectors ?? [])}
          paging={q}
          rowKey={(c) => String(c.id)}
          loading={q.isPending}
          onOpen={(c) => void navigate({ href: `${base}/connectors/${c.id}` })}
          empty={
            <EmptyState
              firstRun
              icon={<Database aria-hidden />}
              title={t("connectors.empty")}
              action={
                canWrite && (
                  <Button onClick={() => setCreating(true)}>
                    <Plus aria-hidden />
                    {t("connectors.new")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      <NewConnector open={creating} onOpenChange={setCreating} />
    </Page>
  );
}

function NewConnector({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const { project } = Route.useRouteContext();
  const qc = useQueryClient();
  const navigate = useNavigate();
  const base = useBase();
  const [name, setName] = useState("");
  const [kind, setKind] = useState<string>("postgres");
  const [description, setDescription] = useState("");
  const create = useOpMutation<Out<"connectors.create">>("connectors.create", {
    onSuccess: async (c) => {
      await invalidateOp(qc, "connectors.list");
      onOpenChange(false);
      void navigate({ href: `${base}/connectors/${c.id}` });
    },
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    create.mutate({
      project_id: project.id,
      name,
      kind,
      ...(description ? { description } : {}),
    });
  }
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("connectors.new")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-3">
            <Field>
              <FieldLabel>{t("connectors.name")}</FieldLabel>
              <Input
                value={name}
                onChange={(e) => setName(e.target.value)}
                pattern="[a-z][a-z0-9_\-]*"
                required
              />
              <FieldDescription>{t("connectors.name_body")}</FieldDescription>
            </Field>
            <ChoiceField
              label={t("connectors.kind")}
              value={kind}
              onChange={setKind}
              choices={kindOptions("connector")}
            />
            <OptionalFields>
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
              {t("connectors.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
