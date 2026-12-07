// Offers (08 `/offers`, 05 §11.10): the project's offer definitions (percent off, amount off, trial days, custom)
// with their limits, and how many were granted and redeemed in this env over the last 30 days.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Plus, TicketPercent } from "lucide-react";
import { useState } from "react";
import { fmtRatio } from "@/components/charts/format";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import {
  derivedKey,
  F,
  label,
  NameKeyFields,
  RowMenu,
  useScope,
} from "@/components/marketing/shared";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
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
import { Label } from "@/components/ui/label";
import { MenuItem, MenuSeparator } from "@/components/ui/menu";
import { Switch } from "@/components/ui/switch";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import {
  KEY_RE,
  OFFER_KINDS,
  type Offer,
  type OfferKind,
  type OfferStatRow,
  offerValue,
} from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/offers/")({
  head: () => ({ meta: [{ title: `${t("mk.offers")} · Ket` }] }),
  component: OffersPage,
});

// day-rounded so the query key stays stable across renders
const since = () => new Date((Math.floor(Date.now() / 86_400_000) - 30) * 86_400_000).toISOString();

/** An offer's limits as one line: "up to 30% · 7d · 1 per user". */
function limits(o: Offer): string {
  const c = o.constraints;
  const parts = [
    c.min != null && c.max != null
      ? `${offerValue(o.kind, c.min)}–${offerValue(o.kind, c.max)}`
      : c.max != null
        ? t("mk.up_to", { v: offerValue(o.kind, c.max) })
        : null,
    c.default_ttl_ms ? t("mk.ttl", { d: `${Math.round(c.default_ttl_ms / 86_400_000)}d` }) : null,
    c.max_active_per_user ? t("mk.per_user", { n: c.max_active_per_user }) : null,
  ].filter(Boolean);
  return parts.join(" · ") || "—";
}

function OffersPage() {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const write = can(project, "offers:write");
  const [archived, setArchived] = useState(false);
  const [creating, setCreating] = useState(false);
  const [archiving, setArchiving] = useState<Offer | null>(null);
  const q = useOpPages<{ offers: Offer[]; next: string | null }>("offers.list", {
    project_id: project.id,
    limit: 100,
    ...(archived ? { archived: true } : {}),
  });
  const stats = useOpQuery<{ rows: OfferStatRow[] }>("offers.stats", {
    env_id: env.id,
    from: since(),
  });
  const archive = useSave("offers.archive", () => setArchiving(null), t("mk.archived"));
  if (!can(project, "offers:read")) return <NoAccess />;
  const rows = q.data?.pages.flatMap((p) => p.offers);
  const totals = (key: string) =>
    (stats.data?.rows ?? [])
      .filter((r) => r.offer === key)
      .reduce((a, r) => ({ granted: a.granted + r.granted, redeemed: a.redeemed + r.redeemed }), {
        granted: 0,
        redeemed: 0,
      });
  const open = (o: Offer) =>
    navigate({
      to: "/$org/$project/$env/offers/$offerId",
      params: { org: org.slug, project: project.slug, env: env.slug, offerId: o.id },
    });

  const columns: Column<Offer>[] = [
    {
      id: "name",
      header: t("mk.name"),
      title: (o) => o.name,
      cell: (o) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{o.name}</span>
          <span className="truncate font-mono text-meta text-muted-foreground">{o.key}</span>
        </span>
      ),
    },
    { id: "kind", header: t("mk.kind"), cell: (o) => label("offer", o.kind) },
    { id: "limits", header: t("mk.limits"), hideable: true, cell: (o) => limits(o) },
    {
      id: "granted",
      header: t("mk.granted_30d"),
      numeric: true,
      cell: (o) => formatNumber(totals(o.key).granted),
    },
    {
      id: "redeemed",
      header: t("mk.redeemed"),
      numeric: true,
      cell: (o) => {
        const x = totals(o.key);
        return x.granted
          ? `${formatNumber(x.redeemed)} · ${fmtRatio(x.redeemed / x.granted)}`
          : "—";
      },
    },
    {
      id: "visible",
      header: t("mk.client_visible"),
      hideable: true,
      cell: (o) =>
        o.archived ? (
          <StatusBadge tone="neutral" label={t("mk.archived_label")} />
        ) : o.client_visible ? (
          t("mk.yes")
        ) : (
          t("mk.no")
        ),
    },
    {
      id: "updated",
      header: t("mk.updated"),
      hideable: true,
      className: "whitespace-nowrap",
      cell: (o) => <Ago iso={o.updated_at} />,
    },
    {
      id: "menu",
      header: <span className="sr-only">{t("mk.actions")}</span>,
      className: "w-10",
      cell: (o) =>
        write &&
        !o.archived && (
          <RowMenu label={t("mk.actions_of", { name: o.name })}>
            <MenuItem onClick={() => open(o)}>{t("mk.open")}</MenuItem>
            <MenuSeparator />
            <MenuItem variant="destructive" onClick={() => setArchiving(o)}>
              {t("mk.archive")}
            </MenuItem>
          </RowMenu>
        ),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("mk.offers")}
        actions={
          write && (
            <HideWhenEmpty>
              <Button onClick={() => setCreating(true)}>
                <Plus aria-hidden />
                {t("mk.new_offer")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-offers"
          lines={2}
          label={t("mk.offers")}
          columns={columns}
          rows={rows}
          rowKey={(o) => o.id}
          loading={q.isPending}
          onOpen={open}
          paging={q}
          toolbar={
            <HideWhenEmpty>
              <Label className="flex items-center gap-2 font-normal text-body text-muted-foreground">
                <Switch checked={archived} onCheckedChange={setArchived} />
                {t("mk.show_archived")}
              </Label>
            </HideWhenEmpty>
          }
          empty={
            archived ? (
              <EmptyState title={t("mk.no_match")} />
            ) : (
              <EmptyState
                firstRun
                icon={<TicketPercent aria-hidden />}
                title={t("mk.offers_empty")}
                action={
                  write && (
                    <Button onClick={() => setCreating(true)}>
                      <Plus aria-hidden />
                      {t("mk.new_offer")}
                    </Button>
                  )
                }
              />
            )
          }
        />
      )}
      {creating && <CreateOffer onClose={() => setCreating(false)} onCreated={open} />}
      <ConfirmDialog
        open={!!archiving}
        onOpenChange={(o) => !o && setArchiving(null)}
        destructive
        title={t("mk.archive_offer", { name: archiving?.name ?? "" })}
        description={t("mk.archive_offer_body")}
        confirmLabel={t("mk.archive")}
        pending={archive.isPending}
        onConfirm={() => archiving && archive.mutate({ project_id: project.id, id: archiving.id })}
      />
    </Page>
  );
}

function CreateOffer({
  onClose,
  onCreated,
}: {
  onClose: () => void;
  onCreated: (o: Offer) => void;
}) {
  const { project } = useScope();
  const [name, setName] = useState("");
  const [key, setKey] = useState("");
  const [touched, setTouched] = useState(false);
  const [kind, setKind] = useState<OfferKind>("percent_off");
  const [max, setMax] = useState("");
  const create = useSave<Offer>("offers.create", onCreated, t("mk.offer_created"));
  const k = derivedKey(name, key, touched);
  const ok = name.trim() !== "" && KEY_RE.test(k);
  const scale = kind === "amount_off_micros" ? 1_000_000 : 1;
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (!ok) return;
            create.mutate({
              project_id: project.id,
              key: k,
              name: name.trim(),
              kind,
              client_visible: true,
              ...(max && kind !== "custom" ? { constraints: { max: Number(max) * scale } } : {}),
            });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("mk.new_offer")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="grid gap-4 sm:grid-cols-2">
            <div className="flex flex-col gap-4 sm:col-span-2">
              <NameKeyFields
                name={name}
                setName={setName}
                keyValue={key}
                setKey={setKey}
                touched={touched}
                setTouched={setTouched}
              />
            </div>
            <F label={t("mk.kind")}>
              <Choice
                label={t("mk.kind")}
                className="w-full"
                value={kind}
                onChange={(v) => setKind(v as OfferKind)}
                options={OFFER_KINDS.map((x) => ({ value: x, label: label("offer", x) }))}
              />
            </F>
            {kind !== "custom" && (
              <F label={label("offer_max", kind)}>
                <Input type="number" min={0} value={max} onChange={(e) => setMax(e.target.value)} />
              </F>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ok} loading={create.isPending}>
              {t("mk.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
