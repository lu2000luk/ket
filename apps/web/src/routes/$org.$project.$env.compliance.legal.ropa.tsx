// `/compliance/legal/ropa` (22 §13.3): the record of processing activities (GDPR Art 30) built from what the environment
// uses, corrected and completed by members, with the recipients, retention and measures it prints and its export.
import { createFileRoute } from "@tanstack/react-router";
import { ClipboardList, Download, Eye, EyeOff, Pencil, Plus, Trash2, Undo2 } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { type EntryField, EntrySheet } from "@/components/legal/entry-sheet";
import { useLegal } from "@/components/legal/parts";
import { legalTabs } from "@/components/legal/tabs";
import { Section, SettingsPage, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { ActionItems } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Disclosure } from "@/components/ui/disclosure";
import { Menu, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { type Activity, lg, openFile } from "@/lib/legal";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

interface Ropa {
  activities: Activity[];
  recipients: { name: string; country?: string | null; purpose?: string | null }[];
  transfers: { name: string; country?: string | null; safeguard?: string | null }[];
  retention: { category: string; days: number | null }[];
  measures: { title: string; gdpr: string; measures: string[] }[];
}

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/ropa")({
  head: () => ({ meta: [{ title: `${t("lg.tab_ropa")} · Ket` }] }),
  component: RopaPage,
});

const fields = (): EntryField[] => [
  { name: "name", label: t("lgra.name"), needed: true, placeholder: t("lgra.name_example") },
  { name: "purpose", label: t("lgsp.purpose"), kind: "long", max: 1000, needed: true },
  {
    name: "legal_basis",
    label: t("lgra.legal_basis"),
    max: 500,
    placeholder: t("lgra.basis_example"),
  },
  { name: "data_subjects", label: t("lgra.data_subjects"), max: 1000, needed: true },
  { name: "data", label: t("lgsp.data"), kind: "long", max: 1000, needed: true },
  { name: "recipients", label: t("lgra.recipients"), kind: "long", max: 1000 },
  { name: "transfers", label: t("lgra.transfers"), kind: "long", max: 1000 },
  { name: "retention", label: t("lgra.retention"), max: 300 },
];

function RopaPage() {
  const { pid, env, base, canRead, canWrite } = useLegal();
  const [sheet, setSheet] = useState<{ entry?: Activity } | null>(null);
  // the closing sheet keeps its activity while it slides out
  const [last, setLast] = useState(sheet);
  if (sheet && sheet !== last) setLast(sheet);
  const update = useSave("ropa.update_manual");
  const download = useOpMutation<{ data: string; filename: string; content_type: string }>(
    "ropa.export",
    { onSuccess: openFile, onError: (e) => toast.error(e) },
  );
  const q = useOpQuery<Ropa>("ropa.get", { project_id: pid, env_id: env.id }, { enabled: canRead });
  if (!canRead) return <NoAccess />;
  const change = (a: Activity, v: Record<string, unknown>) =>
    update.mutateAsync({ project_id: pid, key: a.key, ...v });
  const columns: Column<Activity>[] = [
    {
      id: "name",
      header: t("lgra.name"),
      className: "min-w-56 max-w-80",
      cell: (a) => (
        <span className={cn("flex min-w-0 items-center gap-2", a.hidden && "opacity-60")}>
          <TwoLine primary={a.name} secondary={a.purpose} />
          {a.hidden && <Badge variant="outline">{t("lgsp.hidden_short")}</Badge>}
        </span>
      ),
    },
    {
      id: "basis",
      header: t("lgra.legal_basis"),
      className: "max-w-56",
      cell: (a) => <TwoLine primary={a.legal_basis || "—"} />,
    },
    {
      id: "data",
      header: t("lgsp.data"),
      className: "max-w-72",
      cell: (a) => <TwoLine primary={a.data} secondary={a.data_subjects} />,
    },
    {
      id: "retention",
      header: t("lgra.retention"),
      className: "max-w-36",
      title: (a) => a.retention || undefined,
      cell: (a) => <TwoLine primary={a.retention || "—"} />,
    },
    {
      id: "source",
      header: t("lgsp.source"),
      cell: (a) =>
        a.source === "manual"
          ? t("lgx.manual")
          : a.overridden.length > 0
            ? t("lgx.corrected")
            : t("lgx.generated"),
    },
  ];
  const d = q.data;
  return (
    <SettingsPage
      title={t("nav.legal")}
      tabs={legalTabs(base)}
      actions={
        <>
          <Menu>
            <MenuTrigger render={<Button variant="outline" loading={download.isPending} />}>
              <Download aria-hidden />
              {t("lgra.export")}
            </MenuTrigger>
            <MenuPopup align="end">
              <ActionItems
                actions={(["xlsx", "csv"] as const).map((format) => ({
                  id: format,
                  label: t(`lgra.${format}`),
                  onSelect: () => download.mutate({ project_id: pid, env_id: env.id, format }),
                }))}
                run={(a) => void a.onSelect?.()}
              />
            </MenuPopup>
          </Menu>
          {canWrite && (
            <Button onClick={() => setSheet({})}>
              <Plus aria-hidden />
              {t("lgra.new")}
            </Button>
          )}
        </>
      }
    >
      {q.isError && !d ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="legal-ropa"
          label={t("lg.tab_ropa")}
          lines={2}
          columns={columns}
          rows={d?.activities}
          loading={q.isPending}
          rowKey={(a) => a.key}
          onOpen={(entry) => setSheet({ entry })}
          rowActions={(a) => [
            canWrite && {
              id: "edit",
              label: t("lg.edit"),
              icon: <Pencil aria-hidden />,
              onSelect: () => setSheet({ entry: a }),
            },
            canWrite && {
              id: "hide",
              label: a.hidden ? t("lgx.show") : t("lgx.hide"),
              icon: a.hidden ? <Eye aria-hidden /> : <EyeOff aria-hidden />,
              onSelect: () => change(a, { hidden: !a.hidden }),
            },
            canWrite &&
              a.source === "generated" &&
              a.overridden.length > 0 && {
                id: "reset",
                label: t("lgx.reset"),
                icon: <Undo2 aria-hidden />,
                confirm: {
                  title: t("lgx.reset_title", { name: a.name }),
                  description: t("lgx.reset_body"),
                },
                onSelect: () => change(a, { remove: true }),
              },
            canWrite &&
              a.source === "manual" && {
                id: "remove",
                label: t("lgx.remove"),
                icon: <Trash2 aria-hidden />,
                destructive: true,
                confirm: {
                  title: t("lgx.remove_title", { name: a.name }),
                  description: t("lgra.remove_body"),
                },
                onSelect: () => change(a, { remove: true }),
              },
          ]}
          empty={<EmptyState icon={<ClipboardList aria-hidden />} title={t("lgra.empty")} />}
        />
      )}
      {d && (
        <>
          <Section title={t("lgra.recipients")}>
            <List
              empty={t("lgra.nobody")}
              rows={d.recipients.map((r) => [
                r.name,
                [r.country, d.transfers.find((x) => x.name === r.name)?.safeguard]
                  .filter(Boolean)
                  .join(" · "),
              ])}
            />
          </Section>
          <Section title={t("lgra.retention")}>
            <List
              empty="—"
              rows={d.retention.map((r) => [
                lg("cat", r.category),
                r.days === null
                  ? t("lgra.until_deleted")
                  : r.days === 1
                    ? t("lgra.day")
                    : t("lgra.days", { n: r.days }),
              ])}
            />
          </Section>
          <Section title={t("lgra.measures")} wide>
            <div className="flex flex-col">
              {d.measures.map((m) => (
                <Disclosure
                  key={m.title}
                  title={
                    <span className="flex min-w-0 items-baseline gap-2">
                      <span className="truncate font-medium text-body">{m.title}</span>
                      <span className="shrink-0 text-meta text-muted-foreground">{m.gdpr}</span>
                    </span>
                  }
                  panelClassName="pb-3"
                >
                  <ul className="flex list-disc flex-col gap-1 ps-5 text-body text-muted-foreground">
                    {m.measures.map((x) => (
                      <li key={x}>{x}</li>
                    ))}
                  </ul>
                </Disclosure>
              ))}
            </div>
          </Section>
        </>
      )}
      <EntrySheet
        open={!!sheet}
        entry={last?.entry}
        op="ropa.update_manual"
        title={t("lgra.new")}
        fields={fields()}
        hiddenLabel={t("lgra.hidden")}
        onOpenChange={(o) => !o && setSheet(null)}
      />
    </SettingsPage>
  );
}

function List({ rows, empty }: { rows: [string, string][]; empty: string }) {
  if (rows.length === 0) return <p className="text-body text-muted-foreground">{empty}</p>;
  return (
    <dl className="grid grid-cols-[minmax(0,1fr)_auto] gap-x-6 gap-y-2 text-body">
      {rows.map(([k, v]) => (
        <div key={k} className="contents">
          <dt className="min-w-0 truncate">{k}</dt>
          <dd className="text-end text-muted-foreground tabular-nums">{v || "—"}</dd>
        </div>
      ))}
    </dl>
  );
}
