// `/compliance/legal/subprocessors` (22 §13.2): who the install sends personal data to, corrected or added by a member,
// what changed since the published list with "Publish and notify", and who subscribed to it.
import { createFileRoute, Link } from "@tanstack/react-router";
import { Bell, ExternalLink, Eye, EyeOff, Pencil, Plus, Trash2, Undo2, Users } from "lucide-react";
import { useState } from "react";
import { MaybeMasked } from "@/components/compliance/parts";
import { CountryValue } from "@/components/data/parts";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { SearchTabs } from "@/components/detail";
import { type EntryField, EntrySheet } from "@/components/legal/entry-sheet";
import { NoticeDialog } from "@/components/legal/notice-dialog";
import { FactChanges, Find, NoMatch, useLegal, useSearch } from "@/components/legal/parts";
import { legalTabs } from "@/components/legal/tabs";
import { Panel } from "@/components/page";
import { Ago, SettingsPage, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { copyAction } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { useOpPages } from "@/lib/data";
import { languageName } from "@/lib/dsr";
import { t } from "@/lib/i18n";
import { type FactChange, lg, lgOptions, MECHANISMS, type Subprocessor } from "@/lib/legal";
import { cn } from "@/lib/utils";

interface Page {
  document_id: string | null;
  published_version: number | null;
  pending: FactChange[];
  entries: Subprocessor[];
  next: string | null;
}
interface Subscriber {
  id: string;
  email: string | null;
  status: "pending" | "confirmed" | "unsubscribed";
  locale: string | null;
  masked: boolean;
  created_at: string;
  confirmed_at: string | null;
}

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/subprocessors")({
  validateSearch: (s: Record<string, unknown>): { view?: "subscribers" } =>
    s.view === "subscribers" ? { view: "subscribers" } : {},
  head: () => ({ meta: [{ title: `${t("lg.tab_subprocessors")} · Ket` }] }),
  component: SubprocessorsPage,
});

const fields = (): EntryField[] => [
  { name: "name", label: t("lgsp.name"), needed: true },
  { name: "purpose", label: t("lgsp.purpose"), kind: "long", max: 500, needed: true },
  { name: "data", label: t("lgsp.data"), kind: "long", max: 500, needed: true },
  { name: "category", label: t("lgsp.category"), max: 60, half: true, placeholder: "hosting" },
  { name: "host", label: t("lgsp.host"), max: 255, half: true, mono: true },
  { name: "location", label: t("lgsp.location"), max: 200, half: true },
  {
    name: "country",
    label: t("lgsp.country"),
    max: 2,
    half: true,
    mono: true,
    placeholder: "DE",
    check: [/^[A-Z]{2}$/, t("lgsp.country_bad")],
  },
  {
    name: "mechanism",
    label: t("lgsp.mechanism"),
    kind: "select",
    options: lgOptions("mech", MECHANISMS),
  },
  {
    name: "dpa_url",
    label: t("lgsp.dpa_url"),
    max: 500,
    mono: true,
    placeholder: "https://example.com/dpa",
    check: [/^https?:\/\/[^\s<>"]+$/, t("lgsp.url_bad")],
  },
  { name: "since", label: t("lgsp.since"), kind: "date", half: true },
];

function SubprocessorsPage() {
  const { base, canRead, canWrite } = useLegal();
  const { view } = Route.useSearch();
  const [sheet, setSheet] = useState<{ entry?: Subprocessor } | null>(null);
  // the closing sheet keeps its entry while it slides out
  const [last, setLast] = useState(sheet);
  if (sheet && sheet !== last) setLast(sheet);
  const [notifying, setNotifying] = useState(false);
  if (!canRead) return <NoAccess />;
  return (
    <SettingsPage
      title={t("nav.legal")}
      tabs={legalTabs(base)}
      actions={
        canWrite && (
          <Button onClick={() => setSheet({})}>
            <Plus aria-hidden />
            {t("lgsp.new")}
          </Button>
        )
      }
    >
      <SearchTabs
        label={t("lgsp.views")}
        tabs={[
          { label: t("lgsp.list"), search: {}, active: !view },
          { label: t("lgsp.subscribers"), search: { view: "subscribers" }, active: !!view },
        ]}
      />
      {view ? (
        <Subscribers />
      ) : (
        <Entries onEdit={(entry) => setSheet({ entry })} onNotify={() => setNotifying(true)} />
      )}
      <EntrySheet
        open={!!sheet}
        entry={last?.entry}
        op="subprocessors.update_entry"
        title={t("lgsp.new")}
        fields={fields()}
        hiddenLabel={t("lgsp.hidden")}
        onOpenChange={(o) => !o && setSheet(null)}
      />
      <NoticeDialog open={notifying} onOpenChange={setNotifying} />
    </SettingsPage>
  );
}

function Entries({
  onEdit,
  onNotify,
}: {
  onEdit: (e: Subprocessor) => void;
  onNotify: () => void;
}) {
  const { pid, env, params, canWrite, canAdmin } = useLegal();
  const find = useSearch();
  const update = useSave("subprocessors.update_entry");
  const q = useOpPages<Page>("subprocessors.list", {
    project_id: pid,
    env_id: env.id,
    q: find.q,
    limit: 100,
  });
  const head = q.data?.pages[0];
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const change = (e: Subprocessor, v: Record<string, unknown>) =>
    update.mutateAsync({ project_id: pid, key: e.key, ...v });
  const columns: Column<Subprocessor>[] = [
    {
      id: "name",
      header: t("lgsp.name"),
      className: "min-w-52",
      cell: (e) => (
        <span className={cn("flex min-w-0 items-center gap-2", e.hidden && "opacity-60")}>
          <TwoLine
            primary={e.name}
            secondary={[lg("cat", e.category), e.host].filter(Boolean).join(" · ")}
          />
          {e.hidden ? (
            <Badge variant="outline">{t("lgsp.hidden_short")}</Badge>
          ) : (
            e.change && (
              <Badge variant={e.change === "added" ? "success" : "warning"}>
                {t(e.change === "added" ? "lgsp.added" : "lgsp.changed")}
              </Badge>
            )
          )}
        </span>
      ),
    },
    {
      id: "purpose",
      header: t("lgsp.purpose"),
      className: "min-w-48 max-w-80",
      cell: (e) => <TwoLine primary={e.purpose ?? "—"} secondary={e.data} />,
    },
    {
      id: "place",
      header: t("lgsp.location"),
      className: "max-w-48",
      cell: (e) =>
        e.missing.includes("location") ? (
          <Missing />
        ) : e.country ? (
          <CountryValue code={e.country} city={e.location} />
        ) : (
          (e.location ?? "—")
        ),
    },
    {
      id: "mechanism",
      header: t("lgsp.mechanism"),
      cell: (e) =>
        e.missing.includes("mechanism") ? (
          <Missing />
        ) : e.transfer || e.mechanism ? (
          lg("mech", e.mechanism)
        ) : (
          <span className="text-muted-foreground">{t("lgsp.in_eea")}</span>
        ),
    },
    {
      id: "source",
      header: t("lgsp.source"),
      cell: (e) =>
        e.source === "manual"
          ? t("lgx.manual")
          : e.overridden.length > 0
            ? t("lgx.corrected")
            : t("lgx.generated"),
    },
    {
      id: "since",
      header: t("lgsp.since"),
      defaultHidden: true,
      cell: (e) => <Ago at={e.since} />,
    },
  ];
  return (
    <>
      {/* a notice may come above the list: nothing below is drawn before that is known */}
      {!head && <span hidden data-unmeasured />}
      {head && head.document_id === null ? (
        <Panel className="flex flex-wrap items-center justify-between gap-3 p-4">
          <p className="min-w-0 text-body">{t("lgsp.not_published")}</p>
          <Button
            variant="outline"
            size="sm"
            render={<Link to="/$org/$project/$env/compliance/legal/policies" params={params} />}
          >
            {t("lgsp.publish_list")}
          </Button>
        </Panel>
      ) : (
        head &&
        head.pending.length > 0 && (
          <Panel className="flex flex-col gap-3 p-4">
            <div className="flex flex-wrap items-center justify-between gap-3">
              <h2 className="text-section">
                {t("lgsp.pending", { n: head.published_version ?? 0 })}
              </h2>
              {canAdmin && (
                <Button size="sm" onClick={onNotify}>
                  <Bell aria-hidden />
                  {t("lgsp.notify")}
                </Button>
              )}
            </div>
            <FactChanges changes={head.pending} />
          </Panel>
        )
      )}
      <DataGrid
        id="legal-subprocessors"
        label={t("lg.tab_subprocessors")}
        lines={2}
        columns={columns}
        rows={q.data?.pages.flatMap((p) => p.entries)}
        loading={q.isPending}
        rowKey={(e) => e.key}
        onOpen={onEdit}
        rowActions={(e) => [
          canWrite && {
            id: "edit",
            label: t("lg.edit"),
            icon: <Pencil aria-hidden />,
            onSelect: () => onEdit(e),
          },
          canWrite && {
            id: "hide",
            label: e.hidden ? t("lgx.show") : t("lgx.hide"),
            icon: e.hidden ? <Eye aria-hidden /> : <EyeOff aria-hidden />,
            onSelect: () => change(e, { hidden: !e.hidden }),
          },
          !!e.dpa_url && {
            id: "dpa",
            label: t("lgsp.open_dpa"),
            icon: <ExternalLink aria-hidden />,
            href: e.dpa_url,
            newTab: true,
          },
          copyAction("copy", t("lgsp.copy_name"), e.name),
          "separator",
          canWrite &&
            e.source === "generated" &&
            e.overridden.length > 0 && {
              id: "reset",
              label: t("lgx.reset"),
              icon: <Undo2 aria-hidden />,
              confirm: {
                title: t("lgx.reset_title", { name: e.name }),
                description: t("lgx.reset_body"),
              },
              onSelect: () => change(e, { remove: true }),
            },
          canWrite &&
            e.source === "manual" && {
              id: "remove",
              label: t("lgx.remove"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: {
                title: t("lgx.remove_title", { name: e.name }),
                description: t("lgsp.remove_body"),
              },
              onSelect: () => change(e, { remove: true }),
            },
        ]}
        toolbar={<Find label={t("lgsp.search")} value={find.text} onChange={find.setText} />}
        empty={
          find.q ? (
            <NoMatch onClear={() => find.setText("")} />
          ) : (
            <EmptyState icon={<Users aria-hidden />} title={t("lgsp.empty")} />
          )
        }
        paging={q}
      />
    </>
  );
}

const Missing = () => <Badge variant="warning">{t("lgsp.missing")}</Badge>;

const SUB_TONE = { pending: "neutral", confirmed: "success", unsubscribed: "neutral" } as const;

function Subscribers() {
  const { pid, canWrite } = useLegal();
  const remove = useSave("subprocessor_subscribers.remove", undefined, t("lgsp.sub_removed"));
  const q = useOpPages<{ subscribers: Subscriber[]; next: string | null }>(
    "subprocessor_subscribers.list",
    { project_id: pid, limit: 50 },
  );
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const columns: Column<Subscriber>[] = [
    {
      id: "email",
      header: t("lgp.email"),
      className: "min-w-56",
      cell: (s) => (s.masked ? <MaybeMasked value={null} /> : s.email),
    },
    {
      id: "status",
      header: t("lgd.status"),
      cell: (s) => (
        <StatusBadge status={s.status} tone={SUB_TONE[s.status]} label={t(`lgsp.s_${s.status}`)} />
      ),
    },
    {
      id: "locale",
      header: t("lg.language"),
      cell: (s) => (s.locale ? languageName(s.locale) : "—"),
    },
    { id: "since", header: t("lg.created"), cell: (s) => <Ago at={s.created_at} /> },
  ];
  return (
    <DataGrid
      id="legal-subscribers"
      label={t("lgsp.subscribers")}
      columns={columns}
      rows={q.data?.pages.flatMap((p) => p.subscribers)}
      loading={q.isPending}
      rowKey={(s) => s.id}
      rowActions={(s) => [
        !!s.email && copyAction("copy", t("lgsp.copy_email"), s.email),
        canWrite && {
          id: "remove",
          label: t("lgsp.sub_remove"),
          icon: <Trash2 aria-hidden />,
          destructive: true,
          confirm: {
            title: t("lgsp.sub_remove_title", { email: s.email ?? "•••" }),
            description: t("lgsp.sub_remove_body"),
          },
          onSelect: () => remove.mutateAsync({ project_id: pid, id: s.id }),
        },
      ]}
      empty={<EmptyState icon={<Users aria-hidden />} title={t("lgsp.sub_empty")} />}
      paging={q}
    />
  );
}
