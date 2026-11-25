// `/users/$userId` (08 §2.5): one end user. Overview (profile, properties with edit, devices, activity), events
// timeline, identities (distinct and merged ids, merge/unmerge), User Store, cohorts, groups, computed values,
// behavior vectors and per-user flag overrides (OD-53). Every panel is its own Op; PII-tagged values arrive masked
// for members without pii:read (OD-26). AI conversations, feedback, crashes, consent and DSR actions join with
// tracks D/E (see the #100 report).
import { createFileRoute, Link } from "@tanstack/react-router";
import { Merge, Pencil, Split } from "lucide-react";
import { type FormEvent, useRef, useState } from "react";
import { EventTable } from "@/components/data/event-table";
import { KvPanel } from "@/components/data/kv-panel";
import { Choice, Confirm, LoadMore, PageHeader, PropList } from "@/components/data/parts";
import { TimeChart } from "@/components/data/time-chart";
import { FeedbackList } from "@/components/feedback/parts";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { NoAccess, NotFound, QueryError } from "@/components/states";
import { PersonAvatar } from "@/components/ui/avatar";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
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
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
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
  const { project, env } = ctx;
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
  const user = q.data;
  const id = user?.user_id ?? userId;

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader
        title={
          <span className="inline-flex min-w-0 items-center gap-2">
            <PersonAvatar name={user ? userLabel(user) : null} id={userId} size={24} />
            <span className="min-w-0 break-words">{user ? userLabel(user) : userId}</span>
          </span>
        }
        actions={<OpenInScratchpad kind="user" id={id} />}
        description={
          user ? (
            <span className="font-mono">{user.user_id}</span>
          ) : missing ? (
            t("user.no_profile")
          ) : (
            <Skeleton className="h-4 w-72" />
          )
        }
      >
        {user && user.user_id !== userId && (
          <p className="text-muted-foreground text-sm">{t("user.resolved", { id: userId })}</p>
        )}
      </PageHeader>
      <Tabs defaultValue="overview">
        <TabsList variant="underline" className="flex-wrap">
          <TabsTab value="overview">{t("user.tab_overview")}</TabsTab>
          <TabsTab value="events">{t("user.tab_events")}</TabsTab>
          <TabsTab value="identities">{t("user.tab_identities")}</TabsTab>
          <TabsTab value="kv">{t("user.tab_kv")}</TabsTab>
          {can(project, "cohorts:read") && (
            <TabsTab value="cohorts">{t("user.tab_cohorts")}</TabsTab>
          )}
          <TabsTab value="groups">{t("user.tab_groups")}</TabsTab>
          {can(project, "computed:read") && (
            <TabsTab value="computed">{t("user.tab_computed")}</TabsTab>
          )}
          <TabsTab value="behavior">{t("user.tab_behavior")}</TabsTab>
          {can(project, "flags:read") && <TabsTab value="flags">{t("user.tab_flags")}</TabsTab>}
          {/* feedback.list finds a person by app_user_id, a filter that needs pii:read */}
          {user?.app_user_id && can(project, "feedback:read") && can(project, "pii:read") && (
            <TabsTab value="feedback">{t("fb.title")}</TabsTab>
          )}
        </TabsList>
        <TabsPanel value="overview" className="flex flex-col gap-6 pt-4">
          {q.isPending ? (
            <Skeleton className="h-48 w-full" />
          ) : (
            user && <Overview ctx={ctx} user={user} />
          )}
          <Devices envId={env.id} userId={id} />
        </TabsPanel>
        <TabsPanel value="events" className="pt-4">
          <Timeline ctx={ctx} userId={id} />
        </TabsPanel>
        <TabsPanel value="identities" className="pt-4">
          {user ? (
            <Identities ctx={ctx} user={user} />
          ) : (
            <p className="text-sm">{t("user.no_profile")}</p>
          )}
        </TabsPanel>
        <TabsPanel value="kv" className="pt-4">
          <KvPanel envId={env.id} userId={id} canWrite={can(project, "users:write")} />
        </TabsPanel>
        <TabsPanel value="cohorts" className="pt-4">
          <UserCohorts ctx={ctx} userId={id} />
        </TabsPanel>
        <TabsPanel value="groups" className="pt-4">
          <UserGroups ctx={ctx} userId={id} />
        </TabsPanel>
        <TabsPanel value="computed" className="pt-4">
          <UserComputed ctx={ctx} userId={id} />
        </TabsPanel>
        <TabsPanel value="behavior" className="pt-4">
          <Behavior envId={env.id} userId={id} />
        </TabsPanel>
        <TabsPanel value="flags" className="pt-4">
          <FlagOverrides ctx={ctx} userId={id} />
        </TabsPanel>
        {user?.app_user_id && (
          <TabsPanel value="feedback" className="pt-4">
            <FeedbackList
              input={{ env_id: env.id, app_user_id: user.app_user_id }}
              linkParams={params}
              label={t("fb.user_feedback")}
            />
          </TabsPanel>
        )}
      </Tabs>
    </div>
  );
}

// ---- overview ----

function Overview({ ctx, user }: { ctx: Ctx; user: UserProfile }) {
  const [editing, setEditing] = useState(false);
  const facts: [string, string][] = [
    [t("users.first_seen"), user.first_seen ? formatDateTime(user.first_seen) : "—"],
    [t("users.last_seen"), user.last_seen ? formatDateTime(user.last_seen) : "—"],
    [t("users.events"), formatNumber(user.event_count)],
    [t("user.app_user_id"), user.app_user_id ?? "—"],
    [t("users.country"), user.country ?? "—"],
    [t("users.os"), user.os ?? "—"],
    [t("users.app_version"), user.app_version ?? "—"],
    [t("user.referrer"), user.initial_referring_domain ?? "—"],
    [t("user.utm_source"), user.initial_utm_source ?? "—"],
  ];
  // properties are written through a `$set` event, which names the user by an id the app sends
  const writeId: Record<string, string> | null = user.app_user_id
    ? { app_user_id: user.app_user_id }
    : user.distinct_ids[0]
      ? { anonymous_id: user.distinct_ids[0].distinct_id }
      : null;

  return (
    <div className="grid gap-6 lg:grid-cols-2">
      <Card>
        <CardHeader>
          <CardTitle>{t("user.profile")}</CardTitle>
        </CardHeader>
        <CardPanel>
          <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-sm">
            {facts.map(([k, v]) => (
              <div key={k} className="contents">
                <dt className="text-muted-foreground">{k}</dt>
                <dd className="break-all">{v}</dd>
              </div>
            ))}
          </dl>
        </CardPanel>
      </Card>
      <Card>
        <CardHeader className="flex flex-row items-start justify-between gap-2">
          <div>
            <CardTitle>{t("user.properties")}</CardTitle>
            <CardDescription>{t("user.properties_body")}</CardDescription>
          </div>
          {can(ctx.project, "users:write") && writeId && (
            <Button size="sm" variant="outline" onClick={() => setEditing(true)}>
              <Pencil aria-hidden />
              {t("user.edit_properties")}
            </Button>
          )}
        </CardHeader>
        <CardPanel>
          <PropList props={user.properties} label={t("user.properties")} />
        </CardPanel>
      </Card>
      <Activity envId={ctx.env.id} userId={user.user_id} />
      {writeId && (
        <PropertiesDialog
          open={editing}
          onOpenChange={setEditing}
          envId={ctx.env.id}
          writeId={writeId}
          properties={user.properties}
        />
      )}
    </div>
  );
}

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
            <label className="flex items-center gap-2 text-sm">
              <input type="checkbox" name="unset" className="size-4" />
              {t("user.property_unset")}
            </label>
            {error && (
              <p role="alert" className="text-destructive-foreground text-sm">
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

function Activity({ envId, userId }: { envId: string; userId: string }) {
  const [days, setDays] = useState("90");
  const q = useOpQuery<{
    events: { event: string; count: number; last_day: string }[];
    daily: { day: string; count: number }[];
  }>(
    "users.event_counts",
    { env_id: envId, user_id: userId, days: Number(days) },
    { staleTime: 0 },
  );
  return (
    <Card className="lg:col-span-2">
      <CardHeader className="flex flex-row items-start justify-between gap-2">
        <div>
          <CardTitle>{t("user.activity")}</CardTitle>
          <CardDescription>{t("user.activity_body")}</CardDescription>
        </div>
        <Choice
          label={t("user.window")}
          value={days}
          onChange={setDays}
          options={["7", "30", "90", "365"].map((d) => ({
            value: d,
            label: t("user.days", { n: d }),
          }))}
        />
      </CardHeader>
      <CardPanel className="flex flex-col gap-4">
        {q.isPending ? (
          <Skeleton className="h-40 w-full" />
        ) : q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : (
          <>
            <TimeChart
              label={t("user.activity_chart")}
              xLabel={t("user.day")}
              yLabel={t("users.events")}
              utc
              points={q.data.daily.map((d) => ({ x: Date.parse(d.day), y: d.count }))}
            />
            {q.data.events.length === 0 ? (
              <p className="text-muted-foreground text-sm">{t("user.no_events")}</p>
            ) : (
              <Table aria-label={t("user.event_counts")}>
                <TableHeader>
                  <TableRow>
                    <TableHead>{t("events.event")}</TableHead>
                    <TableHead className="text-end">{t("user.count")}</TableHead>
                    <TableHead>{t("user.last_day")}</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {q.data.events.map((e) => (
                    <TableRow key={e.event}>
                      <TableCell className="font-mono">{e.event}</TableCell>
                      <TableCell className="text-end tabular-nums">
                        {formatNumber(e.count)}
                      </TableCell>
                      <TableCell>{e.last_day}</TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            )}
          </>
        )}
      </CardPanel>
    </Card>
  );
}

function Devices({ envId, userId }: { envId: string; userId: string }) {
  const q = useOpQuery<{
    devices: {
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
    }[];
  }>("users.devices", { env_id: envId, user_id: userId });
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("user.devices")}</CardTitle>
      </CardHeader>
      <CardPanel>
        {q.isPending ? (
          <Skeleton className="h-24 w-full" />
        ) : q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : q.data.devices.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("data.none")}</p>
        ) : (
          <Table aria-label={t("user.devices")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("user.device")}</TableHead>
                <TableHead>{t("users.os")}</TableHead>
                <TableHead>{t("user.browser")}</TableHead>
                <TableHead>{t("users.app_version")}</TableHead>
                <TableHead>{t("users.last_seen")}</TableHead>
                <TableHead className="text-end">{t("users.events")}</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {q.data.devices.map((d) => (
                <TableRow key={d.device_id}>
                  <TableCell>
                    {[d.device_type, d.device_model].filter(Boolean).join(" · ") || "—"}
                    <div className="font-mono text-muted-foreground text-xs">{d.device_id}</div>
                  </TableCell>
                  <TableCell>{[d.os, d.os_version].filter(Boolean).join(" ") || "—"}</TableCell>
                  <TableCell>{d.browser ?? "—"}</TableCell>
                  <TableCell>{d.app_version ?? "—"}</TableCell>
                  <TableCell>{formatDateTime(d.last_seen)}</TableCell>
                  <TableCell className="text-end tabular-nums">
                    {formatNumber(d.event_count)}
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        )}
      </CardPanel>
    </Card>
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
    <div className="flex flex-col gap-3">
      <div className="flex flex-wrap items-end gap-4">
        <Field className="w-72">
          <FieldLabel>{t("user.event_names")}</FieldLabel>
          <Input
            value={names}
            onChange={(e) => setNames(e.target.value)}
            placeholder="signup, checkout"
          />
        </Field>
        <label className="flex items-center gap-2 pb-2 text-sm">
          <input
            type="checkbox"
            className="size-4"
            checked={bots}
            onChange={(e) => setBots(e.target.checked)}
          />
          {t("events.include_bots")}
        </label>
      </div>
      {q.isPending ? (
        <Skeleton className="h-48 w-full" />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : rows.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("user.no_events")}</p>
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
    </div>
  );
}

// ---- identities ----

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
  return (
    <div className="grid gap-6 lg:grid-cols-2">
      <Card>
        <CardHeader>
          <CardTitle>{t("user.distinct_ids")}</CardTitle>
          <CardDescription>{t("user.distinct_ids_body")}</CardDescription>
        </CardHeader>
        <CardPanel>
          {user.distinct_ids.length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("data.none")}</p>
          ) : (
            <Table aria-label={t("user.distinct_ids")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("user.distinct_id")}</TableHead>
                  <TableHead>{t("users.last_seen")}</TableHead>
                  <TableHead className="text-end">{t("users.events")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {user.distinct_ids.map((d) => (
                  <TableRow key={d.distinct_id}>
                    <TableCell className="font-mono">{d.distinct_id}</TableCell>
                    <TableCell>{formatDateTime(d.last_seen)}</TableCell>
                    <TableCell className="text-end tabular-nums">
                      {formatNumber(d.event_count)}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
        </CardPanel>
      </Card>
      <Card>
        <CardHeader className="flex flex-row items-start justify-between gap-2">
          <div>
            <CardTitle>{t("user.merged_ids")}</CardTitle>
            <CardDescription>{t("user.merged_ids_body")}</CardDescription>
          </div>
          {write && (
            <Button size="sm" variant="outline" onClick={() => setMerging(true)}>
              <Merge aria-hidden />
              {t("user.merge")}
            </Button>
          )}
        </CardHeader>
        <CardPanel>
          {user.merged_ids.length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("data.none")}</p>
          ) : (
            <Table aria-label={t("user.merged_ids")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("user.merged_id")}</TableHead>
                  <TableHead>{t("user.reason")}</TableHead>
                  <TableHead>{t("user.merged_at")}</TableHead>
                  {write && (
                    <TableHead>
                      <span className="sr-only">{t("data.actions")}</span>
                    </TableHead>
                  )}
                </TableRow>
              </TableHeader>
              <TableBody>
                {user.merged_ids.map((m) => (
                  <TableRow key={m.user_id}>
                    <TableCell>
                      <span className="font-mono text-xs">{m.user_id}</span>
                      {m.distinct_id && (
                        <div className="font-mono text-muted-foreground text-xs">
                          {m.distinct_id}
                        </div>
                      )}
                    </TableCell>
                    <TableCell>
                      <Badge variant="outline">{m.reason}</Badge>
                    </TableCell>
                    <TableCell>{formatDateTime(m.merged_at)}</TableCell>
                    {write && (
                      <TableCell className="text-end">
                        <Button
                          size="sm"
                          variant="destructive-outline"
                          aria-label={t("user.unmerge_label", { id: m.user_id })}
                          onClick={() => setUnmerging(m.user_id)}
                        >
                          <Split aria-hidden />
                          {t("user.unmerge")}
                        </Button>
                      </TableCell>
                    )}
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
        </CardPanel>
      </Card>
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
              <p role="alert" className="text-destructive-foreground text-sm">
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

// ---- cohorts, groups ----

function UserCohorts({ ctx, userId }: { ctx: Ctx; userId: string }) {
  const q = useOpQuery<{ cohorts: string[] }>("cohorts.member_of", {
    env_id: ctx.env.id,
    user_id: userId,
  });
  const all = useOpQuery<{ cohorts: Cohort[] }>("cohorts.list", {
    project_id: ctx.project.id,
    limit: 200,
  });
  const base = `/${ctx.org.slug}/${ctx.project.slug}/${ctx.env.slug}`;
  if (q.isPending) return <Skeleton className="h-24 w-full" />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const names = new Map((all.data?.cohorts ?? []).map((c) => [c.id, c]));
  if (q.data.cohorts.length === 0)
    return <p className="text-muted-foreground text-sm">{t("user.no_cohorts")}</p>;
  return (
    <ul aria-label={t("user.tab_cohorts")} className="flex flex-col gap-2">
      {q.data.cohorts.map((id) => (
        <li key={id} className="flex items-center gap-2">
          <Link to={`${base}/cohorts/${encodeURIComponent(id)}` as "/"} className="font-medium">
            {names.get(id)?.name ?? id}
          </Link>
          {names.get(id) && (
            <Badge variant="outline">
              {t(`cohorts.kind_${names.get(id)?.kind ?? "dynamic"}` as MessageKey)}
            </Badge>
          )}
        </li>
      ))}
    </ul>
  );
}

function UserGroups({ ctx, userId }: { ctx: Ctx; userId: string }) {
  const q = useOpQuery<{
    groups: { group_type: string; group_key: string; last_seen: string; event_count: number }[];
  }>("groups.of_user", { env_id: ctx.env.id, user_id: userId });
  const base = `/${ctx.org.slug}/${ctx.project.slug}/${ctx.env.slug}`;
  if (q.isPending) return <Skeleton className="h-24 w-full" />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.data.groups.length === 0)
    return <p className="text-muted-foreground text-sm">{t("user.no_groups")}</p>;
  return (
    <Table aria-label={t("user.tab_groups")}>
      <TableHeader>
        <TableRow>
          <TableHead>{t("groups.type")}</TableHead>
          <TableHead>{t("groups.key")}</TableHead>
          <TableHead>{t("users.last_seen")}</TableHead>
          <TableHead className="text-end">{t("users.events")}</TableHead>
        </TableRow>
      </TableHeader>
      <TableBody>
        {q.data.groups.map((g) => (
          <TableRow key={`${g.group_type}:${g.group_key}`}>
            <TableCell>{g.group_type}</TableCell>
            <TableCell className="font-mono">
              <Link
                to={
                  `${base}/groups/${encodeURIComponent(g.group_type)}/${encodeURIComponent(g.group_key)}` as "/"
                }
              >
                {g.group_key}
              </Link>
            </TableCell>
            <TableCell>{formatDateTime(g.last_seen)}</TableCell>
            <TableCell className="text-end tabular-nums">{formatNumber(g.event_count)}</TableCell>
          </TableRow>
        ))}
      </TableBody>
    </Table>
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
  if (q.isPending) return <Skeleton className="h-24 w-full" />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const defs = q.data.pages.flatMap((p) => p.definitions).filter((d) => d.scope === "user");
  if (defs.length === 0)
    return <p className="text-muted-foreground text-sm">{t("user.no_computed")}</p>;
  return (
    <div className="flex flex-col gap-2">
      <Table aria-label={t("user.tab_computed")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("kv.key")}</TableHead>
            <TableHead>{t("kv.value")}</TableHead>
            <TableHead>{t("user.updated")}</TableHead>
            {can(ctx.project, "computed:write") && (
              <TableHead>
                <span className="sr-only">{t("data.actions")}</span>
              </TableHead>
            )}
          </TableRow>
        </TableHeader>
        <TableBody>
          {defs.map((d) => (
            <ComputedRow key={d.key} ctx={ctx} userId={userId} def={d} />
          ))}
        </TableBody>
      </Table>
      <LoadMore q={q} />
    </div>
  );
}

function ComputedRow({ ctx, userId, def }: { ctx: Ctx; userId: string; def: ComputedDef }) {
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
    {
      env_id: ctx.env.id,
      key: def.key,
      user_id: userId,
    },
  );
  const set = useOpMutation("computed.set", {
    onSuccess: () => {
      toast.success(t("user.computed_saved"));
      close();
    },
    onError: (e) => toast.error(e),
  });
  const write = can(ctx.project, "computed:write");
  return (
    <TableRow>
      <TableCell className="font-mono" title={def.description ?? undefined}>
        {def.key}
      </TableCell>
      <TableCell className="max-w-96 font-mono">
        {editing ? (
          <form
            className="flex gap-2"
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
              aria-label={t("user.computed_value", { key: def.key })}
              value={text}
              onChange={(e) => setText(e.target.value)}
              autoFocus
            />
            <Button type="submit" size="sm" loading={set.isPending}>
              {t("common.save")}
            </Button>
            <Button type="button" size="sm" variant="ghost" onClick={close}>
              {t("common.cancel")}
            </Button>
          </form>
        ) : q.isPending ? (
          <Skeleton className="h-4 w-24" />
        ) : (
          <span className="block truncate" title={showValue(q.data?.value)}>
            {showValue(q.data?.value)}
          </span>
        )}
      </TableCell>
      <TableCell>{q.data?.updated_at ? formatDateTime(q.data.updated_at) : "—"}</TableCell>
      {write && (
        <TableCell className="text-end">
          {!editing && (
            <Button
              ref={pencil}
              size="icon-sm"
              variant="ghost"
              aria-label={t("user.computed_edit", { key: def.key })}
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
        </TableCell>
      )}
    </TableRow>
  );
}

// ---- behavior ----

function Behavior({ envId, userId }: { envId: string; userId: string }) {
  const q = useOpQuery<{
    vectors: {
      space_key: string;
      cluster: number;
      current: boolean;
      model_version: number;
      window_end: string;
      top: { dim: string; value: number }[];
    }[];
  }>("behavior.vector_get", { env_id: envId, user_id: userId });
  if (q.isPending) return <Skeleton className="h-24 w-full" />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.data.vectors.length === 0)
    return <p className="text-muted-foreground text-sm">{t("user.no_behavior")}</p>;
  return (
    <div className="grid gap-4 lg:grid-cols-2">
      {q.data.vectors.map((v) => (
        <Card key={v.space_key}>
          <CardHeader>
            <CardTitle className="font-mono">{v.space_key}</CardTitle>
            <CardDescription>
              {t("user.behavior_meta", {
                cluster: v.cluster || "—",
                version: v.model_version,
                at: formatDateTime(v.window_end),
              })}
              {!v.current && (
                <Badge variant="warning" className="ms-2">
                  {t("user.behavior_stale")}
                </Badge>
              )}
            </CardDescription>
          </CardHeader>
          <CardPanel>
            <Table aria-label={t("user.behavior_top", { space: v.space_key })}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("user.dimension")}</TableHead>
                  <TableHead className="text-end">{t("user.value")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {v.top.map((d) => (
                  <TableRow key={d.dim}>
                    <TableCell className="font-mono">{d.dim}</TableCell>
                    <TableCell className="text-end tabular-nums">{d.value.toFixed(2)}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </CardPanel>
        </Card>
      ))}
    </div>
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
  variants?: { key?: string }[];
  allow_user_overrides?: boolean;
}

function FlagOverrides({ ctx, userId }: { ctx: Ctx; userId: string }) {
  const write = can(ctx.project, "flags:write");
  const q = useOpQuery<{ overrides: Override[] }>("flags.list_user_overrides", {
    env_id: ctx.env.id,
    user_id: userId,
  });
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

  return (
    <div className="flex flex-col gap-4">
      {q.isPending ? (
        <Skeleton className="h-24 w-full" />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.data.overrides.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("user.no_overrides")}</p>
      ) : (
        <Table aria-label={t("user.overrides")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("user.flag")}</TableHead>
              <TableHead>{t("user.variant")}</TableHead>
              <TableHead>{t("user.expires")}</TableHead>
              <TableHead>{t("user.source")}</TableHead>
              {write && (
                <TableHead>
                  <span className="sr-only">{t("data.actions")}</span>
                </TableHead>
              )}
            </TableRow>
          </TableHeader>
          <TableBody>
            {q.data.overrides.map((o) => (
              <TableRow key={o.flag_key}>
                <TableCell className="font-mono">
                  {o.flag_key}
                  {o.ignored && (
                    <Badge variant="warning" className="ms-2">
                      {t("user.override_ignored")}
                    </Badge>
                  )}
                </TableCell>
                <TableCell className="font-mono">{o.variant ?? "—"}</TableCell>
                <TableCell>
                  {o.expires_at
                    ? formatDateTime(new Date(o.expires_at).toISOString())
                    : t("user.never")}
                </TableCell>
                <TableCell className="font-mono text-xs">{o.source ?? "—"}</TableCell>
                {write && (
                  <TableCell className="text-end">
                    <Button
                      size="sm"
                      variant="outline"
                      aria-label={t("user.override_clear_label", { flag: o.flag_key })}
                      loading={clear.isPending && clear.variables?.key === o.flag_key}
                      onClick={() =>
                        clear.mutate({ env_id: ctx.env.id, key: o.flag_key, user_id: userId })
                      }
                    >
                      {t("user.override_clear")}
                    </Button>
                  </TableCell>
                )}
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
      {write && (
        <Card>
          <CardHeader>
            <CardTitle>{t("user.override_add")}</CardTitle>
            <CardDescription>{t("user.override_add_body")}</CardDescription>
          </CardHeader>
          <CardPanel>
            <form
              className="flex flex-wrap items-end gap-3"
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
                }))}
                className="min-w-48"
              />
              <Choice
                label={t("user.variant")}
                value={variant}
                onChange={setVariant}
                options={variants.map((v) => ({ value: v, label: v }))}
              />
              <Field className="w-32">
                <FieldLabel>{t("user.ttl_hours")}</FieldLabel>
                <Input
                  type="number"
                  min={0}
                  max={8760}
                  value={ttl}
                  onChange={(e) => setTtl(e.target.value)}
                />
              </Field>
              <Button type="submit" disabled={!flag || !variant} loading={set.isPending}>
                {t("user.override_set_button")}
              </Button>
            </form>
          </CardPanel>
        </Card>
      )}
    </div>
  );
}
