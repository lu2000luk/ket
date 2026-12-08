// `/compliance/pii` (08 §2.5, 06 §5.4): IP / geo / user-agent handling (privacy_settings.get/update), the PII
// detectors and the class × context action matrix (pii_rules.list/update), custom regex detectors, a scrubber sandbox
// (pii_rules.test, nothing stored) and the PII review queue (pii_findings.list: ids and paths, never values).
import type { Schemas } from "@ket/api";
import { useMutation } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import {
  ALL,
  codes,
  PII_ACTIONS,
  PII_CLASSES,
  PII_CONTEXTS,
  unlessAll,
  withAll,
} from "@/components/compliance/parts";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import {
  Ago,
  CodeBlock,
  Loaded,
  OpSettings,
  Section,
  SettingsPage,
  useSave,
} from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useApi, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/compliance/pii")({
  head: () => ({ meta: [{ title: `${t("nav.pii")} · Ket` }] }),
  component: PiiPage,
});

type Rules = Schemas["PiiRules"];
type Matrix = Record<string, Record<string, string>>;

function PiiPage() {
  const { project, env } = Route.useRouteContext();
  const admin = can(project, "compliance:admin");
  const privacy = useOpQuery<Schemas["PrivacySettings"]>("privacy_settings.get", {
    env_id: env.id,
  });
  const rules = useOpQuery<Rules>("pii_rules.list", { env_id: env.id, limit: 200 });
  return (
    <SettingsPage title={t("nav.pii")}>
      <div className="grid grid-cols-1 items-start gap-8 xl:grid-cols-2">
        <Section title={t("pii.privacy")} description={t("pii.privacy_body")}>
          <Loaded q={privacy}>
            {(p) => (
              <OpSettings
                value={p}
                update="privacy_settings.update"
                input={{ env_id: env.id }}
                canWrite={admin}
                fields={[
                  {
                    name: "ip_mode",
                    label: t("pii.ip_mode"),
                    kind: "select",
                    help: t("pii.ip_mode_help"),
                    options: codes(["drop", "truncate", "full"]),
                  },
                  {
                    name: "geo_precision",
                    label: t("pii.geo_precision"),
                    kind: "select",
                    options: codes(["city", "region", "country", "none"]),
                  },
                  {
                    name: "ua_mode",
                    label: t("pii.ua_mode"),
                    kind: "select",
                    help: t("pii.ua_mode_help"),
                    options: codes(["parsed", "full"]),
                  },
                ]}
              />
            )}
          </Loaded>
        </Section>
        <Sandbox />
      </div>
      <Loaded q={rules}>
        {(r) => (
          <>
            <Detectors rules={r} admin={admin} />
            {/* a saved matrix resets the draft */}
            <ActionMatrix key={JSON.stringify(r.actions)} rules={r} admin={admin} />
            <Section title={t("pii.custom")} description={t("pii.custom_body")}>
              <OpSettings
                value={{
                  custom: (r.detectors ?? [])
                    .filter((d) => !d.builtin)
                    .map((d) => ({ name: d.name, class: d.class, pattern: d.pattern })),
                }}
                update="pii_rules.update"
                input={{ env_id: env.id }}
                canWrite={admin}
                fields={[
                  {
                    name: "custom",
                    label: t("pii.custom"),
                    kind: "json",
                    help: t("pii.custom_help"),
                    placeholder:
                      '[{"name": "order_ref", "class": "contact", "pattern": "ORD-\\\\d{6}"}]',
                  },
                ]}
              />
            </Section>
          </>
        )}
      </Loaded>
      <Findings />
    </SettingsPage>
  );
}

type Detector = NonNullable<Rules["detectors"]>[number];

function Detectors({ rules, admin }: { rules: Rules; admin: boolean }) {
  const { env } = Route.useRouteContext();
  const save = useSave("pii_rules.update");
  const detectors = rules.detectors ?? [];
  const disabled = detectors.filter((d) => d.builtin && !d.enabled).map((d) => d.name ?? "");
  const toggle = (name: string, on: boolean) =>
    save.mutate({
      env_id: env.id,
      disabled: on ? disabled.filter((n) => n !== name) : [...disabled, name],
    });
  const columns: Column<Detector>[] = [
    {
      id: "name",
      header: t("pii.detector"),
      title: (d) => d.pattern ?? undefined,
      cell: (d) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-mono font-normal text-mono">{d.name}</span>
          {d.pattern && (
            <span className="truncate font-mono font-normal text-meta text-muted-foreground">
              {d.pattern}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "class",
      header: t("pii.class"),
      cell: (d) => <Badge variant="outline">{d.class}</Badge>,
    },
    {
      id: "kind",
      header: t("pii.kind"),
      cell: (d) => (
        <span className="text-muted-foreground">
          {d.builtin ? t("pii.builtin") : t("pii.custom_kind")}
          {d.locked && ` · ${t("pii.locked")}`}
        </span>
      ),
    },
    {
      id: "enabled",
      header: t("pii.enabled"),
      className: "w-20",
      cell: (d) => (
        <Switch
          aria-label={t("pii.enable_detector", { name: d.name ?? "" })}
          checked={!!d.enabled}
          // custom detectors are removed from the list below, not switched off
          disabled={!admin || !d.builtin || d.locked || save.isPending}
          onCheckedChange={(on) => d.name && toggle(d.name, on)}
        />
      ),
    },
  ];
  return (
    <Section
      variant="bare"
      title={t("pii.detectors")}
      description={rules.production ? t("pii.detectors_production") : t("pii.detectors_body")}
    >
      <DataGrid
        id="pii-detectors"
        label={t("pii.detectors")}
        columns={columns}
        rows={detectors}
        rowKey={(d) => d.name ?? ""}
        controls={false}
      />
      {/* biome-ignore lint/a11y/noLabelWithoutControl: Base UI's Switch renders the control inside the label */}
      <label className="mt-3 flex items-center gap-2 text-body">
        <Switch
          checked={rules.skip_flag_props !== false}
          disabled={!admin || save.isPending}
          onCheckedChange={(on) => save.mutate({ env_id: env.id, skip_flag_props: on })}
        />
        {t("pii.skip_flag_props")}
        <span className="text-muted-foreground">{t("pii.skip_flag_props_hint")}</span>
      </label>
    </Section>
  );
}

/** The cells of `draft` that differ from `before`, as the pii_rules.update `actions` shape. Exported for tests. */
export function matrixChanges(before: Matrix, draft: Matrix): Matrix {
  const out: Matrix = {};
  for (const [cls, row] of Object.entries(draft))
    for (const [ctx, action] of Object.entries(row))
      if (before[cls]?.[ctx] !== action) out[cls] = { ...out[cls], [ctx]: action };
  return out;
}

function ActionMatrix({ rules, admin }: { rules: Rules; admin: boolean }) {
  const { env } = Route.useRouteContext();
  const before = (rules.actions ?? {}) as Matrix;
  const [draft, setDraft] = useState<Matrix>(before);
  const save = useSave("pii_rules.update");
  const changes = matrixChanges(before, draft);
  const dirty = Object.keys(changes).length > 0;
  return (
    <Section title={t("pii.actions")} description={t("pii.actions_body")} variant="flush">
      <div className="overflow-x-auto">
        <table aria-label={t("pii.actions")} className="w-full border-collapse text-body">
          <thead>
            <tr>
              <th
                scope="col"
                className="h-8 border-b bg-muted px-3 text-start font-medium text-micro text-muted-foreground"
              >
                {t("pii.class")}
              </th>
              {PII_CONTEXTS.map((c) => (
                <th
                  key={c}
                  scope="col"
                  className="h-8 whitespace-nowrap border-b bg-muted px-3 text-start font-medium font-mono text-micro text-muted-foreground"
                >
                  {c}
                </th>
              ))}
            </tr>
          </thead>
          <tbody>
            {PII_CLASSES.map((cls) => (
              <tr key={cls} className="border-b last:border-0">
                <th scope="row" className="px-3 py-2 text-start font-medium">
                  {cls}
                </th>
                {PII_CONTEXTS.map((ctx) => {
                  const v = draft[cls]?.[ctx] ?? "";
                  return (
                    <td key={ctx} className="px-2 py-2">
                      {admin ? (
                        <Choice
                          label={t("pii.action_for", { cls, ctx })}
                          value={v}
                          options={codes(PII_ACTIONS)}
                          onChange={(a) =>
                            setDraft((d) => ({ ...d, [cls]: { ...d[cls], [ctx]: a } }))
                          }
                        />
                      ) : (
                        <span className="font-mono text-mono">{v || "—"}</span>
                      )}
                    </td>
                  );
                })}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {admin && (
        <div className="flex min-h-12 items-center justify-between gap-4 rounded-b-xl border-t bg-muted/50 px-4 py-2.5">
          <p className="text-meta text-muted-foreground" aria-live="polite">
            {dirty ? t("settings.unsaved") : ""}
          </p>
          <div className="flex gap-2">
            {dirty && (
              <Button variant="ghost" onClick={() => setDraft(before)}>
                {t("settings.reset")}
              </Button>
            )}
            <Button
              disabled={!dirty}
              loading={save.isPending}
              onClick={() => save.mutate({ env_id: env.id, actions: changes })}
            >
              {t("common.save")}
            </Button>
          </div>
        </div>
      )}
    </Section>
  );
}

type TestFinding = NonNullable<Schemas["PiiRulesTestResult"]["findings"]>[number];

function Sandbox() {
  const { env } = Route.useRouteContext();
  const api = useApi();
  const [text, setText] = useState("");
  const [context, setContext] = useState<string>("event_props");
  const run = useMutation({
    mutationFn: () =>
      api.op<Schemas["PiiRulesTestResult"]>("pii_rules.test", { env_id: env.id, text, context }),
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    if (text.trim()) run.mutate();
  }
  const r = run.data;
  const columns: Column<TestFinding & { i: number }>[] = [
    {
      id: "detector",
      header: t("pii.detector"),
      cell: (f) => <span className="font-mono font-normal text-mono">{f.detector}</span>,
    },
    { id: "class", header: t("pii.class"), cell: (f) => f.class },
    { id: "action", header: t("pii.action"), cell: (f) => f.action },
    {
      id: "path",
      header: t("pii.path"),
      cell: (f) => <span className="font-mono text-mono">{f.path || "—"}</span>,
    },
  ];
  return (
    <Section title={t("pii.test")} description={t("pii.test_body")}>
      <form className="flex flex-col gap-4" onSubmit={submit}>
        <Field>
          <FieldLabel>{t("pii.sample")}</FieldLabel>
          <Textarea
            value={text}
            rows={3}
            maxLength={65_536}
            className="font-mono"
            placeholder="mail ada@example.com, card 4111 1111 1111 1111"
            onChange={(e) => setText(e.target.value)}
          />
        </Field>
        <div className="flex flex-wrap items-center gap-2">
          <Choice
            label={t("pii.context")}
            value={context}
            options={codes(PII_CONTEXTS)}
            onChange={setContext}
          />
          <Button
            type="submit"
            loading={run.isPending}
            disabled={!text.trim()}
            title={text.trim() ? undefined : t("pii.sample_first")}
          >
            {t("pii.run_test")}
          </Button>
        </div>
      </form>
      {r && (
        <div className="mt-4 flex flex-col gap-3" aria-live="polite">
          {r.dropped && <StatusBadge tone="error" label={t("pii.dropped")} />}
          {r.result !== null && typeof r.result === "object" ? (
            <JsonInspector value={r.result} label={t("pii.result")} expandDepth={3} />
          ) : (
            <CodeBlock
              label={t("pii.result")}
              text={r.result == null ? t("pii.result_dropped") : String(r.result)}
            />
          )}
          <DataGrid
            label={t("pii.test_findings")}
            columns={columns}
            // findings have no id; the same detector can match twice at one path
            rows={(r.findings ?? []).map((f, i) => ({ ...f, i }))}
            rowKey={(f) => String(f.i)}
            controls={false}
            empty={
              <p className="px-3 py-6 text-center text-muted-foreground">{t("pii.no_findings")}</p>
            }
          />
        </div>
      )}
    </Section>
  );
}

type Finding = NonNullable<Schemas["PiiFindingsPage"]["findings"]>[number];

function Findings() {
  const { env } = Route.useRouteContext();
  const [context, setContext] = useState(ALL);
  const [cls, setCls] = useState(ALL);
  const q = useOpPages<Schemas["PiiFindingsPage"]>("pii_findings.list", {
    env_id: env.id,
    context: unlessAll(context),
    class: unlessAll(cls),
    limit: 50,
  });
  const rows = q.data?.pages.flatMap((p) => p.findings ?? []);
  const columns: Column<Finding>[] = [
    {
      id: "path",
      header: t("pii.path"),
      title: (f) => f.path,
      cell: (f) => <span className="font-mono font-normal text-mono">{f.path}</span>,
    },
    { id: "context", header: t("pii.context"), cell: (f) => f.context },
    {
      id: "detector",
      header: t("pii.detector"),
      cell: (f) => <span className="font-mono text-mono">{f.detector}</span>,
    },
    {
      id: "class",
      header: t("pii.class"),
      cell: (f) => <Badge variant="outline">{f.class}</Badge>,
    },
    { id: "action", header: t("pii.action"), cell: (f) => f.action },
    {
      id: "ref",
      header: t("pii.ref"),
      defaultHidden: true,
      cell: (f) => <span className="font-mono text-mono">{f.ref ?? "—"}</span>,
    },
    {
      id: "at",
      header: t("compliance.time"),
      numeric: true,
      cell: (f) => <Ago at={f.inserted_at} />,
    },
  ];
  return (
    <Section variant="bare" title={t("pii.findings")} description={t("pii.findings_body")}>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="pii-findings"
          label={t("pii.findings")}
          columns={columns}
          rows={rows}
          loading={q.isPending}
          rowKey={(f) => f.id ?? ""}
          maxHeight="36rem"
          toolbar={
            <>
              <Choice
                label={t("pii.context")}
                value={context}
                options={withAll(PII_CONTEXTS, t("pii.all_contexts"))}
                onChange={setContext}
              />
              <Choice
                label={t("pii.class")}
                value={cls}
                options={withAll(PII_CLASSES, t("pii.all_classes"))}
                onChange={setCls}
              />
            </>
          }
          empty={<EmptyState title={t("pii.findings_empty")} />}
          paging={q}
        />
      )}
    </Section>
  );
}
