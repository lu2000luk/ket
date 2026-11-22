import { useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, redirect, useNavigate } from "@tanstack/react-router";
import { CircleAlert, Info } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { ApiError, useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import { safeNext } from "@/lib/paths";
import { instanceQuery, login, meQuery } from "@/lib/session";
import { errorMessage } from "@/lib/toast";

export const Route = createFileRoute("/login")({
  validateSearch: (s: Record<string, unknown>): { next?: string } =>
    typeof s.next === "string" ? { next: s.next } : {},
  beforeLoad: async ({ context, search }) => {
    // already signed in: straight on
    const me = await context.queryClient.fetchQuery(meQuery(context.api)).catch(() => null);
    if (me) throw redirect({ href: safeNext(search.next) });
  },
  head: () => ({ meta: [{ title: `${t("login.title")} · Ket` }] }),
  component: LoginPage,
});

function LoginPage() {
  const api = useApi();
  const qc = useQueryClient();
  const navigate = useNavigate();
  const { next } = Route.useSearch();
  const instance = useQuery(instanceQuery(api));
  const [error, setError] = useState<unknown>(null);
  const [busy, setBusy] = useState(false);

  async function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const form = new FormData(e.currentTarget);
    setBusy(true);
    setError(null);
    try {
      await login(api, qc, String(form.get("email")), String(form.get("password")));
      await navigate({ href: safeNext(next) });
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }

  return (
    <main className="flex min-h-screen items-center justify-center bg-muted/40 p-6">
      <Card className="w-full max-w-sm">
        <CardHeader>
          <CardTitle>
            <h1>{t("login.title")}</h1>
          </CardTitle>
          <CardDescription>{t("login.subtitle")}</CardDescription>
        </CardHeader>
        <CardPanel className="flex flex-col gap-4">
          {instance.data?.setup_required && (
            <Alert variant="info">
              <Info aria-hidden />
              <AlertTitle>{t("login.setup_title")}</AlertTitle>
              <AlertDescription>{t("login.setup_body")}</AlertDescription>
            </Alert>
          )}
          {error != null && (
            <Alert variant="error">
              <CircleAlert aria-hidden />
              <AlertTitle>{t("login.failed")}</AlertTitle>
              <AlertDescription>{loginError(error)}</AlertDescription>
            </Alert>
          )}
          <form className="flex flex-col gap-4" onSubmit={submit}>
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
          {instance.data?.source_url && (
            <p className="text-center text-muted-foreground text-xs">
              <a className="underline" href={instance.data.source_url}>
                {t("shell.source")}
              </a>
            </p>
          )}
        </CardPanel>
      </Card>
    </main>
  );
}

function loginError(err: unknown) {
  if (err instanceof ApiError) {
    if (err.code === "invalid_credentials") return t("login.invalid");
    if (err.code === "rate_limited") return t("login.rate_limited");
    if (err.code === "totp_required") return t("login.totp_required");
  }
  return errorMessage(err);
}
