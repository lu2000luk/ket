// `/users/$userId` (08 §2.5): one end user, Sentry-like (DESIGN.md "Lists → detail"): a header with the label, id
// and last activity, URL tabs (`?tab=`), and on the overview a main column (activity chart, events by name,
// platforms, devices with a `$device_id`) beside a 320 px sidebar of facts (profile, properties with edit, cohorts, groups, experiments).
// Tabs: events timeline, identities (distinct and merged ids, merge/unmerge), User Store, computed values, behavior
// (vectors, policy assignments with explain), flags (per-user overrides, OD-53), AI conversations, feedback,
// crashes and privacy (consent decisions, data subject requests, export / erase). Every panel is its own Op;
// PII-tagged values arrive masked for members without pii:read (OD-26).

import { createFileRoute, Link } from "@tanstack/react-router";
import { Merge, Pencil, Split } from "lucide-react";
import { type FormEvent, useRef, useState } from "react";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { TimeSeries } from "@/components/charts/time-series";
import { EventTable } from "@/components/data/event-table";
import { KvPanel } from "@/components/data/kv-panel";
import { Choice, Confirm, LoadMore, PropList } from "@/components/data/parts";
import { UserAvatar } from "@/components/data/user-avatar";
import { type Column, DataGrid } from "@/components/data-grid";
import { FeedbackList } from "@/components/feedback/parts";
import { useUrlFilter } from "@/components/filter-bar";
import { EntityIcon, type IconSpec } from "@/components/icons/entity-icon";
import { UserTraces } from "@/components/otel/parts";
import { DetailLayout, Facts, Page, PageHeader, Section, SidePanel } from "@/components/page";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import {
  ChartSkeleton,
  EmptyState,
  ListSkeleton,
  NoAccess,
  NotFound,
  PageSkeleton,
  QueryError,
} from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Ago } from "@/components/time";
import { Button } from "@/components/ui/button";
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
import { Label } from "@/components/ui/label";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { PlatformsGrid } from "@/components/users/platforms";
import {
  UserAiConversations,
  UserBehavior,
  UserCrashes,
  UserExperiments,
  UserPrivacy,
} from "@/components/users/user-panels";
import { ApiError, useOpMutation, useOpQuery } from "@/lib/api";
import {
  type Cohort,
  type EventRow,
  parseValue,
  showValue,
  type UserProfile,
  useOpPages,
  userLabel,
} from "@/lib/data";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/users/$userId")({ component: UserPage });

type Ctx = ReturnType<typeof Route.useRouteContext>;

function UserPage() {
  const ctx = Route.useRouteContext();
  const params = Route.useParams();
  const { userId } = params;
  const { org, project, env } = ctx;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const [tab, setTab] = useUrlFilter("tab");
  const q = useOpQuery<UserProfile>(
    "users.get",
    { env_id: env.id, user_id: userId },
    { enabled: can(project, "users:read"), staleTime: 0 },
  );
  if (!can(project, "users:read")) return <NoAccess />;
  // a user with only User Store keys (no events, no properties) is not found by users.get: the tabs still work
  const missing = q.error instanceof ApiError && q.error.status === 404;
  if (q.isError && !missing) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (missing && !userId.startsWith("usr_")) return <NotFound />;
  if (q.isPending) return <PageSkeleton />;
  const user = q.data;
  const id = user?.user_id ?? userId;
  const label = user ? userLabel(user) : userId;
  // feedback.list and consent records find a person by app_user_id, a filter that needs pii:read
  const pii = can(project, "pii:read") && !!user?.app_user_id;

  const tabs: [string, string, boolean][] = [
    ["overview", t("user.tab_overview"), true],
    ["events", t("user.tab_events"), true],
    ["identities", t("user.tab_identities"), true],
    ["kv", t("user.tab_kv"), true],
    ["computed", t("user.tab_computed"), can(project, "computed:read")],
    ["behavior", t("user.tab_behavior"), true],
    ["flags", t("user.tab_flags"), can(project, "flags:read")],
    ["ai", t("user.tab_ai"), can(project, "ai:read")],
    ["feedback", t("fb.title"), pii && can(project, "feedback:read")],
    ["crashes", t("user.tab_crashes"), can(project, "crashes:read")],
    ["traces", t("user.tab_traces"), can(project, "analytics:read")],
    [
      "privacy",
      t("user.tab_privacy"),
      can(project, "dsr:read") || (pii && can(project, "compliance:read")),
    ],
  ];
  const shown = tabs.filter(([, , on]) => on);
  const current = shown.some(([v]) => v === tab) ? (tab as string) : "overview";

  return (
    <Page>
      <PageHeader
        breadcrumb={[{ label: t("users.title"), href: `${base}/users` }, { label }]}
        title={
          <span className="flex min-w-0 items-center gap-3">
            {user && <UserAvatar user={user} size="lg" />}
            <span className="min-w-0 break-words">{label}</span>
          </span>
        }
        description={
          user ? <span className="font-mono text-mono">{user.user_id}</span> : t("user.no_profile")
        }
        meta={
          user && (
            <>
              <span>
                {t("users.last_seen")} <Ago iso={user.last_seen} className="text-foreground" />
              </span>
              <span>
                {t("users.first_seen")} <Ago iso={user.first_seen} className="text-foreground" />
              </span>
              <span className="tabular-nums">
                {t("user.n_events", { n: formatNumber(user.event_count) })}
              </span>
              {user.user_id !== userId && <span>{t("user.resolved", { id: userId })}</span>}
            </>
          )
        }
        actions={<OpenInScratchpad kind="user" id={id} />}
      />
      <Tabs value={current} onValueChange={(v) => setTab(v === "overview" ? undefined : String(v))}>
        <TabsList variant="underline" className="w-full justify-start overflow-x-auto border-b">
          {shown.map(([v, l]) => (
            <TabsTab key={v} value={v}>
              {l}
            </TabsTab>
          ))}
        </TabsList>
        <TabsPanel value="overview" className="pt-6">
          {user ? (
            <Overview ctx={ctx} user={user} />
          ) : (
            <EmptyState title={t("user.no_profile")} description={t("user.no_profile_body")} />
          )}
        </TabsPanel>
        <TabsPanel value="events" className="pt-6">
          <Timeline ctx={ctx} userId={id} />
        </TabsPanel>
        <TabsPanel value="identities" className="pt-6">
          {user ? (
            <Identities ctx={ctx} user={user} />
          ) : (
            <EmptyState title={t("user.no_profile")} description={t("user.no_profile_body")} />
          )}
        </TabsPanel>
        <TabsPanel value="kv" className="pt-6">
          <Section title={t("kv.title")}>
            <KvPanel envId={env.id} userId={id} canWrite={can(project, "users:write")} />
          </Section>
        </TabsPanel>
        <TabsPanel value="computed" className="pt-6">
          <UserComputed ctx={ctx} userId={id} />
        </TabsPanel>
        <TabsPanel value="behavior" className="pt-6">
          <UserBehavior ctx={ctx} user={user} userId={id} />
        </TabsPanel>
        <TabsPanel value="flags" className="pt-6">
          <FlagOverrides ctx={ctx} userId={id} />
        </TabsPanel>
        <TabsPanel value="ai" className="pt-6">
          <UserAiConversations ctx={ctx} userId={id} />
        </TabsPanel>
        {user?.app_user_id && (
          <TabsPanel value="feedback" className="pt-6">
            <Section title={t("fb.user_feedback")}>
              <FeedbackList
                input={{ env_id: env.id, app_user_id: user.app_user_id }}
                linkParams={params}
                label={t("fb.user_feedback")}
              />
            </Section>
          </TabsPanel>
        )}
        <TabsPanel value="crashes" className="pt-6">
          <UserCrashes ctx={ctx} userId={id} />
        </TabsPanel>
        <TabsPanel value="traces" className="pt-6">
          <UserTraces envId={env.id} userId={id} />
        </TabsPanel>
        <TabsPanel value="privacy" className="pt-6">
          <UserPrivacy ctx={ctx} user={user} userId={id} label={label} />
        </TabsPanel>
      </Tabs>
    </Page>
  );
}

// ---- overview ----

function Overview({ ctx, user }: { ctx: Ctx; user: UserProfile }) {
  const [editing, setEditing] = useState(false);
  const base = `/${ctx.org.slug}/${ctx.project.slug}/${ctx.env.slug}`;
  // properties are written through a `$set` event, which names the user by an id the app sends
  const writeId: Record<string, string> | null = user.app_user_id
    ? { app_user_id: user.app_user_id }
    : user.distinct_ids[0]
      ? { anonymous_id: user.distinct_ids[0].distinct_id }
      : null;

  return (
    <DetailLayout
      aside={
        <>
          <SidePanel title={t("user.profile")}>
            <Facts
              label={t("user.profile")}
              items={[
                [t("user.app_user_id"), mono(user.app_user_id)],
                [t("users.first_seen"), user.first_seen && formatDateTime(user.first_seen)],
                [t("users.last_seen"), user.last_seen && formatDateTime(user.last_seen)],
                [
                  t("users.events"),
                  <span key="n" className="tabular-nums">
                    {formatNumber(user.event_count)}
                  </span>,
                ],
                [t("users.country"), user.country],
                [t("users.app_version"), mono(user.app_version)],
                [t("user.referrer"), user.initial_referring_domain],
                [t("user.utm_source"), user.initial_utm_source],
              ]}
            />
          </SidePanel>
          <SidePanel
            title={t("user.properties")}
            actions={
              can(ctx.project, "users:write") &&
              writeId && (
                <Button size="xs" variant="ghost" onClick={() => setEditing(true)}>
                  <Pencil aria-hidden />
                  {t("user.edit_properties")}
                </Button>
              )
            }
          >
            <PropList props={user.properties} label={t("user.properties")} />
          </SidePanel>
          {can(ctx.project, "cohorts:read") && (
            <UserCohorts ctx={ctx} userId={user.user_id} base={base} />
          )}
          <UserGroups ctx={ctx} userId={user.user_id} base={base} />
          {can(ctx.project, "experiments:read") && can(ctx.project, "flags:read") && (
            <UserExperiments ctx={ctx} user={user} />
          )}
        </>
      }
    >
      <Activity envId={ctx.env.id} userId={user.user_id} base={base} />
      {user.os?.length ? (
        <Section title={t("user.platforms")}>
          <PlatformsGrid os={user.os} />
        </Section>
      ) : null}
      <Devices envId={ctx.env.id} userId={user.user_id} />
      {writeId && (
        <PropertiesDialog
          open={editing}
          onOpenChange={setEditing}
          envId={ctx.env.id}
          writeId={writeId}
          properties={user.properties}
        />
      )}
    </DetailLayout>
  );
}

const mono = (v: string | null | undefined) =>
  v ? <span className="break-all font-mono text-mono">{v}</span> : null;

function PropertiesDialog({
  open,
  onOpenChange,
  envId,
  writeId,
  properties,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  envId: string;
  writeId: Record<string, string>;
  properties: Record<string, unknown>;
}) {
  const [error, setError] = useState<string | null>(null);
  const set = useOpMutation<{ accepted: number; rejected: unknown[] }>("users.set_properties", {
    onSuccess: (r) => {
      if (r.accepted === 0) return setError(t("user.properties_rejected"));
      toast.success(t("user.properties_saved"));
      onOpenChange(false);
    },
    onError: (e) => setError(errorMessage(e)),
  });

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const key = String(f.get("key")).trim();
    const unset = String(f.get("unset") ?? "") === "on";
    setError(null);
    set.mutate({
      env_id: envId,
      ...writeId,
      ...(unset ? { unset: [key] } : { set: { [key]: parseValue(String(f.get("value"))) } }),
    });
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-lg">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("user.edit_properties")}</DialogTitle>
            <DialogDescription>{t("user.edit_properties_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("user.property_key")}</FieldLabel>
              <Input name="key" required maxLength={200} list="user-property-keys" />
              <datalist id="user-property-keys">
                {Object.keys(properties).map((k) => (
                  <option key={k} value={k} />
                ))}
              </datalist>
            </Field>
            <Field>
              <FieldLabel>{t("user.property_value")}</FieldLabel>
              <Textarea name="value" rows={3} className="font-mono" spellCheck={false} />
              <FieldDescription>{t("user.property_value_help")}</FieldDescription>
            </Field>
            <label className="flex items-center gap-2 text-body">
              <input type="checkbox" name="unset" className="size-4" />
              {t("user.property_unset")}
            </label>
            {error && (
              <p role="alert" className="text-body text-destructive-foreground">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={set.isPending}>
              {t("common.save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

interface Counts {
  events: { event: string; count: number; last_day: string }[];
  daily: { day: string; count: number }[];
}

function Activity({ envId, userId, base }: { envId: string; userId: string; base: string }) {
  const [days, setDays] = useState("90");
  const q = useOpQuery<Counts>(
    "users.event_counts",
    { env_id: envId, user_id: userId, days: Number(days) },
    { staleTime: 0 },
  );
  const cols = {
    xs: (q.data?.daily ?? []).map((d) => Date.parse(d.day) / 1000),
    ys: [(q.data?.daily ?? []).map((d) => d.count)],
    labels: [t("users.events")],
  };
  const total = (q.data?.daily ?? []).reduce((s, d) => s + d.count, 0);
  const windowChoice = (
    <Choice
      size="sm"
      label={t("user.window")}
      value={days}
      onChange={setDays}
      options={["7", "30", "90", "365"].map((d) => ({
        value: d,
        label: t("user.days", { n: d }),
      }))}
    />
  );
  const columns: Column<Counts["events"][number]>[] = [
    {
      id: "event",
      header: t("events.event"),
      title: (e) => e.event,
      cell: (e) => (
        <Link
          to={`${base}/events/definitions/${encodeURIComponent(e.event)}` as "/"}
          className="font-mono text-mono hover:underline"
        >
          {e.event}
        </Link>
      ),
    },
    { id: "count", header: t("user.count"), numeric: true, cell: (e) => formatNumber(e.count) },
    {
      id: "last_day",
      header: t("user.last_day"),
      cell: (e) => <span className="tabular-nums">{e.last_day}</span>,
    },
  ];
  return (
    <>
      <section aria-label={t("user.activity")}>
        <div className="rounded-xl border bg-card p-4">
          {q.isError ? (
            <QueryError error={q.error} retry={() => q.refetch()} className="" />
          ) : q.isPending ? (
            <ChartSkeleton height={200} />
          ) : cols.xs.length === 0 ? (
            <EmptyState
              title={t("user.no_events")}
              description={t("user.no_events_window")}
              action={windowChoice}
            />
          ) : (
            <ChartFrame
              label={t("user.activity_chart")}
              title={t("user.activity")}
              actions={windowChoice}
              summary={t("user.activity_summary", { n: formatNumber(total), days })}
              timeZone="UTC"
              csv={() => ({
                columns: [t("user.day"), t("users.events")],
                rows: (q.data?.daily ?? []).map((d) => [d.day, d.count]),
              })}
              table={() => (
                <DataTable
                  caption={t("user.activity_chart")}
                  columns={[t("user.day"), t("users.events")]}
                  rows={(q.data?.daily ?? []).map((d) => [d.day, d.count])}
                />
              )}
            >
              {(describedBy) => (
                <TimeSeries
                  cols={cols}
                  mode="bar"
                  height={200}
                  label={t("user.activity_chart")}
                  describedBy={describedBy}
                  interval="day"
                  timeZone="UTC"
                />
              )}
            </ChartFrame>
          )}
        </div>
      </section>
      <Section title={t("user.event_counts")}>
        {q.isError ? null : (
          <DataGrid
            id="user-event-counts"
            controls={false}
            label={t("user.event_counts")}
            columns={columns}
            rows={q.data?.events}
            rowKey={(e) => e.event}
            loading={q.isPending}
            maxHeight="24rem"
            empty={<EmptyState title={t("user.no_events")} />}
          />
        )}
      </Section>
    </>
  );
}

interface Device {
  device_id: string;
  first_seen: string;
  last_seen: string;
  event_count: number;
  os: string | null;
  os_version: string | null;
  browser: string | null;
  device_type: string | null;
  device_model: string | null;
  app_version: string | null;
}

function Devices({ envId, userId }: { envId: string; userId: string }) {
  const q = useOpQuery<{ devices: Device[] }>("users.devices", {
    env_id: envId,
    user_id: userId,
  });
  const columns: Column<Device>[] = [
    {
      id: "device",
      header: t("user.device"),
      title: (d) => d.device_id,
      cell: (d) => (
        <span className="truncate">
          {[d.device_type, d.device_model].filter(Boolean).join(" · ") || t("user.device_unknown")}
        </span>
      ),
    },
    {
      id: "os",
      header: t("users.os"),
      cell: (d) => [d.os, d.os_version].filter(Boolean).join(" ") || "—",
    },
    { id: "browser", header: t("user.browser"), cell: (d) => d.browser ?? "—" },
    {
      id: "app_version",
      header: t("users.app_version"),
      cell: (d) => <span className="font-mono text-mono">{d.app_version ?? "—"}</span>,
    },
    { id: "last_seen", header: t("users.last_seen"), cell: (d) => <Ago iso={d.last_seen} /> },
    {
      id: "events",
      header: t("users.events"),
      numeric: true,
      cell: (d) => formatNumber(d.event_count),
    },
  ];
  // devices exist only for SDKs that send a `$device_id`; the platforms above cover the rest
  if (q.isSuccess && q.data.devices.length === 0) return null;
  return (
    <Section title={t("user.devices")}>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="user-devices"
          controls={false}
          label={t("user.devices")}
          columns={columns}
          rows={q.data?.devices}
          rowKey={(d) => d.device_id}
          loading={q.isPending}
          empty={<EmptyState title={t("user.no_devices")} />}
        />
      )}
    </Section>
  );
}

// ---- events ----

function Timeline({ ctx, userId }: { ctx: Ctx; userId: string }) {
  const [names, setNames] = useState("");
  const [bots, setBots] = useState(false);
  const events = names
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  const q = useOpPages<{ events: EventRow[]; next?: string | null }>(
    "users.timeline",
    {
      env_id: ctx.env.id,
      user_id: userId,
      limit: 100,
      ...(events.length ? { events } : {}),
      ...(bots ? { include_bots: true } : {}),
    },
    { staleTime: 0 },
  );
  const rows = q.data?.pages.flatMap((p) => p.events) ?? [];
  const base = `/${ctx.org.slug}/${ctx.project.slug}/${ctx.env.slug}`;
  return (
    <Section title={t("user.timeline")}>
      <div className="flex flex-wrap items-center gap-3">
        <Input
          size="sm"
          aria-label={t("user.event_names")}
          placeholder={t("user.event_names_placeholder")}
          className="max-w-xs"
          value={names}
          onChange={(e) => setNames(e.target.value)}
        />
        <Label className="flex items-center gap-2 font-normal text-body">
          <Switch checked={bots} onCheckedChange={setBots} />
          {t("events.include_bots")}
        </Label>
      </div>
      {q.isPending ? (
        <ListSkeleton rows={6} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : rows.length === 0 ? (
        <EmptyState
          variant={events.length ? "no-results" : "first-run"}
          title={t("user.no_events")}
          description={events.length ? t("user.no_events_filtered") : t("user.no_events_body")}
        />
      ) : (
        <EventTable
          rows={rows}
          label={t("user.timeline")}
          base={base}
          showUser={false}
          columns={["session_id"]}
        />
      )}
      <LoadMore q={q} />
    </Section>
  );
}

// ---- identities ----

type Distinct = UserProfile["distinct_ids"][number];
type Merged = UserProfile["merged_ids"][number];

function Identities({ ctx, user }: { ctx: Ctx; user: UserProfile }) {
  const write = can(ctx.project, "users:write");
  const [unmerging, setUnmerging] = useState<string | null>(null);
  const [merging, setMerging] = useState(false);
  const unmerge = useOpMutation("users.unmerge", {
    onSuccess: () => {
      toast.success(t("user.unmerged"));
      setUnmerging(null);
    },
    onError: (e) => toast.error(e),
  });
  const distinct: Column<Distinct>[] = [
    {
      id: "id",
      header: t("user.distinct_id"),
      title: (d) => d.distinct_id,
      cell: (d) => <span className="font-mono text-mono">{d.distinct_id}</span>,
    },
    { id: "first", header: t("users.first_seen"), cell: (d) => <Ago iso={d.first_seen} /> },
    { id: "last", header: t("users.last_seen"), cell: (d) => <Ago iso={d.last_seen} /> },
    {
      id: "events",
      header: t("users.events"),
      numeric: true,
      cell: (d) => formatNumber(d.event_count),
    },
  ];
  const merged: Column<Merged>[] = [
    {
      id: "id",
      header: t("user.merged_id"),
      title: (m) => m.user_id,
      cell: (m) => <span className="font-mono text-mono">{m.user_id}</span>,
    },
    {
      id: "distinct",
      header: t("user.distinct_id"),
      cell: (m) => <span className="font-mono text-mono">{m.distinct_id ?? "—"}</span>,
    },
    {
      id: "reason",
      header: t("user.reason"),
      cell: (m) => <StatusBadge tone="neutral" label={m.reason} />,
    },
    { id: "at", header: t("user.merged_at"), cell: (m) => <Ago iso={m.merged_at} /> },
    ...(write
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("data.actions")}</span>,
            label: t("data.actions"),
            hideable: false,
            className: "w-px text-end",
            cell: (m: Merged) => (
              <Button
                size="xs"
                variant="ghost"
                aria-label={t("user.unmerge_label", { id: m.user_id })}
                onClick={() => setUnmerging(m.user_id)}
              >
                <Split aria-hidden />
                {t("user.unmerge")}
              </Button>
            ),
          },
        ]
      : []),
  ];
  return (
    <div className="flex flex-col gap-8">
      <Section title={t("user.distinct_ids")}>
        <DataGrid
          id="user-distinct-ids"
          controls={false}
          label={t("user.distinct_ids")}
          columns={distinct}
          rows={user.distinct_ids}
          rowKey={(d) => d.distinct_id}
          empty={<EmptyState title={t("user.no_distinct")} />}
        />
      </Section>
      <Section
        title={t("user.merged_ids")}
        actions={
          write && (
            <Button size="sm" variant="outline" onClick={() => setMerging(true)}>
              <Merge aria-hidden />
              {t("user.merge")}
            </Button>
          )
        }
      >
        <DataGrid
          id="user-merged-ids"
          controls={false}
          label={t("user.merged_ids")}
          columns={merged}
          rows={user.merged_ids}
          rowKey={(m) => m.user_id}
          empty={<EmptyState title={t("user.no_merged")} description={t("user.no_merged_body")} />}
        />
      </Section>
      <Confirm
        open={!!unmerging}
        onOpenChange={(o) => !o && setUnmerging(null)}
        title={t("user.unmerge_title")}
        description={t("user.unmerge_body", { id: unmerging ?? "" })}
        action={t("user.unmerge")}
        loading={unmerge.isPending}
        onConfirm={() => unmerging && unmerge.mutate({ env_id: ctx.env.id, user_id: unmerging })}
      />
      <MergeDialog
        open={merging}
        onOpenChange={setMerging}
        envId={ctx.env.id}
        into={user.user_id}
      />
    </div>
  );
}

function MergeDialog({
  open,
  onOpenChange,
  envId,
  into,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  envId: string;
  into: string;
}) {
  const [error, setError] = useState<string | null>(null);
  const merge = useOpMutation<{ status: string }>("users.merge", {
    onSuccess: (r) => {
      toast.success(r.status === "exists" ? t("user.merge_exists") : t("user.merged"));
      onOpenChange(false);
    },
    onError: (e) => setError(errorMessage(e)),
  });
  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    setError(null);
    const from = String(new FormData(e.currentTarget).get("from")).trim();
    merge.mutate({ env_id: envId, from_user_id: from, to_user_id: into });
  }
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-lg">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("user.merge")}</DialogTitle>
            <DialogDescription>{t("user.merge_body", { id: into })}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("user.merge_from")}</FieldLabel>
              <Input
                name="from"
                required
                pattern="usr_.+"
                placeholder="usr_…"
                className="font-mono"
              />
            </Field>
            {error && (
              <p role="alert" className="text-body text-destructive-foreground">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" variant="destructive" loading={merge.isPending}>
              {t("user.merge")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

// ---- cohorts, groups (overview sidebar) ----

function UserCohorts({ ctx, userId, base }: { ctx: Ctx; userId: string; base: string }) {
  const q = useOpQuery<{ cohorts: string[] }>("cohorts.member_of", {
    env_id: ctx.env.id,
    user_id: userId,
  });
  const all = useOpQuery<{ cohorts: Cohort[] }>("cohorts.list", {
    project_id: ctx.project.id,
    limit: 200,
  });
  const names = new Map((all.data?.cohorts ?? []).map((c) => [c.id, c]));
  return (
    <SidePanel
      title={t("user.tab_cohorts")}
      actions={
        q.data && (
          <span className="text-meta text-muted-foreground tabular-nums">
            {formatNumber(q.data.cohorts.length)}
          </span>
        )
      }
    >
      {q.isPending ? (
        <ListSkeleton rows={2} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : q.data.cohorts.length === 0 ? (
        <p className="text-meta text-muted-foreground">{t("user.no_cohorts")}</p>
      ) : (
        <ul aria-label={t("user.tab_cohorts")} className="flex flex-col gap-1">
          {q.data.cohorts.map((id) => {
            const c = names.get(id);
            return (
              <li key={id} className="flex min-w-0 items-center justify-between gap-2 py-0.5">
                <Link
                  to={`${base}/cohorts/${encodeURIComponent(id)}` as "/"}
                  className="truncate font-medium hover:underline"
                >
                  {c?.name ?? id}
                </Link>
                {c && (
                  <span className="shrink-0 text-meta text-muted-foreground">
                    {t(`cohorts.kind_${c.kind}` as MessageKey)}
                  </span>
                )}
              </li>
            );
          })}
        </ul>
      )}
    </SidePanel>
  );
}

function UserGroups({ ctx, userId, base }: { ctx: Ctx; userId: string; base: string }) {
  const q = useOpQuery<{
    groups: { group_type: string; group_key: string; last_seen: string; event_count: number }[];
  }>("groups.of_user", { env_id: ctx.env.id, user_id: userId });
  return (
    <SidePanel title={t("user.tab_groups")}>
      {q.isPending ? (
        <ListSkeleton rows={2} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : q.data.groups.length === 0 ? (
        <p className="text-meta text-muted-foreground">{t("user.no_groups")}</p>
      ) : (
        <ul aria-label={t("user.tab_groups")} className="flex flex-col gap-1">
          {q.data.groups.map((g) => (
            <li
              key={`${g.group_type}:${g.group_key}`}
              className="flex min-w-0 items-center justify-between gap-2 py-0.5"
            >
              <Link
                to={
                  `${base}/groups/${encodeURIComponent(g.group_type)}/${encodeURIComponent(g.group_key)}` as "/"
                }
                className="truncate font-mono text-mono hover:underline"
              >
                {g.group_key}
              </Link>
              <span className="shrink-0 text-meta text-muted-foreground">{g.group_type}</span>
            </li>
          ))}
        </ul>
      )}
    </SidePanel>
  );
}

// ---- computed values ----

interface ComputedDef {
  key: string;
  scope: "global" | "user";
  description?: string | null;
}

function UserComputed({ ctx, userId }: { ctx: Ctx; userId: string }) {
  const q = useOpPages<{ definitions: ComputedDef[]; next?: string | null }>("computed.list", {
    env_id: ctx.env.id,
    limit: 200,
  });
  const defs = q.data?.pages.flatMap((p) => p.definitions).filter((d) => d.scope === "user");
  const columns: Column<ComputedDef>[] = [
    {
      id: "key",
      header: t("kv.key"),
      title: (d) => d.description ?? d.key,
      className: "w-auto max-w-64",
      cell: (d) => <span className="font-mono text-mono">{d.key}</span>,
    },
    {
      id: "value",
      header: t("kv.value"),
      className: "w-full max-w-0",
      cell: (d) => <ComputedValue ctx={ctx} userId={userId} def={d} />,
    },
  ];
  return (
    <Section title={t("user.tab_computed")} description={t("user.computed_body")}>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="user-computed"
          controls={false}
          label={t("user.tab_computed")}
          columns={columns}
          rows={q.isPending ? undefined : defs}
          rowKey={(d) => d.key}
          loading={q.isPending}
          empty={<EmptyState title={t("user.no_computed")} />}
          paging={q}
        />
      )}
    </Section>
  );
}

function ComputedValue({ ctx, userId, def }: { ctx: Ctx; userId: string; def: ComputedDef }) {
  const [editing, setEditing] = useState(false);
  const [text, setText] = useState("");
  const pencil = useRef<HTMLButtonElement>(null);
  // back to the pencil, so keyboard focus does not drop to <body> when the editor unmounts
  const close = () => {
    setEditing(false);
    requestAnimationFrame(() => pencil.current?.focus());
  };
  // shortcut: one computed.get per user-scoped definition (no batch read Op yet); add one if this tab gets slow
  const q = useOpQuery<{ value: unknown; updated_at: string | null; version: number | null }>(
    "computed.get",
    { env_id: ctx.env.id, key: def.key, user_id: userId },
  );
  const set = useOpMutation("computed.set", {
    onSuccess: () => {
      toast.success(t("user.computed_saved"));
      close();
    },
    onError: (e) => toast.error(e),
  });
  const write = can(ctx.project, "computed:write");
  if (editing)
    return (
      <form
        className="flex items-center gap-2"
        onKeyDown={(e) => {
          if (e.key === "Escape") {
            e.stopPropagation();
            close();
          }
        }}
        onSubmit={(e) => {
          e.preventDefault();
          set.mutate({
            env_id: ctx.env.id,
            key: def.key,
            user_id: userId,
            value: parseValue(text),
          });
        }}
      >
        <Input
          size="sm"
          className="font-mono"
          aria-label={t("user.computed_value", { key: def.key })}
          value={text}
          onChange={(e) => setText(e.target.value)}
          autoFocus
        />
        <Button type="submit" size="xs" loading={set.isPending}>
          {t("common.save")}
        </Button>
        <Button type="button" size="xs" variant="ghost" onClick={close}>
          {t("common.cancel")}
        </Button>
      </form>
    );
  return (
    <span className="flex min-w-0 items-center gap-3">
      {q.isPending ? (
        <Skeleton className="h-3.5 w-24" />
      ) : (
        <span className="truncate font-mono text-mono" title={showValue(q.data?.value)}>
          {showValue(q.data?.value) || "—"}
        </span>
      )}
      {q.data?.updated_at && (
        <span className="shrink-0 text-meta text-muted-foreground">
          <Ago iso={q.data.updated_at} />
        </span>
      )}
      {write && (
        <Button
          ref={pencil}
          size="icon-xs"
          variant="ghost"
          className="ms-auto"
          aria-label={t("user.computed_edit", { key: def.key })}
          title={t("user.computed_edit", { key: def.key })}
          onClick={() => {
            setText(
              q.data?.value === undefined || q.data.value === null
                ? ""
                : JSON.stringify(q.data.value),
            );
            setEditing(true);
          }}
        >
          <Pencil aria-hidden />
        </Button>
      )}
    </span>
  );
}

// ---- flag overrides (OD-53) ----

interface Override {
  flag_key: string;
  variant: string | null;
  expires_at: number | null;
  set_at: number | null;
  source: string | null;
  ignored?: boolean;
}

interface FlagLite {
  key: string;
  name?: string;
  icon?: IconSpec | null;
  variants?: { key?: string }[];
  allow_user_overrides?: boolean;
}

function FlagOverrides({ ctx, userId }: { ctx: Ctx; userId: string }) {
  const write = can(ctx.project, "flags:write");
  const base = `/${ctx.org.slug}/${ctx.project.slug}/${ctx.env.slug}`;
  const q = useOpPages<{ overrides: Override[]; next?: string | null }>(
    "flags.list_user_overrides",
    {
      env_id: ctx.env.id,
      user_id: userId,
    },
  );
  const flags = useOpPages<{ flags: FlagLite[]; next?: string | null }>("flags.list", {
    env_id: ctx.env.id,
    limit: 200,
  });
  const [flag, setFlag] = useState("");
  const [variant, setVariant] = useState("");
  const [ttl, setTtl] = useState("");
  const set = useOpMutation("flags.set_user_override", {
    onSuccess: () => {
      toast.success(t("user.override_set"));
      setFlag("");
      setVariant("");
    },
    onError: (e) => toast.error(e),
  });
  const clear = useOpMutation("flags.clear_user_override", {
    onSuccess: () => toast.success(t("user.override_cleared")),
    onError: (e) => toast.error(e),
  });
  const all = flags.data?.pages.flatMap((p) => p.flags) ?? [];
  const overridable = all.filter((f) => f.allow_user_overrides !== false);
  const chosen = all.find((f) => f.key === flag);
  const variants = (chosen?.variants ?? []).map((v) => v.key).filter((k): k is string => !!k);
  const columns: Column<Override>[] = [
    {
      id: "flag",
      header: t("user.flag"),
      title: (o) => o.flag_key,
      cell: (o) => (
        <span className="flex min-w-0 items-center gap-2">
          <Link
            to={`${base}/flags/${encodeURIComponent(o.flag_key)}` as "/"}
            className="truncate font-mono text-mono hover:underline"
          >
            {o.flag_key}
          </Link>
          {o.ignored && <StatusBadge tone="warning" label={t("user.override_ignored")} />}
        </span>
      ),
    },
    {
      id: "variant",
      header: t("user.variant"),
      cell: (o) => <span className="font-mono text-mono">{o.variant ?? "—"}</span>,
    },
    {
      id: "expires",
      header: t("user.expires"),
      cell: (o) =>
        o.expires_at ? <Ago iso={new Date(o.expires_at).toISOString()} /> : t("user.never"),
    },
    {
      id: "source",
      header: t("user.source"),
      cell: (o) => <span className="font-mono text-mono">{o.source ?? "—"}</span>,
    },
    ...(write
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("data.actions")}</span>,
            label: t("data.actions"),
            hideable: false,
            className: "w-px text-end",
            cell: (o: Override) => (
              <Button
                size="xs"
                variant="ghost"
                aria-label={t("user.override_clear_label", { flag: o.flag_key })}
                loading={clear.isPending && clear.variables?.key === o.flag_key}
                onClick={() =>
                  clear.mutate({ env_id: ctx.env.id, key: o.flag_key, user_id: userId })
                }
              >
                {t("user.override_clear")}
              </Button>
            ),
          },
        ]
      : []),
  ];

  return (
    <div className="flex flex-col gap-8">
      <Section title={t("user.overrides")}>
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} className="" />
        ) : (
          <DataGrid
            id="user-overrides"
            controls={false}
            label={t("user.overrides")}
            columns={columns}
            rows={q.data?.pages.flatMap((p) => p.overrides ?? [])}
            paging={q}
            rowKey={(o) => o.flag_key}
            loading={q.isPending}
            empty={<EmptyState title={t("user.no_overrides")} />}
          />
        )}
      </Section>
      {write && (
        <Section title={t("user.override_add")} description={t("user.override_add_body")}>
          <form
            className="flex flex-wrap items-end gap-3 rounded-xl border bg-card p-4"
            onSubmit={(e) => {
              e.preventDefault();
              const hours = Number(ttl);
              set.mutate({
                env_id: ctx.env.id,
                key: flag,
                user_id: userId,
                variant,
                ...(hours > 0 ? { ttl_ms: hours * 3_600_000 } : {}),
              });
            }}
          >
            <Field className="w-64">
              <FieldLabel>{t("user.flag")}</FieldLabel>
              <Choice
                label={t("user.flag")}
                value={flag}
                onChange={(v) => {
                  setFlag(v);
                  setVariant("");
                }}
                options={overridable.map((f) => ({
                  value: f.key,
                  label: f.name ? `${f.name} (${f.key})` : f.key,
                  icon: <EntityIcon icon={f.icon} kind="flag" />,
                }))}
                className="w-full"
              />
            </Field>
            <Field className="w-40">
              <FieldLabel>{t("user.variant")}</FieldLabel>
              <Choice
                label={t("user.variant")}
                value={variant}
                onChange={setVariant}
                options={variants.map((v) => ({ value: v, label: v }))}
                className="w-full"
              />
            </Field>
            <Field className="w-36">
              <FieldLabel>{t("user.ttl_hours")}</FieldLabel>
              <Input
                type="number"
                min={0}
                max={8760}
                placeholder={t("user.never")}
                value={ttl}
                onChange={(e) => setTtl(e.target.value)}
              />
            </Field>
            <Button
              type="submit"
              disabled={!flag || !variant}
              title={!flag || !variant ? t("user.override_needs") : undefined}
              loading={set.isPending}
            >
              {t("user.override_set_button")}
            </Button>
          </form>
        </Section>
      )}
    </div>
  );
}
