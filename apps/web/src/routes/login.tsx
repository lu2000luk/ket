// `/login` (08 §2.8, §9.3): password, then the authenticator or a recovery code when the account has 2FA; "Continue
// with SSO" finds the org of a verified email domain and goes to its identity provider. `sso_error` is the code the
// SSO callback sent back.

import { useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, redirect, useNavigate } from "@tanstack/react-router";
import { CircleAlert, Info } from "lucide-react";
import { type FormEvent, useMemo, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { ApiError, useApi } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import { safeNext } from "@/lib/paths";
import { instanceQuery, login, meQuery, ssoStartUrl } from "@/lib/session";
import { useRemembered } from "@/lib/sidebar";

interface LoginSearch {
  next?: string;
  sso_error?: string;
}

export const Route = createFileRoute("/login")({
  validateSearch: (s: Record<string, unknown>): LoginSearch => ({
    ...(typeof s.next === "string" ? { next: s.next } : {}),
    ...(typeof s.sso_error === "string" ? { sso_error: s.sso_error } : {}),
  }),
  beforeLoad: async ({ context, search }) => {
    // already signed in: straight on
    const me = await context.queryClient.fetchQuery(meQuery(context.api)).catch(() => null);
    if (me) throw redirect({ href: safeNext(search.next) });
  },
  head: () => ({ meta: [{ title: `${t("login.title")} · Ket` }] }),
  component: LoginPage,
});

type Step =
  | { kind: "password" }
  | { kind: "second"; email: string; password: string; recovery: boolean };

function LoginPage() {
  const api = useApi();
  const qc = useQueryClient();
  const navigate = useNavigate();
  const { next, sso_error } = Route.useSearch();
  const instance = useQuery(instanceQuery(api));
  const [step, setStep] = useState<Step>({ kind: "password" });
  const [sso, setSso] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const [busy, setBusy] = useState(false);

  async function run(fn: () => Promise<void>) {
    setBusy(true);
    setError(null);
    try {
      await fn();
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }

  function submitPassword(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const form = new FormData(e.currentTarget);
    const email = String(form.get("email"));
    const password = String(form.get("password"));
    void run(async () => {
      try {
        await login(api, qc, email, password);
      } catch (err) {
        if (err instanceof ApiError && err.code === "totp_required") {
          setStep({ kind: "second", email, password, recovery: false });
          return;
        }
        throw err;
      }
      await navigate({ href: safeNext(next) });
    });
  }

  function submitSecond(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    if (step.kind !== "second") return;
    const value = String(new FormData(e.currentTarget).get("code")).trim();
    void run(async () => {
      await login(
        api,
        qc,
        step.email,
        step.password,
        step.recovery ? { recovery_code: value } : { code: value.replace(/\s/g, "") },
      );
      await navigate({ href: safeNext(next) });
    });
  }

  function submitSso(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const email = String(new FormData(e.currentTarget).get("email"));
    void run(async () => {
      const found = await api.request<{ org_slug: string }>("POST", "/session/sso/discover", {
        email,
      });
      window.location.assign(ssoStartUrl(found.org_slug, next, email));
    });
  }

  // what the last visit offered, so the card keeps its height while the answer is on its way
  const offers = useRemembered<string>(
    "login",
    useMemo(
      () =>
        instance.data && [
          ...(instance.data.auth_methods.includes("sso") ? ["sso"] : []),
          ...(instance.data.source_url ? [instance.data.source_url] : []),
        ],
      [instance.data],
    ),
  );
  const ssoOn = offers.includes("sso");
  const sourceUrl = offers.find((o) => o !== "sso");
  const shownError = error ?? (sso_error ? new SsoError(sso_error) : null);

  return (
    <main className="flex min-h-screen items-center justify-center bg-muted/40 p-6">
      <Card className="w-full max-w-sm">
        <CardHeader>
          <CardTitle>
            <h1>{t("login.title")}</h1>
          </CardTitle>
        </CardHeader>
        <CardPanel className="flex flex-col gap-4">
          {instance.data?.setup_required && (
            <Alert variant="info">
              <Info aria-hidden />
              <AlertTitle>{t("login.setup_title")}</AlertTitle>
              <AlertDescription>{t("login.setup_body")}</AlertDescription>
            </Alert>
          )}
          {shownError != null && (
            <Alert variant="error">
              <CircleAlert aria-hidden />
              <AlertTitle>{t("login.failed")}</AlertTitle>
              <AlertDescription>
                <ErrorFix
                  error={loginError(shownError, sso || step.kind === "second")}
                  className="text-sm"
                />
                {shownError instanceof ApiError &&
                  shownError.code === "sso_required" &&
                  typeof shownError.details?.org_slug === "string" && (
                    <a
                      className="mt-1 block font-medium underline"
                      href={ssoStartUrl(shownError.details.org_slug, next)}
                    >
                      {t("login.sso")}
                    </a>
                  )}
              </AlertDescription>
            </Alert>
          )}
          {step.kind === "second" ? (
            <form
              className="flex flex-col gap-4"
              onSubmit={submitSecond}
              key={String(step.recovery)}
            >
              <Field>
                <FieldLabel>{step.recovery ? t("login.recovery") : t("login.code")}</FieldLabel>
                <Input
                  name="code"
                  autoComplete="one-time-code"
                  inputMode={step.recovery ? "text" : "numeric"}
                  pattern={step.recovery ? undefined : "[0-9 ]{6,7}"}
                  maxLength={step.recovery ? 16 : 7}
                  required
                  autoFocus
                />
                {!step.recovery && <FieldDescription>{t("login.code_help")}</FieldDescription>}
              </Field>
              <Button type="submit" loading={busy}>
                {t("login.verify")}
              </Button>
              <div className="flex items-center justify-between">
                <Button
                  type="button"
                  variant="ghost"
                  size="sm"
                  onClick={() => {
                    setError(null);
                    setStep({ kind: "password" });
                  }}
                >
                  {t("login.back")}
                </Button>
                <Button
                  type="button"
                  variant="link"
                  size="sm"
                  onClick={() => {
                    setError(null);
                    setStep({ ...step, recovery: !step.recovery });
                  }}
                >
                  {step.recovery ? t("login.use_code") : t("login.use_recovery")}
                </Button>
              </div>
            </form>
          ) : sso ? (
            <form className="flex flex-col gap-4" onSubmit={submitSso}>
              <Field>
                <FieldLabel>{t("login.sso_email")}</FieldLabel>
                <Input name="email" type="email" autoComplete="username" required autoFocus />
              </Field>
              <Button type="submit" loading={busy}>
                {t("login.sso")}
              </Button>
              <Button
                type="button"
                variant="ghost"
                onClick={() => {
                  setError(null);
                  setSso(false);
                }}
              >
                {t("login.back")}
              </Button>
            </form>
          ) : (
            <>
              <form className="flex flex-col gap-4" onSubmit={submitPassword}>
                <Field>
                  <FieldLabel>{t("login.email")}</FieldLabel>
                  <Input name="email" type="email" autoComplete="username" required autoFocus />
                </Field>
                <Field>
                  <FieldLabel>{t("login.password")}</FieldLabel>
                  <Input name="password" type="password" autoComplete="current-password" required />
                </Field>
                <Button type="submit" loading={busy}>
                  {t("login.submit")}
                </Button>
              </form>
              {ssoOn && (
                <>
                  <div className="flex items-center gap-3 text-meta text-muted-foreground">
                    <span className="h-px flex-1 bg-border" />
                    {t("login.or")}
                    <span className="h-px flex-1 bg-border" />
                  </div>
                  <Button
                    variant="outline"
                    onClick={() => {
                      setError(null);
                      setSso(true);
                    }}
                  >
                    {t("login.sso")}
                  </Button>
                </>
              )}
            </>
          )}
          {sourceUrl && (
            <p className="text-center text-muted-foreground text-xs">
              <a className="underline" href={sourceUrl}>
                {t("shell.source")}
              </a>
            </p>
          )}
        </CardPanel>
      </Card>
    </main>
  );
}

class SsoError extends Error {
  constructor(readonly code: string) {
    super(code);
  }
}

const SSO_ERRORS = new Set([
  "sso_failed",
  "sso_no_account",
  "sso_email_unverified",
  "sso_domain_not_allowed",
  "not_found",
]);

/** The sign-in wording of an error, else the error itself (ErrorFix explains it). */
function loginError(err: unknown, ssoOrSecond: boolean): unknown {
  if (err instanceof SsoError)
    return SSO_ERRORS.has(err.code)
      ? t(`login.sso_error.${err.code}` as MessageKey)
      : t("login.sso_error.sso_failed");
  if (err instanceof ApiError) {
    if (err.code === "invalid_credentials") return t("login.invalid");
    if (err.code === "rate_limited") return t("login.rate_limited");
    if (err.code === "totp_required") return t("login.totp_required");
    if (err.code === "invalid_totp") return t("login.invalid_totp");
    if (err.code === "not_found" && ssoOrSecond) return t("login.sso_none");
    if (err.code === "sso_required" && typeof err.details?.org_slug === "string")
      return t("login.sso_required", { org: err.details.org_slug });
  }
  return err;
}
