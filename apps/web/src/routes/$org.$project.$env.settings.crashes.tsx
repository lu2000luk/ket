// Crash settings (06 §2.3, §2.6, §2.9.1): the env's attachment limits and the crash.report invocation filter
// (`crash_settings.get` / `.update`, crashes:admin to edit), grouping and ownership rules (`grouping_rules.*`,
// `ownership_rules.*`, issues:admin to edit, with a regrouping preview), a link to the alert rules and every edge
// node's attachment spool (`crashes.spool_status`, org-scoped, instance:read).

import { createFileRoute, Link } from "@tanstack/react-router";
import { BellRing, RefreshCw } from "lucide-react";
import { type FormEvent, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { GroupingRules, ReportFilterCard } from "@/components/crashes/crash-settings";
import type { PageTab } from "@/components/page";
import { Section, SettingsPage } from "@/components/settings/kit";
import { NoAccess, QueryError } from "@/components/states";
import { ActionRow, copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Progress } from "@/components/ui/progress";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { type CrashSettings, formatBytes, MAX_LIMIT_MIB, MIB, type SpoolNode } from "@/lib/crashes";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/settings/crashes")({
  head: () => ({ meta: [{ title: `${t("nav.crash_settings")} · Ket` }] }),
  component: CrashSettingsPage,
});

/** Crash settings and where releases and debug files come from. */
export const crashTabs = (base: string): PageTab[] => [
  { label: t("rel.tab_crashes"), href: `${base}/settings/crashes`, exact: true },
  { label: t("rel.tab"), href: `${base}/settings/crashes/releases` },
];

function CrashSettingsPage() {
  const { org, project, env } = Route.useRouteContext();
  const params = Route.useParams();
  if (!can(project, "crashes:read")) return <NoAccess />;
  return (
    <SettingsPage
      title={t("nav.crash_settings")}
      tabs={crashTabs(`/${params.org}/${params.project}/${params.env}`)}
      actions={
        can(project, "alerts:read") && (
          <Button
            variant="ghost"
            render={<Link to="/$org/$project/$env/settings/crash-alerts" params={params} />}
          >
            <BellRing aria-hidden />
            {t("alerts.title")}
          </Button>
        )
      }
    >
      <AgentChangeLine type="crash_settings" op="crash_settings.*" />
      <Limits envId={env.id} editable={can(project, "crashes:admin")} />
      <ReportFilterCard envId={env.id} editable={can(project, "crashes:admin")} />
      {can(project, "issues:read") && (
        <GroupingRules envId={env.id} editable={can(project, "issues:admin")} />
      )}
      {can(org, "instance:read") && <Spool orgId={org.id} />}
    </SettingsPage>
  );
}

function Limits({ envId, editable }: { envId: string; editable: boolean }) {
  const q = useOpQuery<CrashSettings>("crash_settings.get", { env_id: envId });
  return (
    <Section title={t("crash_settings.limits")} description={t("crash_settings.limits_body")}>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.isPending ? (
        <Skeleton className="h-32 w-full" />
      ) : (
        // remount when the server value changes (after a save or another member's edit)
        <LimitsForm
          key={`${q.data.attachment_max_bytes}:${q.data.minidump_max_bytes}`}
          envId={envId}
          settings={q.data}
          editable={editable}
        />
      )}
    </Section>
  );
}

const toMib = (bytes: number) => String(Number((bytes / MIB).toFixed(2)));
const toBytes = (mib: string) => Math.round(Number(mib) * MIB);

function LimitsForm({
  envId,
  settings,
  editable,
}: {
  envId: string;
  settings: CrashSettings;
  editable: boolean;
}) {
  const [attachment, setAttachment] = useState(toMib(settings.attachment_max_bytes));
  const [minidump, setMinidump] = useState(toMib(settings.minidump_max_bytes));
  const save = useOpMutation<CrashSettings>("crash_settings.update", {
    onSuccess: () => toast.success(t("crash_settings.saved")),
    onError: (e) => toast.error(e),
  });

  function submit(e: FormEvent) {
    e.preventDefault();
    save.mutate({
      env_id: envId,
      attachment_max_bytes: Math.min(toBytes(attachment), MAX_LIMIT_MIB * MIB),
      minidump_max_bytes: Math.min(toBytes(minidump), MAX_LIMIT_MIB * MIB),
    });
  }

  const field = (
    label: string,
    help: string,
    value: string,
    set: (v: string) => void,
    current: number,
  ) => (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Input
        type="number"
        min={0}
        max={MAX_LIMIT_MIB}
        step="any"
        required
        value={value}
        onChange={(e) => set(e.target.value)}
        disabled={!editable}
        className="w-40"
      />
      <FieldDescription>
        {help} ({formatBytes(current)})
      </FieldDescription>
    </Field>
  );

  return (
    <form className="flex flex-col gap-4" onSubmit={submit}>
      {field(
        t("crash_settings.attachment"),
        t("crash_settings.attachment_body"),
        attachment,
        setAttachment,
        settings.attachment_max_bytes,
      )}
      {field(
        t("crash_settings.minidump"),
        t("crash_settings.minidump_body"),
        minidump,
        setMinidump,
        settings.minidump_max_bytes,
      )}
      {editable ? (
        <div>
          <Button type="submit" loading={save.isPending}>
            {t("common.save")}
          </Button>
        </div>
      ) : (
        <p className="text-muted-foreground text-sm">{t("crash_settings.read_only")}</p>
      )}
    </form>
  );
}

function Spool({ orgId }: { orgId: string }) {
  const q = useOpQuery<{ nodes: SpoolNode[] }>(
    "crashes.spool_status",
    { org_id: orgId },
    { staleTime: 0 },
  );
  return (
    <Section
      wide
      title={t("crash_settings.spool")}
      description={t("crash_settings.spool_body")}
      actions={
        <Button variant="outline" size="sm" loading={q.isFetching} onClick={() => void q.refetch()}>
          <RefreshCw aria-hidden />
          {t("crash_settings.refresh")}
        </Button>
      }
    >
      <div className="flex flex-col gap-3">
        {/* a failed Refresh keeps the last answer on screen */}
        {q.isError && <QueryError error={q.error} retry={() => q.refetch()} />}
        {q.isError && !q.data ? null : q.isPending ? (
          <Skeleton className="h-24 w-full" />
        ) : q.data.nodes.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("crash_settings.spool_none")}</p>
        ) : (
          <Table aria-label={t("crash_settings.spool")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("crash_settings.spool_node")}</TableHead>
                <TableHead>{t("crash_settings.spool_used")}</TableHead>
                <TableHead className="text-end">{t("crash_settings.spool_files")}</TableHead>
                <TableHead>{t("crash_settings.spool_oldest")}</TableHead>
                <TableHead>{t("crash_settings.spool_retention")}</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {q.data.nodes.map((n) => (
                <SpoolRow key={n.node} n={n} />
              ))}
            </TableBody>
          </Table>
        )}
      </div>
    </Section>
  );
}

function SpoolRow({ n }: { n: SpoolNode }) {
  const menu = [copyAction("copy-name", t("menu.copy_name"), n.node)];
  if (n.error)
    return (
      <ActionRow menu={menu}>
        <TableCell className="font-mono text-xs">{n.node}</TableCell>
        <TableCell colSpan={4}>
          {/* node errors are arbitrary Erlang terms: wrap them, a nowrap badge overflows the cell */}
          <span className="break-all text-destructive-foreground text-xs">
            {t("crash_settings.spool_error", { error: n.error })}
          </span>
        </TableCell>
      </ActionRow>
    );
  const used = n.used_bytes ?? 0;
  const max = n.max_bytes ?? 0;
  const label = t("crash_settings.spool_used_of", {
    used: formatBytes(used),
    max: formatBytes(max),
  });
  return (
    <ActionRow menu={menu}>
      <TableCell className="font-mono text-xs">{n.node}</TableCell>
      <TableCell className="min-w-56">
        <div className="flex flex-col gap-1">
          <span className="text-xs tabular-nums">{label}</span>
          <Progress value={max ? Math.min(100, (used / max) * 100) : 0} aria-label={label} />
        </div>
      </TableCell>
      <TableCell className="text-end tabular-nums">{formatNumber(n.files ?? 0)}</TableCell>
      <TableCell>{n.oldest_file_at ? formatDateTime(n.oldest_file_at) : "—"}</TableCell>
      <TableCell>
        {n.retention_s != null
          ? t("crash_settings.spool_retention_days", {
              n: formatNumber(Number((n.retention_s / 86_400).toFixed(1))),
            })
          : "—"}
      </TableCell>
    </ActionRow>
  );
}
