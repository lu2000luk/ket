// Integration screens (12 §2.6): `/:org/settings/integrations` (org installs) and the project's
// `/settings/integrations` (its project and environment installs plus the org's). The list grouped by category,
// the kinds catalog, settings forms rendered from each kind's JSON Schema (write-only properties are credentials),
// test, health checks, import runs, the inbound endpoint, env overrides and the per-project switch of org installs.

import type { Schemas } from "@ket/api";
import { useQueryClient } from "@tanstack/react-query";
import { Link, useNavigate } from "@tanstack/react-router";
import {
  ArrowLeft,
  Blocks,
  Cable,
  Check,
  History,
  Plus,
  RefreshCw,
  Search,
  Settings2,
  Trash2,
  X,
} from "lucide-react";
import { type ComponentProps, type ReactNode, useMemo, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { ConnectCloudflare } from "@/components/cloudflare/launcher";
import { type Column, DataGrid } from "@/components/data-grid";
import { useUrlFilter } from "@/components/filter-bar";
import { KindLabel } from "@/components/kind-label";
import { ForwardRules } from "@/components/otel/forward-rules";
import { HideWhenEmpty, Panel } from "@/components/page";
import { ConnectKet, PendingPairings } from "@/components/peering/connect";
import {
  PeerOps,
  PeerOverview,
  PeerPush,
  PeerQueries,
  type PeerScope,
  PeerSync,
  usePeer,
} from "@/components/peering/peer";
import { EmptyState, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge as Status } from "@/components/status-badge";
import { ToggleChips } from "@/components/toggle-chips";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import {
  Dialog,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { invalidateOp, type OpInput, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can, type MeEnv, type MeOrg } from "@/lib/session";
import { GitHubAppForm, GitHubAppSteps } from "./github-app";
import { GrafanaAnnotations } from "./grafana-annotations";
import { GrafanaDashboards } from "./grafana-dashboards";
import { type KindSchema, label, schemaFields, splitChanges, switchDefaults } from "./kind-schema";
import {
  Ago,
  ConfirmButton,
  DangerMenu,
  Facts,
  type FieldSpec,
  JsonView,
  Section,
  SettingsForm,
  SettingsGrid,
  SettingsPage,
  ShownOnce,
  StatusBadge,
  useSave,
} from "./kit";
import {
  FEDERATED_FIELDS,
  FederationTest,
  type Matrix,
  MatrixGrid,
  matrixSignals,
  PULL_FIELDS,
  PullForm,
  PushGuide,
  signalOptions,
} from "./obs-install";

type Kind = Schemas["IntegrationKind"];
type Install = Schemas["Integration"];
type Run = Schemas["IntegrationRun"];
type Delivery = NonNullable<NonNullable<Install["inbound"]>["deliveries"]>[number];

/** Where a screen is: the org (`/:org/settings/integrations`) or one env of a project (its settings). */
export interface Place {
  orgId: string;
  /** the org settings link (the project page links org installs there) */
  orgBase: string;
  /** what the Cloudflare dialog picks its environments from */
  org?: MeOrg;
  project?: { id: string; slug?: string; environments: MeEnv[]; permissions?: string[] };
  env?: MeEnv;
}

const CATEGORIES = [
  "notifications",
  "automation",
  "observability",
  "analytics",
  "crashes",
  "status",
  "backups",
  "forges",
  "forms",
  "esign",
  "ai",
  "testing",
];

const scopeOf = (p: Place): OpInput =>
  p.project && p.env
    ? { org_id: p.orgId, project_id: p.project.id, env_id: p.env.id }
    : { org_id: p.orgId };

/** The integrations page of a place: its env's settings, or the org's. */
const pageOf = (p: Place) =>
  p.project?.slug && p.env
    ? `/${p.orgBase.split("/")[1]}/${p.project.slug}/${p.env.slug}/settings/integrations`
    : p.orgBase;

/** The target a write of install `i` goes to: its own level (org, project or env). */
const ownTarget = (p: Place, i: Install): OpInput =>
  i.scope === "org"
    ? { org_id: p.orgId }
    : i.scope === "project"
      ? { org_id: p.orgId, project_id: p.project?.id }
      : { org_id: p.orgId, project_id: p.project?.id, env_id: i.env_id };

const categoryLabel = (c: string | undefined) => (c ? label(`integrations.category.${c}`, c) : "");
const capLabel = (c: string) => label(`integrations.cap.${c}`, c);
/** a run stat as words: a known flag reads "Sent", a count "Rows 12"; unknown keys stay `key=value` */
export const statText = (k: string, v: unknown) => {
  const name = t(`integrations.stat.${k}` as MessageKey);
  const value =
    typeof v === "number"
      ? formatNumber(v)
      : Array.isArray(v)
        ? v.map((x) => label(`fwd.signal.${x}`, String(x))).join(", ")
        : String(v);
  if (name === undefined) return `${k}=${value}`;
  return v === true ? name : `${name} ${value}`;
};
const runLabel = (k: string | undefined) => (k ? label(`integrations.run.${k}`, k) : "—");

const NO_KINDS: Kind[] = [];

/** undefined while they load */
function useKinds(orgId: string): Kind[] | undefined {
  const q = useOpQuery<Schemas["IntegrationsKindsOutput"]>(
    "integrations.kinds",
    { org_id: orgId },
    { staleTime: Number.POSITIVE_INFINITY },
  );
  return q.isPending ? undefined : (q.data?.kinds ?? NO_KINDS);
}

/** A kind's logo (a neutral block for kinds without one) and its title. */
function KindName({ kind, kinds }: { kind: string | undefined; kinds: Kind[] }) {
  if (!kind) return <>—</>;
  const k = kinds.find((x) => x.kind === kind);
  return (
    <span className="inline-flex min-w-0 items-center gap-1.5 align-middle [&_svg]:size-4 [&_svg]:shrink-0">
      {kindIcon(kind) ?? <Blocks aria-hidden />}
      <span className="truncate">{k?.title ?? kind}</span>
    </span>
  );
}

function HealthBadge({ i }: { i: Pick<Install, "status" | "enabled" | "last_error"> }) {
  if (i.enabled === false) return <StatusBadge status="disabled" />;
  return <StatusBadge status={i.status} />;
}

// --- list -----------------------------------------------------------------------------------------------------

export function IntegrationList({
  place,
  base,
  canWrite,
  connectors,
}: {
  place: Place;
  base: string;
  canWrite: boolean;
  /** the project's connectors page: its databases are listed under "Databases" (12 §2.6) */
  connectors?: string;
}) {
  const scope = scopeOf(place);
  const navigate = useNavigate();
  const known = useKinds(place.orgId);
  const kinds = known ?? NO_KINDS;
  const q = useOpPages<Schemas["IntegrationsListOutput"]>("integrations.list", {
    ...scope,
    limit: 200,
  });
  const [open, setOpen] = useState(false);
  const [cloudflare, setCloudflare] = useState(false);
  const [secret, setSecret] = useState<string | null>(null);
  const rows = useMemo(() => {
    const all = q.data?.pages.flatMap((p) => p.integrations ?? []) ?? [];
    const cat = (i: Install) => {
      const c = kinds.find((k) => k.kind === i.kind)?.category ?? "";
      const n = CATEGORIES.indexOf(c);
      return n < 0 ? CATEGORIES.length : n;
    };
    return [...all].sort((a, b) => cat(a) - cat(b) || (a.name ?? "").localeCompare(b.name ?? ""));
  }, [q.data, kinds]);
  const byId = new Map(rows.map((r) => [r.id, r]));
  const catOf = (i: Install) => kinds.find((k) => k.kind === i.kind)?.category;
  const check = useSave<Install>("integrations.check_now", undefined, t("integrations.check_done"));
  const remove = useSave("integrations.delete");
  // a Cloudflare connection has pages of its own in an environment
  const hrefOf = (i: Install) =>
    i.kind === "cloudflare" && place.env
      ? `${base}/cloudflare?connection=${i.id}`
      : `${base}/${i.id}`;
  const columns: Column<Install>[] = [
    {
      id: "name",
      header: t("integrations.name"),
      title: (i) => i.name,
      className: "min-w-48",
      cell: (i) => (
        <Link
          className="truncate rounded-sm font-medium font-mono text-mono outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
          {...(i.kind === "cloudflare" && place.env
            ? { to: `${base}/cloudflare` as "/", search: { connection: i.id } as never }
            : { to: `${base}/${i.id}` as "/" })}
        >
          {i.name}
        </Link>
      ),
    },
    {
      id: "kind",
      header: t("integrations.kind"),
      className: "min-w-40",
      cell: (i) => <KindName kind={i.kind} kinds={kinds} />,
    },
    ...(place.project
      ? [
          {
            id: "scope",
            header: t("integrations.scope"),
            cell: (i: Install) => (
              <span className="flex min-w-0 items-center gap-2">
                {t(`integrations.scope.${i.scope ?? "org"}` as MessageKey)}
                {i.overridden_by && (
                  <Badge
                    variant="secondary"
                    title={t("integrations.overridden", {
                      scope: t(
                        `integrations.scope.${byId.get(i.overridden_by)?.scope ?? "project"}` as MessageKey,
                      ).toLowerCase(),
                    })}
                  >
                    {t("integrations.overridden_short")}
                  </Badge>
                )}
              </span>
            ),
          },
        ]
      : []),
    {
      id: "provides",
      header: t("integrations.provides"),
      hideable: true,
      // below xl the kind already implies it and Last check needs the room
      className: "max-w-72 max-xl:hidden",
      title: (i) => (i.provides ?? []).map(capLabel).join(", "),
      cell: (i) => (
        <span className="truncate text-muted-foreground">
          {(i.provides ?? []).map(capLabel).join(", ")}
        </span>
      ),
    },
    {
      id: "status",
      header: t("integrations.status"),
      cell: (i) =>
        i.env_overrides?.some((o) => o.disabled) && i.scope === "org" ? (
          <Status status="disabled" label={t("integrations.disabled_here")} />
        ) : (
          <HealthBadge i={i} />
        ),
    },
    {
      id: "checked",
      header: t("integrations.last_check"),
      cell: (i) => (i.last_check_at ? <Ago at={i.last_check_at} /> : "—"),
    },
  ];
  return (
    <SettingsPage
      title={t("integrations.title")}
      actions={
        canWrite && (
          <HideWhenEmpty>
            <Button onClick={() => setOpen(true)}>
              <Plus aria-hidden />
              {t("integrations.add")}
            </Button>
          </HideWhenEmpty>
        )
      }
    >
      {secret && <ShownOnce label={t("integrations.secret_once")} secret={secret} />}
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="integrations"
          label={t("integrations.title")}
          columns={columns}
          rows={q.isPending || !known ? undefined : rows}
          paging={q}
          // grouped by the category of its kind
          loading={q.isPending || !known}
          rowKey={(i) => i.id ?? ""}
          group={
            new Set(rows.map(catOf)).size > 1
              ? (i) => categoryLabel(catOf(i)) || t("integrations.title")
              : undefined
          }
          onOpen={(i) => void navigate({ href: hrefOf(i) })}
          rowActions={(i) => [
            i.kind === "cloudflare" &&
              !!place.env && {
                id: "settings",
                label: t("integrations.settings"),
                icon: <Settings2 aria-hidden />,
                href: `${base}/${i.id}`,
              },
            canWrite && {
              id: "check",
              label: t("integrations.check_now"),
              icon: <RefreshCw aria-hidden />,
              onSelect: () => check.mutate({ ...scope, id: i.id }),
            },
            canWrite &&
              (!place.project || i.scope !== "org") && {
                id: "delete",
                label: t("settings.delete"),
                icon: <Trash2 aria-hidden />,
                destructive: true,
                confirm: {
                  title: t("integrations.delete_title"),
                  description: t("integrations.delete_body", { name: i.name ?? "" }),
                },
                onSelect: () => remove.mutateAsync({ ...ownTarget(place, i), id: i.id }),
              },
          ]}
          empty={
            <EmptyState
              icon={<Cable aria-hidden />}
              title={t("integrations.none")}
              description={t("integrations.none_body")}
              firstRun
              action={
                canWrite && (
                  <Button onClick={() => setOpen(true)}>
                    <Plus aria-hidden />
                    {t("integrations.add")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      <PendingPairings envId={canWrite ? place.env?.id : undefined}>
        {place.project && connectors && (
          <Databases projectId={place.project.id} href={connectors} />
        )}
      </PendingPairings>
      {place.env && q.data && !rows.some((i) => i.kind === "cloudflare") && (
        <PastedCloudflare envId={place.env.id} href={`${base}/cloudflare`} />
      )}
      <AddSheet
        open={open}
        onOpenChange={setOpen}
        place={place}
        kinds={kinds}
        onCloudflare={
          place.org &&
          (() => {
            setOpen(false);
            setCloudflare(true);
          })
        }
        onCreated={(i) => {
          setOpen(false);
          if (i.inbound_secret) setSecret(i.inbound_secret);
          else void navigate({ href: `${base}/${i.id}` });
        }}
      />
      {place.org && (
        <ConnectCloudflare
          org={place.org}
          envId={place.env?.id}
          open={cloudflare}
          onOpenChange={setCloudflare}
        />
      )}
    </SettingsPage>
  );
}

/** Destinations pasted at Cloudflare have no connection, so no row above: the way to their page. */
function PastedCloudflare({ envId, href }: { envId: string; href: string }) {
  const q = useOpQuery<{ destinations?: unknown[] }>("cloudflare_destinations.list", {
    env_id: envId,
    limit: 1,
  });
  if (!q.data?.destinations?.length) return null;
  return <CloudflarePanel to={href} />;
}

function CloudflarePanel({ to, connection }: { to: string; connection?: string }) {
  return (
    <Panel className="flex flex-wrap items-center justify-between gap-3 px-4 py-3">
      <span className="flex items-center gap-2 text-body">
        {kindIcon("cloudflare")}
        {t("integrations.cloudflare_pages")}
      </span>
      <Button
        size="sm"
        variant="outline"
        render={<Link to={to as "/"} search={(connection ? { connection } : {}) as never} />}
      >
        {t("cf.open_page")}
      </Button>
    </Panel>
  );
}

/** The project's connectors (app databases and HTTP APIs), linking to their own page. */
function Databases({ projectId, href }: { projectId: string; href: string }) {
  const q = useOpPages<Schemas["ConnectorsListOutput"]>("connectors.list", {
    project_id: projectId,
    limit: 200,
  });
  const rows = q.data?.pages.flatMap((p) => p.connectors ?? []) ?? [];
  if (q.isPending) return <div aria-busy="true" className="col-span-full" />;
  if (q.isError || rows.length === 0) return null;
  const columns: Column<Schemas["Connector"]>[] = [
    {
      id: "name",
      header: t("integrations.name"),
      className: "min-w-48",
      cell: (c) => (
        <Link
          className="truncate rounded-sm font-medium font-mono text-mono outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
          to={`${href}/${c.id}` as "/"}
        >
          {c.name}
        </Link>
      ),
    },
    {
      id: "kind",
      header: t("integrations.kind"),
      cell: (c) => <KindLabel set="connector" value={c.kind} />,
    },
    {
      id: "description",
      header: t("settings.description"),
      className: "max-w-96",
      cell: (c) => <span className="truncate text-muted-foreground">{c.description ?? "—"}</span>,
    },
  ];
  return (
    <Section
      title={t("integrations.databases")}
      variant="bare"
      actions={
        <Button size="sm" variant="outline" render={<Link to={href as "/"} />}>
          {t("integrations.databases_open")}
        </Button>
      }
    >
      <DataGrid
        id="integrations-databases"
        label={t("integrations.databases")}
        columns={columns}
        rows={rows}
        rowKey={(c) => c.id ?? ""}
        controls={false}
      />
    </Section>
  );
}

// --- catalog and create ---------------------------------------------------------------------------------------

/** Kinds matching a search text and a capability, in category order. Exported for tests. */
export function filterKinds(kinds: Kind[], q: string, capability: string | null): Kind[] {
  const needle = q.trim().toLowerCase();
  return kinds
    .filter(
      (k) =>
        (!capability || (k.capabilities ?? []).includes(capability)) &&
        (!needle ||
          [k.kind, k.title, k.description, categoryLabel(k.category)].some((s) =>
            s?.toLowerCase().includes(needle),
          )),
    )
    .sort(
      (a, b) =>
        CATEGORIES.indexOf(a.category ?? "") - CATEGORIES.indexOf(b.category ?? "") ||
        (a.title ?? "").localeCompare(b.title ?? ""),
    );
}

/** The add flow for the kinds with one capability, opened in place by a form that needs such an install. */
export function AddIntegration({
  capability,
  ...props
}: Omit<Parameters<typeof AddSheet>[0], "kinds"> & { capability: string }) {
  const kinds = useKinds(props.place.orgId) ?? NO_KINDS;
  return <AddSheet {...props} kinds={kinds.filter((k) => k.capabilities?.includes(capability))} />;
}

function AddSheet({
  open,
  onOpenChange,
  place,
  kinds,
  onCloudflare,
  onCreated,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  place: Place;
  kinds: Kind[];
  /** Cloudflare has a dialog of its own (destinations, Workers, Logpush) in place of the kind's form */
  onCloudflare?: () => void;
  onCreated: (i: Install) => void;
}) {
  const [kind, setKind] = useState<Kind | null>(null);
  const done = (i: Install) => {
    setKind(null);
    onCreated(i);
  };
  const create = (k: Kind) => <CreateForm kind={k} place={place} onCreated={done} />;
  return (
    <Sheet
      open={open}
      onOpenChange={(o) => {
        onOpenChange(o);
        if (!o) setKind(null);
      }}
    >
      <SheetPopup className="[--sheet-w:40rem]">
        <SheetHeader>
          <SheetTitle>
            {kind ? <KindName kind={kind.kind} kinds={kinds} /> : t("integrations.choose_kind")}
          </SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-6">
          {kind ? (
            <>
              <div className="flex flex-col items-start gap-2">
                <Button variant="ghost" size="sm" className="-ms-2.5" onClick={() => setKind(null)}>
                  <ArrowLeft aria-hidden />
                  {t("integrations.back_to_catalog")}
                </Button>
                {kind.description && (
                  <p className="text-body text-muted-foreground">{kind.description}</p>
                )}
              </div>
              {kind.matrix && <MatrixGrid matrix={kind.matrix as Matrix} />}
              {kind.kind === "ket" && place.env ? (
                <ConnectKet
                  envId={place.env.id}
                  keyForm={create(kind)}
                  // the pairing made the install: its id is all the next page needs
                  onConnected={(id) => done({ id })}
                />
              ) : (
                create(kind)
              )}
            </>
          ) : (
            <Catalog
              kinds={kinds}
              onPick={(k) =>
                k.kind === "cloudflare" && onCloudflare ? onCloudflare() : setKind(k)
              }
            />
          )}
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

function Catalog({ kinds, onPick }: { kinds: Kind[]; onPick: (k: Kind) => void }) {
  const [q, setQ] = useState("");
  const [cap, setCap] = useState<string | null>(null);
  const caps = [...new Set(kinds.flatMap((k) => k.capabilities ?? []))];
  const capItems = [
    { value: "", label: t("integrations.any_capability") },
    ...caps.map((c) => ({ value: c, label: capLabel(c) })),
  ];
  const shown = filterKinds(kinds, q, cap);
  const groups: [string, Kind[]][] = [];
  for (const k of shown) {
    const last = groups.at(-1);
    if (last && last[0] === k.category) last[1].push(k);
    else groups.push([k.category ?? "", [k]]);
  }
  return (
    <div className="flex flex-col gap-5">
      <div className="flex flex-wrap gap-2">
        <div className="relative min-w-48 flex-1">
          <Search
            aria-hidden
            className="-translate-y-1/2 pointer-events-none absolute start-2.5 top-1/2 z-10 size-4 text-muted-foreground"
          />
          <Input
            nativeInput
            aria-label={t("integrations.search")}
            placeholder={t("integrations.search")}
            className="[&_input]:ps-8"
            value={q}
            onChange={(e) => setQ(e.target.value)}
          />
        </div>
        <Select
          items={capItems}
          value={cap ?? ""}
          onValueChange={(v) => setCap(v ? String(v) : null)}
        >
          <SelectTrigger aria-label={t("integrations.capability")} className="w-48">
            <SelectValue />
          </SelectTrigger>
          <SelectPopup>
            {capItems.map((o) => (
              <SelectItem key={o.value} value={o.value}>
                {o.label}
              </SelectItem>
            ))}
          </SelectPopup>
        </Select>
      </div>
      {groups.length === 0 && (
        <EmptyState variant="no-results" title={t("integrations.no_kinds")} level={2} />
      )}
      {groups.map(([category, list]) => (
        <section key={category} className="flex flex-col gap-2">
          <h3 className="font-medium text-meta text-muted-foreground">{categoryLabel(category)}</h3>
          <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
            {list.map((k) => (
              <button
                key={k.kind}
                type="button"
                onClick={() => onPick(k)}
                aria-label={k.title ?? k.kind}
                aria-describedby={k.description ? `kind-${k.kind}-desc` : undefined}
                className="flex min-w-0 flex-col items-start gap-1 rounded-lg border bg-card p-3 text-left outline-none transition-colors hover:bg-muted focus-visible:ring-2 focus-visible:ring-ring"
              >
                <span className="font-medium text-body">
                  <KindName kind={k.kind} kinds={kinds} />
                </span>
                {k.description && (
                  <span
                    id={`kind-${k.kind}-desc`}
                    className="line-clamp-2 text-meta text-muted-foreground"
                  >
                    {k.description}
                  </span>
                )}
              </button>
            ))}
          </div>
        </section>
      ))}
    </div>
  );
}

function CreateForm({
  kind,
  place,
  onCreated,
}: {
  kind: Kind;
  place: Place;
  onCreated: (i: Install) => void;
}) {
  const schema = kind.config_schema as KindSchema | undefined;
  const create = useSave<Install>("integrations.create", onCreated);
  // GitHub: an App made in two clicks, or what one already has
  const [wizard, setWizard] = useState(kind.kind === "github");
  // an analytics import writes into one environment: this page's, or the one an org install names
  const landing = (kind.capabilities ?? []).includes("event_source");
  const here = landing ? place.env : undefined;
  const settings = schemaFields(
    landing && !here ? { ...schema, required: [...(schema?.required ?? []), "env_id"] } : schema,
  ).filter(
    (f) =>
      (!here || f.name !== "env_id") &&
      // set in the peer's Sync tab, which knows the other side's environments
      !(kind.kind === "ket" && f.name === "sync"),
  );
  const fields: FieldSpec[] = [
    {
      name: "name",
      label: t("integrations.name"),
      kind: "text",
      required: true,
      help: t("integrations.name_help"),
    },
    ...(here
      ? [
          {
            name: "where",
            label: t("integrations.lands_in"),
            kind: "text" as const,
            readOnly: true,
          },
        ]
      : []),
    ...(place.project && place.env && !here
      ? [
          {
            name: "where",
            label: t("integrations.scope_here"),
            kind: "select" as const,
            options: [
              { value: "project", label: t("integrations.scope_project") },
              { value: "env", label: t("integrations.scope_env", { env: place.env.name }) },
            ],
          },
        ]
      : []),
    ...settings,
  ];
  return (
    <>
      {kind.kind === "github" && (
        <SegmentedControl role="group" aria-label={t("gha.how")} className="self-start">
          {[true, false].map((app) => (
            <SegmentedControlItem
              key={String(app)}
              aria-pressed={wizard === app}
              data-pressed={wizard === app ? "" : undefined}
              onClick={() => setWizard(app)}
            >
              {t(app ? "gha.create" : "gha.token")}
            </SegmentedControlItem>
          ))}
        </SegmentedControl>
      )}
      {wizard ? (
        <GitHubAppForm
          page={pageOf(place)}
          scopes={
            place.project && place.env
              ? [
                  {
                    value: "project",
                    label: t("integrations.scope_project"),
                    scope: { org_id: place.orgId, project_id: place.project.id },
                  },
                  {
                    value: "env",
                    label: t("integrations.scope_env", { env: place.env.name }),
                    scope: scopeOf(place),
                  },
                ]
              : [{ value: "org", label: "", scope: { org_id: place.orgId } }]
          }
        />
      ) : (
        <SettingsForm
          layout="plain"
          value={{
            ...switchDefaults(schema),
            ...(kind.kind === "github" ? { auth: "token" } : {}),
            name: kind.kind,
            where: here?.name ?? "project",
          }}
          fields={fields}
          saveLabel={t("integrations.create")}
          pending={create.isPending}
          onSave={(c) => {
            const { where, name, ...rest } = c;
            const target =
              place.project && place.env
                ? {
                    org_id: place.orgId,
                    project_id: place.project.id,
                    ...(here || where === "env" ? { env_id: place.env.id } : {}),
                  }
                : { org_id: place.orgId };
            create.mutate({
              ...target,
              kind: kind.kind,
              name: (name as string | undefined) ?? kind.kind,
              ...splitChanges(schema, rest),
            });
          }}
        />
      )}
    </>
  );
}

// --- detail ---------------------------------------------------------------------------------------------------

export function IntegrationDetail({
  place,
  id,
  back,
  canWrite,
}: {
  place: Place;
  id: string;
  back: string;
  canWrite: boolean;
}) {
  const scope = scopeOf(place);
  const input = { ...scope, id };
  const navigate = useNavigate();
  const kinds = useKinds(place.orgId) ?? NO_KINDS;
  const q = useOpQuery<Install>("integrations.get", input);
  const qc = useQueryClient();
  const [backfilling, setBackfilling] = useState(false);
  const [tab, setTab] = useUrlFilter("tab");
  const after = () => void invalidateOp(qc, "integration_runs.list", input);
  const test = useSave<Schemas["IntegrationsTestOutput"]>("integrations.test", after, null);
  const check = useSave<Install>("integrations.check_now", after, t("integrations.check_done"));
  const sync = useSave<Run>("integrations.sync_now", after, t("integrations.sync_started"));
  const configure = useSave("integrations.update");
  const remove = useSave("integrations.delete", () => void navigate({ href: back }));
  if (q.isPending) return <PageSkeleton />;
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const i = q.data;
  const kind = kinds.find((k) => k.kind === i.kind);
  // an org install seen from a project is managed in the org settings; the project only turns it off
  const own = place.project ? i.scope !== "org" : true;
  const level = ownTarget(place, i);
  const target = { ...level, id };
  const testLabel = (i.provides ?? []).includes("notification_channel")
    ? t("integrations.send_test")
    : t("integrations.test");
  const env = place.env;
  const peer = i.kind === "ket" && env ? { env_id: env.id, integration: i.id ?? id } : null;
  const matrix = kind?.matrix as Matrix | null | undefined;
  const schema = kind?.config_schema as KindSchema | undefined;
  const pulls = matrixSignals(matrix, "pull");
  const backfills = matrixSignals(matrix, "backfill");
  const federated = matrixSignals(matrix, "federated");
  const canPreview = can(
    place.project && { permissions: place.project.permissions ?? [] },
    "analytics:read",
  );
  const mayConfigure = canWrite && own;
  const history = (kinds: string[]) => <Runs input={input} kinds={kinds} canWrite={canWrite} />;
  const backfillButton = canWrite && (
    <Button size="sm" variant="outline" onClick={() => setBackfilling(true)}>
      <History aria-hidden />
      {t("integrations.backfill")}
    </Button>
  );
  const tabs: { value: string; label: string; body: ReactNode }[] = [
    ...(peer && place.org
      ? [
          { value: "ops", label: t("kp.ops"), body: <PeerOps scope={peer} /> },
          {
            value: "sync",
            label: t("kp.tab_sync"),
            body: (
              <>
                <PeerSync
                  key={JSON.stringify(i.config?.sync ?? null)}
                  scope={peer}
                  org={place.org}
                  config={i.config ?? {}}
                  target={target}
                  canWrite={mayConfigure}
                  backfill={backfillButton}
                />
                {history(["sync", "backfill"])}
              </>
            ),
          },
        ]
      : []),
    ...(pulls.length > 0
      ? [
          {
            value: "pull",
            label: t("obsi.tab.pull"),
            body: (
              <>
                <Section variant="flush" wide>
                  <PullTab
                    input={input}
                    key={JSON.stringify([i.updated_at, i.config])}
                    schema={schema}
                    config={i.config ?? {}}
                    canWrite={mayConfigure}
                    pending={configure.isPending}
                    error={configure.error}
                    onSave={(config) => configure.mutate({ ...target, config })}
                  />
                </Section>
                {history(["sync"])}
              </>
            ),
          },
        ]
      : []),
    ...(federated.length > 0
      ? [
          {
            value: "federation",
            label: t("obsi.tab.federation"),
            body: (
              <>
                <Section title={t("obsi.live")} wide>
                  <ToggleChips
                    label={t("fwd.signals")}
                    options={signalOptions(federated)}
                    value={(i.config?.federated_signals as string[] | undefined) ?? federated}
                    disabled={!mayConfigure || configure.isPending}
                    onChange={(federated_signals) =>
                      configure.mutate({ ...target, config: { federated_signals } })
                    }
                  />
                </Section>
                {env && canPreview && (
                  <FederationTest
                    envId={env.id}
                    source={i.name ?? id}
                    signals={(i.config?.federated_signals as string[] | undefined) ?? federated}
                  />
                )}
              </>
            ),
          },
        ]
      : []),
    ...(backfills.length > 0
      ? [
          {
            value: "backfill",
            label: t("integrations.backfill"),
            body: (
              <Runs
                input={input}
                kinds={["backfill"]}
                canWrite={canWrite}
                actions={backfillButton}
              />
            ),
          },
        ]
      : []),
    ...(env && (i.provides ?? []).includes("telemetry_sink")
      ? [
          {
            value: "forwarding",
            label: peer ? t("kp.push") : t("obsi.tab.forwarding"),
            body: peer ? (
              <PeerPush scope={peer} canWrite={canWrite} canPreview={canPreview} />
            ) : (
              <ForwardRules
                envId={env.id}
                destination={i.id ?? id}
                canWrite={canWrite}
                canPreview={canPreview}
              />
            ),
          },
        ]
      : []),
    ...(peer
      ? [
          {
            value: "queries",
            label: t("kp.tab_queries"),
            body: (
              <PeerQueries
                scope={peer}
                insightsHref={back.replace(/settings\/integrations$/, "insights/new")}
              />
            ),
          },
        ]
      : []),
  ];
  const current = tabs.some((x) => x.value === tab) ? (tab as string) : "overview";
  // what a tab of its own holds; without that tab (the org page of a peer) the form shows it
  const elsewhere = [
    ...(pulls.length > 0 ? PULL_FIELDS : []),
    ...(federated.length > 0 ? FEDERATED_FIELDS : []),
    ...(peer && place.org ? ["sync"] : []),
  ];
  return (
    <SettingsPage
      title={<span className="break-all font-mono">{i.name}</span>}
      breadcrumb={[{ label: t("nav.integrations"), href: back }, { label: i.name ?? id }]}
      meta={
        <>
          <KindName kind={i.kind} kinds={kinds} />
          <HealthBadge i={i} />
          {place.project && (
            <span>{t(`integrations.scope.${i.scope ?? "org"}` as MessageKey)}</span>
          )}
          {i.id && <CopyValue value={i.id} textClassName="font-mono" />}
        </>
      }
      actions={
        canWrite && (
          <>
            {kind?.testable !== false && (
              <Button
                variant="outline"
                loading={test.isPending}
                onClick={() => test.mutate({ ...scope, id })}
              >
                {testLabel}
              </Button>
            )}
            <Button variant="outline" loading={check.isPending} onClick={() => check.mutate(input)}>
              {t("integrations.check_now")}
            </Button>
            {kind?.syncs && (
              <Button variant="outline" loading={sync.isPending} onClick={() => sync.mutate(input)}>
                {t("integrations.sync_now")}
              </Button>
            )}
            {kind?.syncs && kind.category === "analytics" && (
              <Button variant="outline" onClick={() => setBackfilling(true)}>
                {t("integrations.backfill")}
              </Button>
            )}
            {own && (
              <DangerMenu
                label={t("settings.delete")}
                title={t("integrations.delete_title")}
                description={t("integrations.delete_body", { name: i.name ?? "" })}
                pending={remove.isPending}
                onConfirm={() => remove.mutate(target)}
              />
            )}
          </>
        )
      }
    >
      {i.kind === "cloudflare" && <CloudflareLink place={place} i={i} />}
      {i.kind === "github" && (i.config?.auth ?? "app") === "app" && own && canWrite && (
        <GitHubAppSteps install={i} scope={scope} target={level} page={pageOf(place)} />
      )}
      {test.data && <TestResult r={test.data} />}
      <InstallTabs tabs={tabs} value={current} onChange={setTab}>
        {peer && <PeerOverview scope={peer} canWrite={canWrite} />}
        <Section title={t("integrations.health")}>
          <Facts
            items={[
              [
                t("integrations.last_check"),
                i.last_check_at ? <Ago key="c" at={i.last_check_at} /> : "—",
              ],
              [t("integrations.failures"), formatNumber(i.failures ?? 0)],
              ...(i.last_error
                ? [
                    [
                      t("integrations.last_error"),
                      <span key="e" className="text-destructive-foreground">
                        {i.last_error}
                      </span>,
                    ] as [ReactNode, ReactNode],
                  ]
                : []),
              [t("integrations.provides"), (i.provides ?? []).map(capLabel).join(", ") || "—"],
            ]}
          />
        </Section>
        {own ? (
          <InstallSettings
            i={i}
            kind={kind}
            target={target}
            canWrite={canWrite}
            elsewhere={elsewhere}
          />
        ) : (
          <OrgInstallHere i={i} place={place} canWrite={canWrite} />
        )}
        {own && place.env && i.scope === "project" && (
          <EnvOverride i={i} kind={kind} place={place} env={place.env} canWrite={canWrite} />
        )}
        {i.inbound && <Inbound i={i} target={target} canWrite={canWrite && own} />}
        {i.kind === "grafana" && (i.provides ?? []).includes("annotation_sink") && (
          <GrafanaAnnotations config={i.config ?? {}} input={input} />
        )}
        {place.env && i.kind === "grafana" && (i.provides ?? []).includes("dashboard_sink") && (
          <GrafanaDashboards envId={place.env.id} install={i.name ?? id} canWrite={canWrite} />
        )}
        {matrix && (
          <Section title={t("obsi.matrix")} variant="bare">
            <MatrixGrid matrix={matrix} />
          </Section>
        )}
        {env && matrixSignals(matrix, "push").length > 0 && (
          <PushGuide
            envId={env.id}
            integration={i.id ?? id}
            signals={matrixSignals(matrix, "push")}
            canMint={can(place.org, "keys:write")}
          />
        )}
        <Runs input={input} canWrite={canWrite} />
      </InstallTabs>
      <Dialog open={backfilling} onOpenChange={setBackfilling}>
        <DialogPopup size="sm">
          <BackfillForm
            input={input}
            signals={peer ? SYNCED : backfills}
            peer={peer}
            onDone={(started) => {
              setBackfilling(false);
              if (started) after();
            }}
          />
        </DialogPopup>
      </Dialog>
    </SettingsPage>
  );
}

/** The pull settings beside what the last run made of their filter. */
function PullTab({
  input,
  ...form
}: { input: OpInput } & Omit<ComponentProps<typeof PullForm>, "filteredOut">) {
  // the page the run list under the form reads too
  const runs = useOpPages<Schemas["IntegrationRunsListOutput"]>("integration_runs.list", {
    ...input,
    kind: "sync",
    limit: 50,
  });
  const last = runs.data?.pages[0]?.runs?.find((r) => r.kind === "sync" && r.status !== "running");
  return <PullForm {...form} filteredOut={last?.stats?.filtered_out as string[] | undefined} />;
}

/** the kinds of data a backfill from a Ket peer can copy */
const SYNCED = ["events", "users", "traces", "logs", "metrics"];

/** The install's tabs; an install with nothing but settings has none. */
function InstallTabs({
  tabs,
  value,
  onChange,
  children,
}: {
  tabs: { value: string; label: string; body: ReactNode }[];
  value: string;
  onChange: (v: string | undefined) => void;
  /** the Overview tab */
  children: ReactNode;
}) {
  if (tabs.length === 0) return children;
  return (
    <Tabs
      className="col-span-full gap-6"
      value={value}
      onValueChange={(v: string) => onChange(v === "overview" ? undefined : v)}
    >
      <TabsList>
        <TabsTab value="overview">{t("integrations.overview")}</TabsTab>
        {tabs.map((x) => (
          <TabsTab key={x.value} value={x.value}>
            {x.label}
          </TabsTab>
        ))}
      </TabsList>
      <TabsPanel value="overview">
        <SettingsGrid>{children}</SettingsGrid>
      </TabsPanel>
      {tabs.map((x) => (
        <TabsPanel key={x.value} value={x.value}>
          <SettingsGrid>{x.body}</SettingsGrid>
        </TabsPanel>
      ))}
    </Tabs>
  );
}

/** The Cloudflare pages of this connection: here in an environment, else in the one its metrics go to, or the first. */
function CloudflareLink({ place, i }: { place: Place; i: Install }) {
  const org = place.org;
  if (!org) return null;
  const wanted = place.env?.id ?? (i.config as { env_id?: string } | undefined)?.env_id;
  const envs = org.projects.flatMap((p) => p.environments.map((e) => ({ p, e })));
  const at = envs.find((x) => x.e.id === wanted) ?? envs[0];
  if (!at) return null;
  return (
    <CloudflarePanel
      to={`/${org.slug}/${at.p.slug}/${at.e.slug}/settings/integrations/cloudflare`}
      connection={i.id}
    />
  );
}

const PERIODS = [30, 90, 365] as const;
const isoDay = (daysAgo: number) =>
  new Date(Date.now() - daysAgo * 86_400_000).toISOString().slice(0, 10);

/** The history to import (`integrations.backfill`): a preset fills the dates, the dates stay editable. */
function BackfillForm({
  input,
  signals,
  peer,
  onDone,
}: {
  input: OpInput;
  peer: PeerScope | null;
  /** what the kind can backfill apart; empty: everything it has */
  signals: string[];
  onDone: (started: boolean) => void;
}) {
  const [chosen, setPicked] = useState(signals);
  // what a peer's share does not give would fail the run
  const shared = usePeer(peer).data?.peer.share?.data_kinds;
  const picked = shared ? chosen.filter((s) => shared.includes(s)) : chosen;
  const [from, setFrom] = useState(isoDay(90));
  const [to, setTo] = useState(isoDay(0));
  const start = useSave<Run>(
    "integrations.backfill",
    () => onDone(true),
    t("integrations.backfill_started"),
  );
  return (
    <form
      className="contents"
      onSubmit={(e) => {
        e.preventDefault();
        start.mutate({
          ...input,
          ...(picked.length < signals.length ? { signals: picked } : {}),
          from: `${from}T00:00:00Z`,
          // today: up to now (the server's default); another day counts whole, and the end is exclusive
          ...(to < isoDay(0)
            ? { to: new Date(Date.parse(to) + 86_400_000).toISOString().replace(".000", "") }
            : {}),
        });
      }}
    >
      <DialogHeader>
        <DialogTitle>{t("integrations.backfill_title")}</DialogTitle>
        <DialogDescription>{t("integrations.backfill_body")}</DialogDescription>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-4">
        {signals.length > 1 && (
          <ToggleChips
            label={t("fwd.signals")}
            options={signalOptions(signals).map((o) => ({
              ...o,
              disabled: shared && !shared.includes(o.value) ? t("kp.sync_unshared") : undefined,
            }))}
            value={picked}
            onChange={(v) => v.length > 0 && setPicked(v)}
          />
        )}
        <SegmentedControl role="group" aria-label={t("integrations.backfill_period")}>
          {PERIODS.map((n) => {
            const on = to === isoDay(0) && from === isoDay(n);
            return (
              <SegmentedControlItem
                key={n}
                aria-pressed={on}
                data-pressed={on ? "" : undefined}
                onClick={() => {
                  setFrom(isoDay(n));
                  setTo(isoDay(0));
                }}
              >
                {n === 365
                  ? t("integrations.backfill_year")
                  : t("integrations.backfill_days", { n })}
              </SegmentedControlItem>
            );
          })}
        </SegmentedControl>
        <div className="grid grid-cols-2 gap-3">
          <Label className="flex flex-col items-start gap-1.5">
            {t("integrations.backfill_from")}
            <Input
              type="date"
              required
              value={from}
              max={to}
              onChange={(e) => setFrom(e.target.value)}
            />
          </Label>
          <Label className="flex flex-col items-start gap-1.5">
            {t("integrations.backfill_to")}
            <Input
              type="date"
              required
              value={to}
              min={from}
              max={isoDay(0)}
              onChange={(e) => setTo(e.target.value)}
            />
          </Label>
        </div>
      </DialogPanel>
      <DialogFooter>
        <Button type="button" variant="outline" onClick={() => onDone(false)}>
          {t("common.cancel")}
        </Button>
        <Button
          type="submit"
          loading={start.isPending}
          disabled={signals.length > 0 && picked.length === 0}
        >
          {t("integrations.backfill_start")}
        </Button>
      </DialogFooter>
    </form>
  );
}

function TestResult({ r }: { r: Schemas["IntegrationsTestOutput"] }) {
  return (
    <Panel role="status" className="flex flex-col gap-2 p-3 text-body">
      <span className="flex flex-wrap items-center gap-2">
        <Status
          status={r.ok ? "ok" : "failed"}
          label={r.ok ? t("integrations.test_ok") : t("integrations.test_failed")}
        />
        {r.latency_ms != null && (
          <span className="text-muted-foreground tabular-nums">
            {t("integrations.latency", { ms: formatNumber(r.latency_ms) })}
          </span>
        )}
        {r.error && <span className="text-destructive-foreground">{r.error}</span>}
      </span>
      {Array.isArray(r.details?.can) ? (
        <ForgeAbilities details={r.details} />
      ) : (
        r.details &&
        Object.keys(r.details).length > 0 && (
          <JsonView value={r.details} label={t("integrations.stats")} />
        )
      )}
    </Panel>
  );
}

/** What a forge's credentials can and cannot do (`integrations.test` of a forge). */
function ForgeAbilities({ details }: { details: Record<string, unknown> }) {
  const list = (k: string) =>
    Array.isArray(details[k]) ? (details[k] as unknown[]).map(String) : [];
  const word = (k: string) => label(`forge.can_${k}`, k);
  // GitHub says how it signs in; only GitLab lists its token's scopes
  const fix = (k: string) =>
    details.auth === "app"
      ? t("forge.fix_app", { permission: label(`forge.fix_app_${k}`, k) })
      : details.auth === "token"
        ? t("forge.fix_token", { scope: "repo" })
        : t("forge.fix_token", { scope: k === "push" ? "write_repository" : "api" });
  const expires = typeof details.expires_at === "string" ? details.expires_at : null;
  return (
    <ul className="flex flex-col gap-1.5" aria-label={t("integrations.stats")}>
      {list("can").map((k) => (
        <li key={k} className="flex items-center gap-2">
          <Check aria-hidden className="size-4 text-success-foreground" />
          <span className="sr-only">{t("forge.can")}:</span>
          {word(k)}
        </li>
      ))}
      {list("cannot").map((k) => (
        <li key={k} className="flex items-start gap-2">
          <X aria-hidden className="mt-0.5 size-4 shrink-0 text-destructive-foreground" />
          <span className="min-w-0">
            <span className="sr-only">{t("forge.cannot")}:</span>
            {word(k)}
            <span className="block text-meta text-muted-foreground">{fix(k)}</span>
          </span>
        </li>
      ))}
      {list("sample").length > 0 && (
        <li className="pt-1 text-meta text-muted-foreground">
          {t("forge.reaches")}:{" "}
          <span className="font-mono text-mono">{list("sample").join(", ")}</span>
        </li>
      )}
      {expires && (
        <li className="text-meta text-muted-foreground">
          {t("forge.expires")}: {expires}
        </li>
      )}
    </ul>
  );
}

function InstallSettings({
  i,
  kind,
  target,
  canWrite,
  elsewhere,
}: {
  i: Install;
  kind: Kind | undefined;
  target: OpInput;
  canWrite: boolean;
  /** settings another tab holds */
  elsewhere: string[];
}) {
  const schema = kind?.config_schema as KindSchema | undefined;
  const update = useSave("integrations.update");
  const fields: FieldSpec[] = [
    { name: "name", label: t("integrations.name"), kind: "text", required: true },
    { name: "enabled", label: t("integrations.enabled"), kind: "bool" },
    ...schemaFields(schema, { set: i.credential_keys }).filter((f) => !elsewhere.includes(f.name)),
  ];
  return (
    <Section title={t("integrations.settings")} variant="flush">
      <SettingsForm
        key={JSON.stringify([i.updated_at, i.config])}
        value={{ ...switchDefaults(schema), ...i.config, name: i.name, enabled: i.enabled }}
        fields={fields}
        disabled={!canWrite}
        pending={update.isPending}
        onSave={(c) => update.mutate({ ...target, ...splitChanges(schema, c) })}
      />
    </Section>
  );
}

/** An org install on a project page: managed in the org settings; the project can turn it off for itself. */
function OrgInstallHere({ i, place, canWrite }: { i: Install; place: Place; canWrite: boolean }) {
  const update = useSave("integrations.update");
  const off = (i.env_overrides ?? []).some((o) => o.disabled);
  return (
    <Section title={t("integrations.settings")}>
      <div className="flex flex-col gap-4">
        <Label className="flex items-start justify-between gap-4 font-normal">
          <span className="flex flex-col gap-0.5">
            <span className="font-medium text-body">{t("integrations.disable_here")}</span>
            <span className="text-meta text-muted-foreground">
              {t("integrations.disable_here_help")}
            </span>
          </span>
          <Switch
            checked={off}
            disabled={!canWrite || update.isPending}
            onCheckedChange={(v) =>
              update.mutate({
                org_id: place.orgId,
                project_id: place.project?.id,
                id: i.id,
                disabled: v,
              })
            }
          />
        </Label>
        <div>
          <Button
            size="sm"
            variant="outline"
            render={<Link to={`${place.orgBase}/${i.id}` as "/"} />}
          >
            {t("integrations.org_owned_link")}
          </Button>
        </div>
      </div>
    </Section>
  );
}

function EnvOverride({
  i,
  kind,
  place,
  env,
  canWrite,
}: {
  i: Install;
  kind: Kind | undefined;
  place: Place;
  env: MeEnv;
  canWrite: boolean;
}) {
  const schema = kind?.config_schema as KindSchema | undefined;
  const ov = (i.env_overrides ?? []).find((o) => o.env_id === env.id);
  const target = { org_id: place.orgId, project_id: place.project?.id, env_id: env.id, id: i.id };
  const update = useSave("integrations.update");
  const reset = useSave("integrations.update");
  const fields: FieldSpec[] = [
    { name: "disabled", label: t("integrations.override_off", { env: env.name }), kind: "bool" },
    ...schemaFields(schema, { set: ov?.credential_keys, partial: true }),
  ];
  const others = (i.env_overrides ?? []).filter((o) => o.env_id !== env.id);
  const envName = (id: string | undefined) =>
    place.project?.environments.find((e) => e.id === id)?.name ?? id ?? "—";
  return (
    <Section
      title={t("integrations.override", { env: env.name })}
      description={t("integrations.override_help", { env: env.name })}
      variant="flush"
      wide
      actions={
        canWrite &&
        ov && (
          <ConfirmButton
            size="sm"
            variant="outline"
            label={t("integrations.override_reset")}
            title={t("integrations.override_reset")}
            description={t("integrations.override_reset_body", { env: env.name })}
            pending={reset.isPending}
            onConfirm={() => reset.mutate({ ...target, reset_override: true })}
          />
        )
      }
    >
      <SettingsForm
        key={JSON.stringify(ov ?? null)}
        value={{ ...(ov?.config ?? {}), disabled: ov?.disabled ?? false }}
        fields={fields}
        disabled={!canWrite}
        pending={update.isPending}
        onSave={(c) => update.mutate({ ...target, ...splitChanges(schema, c) })}
      />
      {others.length > 0 && (
        <div className="border-t px-4 py-3">
          <Facts
            items={others.map((o) => [
              envName(o.env_id),
              o.disabled
                ? t("settings.disabled")
                : [...Object.keys(o.config ?? {}), ...(o.credential_keys ?? [])].join(", ") || "—",
            ])}
          />
        </div>
      )}
    </Section>
  );
}

function Inbound({ i, target, canWrite }: { i: Install; target: OpInput; canWrite: boolean }) {
  const inbound = i.inbound;
  const [secret, setSecret] = useState<string | null>(null);
  const rotate = useSave<Schemas["IntegrationsRotateInboundSecretOutput"]>(
    "integrations.rotate_inbound_secret",
    (r) => setSecret(r.secret ?? null),
    null,
  );
  if (!inbound) return null;
  const url = `${typeof window === "undefined" ? "" : window.location.origin}${inbound.url ?? ""}`;
  const columns: Column<Delivery>[] = [
    {
      id: "status",
      header: t("integrations.delivery_status"),
      cell: (d) => <StatusBadge status={d.status} />,
    },
    {
      id: "reason",
      header: t("integrations.reason"),
      cell: (d) => <span className="font-mono text-mono">{d.reason ?? "—"}</span>,
    },
    {
      id: "ip",
      header: t("integrations.ip"),
      cell: (d) => <span className="font-mono text-mono">{d.ip ?? "—"}</span>,
    },
    {
      id: "size",
      header: t("integrations.size"),
      numeric: true,
      unit: "B",
      cell: (d) => (d.body_bytes == null ? "—" : formatNumber(d.body_bytes)),
    },
    {
      id: "at",
      header: t("integrations.received"),
      cell: (d) => <Ago at={d.inserted_at} />,
    },
  ];
  return (
    <Section
      title={t("integrations.inbound")}
      variant="bare"
      actions={
        canWrite && (
          <ConfirmButton
            size="sm"
            variant="outline"
            label={t("integrations.rotate")}
            title={t("integrations.rotate")}
            description={t("integrations.rotate_body")}
            pending={rotate.isPending}
            onConfirm={() => rotate.mutate(target)}
          />
        )
      }
    >
      <div className="flex flex-col gap-4">
        {secret && <ShownOnce label={t("integrations.secret_once")} secret={secret} />}
        <Panel className="p-4">
          <Facts
            items={[
              [t("integrations.inbound_url"), url, true],
              [
                t("integrations.inbound_scheme"),
                <KindLabel key="s" set="webhook_scheme" value={inbound.scheme} />,
              ],
              ...(inbound.signature_header
                ? [
                    [t("integrations.signature_header"), inbound.signature_header, true] as [
                      ReactNode,
                      ReactNode,
                      boolean,
                    ],
                  ]
                : []),
              ...(inbound.timestamp_header
                ? [
                    [t("integrations.timestamp_header"), inbound.timestamp_header, true] as [
                      ReactNode,
                      ReactNode,
                      boolean,
                    ],
                  ]
                : []),
            ]}
          />
        </Panel>
        <DataGrid
          id="integration-deliveries"
          label={t("integrations.deliveries")}
          columns={columns}
          rows={inbound.deliveries ?? []}
          rowKey={(d) => `${d.inserted_at}-${d.ip}-${d.status}`}
          controls={false}
          empty={<EmptyState title={t("integrations.deliveries_none")} level={2} />}
        />
      </div>
    </Section>
  );
}

function duration(r: Run): string {
  if (!r.finished_at || !r.started_at) return "—";
  const ms = new Date(r.finished_at).getTime() - new Date(r.started_at).getTime();
  return ms < 1000 ? `${formatNumber(ms)} ms` : `${formatNumber(Math.round(ms / 100) / 10)} s`;
}

const runResult = (r: Run) =>
  r.error ||
  Object.entries(r.stats ?? {})
    .map(([k, v]) => statText(k, v))
    .join(" · ") ||
  undefined;

function Runs({
  input,
  kinds,
  canWrite,
  actions,
}: {
  /** the install and where it is seen from */
  input: OpInput;
  /** only the runs of these kinds */
  kinds?: string[];
  actions?: ReactNode;
  canWrite: boolean;
}) {
  const { id: _, ...scope } = input;
  const q = useOpPages<Schemas["IntegrationRunsListOutput"]>(
    "integration_runs.list",
    { ...input, ...(kinds?.length === 1 ? { kind: kinds[0] } : {}), limit: 50 },
    {
      // counts of a running import move as it works
      refetchInterval: (r) =>
        r.state.data?.pages[0]?.runs?.some((x) => x.status === "running") ? 5000 : false,
    },
  );
  const cancel = useSave<Run>("integrations.cancel_run", () => void q.refetch());
  const columns: Column<Run>[] = [
    {
      id: "kind",
      header: t("integrations.run_kind"),
      className: "w-auto min-w-24 max-w-none",
      cell: (r) => runLabel(r.kind),
    },
    {
      id: "status",
      header: t("integrations.status"),
      cell: (r) => <StatusBadge status={r.status} />,
    },
    { id: "started", header: t("integrations.started"), cell: (r) => <Ago at={r.started_at} /> },
    {
      id: "duration",
      header: t("integrations.duration"),
      numeric: true,
      cell: (r) => duration(r),
    },
    {
      id: "result",
      header: t("integrations.stats"),
      // takes the free width: the counts and the error are what a run is opened for
      className: "w-full min-w-48 max-w-0",
      title: runResult,
      cell: (r) => (
        <span
          className={
            r.error
              ? "truncate text-destructive-foreground"
              : "truncate text-muted-foreground tabular-nums"
          }
        >
          {runResult(r) ?? "—"}
        </span>
      ),
    },
    ...(canWrite
      ? [
          {
            id: "cancel",
            header: <span className="sr-only">{t("integrations.cancel_run")}</span>,
            cell: (r: Run) =>
              r.status === "running" && r.kind !== "health" ? (
                <Button
                  size="xs"
                  variant="ghost"
                  aria-label={t("integrations.cancel_run_label", { id: r.id ?? "" })}
                  onClick={(e) => {
                    e.stopPropagation();
                    cancel.mutate({ ...scope, run_id: r.id });
                  }}
                >
                  {t("integrations.cancel_run")}
                </Button>
              ) : null,
          },
        ]
      : []),
  ];
  return (
    <Section title={t("integrations.runs")} variant="bare" actions={actions}>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="integration-runs"
          label={t("integrations.runs")}
          columns={columns}
          rows={q.data?.pages
            .flatMap((p) => p.runs ?? [])
            .filter((r) => !kinds || kinds.includes(r.kind ?? ""))}
          paging={q}
          loading={q.isPending}
          rowKey={(r) => r.id ?? ""}
          controls={false}
          empty={<EmptyState title={t("integrations.runs_none")} level={2} />}
        />
      )}
    </Section>
  );
}
