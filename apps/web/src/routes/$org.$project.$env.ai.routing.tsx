// Routing rules (08 §2.5 `/ai/routing`, 04 §7.2, #76): stage 2 of the routing pipeline, evaluated top to bottom,
// first match wins. Reorder by drag or the arrow buttons (ai_routing_rules.reorder), enable/disable inline, and a
// sheet with the KEX condition (errors with line and column from the save Op) and the action: route, deny, params.
import { createFileRoute } from "@tanstack/react-router";
import { GripVertical, Plus } from "lucide-react";
import { useState } from "react";
import { AliasSheet } from "@/components/ai/alias-sheet";
import {
  ConfirmDelete,
  JsonField,
  KexField,
  ModelField,
  MoveButtons,
  SelectField,
  SheetForm,
  TextField,
} from "@/components/ai/parts";
import { HideWhenEmpty, Page, PageHeader, Panel } from "@/components/page";
import { Delayed, EmptyState, ListSkeleton, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Switch } from "@/components/ui/switch";
import { DENY_CODES, move, parseJson, pretty, type RoutingRule } from "@/lib/ai";
import { useOpMutation } from "@/lib/api";
import { useOpAll } from "@/lib/data";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/ai/routing")({ component: RoutingPage });

const VARS = [
  "request.model",
  "request.format",
  "request.est_input_tokens",
  "request.has_tools",
  "request.has_images",
  "request.stream",
  "request.variant",
  "request.preset",
  "user.cohorts",
  "key.name",
  "key.kind",
  "conversation.length",
  "spending.day",
];

function RoutingPage() {
  const { project, env } = Route.useRouteContext();
  const q = useOpAll<{ rules: RoutingRule[] }>("ai_routing_rules.list", {
    env_id: env.id,
    limit: 200,
  });
  const canWrite = can(project, "ai:write");
  const [open, setOpen] = useState<RoutingRule | "new" | null>(null);
  const [drag, setDrag] = useState<number | null>(null);
  // the order being saved, shown at once (rolled back when the Op fails)
  // kept until the refetch after the save replaces q.data, so the list does not snap back meanwhile
  const [order, setOrder] = useState<{ from: unknown; rows: RoutingRule[] } | null>(null);
  const reorder = useOpMutation("ai_routing_rules.reorder", {
    onError: (e) => {
      setOrder(null);
      toast.error(e);
    },
  });
  const rules = (order?.from === q.data ? order?.rows : undefined) ?? q.data?.rules ?? [];
  const commit = (next: RoutingRule[]) => {
    if (next === rules) return;
    setOrder({ from: q.data, rows: next });
    reorder.mutate({ env_id: env.id, ids: next.map((r) => r.id) });
  };

  return (
    <Page>
      <PageHeader
        title={t("ai.routing_title")}
        description={t("ai.routing_subtitle")}
        actions={
          canWrite && (
            <HideWhenEmpty>
              <Button onClick={() => setOpen("new")}>
                <Plus aria-hidden />
                {t("ai.rule_new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.isPending ? (
        <Delayed>
          <ListSkeleton rows={4} />
        </Delayed>
      ) : rules.length === 0 ? (
        <Panel>
          <EmptyState
            firstRun
            title={t("ai.rules_none")}
            description={t("ai.rules_none_body")}
            action={
              canWrite && (
                <Button onClick={() => setOpen("new")}>
                  <Plus aria-hidden />
                  {t("ai.rule_new")}
                </Button>
              )
            }
          />
        </Panel>
      ) : (
        <div className="flex flex-col gap-3">
          <p className="text-meta text-muted-foreground">{t("ai.rules_order_hint")}</p>
          <Panel>
            <ol aria-label={t("ai.routing_title")}>
              {rules.map((r, i) => (
                <li
                  key={r.id}
                  draggable={canWrite}
                  onDragStart={() => setDrag(i)}
                  onDragOver={(e) => e.preventDefault()}
                  onDrop={() => {
                    if (drag !== null) commit(move(rules, drag, i - drag));
                    setDrag(null);
                  }}
                  onDragEnd={() => setDrag(null)}
                  className={cn(
                    "flex min-h-14 items-center gap-3 border-b px-3 py-2 last:border-b-0",
                    drag === i && "opacity-50",
                  )}
                >
                  {canWrite && (
                    <GripVertical
                      aria-hidden
                      className="size-4 shrink-0 cursor-grab text-muted-foreground"
                    />
                  )}
                  <span className="w-6 shrink-0 text-end text-muted-foreground text-sm tabular-nums">
                    {i + 1}
                  </span>
                  <button
                    type="button"
                    onClick={() => setOpen(r)}
                    className="flex min-w-0 flex-1 flex-col items-start gap-1 rounded-sm text-start outline-none focus-visible:ring-2 focus-visible:ring-ring"
                  >
                    <span className="flex min-w-0 max-w-full items-center gap-2">
                      <span
                        className={cn(
                          "truncate font-medium text-sm",
                          !r.enabled && "text-muted-foreground",
                        )}
                      >
                        {r.name}
                      </span>
                      <Action rule={r} />
                    </span>
                    <code
                      className="block max-w-full truncate font-mono text-muted-foreground text-xs"
                      title={r.when}
                    >
                      {t("ai.when")} {r.when}
                    </code>
                  </button>
                  {canWrite && (
                    <MoveButtons
                      name={r.name}
                      first={i === 0}
                      last={i === rules.length - 1}
                      disabled={reorder.isPending}
                      onMove={(by) => commit(move(rules, i, by))}
                    />
                  )}
                  <RuleSwitch rule={r} disabled={!canWrite} />
                </li>
              ))}
            </ol>
          </Panel>
        </div>
      )}
      {open !== null && (
        <RuleSheet
          key={open === "new" ? "new" : open.id}
          rule={open === "new" ? null : open}
          onClose={() => setOpen(null)}
        />
      )}
    </Page>
  );
}

function Action({ rule: r }: { rule: RoutingRule }) {
  if (r.then.deny)
    return (
      <Badge variant="error" className="shrink-0">
        {t("ai.action_deny")} <span className="font-mono">{r.then.deny}</span>
      </Badge>
    );
  if (r.then.route)
    return (
      <Badge variant="info" className="max-w-64 shrink-0" title={r.then.route}>
        <span>→</span>
        <span className="truncate font-mono">{r.then.route}</span>
      </Badge>
    );
  return (
    <Badge variant="secondary" className="shrink-0">
      {t("ai.action_params")}
    </Badge>
  );
}

function RuleSwitch({ rule: r, disabled }: { rule: RoutingRule; disabled: boolean }) {
  const { env } = Route.useRouteContext();
  const update = useOpMutation("ai_routing_rules.update", { onError: (e) => toast.error(e) });
  return (
    <Switch
      aria-label={t("ai.rule_enabled", { name: r.name })}
      checked={update.isPending ? !!update.variables?.enabled : r.enabled}
      disabled={disabled || update.isPending}
      onCheckedChange={(enabled) => update.mutate({ env_id: env.id, rule: r.id, enabled })}
    />
  );
}

type Kind = "route" | "deny" | "params";

function RuleSheet({ rule, onClose }: { rule: RoutingRule | null; onClose: () => void }) {
  const { project, env } = Route.useRouteContext();
  const canWrite = can(project, "ai:write");
  const [name, setName] = useState(rule?.name ?? "");
  const [when, setWhen] = useState(rule?.when ?? "");
  const [kind, setKind] = useState<Kind>(
    rule?.then.deny ? "deny" : rule?.then.route || !rule ? "route" : "params",
  );
  const [route, setRoute] = useState(rule?.then.route ?? "");
  const [deny, setDeny] = useState<string>(rule?.then.deny ?? "model_not_allowed");
  const [message, setMessage] = useState(rule?.then.message ?? "");
  const [params, setParams] = useState(pretty(rule?.then.params));
  const [del, setDel] = useState(false);
  const [newAlias, setNewAlias] = useState(false);
  const p = parseJson(params);
  const done = (msg: string) => {
    toast.success(msg);
    onClose();
  };
  const create = useOpMutation("ai_routing_rules.create", {
    onSuccess: () => done(t("ai.rule_created", { name })),
  });
  const update = useOpMutation("ai_routing_rules.update", {
    onSuccess: () => done(t("ai.rule_saved", { name })),
  });
  const remove = useOpMutation("ai_routing_rules.delete", {
    onSuccess: () => done(t("ai.rule_deleted", { name })),
  });
  const then = {
    ...(kind === "route" ? { route: route.trim() } : {}),
    ...(kind === "deny" ? { deny, ...(message ? { message } : {}) } : {}),
    ...(p.ok && params.trim() ? { params: p.value } : {}),
  };
  const ok =
    name.trim() !== "" &&
    when.trim() !== "" &&
    p.ok &&
    (kind !== "route" || route.trim() !== "") &&
    (kind !== "params" || params.trim() !== "");
  const error = create.error ?? update.error;

  return (
    <>
      <SheetForm
        open
        onOpenChange={(o) => !o && onClose()}
        title={rule ? rule.name : t("ai.rule_new")}
        description={t("ai.rule_body", { env: env.name })}
        submitLabel={rule ? t("ai.save") : t("ai.create")}
        disabled={!ok || !canWrite}
        pending={create.isPending || update.isPending}
        error={error}
        onSubmit={() =>
          rule
            ? update.mutate({
                env_id: env.id,
                rule: rule.id,
                name: name.trim(),
                when: when.trim(),
                then,
              })
            : create.mutate({
                env_id: env.id,
                name: name.trim(),
                when: when.trim(),
                then,
                enabled: true,
              })
        }
        extra={
          rule &&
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
          autoFocus={!rule}
          placeholder="Big prompts to long-context"
        />
        <KexField
          label={t("ai.condition")}
          value={when}
          onChange={setWhen}
          error={error}
          hint={t("ai.condition_hint")}
          vars={VARS}
        />
        <SelectField
          label={t("ai.action")}
          value={kind}
          options={[
            ["route", t("ai.action_route")],
            ["deny", t("ai.action_deny")],
            ["params", t("ai.action_params_only")],
          ]}
          onChange={setKind}
        />
        {kind === "route" && (
          <ModelField
            label={t("ai.route_to")}
            value={route}
            onChange={setRoute}
            hint={t("ai.route_to_hint")}
            onNewAlias={canWrite ? () => setNewAlias(true) : undefined}
          />
        )}
        {kind === "deny" && (
          <>
            <SelectField
              label={t("ai.deny_code")}
              value={deny}
              options={DENY_CODES.map((c): [string, string] => [c, c])}
              onChange={setDeny}
            />
            <TextField
              label={t("ai.deny_message")}
              value={message}
              onChange={setMessage}
              optional
            />
          </>
        )}
        <JsonField
          label={t("ai.rule_params")}
          value={params}
          onChange={setParams}
          optional={kind !== "params"}
          hint={t("ai.rule_params_hint")}
        />
        {rule && (
          <ConfirmDelete
            open={del}
            onOpenChange={setDel}
            title={t("ai.rule_delete_title", { name: rule.name })}
            description={t("ai.rule_delete_body")}
            pending={remove.isPending}
            error={remove.error}
            onConfirm={() => remove.mutate({ env_id: env.id, rule: rule.id })}
          />
        )}
      </SheetForm>
      {/* a sibling, not a child: the alias sheet's submit must not bubble into this form */}
      {newAlias && (
        <AliasSheet
          alias={null}
          onClose={() => setNewAlias(false)}
          onCreated={(a) => setRoute(a.slug)}
        />
      )}
    </>
  );
}
