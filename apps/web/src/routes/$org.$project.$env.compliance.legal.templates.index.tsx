// `/compliance/legal/templates` (22 §12): the built-in texts, the ones written here and those of the repository.
import { createFileRoute, Link } from "@tanstack/react-router";
import { CopyPlus, FilePlus2, Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { type NewTemplate, NewTemplateDialog } from "@/components/legal/new-template";
import { Find, linkClass, NoMatch, useLegal, useSearch } from "@/components/legal/parts";
import { legalTabs } from "@/components/legal/tabs";
import { Ago, SettingsPage, useSave } from "@/components/settings/kit";
import { NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import { DOC_TYPES, type LegalTemplate, lg, lgOptions } from "@/lib/legal";

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/templates/")({
  head: () => ({ meta: [{ title: `${t("lg.tab_templates")} · Ket` }] }),
  component: TemplatesPage,
});

function TemplatesPage() {
  const { pid, base, params, canRead, canWrite, canDelete } = useLegal();
  const navigate = Route.useNavigate();
  const find = useSearch();
  const [type, setType] = useState("");
  const [source, setSource] = useState("");
  const [creating, setCreating] = useState<NewTemplate | null>(null);
  const remove = useSave("legal_templates.delete", undefined, t("lgt.deleted"));
  const q = useOpPages<{ templates: LegalTemplate[]; next: string | null }>(
    "legal_templates.list",
    {
      project_id: pid,
      q: find.q,
      type: type || undefined,
      source: source || undefined,
      limit: 50,
    },
    { enabled: canRead },
  );
  if (!canRead) return <NoAccess />;
  const open = (id: string) =>
    void navigate({
      to: "/$org/$project/$env/compliance/legal/templates/$templateId",
      params: { ...params, templateId: id },
    });
  const columns: Column<LegalTemplate>[] = [
    {
      id: "name",
      header: t("lgp.name"),
      className: "min-w-60",
      cell: (x) => (
        <TwoLine
          primary={
            <Link
              to="/$org/$project/$env/compliance/legal/templates/$templateId"
              params={{ ...params, templateId: x.id }}
              className={linkClass}
            >
              {x.name}
            </Link>
          }
          secondary={<span className="font-mono">{x.key}</span>}
        />
      ),
    },
    { id: "type", header: t("lgd.type"), cell: (x) => lg("type", x.type) },
    { id: "audience", header: t("lg.audience"), cell: (x) => lg("aud", x.audience) },
    { id: "source", header: t("lgt.source"), cell: (x) => lg("src", x.source) },
    {
      id: "version",
      header: t("lg.version"),
      cell: (x) => (
        <span className="tabular-nums">
          {x.version || "—"}
          {x.has_draft && (
            <span className="ms-2 text-meta text-muted-foreground">{t("lgt.draft")}</span>
          )}
        </span>
      ),
    },
    { id: "updated", header: t("lg.updated"), cell: (x) => <Ago at={x.updated_at} /> },
  ];
  return (
    <SettingsPage
      title={t("nav.legal")}
      tabs={legalTabs(base)}
      actions={
        canWrite && (
          <Button onClick={() => setCreating({})}>
            <Plus aria-hidden />
            {t("lgt.new")}
          </Button>
        )
      }
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="legal-templates"
          label={t("lg.tab_templates")}
          lines={2}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.templates)}
          loading={q.isPending}
          rowKey={(x) => x.id}
          onOpen={(x) => open(x.id)}
          rowActions={(x) => [
            canWrite && {
              id: "document",
              label: t("lgt.new_document"),
              icon: <FilePlus2 aria-hidden />,
              ...(x.version > 0
                ? { href: `${base}?new=1&template=${x.id}` }
                : { disabled: t("lgt.never_published") }),
            },
            canWrite && {
              id: "duplicate",
              label: t("lgt.duplicate"),
              icon: <CopyPlus aria-hidden />,
              onSelect: () => setCreating({ copy: x }),
            },
            canDelete &&
              x.source === "stored" && {
                id: "delete",
                label: t("lgt.delete"),
                icon: <Trash2 aria-hidden />,
                destructive: true,
                confirm: {
                  title: t("lgt.delete_title", { name: x.name }),
                  description: t("lgt.delete_body"),
                },
                onSelect: () => remove.mutateAsync({ project_id: pid, id: x.id }),
              },
          ]}
          toolbar={
            <>
              <Find label={t("lgt.search")} value={find.text} onChange={find.setText} />
              <Choice
                label={t("lgd.type")}
                value={type}
                options={[{ value: "", label: t("lg.any_type") }, ...lgOptions("type", DOC_TYPES)]}
                onChange={setType}
              />
              <Choice
                label={t("lgt.source")}
                value={source}
                options={[
                  { value: "", label: t("lgt.any_source") },
                  ...lgOptions("src", ["builtin", "stored", "repo"]),
                ]}
                onChange={setSource}
              />
            </>
          }
          empty={
            <NoMatch
              onClear={() => {
                find.setText("");
                setType("");
                setSource("");
              }}
            />
          }
          paging={q}
        />
      )}
      <NewTemplateDialog
        value={creating}
        onClose={() => setCreating(null)}
        onCreated={(x) => open(x.id)}
      />
    </SettingsPage>
  );
}
