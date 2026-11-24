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
import { Choice, LoadMore } from "@/components/data/parts";
import {
  CodeBlock,
  Loaded,
  OpSettings,
  Section,
  SettingsPage,
  useSave,
  when,
} from "@/components/settings/kit";
import { QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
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
import { Textarea } from "@/components/ui/textarea";
import { useApi, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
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
    <SettingsPage title={t("nav.pii")} description={t("pii.body")}>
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
      <Sandbox />
      <Findings />
    </SettingsPage>
  );
}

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
  return (
    <Section
      title={t("pii.detectors")}
      description={rules.production ? t("pii.detectors_production") : t("pii.detectors_body")}
    >
      <Table aria-label={t("pii.detectors")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("pii.detector")}</TableHead>
            <TableHead>{t("pii.class")}</TableHead>
            <TableHead>{t("pii.kind")}</TableHead>
            <TableHead>{t("pii.enabled")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {detectors.map((d) => (
            <TableRow key={d.name}>
              <TableCell className="font-mono text-xs">
                {d.name}
                {d.pattern && (
                  <span className="block break-all text-muted-foreground">{d.pattern}</span>
                )}
              </TableCell>
              <TableCell>
                <Badge variant="outline">{d.class}</Badge>
              </TableCell>
              <TableCell className="text-muted-foreground text-xs">
                {d.builtin ? t("pii.builtin") : t("pii.custom_kind")}
                {d.locked && ` · ${t("pii.locked")}`}
              </TableCell>
              <TableCell>
                <Switch
                  aria-label={t("pii.enable_detector", { name: d.name ?? "" })}
                  checked={!!d.enabled}
                  // custom detectors are removed from the list below, not switched off
                  disabled={!admin || !d.builtin || d.locked || save.isPending}
                  onCheckedChange={(on) => d.name && toggle(d.name, on)}
                />
              </TableCell>
            </TableRow>
          ))}
        </TableBody>
      </Table>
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
    <Section
      title={t("pii.actions")}
      description={t("pii.actions_body")}
      actions={
        admin && (
          <Button
            size="sm"
            disabled={!dirty}
            loading={save.isPending}
            onClick={() => save.mutate({ env_id: env.id, actions: changes })}
          >
            {t("common.save")}
          </Button>
        )
      }
    >
      <div className="overflow-x-auto">
        <Table aria-label={t("pii.actions")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("pii.class")}</TableHead>
              {PII_CONTEXTS.map((c) => (
                <TableHead key={c}>{c}</TableHead>
              ))}
            </TableRow>
          </TableHeader>
          <TableBody>
            {PII_CLASSES.map((cls) => (
              <TableRow key={cls}>
                <TableCell className="font-medium">{cls}</TableCell>
                {PII_CONTEXTS.map((ctx) => {
                  const v = draft[cls]?.[ctx] ?? "";
                  return (
                    <TableCell key={ctx}>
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
                        <span className="font-mono text-xs">{v || "—"}</span>
                      )}
                    </TableCell>
                  );
                })}
              </TableRow>
            ))}
          </TableBody>
        </Table>
      </div>
    </Section>
  );
}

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
  return (
    <Section title={t("pii.test")} description={t("pii.test_body")}>
      <form className="flex flex-col gap-3" onSubmit={submit}>
        <Field>
          <FieldLabel>{t("pii.sample")}</FieldLabel>
          <Textarea
            value={text}
            rows={3}
            maxLength={65_536}
            placeholder="mail ada@example.com, card 4111 1111 1111 1111"
            onChange={(e) => setText(e.target.value)}
          />
        </Field>
        <div className="flex flex-wrap items-end gap-3">
          <Field className="w-48">
            <FieldLabel>{t("pii.context")}</FieldLabel>
            <Choice
              label={t("pii.context")}
              value={context}
              options={codes(PII_CONTEXTS)}
              onChange={setContext}
            />
          </Field>
          <Button type="submit" loading={run.isPending} disabled={!text.trim()}>
            {t("pii.run_test")}
          </Button>
        </div>
      </form>
      {r && (
        <div className="mt-4 flex flex-col gap-3" aria-live="polite">
          {r.dropped && <Badge variant="error">{t("pii.dropped")}</Badge>}
          <CodeBlock
            label={t("pii.result")}
            text={
              r.result == null
                ? t("pii.result_dropped")
                : typeof r.result === "string"
                  ? r.result
                  : JSON.stringify(r.result, null, 2)
            }
          />
          {(r.findings ?? []).length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("pii.no_findings")}</p>
          ) : (
            <Table aria-label={t("pii.test_findings")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("pii.detector")}</TableHead>
                  <TableHead>{t("pii.class")}</TableHead>
                  <TableHead>{t("pii.action")}</TableHead>
                  <TableHead>{t("pii.path")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(r.findings ?? []).map((f, i) => (
                  // findings have no id; the same detector can match twice at one path
                  // biome-ignore lint/suspicious/noArrayIndexKey: a static result list
                  <TableRow key={i}>
                    <TableCell className="font-mono text-xs">{f.detector}</TableCell>
                    <TableCell>{f.class}</TableCell>
                    <TableCell>{f.action}</TableCell>
                    <TableCell className="font-mono text-xs">{f.path || "—"}</TableCell>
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
  const rows = q.data?.pages.flatMap((p) => p.findings ?? []) ?? [];
  return (
    <Section
      title={t("pii.findings")}
      description={t("pii.findings_body")}
      actions={
        <div className="flex flex-wrap gap-2">
          <Choice
            label={t("pii.context")}
            value={context}
            options={withAll(PII_CONTEXTS)}
            onChange={setContext}
          />
          <Choice
            label={t("pii.class")}
            value={cls}
            options={withAll(PII_CLASSES)}
            onChange={setCls}
          />
        </div>
      }
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.isPending ? (
        <Skeleton className="h-24 w-full" />
      ) : rows.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("pii.findings_empty")}</p>
      ) : (
        <>
          <Table aria-label={t("pii.findings")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("compliance.time")}</TableHead>
                <TableHead>{t("pii.context")}</TableHead>
                <TableHead>{t("pii.detector")}</TableHead>
                <TableHead>{t("pii.class")}</TableHead>
                <TableHead>{t("pii.action")}</TableHead>
                <TableHead>{t("pii.path")}</TableHead>
                <TableHead>{t("pii.ref")}</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {rows.map((f) => (
                <TableRow key={f.id}>
                  <TableCell className="whitespace-nowrap tabular-nums">
                    {when(f.inserted_at)}
                  </TableCell>
                  <TableCell>{f.context}</TableCell>
                  <TableCell className="font-mono text-xs">{f.detector}</TableCell>
                  <TableCell>{f.class}</TableCell>
                  <TableCell>{f.action}</TableCell>
                  <TableCell className="font-mono text-xs">{f.path}</TableCell>
                  <TableCell className="font-mono text-xs">{f.ref ?? "—"}</TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
          <p className="mt-2 text-muted-foreground text-xs" aria-live="polite">
            {t("compliance.loaded", { n: formatNumber(rows.length) })}
          </p>
          <LoadMore q={q} />
        </>
      )}
    </Section>
  );
}
