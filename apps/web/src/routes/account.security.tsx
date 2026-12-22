// `/account/security` (08 §2.5, §2.8): password, two-factor sign-in (TOTP enrolment with a QR code, recovery codes,
// turning it off) and the session list with revoke (one or all others).

import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Laptop, LogOut, Smartphone } from "lucide-react";
import { type FormEvent, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, ConfirmButton, Section, SettingsPage } from "@/components/settings/kit";
import { QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { ApiError, useApi } from "@/lib/api";
import { formatDateTime, t } from "@/lib/i18n";
import { qrEncode, qrPath } from "@/lib/qr";
import { meQuery, type SessionRow, sessionsQuery } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/account/security")({ component: Security });

function Security() {
  return (
    <SettingsPage title={t("account.security")}>
      <PasswordSection />
      <TwoFactorSection />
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
    <Section title={t("security.password")} variant="flush">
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

interface Enrollment {
  secret: string;
  uri: string;
  enrollment: string;
}

/** The authenticator app's QR code of an `otpauth://` URI; nothing when it is too long for one. */
function QrImage({ uri }: { uri: string }) {
  const qr = qrEncode(uri);
  if (!qr) return null;
  // 4 modules of quiet zone; dark on white in both themes so every camera reads it
  return (
    <svg
      role="img"
      aria-label={t("tfa.qr")}
      viewBox={`-4 -4 ${qr.size + 8} ${qr.size + 8}`}
      className="size-44 shrink-0 rounded-md border bg-white"
      shapeRendering="crispEdges"
    >
      <path d={qrPath(qr)} fill="#000" />
    </svg>
  );
}

function RecoveryCodes({ codes, onDone }: { codes: string[]; onDone: () => void }) {
  return (
    <div className="flex flex-col gap-3 rounded-xl border border-warning/40 bg-warning/8 p-4">
      <p className="font-medium text-body">{t("tfa.codes_title")}</p>
      <p className="text-meta text-muted-foreground">{t("tfa.codes_body")}</p>
      <ul className="grid grid-cols-2 gap-x-6 gap-y-1 font-mono text-mono sm:w-fit">
        {codes.map((c) => (
          <li key={c}>{c}</li>
        ))}
      </ul>
      <div className="flex gap-2">
        <Button
          size="sm"
          variant="outline"
          onClick={async () => {
            try {
              await navigator.clipboard.writeText(codes.join("\n"));
              toast.success(t("settings.copied"));
            } catch {
              toast.error(new Error(t("keys.copy_failed")));
            }
          }}
        >
          {t("tfa.codes_copy")}
        </Button>
        <Button size="sm" onClick={onDone}>
          {t("tfa.codes_done")}
        </Button>
      </div>
    </div>
  );
}

function TwoFactorSection() {
  const api = useApi();
  const qc = useQueryClient();
  const me = useQuery(meQuery(api));
  const status = me.data?.two_factor;
  const [enrol, setEnrol] = useState<Enrollment | null>(null);
  const [codes, setCodes] = useState<string[] | null>(null);
  const [turningOff, setTurningOff] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const refresh = () => qc.refetchQueries({ queryKey: meQuery(api).queryKey });

  const setup = useMutation({
    mutationFn: () => api.request<Enrollment>("POST", "/me/2fa/setup", {}),
    onSuccess: (e) => {
      setError(null);
      setEnrol(e);
    },
    onError: (e) => toast.error(e),
  });
  const enable = useMutation({
    mutationFn: (code: string) =>
      api.request<{ recovery_codes: string[] }>("POST", "/me/2fa/enable", {
        enrollment: enrol?.enrollment,
        code,
      }),
    onSuccess: (r) => {
      setEnrol(null);
      setCodes(r.recovery_codes);
      toast.success(t("tfa.enabled"));
      void refresh();
    },
    onError: (e) =>
      setError(
        e instanceof ApiError && e.code === "invalid_totp"
          ? t("login.invalid_totp")
          : errorMessage(e),
      ),
  });
  const regenerate = useMutation({
    mutationFn: () =>
      api.request<{ recovery_codes: string[] }>("POST", "/me/2fa/recovery-codes", {}),
    onSuccess: (r) => {
      setCodes(r.recovery_codes);
      void refresh();
    },
    onError: (e) => toast.error(e),
  });

  // the API names orgs by slug; people know them by name
  const required = (status?.required_by ?? []).map(
    (slug) => me.data?.orgs.find((o) => o.slug === slug)?.name ?? slug,
  );
  return (
    <Section title={t("tfa.title")}>
      <div className="flex flex-col gap-4">
        <div className="flex flex-wrap items-center gap-3">
          <StatusBadge
            status={status?.enabled ? "enabled" : "disabled"}
            label={status?.enabled ? t("tfa.on") : t("tfa.off")}
          />
          {status?.enabled && status.enabled_at && (
            <span className="text-meta text-muted-foreground">
              {t("tfa.since", { date: formatDateTime(status.enabled_at) })}
            </span>
          )}
          {status?.enabled && (
            <span className="text-meta text-muted-foreground">
              {t("tfa.codes_left", { n: status.recovery_codes_left })}
            </span>
          )}
          {required.length > 0 && (
            <span className="text-meta text-muted-foreground">
              {t("tfa.required_by", { orgs: required.join(", ") })}
            </span>
          )}
        </div>
        {codes && <RecoveryCodes codes={codes} onDone={() => setCodes(null)} />}
        {enrol ? (
          <form
            className="flex flex-col gap-4"
            onSubmit={(e) => {
              e.preventDefault();
              const code = String(new FormData(e.currentTarget).get("code")).replace(/\s/g, "");
              enable.mutate(code);
            }}
          >
            <p className="text-body">{t("tfa.scan")}</p>
            <div className="flex flex-wrap items-start gap-6">
              <QrImage uri={enrol.uri} />
              <div className="flex min-w-0 flex-1 flex-col gap-4">
                <Field>
                  <FieldLabel>{t("tfa.key")}</FieldLabel>
                  <span className="flex items-start gap-1">
                    {/* whole and in groups of four: it is typed by hand when the camera fails */}
                    <code className="min-w-0 whitespace-normal font-mono text-mono">
                      {enrol.secret.match(/.{1,4}/g)?.join(" ")}
                    </code>
                    <CopyValue value={enrol.secret} label={t("tfa.key")}>
                      {""}
                    </CopyValue>
                  </span>
                  <FieldDescription>
                    <a className="underline underline-offset-4" href={enrol.uri}>
                      {t("tfa.open_app")}
                    </a>
                  </FieldDescription>
                </Field>
                <Field>
                  <FieldLabel>{t("tfa.code")}</FieldLabel>
                  <Input
                    name="code"
                    autoComplete="one-time-code"
                    inputMode="numeric"
                    pattern="[0-9 ]{6,7}"
                    maxLength={7}
                    required
                    className="max-w-40"
                  />
                </Field>
                {error && (
                  <p role="alert" className="text-body text-destructive-foreground">
                    {error}
                  </p>
                )}
                <div className="flex gap-2">
                  <Button type="submit" loading={enable.isPending}>
                    {t("tfa.confirm")}
                  </Button>
                  <Button type="button" variant="ghost" onClick={() => setEnrol(null)}>
                    {t("tfa.cancel")}
                  </Button>
                </div>
              </div>
            </div>
          </form>
        ) : (
          status && (
            <div className="flex flex-wrap gap-2">
              {status.enabled ? (
                <>
                  <ConfirmButton
                    label={t("tfa.regenerate")}
                    title={t("tfa.regenerate_title")}
                    description={t("tfa.regenerate_body")}
                    confirmLabel={t("tfa.regenerate")}
                    variant="outline"
                    pending={regenerate.isPending}
                    onConfirm={() => regenerate.mutate()}
                  />
                  <Button
                    size="sm"
                    variant="destructive-outline"
                    onClick={() => setTurningOff(true)}
                  >
                    {t("tfa.turn_off")}
                  </Button>
                </>
              ) : (
                <Button size="sm" loading={setup.isPending} onClick={() => setup.mutate()}>
                  {t("tfa.turn_on")}
                </Button>
              )}
            </div>
          )
        )}
      </div>
      {turningOff && (
        <TurnOffDialog
          required={required}
          onClose={() => setTurningOff(false)}
          onDone={() => {
            setTurningOff(false);
            setCodes(null);
            toast.success(t("tfa.disabled"));
            void refresh();
          }}
        />
      )}
    </Section>
  );
}

function TurnOffDialog({
  required,
  onClose,
  onDone,
}: {
  required: string[];
  onClose: () => void;
  onDone: () => void;
}) {
  const api = useApi();
  const [recovery, setRecovery] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const off = useMutation({
    mutationFn: (value: string) =>
      api.request("POST", "/me/2fa/disable", recovery ? { recovery_code: value } : { code: value }),
    onSuccess: onDone,
    onError: (e) =>
      setError(
        e instanceof ApiError && e.code === "invalid_totp"
          ? t("login.invalid_totp")
          : errorMessage(e),
      ),
  });
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            const v = String(new FormData(e.currentTarget).get("code")).trim();
            off.mutate(recovery ? v : v.replace(/\s/g, ""));
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("tfa.off_title")}</DialogTitle>
            <DialogDescription>{t("tfa.off_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            {required.length > 0 && (
              <p className="text-body text-warning-foreground">
                {t("tfa.off_required", { orgs: required.join(", ") })}
              </p>
            )}
            <Field>
              <FieldLabel>{recovery ? t("login.recovery") : t("login.code")}</FieldLabel>
              <Input
                key={String(recovery)}
                name="code"
                autoComplete="one-time-code"
                inputMode={recovery ? "text" : "numeric"}
                required
                autoFocus
              />
              <FieldDescription>
                <button
                  type="button"
                  className="underline underline-offset-4"
                  onClick={() => setRecovery(!recovery)}
                >
                  {recovery ? t("login.use_code") : t("login.use_recovery")}
                </button>
              </FieldDescription>
            </Field>
            {error && (
              <p role="alert" className="text-body text-destructive-foreground">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="ghost" />}>{t("tfa.cancel")}</DialogClose>
            <Button type="submit" variant="destructive" loading={off.isPending}>
              {t("tfa.turn_off")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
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
          rowActions={(s) => [
            !s.current && {
              id: "revoke",
              label: t("security.revoke"),
              icon: <LogOut aria-hidden />,
              onSelect: () => revoke.mutate(s.id),
            },
          ]}
          controls={false}
        />
      )}
    </Section>
  );
}
