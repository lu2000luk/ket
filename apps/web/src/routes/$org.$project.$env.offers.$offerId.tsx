// One offer (08 `/offers/$offerId`, 05 §11.10): its definition and limits, grants and redemptions per source in this env
// (last 30 days), and one user's grants with grant, redeem and revoke.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Archive, Ban, Check } from "lucide-react";
import { useState } from "react";
import { fmtRatio } from "@/components/charts/format";
import { type Column, DataGrid } from "@/components/data-grid";
import { Mono } from "@/components/detail";
import { F, label, useScope } from "@/components/marketing/shared";
import { Page, PageHeader } from "@/components/page";
import {
  ConfirmDialog,
  type FieldSpec,
  Section,
  SettingsForm,
  useSave,
} from "@/components/settings/kit";
import { EmptyState, NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useOpQuery } from "@/lib/api";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import {
  formatMs,
  type Grant,
  type Offer,
  type OfferStatRow,
  offerValue,
  parseDuration,
} from "@/lib/marketing";
import { can } from "@/lib/session";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/offers/$offerId")({
  component: OfferPage,
});

// day-rounded so the query key stays stable across renders
const since = () => new Date((Math.floor(Date.now() / 86_400_000) - 30) * 86_400_000).toISOString();
const MICROS = 1_000_000;

function OfferPage() {
  const { org, project, env } = useScope();
  const { offerId: id } = Route.useParams();
  const navigate = useNavigate();
  const q = useOpQuery<Offer>("offers.get", { project_id: project.id, id });
  const [archiving, setArchiving] = useState(false);
  const archive = useSave(
    "offers.archive",
    () =>
      navigate({
        to: "/$org/$project/$env/offers",
        params: { org: org.slug, project: project.slug, env: env.slug },
      }),
    t("mk.archived"),
  );
  if (!can(project, "offers:read")) return <NoAccess />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const o = q.data;
  if (!o) return <PageSkeleton />;
  const write = can(project, "offers:write") && !o.archived;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  return (
    <Page className="gap-8">
      <PageHeader
        breadcrumb={[{ label: t("mk.offers"), href: `${base}/offers` }, { label: o.name }]}
        title={o.name}
        meta={
          <>
            <Mono>{o.key}</Mono>
            <span>{label("offer", o.kind)}</span>
            {o.archived && <StatusBadge tone="neutral" label={t("mk.archived_label")} />}
          </>
        }
        overflow={
          write
            ? [
                {
                  id: "archive",
                  label: t("mk.archive"),
                  icon: <Archive aria-hidden />,
                  destructive: true,
                  confirm: "dialog",
                  onSelect: () => setArchiving(true),
                },
              ]
            : undefined
        }
      />
      <BySource offer={o} />
      <Grants offer={o} write={write} />
      <Definition offer={o} write={write} />
      <ConfirmDialog
        open={archiving}
        onOpenChange={setArchiving}
        destructive
        title={t("mk.archive_offer", { name: o.name })}
        description={t("mk.archive_offer_body")}
        confirmLabel={t("mk.archive")}
        pending={archive.isPending}
        onConfirm={() => archive.mutate({ project_id: project.id, id: o.id })}
      />
    </Page>
  );
}

function BySource({ offer: o }: { offer: Offer }) {
  const { env } = useScope();
  const q = useOpQuery<{ rows: OfferStatRow[] }>("offers.stats", { env_id: env.id, from: since() });
  const rows = q.data?.rows.filter((r) => r.offer === o.key);
  const columns: Column<OfferStatRow>[] = [
    {
      id: "source",
      header: t("mk.source"),
      cell: (r) => label("src", r.source),
    },
    { id: "granted", header: t("mk.granted"), numeric: true, cell: (r) => formatNumber(r.granted) },
    {
      id: "redeemed",
      header: t("mk.redeemed"),
      numeric: true,
      cell: (r) => formatNumber(r.redeemed),
    },
    {
      id: "rate",
      header: t("mk.redeem_rate"),
      numeric: true,
      cell: (r) => (r.redeem_rate == null ? "—" : fmtRatio(r.redeem_rate)),
    },
  ];
  return (
    <Section title={t("mk.by_source_30d")} variant="bare">
      <DataGrid
        id="mk-offer-sources"
        label={t("mk.by_source_30d")}
        columns={columns}
        rows={rows}
        rowKey={(r) => r.source}
        loading={q.isPending}
        empty={<EmptyState title={t("mk.no_grants_yet")} />}
      />
    </Section>
  );
}

function Grants({ offer: o, write }: { offer: Offer; write: boolean }) {
  const { env } = useScope();
  const [user, setUser] = useState("");
  const u = useDebounced(user.trim(), 400);
  const who = u.startsWith("usr_") ? { user_id: u } : { app_user_id: u };
  const q = useOpQuery<{ offers: Grant[]; user_id: string | null }>(
    "offers.list_active",
    { env_id: env.id, ...who, include_redeemed: true },
    { enabled: u !== "" },
  );
  const [value, setValue] = useState("");
  const [ttl, setTtl] = useState(formatMs(o.constraints.default_ttl_ms) ?? "");
  const [revoking, setRevoking] = useState(false);
  const grant = useSave("offers.grant", () => setValue(""), t("mk.granted_toast"));
  const redeem = useSave("offers.redeem", undefined, t("mk.redeemed_toast"));
  const revoke = useSave("offers.revoke", () => setRevoking(false), t("mk.revoked"));
  const mine = (q.data?.offers ?? []).filter((g) => g.key === o.key);
  const scale = o.kind === "amount_off_micros" ? MICROS : 1;
  const parsed =
    o.kind === "custom" ? parseJson(value) : value === "" ? undefined : Number(value) * scale;
  const ttlMs = ttl.trim() ? parseDuration(ttl) : undefined;
  const columns: Column<Grant>[] = [
    { id: "value", header: t("mk.value"), cell: (g) => offerValue(o.kind, g.value) },
    {
      id: "source",
      header: t("mk.source"),
      cell: (g) => label("src", g.source),
    },
    {
      id: "granted",
      header: t("mk.granted"),
      cell: (g) => formatDateTime(new Date(g.granted_at).toISOString()),
    },
    {
      id: "expires",
      header: t("mk.expires"),
      cell: (g) => (g.expires_at ? formatDateTime(new Date(g.expires_at).toISOString()) : "—"),
    },
    {
      id: "redeemed",
      header: t("mk.redeemed"),
      cell: (g) =>
        g.redeemed_at ? (
          <span className="flex flex-col">
            <span>{formatDateTime(new Date(g.redeemed_at).toISOString())}</span>
            {g.order_id && (
              <span className="font-mono text-meta text-muted-foreground">{g.order_id}</span>
            )}
          </span>
        ) : (
          "—"
        ),
    },
  ];
  return (
    <Section title={t("mk.grants")} wide variant="flush">
      <div className="flex flex-col gap-4 p-4">
        <F label={t("mk.user")}>
          <Input
            value={user}
            className="w-72 font-mono"
            placeholder="usr_… / user-42"
            onChange={(e) => setUser(e.target.value)}
          />
        </F>
        {u && (
          <DataGrid
            id="mk-offer-grants"
            label={t("mk.grants")}
            columns={columns}
            rows={q.isError ? [] : mine}
            rowKey={(g) => String(g.granted_at)}
            rowActions={
              write
                ? (g) => [
                    !g.redeemed_at && {
                      id: "redeem",
                      label: t("mk.mark_redeemed"),
                      icon: <Check aria-hidden />,
                      onSelect: () => redeem.mutate({ env_id: env.id, key: o.key, ...who }),
                    },
                    !g.redeemed_at && {
                      id: "revoke",
                      label: t("mk.revoke"),
                      icon: <Ban aria-hidden />,
                      destructive: true,
                      confirm: "dialog",
                      onSelect: () => setRevoking(true),
                    },
                  ]
                : undefined
            }
            rowActionsLabel={(_g) => t("mk.actions_of", { name: o.key })}
            loading={q.isPending}
            empty={<EmptyState title={t("mk.no_grants_user")} />}
          />
        )}
        {u && write && (
          <form
            className="flex flex-wrap items-end gap-2"
            onSubmit={(e) => {
              e.preventDefault();
              if (parsed === undefined || ttlMs === null) return;
              grant.mutate({
                env_id: env.id,
                key: o.key,
                ...who,
                value: parsed,
                ...(ttlMs ? { ttl_ms: ttlMs } : {}),
                replace: true,
              });
            }}
          >
            <F label={label("offer_value", o.kind)}>
              <Input
                value={value}
                required
                type={o.kind === "custom" ? "text" : "number"}
                className={o.kind === "custom" ? "w-64 font-mono" : "w-32"}
                onChange={(e) => setValue(e.target.value)}
              />
            </F>
            <F label={t("mk.ttl_label")}>
              <Input
                value={ttl}
                placeholder="7d"
                className="w-24 font-mono"
                aria-invalid={ttlMs === null || undefined}
                onChange={(e) => setTtl(e.target.value)}
              />
            </F>
            <Button
              type="submit"
              variant="outline"
              loading={grant.isPending}
              disabled={parsed === undefined || ttlMs === null}
            >
              {t("mk.grant")}
            </Button>
          </form>
        )}
      </div>
      <ConfirmDialog
        open={revoking}
        onOpenChange={setRevoking}
        destructive
        title={t("mk.revoke_title", { user: u })}
        description={t("mk.revoke_body")}
        confirmLabel={t("mk.revoke")}
        pending={revoke.isPending}
        onConfirm={() => revoke.mutate({ env_id: env.id, key: o.key, ...who })}
      />
    </Section>
  );
}

function parseJson(s: string): unknown {
  if (!s.trim()) return undefined;
  try {
    return JSON.parse(s);
  } catch {
    return s;
  }
}

function Definition({ offer: o, write }: { offer: Offer; write: boolean }) {
  const { project } = useScope();
  const save = useSave<Offer>("offers.update");
  const scale = o.kind === "amount_off_micros" ? MICROS : 1;
  const c = o.constraints;
  const fields: FieldSpec[] = [
    { name: "name", label: t("mk.name"), kind: "text", required: true },
    {
      name: "description",
      label: t("mk.description"),
      kind: "textarea",
      nullable: true,
      wide: true,
    },
    {
      name: "client_visible",
      label: t("mk.client_visible"),
      kind: "bool",
      help: t("mk.client_visible_help"),
    },
    ...(o.kind === "custom"
      ? []
      : ([
          {
            name: "min",
            label: label("offer_min", o.kind),
            kind: "number",
            min: 0,
            nullable: true,
          },
          {
            name: "max",
            label: label("offer_max", o.kind),
            kind: "number",
            min: 0,
            nullable: true,
          },
        ] as FieldSpec[])),
    {
      name: "ttl",
      label: t("mk.default_ttl"),
      kind: "text",
      short: true,
      placeholder: "7d",
      help: t("mk.duration_help"),
    },
    {
      name: "max_active_per_user",
      label: t("mk.max_active_per_user"),
      kind: "number",
      min: 1,
      nullable: true,
    },
    {
      name: "eligible",
      label: t("mk.eligible"),
      kind: "text",
      wide: true,
      help: t("mk.eligible_help"),
    },
  ];
  return (
    <Section title={t("mk.definition")}>
      <SettingsForm
        key={o.updated_at}
        disabled={!write}
        fields={fields}
        pending={save.isPending}
        value={{
          name: o.name,
          description: o.description,
          client_visible: o.client_visible,
          min: c.min != null ? c.min / scale : null,
          max: c.max != null ? c.max / scale : null,
          ttl: formatMs(c.default_ttl_ms),
          max_active_per_user: c.max_active_per_user ?? null,
          eligible: c.eligible ?? null,
        }}
        onSave={(ch) => {
          const {
            name,
            description,
            client_visible,
            min,
            max,
            ttl,
            max_active_per_user,
            eligible,
          } = ch;
          const touched = [min, max, ttl, max_active_per_user, eligible].some(
            (v) => v !== undefined,
          );
          const pick = <T,>(v: unknown, old: T) => (v === undefined ? old : (v as T));
          const ttlMs =
            ttl === undefined ? c.default_ttl_ms : ttl ? parseDuration(String(ttl)) : undefined;
          const constraints = Object.fromEntries(
            Object.entries({
              min: pick(min, c.min != null ? c.min / scale : null) as number | null,
              max: pick(max, c.max != null ? c.max / scale : null) as number | null,
              default_ttl_ms: ttlMs ?? null,
              max_active_per_user: pick(max_active_per_user, c.max_active_per_user ?? null),
              eligible: pick(eligible, c.eligible ?? null),
            })
              .filter(([, v]) => v != null && v !== "")
              .map(([k, v]) => [
                k,
                (k === "min" || k === "max") && typeof v === "number" ? v * scale : v,
              ]),
          );
          save.mutate({
            project_id: project.id,
            id: o.id,
            ...(name !== undefined ? { name } : {}),
            ...(description !== undefined ? { description } : {}),
            ...(client_visible !== undefined ? { client_visible } : {}),
            ...(touched ? { constraints } : {}),
          });
        }}
      />
    </Section>
  );
}
