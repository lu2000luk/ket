// `/oauth/consent` (08 §2.5 Global rows, 07 §4.10, #109): an MCP client asks to act as the member. `/oauth/authorize`
// checks the request and sends the browser here with a sealed `request`; this page shows the app (its host first),
// lets the member pick the org, an environment restriction and read-only, and answers through
// `POST /api/v1/oauth/decision`, whose `redirect_to` goes back to the app with a code (or `access_denied`).
import { useQuery } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Check, CircleAlert, Minus, ShieldAlert } from "lucide-react";
import { useMemo, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Avatar, AvatarFallback } from "@/components/ui/avatar";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Card,
  CardDescription,
  CardFooter,
  CardHeader,
  CardPanel,
  CardTitle,
} from "@/components/ui/card";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { useApi } from "@/lib/api";
import { requireMe } from "@/lib/guards";
import { type MessageKey, t } from "@/lib/i18n";
import {
  approval,
  type Consent,
  consent,
  decide,
  defaultOrg,
  grantedScopes,
  safeRedirect,
} from "@/lib/mcp";

export const Route = createFileRoute("/oauth/consent")({
  validateSearch: (s: Record<string, unknown>): { request?: string } =>
    typeof s.request === "string" ? { request: s.request } : {},
  beforeLoad: async ({ context, location }) => ({ me: await requireMe(context, location.href) }),
  head: () => ({ meta: [{ title: `${t("consent.page_title")} · Ket` }] }),
  component: ConsentPage,
});

/** Navigation away from the SPA (tests replace it). */
export const leave = { to: (url: string) => window.location.assign(url) };

function ConsentPage() {
  const api = useApi();
  const { request } = Route.useSearch();
  const q = useQuery({
    queryKey: ["oauth.consent", request],
    queryFn: () => consent(api, request ?? ""),
    enabled: !!request,
    retry: false,
    staleTime: Number.POSITIVE_INFINITY,
  });

  return (
    <main className="flex min-h-screen items-start justify-center bg-muted/40 p-4 sm:items-center sm:p-6">
      <Card className="w-full max-w-md">
        {!request || q.isError ? (
          <CardPanel>
            <Alert variant="error">
              <CircleAlert aria-hidden />
              <AlertTitle>{t("consent.page_title")}</AlertTitle>
              <AlertDescription>
                {t("consent.expired")}
                {q.isError && <ErrorFix error={q.error} className="text-sm" />}
              </AlertDescription>
            </Alert>
          </CardPanel>
        ) : q.data ? (
          <ConsentForm data={q.data} request={request} />
        ) : (
          <CardPanel
            className="flex flex-col gap-3"
            role="status"
            aria-busy="true"
            aria-label={t("state.loading")}
          >
            <Skeleton className="h-8 w-2/3" />
            <Skeleton className="h-24 w-full" />
            <Skeleton className="h-32 w-full" />
          </CardPanel>
        )}
      </Card>
    </main>
  );
}

function ConsentForm({ data, request }: { data: Consent; request: string }) {
  const api = useApi();
  const host = data.client.host ?? data.redirect_host ?? data.client.client_id;
  const [orgId, setOrgId] = useState(defaultOrg(data.orgs)?.id ?? "");
  const org = data.orgs.find((o) => o.id === orgId);
  const [mode, setMode] = useState<"all" | "some">("all");
  const [envIds, setEnvIds] = useState<string[]>([]);
  const [readOnly, setReadOnly] = useState(false);
  const [busy, setBusy] = useState<"allow" | "deny" | null>(null);
  const [error, setError] = useState<unknown>(null);
  const granted = useMemo(
    () => grantedScopes(data.scopes, org, readOnly),
    [data.scopes, org, readOnly],
  );
  const needEnv = mode === "some" && envIds.length === 0;

  async function answer(allow: boolean) {
    if (allow && (!org || needEnv)) return;
    setBusy(allow ? "allow" : "deny");
    setError(null);
    try {
      const body =
        allow && org
          ? approval(org, mode === "some" ? envIds : null, readOnly)
          : { approve: false };
      const { redirect_to } = await decide(api, request, body);
      const url = safeRedirect(redirect_to);
      if (url) leave.to(url);
    } catch (e) {
      setError(e);
      setBusy(null);
    }
  }

  return (
    <>
      <CardHeader className="flex flex-row items-start gap-3">
        <Avatar className="rounded-lg [--avatar-size:--spacing(10)]">
          <AvatarFallback className="rounded-lg">
            {data.client.name.slice(0, 1).toUpperCase()}
          </AvatarFallback>
        </Avatar>
        <div className="flex min-w-0 flex-1 flex-col gap-1">
          <CardTitle>
            <h1 className="break-words">{t("consent.title", { name: data.client.name })}</h1>
          </CardTitle>
          <CardDescription className="break-words">{t("consent.lead", { host })}</CardDescription>
          <div className="flex flex-wrap items-center gap-2 pt-1">
            <code className="break-all rounded-sm bg-muted px-1.5 py-0.5 font-mono text-xs">
              {host}
            </code>
            <Badge variant={data.client.kind === "dcr" ? "warning" : "outline"}>
              {t(`consent.kind.${data.client.kind}` as MessageKey)}
            </Badge>
          </div>
        </div>
      </CardHeader>
      <CardPanel className="flex flex-col gap-6">
        {data.client.kind === "dcr" && (
          <Alert variant="warning">
            <ShieldAlert aria-hidden />
            <AlertDescription>{t("consent.dcr_warning", { host })}</AlertDescription>
          </Alert>
        )}
        {error != null && (
          <Alert variant="error">
            <CircleAlert aria-hidden />
            <AlertDescription>
              <ErrorFix error={error} className="text-sm" />
            </AlertDescription>
          </Alert>
        )}
        {data.orgs.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("consent.no_orgs")}</p>
        ) : (
          <>
            <Field>
              <FieldLabel>{t("consent.org")}</FieldLabel>
              <Select
                items={data.orgs.map((o) => ({ value: o.id, label: o.name }))}
                value={orgId}
                onValueChange={(v) => {
                  setOrgId(String(v ?? ""));
                  setEnvIds([]);
                }}
              >
                <SelectTrigger aria-label={t("consent.org")}>
                  <SelectValue />
                </SelectTrigger>
                <SelectPopup>
                  {data.orgs.map((o) => (
                    <SelectItem key={o.id} value={o.id}>
                      {o.name}
                    </SelectItem>
                  ))}
                </SelectPopup>
              </Select>
              {org && !org.allowed && (
                <p role="alert" className="text-destructive-foreground text-xs">
                  {t("consent.org_blocked", { org: org.name, host })}
                </p>
              )}
            </Field>

            <Field>
              <FieldLabel>{t("consent.access")}</FieldLabel>
              <RadioGroup
                aria-label={t("consent.access")}
                value={mode}
                onValueChange={(v) => setMode(v === "some" ? "some" : "all")}
                className="gap-2"
              >
                {(["all", "some"] as const).map((m) => (
                  <Label key={m} className="flex items-center gap-2 font-normal">
                    <Radio
                      value={m}
                      aria-label={t(m === "all" ? "consent.access_all" : "consent.access_some")}
                    />
                    {t(m === "all" ? "consent.access_all" : "consent.access_some")}
                  </Label>
                ))}
              </RadioGroup>
              {mode === "some" && org && (
                <fieldset className="mt-2 flex max-h-56 flex-col gap-3 overflow-y-auto rounded-lg border p-3">
                  <legend className="sr-only">{t("consent.envs")}</legend>
                  {org.projects.map((p) => (
                    <div key={p.id} className="flex flex-col gap-1.5">
                      <p className="truncate font-medium text-muted-foreground text-xs">{p.name}</p>
                      {p.environments.map((e) => (
                        <Label key={e.id} className="flex items-center gap-2 font-normal">
                          <Checkbox
                            aria-label={`${p.name} · ${e.name}`}
                            checked={envIds.includes(e.id)}
                            onCheckedChange={(c) =>
                              setEnvIds((ids) =>
                                c ? [...ids, e.id] : ids.filter((i) => i !== e.id),
                              )
                            }
                          />
                          <span className="truncate">
                            {p.name} · {e.name}
                          </span>
                        </Label>
                      ))}
                    </div>
                  ))}
                  {needEnv && (
                    <p className="text-muted-foreground text-xs">{t("consent.pick_env")}</p>
                  )}
                </fieldset>
              )}
            </Field>

            <Field className="flex-row items-start gap-3">
              <Switch
                aria-label={t("consent.read_only")}
                checked={readOnly}
                onCheckedChange={setReadOnly}
              />
              <div className="flex flex-col gap-1">
                <FieldLabel>{t("consent.read_only")}</FieldLabel>
                <FieldDescription>{t("consent.read_only_help")}</FieldDescription>
              </div>
            </Field>

            <section className="flex flex-col gap-2" aria-labelledby="consent-scopes">
              <h2 id="consent-scopes" className="font-semibold text-sm">
                {t("consent.scopes")}
              </h2>
              <ul className="flex flex-col gap-1.5">
                {data.scopes.map((s) => {
                  const on = granted.has(s.scope);
                  return (
                    <li
                      key={s.scope}
                      className={
                        on
                          ? "flex items-start gap-2 text-sm"
                          : "flex items-start gap-2 text-muted-foreground text-sm"
                      }
                    >
                      {on ? (
                        <Check aria-hidden className="mt-0.5 size-3.5 shrink-0" />
                      ) : (
                        <Minus aria-hidden className="mt-0.5 size-3.5 shrink-0" />
                      )}
                      <span className="min-w-0">
                        <span className={on ? undefined : "line-through"}>{s.description}</span>{" "}
                        <code className="font-mono text-muted-foreground text-xs">{s.scope}</code>
                        {!on && !readOnly && (
                          <span className="sr-only">. {t("consent.not_held")}</span>
                        )}
                      </span>
                    </li>
                  );
                })}
              </ul>
              <p className="text-muted-foreground text-xs">{t("consent.confirmations")}</p>
            </section>
          </>
        )}
      </CardPanel>
      <CardFooter className="flex flex-col items-stretch gap-3">
        <div className="flex flex-wrap justify-end gap-2">
          <Button
            variant="outline"
            loading={busy === "deny"}
            disabled={busy !== null}
            onClick={() => answer(false)}
          >
            {t("consent.deny")}
          </Button>
          <Button
            loading={busy === "allow"}
            disabled={busy !== null || !org || !org.allowed || needEnv}
            onClick={() => answer(true)}
          >
            {t("consent.allow")}
          </Button>
        </div>
        {data.redirect_host && (
          <p className="text-right text-muted-foreground text-xs">
            {t("consent.back_to", { host: data.redirect_host })}
          </p>
        )}
      </CardFooter>
    </>
  );
}
