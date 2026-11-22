// Webhook screens (08 §2.5 `/webhooks`, `/:org/settings/webhooks`, §3.3, OD-84): outgoing endpoints of an org
// (no `envId`) or an environment, with event picker, signing secret, test send, request preview, delivery log
// and redelivery; incoming endpoints (env only) with provider presets (`scheme`), delivery log and replay.
import type { Schemas } from "@ket/api";
import { Link, useNavigate } from "@tanstack/react-router";
import { useState } from "react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogDescription,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Label } from "@/components/ui/label";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { type OpInput, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import {
  ConfirmButton,
  type FieldSpec,
  JsonView,
  Loaded,
  Section,
  SettingsForm,
  ShownOnce,
  StatusBadge,
  useSave,
  when,
} from "./kit";

interface EventType {
  type: string;
  subscribable?: boolean;
  description?: string;
  example?: unknown;
}

type Scope = { org_id: string; env_id?: string };
const scopeOf = (orgId: string, envId?: string): Scope =>
  envId ? { org_id: orgId, env_id: envId } : { org_id: orgId };

function useEventTypes(scope: Scope) {
  const q = useOpQuery<{ event_types?: EventType[] }>("webhooks.event_types", scope, {
    staleTime: Number.POSITIVE_INFINITY,
  });
  return q.data?.event_types ?? [];
}

/** Checkboxes over the subscribable event types; `*` subscribes to every type. */
function EventPicker({
  types,
  value,
  onChange,
  disabled,
}: {
  types: EventType[];
  value: string[];
  onChange: (v: string[]) => void;
  disabled?: boolean;
}) {
  const all = value.includes("*");
  // `*` replaces the list (it already means every type), so the saved list is never ["a", "*"]
  const toggle = (type: string, on: boolean) =>
    type === "*"
      ? onChange(on ? ["*"] : [])
      : onChange(on ? [...value.filter((v) => v !== type), type] : value.filter((v) => v !== type));
  return (
    <fieldset className="flex flex-col gap-2">
      <legend className="mb-1 font-medium text-sm">{t("webhooks.events")}</legend>
      <Label className="flex items-center gap-2">
        <Checkbox checked={all} disabled={disabled} onCheckedChange={(c) => toggle("*", !!c)} />
        {t("webhooks.all_events")}
      </Label>
      {!all &&
        types
          .filter((x) => x.subscribable !== false)
          .map((x) => (
            <Label key={x.type} className="flex items-start gap-2">
              <Checkbox
                checked={value.includes(x.type)}
                disabled={disabled}
                onCheckedChange={(c) => toggle(x.type, !!c)}
              />
              <span>
                <span className="font-mono text-xs">{x.type}</span>
                {x.description && (
                  <span className="block text-muted-foreground text-xs">{x.description}</span>
                )}
              </span>
            </Label>
          ))}
    </fieldset>
  );
}

// --- outgoing --------------------------------------------------------------------------------------------------

export function OutgoingWebhooks({
  orgId,
  envId,
  base,
  canWrite,
}: {
  orgId: string;
  envId?: string;
  base: string;
  canWrite: boolean;
}) {
  const scope = scopeOf(orgId, envId);
  const q = useOpQuery<Schemas["WebhooksListOutput"]>("webhooks.list", { ...scope, limit: 200 });
  const types = useEventTypes(scope);
  const [open, setOpen] = useState(false);
  const [events, setEvents] = useState<string[]>([]);
  const [created, setCreated] = useState<Schemas["WebhookEndpoint"] | null>(null);
  const create = useSave<Schemas["WebhookEndpoint"]>("webhooks.create", (w) => {
    setOpen(false);
    setCreated(w);
  });
  return (
    <Section
      title={t("webhooks.outgoing")}
      description={t(envId ? "webhooks.outgoing_env_body" : "webhooks.outgoing_org_body")}
      actions={
        canWrite && (
          <Button
            onClick={() => {
              setEvents([]);
              setOpen(true);
            }}
          >
            {t("webhooks.add_endpoint")}
          </Button>
        )
      }
    >
      {created?.secret && (
        <div className="mb-4">
          <ShownOnce label={t("webhooks.secret_once")} secret={created.secret} />
        </div>
      )}
      <Loaded q={q}>
        {(d) =>
          (d.endpoints ?? []).length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("webhooks.none")}</p>
          ) : (
            <Table aria-label={t("webhooks.outgoing")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("webhooks.url")}</TableHead>
                  <TableHead>{t("webhooks.events")}</TableHead>
                  <TableHead>{t("settings.status")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.endpoints ?? []).map((w) => (
                  <TableRow key={w.id}>
                    <TableCell className="max-w-96 truncate" title={w.url}>
                      <Link className="font-mono text-xs underline" to={`${base}/${w.id}` as "/"}>
                        {w.url}
                      </Link>
                      {w.description && (
                        <span className="block text-muted-foreground text-xs">{w.description}</span>
                      )}
                    </TableCell>
                    <TableCell className="text-xs">{(w.events ?? []).join(", ")}</TableCell>
                    <TableCell>
                      <EnabledBadge enabled={w.enabled} reason={w.disabled_reason} />
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )
        }
      </Loaded>
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogPopup className="max-w-2xl">
          <DialogHeader>
            <DialogTitle>{t("webhooks.add_endpoint")}</DialogTitle>
            <DialogDescription>{t("webhooks.add_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <EventPicker types={types} value={events} onChange={setEvents} />
            <SettingsForm
              value={{}}
              saveLabel={t("settings.create")}
              pending={create.isPending}
              fields={[
                {
                  name: "url",
                  label: t("webhooks.url"),
                  kind: "text",
                  required: true,
                  placeholder: "https://",
                },
                { name: "description", label: t("settings.description"), kind: "text" },
                {
                  name: "secret",
                  label: t("webhooks.secret"),
                  kind: "secret",
                  help: t("webhooks.secret_help"),
                },
              ]}
              onSave={(c) => create.mutate({ ...scope, events, ...c })}
            />
          </DialogPanel>
        </DialogPopup>
      </Dialog>
    </Section>
  );
}

function EnabledBadge({ enabled, reason }: { enabled?: boolean; reason?: string | null }) {
  return enabled ? (
    <Badge variant="success">{t("settings.enabled")}</Badge>
  ) : (
    <Badge variant="error" title={reason ?? undefined}>
      {reason ? t("webhooks.auto_disabled", { reason }) : t("settings.disabled")}
    </Badge>
  );
}

export function OutgoingWebhookDetail({
  orgId,
  envId,
  id,
  back,
  canWrite,
}: {
  orgId: string;
  envId?: string;
  id: string;
  back: string;
  canWrite: boolean;
}) {
  const scope = scopeOf(orgId, envId);
  const input = { ...scope, id };
  const navigate = useNavigate();
  const q = useOpQuery<Schemas["WebhookEndpoint"]>("webhooks.get", input);
  const types = useEventTypes(scope);
  const update = useSave("webhooks.update");
  const test = useSave<Schemas["WebhookDelivery"]>("webhooks.test", undefined, t("settings.sent"));
  const remove = useSave("webhooks.delete", () => void navigate({ href: back }));
  return (
    <Loaded q={q}>
      {(w) => (
        <>
          <Section
            title={t("settings.general")}
            actions={
              canWrite && (
                <div className="flex gap-2">
                  <ConfirmButton
                    variant="outline"
                    label={t("webhooks.send_test")}
                    title={t("webhooks.send_test")}
                    description={t("webhooks.send_test_body", { url: w.url ?? "" })}
                    pending={test.isPending}
                    onConfirm={() => test.mutate(input)}
                  />
                  <ConfirmButton
                    label={t("settings.delete")}
                    title={t("webhooks.delete_title")}
                    description={t("webhooks.delete_body", { url: w.url ?? "" })}
                    pending={remove.isPending}
                    onConfirm={() => remove.mutate(input)}
                  />
                </div>
              )
            }
          >
            <EndpointForm
              w={w}
              types={types}
              canWrite={canWrite}
              onSave={(c) => update.mutate({ ...input, ...c })}
              pending={update.isPending}
            />
            {test.data && (
              <p className="mt-4 text-sm" role="status">
                {t("webhooks.test_result")} <StatusBadge status={test.data.status} />{" "}
                {test.data.response_status ?? ""} {test.data.error ?? ""}
              </p>
            )}
          </Section>
          {canWrite && <Preview input={input} types={types} />}
          <Deliveries input={input} canWrite={canWrite} />
        </>
      )}
    </Loaded>
  );
}

function EndpointForm({
  w,
  types,
  canWrite,
  onSave,
  pending,
}: {
  w: Schemas["WebhookEndpoint"];
  types: EventType[];
  canWrite: boolean;
  onSave: (c: OpInput) => void;
  pending: boolean;
}) {
  const [events, setEvents] = useState<string[]>(w.events ?? []);
  const fields: FieldSpec[] = [
    { name: "url", label: t("webhooks.url"), kind: "text", required: true },
    { name: "description", label: t("settings.description"), kind: "text" },
    {
      name: "enabled",
      label: t("settings.enabled"),
      kind: "bool",
      help: w.disabled_reason
        ? t("webhooks.auto_disabled", { reason: w.disabled_reason })
        : undefined,
    },
  ];
  const eventsChanged =
    JSON.stringify([...events].sort()) !== JSON.stringify([...(w.events ?? [])].sort());
  return (
    <div className="flex flex-col gap-4">
      <EventPicker types={types} value={events} onChange={setEvents} disabled={!canWrite} />
      <SettingsForm
        key={JSON.stringify(w)}
        value={w}
        fields={fields}
        disabled={!canWrite}
        pending={pending}
        extra={eventsChanged ? { events } : undefined}
        onSave={onSave}
      />
      {canWrite && eventsChanged && (
        <p className="text-muted-foreground text-xs">{t("webhooks.events_unsaved")}</p>
      )}
    </div>
  );
}

function Preview({ input, types }: { input: OpInput; types: EventType[] }) {
  const [type, setType] = useState<string | null>(null);
  const preview = useSave<unknown>("webhooks.preview", undefined, null);
  const items = types.map((x) => ({ value: x.type, label: x.type }));
  return (
    <Section title={t("webhooks.preview")} description={t("webhooks.preview_body")}>
      <div className="flex items-end gap-2">
        <Select items={items} value={type} onValueChange={(v) => setType(v ? String(v) : null)}>
          <SelectTrigger aria-label={t("webhooks.event_type")} className="w-80">
            <SelectValue placeholder={t("webhooks.event_type")} />
          </SelectTrigger>
          <SelectPopup>
            {items.map((o) => (
              <SelectItem key={o.value} value={o.value}>
                {o.label}
              </SelectItem>
            ))}
          </SelectPopup>
        </Select>
        <Button
          variant="outline"
          disabled={!type}
          loading={preview.isPending}
          onClick={() => type && preview.mutate({ ...input, type })}
        >
          {t("webhooks.render")}
        </Button>
      </div>
      {preview.data !== undefined && (
        <div className="mt-4">
          <JsonView label={t("webhooks.preview")} value={preview.data} />
        </div>
      )}
    </Section>
  );
}

function Deliveries({ input, canWrite }: { input: OpInput; canWrite: boolean }) {
  const q = useOpQuery<Schemas["WebhooksDeliveriesOutput"]>(
    "webhooks.deliveries",
    { ...input, limit: 50 },
    { staleTime: 0 },
  );
  const redeliver = useSave("webhooks.redeliver", undefined, t("settings.queued"));
  const [open, setOpen] = useState<Schemas["WebhookDelivery"] | null>(null);
  return (
    <Section title={t("webhooks.deliveries")} description={t("webhooks.deliveries_body")}>
      <Loaded q={q}>
        {(d) =>
          (d.deliveries ?? []).length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("webhooks.no_deliveries")}</p>
          ) : (
            <Table aria-label={t("webhooks.deliveries")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("webhooks.event_type")}</TableHead>
                  <TableHead>{t("settings.status")}</TableHead>
                  <TableHead>{t("webhooks.response")}</TableHead>
                  <TableHead>{t("webhooks.attempts")}</TableHead>
                  <TableHead>{t("settings.created")}</TableHead>
                  <TableHead>
                    <span className="sr-only">{t("security.actions")}</span>
                  </TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.deliveries ?? []).map((x) => (
                  <TableRow key={x.id}>
                    <TableCell className="font-mono text-xs">{x.type}</TableCell>
                    <TableCell>
                      <StatusBadge status={x.status} />
                    </TableCell>
                    <TableCell className="tabular-nums">
                      {x.response_status ?? "—"}{" "}
                      {x.error && <span className="text-xs">{x.error}</span>}
                    </TableCell>
                    <TableCell className="tabular-nums">{x.attempts ?? 0}</TableCell>
                    <TableCell>{when(x.created_at)}</TableCell>
                    <TableCell>
                      <div className="flex justify-end gap-2">
                        <Button
                          size="sm"
                          variant="ghost"
                          aria-label={t("webhooks.details_label", { id: x.id ?? "" })}
                          onClick={() => setOpen(x)}
                        >
                          {t("webhooks.details")}
                        </Button>
                        {canWrite && (
                          <Button
                            size="sm"
                            variant="outline"
                            loading={
                              redeliver.isPending && redeliver.variables?.delivery_id === x.id
                            }
                            aria-label={t("webhooks.redeliver_label", { id: x.id ?? "" })}
                            onClick={() => redeliver.mutate({ ...input, delivery_id: x.id })}
                          >
                            {t("webhooks.redeliver")}
                          </Button>
                        )}
                      </div>
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )
        }
      </Loaded>
      <Dialog open={!!open} onOpenChange={(o) => !o && setOpen(null)}>
        <DialogPopup className="max-w-2xl">
          <DialogHeader>
            <DialogTitle>{t("webhooks.delivery")}</DialogTitle>
            <DialogDescription>{open?.id}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            {open && <JsonView label={t("webhooks.delivery")} value={open} />}
          </DialogPanel>
        </DialogPopup>
      </Dialog>
    </Section>
  );
}

// --- incoming --------------------------------------------------------------------------------------------------

const SCHEMES = [
  "standard_webhooks",
  "stripe",
  "github",
  "gitlab",
  "gitea",
  "slack",
  "shopify",
  "twilio",
  "jwt",
  "basic",
  "hmac",
  "none",
] as const;

const incomingFields = (create: boolean): FieldSpec[] => [
  { name: "name", label: t("settings.name"), kind: "text", required: create },
  ...(create
    ? [
        {
          name: "scheme",
          label: t("webhooks.preset"),
          kind: "select" as const,
          help: t("webhooks.preset_help"),
          options: SCHEMES.map((s) => ({ value: s, label: t(`webhooks.scheme.${s}`) })),
        },
      ]
    : [{ name: "enabled", label: t("settings.enabled"), kind: "bool" as const }]),
  { name: "description", label: t("settings.description"), kind: "text" },
  {
    name: "secret",
    label: t("webhooks.secret"),
    kind: "secret",
    help: t(create ? "webhooks.incoming_secret_help" : "webhooks.incoming_rotate_help"),
  },
  { name: "signature_header", label: t("webhooks.signature_header"), kind: "text" },
  {
    name: "handlers",
    label: t("webhooks.handlers"),
    kind: "lines",
    help: t("webhooks.handlers_help"),
  },
  {
    name: "allowed_cidrs",
    label: t("webhooks.allowed_cidrs"),
    kind: "lines",
    help: t("webhooks.allowed_cidrs_help"),
  },
];

export function IncomingWebhooks({
  envId,
  base,
  canWrite,
}: {
  envId: string;
  base: string;
  canWrite: boolean;
}) {
  const q = useOpQuery<Schemas["IncomingWebhooksListOutput"]>("incoming_webhooks.list", {
    env_id: envId,
    limit: 200,
  });
  const [open, setOpen] = useState(false);
  const [created, setCreated] = useState<Schemas["IncomingWebhook"] | null>(null);
  const create = useSave<Schemas["IncomingWebhook"]>("incoming_webhooks.create", (w) => {
    setOpen(false);
    setCreated(w);
  });
  return (
    <Section
      title={t("webhooks.incoming")}
      description={t("webhooks.incoming_body")}
      actions={
        canWrite && <Button onClick={() => setOpen(true)}>{t("webhooks.add_incoming")}</Button>
      }
    >
      {created && (
        <div className="mb-4 flex flex-col gap-2">
          <p className="text-sm">
            {t("webhooks.receive_at")} <code className="font-mono text-xs">{created.url}</code>
          </p>
          {created.secret && (
            <ShownOnce label={t("webhooks.secret_once")} secret={created.secret} />
          )}
        </div>
      )}
      <Loaded q={q}>
        {(d) =>
          (d.endpoints ?? []).length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("webhooks.none_incoming")}</p>
          ) : (
            <Table aria-label={t("webhooks.incoming")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("settings.name")}</TableHead>
                  <TableHead>{t("webhooks.preset")}</TableHead>
                  <TableHead>{t("webhooks.url")}</TableHead>
                  <TableHead>{t("settings.status")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.endpoints ?? []).map((w) => (
                  <TableRow key={w.id}>
                    <TableCell>
                      <Link className="underline" to={`${base}/incoming/${w.id}` as "/"}>
                        {w.name}
                      </Link>
                    </TableCell>
                    <TableCell>{w.scheme ? t(`webhooks.scheme.${w.scheme}`) : "—"}</TableCell>
                    <TableCell className="max-w-80 truncate font-mono text-xs" title={w.url}>
                      {w.url}
                    </TableCell>
                    <TableCell>
                      <EnabledBadge enabled={w.enabled} />
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )
        }
      </Loaded>
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogPopup className="max-w-2xl">
          <DialogHeader>
            <DialogTitle>{t("webhooks.add_incoming")}</DialogTitle>
            <DialogDescription>{t("webhooks.add_incoming_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <SettingsForm
              value={{ scheme: "standard_webhooks" }}
              fields={incomingFields(true)}
              saveLabel={t("settings.create")}
              pending={create.isPending}
              onSave={(c) => create.mutate({ env_id: envId, scheme: "standard_webhooks", ...c })}
            />
          </DialogPanel>
        </DialogPopup>
      </Dialog>
    </Section>
  );
}

interface IncomingDelivery {
  id: string;
  status: string;
  reason?: string | null;
  ip?: string | null;
  body_bytes?: number;
  job_id?: number | null;
  replay_of?: string | null;
  received_at?: string;
}

export function IncomingWebhookDetail({
  envId,
  id,
  back,
  canWrite,
}: {
  envId: string;
  id: string;
  back: string;
  canWrite: boolean;
}) {
  const input = { env_id: envId, id };
  const navigate = useNavigate();
  const q = useOpQuery<Schemas["IncomingWebhook"]>("incoming_webhooks.get", input);
  const update = useSave<Schemas["IncomingWebhook"]>("incoming_webhooks.update");
  const remove = useSave("incoming_webhooks.delete", () => void navigate({ href: back }));
  const [status, setStatus] = useState<string | null>(null);
  const deliveries = useOpQuery<{ deliveries?: IncomingDelivery[] }>(
    "incoming_webhooks.deliveries",
    { ...input, limit: 100, ...(status ? { status } : {}) },
    { staleTime: 0 },
  );
  const replay = useSave("incoming_webhooks.replay", undefined, t("settings.queued"));
  const filters = ["received", "duplicate", "rejected"];
  return (
    <Loaded q={q}>
      {(w) => (
        <>
          <Section
            title={w.name ?? id}
            description={w.scheme ? t(`webhooks.scheme.${w.scheme}`) : undefined}
            actions={
              canWrite && (
                <ConfirmButton
                  label={t("settings.delete")}
                  title={t("webhooks.delete_title")}
                  description={t("webhooks.delete_body", { url: w.url ?? "" })}
                  pending={remove.isPending}
                  onConfirm={() => remove.mutate(input)}
                />
              )
            }
          >
            <p className="mb-4 text-sm">
              {t("webhooks.receive_at")}{" "}
              <code className="break-all font-mono text-xs">{w.url}</code>
            </p>
            {w.previous_secret_valid_until && (
              <p className="mb-4 text-muted-foreground text-xs">
                {t("webhooks.previous_secret", { at: when(w.previous_secret_valid_until) })}
              </p>
            )}
            {update.data?.secret && (
              <div className="mb-4">
                <ShownOnce label={t("webhooks.secret_once")} secret={update.data.secret} />
              </div>
            )}
            <SettingsForm
              key={JSON.stringify(w)}
              value={w}
              fields={incomingFields(false)}
              disabled={!canWrite}
              pending={update.isPending}
              onSave={(c) => update.mutate({ ...input, ...c })}
            />
          </Section>
          <Section
            title={t("webhooks.deliveries")}
            description={t("webhooks.incoming_deliveries_body")}
          >
            <fieldset className="mb-4 flex flex-wrap gap-2">
              <legend className="sr-only">{t("settings.status")}</legend>
              {[null, ...filters].map((f) => (
                <Button
                  key={f ?? "all"}
                  size="sm"
                  variant={status === f ? "default" : "outline"}
                  aria-pressed={status === f}
                  onClick={() => setStatus(f)}
                >
                  {f ?? t("webhooks.all")}
                </Button>
              ))}
            </fieldset>
            <Loaded q={deliveries}>
              {(d) =>
                (d.deliveries ?? []).length === 0 ? (
                  <p className="text-muted-foreground text-sm">
                    {t("webhooks.no_incoming_deliveries")}
                  </p>
                ) : (
                  <Table aria-label={t("webhooks.deliveries")}>
                    <TableHeader>
                      <TableRow>
                        <TableHead>{t("settings.status")}</TableHead>
                        <TableHead>{t("webhooks.reason")}</TableHead>
                        <TableHead>{t("webhooks.ip")}</TableHead>
                        <TableHead>{t("webhooks.received")}</TableHead>
                        <TableHead>
                          <span className="sr-only">{t("security.actions")}</span>
                        </TableHead>
                      </TableRow>
                    </TableHeader>
                    <TableBody>
                      {(d.deliveries ?? []).map((x) => (
                        <TableRow key={x.id}>
                          <TableCell>
                            <StatusBadge status={x.status} />
                            {x.replay_of && (
                              <Badge variant="outline" className="ms-2">
                                {t("webhooks.replay_badge")}
                              </Badge>
                            )}
                          </TableCell>
                          <TableCell className="text-xs">{x.reason ?? "—"}</TableCell>
                          <TableCell className="font-mono text-xs">{x.ip ?? "—"}</TableCell>
                          <TableCell>{when(x.received_at)}</TableCell>
                          <TableCell className="text-end">
                            {canWrite && x.status === "received" && (
                              <Button
                                size="sm"
                                variant="outline"
                                loading={replay.isPending && replay.variables?.delivery_id === x.id}
                                aria-label={t("webhooks.replay_label", { id: x.id })}
                                onClick={() => replay.mutate({ ...input, delivery_id: x.id })}
                              >
                                {t("webhooks.replay")}
                              </Button>
                            )}
                          </TableCell>
                        </TableRow>
                      ))}
                    </TableBody>
                  </Table>
                )
              }
            </Loaded>
          </Section>
        </>
      )}
    </Loaded>
  );
}
