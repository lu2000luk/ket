// Try the flag in this env: `flags.explain` for a real user or a hand-written context (05 §4.4 step trace), and the
// user's override of this flag (`flags.set_user_override` / `clear_user_override`, audited, OD-53).
import { useMutation } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import { Choice } from "@/components/flags/choice";
import { useFlag } from "@/components/flags/use-flag";
import { JsonInput } from "@/components/flags/value-input";
import { QueryError } from "@/components/states";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import type { EnvFlag } from "@/lib/flags";
import { formatDateTime, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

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

interface Override {
  flag_key?: string;
  variant?: string | null;
  expires_at?: number | null;
  set_at?: number | null;
  source?: string | null;
  ignored?: boolean;
}

const DAY = 86_400_000;

function TestFlag() {
  const { env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const f = useFlag(env.id, flagKey).data as EnvFlag;
  return (
    <div className="grid grid-cols-2 items-start gap-4">
      <ExplainCard flag={f} />
      <OverrideCard flag={f} />
    </div>
  );
}

function ExplainCard({ flag: f }: { flag: EnvFlag }) {
  const { env } = Route.useRouteContext();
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
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("flags.explain")}</CardTitle>
        <CardDescription>{t("flags.explain_help")}</CardDescription>
      </CardHeader>
      <CardPanel className="flex flex-col gap-4">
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
              rows={8}
            />
            <FieldDescription>{t("flags.context_help")}</FieldDescription>
          </Field>
        )}
        <div>
          <Button
            onClick={run}
            loading={explain.isPending}
            disabled={mode === "user" ? user.trim() === "" : !ok}
          >
            {t("flags.explain_run")}
          </Button>
        </div>
        {explain.isError && <QueryError error={explain.error} />}
        {r && (
          <div className="flex flex-col gap-3" aria-live="polite">
            <dl className="grid grid-cols-[8rem_1fr] gap-x-3 gap-y-1 text-sm">
              <dt className="text-muted-foreground">{t("flags.variant")}</dt>
              <dd className="font-mono">{r.variant ?? "—"}</dd>
              <dt className="text-muted-foreground">{t("flags.value")}</dt>
              <dd className="font-mono">{JSON.stringify(r.value ?? null)}</dd>
              <dt className="text-muted-foreground">{t("flags.reason")}</dt>
              <dd>
                <Badge variant="outline">{r.reason}</Badge>
                {r.reason_detail && (
                  <span className="ms-2 font-mono text-xs">{r.reason_detail}</span>
                )}
                {r.rule_id && <span className="ms-2 font-mono text-xs">{r.rule_id}</span>}
                {r.error_code && <span className="ms-2 font-mono text-xs">{r.error_code}</span>}
              </dd>
              <dt className="text-muted-foreground">{t("flags.unit")}</dt>
              <dd className="font-mono">{r.unit ?? "—"}</dd>
              <dt className="text-muted-foreground">{t("flags.exposure")}</dt>
              <dd>{r.track ? t("flags.exposure_logged") : t("flags.exposure_not_logged")}</dd>
            </dl>
            {r.steps && r.steps.length > 0 && (
              <Table aria-label={t("flags.steps")}>
                <TableHeader>
                  <TableRow>
                    <TableHead>{t("flags.step")}</TableHead>
                    <TableHead>{t("flags.outcome")}</TableHead>
                    <TableHead>{t("flags.detail")}</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {r.steps.map((s, i) => {
                    const { step, outcome, ...rest } = s;
                    return (
                      // biome-ignore lint/suspicious/noArrayIndexKey: steps are an ordered trace
                      <TableRow key={i}>
                        <TableCell>{step}</TableCell>
                        <TableCell>{outcome ?? ""}</TableCell>
                        <TableCell className="font-mono text-xs">
                          {Object.keys(rest).length ? JSON.stringify(rest) : ""}
                        </TableCell>
                      </TableRow>
                    );
                  })}
                </TableBody>
              </Table>
            )}
          </div>
        )}
      </CardPanel>
    </Card>
  );
}

function OverrideCard({ flag: f }: { flag: EnvFlag }) {
  const { project, env } = Route.useRouteContext();
  const [user, setUser] = useState("");
  const [lookup, setLookup] = useState("");
  const [variant, setVariant] = useState(f.variants[0]?.key ?? "");
  const [days, setDays] = useState("");
  const canWrite = can(project, "flags:write");

  const q = useOpQuery<{ overrides: Override[] }>(
    "flags.list_user_overrides",
    { env_id: env.id, app_user_id: lookup },
    { enabled: lookup !== "" },
  );
  const mine = q.data?.overrides.find((o) => o.flag_key === f.key && o.variant);
  const setOp = useOpMutation("flags.set_user_override", {
    onSuccess: () => toast.success(t("flags.override_set", { user: lookup, variant })),
  });
  const clearOp = useOpMutation("flags.clear_user_override", {
    onSuccess: () => toast.success(t("flags.override_cleared", { user: lookup })),
  });
  const ttl = Number(days) > 0 ? Math.min(365, Number(days)) * DAY : undefined;

  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("flags.override")}</CardTitle>
        <CardDescription>{t("flags.override_help")}</CardDescription>
      </CardHeader>
      <CardPanel className="flex flex-col gap-4">
        {!f.allow_user_overrides && (
          <Alert variant="warning">
            <AlertTitle>{t("flags.overrides_off")}</AlertTitle>
            <AlertDescription>{t("flags.overrides_off_body", { env: env.name })}</AlertDescription>
          </Alert>
        )}
        <form
          className="flex items-end gap-2"
          onSubmit={(e) => {
            e.preventDefault();
            setLookup(user.trim());
          }}
        >
          <Field className="flex-1">
            <FieldLabel>{t("flags.app_user_id")}</FieldLabel>
            <Input value={user} onChange={(e) => setUser(e.target.value)} placeholder="u_42" />
          </Field>
          <Button type="submit" variant="outline" disabled={user.trim() === ""}>
            {t("flags.override_lookup")}
          </Button>
        </form>
        {lookup && q.isError && <QueryError error={q.error} />}
        {lookup && q.data && (
          <div className="flex flex-col gap-3">
            <p className="text-sm" aria-live="polite">
              {mine
                ? t("flags.override_current", {
                    user: lookup,
                    variant: mine.variant ?? "",
                    since: mine.set_at ? formatDateTime(new Date(mine.set_at).toISOString()) : "—",
                    until: mine.expires_at
                      ? formatDateTime(new Date(mine.expires_at).toISOString())
                      : t("flags.never"),
                  })
                : t("flags.override_none", { user: lookup })}
              {mine?.ignored && ` ${t("flags.override_ignored")}`}
            </p>
            <fieldset disabled={!canWrite} className="flex flex-wrap items-end gap-2">
              <Field>
                <FieldLabel>{t("flags.variant")}</FieldLabel>
                <Choice
                  label={t("flags.override_variant")}
                  value={variant}
                  options={f.variants.map((v) => [v.key, v.key])}
                  onChange={setVariant}
                />
              </Field>
              <Field>
                <FieldLabel>{t("flags.override_days")}</FieldLabel>
                <Input
                  type="number"
                  min={1}
                  max={365}
                  className="w-28"
                  value={days}
                  onChange={(e) => setDays(e.target.value)}
                  placeholder={t("flags.never")}
                />
              </Field>
              <Button
                loading={setOp.isPending}
                onClick={() =>
                  setOp.mutate({
                    env_id: env.id,
                    key: f.key,
                    app_user_id: lookup,
                    variant,
                    ...(ttl ? { ttl_ms: ttl } : {}),
                  })
                }
              >
                {t("flags.override_save")}
              </Button>
              {mine && (
                <Button
                  variant="outline"
                  loading={clearOp.isPending}
                  onClick={() =>
                    clearOp.mutate({ env_id: env.id, key: f.key, app_user_id: lookup })
                  }
                >
                  {t("flags.override_clear")}
                </Button>
              )}
            </fieldset>
            {(setOp.isError || clearOp.isError) && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {errorMessage(setOp.error ?? clearOp.error)}
              </p>
            )}
          </div>
        )}
      </CardPanel>
    </Card>
  );
}
