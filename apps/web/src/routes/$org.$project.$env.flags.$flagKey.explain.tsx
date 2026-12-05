// Try the flag in this env: `flags.explain` for a real user or a hand-written context (05 §4.4 step trace). The
// input on the left, the verdict and the evaluation trace on the right; per-user overrides have their own tab.
import { useMutation } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Check, Circle, X } from "lucide-react";
import { useState } from "react";
import { useUrlFilter } from "@/components/filter-bar";
import { useFlag } from "@/components/flags/use-flag";
import { JsonInput } from "@/components/flags/value-input";
import { Panel, Section } from "@/components/page";
import { RequestTraceLink } from "@/components/requests/parts";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { useApi } from "@/lib/api";
import type { EnvFlag } from "@/lib/flags";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey/explain")({
  component: TestFlag,
});

interface Explain {
  value?: unknown;
  variant?: string | null;
  reason: string;
  reason_detail?: string | null;
  rule_id?: string | null;
  unit?: string | null;
  flag_version?: number | null;
  error_code?: string | null;
  track?: boolean;
  steps?: ({ step: string; outcome?: string } & Record<string, unknown>)[];
}

const PASS = new Set(["pass", "match", "matched", "hit", "served", "ok"]);
const FAIL = new Set(["fail", "failed", "error", "miss", "no_match"]);

function TestFlag() {
  const { env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const f = useFlag(env.id, flagKey).data as EnvFlag;
  const [mode, setMode] = useState<"user" | "context">("user");
  const [user, setUser] = useState("");
  const [context, setContext] = useState<unknown>({ user: { appId: "u_1", props: {} } });
  const [ok, setOk] = useState(true);
  const api = useApi();
  // a read: no cache invalidation, unlike useOpMutation
  const explain = useMutation({
    mutationFn: (input: Record<string, unknown>) => api.op<Explain>("flags.explain", input),
  });
  const run = () =>
    explain.mutate({
      env_id: env.id,
      key: f.key,
      ...(mode === "user" ? { app_user_id: user.trim() } : { context }),
    });
  const r = explain.data;
  // opened from a request trace's flag evaluation link (13 §15.5): a way back to that request
  const [from] = useUrlFilter("from");

  return (
    <div className="flex min-w-0 flex-col gap-4">
      {from && (
        <div className="flex">
          <RequestTraceLink requestId={from} variant="ghost" />
        </div>
      )}
      <div className="grid min-w-0 items-start gap-6 lg:grid-cols-[minmax(0,2fr)_minmax(0,3fr)]">
        <Section title={t("flags.explain")} bordered>
          <form
            className="flex flex-col gap-4 p-4"
            onSubmit={(e) => {
              e.preventDefault();
              run();
            }}
          >
            <RadioGroup
              aria-label={t("flags.explain_for")}
              className="flex flex-row gap-4"
              value={mode}
              onValueChange={(m) => setMode(m as "user" | "context")}
            >
              <Label className="flex items-center gap-2">
                <Radio value="user" />
                {t("flags.explain_user")}
              </Label>
              <Label className="flex items-center gap-2">
                <Radio value="context" />
                {t("flags.explain_context")}
              </Label>
            </RadioGroup>
            {mode === "user" ? (
              <Field>
                <FieldLabel>{t("flags.app_user_id")}</FieldLabel>
                <Input value={user} onChange={(e) => setUser(e.target.value)} placeholder="u_42" />
              </Field>
            ) : (
              <Field>
                <FieldLabel>{t("flags.context")}</FieldLabel>
                <JsonInput
                  label={t("flags.context")}
                  value={context}
                  onChange={setContext}
                  onValidity={setOk}
                  rows={10}
                />
                <FieldDescription>{t("flags.context_help")}</FieldDescription>
              </Field>
            )}
            <div>
              <Button
                type="submit"
                loading={explain.isPending}
                disabled={mode === "user" ? user.trim() === "" : !ok}
              >
                {t("flags.explain_run")}
              </Button>
            </div>
          </form>
        </Section>

        <Section title={t("flags.explain_result")}>
          {explain.isError ? (
            <QueryError error={explain.error} className="" />
          ) : !r ? (
            <Panel>
              <EmptyState
                title={t("flags.explain_empty")}
                description={t("flags.explain_empty_body", { env: env.name })}
              />
            </Panel>
          ) : (
            <Panel aria-live="polite" className="flex flex-col divide-y">
              <div className="flex flex-wrap items-center gap-x-6 gap-y-3 p-4">
                <div className="flex flex-col gap-0.5">
                  <span className="text-micro text-muted-foreground uppercase">
                    {t("flags.variant")}
                  </span>
                  <span className="font-semibold text-kpi">{r.variant ?? "—"}</span>
                </div>
                <dl className="grid min-w-0 flex-1 grid-cols-[auto_minmax(0,1fr)] gap-x-4 gap-y-1 text-body">
                  <dt className="text-muted-foreground">{t("flags.value")}</dt>
                  <dd className="truncate text-mono">{JSON.stringify(r.value ?? null)}</dd>
                  <dt className="text-muted-foreground">{t("flags.reason")}</dt>
                  <dd className="flex min-w-0 flex-wrap items-center gap-2">
                    <StatusBadge status={r.error_code ? "error" : "ok"} label={r.reason} />
                    {r.rule_id && <code className="text-mono">{r.rule_id}</code>}
                    {r.reason_detail && <code className="text-mono">{r.reason_detail}</code>}
                    {r.error_code && <code className="text-mono">{r.error_code}</code>}
                  </dd>
                  <dt className="text-muted-foreground">{t("flags.unit")}</dt>
                  <dd className="truncate text-mono">{r.unit ?? "—"}</dd>
                  <dt className="text-muted-foreground">{t("flags.exposure")}</dt>
                  <dd>{r.track ? t("flags.exposure_logged") : t("flags.exposure_not_logged")}</dd>
                </dl>
              </div>
              {r.steps && r.steps.length > 0 && (
                <ol aria-label={t("flags.steps")} className="flex flex-col gap-0 p-4">
                  {r.steps.map((s, i) => {
                    const { step, outcome, ...rest } = s;
                    const pass = PASS.has(String(outcome));
                    const fail = FAIL.has(String(outcome));
                    const Icon = pass ? Check : fail ? X : Circle;
                    return (
                      // biome-ignore lint/suspicious/noArrayIndexKey: steps are an ordered trace
                      <li key={i} className="relative flex gap-3 pb-4 last:pb-0">
                        {i < (r.steps?.length ?? 0) - 1 && (
                          <span
                            aria-hidden
                            className="absolute start-2.5 top-6 bottom-0 w-px bg-border"
                          />
                        )}
                        <span
                          className={cn(
                            "flex size-5 shrink-0 items-center justify-center rounded-full border bg-card [&_svg]:size-3",
                            pass && "border-success/50 text-success",
                            fail && "border-destructive/50 text-destructive-foreground",
                          )}
                        >
                          <Icon aria-hidden />
                        </span>
                        <div className="flex min-w-0 flex-col gap-0.5">
                          <span className="text-body">
                            <span className="font-medium">{step}</span>
                            {outcome && (
                              <span className="ms-2 text-muted-foreground">{outcome}</span>
                            )}
                          </span>
                          {Object.keys(rest).length > 0 && (
                            <JsonInspector value={rest} label={step} framed={false} />
                          )}
                        </div>
                      </li>
                    );
                  })}
                </ol>
              )}
            </Panel>
          )}
        </Section>
      </div>
    </div>
  );
}
