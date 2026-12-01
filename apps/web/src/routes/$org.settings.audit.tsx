// `/:org/settings/audit` (08 §2.5 Org, 06 §5.9): the audit log explorer (audit.list: actor, op, resource, time
// filters, keyset pages, an entry sheet with the field changes), CSV / JSONL export (audit.export, itself audited),
// tamper-evidence checks (audit.verify, audit.checkpoints) and the streaming sinks (audit_sinks.*: webhook, syslog,
// S3).
import type { Schemas } from "@ket/api";
import { useMutation } from "@tanstack/react-query";
import { createFileRoute, Link } from "@tanstack/react-router";
import { Download, MoreHorizontal, Plus, ShieldCheck, Sparkles } from "lucide-react";
import { type FormEvent, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { MemberAvatar } from "@/components/member-avatar";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import {
  Ago,
  ConfirmDialog,
  Facts,
  Loaded,
  SettingsForm,
  useSave,
  when,
} from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Dialog, DialogHeader, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { useApi, useOpQuery } from "@/lib/api";
import { downloadText, joinCsvPages, useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/settings/audit")({
  head: () => ({ meta: [{ title: `${t("audit.title")} · Ket` }] }),
  component: AuditPage,
});

/** The audit.list / audit.export filters the form sets (empty fields left out). */
export type AuditFilters = Partial<
  Record<"actor_id" | "actor_kind" | "op" | "resource_type" | "resource_id" | "from" | "to", string>
>;
type Entry = NonNullable<Schemas["AuditListOutput"]["entries"]>[number];

const TEXT_FILTERS = [
  ["op", "audit.op", "Op: flags.*", "w-36"],
  ["actor_id", "audit.actor", "", "w-36"],
  ["actor_kind", "audit.actor_kind", "", "w-32"],
  ["resource_type", "audit.resource_type", "", "w-36"],
  ["resource_id", "audit.resource_id", "", "w-36"],
] as const;
// shortcut: an export stops after 10 calls (100,000 entries); narrow the filters for more, or page the Op directly
const MAX_EXPORT_CALLS = 10;

function AuditPage() {
  const { org } = Route.useRouteContext();
  const [filters, setFilters] = useState<AuditFilters>({});
  if (!can(org, "audit:read")) return <NoAccess />;
  return (
    <Page className="gap-8">
      <PageHeader
        title={t("audit.title")}
        actions={can(org, "data:export") && <Export filters={filters} />}
      />
      <Section title={t("audit.log")}>
        <Log filters={filters} onFilters={setFilters} />
      </Section>
      <Section title={t("audit.integrity")} description={t("audit.integrity_body")}>
        <div className="grid grid-cols-1 items-start gap-4 xl:grid-cols-2">
          <Verify />
          <Checkpoints />
        </div>
      </Section>
      <Sinks />
    </Page>
  );
}

function Filters({ onApply }: { onApply: (f: AuditFilters) => void }) {
  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const out: AuditFilters = {};
    for (const [k] of TEXT_FILTERS) {
      const v = String(f.get(k) ?? "").trim();
      if (v) out[k] = v;
    }
    for (const k of ["from", "to"] as const) {
      const v = String(f.get(k) ?? "");
      if (v) out[k] = new Date(v).toISOString();
    }
    onApply(out);
  }
  return (
    <form
      aria-label={t("audit.filters")}
      className="flex min-w-0 flex-wrap items-center gap-2"
      onSubmit={submit}
    >
      {TEXT_FILTERS.map(([name, label, placeholder, width]) => (
        <Input
          key={name}
          name={name}
          size="sm"
          aria-label={t(label)}
          placeholder={placeholder || t(label)}
          autoComplete="off"
          className={width}
        />
      ))}
      <Input
        name="from"
        type="datetime-local"
        size="sm"
        aria-label={t("audit.from")}
        className="w-48"
      />
      <Input
        name="to"
        type="datetime-local"
        size="sm"
        aria-label={t("audit.to")}
        className="w-48"
      />
      <Button type="submit" size="sm" variant="outline">
        {t("compliance.apply")}
      </Button>
    </form>
  );
}

function Log({
  filters,
  onFilters,
}: {
  filters: AuditFilters;
  onFilters: (f: AuditFilters) => void;
}) {
  const { org } = Route.useRouteContext();
  const [open, setOpen] = useState<Entry | null>(null);
  const places = new Map(
    org.projects.flatMap((p) => [
      [p.id, p.name] as const,
      ...p.environments.map((e) => [e.id, `${p.name} / ${e.name}`] as const),
    ]),
  );
  const where = (e: Entry) =>
    (e.env_id && places.get(e.env_id)) ?? (e.project_id && places.get(e.project_id)) ?? null;
  // only environments whose project lets the viewer use the agent: elsewhere the link would open nothing
  const envPaths = new Map(
    org.projects
      .filter((p) => can(p, "agent:read"))
      .flatMap((p) =>
        p.environments.map((e) => [e.id, `/${org.slug}/${p.slug}/${e.slug}`] as const),
      ),
  );
  /** the agent run an entry is by or about: its link opens the agent panel on it */
  const runLink = (e: Entry) => {
    const run =
      e.actor_kind === "agent"
        ? e.actor_id
        : e.resource_id?.startsWith("agr_")
          ? e.resource_id
          : null;
    const base = e.env_id && envPaths.get(e.env_id);
    return run && base ? `${base}/agent/${run}` : null;
  };
  const q = useOpPages<Schemas["AuditListOutput"]>("audit.list", {
    org_id: org.id,
    ...filters,
    limit: 50,
  });
  const rows = q.data?.pages.flatMap((p) => p.entries ?? []);
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;

  const columns: Column<Entry>[] = [
    {
      id: "op",
      header: t("audit.op"),
      title: (e) => e.op,
      cell: (e) => (
        <span className="flex min-w-0 items-center gap-2">
          <span className="truncate font-mono text-mono">{e.op}</span>
          {e.op?.startsWith("read:") && (
            <StatusBadge tone="info" label={t("audit.sensitive_read")} />
          )}
        </span>
      ),
    },
    {
      id: "actor",
      header: t("audit.actor"),
      title: (e) => e.actor_id,
      className: "max-w-56",
      cell: (e) => (
        <span className="flex min-w-0 items-center gap-2">
          {e.actor_kind === "member" && e.actor_id && <MemberAvatar org={org} id={e.actor_id} />}
          <span className="flex min-w-0 flex-col">
            <span className="truncate font-mono text-mono">{e.actor_id}</span>
            <span className="truncate text-meta text-muted-foreground">
              {e.actor_kind}
              {e.on_behalf_of && ` · ${t("audit.on_behalf_of", { id: e.on_behalf_of })}`}
            </span>
          </span>
        </span>
      ),
    },
    {
      id: "resource",
      header: t("audit.resource"),
      title: (e) => e.resource_id ?? undefined,
      className: "max-w-56",
      cell: (e) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate">{e.resource_type}</span>
          {e.resource_id && (
            <span className="truncate font-mono text-meta text-muted-foreground">
              {e.resource_id}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "where",
      header: t("audit.where"),
      className: "max-w-52",
      cell: (e) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate">{where(e) ?? "—"}</span>
          {(e.via || e.ip) && (
            <span className="truncate font-mono text-meta text-muted-foreground">
              {[e.via, e.ip].filter(Boolean).join(" · ")}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "changes",
      header: t("audit.changes"),
      numeric: true,
      cell: (e) => {
        const n = Object.keys(e.changes ?? {}).length;
        return n ? formatNumber(n) : <span className="text-muted-foreground">—</span>;
      },
    },
    {
      id: "at",
      header: t("compliance.time"),
      numeric: true,
      cell: (e) => <Ago at={e.at} />,
    },
  ];

  return (
    <>
      <DataGrid
        id="audit-log"
        label={t("audit.log")}
        columns={columns}
        rows={rows}
        loading={q.isPending}
        rowKey={(e) => e.id ?? ""}
        onOpen={setOpen}
        maxHeight="40rem"
        toolbar={<Filters onApply={onFilters} />}
        empty={
          Object.keys(filters).length ? (
            <EmptyState
              variant="no-results"
              title={t("audit.no_match")}
              action={
                <Button variant="outline" onClick={() => onFilters({})}>
                  {t("filter.clear_all")}
                </Button>
              }
            />
          ) : (
            <EmptyState title={t("audit.empty")} />
          )
        }
        paging={q}
      />
      {open && (
        <EntrySheet
          e={open}
          where={where(open)}
          run={runLink(open)}
          onClose={() => setOpen(null)}
        />
      )}
    </>
  );
}

/** One side of a change: `−`/`+` and the value, objects and arrays as a collapsed tree. */
function Side({ v, sign, label }: { v: unknown; sign: "−" | "+"; label: string }) {
  return (
    <div
      className={`flex min-w-0 gap-1 break-all font-mono text-mono ${sign === "+" ? "text-success-foreground" : "text-destructive-foreground"}`}
    >
      <span aria-hidden>{sign}</span>
      {v !== null && typeof v === "object" ? (
        <JsonInspector value={v} label={label} framed={false} />
      ) : (
        <span>{v === null || v === undefined ? "—" : String(v)}</span>
      )}
    </div>
  );
}

function EntrySheet({
  e,
  where,
  run,
  onClose,
}: {
  e: Entry;
  where: string | null;
  /** the agent run's link (opens the agent panel on it) */
  run: string | null;
  onClose: () => void;
}) {
  const changes = Object.entries(e.changes ?? {});
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup className="[--sheet-w:36rem]">
        <SheetHeader>
          <SheetTitle className="font-mono">{e.op}</SheetTitle>
          <SheetDescription>{when(e.at)}</SheetDescription>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-6">
          {run && (
            <Button
              variant="outline"
              size="sm"
              className="self-start"
              render={<Link to={run as "/"} />}
            >
              <Sparkles aria-hidden />
              {t("audit.open_run")}
            </Button>
          )}
          <Facts
            items={[
              [t("audit.actor"), e.actor_id, true],
              [t("audit.actor_kind"), e.actor_kind],
              ...(e.on_behalf_of
                ? [[t("audit.on_behalf"), e.on_behalf_of, true] as [string, string, boolean]]
                : []),
              [t("audit.resource_type"), e.resource_type],
              [t("audit.resource_id"), e.resource_id, true],
              [t("audit.where"), where],
              [t("audit.via"), e.via],
              [t("security.ip"), e.ip, true],
              [t("audit.key"), e.key_id, true],
              [t("audit.request"), e.request_id, true],
              [t("audit.entry_id"), e.id, true],
            ]}
          />
          <section className="flex flex-col gap-2" aria-label={t("audit.changes")}>
            <h3 className="text-section">{t("audit.changes")}</h3>
            {changes.length === 0 ? (
              <p className="text-body text-muted-foreground">{t("audit.no_changes")}</p>
            ) : (
              <div className="overflow-hidden rounded-xl border">
                {changes.map(([field, v]) => {
                  const [before, after] = Array.isArray(v) && v.length === 2 ? v : [undefined, v];
                  return (
                    <div key={field} className="border-b p-3 last:border-0">
                      <p className="mb-1.5 font-medium font-mono text-mono">{field}</p>
                      <Side v={before} sign="−" label={`${field} ${t("audit.before")}`} />
                      <Side v={after} sign="+" label={`${field} ${t("audit.after")}`} />
                    </div>
                  );
                })}
              </div>
            )}
          </section>
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

function Export({ filters }: { filters: AuditFilters }) {
  const { org } = Route.useRouteContext();
  const api = useApi();
  const run = useMutation({
    mutationFn: async (format: string) => {
      const pages: string[] = [];
      let after: string | undefined;
      for (let i = 0; i < MAX_EXPORT_CALLS; i++) {
        const r = await api.op<Schemas["AuditExportOutput"]>("audit.export", {
          org_id: org.id,
          ...filters,
          format,
          limit: 10_000,
          after,
        });
        pages.push(r.content ?? "");
        after = r.next ?? undefined;
        if (!after) break;
      }
      return {
        format,
        text: format === "csv" ? joinCsvPages(pages) : pages.join(""),
        more: !!after,
      };
    },
    onSuccess: ({ format, text, more }) => {
      downloadText(
        `audit-${org.slug}.${format}`,
        text,
        format === "csv" ? "text/csv" : "application/x-ndjson",
      );
      if (more) toast.success(t("audit.export_truncated"));
    },
    onError: (e) => toast.error(e),
  });
  return (
    <Menu>
      <MenuTrigger render={<Button variant="outline" loading={run.isPending} />}>
        <Download aria-hidden />
        {t("audit.export")}
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuItem onClick={() => run.mutate("csv")}>{t("audit.export_csv")}</MenuItem>
        <MenuItem onClick={() => run.mutate("jsonl")}>{t("audit.export_jsonl")}</MenuItem>
      </MenuPopup>
    </Menu>
  );
}

function Verify() {
  const { org } = Route.useRouteContext();
  const api = useApi();
  const [range, setRange] = useState({ from: "", to: "" });
  const run = useMutation({
    mutationFn: () =>
      api.op<Schemas["AuditVerifyOutput"]>("audit.verify", {
        org_id: org.id,
        from: range.from || undefined,
        to: range.to || undefined,
      }),
    onError: (e) => toast.error(e),
  });
  const r = run.data;
  type Day = NonNullable<Schemas["AuditVerifyOutput"]["days"]>[number];
  const columns: Column<Day>[] = [
    { id: "day", header: t("audit.day"), className: "w-28 max-w-none", cell: (d) => d.day },
    { id: "status", header: t("audit.status"), cell: (d) => <StatusBadge status={d.status} /> },
    {
      id: "entries",
      header: t("audit.entries"),
      numeric: true,
      cell: (d) => formatNumber(d.entry_count ?? 0),
    },
    {
      id: "checkpoint",
      header: t("audit.at_checkpoint"),
      numeric: true,
      cell: (d) => (d.checkpoint_count == null ? "—" : formatNumber(d.checkpoint_count)),
    },
  ];
  return (
    <Panel className="flex flex-col gap-4 p-4">
      <div className="flex flex-col gap-0.5">
        <h3 className="text-section">{t("audit.verify")}</h3>
        <p className="text-meta text-muted-foreground">{t("audit.verify_body")}</p>
      </div>
      <form
        className="flex flex-wrap items-center gap-2"
        onSubmit={(e) => {
          e.preventDefault();
          run.mutate();
        }}
      >
        <Input
          type="date"
          size="sm"
          className="w-40"
          aria-label={t("audit.from_day")}
          value={range.from}
          onChange={(e) => setRange((x) => ({ ...x, from: e.target.value }))}
        />
        <span className="text-meta text-muted-foreground">–</span>
        <Input
          type="date"
          size="sm"
          className="w-40"
          aria-label={t("audit.to_day")}
          value={range.to}
          onChange={(e) => setRange((x) => ({ ...x, to: e.target.value }))}
        />
        <Button type="submit" size="sm" loading={run.isPending}>
          <ShieldCheck aria-hidden />
          {t("audit.verify_run")}
        </Button>
      </form>
      {r && (
        <div className="flex flex-col gap-3" aria-live="polite">
          <p className="flex flex-wrap items-center gap-2 text-body">
            <StatusBadge
              tone={r.ok ? "success" : "error"}
              label={r.ok ? t("audit.chain_ok") : t("audit.chain_bad")}
            />
            <span className="text-muted-foreground">
              {t("audit.range", { from: r.from ?? "", to: r.to ?? "" })}
            </span>
          </p>
          <DataGrid
            label={t("audit.verify")}
            columns={columns}
            rows={r.days ?? []}
            rowKey={(d) => d.day ?? ""}
            controls={false}
            maxHeight="20rem"
            empty={
              <p className="px-3 py-6 text-center text-muted-foreground">{t("audit.no_days")}</p>
            }
          />
          {(r.days ?? [])
            .filter((d) => d.expected_root && d.expected_root !== d.root_hash)
            .map((d) => (
              <p key={d.day} className="break-all font-mono text-destructive-foreground text-mono">
                {d.day}: {t("audit.expected_root", { root: d.expected_root ?? "" })}
              </p>
            ))}
        </div>
      )}
    </Panel>
  );
}

function Checkpoints() {
  const { org } = Route.useRouteContext();
  const q = useOpQuery<Schemas["AuditCheckpointsOutput"]>("audit.checkpoints", { org_id: org.id });
  type Cp = NonNullable<Schemas["AuditCheckpointsOutput"]["checkpoints"]>[number];
  const columns: Column<Cp>[] = [
    { id: "day", header: t("audit.day"), className: "w-28 max-w-none", cell: (c) => c.day },
    {
      id: "root",
      header: t("audit.root"),
      title: (c) => c.root_hash,
      cell: (c) => <span className="font-mono font-normal text-mono">{c.root_hash}</span>,
    },
    {
      id: "entries",
      header: t("audit.entries"),
      numeric: true,
      cell: (c) => formatNumber(c.entry_count ?? 0),
    },
  ];
  return (
    <Panel className="flex flex-col gap-4 p-4">
      <div className="flex flex-col gap-0.5">
        <h3 className="text-section">{t("audit.checkpoints")}</h3>
        <p className="text-meta text-muted-foreground">{t("audit.checkpoints_body")}</p>
      </div>
      <Loaded q={q}>
        {(d) => (
          <DataGrid
            label={t("audit.checkpoints")}
            columns={columns}
            rows={d.checkpoints ?? []}
            rowKey={(c) => c.day ?? ""}
            controls={false}
            maxHeight="20rem"
            empty={
              <p className="px-3 py-6 text-center text-muted-foreground">
                {t("audit.no_checkpoints")}
              </p>
            }
          />
        )}
      </Loaded>
    </Panel>
  );
}

function Sinks() {
  const { org } = Route.useRouteContext();
  const admin = can(org, "compliance:admin");
  const [open, setOpen] = useState(false);
  const q = useOpPages<Schemas["AuditSinksListOutput"]>("audit_sinks.list", {
    org_id: org.id,
    limit: 200,
  });
  const create = useSave("audit_sinks.create", () => setOpen(false), t("audit.sink_created"));
  const columns: Column<Schemas["AuditSink"]>[] = [
    {
      id: "name",
      header: t("kit.name"),
      title: (s) => sinkTarget(s),
      cell: (s) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate">{s.name}</span>
          <span className="truncate font-mono font-normal text-meta text-muted-foreground">
            {sinkTarget(s)}
          </span>
        </span>
      ),
    },
    { id: "kind", header: t("audit.kind"), cell: (s) => s.kind },
    {
      id: "health",
      header: t("audit.status"),
      title: (s) => s.last_error ?? undefined,
      cell: (s) =>
        !s.enabled ? (
          <StatusBadge status="disabled" label={t("settings.disabled")} />
        ) : s.last_error ? (
          <StatusBadge status="failing" label={t("audit.sink_failing", { n: s.failures ?? 0 })} />
        ) : (
          <StatusBadge status="healthy" label={t("audit.sink_healthy")} />
        ),
    },
    {
      id: "delivered",
      header: t("audit.delivered"),
      numeric: true,
      cell: (s) => formatNumber(s.delivered_count ?? 0),
    },
    { id: "last", header: t("audit.last_delivery"), cell: (s) => <Ago at={s.last_delivered_at} /> },
    {
      id: "actions",
      header: <span className="sr-only">{t("audit.sink_actions")}</span>,
      label: t("audit.sink_actions"),
      hideable: false,
      className: "w-40",
      cell: (s) => <SinkActions s={s} admin={admin} />,
    },
  ];
  return (
    <Section
      title={t("audit.sinks")}
      description={t("audit.sinks_body")}
      actions={
        admin && (
          <Button size="sm" variant="outline" onClick={() => setOpen(true)}>
            <Plus aria-hidden />
            {t("audit.add_sink")}
          </Button>
        )
      }
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="audit-sinks"
          label={t("audit.sinks")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.sinks ?? [])}
          paging={q}
          loading={q.isPending}
          rowKey={(s) => s.id ?? ""}
          controls={false}
          empty={<EmptyState title={t("audit.no_sinks")} />}
        />
      )}
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogPopup className="max-w-xl">
          <DialogHeader>
            <DialogTitle>{t("audit.add_sink")}</DialogTitle>
          </DialogHeader>
          <SettingsForm
            dialog
            value={{ kind: "webhook", publish_checkpoints: false, backfill: false }}
            saveLabel={t("settings.create")}
            pending={create.isPending}
            fields={[
              { name: "name", label: t("kit.name"), kind: "text", required: true },
              {
                name: "kind",
                label: t("audit.kind"),
                kind: "select",
                options: [
                  { value: "webhook", label: "webhook" },
                  { value: "syslog", label: "syslog" },
                  { value: "s3", label: "s3" },
                ],
              },
              {
                name: "config",
                label: t("audit.config"),
                kind: "json",
                required: true,
                help: t("audit.config_help"),
                placeholder: '{"url": "https://siem.example.com/ket"}',
              },
              {
                name: "secret",
                label: t("audit.secret"),
                kind: "secret",
                help: t("audit.secret_help"),
              },
              {
                name: "publish_checkpoints",
                label: t("audit.publish_checkpoints"),
                kind: "bool",
                optional: true,
              },
              { name: "backfill", label: t("audit.backfill"), kind: "bool", optional: true },
            ]}
            // the form diff leaves out unchanged defaults: kind is required by the Op
            onSave={(c) => create.mutate({ org_id: org.id, kind: "webhook", ...c })}
          />
        </DialogPopup>
      </Dialog>
    </Section>
  );
}

const sinkTarget = (s: Schemas["AuditSink"]) =>
  typeof s.config?.url === "string"
    ? s.config.url
    : typeof s.config?.host === "string"
      ? `${s.config.host}:${String(s.config.port ?? "")}`
      : "";

function SinkActions({ s, admin }: { s: Schemas["AuditSink"]; admin: boolean }) {
  const { org } = Route.useRouteContext();
  const [confirm, setConfirm] = useState(false);
  const update = useSave("audit_sinks.update");
  const remove = useSave("audit_sinks.delete", undefined, t("audit.sink_deleted"));
  const test = useSave<Schemas["AuditSinksTestOutput"]>(
    "audit_sinks.test",
    (r) =>
      r.ok
        ? toast.success(t("audit.test_ok", { ms: r.latency_ms ?? 0 }))
        : toast.error(new Error(r.error ?? t("audit.test_failed"))),
    null,
  );
  const ids = { org_id: org.id, id: s.id };
  return (
    <span className="flex items-center justify-end gap-1">
      <Switch
        aria-label={t("audit.enable_sink", { name: s.name ?? "" })}
        checked={!!s.enabled}
        disabled={!admin || update.isPending}
        onCheckedChange={(on) => update.mutate({ ...ids, enabled: on })}
      />
      {admin && (
        <>
          <Button
            size="sm"
            variant="ghost"
            loading={test.isPending}
            aria-label={t("audit.test_sink", { name: s.name ?? "" })}
            onClick={() => test.mutate(ids)}
          >
            {t("audit.test")}
          </Button>
          <Menu>
            <MenuTrigger
              render={
                <Button
                  size="icon-sm"
                  variant="ghost"
                  aria-label={t("audit.more_actions", { name: s.name ?? "" })}
                />
              }
            >
              <MoreHorizontal aria-hidden />
            </MenuTrigger>
            <MenuPopup align="end">
              <MenuItem onClick={() => test.mutate(ids)}>{t("audit.test")}</MenuItem>
              <MenuSeparator />
              <MenuItem variant="destructive" onClick={() => setConfirm(true)}>
                {t("audit.delete_sink", { name: s.name ?? "" })}
              </MenuItem>
            </MenuPopup>
          </Menu>
          <ConfirmDialog
            open={confirm}
            onOpenChange={setConfirm}
            title={t("audit.delete_title", { name: s.name ?? "" })}
            description={t("audit.delete_body")}
            onConfirm={() => remove.mutate(ids)}
          />
        </>
      )}
    </span>
  );
}
