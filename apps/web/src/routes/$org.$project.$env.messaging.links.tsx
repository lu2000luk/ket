// Links and referrals (08 `/messaging/links`, 05 §11.8): tracked short links with a UTM builder that shows the final
// URL as it is typed, and their clicks; referral programs (conversion event, window, rules) with their codes,
// conversions, blocked attempts and top referrers.
import { createFileRoute } from "@tanstack/react-router";
import { Gift, Link2, Plus, Settings2 } from "lucide-react";
import { useState } from "react";
import { Bars } from "@/components/charts/bars";
import { ChartFrame } from "@/components/charts/chart-frame";
import { fmtRatio } from "@/components/charts/format";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, Mono, SearchTabs } from "@/components/detail";
import { ToggleChip } from "@/components/filter-bar";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { F, label, RowMenu, useScope } from "@/components/marketing/shared";
import { FactsList, HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { MenuItem, MenuSeparator } from "@/components/ui/menu";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import {
  KEY_RE,
  type LinkStats,
  type Program,
  type ProgramStats,
  type TrackedLink,
  UTM_KEYS,
  type Utm,
  utmTarget,
} from "@/lib/marketing";
import { can } from "@/lib/session";
import { useDebounced } from "@/lib/use-debounced";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/messaging/links")({
  head: () => ({ meta: [{ title: `${t("mk.links")} · Ket` }] }),
  validateSearch: (s: Record<string, unknown>): { tab?: "referrals" } =>
    s.tab === "referrals" ? { tab: "referrals" } : {},
  component: LinksPage,
});

function LinksPage() {
  const { project } = useScope();
  const { tab } = Route.useSearch();
  const write = can(project, "messaging:write");
  const [creating, setCreating] = useState(false);
  const [bases, setBases] = useState(false);
  if (!can(project, "messaging:read")) return <NoAccess />;
  return (
    <Page>
      <PageHeader
        title={t("mk.links")}
        actions={
          write && (
            <>
              <Button
                variant="ghost"
                size="icon"
                aria-label={t("mk.link_settings")}
                title={t("mk.link_settings")}
                onClick={() => setBases(true)}
              >
                <Settings2 aria-hidden />
              </Button>
              <HideWhenEmpty>
                <Button onClick={() => setCreating(true)}>
                  <Plus aria-hidden />
                  {tab === "referrals" ? t("mk.new_program") : t("mk.new_link")}
                </Button>
              </HideWhenEmpty>
            </>
          )
        }
      />
      {bases && <BaseUrlsSheet onClose={() => setBases(false)} />}
      <SearchTabs
        label={t("mk.links")}
        tabs={[
          { label: t("mk.short_links"), search: {}, active: !tab },
          {
            label: t("mk.referral_programs"),
            search: { tab: "referrals" },
            active: tab === "referrals",
          },
        ]}
      />
      {tab === "referrals" ? (
        <Programs creating={creating} setCreating={setCreating} />
      ) : (
        <Links creating={creating} setCreating={setCreating} />
      )}
    </Page>
  );
}

function Links({
  creating,
  setCreating,
}: {
  creating: boolean;
  setCreating: (v: boolean) => void;
}) {
  const { project, env } = useScope();
  const write = can(project, "messaging:write");
  const [archived, setArchived] = useState(false);
  const [open, setOpen] = useState<TrackedLink | null>(null);
  const [archiving, setArchiving] = useState<TrackedLink | null>(null);
  const q = useOpPages<{ links: TrackedLink[]; next: string | null }>("links.list", {
    env_id: env.id,
    limit: 100,
    ...(archived ? { archived: true } : {}),
  });
  const archive = useSave("links.archive", () => setArchiving(null), t("mk.link_archived"));
  const rows = q.data?.pages.flatMap((p) => p.links);
  const columns: Column<TrackedLink>[] = [
    {
      id: "name",
      header: t("mk.name"),
      title: (l) => l.name ?? l.slug,
      cell: (l) => (
        <span className="flex min-w-0 flex-col">
          <span className={cn("truncate font-medium", !l.name && "font-mono")}>
            {l.name ?? l.slug}
          </span>
          <span className="truncate text-meta text-muted-foreground">{l.destination_url}</span>
        </span>
      ),
    },
    {
      id: "url",
      header: t("mk.short_url"),
      cell: (l) => (
        <CopyValue value={l.url} textClassName="font-mono text-mono">
          {l.url.replace(/^https?:\/\//, "")}
        </CopyValue>
      ),
    },
    {
      id: "utm",
      header: t("mk.campaign"),
      hideable: true,
      cell: (l) =>
        l.utm.campaign || l.utm.source ? (
          <span className="truncate font-mono text-meta">
            {[l.utm.source, l.utm.medium, l.utm.campaign].filter(Boolean).join(" / ")}
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "expires",
      header: t("mk.expires"),
      hideable: true,
      className: "whitespace-nowrap",
      cell: (l) =>
        l.archived_at ? (
          <StatusBadge tone="neutral" label={t("mk.archived_label")} />
        ) : (
          <Ago iso={l.expires_at} />
        ),
    },
    {
      id: "created",
      header: t("mk.created"),
      hideable: true,
      className: "whitespace-nowrap",
      cell: (l) => <Ago iso={l.inserted_at} />,
    },
    {
      id: "menu",
      header: <span className="sr-only">{t("mk.actions")}</span>,
      className: "w-10",
      cell: (l) =>
        write &&
        !l.archived_at && (
          <RowMenu label={t("mk.actions_of", { name: l.name ?? l.slug })}>
            <MenuItem onClick={() => setOpen(l)}>{t("mk.open")}</MenuItem>
            <MenuSeparator />
            <MenuItem variant="destructive" onClick={() => setArchiving(l)}>
              {t("mk.archive")}
            </MenuItem>
          </RowMenu>
        ),
    },
  ];
  return (
    <>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-links"
          lines={2}
          label={t("mk.short_links")}
          columns={columns}
          rows={rows}
          rowKey={(l) => l.id}
          loading={q.isPending}
          onOpen={setOpen}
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
                icon={<Link2 aria-hidden />}
                title={t("mk.links_empty")}
                action={
                  write && (
                    <Button onClick={() => setCreating(true)}>
                      <Plus aria-hidden />
                      {t("mk.new_link")}
                    </Button>
                  )
                }
              />
            )
          }
        />
      )}
      {(creating || open) && (
        <LinkSheet
          key={open?.id ?? "new"}
          link={open}
          onClose={() => {
            setCreating(false);
            setOpen(null);
          }}
        />
      )}
      <ConfirmDialog
        open={!!archiving}
        onOpenChange={(o) => !o && setArchiving(null)}
        destructive
        title={t("mk.archive_link", { name: archiving?.name ?? archiving?.slug ?? "" })}
        description={t("mk.archive_link_body")}
        confirmLabel={t("mk.archive")}
        pending={archive.isPending}
        onConfirm={() => archiving && archive.mutate({ env_id: env.id, id: archiving.id })}
      />
    </>
  );
}

/** The create/edit sheet of a link: the UTM builder with the final URL, and the link's clicks once it exists. */
function LinkSheet({ link, onClose }: { link: TrackedLink | null; onClose: () => void }) {
  const { project, env } = useScope();
  const write = can(project, "messaging:write") && !link?.archived_at;
  const [name, setName] = useState(link?.name ?? "");
  const [dest, setDest] = useState(link?.destination_url ?? "");
  const [slug, setSlug] = useState(link?.slug ?? "");
  const [utm, setUtm] = useState<Utm>(link?.utm ?? {});
  const [expires, setExpires] = useState(link?.expires_at?.slice(0, 10) ?? "");
  const [filtered, setFiltered] = useState(link?.click_filters !== false);
  const create = useSave("links.create", onClose, t("mk.link_created"));
  const update = useSave("links.update", undefined, t("mk.saved"));
  const target = dest ? utmTarget(dest, utm) : "";
  let validUrl = false;
  try {
    validUrl = /^https?:$/.test(new URL(dest).protocol);
  } catch {}
  const body = {
    env_id: env.id,
    name: name.trim() || null,
    destination_url: dest.trim(),
    utm: Object.fromEntries(Object.entries(utm).filter(([, v]) => v)),
    expires_at: expires ? new Date(`${expires}T23:59:59Z`).toISOString() : null,
    click_filters: filtered,
  };
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="md">
        <SheetHeader>
          <SheetTitle>{link ? (link.name ?? link.slug) : t("mk.new_link")}</SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-6">
          {link && <LinkStatsView link={link} />}
          <form
            className="grid gap-4 sm:grid-cols-2"
            onSubmit={(e) => {
              e.preventDefault();
              if (!validUrl) return;
              if (link) update.mutate({ ...body, id: link.id });
              else create.mutate({ ...body, ...(slug.trim() ? { slug: slug.trim() } : {}) });
            }}
          >
            <F label={t("mk.name")} wide>
              <Input value={name} readOnly={!write} onChange={(e) => setName(e.target.value)} />
            </F>
            <F label={t("mk.destination")} wide>
              <Input
                type="url"
                required
                readOnly={!write}
                value={dest}
                placeholder="https://example.com/pricing"
                onChange={(e) => setDest(e.target.value)}
              />
            </F>
            {!link && (
              <F label={t("mk.slug")} hint={t("mk.slug_hint")}>
                <Input
                  value={slug}
                  className="font-mono"
                  placeholder="spring"
                  onChange={(e) => setSlug(e.target.value)}
                />
              </F>
            )}
            <F label={t("mk.expires")}>
              <Input
                type="date"
                value={expires}
                readOnly={!write}
                onChange={(e) => setExpires(e.target.value)}
              />
            </F>
            <fieldset className="grid gap-3 sm:col-span-2 sm:grid-cols-3">
              <legend className="mb-2 font-medium text-body">{t("mk.utm")}</legend>
              {UTM_KEYS.map((k) => (
                <F key={k} label={`utm_${k}`}>
                  <Input
                    value={utm[k] ?? ""}
                    readOnly={!write}
                    className="font-mono"
                    onChange={(e) => setUtm({ ...utm, [k]: e.target.value })}
                  />
                </F>
              ))}
            </fieldset>
            <Label className="flex items-center gap-2 font-normal text-body sm:col-span-2">
              <Switch checked={filtered} disabled={!write} onCheckedChange={setFiltered} />
              {t("mk.apply_click_filters")}
            </Label>
            {target && (
              <F label={t("mk.final_url")} wide>
                <CopyValue value={target} textClassName="font-mono text-mono break-all">
                  {target}
                </CopyValue>
              </F>
            )}
            {write && (
              <div className="flex justify-end sm:col-span-2">
                <Button
                  type="submit"
                  disabled={!validUrl}
                  loading={create.isPending || update.isPending}
                >
                  {link ? t("mk.save") : t("mk.create")}
                </Button>
              </div>
            )}
          </form>
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

type FilterList =
  | "ua_block"
  | "ua_allow"
  | "ip_block"
  | "ip_allow"
  | "presets_block"
  | "presets_allow";
type LinkFilters = Record<FilterList, string[]>;
type LinkSettings = {
  links_base_url: string | null;
  referrals_base_url: string | null;
  filters?: LinkFilters;
};
type FilterPreset = { id: string; name: string; version: number; ua: string[] };
type FilterRule = {
  list: "allow" | "block";
  type: "ua" | "ip";
  value: string;
  preset: string | null;
};
type FilterTest = { counted: boolean; rule: FilterRule | null; overridden: FilterRule | null };

const NO_FILTERS: LinkFilters = {
  ua_block: [],
  ua_allow: [],
  ip_block: [],
  ip_allow: [],
  presets_block: [],
  presets_allow: [],
};

/** The domains of a self-hosted redirector (redirects.resolve) and the click filters, in two tabs. */
function BaseUrlsSheet({ onClose }: { onClose: () => void }) {
  const { env } = useScope();
  const q = useOpQuery<LinkSettings>("links.settings_get", { env_id: env.id });
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="md">
        <SheetHeader>
          <SheetTitle>{t("mk.link_settings")}</SheetTitle>
        </SheetHeader>
        <SheetBody>
          {q.isError ? (
            <QueryError error={q.error} retry={() => q.refetch()} />
          ) : (
            q.data && (
              <Tabs defaultValue="domains">
                <TabsList aria-label={t("mk.link_settings")}>
                  <TabsTab value="domains">{t("mk.base_urls")}</TabsTab>
                  <TabsTab value="filters">{t("mk.click_filters")}</TabsTab>
                </TabsList>
                <TabsPanel value="domains">
                  <BaseUrlsForm settings={q.data} onClose={onClose} />
                </TabsPanel>
                <TabsPanel value="filters">
                  <ClickFiltersForm filters={q.data.filters ?? NO_FILTERS} onClose={onClose} />
                </TabsPanel>
              </Tabs>
            )
          )}
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

function BaseUrlsForm({ settings, onClose }: { settings: LinkSettings; onClose: () => void }) {
  const { env } = useScope();
  const [links, setLinks] = useState(settings.links_base_url ?? "");
  const [referrals, setReferrals] = useState(settings.referrals_base_url ?? "");
  const save = useSave("links.settings_update", onClose, t("mk.saved"));
  return (
    <form
      className="grid gap-4"
      onSubmit={(e) => {
        e.preventDefault();
        save.mutate({
          env_id: env.id,
          links_base_url: links.trim() || null,
          referrals_base_url: referrals.trim() || null,
        });
      }}
    >
      <F label={t("mk.links_base_url")} hint={t("mk.base_url_hint", { path: "/l/<slug>" })}>
        <Input
          type="url"
          value={links}
          className="font-mono"
          placeholder="https://go.example.com"
          onChange={(e) => setLinks(e.target.value)}
        />
      </F>
      <F label={t("mk.referrals_base_url")} hint={t("mk.base_url_hint", { path: "/r/<code>" })}>
        <Input
          type="url"
          value={referrals}
          className="font-mono"
          placeholder="https://example.com/r"
          onChange={(e) => setReferrals(e.target.value)}
        />
      </F>
      <div className="flex justify-end">
        <Button type="submit" loading={save.isPending}>
          {t("mk.save")}
        </Button>
      </div>
    </form>
  );
}

const lines = (s: string) =>
  s
    .split("\n")
    .map((l) => l.trim())
    .filter(Boolean);

type Side = "block" | "allow";

/** Which visits count as clicks: presets as one-click chips, custom UA and IP entries one per line, and a tester. */
function ClickFiltersForm({ filters, onClose }: { filters: LinkFilters; onClose: () => void }) {
  const { env } = useScope();
  const presets =
    useOpQuery<{ presets: FilterPreset[] }>("links.filter_presets", { env_id: env.id }).data
      ?.presets ?? [];
  const [chosen, setChosen] = useState<Record<Side, string[]>>({
    block: filters.presets_block,
    allow: filters.presets_allow,
  });
  const [text, setText] = useState({
    ua_block: filters.ua_block.join("\n"),
    ip_block: filters.ip_block.join("\n"),
    ua_allow: filters.ua_allow.join("\n"),
    ip_allow: filters.ip_allow.join("\n"),
  });
  const save = useSave("links.settings_update", onClose, t("mk.saved"));
  const draft: LinkFilters = {
    ua_block: lines(text.ua_block),
    ip_block: lines(text.ip_block),
    ua_allow: lines(text.ua_allow),
    ip_allow: lines(text.ip_allow),
    presets_block: chosen.block,
    presets_allow: chosen.allow,
  };
  const side = (s: Side) => (
    <fieldset className="grid gap-3">
      <legend className="mb-2 font-medium text-body">
        {s === "block" ? t("mk.dont_count") : t("mk.always_count")}
      </legend>
      {presets.length > 0 && (
        <div className="flex flex-wrap gap-1.5">
          {presets.map((p) => (
            <ToggleChip
              key={p.id}
              pressed={chosen[s].includes(p.id)}
              onPressedChange={(on) =>
                setChosen({
                  ...chosen,
                  [s]: on ? [...chosen[s], p.id] : chosen[s].filter((x) => x !== p.id),
                })
              }
            >
              {p.name}
            </ToggleChip>
          ))}
        </div>
      )}
      <F label={t("mk.user_agents")} hint={t("mk.user_agents_hint")}>
        <Textarea
          rows={2}
          className="font-mono"
          value={text[`ua_${s}`]}
          placeholder={s === "block" ? "curl/" : "AcmeMonitor"}
          onChange={(e) => setText({ ...text, [`ua_${s}`]: e.target.value })}
        />
      </F>
      <F
        label={t("mk.ip_addresses")}
        hint={s === "allow" ? t("mk.allow_wins") : t("mk.ip_addresses_hint")}
      >
        <Textarea
          rows={2}
          className="font-mono"
          value={text[`ip_${s}`]}
          placeholder={s === "block" ? "10.0.0.0/8" : "203.0.113.7"}
          onChange={(e) => setText({ ...text, [`ip_${s}`]: e.target.value })}
        />
      </F>
    </fieldset>
  );
  return (
    <form
      className="grid gap-6"
      onSubmit={(e) => {
        e.preventDefault();
        save.mutate({ env_id: env.id, filters: draft });
      }}
    >
      {side("block")}
      {side("allow")}
      <FilterTester filters={draft} presets={presets} />
      <div className="flex justify-end">
        <Button type="submit" loading={save.isPending}>
          {t("mk.save")}
        </Button>
      </div>
    </form>
  );
}

/** Runs links.filter_test against the unsaved lists as a UA or IP is typed. */
function FilterTester({ filters, presets }: { filters: LinkFilters; presets: FilterPreset[] }) {
  const { env } = useScope();
  const [ua, setUa] = useState("");
  const [ip, setIp] = useState("");
  const input = useDebounced({ ua: ua.trim(), ip: ip.trim(), filters });
  const q = useOpQuery<FilterTest>(
    "links.filter_test",
    {
      env_id: env.id,
      user_agent: input.ua,
      ...(input.ip ? { ip: input.ip } : {}),
      filters: input.filters,
    },
    { enabled: Boolean(input.ua || input.ip), retry: false },
  );
  const rule = q.data?.rule;
  const ruleText = rule
    ? [rule.preset && (presets.find((p) => p.id === rule.preset)?.name ?? rule.preset), rule.value]
        .filter(Boolean)
        .join(" · ")
    : null;
  return (
    <fieldset className="grid gap-3 rounded-lg border p-3">
      <legend className="px-1 font-medium text-body">{t("mk.test_visit")}</legend>
      <div className="grid gap-3 sm:grid-cols-[2fr_1fr]">
        <F label={t("mk.user_agent")}>
          <Input
            value={ua}
            className="font-mono"
            placeholder="Mozilla/5.0 (compatible; GPTBot/1.2)"
            onChange={(e) => setUa(e.target.value)}
          />
        </F>
        <F label={t("mk.ip_address")}>
          <Input
            value={ip}
            className="font-mono"
            placeholder="203.0.113.7"
            onChange={(e) => setIp(e.target.value)}
          />
        </F>
      </div>
      {(q.data || q.isError) && (
        <output aria-live="polite" className="flex min-w-0 items-center gap-2 text-body">
          {q.isError ? (
            <span className="text-destructive-foreground">{q.error.message}</span>
          ) : (
            q.data && (
              <>
                <StatusBadge
                  tone={q.data.counted ? "success" : "neutral"}
                  label={q.data.counted ? t("mk.counted") : t("mk.not_counted")}
                />
                {ruleText && (
                  <span className="min-w-0 truncate font-mono text-mono text-muted-foreground">
                    {ruleText}
                  </span>
                )}
              </>
            )
          )}
        </output>
      )}
    </fieldset>
  );
}

// day-rounded so the query key stays stable across renders
const since = (days: number) =>
  new Date((Math.floor(Date.now() / 86_400_000) - days) * 86_400_000).toISOString();

function LinkStatsView({ link }: { link: TrackedLink }) {
  const { env } = useScope();
  const q = useOpQuery<LinkStats>("links.stats", { env_id: env.id, id: link.id, from: since(30) });
  const s = q.data;
  return (
    <div className="flex flex-col gap-4">
      <KpiStrip label={t("mk.link_stats")} className="grid-cols-3">
        <KpiCard
          label={t("mk.clicks")}
          value={s?.clicks}
          loading={q.isPending}
          compare={false}
          delta={false}
        />
        <KpiCard
          label={t("mk.visitors")}
          value={s?.visitors}
          loading={q.isPending}
          compare={false}
          delta={false}
        />
        <KpiCard
          label={t("mk.filtered")}
          value={s?.filtered ?? 0}
          loading={q.isPending}
          compare={false}
          delta={false}
        />
      </KpiStrip>
      {s && s.by_day.length > 0 && (
        <ChartFrame
          label={t("mk.clicks_by_day")}
          summary={t("mk.clicks_summary", { n: formatNumber(s.clicks), days: s.by_day.length })}
          table={() => (
            <table className="w-full text-body">
              <tbody>
                {s.by_day.map((d) => (
                  <tr key={d.day}>
                    <td>{d.day}</td>
                    <td className="text-right tabular-nums">{d.clicks}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
        >
          {(describedBy) => (
            <Bars
              label={t("mk.clicks_by_day")}
              describedBy={describedBy}
              height={160}
              categories={s.by_day.map((d) => d.day.slice(5))}
              series={[{ label: t("mk.clicks"), values: s.by_day.map((d) => d.clicks) }]}
            />
          )}
        </ChartFrame>
      )}
    </div>
  );
}

function Programs({
  creating,
  setCreating,
}: {
  creating: boolean;
  setCreating: (v: boolean) => void;
}) {
  const { project, env } = useScope();
  const write = can(project, "messaging:write");
  const [open, setOpen] = useState<Program | null>(null);
  const q = useOpPages<{ programs: Program[]; next: string | null }>("referrals.list_programs", {
    env_id: env.id,
    limit: 100,
  });
  const update = useSave("referrals.update_program", undefined, t("mk.saved"));
  const rows = q.data?.pages.flatMap((p) => p.programs);
  const columns: Column<Program>[] = [
    {
      id: "name",
      header: t("mk.name"),
      title: (p) => p.name,
      cell: (p) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{p.name}</span>
          <span className="truncate font-mono text-meta text-muted-foreground">{p.key}</span>
        </span>
      ),
    },
    {
      id: "status",
      header: t("mk.status"),
      cell: (p) => (
        <StatusBadge
          tone={p.status === "active" ? "success" : "warning"}
          label={label("status", p.status)}
        />
      ),
    },
    {
      id: "event",
      header: t("mk.conversion_event"),
      cell: (p) => <span className="truncate font-mono text-meta">{p.conversion_event}</span>,
    },
    {
      id: "window",
      header: t("mk.window"),
      hideable: true,
      numeric: true,
      cell: (p) => t("mk.n_days", { n: p.rules.window_days ?? 30 }),
    },
    {
      id: "updated",
      header: t("mk.updated"),
      hideable: true,
      className: "whitespace-nowrap",
      cell: (p) => <Ago iso={p.updated_at} />,
    },
    {
      id: "menu",
      header: <span className="sr-only">{t("mk.actions")}</span>,
      className: "w-10",
      cell: (p) =>
        write && (
          <RowMenu label={t("mk.actions_of", { name: p.name })}>
            <MenuItem onClick={() => setOpen(p)}>{t("mk.open")}</MenuItem>
            <MenuItem
              onClick={() =>
                update.mutate({
                  env_id: env.id,
                  id: p.id,
                  status: p.status === "active" ? "paused" : "active",
                })
              }
            >
              {p.status === "active" ? t("mk.pause") : t("mk.resume")}
            </MenuItem>
          </RowMenu>
        ),
    },
  ];
  return (
    <>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-programs"
          lines={2}
          label={t("mk.referral_programs")}
          columns={columns}
          rows={rows}
          rowKey={(p) => p.id}
          loading={q.isPending}
          onOpen={setOpen}
          paging={q}
          empty={
            <EmptyState
              firstRun
              icon={<Gift aria-hidden />}
              title={t("mk.programs_empty")}
              action={
                write && (
                  <Button onClick={() => setCreating(true)}>
                    <Plus aria-hidden />
                    {t("mk.new_program")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {(creating || open) && (
        <ProgramSheet
          key={open?.id ?? "new"}
          program={open ? (rows?.find((r) => r.id === open.id) ?? open) : null}
          onClose={() => {
            setCreating(false);
            setOpen(null);
          }}
        />
      )}
    </>
  );
}

function ProgramSheet({ program: p, onClose }: { program: Program | null; onClose: () => void }) {
  const { project, env } = useScope();
  const write = can(project, "messaging:write");
  const [name, setName] = useState(p?.name ?? "");
  const [key, setKey] = useState(p?.key ?? "");
  const [event, setEvent] = useState(p?.conversion_event ?? "");
  const [dest, setDest] = useState(p?.destination_url ?? "");
  const [windowDays, setWindowDays] = useState(String(p?.rules.window_days ?? 30));
  const [maxRewards, setMaxRewards] = useState(
    p?.rules.max_rewards_per_referrer != null ? String(p.rules.max_rewards_per_referrer) : "",
  );
  const [sameDevice, setSameDevice] = useState(p?.rules.block_same_device ?? true);
  const [status, setStatus] = useState<Program["status"]>(p?.status ?? "active");
  const create = useSave("referrals.create_program", onClose, t("mk.program_created"));
  const update = useSave("referrals.update_program", undefined, t("mk.saved"));
  const rules = {
    window_days: Number(windowDays) || 30,
    max_rewards_per_referrer: maxRewards ? Number(maxRewards) : null,
    block_same_device: sameDevice,
  };
  const ok = event.trim() !== "" && dest.trim() !== "" && (p || KEY_RE.test(key));
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="md">
        <SheetHeader>
          <SheetTitle>{p ? p.name : t("mk.new_program")}</SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-6">
          {p && <ProgramStatsView program={p} />}
          <form
            className="grid gap-4 sm:grid-cols-2"
            onSubmit={(e) => {
              e.preventDefault();
              if (!ok) return;
              const body = {
                env_id: env.id,
                name: name.trim() || undefined,
                conversion_event: event.trim(),
                destination_url: dest.trim(),
                rules,
                status,
              };
              if (p) update.mutate({ ...body, id: p.id });
              else create.mutate({ ...body, key });
            }}
          >
            <F label={t("mk.name")}>
              <Input value={name} readOnly={!write} onChange={(e) => setName(e.target.value)} />
            </F>
            {p ? (
              <F label={t("mk.key")}>
                <Mono>{p.key}</Mono>
              </F>
            ) : (
              <F label={t("mk.key")}>
                <Input
                  value={key}
                  required
                  className="font-mono"
                  placeholder="friends"
                  onChange={(e) => setKey(e.target.value.trim().toLowerCase())}
                />
              </F>
            )}
            <F label={t("mk.conversion_event")}>
              <Input
                value={event}
                required
                readOnly={!write}
                className="font-mono"
                placeholder="subscription_started"
                onChange={(e) => setEvent(e.target.value)}
              />
            </F>
            <F label={t("mk.status")}>
              <Choice
                label={t("mk.status")}
                className="w-full"
                value={status}
                onChange={(v) => setStatus(v as Program["status"])}
                options={[
                  { value: "active", label: label("status", "active") },
                  { value: "paused", label: label("status", "paused") },
                ]}
              />
            </F>
            <F label={t("mk.destination")} wide hint={t("mk.referral_destination_hint")}>
              <Input
                type="url"
                required
                readOnly={!write}
                value={dest}
                placeholder="https://example.com/signup"
                onChange={(e) => setDest(e.target.value)}
              />
            </F>
            <F label={t("mk.window_days")}>
              <Input
                type="number"
                min={1}
                max={365}
                value={windowDays}
                readOnly={!write}
                onChange={(e) => setWindowDays(e.target.value)}
              />
            </F>
            <F label={t("mk.max_rewards")}>
              <Input
                type="number"
                min={1}
                value={maxRewards}
                readOnly={!write}
                placeholder={t("mk.unlimited")}
                onChange={(e) => setMaxRewards(e.target.value)}
              />
            </F>
            <Label className="flex items-center gap-2 font-normal text-body sm:col-span-2">
              <Switch checked={sameDevice} disabled={!write} onCheckedChange={setSameDevice} />
              {t("mk.block_same_device")}
            </Label>
            {write && (
              <div className="flex justify-end sm:col-span-2">
                <Button type="submit" disabled={!ok} loading={create.isPending || update.isPending}>
                  {p ? t("mk.save") : t("mk.create")}
                </Button>
              </div>
            )}
          </form>
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

function ProgramStatsView({ program: p }: { program: Program }) {
  const { env } = useScope();
  const q = useOpQuery<ProgramStats>("referrals.stats", {
    env_id: env.id,
    id: p.id,
    from: since(30),
  });
  const s = q.data;
  const blocked = Object.entries(s?.blocked ?? {}).filter(([, n]) => n > 0);
  return (
    <div className="flex flex-col gap-4">
      <KpiStrip label={t("mk.program_stats")} className="grid-cols-2">
        <KpiCard
          label={t("mk.codes")}
          value={s?.codes}
          loading={q.isPending}
          compare={false}
          delta={false}
        />
        <KpiCard
          label={t("mk.clicks")}
          value={s?.clicks}
          loading={q.isPending}
          compare={false}
          delta={false}
        />
        <KpiCard
          label={t("mk.conversions")}
          value={s?.conversions}
          loading={q.isPending}
          compare={false}
          delta={false}
        />
        <KpiCard
          label={t("mk.conversion_rate")}
          value={s?.conversion_rate}
          format={fmtRatio}
          exact={fmtRatio}
          loading={q.isPending}
          compare={false}
          delta={false}
        />
      </KpiStrip>
      {blocked.length > 0 && (
        <FactsList
          title={t("mk.blocked")}
          facts={blocked.map(([k, n]) => ({ label: label("blocked", k), value: formatNumber(n) }))}
        />
      )}
      {s && s.top_referrers.length > 0 && (
        <FactsList
          title={t("mk.top_referrers")}
          facts={s.top_referrers.map((r) => ({
            label: <Mono copy={false}>{r.user_id}</Mono>,
            value: t("mk.n_conversions", { n: formatNumber(r.conversions) }),
          }))}
        />
      )}
    </div>
  );
}
