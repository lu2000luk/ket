// Crash alert rules (06 §2.10, §2.13): `crash_alert_rules.list` with optimistic enable toggles, create / edit in
// the <RuleDialog> sheet, a test send through every action (`crash_alert_rules.test`, per-action result), each rule's
// delivery history (`crash_alert_rules.deliveries`) and delete.
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { BellRing, History, Pencil, Plus, Send, Trash2 } from "lucide-react";
import { useState } from "react";
import { DeliveriesSheet } from "@/components/crashes/alert-deliveries";
import {
  draftOf,
  emptyRule,
  RuleDialog,
  type RuleDraft,
  windowLabel,
} from "@/components/crashes/alert-rule-editor";
import { Confirm } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Switch } from "@/components/ui/switch";
import { useApi, useOpMutation } from "@/lib/api";
import type { AlertRule, Json } from "@/lib/crashes";
import { type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/settings/crash-alerts")({
  head: () => ({ meta: [{ title: `${t("alerts.title")} · Ket` }] }),
  component: AlertsPage,
});

type TestResult = { action: number; type: string; ok: boolean; error: string | null };

/** "New issue or 10 events in 1 hour" style summary of a rule's conditions. */
export function conditionSummary(r: Pick<AlertRule, "conditions" | "match">): string {
  const one = (c: Json) => {
    if (c.type === "frequency" || c.type === "users")
      return t(`alerts.sum_${c.type}` as MessageKey, {
        n: Number(c.count),
        w: windowLabel(Number(c.window_s)),
      });
    if (c.type === "priority_at_least") return t("alerts.sum_priority", { n: Number(c.priority) });
    return t(`alerts.cond_${c.type}` as MessageKey);
  };
  return r.conditions.map(one).join(r.match === "all" ? t("alerts.and") : t("alerts.or"));
}

function AlertsPage() {
  const { project } = Route.useRouteContext();
  if (!can(project, "alerts:read")) return <NoAccess />;
  return <Alerts />;
}

function Alerts() {
  const api = useApi();
  const { project, env } = Route.useRouteContext();
  const writable = can(project, "alerts:write");
  const [editing, setEditing] = useState<AlertRule | "new" | null>(null);
  const [deleting, setDeleting] = useState<AlertRule | null>(null);
  const [history, setHistory] = useState<AlertRule | null>(null);
  const [results, setResults] = useState<Record<string, TestResult[]>>({});
  const [testing, setTesting] = useState<string | null>(null);
  const input = { env_id: env.id, limit: 100 };
  const q = useInfiniteQuery({
    queryKey: ["crash_alert_rules.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ rules: AlertRule[]; next: string | null }>(
        "crash_alert_rules.list",
        { ...input, after: pageParam },
        { signal },
      ),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
  });
  const onSaved = {
    onSuccess: () => {
      setEditing(null);
      toast.success(t("alerts.saved"));
    },
  };
  const create = useOpMutation<AlertRule>("crash_alert_rules.create", onSaved);
  const update = useOpMutation<AlertRule>("crash_alert_rules.update", onSaved);
  const toggle = useOpMutation<AlertRule, { env_id: string; id: string; enabled: boolean }>(
    "crash_alert_rules.update",
    { onError: (e) => toast.error(e) },
  );
  const del = useOpMutation<unknown>("crash_alert_rules.delete", {
    onSuccess: () => {
      setDeleting(null);
      toast.success(t("alerts.deleted"));
    },
    onError: (e) => toast.error(e),
  });
  const save = editing && editing !== "new" ? update : create;

  // a test send changes nothing: no list refetch
  async function test(r: AlertRule) {
    setTesting(r.id);
    try {
      const out = await api.op<{ results: TestResult[] }>("crash_alert_rules.test", {
        env_id: env.id,
        id: r.id,
      });
      setResults((m) => ({ ...m, [r.id]: out.results }));
      if (out.results.every((x) => x.ok)) toast.success(t("alerts.test_ok"));
    } catch (e) {
      toast.error(e);
    } finally {
      setTesting(null);
    }
  }

  function open(target: AlertRule | "new") {
    create.reset();
    update.reset();
    setEditing(target);
  }

  function submit(d: RuleDraft) {
    if (editing && editing !== "new") update.mutate({ env_id: env.id, id: editing.id, ...d });
    else create.mutate({ env_id: env.id, ...d });
  }

  const rows = q.data?.pages.flatMap((p) => p.rules);
  const columns: Column<AlertRule>[] = [
    {
      id: "name",
      header: t("alerts.name"),
      title: (r) => r.name,
      cell: (r) => (
        <span className="flex min-w-0 flex-col py-1.5">
          <span className="truncate font-medium">{r.name}</span>
          <span className="truncate font-normal text-meta text-muted-foreground">
            {r.filters.length === 1
              ? t("alerts.one_filter")
              : r.filters.length > 0
                ? t("alerts.n_filters", { n: r.filters.length })
                : t("alerts.no_filters")}
          </span>
        </span>
      ),
    },
    {
      id: "conditions",
      header: t("alerts.conditions"),
      // one line, truncated with the full summary on hover (two-line rows at most: DESIGN.md tables)
      className: "max-w-80",
      title: (r) => conditionSummary(r),
      cell: (r) => conditionSummary(r),
    },
    {
      id: "actions",
      header: t("alerts.actions"),
      className: "min-w-56 max-w-72 whitespace-normal",
      cell: (r) => <ActionBadges rule={r} results={results[r.id]} />,
    },
    {
      id: "enabled",
      header: t("alerts.enabled"),
      hideable: false,
      cell: (r) => {
        // optimistic: the switch shows the new value while the update is in flight, the old one if it fails
        const pending = toggle.isPending && toggle.variables?.id === r.id;
        return (
          <Switch
            aria-label={t("alerts.enable_named", { name: r.name })}
            checked={pending ? !!toggle.variables?.enabled : r.enabled}
            disabled={!writable || pending}
            onCheckedChange={(enabled) => toggle.mutate({ env_id: env.id, id: r.id, enabled })}
          />
        );
      },
    },
    {
      id: "row_actions",
      header: <span className="sr-only">{t("alerts.row_actions")}</span>,
      label: t("alerts.row_actions"),
      hideable: false,
      sticky: true,
      cell: (r: AlertRule) => (
        <span className="flex justify-end gap-1">
          {writable && (
            <Button
              variant="ghost"
              size="sm"
              loading={testing === r.id}
              onClick={() => void test(r)}
              aria-label={t("alerts.test_named", { name: r.name })}
            >
              <Send aria-hidden />
              {t("alerts.test")}
            </Button>
          )}
          <Button
            variant="ghost"
            size="icon-sm"
            aria-label={t("alerts.deliveries_named", { name: r.name })}
            title={t("alerts.deliveries")}
            onClick={() => setHistory(r)}
          >
            <History aria-hidden />
          </Button>
          {writable && (
            <>
              <Button
                variant="ghost"
                size="icon-sm"
                aria-label={t("alerts.edit_named", { name: r.name })}
                title={t("alerts.edit")}
                onClick={() => open(r)}
              >
                <Pencil aria-hidden />
              </Button>
              <Button
                variant="ghost"
                size="icon-sm"
                aria-label={t("alerts.delete_named", { name: r.name })}
                title={t("alerts.delete")}
                onClick={() => setDeleting(r)}
              >
                <Trash2 aria-hidden />
              </Button>
            </>
          )}
        </span>
      ),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("alerts.title")}
        actions={
          writable && (
            <HideWhenEmpty>
              <Button onClick={() => open("new")}>
                <Plus aria-hidden />
                {t("alerts.new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="crash-alerts"
          label={t("alerts.title")}
          columns={columns}
          rows={rows}
          rowKey={(r) => r.id}
          loading={q.isPending}
          controls={false}
          empty={
            <EmptyState
              firstRun
              icon={<BellRing aria-hidden />}
              title={t("alerts.empty")}
              description={t("alerts.empty_body")}
              action={
                writable && (
                  <Button size="sm" onClick={() => open("new")}>
                    <Plus aria-hidden />
                    {t("alerts.new")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      <RuleDialog
        open={editing != null}
        onOpenChange={(o) => !o && setEditing(null)}
        initial={editing && editing !== "new" ? draftOf(editing) : emptyRule()}
        editing={editing !== "new"}
        onSubmit={submit}
        pending={save.isPending}
        error={save.error}
      />
      <DeliveriesSheet rule={history} envId={env.id} onOpenChange={(o) => !o && setHistory(null)} />
      <Confirm
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("alerts.delete_title", { name: deleting?.name ?? "" })}
        description={t("alerts.delete_body")}
        action={t("alerts.delete")}
        loading={del.isPending}
        onConfirm={() => deleting && del.mutate({ env_id: env.id, id: deleting.id })}
      />
    </Page>
  );
}

function ActionBadges({ rule, results }: { rule: AlertRule; results?: TestResult[] }) {
  return (
    <span className="flex flex-col gap-1 py-1.5">
      <span className="flex flex-wrap items-center gap-1.5">
        {rule.actions.map((a, i) => {
          const res = results?.find((x) => x.action === i);
          const label = t(`alerts.action_${a.type}` as MessageKey);
          return res ? (
            <StatusBadge
              // biome-ignore lint/suspicious/noArrayIndexKey: actions are positional
              key={i}
              tone={res.ok ? "success" : "error"}
              label={t(res.ok ? "alerts.sent" : "alerts.failed", { what: label })}
            />
          ) : (
            <span
              // biome-ignore lint/suspicious/noArrayIndexKey: actions are positional
              key={i}
              className="inline-flex h-5 items-center whitespace-nowrap rounded-sm border px-1.5 font-medium text-micro"
            >
              {label}
            </span>
          );
        })}
        {rule.digest && (
          <span className="text-meta text-muted-foreground">
            {t(`alerts.digest_${rule.digest}` as MessageKey)}
          </span>
        )}
      </span>
      {results
        ?.filter((x) => !x.ok && x.error)
        .map((x) => (
          <span
            key={x.action}
            role="alert"
            className="block break-words text-destructive-foreground text-meta"
          >
            {t(`alerts.action_${x.type}` as MessageKey)}: {x.error}
          </span>
        ))}
    </span>
  );
}
