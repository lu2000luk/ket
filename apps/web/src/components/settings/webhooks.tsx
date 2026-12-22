// Webhook screens (08 §2.5 `/webhooks`, `/:org/settings/webhooks`, §3.3, OD-84): outgoing endpoints of an org
// (no `envId`) or an environment, with event picker, signing secret, test send, request preview, delivery log
// and redelivery; incoming endpoints (env only) with provider presets (`scheme`), delivery log and replay.

import type { Schemas } from "@ket/api";
import { Link, useNavigate } from "@tanstack/react-router";
import { Info, Plus, RotateCcw, Webhook } from "lucide-react";
import { useEffect, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { useUrlFilter } from "@/components/filter-bar";
import { KindLabel, kindOptions } from "@/components/kind-label";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { Panel } from "@/components/page";
import { RequestTraceLink } from "@/components/requests/parts";
import { EmptyState, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge as Status } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { Field, FieldLabel } from "@/components/ui/field";
import { Picker, type PickerOption } from "@/components/ui/picker";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { type OpInput, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import {
  Ago,
  ConfirmButton,
  DangerMenu,
  Facts,
  type FieldSpec,
  JsonView,
  Loaded,
  Section,
  SettingsForm,
  SettingsPage,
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

/** The subscribable event types in the shared picker; `*` subscribes to every type. */
function EventPicker({
  types,
  value,
  onChange,
  disabled,
  bare,
}: {
  types: EventType[];
  value: string[];
  onChange: (v: string[]) => void;
  disabled?: boolean;
  /** under a section that already says "Events": the legend is for screen readers only */
  bare?: boolean;
}) {
  const options: PickerOption[] = [
    { value: "*", label: t("webhooks.all_events") },
    ...types
      .filter((x) => x.subscribable !== false)
      .map((x) => ({ value: x.type, label: x.type, hint: x.description ?? undefined })),
  ];
  return (
    <Field>
      <FieldLabel className={bare ? "sr-only" : undefined}>{t("webhooks.events")}</FieldLabel>
      <Picker
        multiple
        label={t("webhooks.events")}
        placeholder={t("webhooks.events_none")}
        options={options}
        value={value}
        disabled={disabled}
        // `*` replaces the list (it already means every type), so the saved list is never ["a", "*"]
        onChange={(next) =>
          onChange(
            next.includes("*") && !value.includes("*") ? ["*"] : next.filter((v) => v !== "*"),
          )
        }
      />
    </Field>
  );
}

function EnabledBadge({ enabled, reason }: { enabled?: boolean; reason?: string | null }) {
  return enabled ? (
    <Status status="enabled" label={t("settings.enabled")} />
  ) : reason ? (
    <Status
      status="failed"
      label={t("webhooks.auto_disabled_short")}
      title={t("webhooks.auto_disabled", { reason })}
    />
  ) : (
    <Status status="disabled" label={t("settings.disabled")} />
  );
}

/** `https://example.com/hook` → host in the body color, the rest muted (scannable URL columns). */
function UrlCell({ url }: { url: string | undefined }) {
  if (!url) return <>—</>;
  const m = /^(https?:\/\/)?([^/]+)(.*)$/.exec(url);
  return (
    <span className="truncate font-mono text-mono">
      <span className="text-muted-foreground">{m?.[1]}</span>
      {m?.[2]}
      <span className="text-muted-foreground">{m?.[3]}</span>
    </span>
  );
}

// --- outgoing --------------------------------------------------------------------------------------------------

type Endpoint = Schemas["WebhookEndpoint"];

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
  const navigate = useNavigate();
  const q = useOpPages<Schemas["WebhooksListOutput"]>("webhooks.list", { ...scope, limit: 200 });
  const types = useEventTypes(scope);
  const [open, setOpen] = useState(false);
  const [events, setEvents] = useState<string[]>([]);
  const [created, setCreated] = useState<Endpoint | null>(null);
  const create = useSave<Endpoint>("webhooks.create", (w) => {
    setOpen(false);
    setCreated(w);
  });
  const columns: Column<Endpoint>[] = [
    {
      id: "url",
      header: t("webhooks.url"),
      title: (w) => w.url,
      className: "min-w-56",
      cell: (w) => (
        <span className="flex min-w-0 flex-col">
          <Link
            className="truncate rounded-sm font-normal outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
            to={`${base}/${w.id}` as "/"}
            aria-label={w.url}
          >
            <UrlCell url={w.url} />
          </Link>
          {w.description && (
            <span className="truncate font-normal text-meta text-muted-foreground">
              {w.description}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "events",
      header: t("webhooks.events"),
      title: (w) => (w.events ?? []).join(", "),
      className: "max-w-72",
      cell: (w) =>
        (w.events ?? []).includes("*") ? (
          t("webhooks.all_events")
        ) : (
          <span className="font-mono text-mono">{(w.events ?? []).join(", ")}</span>
        ),
    },
    {
      id: "status",
      header: t("settings.status"),
      cell: (w) => <EnabledBadge enabled={w.enabled} reason={w.disabled_reason} />,
    },
    { id: "created", header: t("settings.created"), cell: (w) => <Ago at={w.created_at} /> },
  ];
  return (
    <Section
      variant="bare"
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
            <Plus aria-hidden />
            {t("webhooks.add_endpoint")}
          </Button>
        )
      }
    >
      {created?.secret && <ShownOnce label={t("webhooks.secret_once")} secret={created.secret} />}
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="webhooks-outgoing"
          label={t("webhooks.outgoing")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.endpoints ?? [])}
          paging={q}
          loading={q.isPending}
          rowKey={(w) => w.id ?? ""}
          controls={false}
          onOpen={(w) => void navigate({ href: `${base}/${w.id}` })}
          empty={
            <EmptyState
              icon={<Webhook aria-hidden />}
              title={t("webhooks.none")}
              description={t("webhooks.none_body")}
            />
          }
        />
      )}
      <Sheet open={open} onOpenChange={setOpen}>
        <SheetPopup className="[--sheet-w:36rem]">
          <SheetHeader>
            <SheetTitle>{t("webhooks.add_endpoint")}</SheetTitle>
            <SheetDescription>{t("webhooks.add_body")}</SheetDescription>
          </SheetHeader>
          <SheetBody className="flex flex-col gap-6">
            <SettingsForm
              layout="plain"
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
                {
                  name: "description",
                  label: t("settings.description"),
                  kind: "text",
                  optional: true,
                },
                {
                  name: "secret",
                  label: t("webhooks.secret"),
                  kind: "secret",
                  help: t("webhooks.secret_help"),
                },
              ]}
              onSave={(c) => create.mutate({ ...scope, events, ...c })}
            >
              <EventPicker types={types} value={events} onChange={setEvents} />
            </SettingsForm>
          </SheetBody>
        </SheetPopup>
      </Sheet>
    </Section>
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
  const q = useOpQuery<Endpoint>("webhooks.get", input);
  const types = useEventTypes(scope);
  const update = useSave("webhooks.update");
  const test = useSave<Schemas["WebhookDelivery"]>("webhooks.test", undefined, t("settings.sent"));
  const remove = useSave("webhooks.delete", () => void navigate({ href: back }));
  if (q.isPending) return <PageSkeleton />;
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const w = q.data;
  const health = (w.health ?? {}) as {
    last_24h?: { succeeded?: number; failed?: number; pending?: number };
    success_rate?: number | null;
    last_success_at?: string | null;
    failing_since?: string | null;
  };
  return (
    <SettingsPage
      title={<span className="break-all font-mono">{w.url}</span>}
      description={w.description ?? undefined}
      breadcrumb={[{ label: t("nav.webhooks"), href: back }, { label: t("webhooks.endpoint") }]}
      agentChange={envId ? { type: "webhooks", id } : undefined}
      meta={
        <>
          <EnabledBadge enabled={w.enabled} reason={w.disabled_reason} />
          <span>{t("settings.created_ago", { ago: when(w.created_at) })}</span>
          {w.id && <CopyValue value={w.id} textClassName="font-mono" />}
        </>
      }
      actions={
        canWrite && (
          <>
            <ConfirmButton
              size="default"
              variant="outline"
              label={t("webhooks.send_test")}
              title={t("webhooks.send_test")}
              description={t("webhooks.send_test_body", { url: w.url ?? "" })}
              pending={test.isPending}
              onConfirm={() => test.mutate(input)}
            />
            <DangerMenu
              label={t("settings.delete")}
              title={t("webhooks.delete_title")}
              description={t("webhooks.delete_body", { url: w.url ?? "" })}
              pending={remove.isPending}
              onConfirm={() => remove.mutate(input)}
            />
          </>
        )
      }
    >
      {test.data && (
        <Panel role="status" className="flex flex-wrap items-center gap-2 p-3 text-body">
          {t("webhooks.test_result")} <StatusBadge status={test.data.status} />
          {test.data.response_status != null && (
            <span className="font-mono">{test.data.response_status}</span>
          )}
          {test.data.error && <span className="text-muted-foreground">{test.data.error}</span>}
        </Panel>
      )}
      {w.health && (
        <KpiStrip label={t("webhooks.health")}>
          <KpiCard
            delta={false}
            label={t("webhooks.success_rate")}
            value={health.success_rate == null ? null : health.success_rate * 100}
            format={(n) => `${n.toFixed(n < 100 ? 1 : 0)}%`}
          />
          <KpiCard
            delta={false}
            label={t("webhooks.delivered_24h")}
            value={health.last_24h?.succeeded ?? 0}
          />
          <KpiCard
            delta={false}
            label={t("webhooks.failed_24h")}
            value={health.last_24h?.failed ?? 0}
            footer={
              health.failing_since && (
                <span className="text-destructive-foreground text-meta">
                  {t("webhooks.failing_since", { at: when(health.failing_since) })}
                </span>
              )
            }
          />
        </KpiStrip>
      )}
      <Deliveries input={input} canWrite={canWrite} />
      <EndpointForm
        w={w}
        types={types}
        canWrite={canWrite}
        onSave={(c) => update.mutate({ ...input, ...c })}
        pending={update.isPending}
      />
      {canWrite && <Preview input={input} types={types} />}
    </SettingsPage>
  );
}

function EndpointForm({
  w,
  types,
  canWrite,
  onSave,
  pending,
}: {
  w: Endpoint;
  types: EventType[];
  canWrite: boolean;
  onSave: (c: OpInput) => void;
  pending: boolean;
}) {
  const [events, setEvents] = useState<string[]>(w.events ?? []);
  const fields: FieldSpec[] = [
    { name: "url", label: t("webhooks.url"), kind: "text", required: true, wide: true },
    { name: "description", label: t("settings.description"), kind: "text", optional: true },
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
    <div className="grid grid-cols-1 gap-8 xl:grid-cols-2">
      <Section title={t("settings.general")}>
        <SettingsForm
          key={JSON.stringify(w)}
          value={w}
          fields={fields}
          disabled={!canWrite}
          pending={pending}
          extra={eventsChanged ? { events } : undefined}
          hint={eventsChanged ? t("webhooks.events_unsaved") : undefined}
          onSave={onSave}
        />
      </Section>
      <Section title={t("webhooks.events")} variant="bare">
        <EventPicker bare types={types} value={events} onChange={setEvents} disabled={!canWrite} />
      </Section>
    </div>
  );
}

function Preview({ input, types }: { input: OpInput; types: EventType[] }) {
  const [type, setType] = useState<string | null>(null);
  const preview = useSave<unknown>("webhooks.preview", undefined, null);
  const items = types.map((x) => ({ value: x.type, label: x.type }));
  return (
    <Section title={t("webhooks.preview")} description={t("webhooks.preview_body")}>
      <div className="flex flex-wrap items-center gap-2">
        <Select items={items} value={type} onValueChange={(v) => setType(v ? String(v) : null)}>
          <SelectTrigger aria-label={t("webhooks.event_type")} className="w-72">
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
          title={type ? undefined : t("webhooks.pick_type")}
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
  // `?delivery=wdl_…` (a request trace's link) opens that delivery once the log has it
  const [deep] = useUrlFilter("delivery");
  // biome-ignore lint/correctness/useExhaustiveDependencies: once per id, when the rows arrive
  useEffect(() => {
    const hit = deep ? q.data?.deliveries?.find((d) => d.id === deep) : undefined;
    if (hit) setOpen(hit);
  }, [deep, !!q.data]);
  const columns: Column<Schemas["WebhookDelivery"]>[] = [
    {
      id: "type",
      header: t("webhooks.event_type"),
      cell: (x) => <span className="font-mono font-normal text-mono">{x.type}</span>,
    },
    { id: "status", header: t("settings.status"), cell: (x) => <StatusBadge status={x.status} /> },
    {
      id: "response",
      header: t("webhooks.response"),
      title: (x) => x.error ?? undefined,
      cell: (x) => (
        <span className="flex min-w-0 items-center gap-2">
          <span className="font-mono">{x.response_status ?? "—"}</span>
          {x.error && <span className="truncate text-muted-foreground">{x.error}</span>}
        </span>
      ),
    },
    {
      id: "attempts",
      header: t("webhooks.attempts"),
      numeric: true,
      cell: (x) => formatNumber(x.attempts ?? 0),
    },
    { id: "created", header: t("settings.created"), cell: (x) => <Ago at={x.created_at} /> },
    {
      id: "actions",
      header: <span className="sr-only">{t("security.actions")}</span>,
      label: t("security.actions"),
      hideable: false,
      className: "w-48",
      cell: (x) => (
        <span className="flex justify-end gap-1">
          {canWrite && (
            <Button
              size="sm"
              variant="outline"
              loading={redeliver.isPending && redeliver.variables?.delivery_id === x.id}
              aria-label={t("webhooks.redeliver_label", { id: x.id ?? "" })}
              onClick={() => redeliver.mutate({ ...input, delivery_id: x.id })}
            >
              {t("webhooks.redeliver")}
            </Button>
          )}
        </span>
      ),
    },
  ];
  return (
    <Section variant="bare" title={t("webhooks.deliveries")}>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="webhook-deliveries"
          label={t("webhooks.deliveries")}
          columns={columns}
          rows={q.data?.deliveries}
          loading={q.isPending}
          rowKey={(x) => x.id ?? ""}
          rowActions={(x) => [
            {
              id: "open",
              label: t("webhooks.details"),
              icon: <Info aria-hidden />,
              onSelect: () => setOpen(x),
            },
            canWrite && {
              id: "redeliver",
              label: t("webhooks.redeliver"),
              icon: <RotateCcw aria-hidden />,
              onSelect: () => redeliver.mutate({ ...input, delivery_id: x.id }),
            },
          ]}
          onOpen={setOpen}
          maxHeight="32rem"
          empty={<EmptyState title={t("webhooks.no_deliveries")} />}
        />
      )}
      <Sheet open={!!open} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup className="[--sheet-w:40rem]">
          <SheetHeader>
            <SheetTitle>{t("webhooks.delivery")}</SheetTitle>
            <SheetDescription>{open?.id && <CopyValue value={open.id} />}</SheetDescription>
          </SheetHeader>
          {open && (
            <SheetBody className="flex flex-col gap-6">
              <Facts
                items={[
                  [t("webhooks.event_type"), open.type, true],
                  [t("settings.status"), <StatusBadge key="s" status={open.status} />],
                  [t("webhooks.response"), open.response_status, true],
                  [t("webhooks.attempts"), open.attempts],
                  [t("settings.created"), when(open.created_at)],
                  [t("webhooks.last_attempt"), when(open.last_attempt_at)],
                  ...(open.error ? [[t("webhooks.error"), open.error] as [string, string]] : []),
                ]}
              />
              {open.request_id && (
                <div className="flex">
                  <RequestTraceLink requestId={open.request_id} />
                </div>
              )}
              {open.response_body && (
                <JsonView label={t("webhooks.response_body")} value={open.response_body} />
              )}
            </SheetBody>
          )}
        </SheetPopup>
      </Sheet>
    </Section>
  );
}

// --- incoming --------------------------------------------------------------------------------------------------

const incomingFields = (create: boolean): FieldSpec[] => [
  { name: "name", label: t("settings.name"), kind: "text", required: create },
  ...(create
    ? [
        {
          name: "scheme",
          label: t("webhooks.preset"),
          kind: "select" as const,
          help: t("webhooks.preset_help"),
          options: kindOptions("webhook_scheme"),
        },
      ]
    : [{ name: "enabled", label: t("settings.enabled"), kind: "bool" as const }]),
  { name: "description", label: t("settings.description"), kind: "text", optional: true },
  {
    name: "secret",
    label: t("webhooks.secret"),
    kind: "secret",
    help: t(create ? "webhooks.incoming_secret_help" : "webhooks.incoming_rotate_help"),
  },
  { name: "signature_header", label: t("webhooks.signature_header"), kind: "text", optional: true },
  {
    name: "timestamp_header",
    label: t("webhooks.timestamp_header"),
    kind: "text",
    optional: true,
    help: t("webhooks.timestamp_header_help"),
  },
  {
    name: "handlers",
    label: t("webhooks.handlers"),
    kind: "lines",
    help: t("webhooks.handlers_help"),
  },
  {
    name: "allowed_cidrs",
    optional: true,
    label: t("webhooks.allowed_cidrs"),
    kind: "lines",
    help: t("webhooks.allowed_cidrs_help"),
  },
];

type Incoming = Schemas["IncomingWebhook"];

export function IncomingWebhooks({
  envId,
  base,
  canWrite,
}: {
  envId: string;
  base: string;
  canWrite: boolean;
}) {
  const navigate = useNavigate();
  const q = useOpPages<Schemas["IncomingWebhooksListOutput"]>("incoming_webhooks.list", {
    env_id: envId,
    limit: 200,
  });
  const [open, setOpen] = useState(false);
  const [created, setCreated] = useState<Incoming | null>(null);
  const create = useSave<Incoming>("incoming_webhooks.create", (w) => {
    setOpen(false);
    setCreated(w);
  });
  const columns: Column<Incoming>[] = [
    {
      id: "name",
      header: t("settings.name"),
      cell: (w) => (
        <Link
          className="rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
          to={`${base}/incoming/${w.id}` as "/"}
        >
          {w.name}
        </Link>
      ),
    },
    {
      id: "scheme",
      header: t("webhooks.preset"),
      cell: (w) =>
        w.scheme ? (
          <KindLabel set="webhook_scheme" value={w.scheme} />
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "url",
      header: t("webhooks.receive_url"),
      title: (w) => w.url,
      className: "max-w-80",
      cell: (w) => <UrlCell url={w.url} />,
    },
    {
      id: "status",
      header: t("settings.status"),
      cell: (w) => <EnabledBadge enabled={w.enabled} />,
    },
  ];
  return (
    <Section
      variant="bare"
      title={t("webhooks.incoming")}
      actions={
        canWrite && (
          <Button variant="outline" onClick={() => setOpen(true)}>
            <Plus aria-hidden />
            {t("webhooks.add_incoming")}
          </Button>
        )
      }
    >
      {created && (
        <Panel className="flex flex-col gap-3 p-4">
          <p className="text-body">
            {t("webhooks.receive_at")}{" "}
            {created.url && <CopyValue value={created.url} label={t("webhooks.receive_at")} />}
          </p>
          {created.secret && (
            <ShownOnce label={t("webhooks.secret_once")} secret={created.secret} />
          )}
        </Panel>
      )}
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="webhooks-incoming"
          label={t("webhooks.incoming")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.endpoints ?? [])}
          loading={q.isPending}
          paging={q}
          rowKey={(w) => w.id ?? ""}
          controls={false}
          onOpen={(w) => void navigate({ href: `${base}/incoming/${w.id}` })}
          empty={<EmptyState title={t("webhooks.none_incoming")} />}
        />
      )}
      <Sheet open={open} onOpenChange={setOpen}>
        <SheetPopup className="[--sheet-w:36rem]">
          <SheetHeader>
            <SheetTitle>{t("webhooks.add_incoming")}</SheetTitle>
          </SheetHeader>
          <SheetBody>
            <SettingsForm
              layout="plain"
              value={{ scheme: "standard_webhooks" }}
              fields={incomingFields(true)}
              saveLabel={t("settings.create")}
              pending={create.isPending}
              onSave={(c) => create.mutate({ env_id: envId, scheme: "standard_webhooks", ...c })}
            />
          </SheetBody>
        </SheetPopup>
      </Sheet>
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

const INCOMING_STATUSES = ["received", "duplicate", "rejected"];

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
  const q = useOpQuery<Incoming>("incoming_webhooks.get", input);
  const update = useSave<Incoming>("incoming_webhooks.update");
  const remove = useSave("incoming_webhooks.delete", () => void navigate({ href: back }));
  const [status, setStatus] = useState<string>("all");
  const deliveries = useOpQuery<{ deliveries?: IncomingDelivery[] }>(
    "incoming_webhooks.deliveries",
    { ...input, limit: 100, ...(status !== "all" ? { status } : {}) },
    { staleTime: 0 },
  );
  const replay = useSave("incoming_webhooks.replay", undefined, t("settings.queued"));
  if (q.isPending) return <PageSkeleton />;
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const w = q.data;
  const columns: Column<IncomingDelivery>[] = [
    {
      id: "status",
      header: t("settings.status"),
      cell: (x) => (
        <span className="flex items-center gap-1.5">
          <StatusBadge status={x.status} />
          {x.replay_of && <Status tone="neutral" label={t("webhooks.replay_badge")} />}
        </span>
      ),
    },
    {
      id: "reason",
      header: t("webhooks.reason"),
      title: (x) => x.reason ?? undefined,
      cell: (x) => x.reason ?? "—",
    },
    {
      id: "ip",
      header: t("webhooks.ip"),
      cell: (x) => <span className="font-mono">{x.ip ?? "—"}</span>,
    },
    {
      id: "bytes",
      header: t("webhooks.size"),
      numeric: true,
      unit: "B",
      cell: (x) => (x.body_bytes == null ? "—" : formatNumber(x.body_bytes)),
    },
    { id: "received", header: t("webhooks.received"), cell: (x) => <Ago at={x.received_at} /> },
    {
      id: "actions",
      header: <span className="sr-only">{t("security.actions")}</span>,
      label: t("security.actions"),
      hideable: false,
      className: "w-28 text-end",
      cell: (x) =>
        canWrite &&
        x.status === "received" && (
          <Button
            size="sm"
            variant="outline"
            loading={replay.isPending && replay.variables?.delivery_id === x.id}
            aria-label={t("webhooks.replay_label", { id: x.id })}
            onClick={() => replay.mutate({ ...input, delivery_id: x.id })}
          >
            {t("webhooks.replay")}
          </Button>
        ),
    },
  ];
  return (
    <SettingsPage
      title={w.name ?? id}
      breadcrumb={[
        { label: t("nav.webhooks"), href: back },
        { label: t("webhooks.incoming_endpoint") },
      ]}
      meta={
        <>
          <EnabledBadge enabled={w.enabled} />
          {w.scheme && <KindLabel set="webhook_scheme" value={w.scheme} />}
          {w.id && <CopyValue value={w.id} textClassName="font-mono" />}
        </>
      }
      actions={
        canWrite && (
          <DangerMenu
            label={t("settings.delete")}
            title={t("webhooks.delete_title")}
            description={t("webhooks.delete_body", { url: w.url ?? "" })}
            pending={remove.isPending}
            onConfirm={() => remove.mutate(input)}
          />
        )
      }
    >
      <Panel className="flex flex-col gap-1 p-4">
        <span className="text-meta text-muted-foreground">{t("webhooks.receive_at")}</span>
        {w.url && (
          <CopyValue
            value={w.url}
            label={t("webhooks.receive_at")}
            textClassName="font-mono text-body"
          />
        )}
        {w.previous_secret_valid_until && (
          <span className="text-meta text-muted-foreground">
            {t("webhooks.previous_secret", { at: when(w.previous_secret_valid_until) })}
          </span>
        )}
      </Panel>
      {update.data?.secret && (
        <ShownOnce label={t("webhooks.secret_once")} secret={update.data.secret} />
      )}
      <Section
        variant="bare"
        title={t("webhooks.deliveries")}
        description={t("webhooks.incoming_deliveries_body")}
      >
        {deliveries.isError && !deliveries.data ? (
          <QueryError error={deliveries.error} retry={() => deliveries.refetch()} className="" />
        ) : (
          <DataGrid
            id="incoming-deliveries"
            label={t("webhooks.deliveries")}
            columns={columns}
            rows={deliveries.data?.deliveries}
            loading={deliveries.isPending}
            rowKey={(x) => x.id}
            rowActions={(x) => [
              canWrite &&
                x.status === "received" && {
                  id: "replay",
                  label: t("webhooks.replay"),
                  icon: <RotateCcw aria-hidden />,
                  onSelect: () => replay.mutate({ ...input, delivery_id: x.id }),
                },
            ]}
            maxHeight="32rem"
            toolbar={
              <Tabs value={status} onValueChange={(v) => setStatus(String(v))}>
                <TabsList aria-label={t("settings.status")}>
                  <TabsTab value="all">{t("webhooks.all")}</TabsTab>
                  {INCOMING_STATUSES.map((s) => (
                    <TabsTab key={s} value={s}>
                      {s}
                    </TabsTab>
                  ))}
                </TabsList>
              </Tabs>
            }
            empty={<EmptyState title={t("webhooks.no_incoming_deliveries")} />}
          />
        )}
      </Section>
      <Section title={t("settings.general")}>
        <Loaded q={q}>
          {(v) => (
            <SettingsForm
              key={JSON.stringify(v)}
              value={v}
              fields={incomingFields(false)}
              disabled={!canWrite}
              pending={update.isPending}
              onSave={(c) => update.mutate({ ...input, ...c })}
            />
          )}
        </Loaded>
      </Section>
    </SettingsPage>
  );
}
