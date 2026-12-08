// Channel connection forms (08 `/messaging/channels`, 05 §11.4): the connect dialog and the edit sheet. Both build
// their fields from the provider's `config_schema` (`channels.providers`), so built-in and script providers
// (`script:<slug>`, R-28) get the same generated form; write-only fields go in `secrets`, `ket-secret` fields of a
// script provider pick a project secret, and a webhook connection picks one of the env's endpoints.
import { CircleCheck, CircleX } from "lucide-react";
import { useState } from "react";
import { SecretPicker } from "@/components/crashes/alert-rule-editor";
import { F, providerIcon, useScope } from "@/components/marketing/shared";
import { type FieldSpec, SettingsForm, useSave } from "@/components/settings/kit";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { Dialog, DialogHeader, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Picker, type PickerOption } from "@/components/ui/picker";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { useOpQuery } from "@/lib/api";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
import {
  type Connection,
  type Provider,
  providerFields,
  secretRefFields,
  sentence,
  splitSecrets,
} from "@/lib/marketing";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

const fieldLabel = (name: string) =>
  (t(`mk.f_${name}` as MessageKey) as string | undefined) ?? sentence(name.replaceAll("_", " "));

const CHANNEL_ORDER = ["email", "webhook", "slack", "discord"];

/** Every option of the provider picker, grouped by channel (script email providers with the built-in ones). */
export function providerOptions(providers: Provider[]): PickerOption[] {
  return [...providers]
    .sort(
      (a, b) =>
        CHANNEL_ORDER.indexOf(a.channel) - CHANNEL_ORDER.indexOf(b.channel) ||
        Number(a.source === "script") - Number(b.source === "script") ||
        a.label.localeCompare(b.label),
    )
    .map((p) => ({
      value: p.provider,
      label: p.label,
      group: (t(`mk.channel_${p.channel}` as MessageKey) as string | undefined) ?? p.channel,
      hint: p.source === "script" ? p.script : undefined,
      icon: providerIcon(p.provider),
    }));
}

/** The env's webhook endpoints, for a webhook connection's `endpoint_id`. */
function EndpointPicker({
  value,
  onChange,
}: {
  value: string | null;
  onChange: (v: string | null) => void;
}) {
  const { org, env } = useScope();
  const q = useOpQuery<{ endpoints: { id: string; url: string; description?: string | null }[] }>(
    "webhooks.list",
    { org_id: org.id, env_id: env.id, limit: 200 },
  );
  const options: PickerOption[] = (q.data?.endpoints ?? []).map((e) => ({
    value: e.id,
    label: e.description || e.url,
    hint: e.description ? e.url : undefined,
  }));
  if (value && !options.some((o) => o.value === value)) options.push({ value, label: value });
  return (
    <Picker
      label={fieldLabel("endpoint_id")}
      className="w-full"
      placeholder={t("mk.pick_endpoint")}
      empty={t("mk.no_endpoints")}
      options={options}
      value={value}
      onChange={onChange}
    />
  );
}

// the server's descriptions of these only restate the label ("From address": "sender address")
const PLAIN_FIELDS = new Set([
  "from",
  "from_name",
  "reply_to",
  "username",
  "password",
  "api_key",
  "token",
]);

/** The fields of a provider's form: name first, then the schema's; the special pickers are left to `PickerFields`. */
function formFields(p: Provider, stored?: Connection): FieldSpec[] {
  const fields = providerFields(p.config_schema, fieldLabel)
    .filter((f) => !(p.provider === "webhook" && f.name === "endpoint_id"))
    .map((f) => (PLAIN_FIELDS.has(f.name) ? { ...f, help: undefined } : f))
    .map((f) =>
      f.kind === "secret" && stored?.secrets_set.includes(f.name)
        ? { ...f, required: false, placeholder: t("mk.secret_stored") }
        : // a new connection has nothing stored to keep
          f.kind === "secret" && !stored
          ? { ...f, placeholder: "" }
          : f,
    );
  return [{ name: "name", label: t("mk.name"), kind: "text", required: true }, ...fields];
}

/** Pickers outside the field spec: a webhook endpoint, a script provider's project secrets. */
function PickerFields({
  p,
  extra,
  setExtra,
  stored,
}: {
  p: Provider;
  extra: Record<string, unknown>;
  setExtra: (e: Record<string, unknown>) => void;
  stored?: Record<string, unknown>;
}) {
  const val = (k: string) => (k in extra ? extra[k] : stored?.[k]) as string | null;
  return (
    <>
      {p.provider === "webhook" && (
        <F label={fieldLabel("endpoint_id")} wide>
          <EndpointPicker
            value={val("endpoint_id")}
            onChange={(v) => setExtra({ ...extra, endpoint_id: v })}
          />
        </F>
      )}
      {secretRefFields(p.config_schema).map((f) => (
        <F
          key={f.name}
          label={f.prop.title ?? fieldLabel(f.name)}
          wide
          hint={f.prop.description ? sentence(f.prop.description) : undefined}
        >
          <SecretPicker
            label={f.prop.title ?? fieldLabel(f.name)}
            value={val(f.name)}
            optional={!f.required}
            onChange={(v) => setExtra({ ...extra, [f.name]: v })}
          />
        </F>
      ))}
    </>
  );
}

export function ConnectChannelDialog({
  providers,
  onClose,
}: {
  providers: Provider[];
  onClose: () => void;
}) {
  const { env } = useScope();
  const [provider, setProvider] = useState<string | null>(providers[0]?.provider ?? null);
  const [extra, setExtra] = useState<Record<string, unknown>>({});
  const p = providers.find((x) => x.provider === provider);
  const connect = useSave<Connection>("channels.connect", onClose, t("mk.channel_connected"));
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <DialogHeader>
          <DialogTitle>{t("mk.connect_channel")}</DialogTitle>
        </DialogHeader>
        {p && (
          <SettingsForm
            key={p.provider}
            dialog
            fields={formFields(p)}
            value={{ name: p.label }}
            extra={extra}
            pending={connect.isPending}
            saveLabel={t("mk.connect")}
            onSave={(changes) => {
              // the project-secret pickers sit outside the field spec, so their required check is here
              const missing = secretRefFields(p.config_schema).find(
                (f) => f.required && !extra[f.name],
              );
              if (missing) {
                toast.error(
                  t("mk.pick_secret", { name: missing.prop.title ?? fieldLabel(missing.name) }),
                );
                return;
              }
              const { name, ...rest } = { name: p.label, ...changes } as Record<string, unknown>;
              const { config, secrets } = splitSecrets(p.config_schema, rest);
              connect.mutate({
                env_id: env.id,
                provider: p.provider,
                name,
                config,
                ...(Object.keys(secrets).length ? { secrets } : {}),
              });
            }}
          >
            <F label={t("mk.provider")} wide>
              <Picker
                label={t("mk.provider")}
                className="w-full"
                options={providerOptions(providers)}
                value={provider}
                onChange={(v) => {
                  setProvider(v);
                  setExtra({});
                }}
              />
            </F>
            <PickerFields p={p} extra={extra} setExtra={setExtra} />
          </SettingsForm>
        )}
      </DialogPopup>
    </Dialog>
  );
}

/** The drawer of one connection: its settings, where the provider posts callbacks, and a test send. */
export function ConnectionSheet({
  connection: c,
  providers,
  onClose,
}: {
  connection: Connection;
  providers: Provider[];
  onClose: () => void;
}) {
  const { env, project } = useScope();
  const admin = can(project, "messaging:admin");
  const p = providers.find((x) => x.provider === c.provider);
  const [extra, setExtra] = useState<Record<string, unknown>>({});
  const update = useSave<Connection>("channels.update", () => setExtra({}));
  const value = { name: c.name, ...c.config };
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="md">
        <SheetHeader>
          <SheetTitle className="flex min-w-0 items-center gap-2">
            <span className="inline-flex text-muted-foreground [&_svg]:size-4">
              {providerIcon(c.provider)}
            </span>
            <span className="truncate">{c.name}</span>
          </SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-6">
          {p ? (
            <SettingsForm
              key={c.updated_at}
              layout="plain"
              disabled={!admin}
              fields={formFields(p, c)}
              value={value}
              extra={extra}
              pending={update.isPending}
              onSave={(changes) => {
                const { name, ...rest } = changes;
                const { config, secrets } = splitSecrets(p.config_schema, rest);
                update.mutate({
                  env_id: env.id,
                  id: c.id,
                  ...(name !== undefined ? { name } : {}),
                  ...(Object.keys(config).length ? { config } : {}),
                  ...(Object.keys(secrets).length ? { secrets } : {}),
                });
              }}
            >
              <PickerFields p={p} extra={extra} setExtra={setExtra} stored={c.config} />
            </SettingsForm>
          ) : (
            <p className="text-body text-muted-foreground">{t("mk.provider_gone")}</p>
          )}
          {c.callback_path && (
            <F label={t("mk.callback_url")} hint={t("mk.callback_hint")}>
              <CopyValue
                value={`${location.origin}${c.callback_path}`}
                textClassName="font-mono text-mono"
              >
                {`${location.origin}${c.callback_path}`}
              </CopyValue>
            </F>
          )}
          {admin && <TestSend connection={c} />}
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

/** `channels.test`: one test message (email asks where to); the answer shows inline. */
export function TestSend({ connection: c }: { connection: Connection }) {
  const { env } = useScope();
  const [to, setTo] = useState("");
  const [result, setResult] = useState<{ ok: boolean; error: string | null } | null>(null);
  const test = useSave<{ ok: boolean; error: string | null }>("channels.test", setResult, null);
  return (
    <form
      className="flex flex-col gap-3 border-t pt-5"
      onSubmit={(e) => {
        e.preventDefault();
        setResult(null);
        test.mutate({ env_id: env.id, id: c.id, ...(c.channel === "email" ? { to } : {}) });
      }}
    >
      <div className="flex flex-wrap items-end gap-2">
        {c.channel === "email" && (
          <F label={t("mk.test_to")}>
            <Input
              type="email"
              required
              value={to}
              placeholder="you@example.com"
              className="w-64"
              onChange={(e) => setTo(e.target.value)}
            />
          </F>
        )}
        <Button type="submit" variant="outline" loading={test.isPending}>
          {t("mk.send_test")}
        </Button>
      </div>
      {result && (
        <p
          role="status"
          className={
            result.ok
              ? "flex items-start gap-1.5 text-body text-success-foreground"
              : "flex items-start gap-1.5 text-body text-destructive-foreground"
          }
        >
          {result.ok ? (
            <CircleCheck aria-hidden className="mt-0.5 size-4 shrink-0" />
          ) : (
            <CircleX aria-hidden className="mt-0.5 size-4 shrink-0" />
          )}
          <span className="min-w-0 break-words">
            {result.ok ? t("mk.test_ok") : (result.error ?? t("mk.test_failed"))}
          </span>
        </p>
      )}
      {c.verified_at && !result && (
        <p className="text-meta text-muted-foreground">
          {t("mk.verified_at", { at: formatDateTime(c.verified_at) })}
        </p>
      )}
    </form>
  );
}
