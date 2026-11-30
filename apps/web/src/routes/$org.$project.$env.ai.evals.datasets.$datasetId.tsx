// One eval dataset (04 §26, #168): name and description edited inline (ai_eval_datasets.update), the items
// (ai_eval_datasets.list_items) with selection and delete (delete_items), "Add item" (add_items) and a CSV / JSONL
// import (import), plus deleting the dataset (typed-name confirmation: the slug is freed, past results stay).
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Plus, Trash2, Upload } from "lucide-react";
import { useState } from "react";
import { Ago, aiBase, Mono } from "@/components/ai-obs/parts";
import { Choice, Confirm, LoadMore } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, PageSkeleton, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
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
import { Textarea } from "@/components/ui/textarea";
import type { Dataset, DatasetItem } from "@/lib/ai-obs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/ai/evals/datasets/$datasetId")({
  component: DatasetPage,
});

/** The item's input as one line: the last user message, else the variables. */
export function itemInput(i: DatasetItem): string {
  const msgs = i.input?.messages ?? [];
  const user = [...msgs].reverse().find((m) => m.role === "user") ?? msgs.at(-1);
  if (user) return user.content;
  return i.input?.variables ? JSON.stringify(i.input.variables) : "";
}

function DatasetPage() {
  const { org, project, env } = Route.useRouteContext();
  const { datasetId } = Route.useParams();
  const base = aiBase(org, project, env);
  const navigate = useNavigate();
  const ref = { project_id: project.id, dataset: datasetId };
  const q = useOpQuery<Dataset>("ai_eval_datasets.get", ref);
  const items = useOpPages<{ items: DatasetItem[]; next: string | null }>(
    "ai_eval_datasets.list_items",
    {
      ...ref,
      limit: 100,
    },
  );
  const [selected, setSelected] = useState<string[]>([]);
  const [dialog, setDialog] = useState<null | "add" | "import" | "delete-items" | "delete">(null);
  const delItems = useOpMutation("ai_eval_datasets.delete_items", {
    onSuccess: () => {
      setSelected([]);
      setDialog(null);
    },
    onError: (e) => toast.error(e),
  });
  const del = useOpMutation("ai_eval_datasets.delete", {
    onSuccess: () => void navigate({ href: `${base}/evals?view=datasets` }),
    onError: (e) => toast.error(e),
  });
  const [typed, setTyped] = useState("");

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data) return <PageSkeleton />;
  const d = q.data;
  const canWrite = can(project, "ai:write");
  const rows = items.data?.pages.flatMap((p) => p.items ?? []);
  const toggle = (id: string, on: boolean) =>
    setSelected(on ? [...selected, id] : selected.filter((x) => x !== id));

  const columns: Column<DatasetItem>[] = [
    {
      id: "input",
      header: t("aio.input"),
      cell: (i) => (
        <span className="flex min-w-0 items-center gap-3">
          {canWrite && (
            <Checkbox
              aria-label={t("aio.select_item")}
              checked={selected.includes(i.id)}
              onCheckedChange={(on) => toggle(i.id, !!on)}
            />
          )}
          <span className="truncate font-normal">{itemInput(i) || "—"}</span>
        </span>
      ),
      title: itemInput,
    },
    {
      id: "expected",
      header: t("aio.expected"),
      cell: (i) => i.expected ?? <span className="text-muted-foreground">—</span>,
      title: (i) => i.expected ?? undefined,
    },
    {
      id: "vars",
      header: t("aio.variables"),
      cell: (i) =>
        i.input?.variables && Object.keys(i.input.variables).length ? (
          <Mono copy={false}>{Object.keys(i.input.variables).join(", ")}</Mono>
        ) : (
          "—"
        ),
      defaultHidden: true,
    },
    { id: "source", header: t("aio.source"), cell: (i) => i.source ?? "—", className: "w-28" },
    {
      id: "added",
      header: t("aio.added"),
      cell: (i) => <Ago iso={i.inserted_at} className="text-muted-foreground" />,
      className: "w-32",
    },
  ];

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("aio.evals_title"), href: `${base}/evals` },
          { label: d.name ?? d.slug },
        ]}
        title={d.name ?? d.slug}
        description={d.description ?? undefined}
        meta={
          <>
            <Mono>{d.slug}</Mono>
            <span className="tabular-nums">
              {t("aio.n_items", { n: formatNumber(d.item_count ?? 0) })}
            </span>
            <span>
              {t("aio.updated")} <Ago iso={d.updated_at} />
            </span>
          </>
        }
        actions={
          canWrite && (
            <>
              <Button variant="ghost" onClick={() => setDialog("delete")}>
                {t("aio.delete")}
              </Button>
              <HideWhenEmpty>
                <Button variant="outline" onClick={() => setDialog("import")}>
                  <Upload aria-hidden />
                  {t("aio.import")}
                </Button>
              </HideWhenEmpty>
              <Button onClick={() => setDialog("add")}>
                <Plus aria-hidden />
                {t("aio.add_item")}
              </Button>
            </>
          )
        }
      />
      {items.isError && !rows ? (
        <QueryError error={items.error} retry={() => items.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-dataset-items"
          label={t("aio.items")}
          columns={columns}
          rows={rows}
          rowKey={(i) => i.id}
          loading={items.isPending}
          toolbar={
            selected.length > 0 && (
              <>
                <span className="text-meta text-muted-foreground tabular-nums">
                  {t("aio.n_selected", { n: selected.length })}
                </span>
                <Button
                  size="sm"
                  variant="destructive-outline"
                  onClick={() => setDialog("delete-items")}
                >
                  <Trash2 aria-hidden />
                  {t("aio.delete_selected")}
                </Button>
              </>
            )
          }
          empty={
            <EmptyState
              firstRun
              title={t("aio.items_empty")}
              description={t("aio.items_empty_body")}
              action={
                canWrite ? (
                  <Button size="sm" variant="outline" onClick={() => setDialog("import")}>
                    {t("aio.import")}
                  </Button>
                ) : undefined
              }
            />
          }
          footer={<LoadMore q={items} />}
        />
      )}
      {dialog === "add" && <AddItem refInput={ref} onClose={() => setDialog(null)} />}
      {dialog === "import" && <ImportItems refInput={ref} onClose={() => setDialog(null)} />}
      <Confirm
        open={dialog === "delete-items"}
        onOpenChange={(o) => !o && setDialog(null)}
        title={t("aio.delete_items", { n: selected.length })}
        description={t("aio.delete_items_body")}
        action={t("aio.delete")}
        loading={delItems.isPending}
        onConfirm={() => delItems.mutate({ ...ref, item_ids: selected })}
      />
      <Dialog open={dialog === "delete"} onOpenChange={(o) => !o && setDialog(null)}>
        <DialogPopup className="sm:max-w-md">
          <DialogHeader>
            <DialogTitle>{t("aio.delete_dataset")}</DialogTitle>
            <DialogDescription>{t("aio.delete_dataset_body", { slug: d.slug })}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <Input
              aria-label={t("aio.type_slug")}
              value={typed}
              onChange={(e) => setTyped(e.target.value)}
            />
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
            <Button
              variant="destructive"
              disabled={typed !== d.slug}
              loading={del.isPending}
              onClick={() => del.mutate(ref)}
            >
              {t("aio.delete")}
            </Button>
          </DialogFooter>
        </DialogPopup>
      </Dialog>
    </Page>
  );
}

function AddItem({ refInput, onClose }: { refInput: Record<string, string>; onClose: () => void }) {
  const [input, setInput] = useState("");
  const [expected, setExpected] = useState("");
  const add = useOpMutation("ai_eval_datasets.add_items", {
    onSuccess: () => {
      toast.success(t("aio.item_added"));
      onClose();
    },
    onError: (e) => toast.error(e),
  });
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="sm:max-w-lg">
        <DialogHeader>
          <DialogTitle>{t("aio.add_item")}</DialogTitle>
          <DialogDescription>{t("aio.add_item_body")}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <Field>
            <FieldLabel>{t("aio.input")}</FieldLabel>
            <Textarea rows={4} value={input} autoFocus onChange={(e) => setInput(e.target.value)} />
          </Field>
          <Field>
            <FieldLabel>
              {t("aio.expected")} <span className="text-muted-foreground">{t("aio.optional")}</span>
            </FieldLabel>
            <Textarea rows={3} value={expected} onChange={(e) => setExpected(e.target.value)} />
          </Field>
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          <Button
            disabled={!input.trim()}
            loading={add.isPending}
            onClick={() =>
              add.mutate({
                ...refInput,
                items: [{ input, ...(expected.trim() ? { expected } : {}) }],
              })
            }
          >
            {t("aio.add")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

function ImportItems({
  refInput,
  onClose,
}: {
  refInput: Record<string, string>;
  onClose: () => void;
}) {
  const [format, setFormat] = useState<"csv" | "jsonl">("csv");
  const [data, setData] = useState("");
  const imp = useOpMutation<{ item_ids?: string[] }>("ai_eval_datasets.import", {
    onSuccess: (r) => {
      toast.success(t("aio.imported", { n: r.item_ids?.length ?? 0 }));
      onClose();
    },
    onError: (e) => toast.error(e),
  });
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="sm:max-w-xl">
        <DialogHeader>
          <DialogTitle>{t("aio.import")}</DialogTitle>
          <DialogDescription>{t("aio.import_body")}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <div className="flex flex-wrap items-center gap-3">
            <Choice
              label={t("aio.format")}
              value={format}
              options={[
                { value: "csv", label: "CSV" },
                { value: "jsonl", label: "JSONL" },
              ]}
              onChange={(v) => setFormat(v as "csv" | "jsonl")}
            />
            <Input
              type="file"
              accept=".csv,.jsonl,.json,.txt"
              aria-label={t("aio.choose_file")}
              className="w-auto flex-1"
              onChange={(e) => {
                const f = e.target.files?.[0];
                if (!f) return;
                if (/\.jsonl?$/i.test(f.name)) setFormat("jsonl");
                void f.text().then(setData);
              }}
            />
          </div>
          <Field>
            <FieldLabel>{t("aio.data")}</FieldLabel>
            <Textarea
              rows={10}
              className="font-mono text-mono"
              value={data}
              placeholder={
                format === "csv"
                  ? "input,expected\nHow do I reset my password?,Settings > Security"
                  : '{"input": "Hi", "expected": "Hello"}'
              }
              onChange={(e) => setData(e.target.value)}
            />
            <FieldDescription>
              {format === "csv" ? t("aio.csv_hint") : t("aio.jsonl_hint")}
            </FieldDescription>
          </Field>
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          <Button
            disabled={!data.trim()}
            loading={imp.isPending}
            onClick={() => imp.mutate({ ...refInput, format, data })}
          >
            {t("aio.import")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
