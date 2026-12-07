// Deliveries (08 `/messaging/deliveries`, 05 §11.3): every send decision of the env with filters by user, status,
// channel, source, template and journey or broadcast; a row opens its status history, reason and provider message
// id. The Suppressions tab lists suppressed addresses (by hash) with add and remove.
import { createFileRoute } from "@tanstack/react-router";
import { MailCheck, Plus, ShieldBan } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, Mono, SearchTabs } from "@/components/detail";
import {
  F,
  label,
  ProviderLabel,
  RowMenu,
  TemplatePicker,
  useScope,
} from "@/components/marketing/shared";
import { FactsList, Page, PageHeader } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { MenuItem } from "@/components/ui/menu";
import { Picker } from "@/components/ui/picker";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatDateTime, t } from "@/lib/i18n";
import {
  type Broadcast,
  CHANNELS,
  DELIVERY_STATUSES,
  type Delivery,
  deliveryTone,
  SOURCES,
  type Suppression,
  type Template,
} from "@/lib/marketing";
import { can } from "@/lib/session";
import { useDebounced } from "@/lib/use-debounced";

interface Search {
  tab?: "suppressions";
  user_id?: string;
  status?: string;
  channel?: string;
  source?: string;
  template_id?: string;
  journey_id?: string;
}

const str = (v: unknown) =>
  typeof v === "string" && v.length > 0 && v.length < 200 ? v : undefined;

export const Route = createFileRoute("/$org/$project/$env/messaging/deliveries")({
  head: () => ({ meta: [{ title: `${t("mk.deliveries")} · Ket` }] }),
  validateSearch: (s: Record<string, unknown>): Search => {
    const out: Search = {
      tab: s.tab === "suppressions" ? "suppressions" : undefined,
      user_id: str(s.user_id),
      status: DELIVERY_STATUSES.includes(s.status as never) ? (s.status as string) : undefined,
      channel: CHANNELS.includes(s.channel as never) ? (s.channel as string) : undefined,
      source: SOURCES.includes(s.source as never) ? (s.source as string) : undefined,
      template_id: str(s.template_id),
      journey_id: str(s.journey_id),
    };
    for (const k of Object.keys(out) as (keyof Search)[]) if (out[k] === undefined) delete out[k];
    return out;
  },
  component: DeliveriesPage,
});

function DeliveriesPage() {
  const { project } = useScope();
  const search = Route.useSearch();
  if (!can(project, "messaging:read")) return <NoAccess />;
  const { tab, ...filters } = search;
  return (
    <Page>
      <PageHeader title={t("mk.deliveries")} />
      <SearchTabs
        label={t("mk.deliveries")}
        tabs={[
          { label: t("mk.deliveries"), search: filters, active: !tab },
          {
            label: t("mk.suppressions"),
            search: { tab: "suppressions" },
            active: tab === "suppressions",
          },
        ]}
      />
      {tab === "suppressions" ? <Suppressions /> : <Deliveries filters={filters} />}
    </Page>
  );
}

function Deliveries({ filters }: { filters: Omit<Search, "tab"> }) {
  const { project, env } = useScope();
  const navigate = Route.useNavigate();
  const [user, setUser] = useState(filters.user_id ?? "");
  const debounced = useDebounced(user.trim(), 400);
  const [open, setOpen] = useState<Delivery | null>(null);
  const set = (patch: Partial<Search>) =>
    navigate({ search: (s) => ({ ...s, ...patch }), replace: true });
  const input = { ...filters, user_id: debounced || undefined };
  const q = useOpPages<{ deliveries: Delivery[]; next: string | null }>("deliveries.list", {
    env_id: env.id,
    limit: 100,
    ...Object.fromEntries(Object.entries(input).filter(([, v]) => v)),
  });
  // template ids and journey ids shown by name
  const templates = useOpQuery<{ templates: Template[] }>("templates.list", {
    project_id: project.id,
    limit: 200,
  });
  const journeys = useJourneys();
  const tplName = (id: string | null) =>
    id ? (templates.data?.templates.find((x) => x.id === id)?.name ?? id) : null;
  const jName = (id: string | null) =>
    id ? (journeys.find((j) => j.id === id)?.name ?? id) : null;
  const rows = q.data?.pages.flatMap((p) => p.deliveries);
  const filtered = Object.values(input).some(Boolean);

  const columns: Column<Delivery>[] = [
    {
      id: "status",
      header: t("mk.status"),
      cell: (d) => <StatusBadge tone={deliveryTone(d.status)} label={label("dl", d.status)} />,
    },
    { id: "user", header: t("mk.user"), cell: (d) => <Mono copy={false}>{d.user_id}</Mono> },
    { id: "channel", header: t("mk.channel"), cell: (d) => label("channel", d.channel) },
    {
      id: "what",
      header: t("mk.template"),
      cell: (d) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate">{tplName(d.template_id) ?? "—"}</span>
          {d.journey_id && (
            <span className="truncate text-meta text-muted-foreground">{jName(d.journey_id)}</span>
          )}
        </span>
      ),
    },
    { id: "source", header: t("mk.source"), hideable: true, cell: (d) => label("src", d.source) },
    {
      id: "reason",
      header: t("mk.reason"),
      hideable: true,
      cell: (d) =>
        d.reason ? (
          <span className="block max-w-56 truncate font-mono text-meta">{d.reason}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "at",
      header: t("mk.when"),
      className: "whitespace-nowrap",
      cell: (d) => <Ago iso={d.created_at} />,
    },
  ];

  return (
    <>
      <DataGrid
        id="mk-deliveries"
        lines={2}
        label={t("mk.deliveries")}
        columns={columns}
        rows={rows}
        rowKey={(d) => d.id}
        loading={q.isPending}
        onOpen={setOpen}
        paging={q}
        toolbar={
          <div className="flex flex-wrap items-center gap-2">
            <Input
              aria-label={t("mk.user")}
              placeholder={t("mk.filter_user")}
              value={user}
              className="h-8 w-36 font-mono text-meta"
              onChange={(e) => {
                setUser(e.target.value);
                set({ user_id: e.target.value.trim() || undefined });
              }}
            />
            <FilterChoice
              label={t("mk.all_statuses")}
              value={filters.status}
              values={DELIVERY_STATUSES}
              prefix="dl"
              onChange={(v) => set({ status: v })}
            />
            <FilterChoice
              label={t("mk.all_channels")}
              value={filters.channel}
              values={CHANNELS}
              prefix="channel"
              onChange={(v) => set({ channel: v })}
            />
            <FilterChoice
              label={t("mk.all_sources")}
              value={filters.source}
              values={SOURCES}
              prefix="src"
              onChange={(v) => set({ source: v })}
            />
            <div className="w-36">
              <TemplatePicker
                by="id"
                optional
                size="sm"
                value={filters.template_id ?? null}
                onChange={(v) => set({ template_id: v ?? undefined })}
              />
            </div>
            <div className="w-36">
              <Picker
                label={t("mk.journey")}
                size="sm"
                className="w-full"
                placeholder={t("mk.any_journey")}
                options={[
                  { value: "", label: t("mk.any_journey") },
                  ...journeys.map((j) => ({
                    value: j.id,
                    label: j.name,
                    group: j.kind === "broadcast" ? t("mk.broadcasts") : t("mk.journeys"),
                  })),
                ]}
                value={filters.journey_id ?? null}
                onChange={(v) => set({ journey_id: v || undefined })}
              />
            </div>
          </div>
        }
        empty={
          filtered ? (
            <EmptyState title={t("mk.no_match")} />
          ) : (
            <EmptyState icon={<MailCheck aria-hidden />} title={t("mk.deliveries_empty")} />
          )
        }
      />
      {q.isError && <QueryError error={q.error} retry={() => q.refetch()} />}
      {open && (
        <DeliverySheet
          delivery={open}
          template={tplName(open.template_id)}
          journey={jName(open.journey_id)}
          onClose={() => setOpen(null)}
        />
      )}
    </>
  );
}

/** Journeys and broadcasts of the env, for the filter and for names. */
function useJourneys() {
  const { env } = useScope();
  const j = useOpQuery<{ journeys?: { id: string; name: string; kind?: string }[] }>(
    "journeys.list",
    {
      env_id: env.id,
      limit: 200,
    },
  );
  const b = useOpQuery<{ broadcasts: Broadcast[] }>("broadcasts.list", {
    env_id: env.id,
    limit: 200,
  });
  const all = [...(j.data?.journeys ?? []), ...(b.data?.broadcasts ?? [])];
  return all.filter((x, i) => all.findIndex((y) => y.id === x.id) === i);
}

function FilterChoice({
  label: l,
  value,
  values,
  prefix,
  onChange,
}: {
  label: string;
  value: string | undefined;
  values: readonly string[];
  prefix: string;
  onChange: (v: string | undefined) => void;
}) {
  return (
    <Choice
      label={l}
      size="sm"
      value={value ?? ""}
      onChange={(v) => onChange(v || undefined)}
      options={[
        { value: "", label: l },
        ...values.map((v) => ({ value: v, label: label(prefix, v) })),
      ]}
    />
  );
}

function DeliverySheet({
  delivery: d,
  template,
  journey,
  onClose,
}: {
  delivery: Delivery;
  template: string | null;
  journey: string | null;
  onClose: () => void;
}) {
  const { env } = useScope();
  // the list row can be older than the delivery: the sheet reads it fresh
  const q = useOpQuery<Delivery>(
    "deliveries.get",
    { env_id: env.id, id: d.id },
    { initialData: d },
  );
  const x = q.data ?? d;
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="md">
        <SheetHeader>
          <SheetTitle className="flex items-center gap-2">
            <StatusBadge tone={deliveryTone(x.status)} label={label("dl", x.status)} />
            <span className="truncate font-mono text-body">{x.id}</span>
          </SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-6">
          <FactsList
            facts={[
              { label: t("mk.user"), value: <Mono>{x.user_id}</Mono> },
              { label: t("mk.channel"), value: label("channel", x.channel) },
              {
                label: t("mk.provider"),
                value: x.provider ? <ProviderLabel provider={x.provider} /> : "—",
              },
              {
                label: t("mk.provider_id"),
                value: x.provider_message_id ? <Mono>{x.provider_message_id}</Mono> : "—",
              },
              { label: t("mk.category"), value: label("category", x.category) },
              { label: t("mk.topic"), value: x.topic ?? "—", mono: !!x.topic },
              {
                label: t("mk.template"),
                value: template
                  ? `${template}${x.template_version != null ? ` · v${x.template_version}` : ""}`
                  : "—",
              },
              {
                label: t("mk.journey"),
                value: journey ? `${journey}${x.node_id ? ` · ${x.node_id}` : ""}` : "—",
              },
              { label: t("mk.source"), value: label("src", x.source) },
              { label: t("mk.reason"), value: x.reason ?? "—", mono: !!x.reason },
              { label: t("mk.attempts"), value: x.attempts },
              { label: t("mk.sent_at"), value: x.sent_at ? formatDateTime(x.sent_at) : "—" },
            ]}
          />
          <section className="flex flex-col gap-2">
            <h3 className="font-semibold text-meta">{t("mk.history")}</h3>
            <ol className="flex flex-col">
              {x.history.map((h, i) => (
                <li
                  // biome-ignore lint/suspicious/noArrayIndexKey: history is append-only
                  key={i}
                  className="flex items-start gap-3 border-l py-1.5 pl-3 text-body"
                >
                  <span className="w-24 shrink-0">{label("dl", h.status)}</span>
                  <span className="min-w-0 flex-1 truncate font-mono text-meta text-muted-foreground">
                    {h.reason ?? ""}
                  </span>
                  <span className="shrink-0 text-meta text-muted-foreground tabular-nums">
                    {formatDateTime(h.at)}
                  </span>
                </li>
              ))}
            </ol>
          </section>
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

const SUPPRESSION_REASONS = [
  "hard_bounce",
  "complaint",
  "unsubscribe_all",
  "manual",
  "invalid",
] as const;

function Suppressions() {
  const { project, env } = useScope();
  const write = can(project, "messaging:write");
  const [address, setAddress] = useState("");
  const [reason, setReason] = useState("");
  const [adding, setAdding] = useState(false);
  const [removing, setRemoving] = useState<string>("");
  const looked = useDebounced(address.trim(), 400);
  const q = useOpPages<{ suppressions: Suppression[]; next: string | null }>("suppressions.list", {
    env_id: env.id,
    limit: 100,
    ...(looked ? { address: looked } : {}),
    ...(reason ? { reason } : {}),
  });
  const remove = useSave("suppressions.remove", () => setRemoving(""), t("mk.suppression_removed"));
  const rows = q.data?.pages.flatMap((p) => p.suppressions);

  const columns: Column<Suppression>[] = [
    {
      id: "hash",
      header: t("mk.address_hash"),
      cell: (s) => <Mono copy={false}>{`${s.address_hash.slice(0, 16)}…`}</Mono>,
    },
    { id: "channel", header: t("mk.channel"), cell: (s) => label("channel", s.channel) },
    { id: "reason", header: t("mk.reason"), cell: (s) => label("sup", s.reason) },
    {
      id: "at",
      header: t("mk.created"),
      className: "whitespace-nowrap",
      cell: (s) => <Ago iso={s.created_at} />,
    },
    {
      id: "menu",
      header: <span className="sr-only">{t("mk.actions")}</span>,
      className: "w-10",
      cell: () =>
        // removing needs the address itself: the row only has its hash, so it is offered for a looked-up address
        write &&
        looked && (
          <RowMenu label={t("mk.actions_of", { name: looked })}>
            <MenuItem variant="destructive" onClick={() => setRemoving(looked)}>
              {t("mk.unsuppress")}
            </MenuItem>
          </RowMenu>
        ),
    },
  ];

  return (
    <>
      <DataGrid
        id="mk-suppressions"
        label={t("mk.suppressions")}
        columns={columns}
        rows={rows}
        rowKey={(s) => `${s.channel}-${s.address_hash}`}
        loading={q.isPending}
        paging={q}
        toolbar={
          <div className="flex flex-wrap items-center gap-2">
            <Input
              type="email"
              aria-label={t("mk.find_address")}
              placeholder={t("mk.find_address")}
              value={address}
              className="h-8 w-64"
              onChange={(e) => setAddress(e.target.value)}
            />
            <FilterChoice
              label={t("mk.all_reasons")}
              value={reason || undefined}
              values={SUPPRESSION_REASONS}
              prefix="sup"
              onChange={(v) => setReason(v ?? "")}
            />
            {write && (
              <Button
                size="sm"
                variant="outline"
                className="ms-auto"
                onClick={() => setAdding(true)}
              >
                <Plus aria-hidden />
                {t("mk.suppress_address")}
              </Button>
            )}
          </div>
        }
        empty={
          looked || reason ? (
            <EmptyState title={t("mk.no_match")} />
          ) : (
            <EmptyState icon={<ShieldBan aria-hidden />} title={t("mk.suppressions_empty")} />
          )
        }
      />
      {adding && <AddSuppression onClose={() => setAdding(false)} />}
      <ConfirmDialog
        open={!!removing}
        onOpenChange={(o) => !o && setRemoving("")}
        title={t("mk.unsuppress_title", { address: removing })}
        description={t("mk.unsuppress_body")}
        confirmLabel={t("mk.unsuppress")}
        pending={remove.isPending}
        onConfirm={() => remove.mutate({ env_id: env.id, channel: "email", address: removing })}
      />
    </>
  );
}

function AddSuppression({ onClose }: { onClose: () => void }) {
  const { env } = useScope();
  const [address, setAddress] = useState("");
  const [reason, setReason] = useState("manual");
  const add = useSave("suppressions.add", onClose, t("mk.suppressed"));
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="sm">
        <form
          onSubmit={(e) => {
            e.preventDefault();
            add.mutate({ env_id: env.id, channel: "email", address: address.trim(), reason });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("mk.suppress_address")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <F label={t("mk.address")}>
              <Input
                type="email"
                required
                autoFocus
                value={address}
                onChange={(e) => setAddress(e.target.value)}
              />
            </F>
            <F label={t("mk.reason")}>
              <Choice
                label={t("mk.reason")}
                className="w-full"
                value={reason}
                onChange={setReason}
                options={["manual", "invalid", "unsubscribe_all"].map((r) => ({
                  value: r,
                  label: label("sup", r),
                }))}
              />
            </F>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={add.isPending}>
              {t("mk.suppress")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
