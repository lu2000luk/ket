// An event's send permissions (owner feedback 2026-12-05, R-45) in the event definition sidebar: the rule of the exact
// name (`event_permissions.set` / `.delete`; a covering glob is named), the sender types, the allowlist, the property
// schema, the rate limit, and the sends the edge rejected in the last 24 h (`ingest.list_warnings`).
import { useQuery } from "@tanstack/react-query";
import { Plus, X } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { Facts, SidePanel } from "@/components/page";
import { ConfirmButton } from "@/components/settings/kit";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

export const SENDERS = ["client", "server", "scripts", "dashboard", "imports", "krm"] as const;
const TYPES = ["string", "number", "integer", "boolean", "object", "array", "any"] as const;
const WINDOWS = [1, 60, 3600, 86_400];
export const DENIALS = ["event_forbidden", "event_schema_violation", "event_rate_limited"] as const;

export interface EventPermission {
  pattern: string;
  senders: string[] | null;
  allow: string[];
  schema: {
    required?: string[];
    properties?: Record<string, string>;
    additional?: boolean;
  } | null;
  rate_limit: { limit: number; window_s: number; by?: string } | null;
  enabled: boolean;
  description?: string | null;
}

/** The rule the edge applies to `name`: the exact one, else the longest matching glob (`$` built-ins only by `$` globs). */
export function ruleFor(rules: EventPermission[], name: string): EventPermission | undefined {
  const exact = rules.find((r) => r.pattern === name);
  if (exact) return exact;
  return rules
    .filter((r) => r.pattern.includes("*"))
    .filter((r) => !name.startsWith("$") || r.pattern.startsWith("$"))
    .sort((a, b) => b.pattern.length - a.pattern.length)
    .find((r) =>
      new RegExp(
        `^${r.pattern.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*")}$`,
        "s",
      ).test(name),
    );
}

const list = (s: string) =>
  s
    .split(",")
    .map((x) => x.trim())
    .filter(Boolean);

export function SendPermissions({
  projectId,
  envId,
  name,
  canWrite,
}: {
  projectId: string;
  envId: string;
  name: string;
  canWrite: boolean;
}) {
  const api = useApi();
  // every page: a project holds up to 500 rules and the list Op pages at most 200 (ruleFor needs all of them)
  const rules = useQuery({
    queryKey: ["event_permissions.list", { project_id: projectId }],
    queryFn: async ({ signal }) => {
      const permissions: EventPermission[] = [];
      let after: string | null | undefined;
      do {
        const page = await api.op<{ permissions: EventPermission[]; next?: string | null }>(
          "event_permissions.list",
          { project_id: projectId, limit: 200, ...(after ? { after } : {}) },
          { signal },
        );
        permissions.push(...page.permissions);
        after = page.next;
      } while (after);
      return { permissions };
    },
  });
  const warnings = useOpQuery<{ warnings: { code: string; count: number }[] }>(
    "ingest.list_warnings",
    { env_id: envId, event: name, code: [...DENIALS] },
  );
  const rule = rules.data ? ruleFor(rules.data.permissions, name) : undefined;
  const exact = rule?.pattern === name ? rule : undefined;
  const counts = Object.fromEntries(
    DENIALS.map((c) => [
      c,
      (warnings.data?.warnings ?? []).filter((w) => w.code === c).reduce((n, w) => n + w.count, 0),
    ]),
  );

  return (
    <SidePanel title={t("perm.title")}>
      <div className="flex flex-col gap-4">
        <Facts
          items={DENIALS.map((c) => [
            t(`perm.rejected.${c}`),
            <span key={c} className="tabular-nums">
              {formatNumber(counts[c] ?? 0)}
            </span>,
          ])}
        />
        {rule && !exact && (
          <p className="text-meta text-muted-foreground">
            {t("perm.covered_by")} <span className="font-mono text-foreground">{rule.pattern}</span>
          </p>
        )}
        {rules.data && (
          <PermissionForm
            key={JSON.stringify(exact ?? null)}
            projectId={projectId}
            name={name}
            rule={exact}
            canWrite={canWrite}
          />
        )}
      </div>
    </SidePanel>
  );
}

function PermissionForm({
  projectId,
  name,
  rule,
  canWrite,
}: {
  projectId: string;
  name: string;
  rule?: EventPermission;
  canWrite: boolean;
}) {
  const [senders, setSenders] = useState<string[]>(rule?.senders ?? [...SENDERS]);
  const [allow, setAllow] = useState((rule?.allow ?? []).join(", "));
  const [required, setRequired] = useState((rule?.schema?.required ?? []).join(", "));
  const [props, setProps] = useState<[string, string][]>(
    Object.entries(rule?.schema?.properties ?? {}),
  );
  const [strict, setStrict] = useState(rule?.schema?.additional === false);
  const [limit, setLimit] = useState(rule?.rate_limit ? String(rule.rate_limit.limit) : "");
  const [windowS, setWindowS] = useState(rule?.rate_limit?.window_s ?? 60);
  const [by, setBy] = useState(rule?.rate_limit?.by ?? "sender");
  const [enabled, setEnabled] = useState(rule?.enabled ?? true);
  const [error, setError] = useState<unknown>(null);
  const opts = {
    onSuccess: () => toast.success(t("perm.saved")),
    onError: (e: unknown) => setError(e),
  };
  const save = useOpMutation("event_permissions.set", opts);
  const remove = useOpMutation("event_permissions.delete", opts);

  function submit(e: FormEvent) {
    e.preventDefault();
    setError(null);
    const typed = props.filter(([k]) => k.trim());
    const req = list(required);
    save.mutate({
      project_id: projectId,
      pattern: name,
      senders: senders.length === SENDERS.length ? null : senders,
      allow: list(allow),
      schema:
        req.length || typed.length || strict
          ? {
              required: req,
              properties: Object.fromEntries(typed.map(([k, v]) => [k.trim(), v])),
              additional: !strict,
            }
          : null,
      rate_limit: Number(limit) > 0 ? { limit: Number(limit), window_s: windowS, by } : null,
      enabled,
    });
  }

  const toggle = (s: string, on: boolean) =>
    setSenders((x) =>
      on ? SENDERS.filter((y) => y === s || x.includes(y)) : x.filter((y) => y !== s),
    );

  return (
    <form className="flex flex-col gap-4" onSubmit={submit}>
      <fieldset disabled={!canWrite} className="flex flex-col gap-4">
        <fieldset className="flex flex-col gap-1.5">
          <legend className="mb-1 font-medium text-sm">{t("perm.senders")}</legend>
          <div className="grid grid-cols-2 gap-1.5">
            {SENDERS.map((s) => (
              <Label key={s} className="flex items-center gap-2 font-normal text-body">
                <Checkbox
                  checked={senders.includes(s)}
                  onCheckedChange={(v) => toggle(s, v === true)}
                />
                {t(`perm.sender.${s}`)}
              </Label>
            ))}
          </div>
        </fieldset>
        <Field>
          <FieldLabel>{t("perm.allow")}</FieldLabel>
          <Input
            value={allow}
            placeholder={t("perm.allow_hint")}
            onChange={(e) => setAllow(e.target.value)}
          />
        </Field>
        <Field>
          <FieldLabel>{t("perm.required")}</FieldLabel>
          <Input
            value={required}
            placeholder="plan, amount"
            onChange={(e) => setRequired(e.target.value)}
          />
        </Field>
        <fieldset className="flex flex-col gap-2">
          <legend className="mb-1 font-medium text-sm">{t("perm.types")}</legend>
          {props.map(([k, v], i) => (
            // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional while their key is typed
            <div key={i} className="flex items-center gap-2">
              <Input
                aria-label={t("perm.property")}
                className="min-w-0 flex-1"
                value={k}
                onChange={(e) =>
                  setProps(props.map((p, j) => (j === i ? [e.target.value, p[1]] : p)))
                }
              />
              <Choice
                label={t("perm.type")}
                value={v}
                className="w-28 min-w-0"
                options={TYPES.map((x) => ({ value: x, label: x }))}
                onChange={(nv) => setProps(props.map((p, j) => (j === i ? [p[0], nv] : p)))}
              />
              <Button
                type="button"
                variant="ghost"
                size="icon-sm"
                aria-label={t("oa.remove", { what: k || t("perm.property") })}
                onClick={() => setProps(props.filter((_, j) => j !== i))}
              >
                <X aria-hidden />
              </Button>
            </div>
          ))}
          <div>
            <Button
              type="button"
              variant="ghost"
              size="sm"
              onClick={() => setProps([...props, ["", "string"]])}
            >
              <Plus aria-hidden />
              {t("perm.add_property")}
            </Button>
          </div>
          <Label className="flex items-center gap-2 font-normal text-body">
            <Switch checked={strict} onCheckedChange={setStrict} />
            {t("perm.strict")}
          </Label>
        </fieldset>
        {/* biome-ignore lint/a11y/useSemanticElements: a labelled row of inputs */}
        <div role="group" aria-label={t("perm.rate")} className="flex flex-wrap items-end gap-2">
          <Field className="w-24">
            <FieldLabel>{t("perm.rate")}</FieldLabel>
            <Input
              type="number"
              min={1}
              max={1_000_000}
              value={limit}
              placeholder="∞"
              onChange={(e) => setLimit(e.target.value)}
            />
          </Field>
          <Choice
            label={t("perm.rate_window")}
            value={String(windowS)}
            className="w-28 min-w-0"
            options={WINDOWS.map((w) => ({
              value: String(w),
              label: t(`perm.per.${w}` as "perm.per.60"),
            }))}
            onChange={(v) => setWindowS(Number(v))}
          />
          <Choice
            label={t("perm.rate_by")}
            value={by}
            className="w-36 min-w-0"
            options={["sender", "distinct_id"].map((x) => ({
              value: x,
              label: t(`perm.by.${x}` as "perm.by.sender"),
            }))}
            onChange={setBy}
          />
        </div>
        <Label className="flex items-center gap-2 font-normal text-body">
          <Switch checked={enabled} onCheckedChange={setEnabled} />
          {t("perm.enabled")}
        </Label>
      </fieldset>
      <ErrorFix error={error} className="text-body" />
      {canWrite && (
        <div className="flex gap-2">
          <Button type="submit" size="sm" loading={save.isPending}>
            {t("common.save")}
          </Button>
          {rule && (
            <ConfirmButton
              label={t("perm.remove")}
              title={t("perm.remove_title", { pattern: name })}
              description={t("perm.remove_body")}
              pending={remove.isPending}
              onConfirm={() => remove.mutate({ project_id: projectId, pattern: name })}
            />
          )}
        </div>
      )}
    </form>
  );
}
