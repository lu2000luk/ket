// `/account/security` (08 §2.5, §2.8): password and the session list with revoke. 2FA and passkeys arrive with
// #126 (their server side does not exist yet).

import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import { PageHeader } from "@/components/page";
import { QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { ApiError, useApi } from "@/lib/api";
import { formatDateTime, t } from "@/lib/i18n";
import { sessionsQuery } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/account/security")({ component: Security });

function Security() {
  return (
    <>
      <PageHeader title={t("account.security")} />
      <PasswordCard />
      <SessionsCard />
    </>
  );
}

function PasswordCard() {
  const api = useApi();
  const qc = useQueryClient();
  const [error, setError] = useState<string | null>(null);
  const change = useMutation({
    mutationFn: (b: { current_password: string; new_password: string }) =>
      api.request("POST", "/me/password", b),
    onSuccess: () => {
      toast.success(t("security.password_changed"));
      void qc.invalidateQueries({ queryKey: sessionsQuery(api).queryKey });
    },
    onError: (e) =>
      setError(
        e instanceof ApiError && e.code === "invalid_credentials"
          ? t("security.wrong_password")
          : errorMessage(e),
      ),
  });

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const form = e.currentTarget;
    const f = new FormData(form);
    const next = String(f.get("new_password"));
    if (next !== String(f.get("confirm_password"))) {
      setError(t("security.mismatch"));
      return;
    }
    setError(null);
    change.mutate(
      { current_password: String(f.get("current_password")), new_password: next },
      { onSuccess: () => form.reset() },
    );
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("security.password")}</CardTitle>
        <CardDescription>{t("security.password_body")}</CardDescription>
      </CardHeader>
      <CardPanel>
        <form className="flex flex-col gap-4" onSubmit={submit}>
          <Field>
            <FieldLabel>{t("security.current")}</FieldLabel>
            <Input
              name="current_password"
              type="password"
              autoComplete="current-password"
              required
            />
          </Field>
          <Field>
            <FieldLabel>{t("security.new")}</FieldLabel>
            <Input
              name="new_password"
              type="password"
              autoComplete="new-password"
              minLength={12}
              required
            />
            <FieldDescription>{t("security.new_help")}</FieldDescription>
          </Field>
          <Field>
            <FieldLabel>{t("security.confirm")}</FieldLabel>
            <Input
              name="confirm_password"
              type="password"
              autoComplete="new-password"
              minLength={12}
              required
            />
          </Field>
          {error && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {error}
            </p>
          )}
          <div>
            <Button type="submit" loading={change.isPending}>
              {t("security.change")}
            </Button>
          </div>
        </form>
      </CardPanel>
    </Card>
  );
}

function SessionsCard() {
  const api = useApi();
  const qc = useQueryClient();
  const q = useQuery(sessionsQuery(api));
  const revoke = useMutation({
    mutationFn: (id: string) => api.request("DELETE", `/me/sessions/${encodeURIComponent(id)}`),
    onSuccess: () => {
      toast.success(t("security.revoked"));
      void qc.invalidateQueries({ queryKey: sessionsQuery(api).queryKey });
    },
    onError: (e) => toast.error(e),
  });

  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("security.sessions")}</CardTitle>
        <CardDescription>{t("security.sessions_body")}</CardDescription>
      </CardHeader>
      <CardPanel>
        {q.isPending ? (
          <Skeleton className="h-24 w-full" />
        ) : q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : (
          <Table aria-label={t("security.sessions")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("security.device")}</TableHead>
                <TableHead>{t("security.ip")}</TableHead>
                <TableHead>{t("security.last_seen")}</TableHead>
                <TableHead>
                  <span className="sr-only">{t("security.actions")}</span>
                </TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {q.data.items.map((s) => (
                <TableRow key={s.id}>
                  <TableCell className="max-w-72 truncate" title={s.user_agent ?? ""}>
                    {s.user_agent || t("security.unknown_device")}
                    {s.current && (
                      <Badge variant="success" className="ms-2">
                        {t("security.this_session")}
                      </Badge>
                    )}
                  </TableCell>
                  <TableCell className="font-mono">{s.ip ?? "—"}</TableCell>
                  <TableCell>{formatDateTime(s.last_seen_at)}</TableCell>
                  <TableCell className="text-end">
                    {!s.current && (
                      <Button
                        size="sm"
                        variant="destructive-outline"
                        loading={revoke.isPending && revoke.variables === s.id}
                        onClick={() => revoke.mutate(s.id)}
                        aria-label={t("security.revoke_label", { device: s.user_agent || s.id })}
                      >
                        {t("security.revoke")}
                      </Button>
                    )}
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        )}
      </CardPanel>
    </Card>
  );
}
