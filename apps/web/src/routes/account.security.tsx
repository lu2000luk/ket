// `/account/security` (08 §2.5, §2.8): password and the session list with revoke (one or all others). 2FA and
// passkeys arrive with #126 (their server side does not exist yet).

import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Laptop, Smartphone } from "lucide-react";
import { type FormEvent, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, ConfirmButton, Section, SettingsPage } from "@/components/settings/kit";
import { QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { ApiError, useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import { type SessionRow, sessionsQuery } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/account/security")({ component: Security });

function Security() {
  return (
    <SettingsPage wide title={t("account.security")} description={t("security.page_body")}>
      <PasswordSection />
      <SessionsSection />
    </SettingsPage>
  );
}

function PasswordSection() {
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
    <Section
      title={t("security.password")}
      description={t("security.password_body")}
      variant="flush"
    >
      <form className="flex flex-col" onSubmit={submit}>
        <div className="flex max-w-md flex-col gap-5 p-4">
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
            <p role="alert" className="text-body text-destructive-foreground">
              {error}
            </p>
          )}
        </div>
        <div className="flex min-h-12 items-center justify-between gap-4 rounded-b-xl border-t bg-muted/50 px-4 py-2.5">
          <p className="text-meta text-muted-foreground">{t("security.password_hint")}</p>
          <Button type="submit" loading={change.isPending}>
            {t("security.change")}
          </Button>
        </div>
      </form>
    </Section>
  );
}

/** "Firefox on macOS" from a user agent; the raw string stays in the cell's title. */
export function deviceName(ua: string | null | undefined): string | null {
  if (!ua) return null;
  const browser = /Edg\//.test(ua)
    ? "Edge"
    : /Firefox\//.test(ua)
      ? "Firefox"
      : /Chrome\//.test(ua)
        ? "Chrome"
        : /Safari\//.test(ua)
          ? "Safari"
          : /curl\//.test(ua)
            ? "curl"
            : null;
  const os = /iPhone|iPad/.test(ua)
    ? "iOS"
    : /Android/.test(ua)
      ? "Android"
      : /Mac OS X|Macintosh/.test(ua)
        ? "macOS"
        : /Windows/.test(ua)
          ? "Windows"
          : /Linux/.test(ua)
            ? "Linux"
            : null;
  if (browser && os) return t("security.browser_on", { browser, os });
  return browser ?? os ?? ua;
}

function SessionsSection() {
  const api = useApi();
  const qc = useQueryClient();
  const q = useQuery(sessionsQuery(api));
  const refresh = () => qc.invalidateQueries({ queryKey: sessionsQuery(api).queryKey });
  const revoke = useMutation({
    mutationFn: (id: string) => api.request("DELETE", `/me/sessions/${encodeURIComponent(id)}`),
    onSuccess: () => {
      toast.success(t("security.revoked"));
      void refresh();
    },
    onError: (e) => toast.error(e),
  });
  const others = (q.data?.items ?? []).filter((s) => !s.current);
  const revokeOthers = useMutation({
    mutationFn: async () => {
      for (const s of others)
        await api.request("DELETE", `/me/sessions/${encodeURIComponent(s.id)}`);
    },
    onSuccess: () => toast.success(t("security.revoked_all")),
    onError: (e) => toast.error(e),
    onSettled: () => void refresh(),
  });

  const columns: Column<SessionRow>[] = [
    {
      id: "device",
      header: t("security.device"),
      title: (s) => s.user_agent ?? undefined,
      cell: (s) => (
        <span className="flex min-w-0 items-center gap-2">
          {/iPhone|Android|Mobile/.test(s.user_agent ?? "") ? (
            <Smartphone aria-hidden className="size-4 shrink-0 text-muted-foreground" />
          ) : (
            <Laptop aria-hidden className="size-4 shrink-0 text-muted-foreground" />
          )}
          <span className="truncate">
            {deviceName(s.user_agent) ?? t("security.unknown_device")}
          </span>
          {s.current && <StatusBadge status="active" label={t("security.this_session")} />}
        </span>
      ),
    },
    {
      id: "ip",
      header: t("security.ip"),
      cell: (s) => <span className="font-mono">{s.ip ?? "—"}</span>,
    },
    { id: "seen", header: t("security.last_seen"), cell: (s) => <Ago at={s.last_seen_at} /> },
    {
      id: "started",
      header: t("security.signed_in"),
      cell: (s) => <Ago at={s.inserted_at} />,
      defaultHidden: true,
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("security.actions")}</span>,
      label: t("security.actions"),
      hideable: false,
      className: "w-24 text-end",
      cell: (s) =>
        !s.current && (
          <Button
            size="sm"
            variant="ghost"
            loading={revoke.isPending && revoke.variables === s.id}
            onClick={() => revoke.mutate(s.id)}
            aria-label={t("security.revoke_label", { device: s.user_agent || s.id })}
          >
            {t("security.revoke")}
          </Button>
        ),
    },
  ];

  return (
    <Section
      variant="bare"
      title={t("security.sessions")}
      description={t("security.sessions_body")}
      actions={
        others.length > 0 && (
          <ConfirmButton
            label={t("security.revoke_all")}
            title={t("security.revoke_all_title")}
            description={t("security.revoke_all_body", { n: others.length })}
            confirmLabel={t("security.revoke_all")}
            pending={revokeOthers.isPending}
            onConfirm={() => revokeOthers.mutate()}
          />
        )
      }
    >
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="sessions"
          label={t("security.sessions")}
          columns={columns}
          rows={q.data?.items}
          loading={q.isPending}
          rowKey={(s) => s.id}
          controls={false}
        />
      )}
    </Section>
  );
}
