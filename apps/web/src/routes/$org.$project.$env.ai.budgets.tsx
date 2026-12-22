// Budgets and limits (04 §10, §18.2, #82): spend budgets with their live window usage (ai_budgets.status) as
// progress bars, alert thresholds and the action when used up; rate limits (rpm, tpm, concurrency) per env, key or
// user. Each opens a sheet editor; toggles are inline. Hub tabs: keys, budgets and limits.
import { useQueries } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Pencil, Plus, Power, Trash2 } from "lucide-react";
import { useState } from "react";
import {
  ConfirmDelete,
  ListField,
  ModelField,
  SelectField,
  SheetForm,
  TextField,
  ToggleRow,
  useHubTabs,
} from "@/components/ai/parts";
import { fmtMicros } from "@/components/charts/format";
import { type Column, DataGrid } from "@/components/data-grid";
import { HideWhenEmpty, Page, PageHeader, Panel, Section } from "@/components/page";
import { Delayed, EmptyState, ListSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { ContextMenu, copyAction } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Switch } from "@/components/ui/switch";
import {
  BUDGET_SCOPES,
  type Budget,
  type BudgetStatus,
  dollarsToMicros,
  intOrNull,
  PERIODS,
  type RateLimit,
} from "@/lib/ai";
import { opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatAgo, formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/ai/budgets")({ component: BudgetsPage });

function BudgetsPage() {
  const tabs = useHubTabs("access");
  return (
    <Page>
      <PageHeader title={t("ai.access_title")} tabs={tabs} />
      <Budgets />
      <RateLimits />
    </Page>
  );
}

const pctTone = (p: number | null | undefined) =>
  p == null ? "bg-gray-600" : p >= 100 ? "bg-destructive" : p >= 80 ? "bg-warning" : "bg-brand";

function Budgets() {
  const { project, env } = Route.useRouteContext();
  const api = useApi();
  const update = useOpMutation("ai_budgets.update", { onError: (e) => toast.error(e) });
  const remove = useOpMutation("ai_budgets.delete", { onError: (e) => toast.error(e) });
  const canWrite = can(project, "ai:write");
  const q = useOpQuery<{ budgets: Budget[] }>("ai_budgets.list", { env_id: env.id, limit: 200 });
  const list = q.data?.budgets ?? [];
  const statuses = useQueries({
    queries: list.map((b) => ({
      ...opQuery<BudgetStatus>(api, "ai_budgets.status", { env_id: env.id, id: b.id }),
      refetchInterval: 30_000,
    })),
  });
  const [open, setOpen] = useState<Budget | "new" | null>(null);

  return (
    <Section
      title={t("ai.budgets")}
      description={t("ai.budgets_body")}
      actions={
        canWrite && (
          <HideWhenEmpty>
            <Button onClick={() => setOpen("new")}>
              <Plus aria-hidden />
              {t("ai.budget_new")}
            </Button>
          </HideWhenEmpty>
        )
      }
    >
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : q.isPending ? (
        <Delayed>
          <ListSkeleton rows={10} />
        </Delayed>
      ) : list.length === 0 ? (
        <Panel>
          <EmptyState
            firstRun
            title={t("ai.budgets_none")}
            description={t("ai.budgets_none_body")}
            action={
              canWrite && (
                <Button variant="outline" onClick={() => setOpen("new")}>
                  <Plus aria-hidden />
                  {t("ai.budget_new")}
                </Button>
              )
            }
          />
        </Panel>
      ) : (
        <Panel>
          <ul aria-label={t("ai.budgets")}>
            {list.map((b, i) => {
              const s = statuses[i]?.data;
              const pct = s?.used_percent ?? null;
              return (
                <ContextMenu
                  key={b.id}
                  render={<li />}
                  actions={[
                    {
                      id: "edit",
                      label: canWrite ? t("configs.edit") : t("menu.open"),
                      icon: <Pencil aria-hidden />,
                      onSelect: () => setOpen(b),
                    },
                    canWrite && {
                      id: "toggle",
                      label: b.enabled ? t("palette.turn_off") : t("palette.turn_on"),
                      icon: <Power aria-hidden />,
                      onSelect: () =>
                        update.mutate({ env_id: env.id, id: b.id, enabled: !b.enabled }),
                    },
                    copyAction("copy-id", t("menu.copy_id"), b.id),
                    canWrite && {
                      id: "delete",
                      label: t("ai.delete"),
                      icon: <Trash2 aria-hidden />,
                      destructive: true,
                      confirm: {
                        title: t("ai.budget_delete_title", { name: b.name }),
                        description: t("ai.budget_delete_body"),
                      },
                      onSelect: () =>
                        remove
                          .mutateAsync({ env_id: env.id, id: b.id })
                          .then(() => void toast.success(t("ai.budget_deleted", { name: b.name }))),
                    },
                  ]}
                  className="grid gap-x-6 gap-y-2 border-b px-4 py-3 last:border-b-0 lg:grid-cols-[minmax(0,14rem)_minmax(0,1fr)_auto] lg:items-center"
                >
                  <button
                    type="button"
                    onClick={() => setOpen(b)}
                    className="flex min-w-0 flex-col items-start rounded-sm text-start outline-none focus-visible:ring-2 focus-visible:ring-ring"
                  >
                    <span
                      className={cn(
                        "max-w-full truncate font-medium text-sm",
                        !b.enabled && "text-muted-foreground",
                      )}
                    >
                      {b.name}
                    </span>
                    <span className="text-meta text-muted-foreground">
                      {t(`ai.scope_${b.scope}`)}
                      {b.scope_id ? ` · ${b.scope_id}` : ""} · {t(`ai.per_${b.period}`)}
                    </span>
                  </button>
                  <div className="flex min-w-0 flex-col gap-1.5">
                    <div
                      role="progressbar"
                      aria-label={t("ai.budget_used", { name: b.name })}
                      aria-valuemin={0}
                      aria-valuemax={100}
                      aria-valuenow={pct ?? undefined}
                      className="h-1.5 w-full overflow-hidden rounded-full bg-muted"
                    >
                      <div
                        className={cn("h-full rounded-full", pctTone(pct))}
                        style={{ width: `${Math.min(100, pct ?? 0)}%` }}
                      />
                    </div>
                    <div className="flex flex-wrap items-center justify-between gap-x-3 text-meta text-muted-foreground tabular-nums">
                      <span>
                        {s ? (
                          <>
                            <span className="font-medium text-foreground">
                              {b.limit_cost_micros != null
                                ? fmtMicros(s.spent.cost_micros)
                                : formatNumber(s.spent.tokens)}
                            </span>{" "}
                            {t("ai.of")}{" "}
                            {b.limit_cost_micros != null
                              ? fmtMicros(b.limit_cost_micros)
                              : `${formatNumber(b.limit_tokens ?? 0)} ${t("ai.tokens_unit")}`}
                            {pct != null ? ` · ${pct}%` : ""}
                          </>
                        ) : statuses[i]?.isError ? (
                          t("ai.status_unavailable")
                        ) : (
                          "…"
                        )}
                      </span>
                      {s && (
                        <span title={formatDateTime(s.window_end)}>
                          {t("ai.resets", { ago: formatAgo(s.window_end) })}
                        </span>
                      )}
                    </div>
                  </div>
                  <div className="flex items-center gap-2 lg:justify-end">
                    {s?.exceeded && <StatusBadge tone="error" label={t("ai.exceeded")} />}
                    <Badge variant="outline">{t(`ai.mode_${b.mode}`)}</Badge>
                    <Badge
                      variant={b.action === "block" ? "secondary" : "info"}
                      className="max-w-40"
                    >
                      <span className="truncate font-mono">{b.action}</span>
                    </Badge>
                    <EnabledSwitch
                      op="ai_budgets.update"
                      id={b.id}
                      name={b.name}
                      enabled={b.enabled}
                      disabled={!canWrite}
                    />
                  </div>
                </ContextMenu>
              );
            })}
          </ul>
        </Panel>
      )}
      {open !== null && (
        <BudgetSheet
          key={open === "new" ? "new" : open.id}
          budget={open === "new" ? null : open}
          onClose={() => setOpen(null)}
        />
      )}
    </Section>
  );
}

function EnabledSwitch({
  op,
  id,
  name,
  enabled,
  disabled,
}: {
  op: "ai_budgets.update" | "ai_rate_limits.update";
  id: string;
  name: string;
  enabled: boolean;
  disabled: boolean;
}) {
  const { env } = Route.useRouteContext();
  const update = useOpMutation(op, { onError: (e) => toast.error(e) });
  return (
    <Switch
      aria-label={t("ai.enabled_named", { name })}
      checked={update.isPending ? !!update.variables?.enabled : enabled}
      disabled={disabled || update.isPending}
      onCheckedChange={(on) => update.mutate({ env_id: env.id, id, enabled: on })}
    />
  );
}

function BudgetSheet({ budget: b, onClose }: { budget: Budget | null; onClose: () => void }) {
  const { project, env } = Route.useRouteContext();
  const canWrite = can(project, "ai:write");
  const [name, setName] = useState(b?.name ?? "");
  const [scope, setScope] = useState<Budget["scope"]>(b?.scope ?? "env");
  const [scopeId, setScopeId] = useState(b?.scope_id ?? "");
  const [period, setPeriod] = useState<Budget["period"]>(b?.period ?? "month");
  const [cost, setCost] = useState(
    b?.limit_cost_micros != null ? String(b.limit_cost_micros / 1e6) : "",
  );
  const [tokens, setTokens] = useState(b?.limit_tokens?.toString() ?? "");
  const [mode, setMode] = useState<Budget["mode"]>(b?.mode ?? "soft");
  const startAction = b?.action ?? "block";
  const [action, setAction] = useState(
    startAction.startsWith("downgrade:") ? "downgrade" : startAction,
  );
  const [downgrade, setDowngrade] = useState(
    startAction.startsWith("downgrade:") ? startAction.slice(10) : "",
  );
  const [alerts, setAlerts] = useState((b?.alert_thresholds ?? [80, 100]).join("\n"));
  const [del, setDel] = useState(false);
  const costMicros = cost.trim() === "" ? null : dollarsToMicros(cost);
  const tokenLimit = intOrNull(tokens);
  const thresholds = alerts
    .split(/[\n,]/)
    .map((x) => x.trim())
    .filter(Boolean)
    .map(Number);
  const ok =
    name.trim() !== "" &&
    (cost.trim() === "" || costMicros !== null) &&
    tokenLimit !== undefined &&
    (costMicros !== null || tokenLimit !== null) &&
    thresholds.every((x) => Number.isInteger(x) && x > 0 && x <= 1000) &&
    (action !== "downgrade" || downgrade.trim() !== "");

  const done = (msg: string) => {
    toast.success(msg);
    onClose();
  };
  const create = useOpMutation("ai_budgets.create", {
    onSuccess: () => done(t("ai.budget_created", { name })),
  });
  const update = useOpMutation("ai_budgets.update", {
    onSuccess: () => done(t("ai.budget_saved", { name })),
  });
  const remove = useOpMutation("ai_budgets.delete", {
    onSuccess: () => done(t("ai.budget_deleted", { name })),
  });
  const body = {
    env_id: env.id,
    name: name.trim(),
    scope,
    scope_id: scope === "env" ? null : scopeId.trim() || null,
    period,
    limit_cost_micros: costMicros,
    limit_tokens: tokenLimit ?? null,
    mode,
    action: action === "downgrade" ? `downgrade:${downgrade.trim()}` : action,
    alert_thresholds: [...new Set(thresholds)].sort((x, y) => x - y),
  };

  return (
    <SheetForm
      open
      onOpenChange={(o) => !o && onClose()}
      title={b ? b.name : t("ai.budget_new")}
      description={t("ai.budget_sheet_body", { env: env.name })}
      submitLabel={b ? t("ai.save") : t("ai.create")}
      disabled={!ok || !canWrite}
      pending={create.isPending || update.isPending}
      error={create.error ?? update.error}
      onSubmit={() =>
        b ? update.mutate({ ...body, id: b.id }) : create.mutate({ ...body, enabled: true })
      }
      extra={
        b &&
        canWrite && (
          <Button type="button" variant="destructive-outline" onClick={() => setDel(true)}>
            {t("ai.delete")}
          </Button>
        )
      }
    >
      <TextField
        label={t("ai.name")}
        value={name}
        onChange={setName}
        autoFocus={!b}
        placeholder="Monthly spend"
      />
      <div className="grid gap-4 sm:grid-cols-2">
        <SelectField
          label={t("ai.scope")}
          value={scope}
          options={BUDGET_SCOPES.map((s): [Budget["scope"], string] => [s, t(`ai.scope_${s}`)])}
          onChange={setScope}
        />
        <SelectField
          label={t("ai.period")}
          value={period}
          options={PERIODS.map((p): [Budget["period"], string] => [p, t(`ai.period_${p}`)])}
          onChange={setPeriod}
        />
      </div>
      {scope !== "env" && (
        <TextField
          label={t("ai.scope_id")}
          value={scopeId}
          mono
          optional
          onChange={setScopeId}
          hint={t(`ai.scope_id_${scope}`)}
        />
      )}
      <div className="grid gap-4 sm:grid-cols-2">
        <TextField
          label={t("ai.limit_cost")}
          value={cost}
          optional
          placeholder="250.00"
          onChange={setCost}
          invalid={cost.trim() !== "" && costMicros === null}
        />
        <TextField
          label={t("ai.limit_tokens")}
          value={tokens}
          type="number"
          optional
          onChange={setTokens}
          invalid={tokenLimit === undefined}
        />
      </div>
      <p className="-mt-3 text-muted-foreground text-xs">{t("ai.limit_hint")}</p>
      <SelectField
        label={t("ai.enforcement")}
        value={mode}
        options={[
          ["soft", t("ai.mode_soft")],
          ["strict", t("ai.mode_strict")],
        ]}
        onChange={setMode}
        hint={t(`ai.mode_${mode}_hint`)}
      />
      <SelectField
        label={t("ai.when_used_up")}
        value={action}
        options={[
          ["block", t("ai.budget_block")],
          ["notify", t("ai.budget_notify")],
          ["downgrade", t("ai.budget_downgrade")],
        ]}
        onChange={setAction}
      />
      {action === "downgrade" && (
        <ModelField
          label={t("ai.downgrade_to")}
          value={downgrade}
          onChange={setDowngrade}
          hint={t("ai.downgrade_hint")}
        />
      )}
      <ListField
        label={t("ai.alert_thresholds")}
        value={alerts}
        onChange={setAlerts}
        rows={2}
        hint={t("ai.alert_thresholds_hint")}
      />
      {b && (
        <ConfirmDelete
          open={del}
          onOpenChange={setDel}
          title={t("ai.budget_delete_title", { name: b.name })}
          description={t("ai.budget_delete_body")}
          pending={remove.isPending}
          error={remove.error}
          onConfirm={() => remove.mutate({ env_id: env.id, id: b.id })}
        />
      )}
    </SheetForm>
  );
}

function RateLimits() {
  const { project, env } = Route.useRouteContext();
  const canWrite = can(project, "ai:write");
  const q = useOpPages<{ rate_limits: RateLimit[]; next?: string | null }>("ai_rate_limits.list", {
    env_id: env.id,
    limit: 200,
  });
  const [open, setOpen] = useState<RateLimit | "new" | null>(null);
  const update = useOpMutation("ai_rate_limits.update", { onError: (e) => toast.error(e) });
  const remove = useOpMutation("ai_rate_limits.delete", { onError: (e) => toast.error(e) });
  const num = (v: number | null) => (v == null ? "—" : formatNumber(v));
  const columns: Column<RateLimit>[] = [
    {
      id: "name",
      header: t("ai.name"),
      hideable: false,
      title: (r) => r.name,
      cell: (r) => (
        <div className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{r.name}</span>
          <span className="truncate text-muted-foreground text-xs">
            {t(`ai.scope_${r.scope}`)}
            {r.scope_id ? ` · ${r.scope_id}` : ""}
          </span>
        </div>
      ),
    },
    { id: "rpm", header: "RPM", numeric: true, cell: (r) => num(r.rpm) },
    { id: "tpm", header: "TPM", numeric: true, cell: (r) => num(r.tpm) },
    {
      id: "concurrency",
      header: t("ai.concurrency"),
      numeric: true,
      cell: (r) => num(r.concurrency),
    },
    {
      id: "global",
      header: t("ai.counting"),
      cell: (r) => (
        <Badge variant="outline">
          {r.global ? t("ai.counting_global") : t("ai.counting_node")}
        </Badge>
      ),
    },
    {
      id: "enabled",
      header: t("ai.enabled"),
      hideable: false,
      cell: (r) => (
        <EnabledSwitch
          op="ai_rate_limits.update"
          id={r.id}
          name={r.name}
          enabled={r.enabled}
          disabled={!canWrite}
        />
      ),
    },
  ];
  return (
    <Section
      title={t("ai.rate_limits")}
      actions={
        canWrite && (
          <Button variant="outline" onClick={() => setOpen("new")}>
            <Plus aria-hidden />
            {t("ai.rate_limit_new")}
          </Button>
        )
      }
    >
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-rate-limits"
          label={t("ai.rate_limits")}
          columns={columns}
          rows={q.isPending ? undefined : q.data.pages.flatMap((p) => p.rate_limits ?? [])}
          paging={q}
          rowKey={(r) => r.id}
          loading={q.isPending}
          onOpen={setOpen}
          rowActions={(r) => [
            canWrite && {
              id: "toggle",
              label: r.enabled ? t("palette.turn_off") : t("palette.turn_on"),
              icon: <Power aria-hidden />,
              onSelect: () => update.mutate({ env_id: env.id, id: r.id, enabled: !r.enabled }),
            },
            canWrite && {
              id: "delete",
              label: t("ai.delete"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: {
                title: t("ai.rate_limit_delete_title", { name: r.name }),
                description: t("ai.rate_limit_delete_body"),
              },
              onSelect: () =>
                remove
                  .mutateAsync({ env_id: env.id, id: r.id })
                  .then(() => void toast.success(t("ai.rate_limit_deleted", { name: r.name }))),
            },
          ]}
          controls={false}
          empty={
            <EmptyState
              title={t("ai.rate_limits_none")}
              description={t("ai.rate_limits_none_body")}
            />
          }
        />
      )}
      {open !== null && (
        <RateLimitSheet
          key={open === "new" ? "new" : open.id}
          limit={open === "new" ? null : open}
          onClose={() => setOpen(null)}
        />
      )}
    </Section>
  );
}

function RateLimitSheet({ limit: r, onClose }: { limit: RateLimit | null; onClose: () => void }) {
  const { project, env } = Route.useRouteContext();
  const canWrite = can(project, "ai:write");
  const [name, setName] = useState(r?.name ?? "");
  const [scope, setScope] = useState<RateLimit["scope"]>(r?.scope ?? "key");
  const [scopeId, setScopeId] = useState(r?.scope_id ?? "");
  const [rpm, setRpm] = useState(r?.rpm?.toString() ?? "");
  const [tpm, setTpm] = useState(r?.tpm?.toString() ?? "");
  const [conc, setConc] = useState(r?.concurrency?.toString() ?? "");
  const [global, setGlobal] = useState(r?.global ?? false);
  const [del, setDel] = useState(false);
  const vals = { rpm: intOrNull(rpm), tpm: intOrNull(tpm), concurrency: intOrNull(conc) };
  const ok =
    name.trim() !== "" &&
    Object.values(vals).every((v) => v !== undefined) &&
    Object.values(vals).some((v) => v != null);
  const done = (msg: string) => {
    toast.success(msg);
    onClose();
  };
  const create = useOpMutation("ai_rate_limits.create", {
    onSuccess: () => done(t("ai.rate_limit_created", { name })),
  });
  const update = useOpMutation("ai_rate_limits.update", {
    onSuccess: () => done(t("ai.rate_limit_saved", { name })),
  });
  const remove = useOpMutation("ai_rate_limits.delete", {
    onSuccess: () => done(t("ai.rate_limit_deleted", { name })),
  });
  const body = {
    env_id: env.id,
    name: name.trim(),
    scope,
    scope_id: scope === "env" ? null : scopeId.trim() || null,
    ...vals,
    global,
  };
  return (
    <SheetForm
      open
      onOpenChange={(o) => !o && onClose()}
      title={r ? r.name : t("ai.rate_limit_new")}
      description={t("ai.rate_limit_sheet_body", { env: env.name })}
      submitLabel={r ? t("ai.save") : t("ai.create")}
      disabled={!ok || !canWrite}
      pending={create.isPending || update.isPending}
      error={create.error ?? update.error}
      onSubmit={() =>
        r ? update.mutate({ ...body, id: r.id }) : create.mutate({ ...body, enabled: true })
      }
      extra={
        r &&
        canWrite && (
          <Button type="button" variant="destructive-outline" onClick={() => setDel(true)}>
            {t("ai.delete")}
          </Button>
        )
      }
    >
      <TextField
        label={t("ai.name")}
        value={name}
        onChange={setName}
        autoFocus={!r}
        placeholder="Per key"
      />
      <SelectField
        label={t("ai.scope")}
        value={scope}
        options={(["env", "key", "user"] as const).map((s): [RateLimit["scope"], string] => [
          s,
          t(`ai.scope_${s}`),
        ])}
        onChange={setScope}
        hint={t(`ai.rl_scope_${scope}_hint`)}
      />
      {scope !== "env" && (
        <TextField
          label={t("ai.scope_id")}
          value={scopeId}
          mono
          optional
          onChange={setScopeId}
          hint={t("ai.rl_scope_id_hint")}
        />
      )}
      <div className="grid gap-4 sm:grid-cols-3">
        <TextField
          label="RPM"
          value={rpm}
          type="number"
          optional
          onChange={setRpm}
          invalid={vals.rpm === undefined}
        />
        <TextField
          label="TPM"
          value={tpm}
          type="number"
          optional
          onChange={setTpm}
          invalid={vals.tpm === undefined}
        />
        <TextField
          label={t("ai.concurrency")}
          value={conc}
          type="number"
          optional
          onChange={setConc}
          invalid={vals.concurrency === undefined}
        />
      </div>
      <ToggleRow
        label={t("ai.counting_global")}
        description={t("ai.counting_global_hint")}
        checked={global}
        onChange={setGlobal}
      />
      {r && (
        <ConfirmDelete
          open={del}
          onOpenChange={setDel}
          title={t("ai.rate_limit_delete_title", { name: r.name })}
          description={t("ai.rate_limit_delete_body")}
          pending={remove.isPending}
          error={remove.error}
          onConfirm={() => remove.mutate({ env_id: env.id, id: r.id })}
        />
      )}
    </SheetForm>
  );
}
