// `/:org/settings/audit` (08 §2.5 Org, 06 §5.9): the audit log explorer (audit.list: actor, op, resource, time
// filters, keyset pages), CSV / JSONL export (audit.export, itself audited), tamper-evidence checks (audit.verify,
// audit.checkpoints) and the streaming sinks (audit_sinks.*: webhook, syslog, S3).
import type { Schemas } from "@ket/api";
import { useMutation } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Download, Plus, ShieldCheck } from "lucide-react";
import { type FormEvent, useState } from "react";
import { StateBadge } from "@/components/compliance/parts";
import { Choice, LoadMore } from "@/components/data/parts";
import { MemberAvatar } from "@/components/member-avatar";
import {
  ConfirmButton,
  Loaded,
  Section,
  SettingsForm,
  SettingsPage,
  useSave,
  when,
} from "@/components/settings/kit";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogDescription,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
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

const TEXT_FILTERS = ["actor_id", "actor_kind", "op", "resource_type", "resource_id"] as const;
// shortcut: an export stops after 10 calls (100,000 entries); narrow the filters for more, or page the Op directly
const MAX_EXPORT_CALLS = 10;

function AuditPage() {
  const { org } = Route.useRouteContext();
  const [filters, setFilters] = useState<AuditFilters>({});
  if (!can(org, "audit:read")) return <NoAccess />;
  return (
    <SettingsPage title={t("audit.title")} description={t("audit.body")}>
      <Section
        title={t("audit.log")}
        actions={can(org, "data:export") && <Export filters={filters} />}
      >
        <Filters onApply={setFilters} />
        <Log filters={filters} />
      </Section>
      <Verify />
      <Checkpoints />
      <Sinks />
    </SettingsPage>
  );
}

function Filters({ onApply }: { onApply: (f: AuditFilters) => void }) {
  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const out: AuditFilters = {};
    for (const k of TEXT_FILTERS) {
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
      className="mb-4 flex flex-wrap items-end gap-3"
      onSubmit={submit}
    >
      <Field className="w-52">
        <FieldLabel>{t("audit.actor")}</FieldLabel>
        <Input name="actor_id" placeholder="mem_…" autoComplete="off" />
      </Field>
      <Field className="w-36">
        <FieldLabel>{t("audit.actor_kind")}</FieldLabel>
        <Input name="actor_kind" placeholder="member" />
      </Field>
      <Field className="w-44">
        <FieldLabel>{t("audit.op")}</FieldLabel>
        <Input name="op" placeholder="flags.*" />
      </Field>
      <Field className="w-36">
        <FieldLabel>{t("audit.resource_type")}</FieldLabel>
        <Input name="resource_type" placeholder="flags" />
      </Field>
      <Field className="w-52">
        <FieldLabel>{t("audit.resource_id")}</FieldLabel>
        <Input name="resource_id" autoComplete="off" />
      </Field>
      <Field className="w-52">
        <FieldLabel>{t("audit.from")}</FieldLabel>
        <Input name="from" type="datetime-local" />
      </Field>
      <Field className="w-52">
        <FieldLabel>{t("audit.to")}</FieldLabel>
        <Input name="to" type="datetime-local" />
      </Field>
      <Button type="submit" variant="outline">
        {t("compliance.apply")}
      </Button>
    </form>
  );
}

function Log({ filters }: { filters: AuditFilters }) {
  const { org } = Route.useRouteContext();
  const projects = new Map(
    org.projects.flatMap((p) => [
      [p.id, p.name] as const,
      ...p.environments.map((e) => [e.id, `${p.name} / ${e.name}`] as const),
    ]),
  );
  const q = useOpPages<Schemas["AuditListOutput"]>("audit.list", {
    org_id: org.id,
    ...filters,
    limit: 50,
  });
  const rows = q.data?.pages.flatMap((p) => p.entries ?? []) ?? [];
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <Skeleton className="h-48 w-full" />;
  if (rows.length === 0) return <p className="text-muted-foreground text-sm">{t("audit.empty")}</p>;
  return (
    <>
      <div className="overflow-x-auto">
        <Table aria-label={t("audit.log")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("compliance.time")}</TableHead>
              <TableHead>{t("audit.actor")}</TableHead>
              <TableHead>{t("audit.op")}</TableHead>
              <TableHead>{t("audit.resource")}</TableHead>
              <TableHead>{t("audit.where")}</TableHead>
              <TableHead>{t("audit.changes")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {rows.map((e) => {
              const changes = Object.keys(e.changes ?? {}).length > 0;
              return (
                <TableRow key={e.id}>
                  <TableCell className="whitespace-nowrap align-top text-xs tabular-nums">
                    {when(e.at)}
                  </TableCell>
                  <TableCell className="align-top">
                    <span className="block text-muted-foreground text-xs">{e.actor_kind}</span>
                    <span className="flex items-center gap-1.5">
                      {e.actor_kind === "member" && e.actor_id && (
                        <MemberAvatar org={org} id={e.actor_id} />
                      )}
                      <span className="font-mono text-xs">{e.actor_id}</span>
                    </span>
                    {e.on_behalf_of && (
                      <span className="block text-muted-foreground text-xs">
                        {t("audit.on_behalf_of", { id: e.on_behalf_of })}
                      </span>
                    )}
                  </TableCell>
                  <TableCell className="align-top">
                    <span className="font-mono text-xs">{e.op}</span>
                    {e.op?.startsWith("read:") && (
                      <Badge variant="info" className="ml-1">
                        {t("audit.sensitive_read")}
                      </Badge>
                    )}
                  </TableCell>
                  <TableCell className="align-top font-mono text-xs">
                    {e.resource_type}
                    {e.resource_id && <span className="block break-all">{e.resource_id}</span>}
                  </TableCell>
                  <TableCell className="align-top text-xs">
                    {(e.env_id && projects.get(e.env_id)) ??
                      (e.project_id && projects.get(e.project_id)) ??
                      "—"}
                    {(e.via || e.ip) && (
                      <span className="block text-muted-foreground">
                        {[e.via, e.ip].filter(Boolean).join(" · ")}
                      </span>
                    )}
                  </TableCell>
                  <TableCell className="max-w-md align-top">
                    {changes ? (
                      <details>
                        <summary className="cursor-pointer text-xs">
                          {t("audit.fields", { n: Object.keys(e.changes ?? {}).length })}
                        </summary>
                        <pre className="mt-1 max-h-64 overflow-auto rounded bg-muted p-2 font-mono text-xs">
                          {JSON.stringify(e.changes, null, 2)}
                        </pre>
                      </details>
                    ) : (
                      <span className="text-muted-foreground text-xs">—</span>
                    )}
                  </TableCell>
                </TableRow>
              );
            })}
          </TableBody>
        </Table>
      </div>
      <p className="mt-2 text-muted-foreground text-xs" aria-live="polite">
        {t("compliance.loaded", { n: formatNumber(rows.length) })}
      </p>
      <LoadMore q={q} />
    </>
  );
}

function Export({ filters }: { filters: AuditFilters }) {
  const { org } = Route.useRouteContext();
  const api = useApi();
  const [format, setFormat] = useState("csv");
  const run = useMutation({
    mutationFn: async () => {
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
      return { text: format === "csv" ? joinCsvPages(pages) : pages.join(""), more: !!after };
    },
    onSuccess: ({ text, more }) => {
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
    <div className="flex flex-wrap items-center gap-2">
      <Choice
        label={t("audit.format")}
        value={format}
        options={[
          { value: "csv", label: "CSV" },
          { value: "jsonl", label: "JSONL" },
        ]}
        onChange={setFormat}
      />
      <Button size="sm" variant="outline" loading={run.isPending} onClick={() => run.mutate()}>
        <Download aria-hidden />
        {t("audit.export")}
      </Button>
    </div>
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
  return (
    <Section title={t("audit.verify")} description={t("audit.verify_body")}>
      <form
        className="flex flex-wrap items-end gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          run.mutate();
        }}
      >
        <Field className="w-44">
          <FieldLabel>{t("audit.from_day")}</FieldLabel>
          <Input
            type="date"
            value={range.from}
            onChange={(e) => setRange((x) => ({ ...x, from: e.target.value }))}
          />
        </Field>
        <Field className="w-44">
          <FieldLabel>{t("audit.to_day")}</FieldLabel>
          <Input
            type="date"
            value={range.to}
            onChange={(e) => setRange((x) => ({ ...x, to: e.target.value }))}
          />
        </Field>
        <Button type="submit" loading={run.isPending}>
          <ShieldCheck aria-hidden />
          {t("audit.verify_run")}
        </Button>
      </form>
      {r && (
        <div className="mt-4 flex flex-col gap-3" aria-live="polite">
          <p className="flex items-center gap-2 text-sm">
            <Badge variant={r.ok ? "success" : "error"}>
              {r.ok ? t("audit.chain_ok") : t("audit.chain_bad")}
            </Badge>
            {t("audit.range", { from: r.from ?? "", to: r.to ?? "" })}
          </p>
          {(r.days ?? []).length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("audit.no_days")}</p>
          ) : (
            <Table aria-label={t("audit.verify")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("audit.day")}</TableHead>
                  <TableHead>{t("audit.status")}</TableHead>
                  <TableHead>{t("audit.entries")}</TableHead>
                  <TableHead>{t("audit.at_checkpoint")}</TableHead>
                  <TableHead>{t("audit.root")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(r.days ?? []).map((d) => (
                  <TableRow key={d.day}>
                    <TableCell className="whitespace-nowrap">{d.day}</TableCell>
                    <TableCell>
                      <StateBadge state={d.status} />
                    </TableCell>
                    <TableCell className="tabular-nums">{d.entry_count ?? 0}</TableCell>
                    <TableCell className="tabular-nums">{d.checkpoint_count ?? "—"}</TableCell>
                    <TableCell
                      className="max-w-64 truncate font-mono text-xs"
                      title={d.root_hash ?? ""}
                    >
                      {d.root_hash ?? "—"}
                      {d.expected_root && d.expected_root !== d.root_hash && (
                        <div
                          className="truncate text-destructive-foreground"
                          title={d.expected_root}
                        >
                          {t("audit.expected_root", { root: d.expected_root })}
                        </div>
                      )}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
        </div>
      )}
    </Section>
  );
}

function Checkpoints() {
  const { org } = Route.useRouteContext();
  const q = useOpQuery<Schemas["AuditCheckpointsOutput"]>("audit.checkpoints", { org_id: org.id });
  return (
    <Section title={t("audit.checkpoints")} description={t("audit.checkpoints_body")}>
      <Loaded q={q}>
        {(d) =>
          (d.checkpoints ?? []).length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("audit.no_checkpoints")}</p>
          ) : (
            <Table aria-label={t("audit.checkpoints")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("audit.day")}</TableHead>
                  <TableHead>{t("audit.entries")}</TableHead>
                  <TableHead>{t("audit.root")}</TableHead>
                  <TableHead>{t("audit.prev_root")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.checkpoints ?? []).map((c) => (
                  <TableRow key={c.day}>
                    <TableCell className="whitespace-nowrap">{c.day}</TableCell>
                    <TableCell className="tabular-nums">{c.entry_count}</TableCell>
                    <TableCell className="max-w-56 truncate font-mono text-xs" title={c.root_hash}>
                      {c.root_hash}
                    </TableCell>
                    <TableCell
                      className="max-w-56 truncate font-mono text-xs"
                      title={c.prev_root_hash}
                    >
                      {c.prev_root_hash}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )
        }
      </Loaded>
    </Section>
  );
}

function Sinks() {
  const { org } = Route.useRouteContext();
  const admin = can(org, "compliance:admin");
  const [open, setOpen] = useState(false);
  const q = useOpQuery<Schemas["AuditSinksListOutput"]>("audit_sinks.list", {
    org_id: org.id,
    limit: 200,
  });
  const create = useSave("audit_sinks.create", () => setOpen(false), t("audit.sink_created"));
  return (
    <Section
      title={t("audit.sinks")}
      description={t("audit.sinks_body")}
      actions={
        admin && (
          <Button size="sm" onClick={() => setOpen(true)}>
            <Plus aria-hidden />
            {t("audit.add_sink")}
          </Button>
        )
      }
    >
      <Loaded q={q}>
        {(d) =>
          (d.sinks ?? []).length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("audit.no_sinks")}</p>
          ) : (
            <Table aria-label={t("audit.sinks")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("kit.name")}</TableHead>
                  <TableHead>{t("audit.kind")}</TableHead>
                  <TableHead>{t("audit.delivered")}</TableHead>
                  <TableHead>{t("audit.sink_enabled")}</TableHead>
                  <TableHead>
                    <span className="sr-only">{t("audit.sink_actions")}</span>
                  </TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.sinks ?? []).map((s) => (
                  <SinkRow key={s.id} s={s} admin={admin} />
                ))}
              </TableBody>
            </Table>
          )
        }
      </Loaded>
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogPopup className="max-w-xl">
          <DialogHeader>
            <DialogTitle>{t("audit.add_sink")}</DialogTitle>
            <DialogDescription>{t("audit.add_sink_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <SettingsForm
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
                },
                { name: "backfill", label: t("audit.backfill"), kind: "bool" },
              ]}
              // the form diff leaves out unchanged defaults: kind is required by the Op
              onSave={(c) => create.mutate({ org_id: org.id, kind: "webhook", ...c })}
            />
          </DialogPanel>
        </DialogPopup>
      </Dialog>
    </Section>
  );
}

function SinkRow({ s, admin }: { s: Schemas["AuditSink"]; admin: boolean }) {
  const { org } = Route.useRouteContext();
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
  const target =
    typeof s.config?.url === "string"
      ? s.config.url
      : typeof s.config?.host === "string"
        ? `${s.config.host}:${String(s.config.port ?? "")}`
        : "";
  return (
    <TableRow>
      <TableCell>
        <span className="font-medium">{s.name}</span>
        <span className="block break-all font-mono text-muted-foreground text-xs">{target}</span>
      </TableCell>
      <TableCell>{s.kind}</TableCell>
      <TableCell className="text-xs">
        <span className="tabular-nums">{formatNumber(s.delivered_count ?? 0)}</span>
        <span className="block text-muted-foreground">{when(s.last_delivered_at)}</span>
        {s.last_error && (
          <span className="block text-destructive-foreground">
            {t("audit.sink_error", { n: s.failures ?? 0, error: s.last_error })}
          </span>
        )}
      </TableCell>
      <TableCell>
        <Switch
          aria-label={t("audit.enable_sink", { name: s.name ?? "" })}
          checked={!!s.enabled}
          disabled={!admin || update.isPending}
          onCheckedChange={(on) => update.mutate({ ...ids, enabled: on })}
        />
      </TableCell>
      <TableCell>
        {admin && (
          <div className="flex justify-end gap-2">
            <Button
              size="sm"
              variant="outline"
              loading={test.isPending}
              aria-label={t("audit.test_sink", { name: s.name ?? "" })}
              onClick={() => test.mutate(ids)}
            >
              {t("audit.test")}
            </Button>
            <ConfirmButton
              label={t("audit.delete")}
              ariaLabel={t("audit.delete_sink", { name: s.name ?? "" })}
              title={t("audit.delete_title", { name: s.name ?? "" })}
              description={t("audit.delete_body")}
              pending={remove.isPending}
              onConfirm={() => remove.mutate(ids)}
            />
          </div>
        )}
      </TableCell>
    </TableRow>
  );
}
