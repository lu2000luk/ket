// /connectors (08 §2.5, 03 §12): app-DB connectors of the project with this env's status; create one.

import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Database, Plus } from "lucide-react";
import { type FormEvent, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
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
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { invalidateOp, useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/connectors/")({ component: Connectors });

const KINDS = ["postgres", "mysql", "redis", "mongodb", "sqlite", "clickhouse", "http"] as const;

function Connectors() {
  const { project } = Route.useRouteContext();
  const q = useOpQuery<Out<"connectors.list">>("connectors.list", {
    project_id: project.id,
    limit: 200,
  });
  const [creating, setCreating] = useState(false);
  const canWrite = can(project, "connectors:write");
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
      ) : !q.data ? (
        <Skeleton className="h-40 w-full" />
      ) : (q.data.connectors ?? []).length === 0 ? (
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
      ) : (
        <Table aria-label={t("connectors.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("connectors.name")}</TableHead>
              <TableHead>{t("connectors.kind")}</TableHead>
              <TableHead>{t("scripts.description_label")}</TableHead>
              <TableHead>{t("scripts.updated")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {(q.data.connectors ?? []).map((c) => (
              <TableRow key={c.id}>
                <TableCell>
                  <EnvLink to={`/connectors/${c.id}`}>{c.name}</EnvLink>
                </TableCell>
                <TableCell>{c.kind}</TableCell>
                <TableCell className="text-muted-foreground text-sm">{c.description}</TableCell>
                <TableCell>
                  <When at={c.updated_at} />
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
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
              choices={KINDS.map((k) => ({ value: k, label: k, icon: kindIcon(k) }))}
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
