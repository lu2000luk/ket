// Crash alert rules (06 §2.10, §2.13): `crash_alert_rules.list` with enable toggles, create / edit in
// <RuleDialog>, a test send through every action (`crash_alert_rules.test`, per-action result) and delete.
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { BellRing, Pencil, Plus, Send, Trash2 } from "lucide-react";
import { useState } from "react";
import {
  draftOf,
  emptyRule,
  RuleDialog,
  type RuleDraft,
  windowLabel,
} from "@/components/crashes/alert-rule-editor";
import { Confirm, PageHeader } from "@/components/data/parts";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Empty,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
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
  const toggle = useOpMutation<AlertRule>("crash_alert_rules.update", {
    onError: (e) => toast.error(e),
  });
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

  const rows = q.data?.pages.flatMap((p) => p.rules) ?? [];

  return (
    <div className="flex max-w-5xl flex-col gap-4 p-6">
      <PageHeader
        title={t("alerts.title")}
        description={t("alerts.subtitle")}
        actions={
          writable && (
            <Button onClick={() => open("new")}>
              <Plus aria-hidden />
              {t("alerts.new")}
            </Button>
          )
        }
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.isPending ? (
        <Skeleton className="h-40 w-full" />
      ) : rows.length === 0 ? (
        <Empty>
          <EmptyHeader>
            <EmptyMedia variant="icon">
              <BellRing aria-hidden />
            </EmptyMedia>
            <EmptyTitle>{t("alerts.empty")}</EmptyTitle>
            <EmptyDescription>{t("alerts.empty_body")}</EmptyDescription>
          </EmptyHeader>
        </Empty>
      ) : (
        <Table aria-label={t("alerts.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("alerts.enabled")}</TableHead>
              <TableHead>{t("alerts.name")}</TableHead>
              <TableHead>{t("alerts.conditions")}</TableHead>
              <TableHead>{t("alerts.actions")}</TableHead>
              <TableHead>
                <span className="sr-only">{t("alerts.row_actions")}</span>
              </TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {rows.map((r) => (
              <TableRow key={r.id}>
                <TableCell>
                  <Switch
                    aria-label={t("alerts.enable_named", { name: r.name })}
                    checked={r.enabled}
                    disabled={!writable || toggle.isPending}
                    onCheckedChange={(enabled) =>
                      toggle.mutate({ env_id: env.id, id: r.id, enabled })
                    }
                  />
                </TableCell>
                <TableCell className="max-w-xs">
                  <span className="block truncate font-medium">{r.name}</span>
                  {r.filters.length > 0 && (
                    <span className="text-muted-foreground text-xs">
                      {t("alerts.n_filters", { n: r.filters.length })}
                    </span>
                  )}
                </TableCell>
                <TableCell className="max-w-sm text-sm">{conditionSummary(r)}</TableCell>
                <TableCell>
                  <ActionBadges rule={r} results={results[r.id]} />
                </TableCell>
                <TableCell>
                  {writable && (
                    <span className="flex justify-end gap-1">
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
                      <Button
                        variant="ghost"
                        size="icon-sm"
                        aria-label={t("alerts.edit_named", { name: r.name })}
                        onClick={() => open(r)}
                      >
                        <Pencil aria-hidden />
                      </Button>
                      <Button
                        variant="ghost"
                        size="icon-sm"
                        aria-label={t("alerts.delete_named", { name: r.name })}
                        onClick={() => setDeleting(r)}
                      >
                        <Trash2 aria-hidden />
                      </Button>
                    </span>
                  )}
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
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
      <Confirm
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("alerts.delete_title", { name: deleting?.name ?? "" })}
        description={t("alerts.delete_body")}
        action={t("alerts.delete")}
        loading={del.isPending}
        onConfirm={() => deleting && del.mutate({ env_id: env.id, id: deleting.id })}
      />
    </div>
  );
}

function ActionBadges({ rule, results }: { rule: AlertRule; results?: TestResult[] }) {
  return (
    <>
      <span className="flex flex-wrap gap-1">
        {rule.actions.map((a, i) => {
          const res = results?.find((x) => x.action === i);
          const label = t(`alerts.action_${a.type}` as MessageKey);
          return (
            <Badge
              // biome-ignore lint/suspicious/noArrayIndexKey: actions are positional
              key={i}
              variant={res ? (res.ok ? "success" : "error") : "outline"}
            >
              {res ? t(res.ok ? "alerts.sent" : "alerts.failed", { what: label }) : label}
            </Badge>
          );
        })}
        {rule.digest && (
          <Badge variant="secondary">{t(`alerts.digest_${rule.digest}` as MessageKey)}</Badge>
        )}
      </span>
      {results
        ?.filter((x) => !x.ok && x.error)
        .map((x) => (
          <span
            key={x.action}
            role="alert"
            className="mt-1 block break-words text-destructive-foreground text-xs"
          >
            {t(`alerts.action_${x.type}` as MessageKey)}: {x.error}
          </span>
        ))}
    </>
  );
}
