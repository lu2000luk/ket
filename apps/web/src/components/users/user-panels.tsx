// The user page panels that read other areas' Ops (08 §2.5 `/users/$userId`, OXU-327): AI conversations
// (ai_conversations.list by user_id), crashes (crashes.list by user_id), privacy (consent_records.list by app user
// id with pii:read, dsr.list by the person, dsr.create for an access export or an erasure), experiments the user is
// in (running experiments.list + flags.evaluate of their flags for the user, no exposure recorded) and the
// behavior panel (behavior.vector_get, then every policy's policies.explain for this user).
import { useQueries } from "@tanstack/react-query";
import { Link } from "@tanstack/react-router";
import { Download, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { fmtMicros } from "@/components/charts/format";
import { type Column, DataGrid } from "@/components/data-grid";
import { Facts, Section, SidePanel } from "@/components/page";
import { EmptyState, ListSkeleton, QueryError } from "@/components/states";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Ago } from "@/components/time";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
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
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { type UserProfile, useOpPages } from "@/lib/data";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export interface Ctx {
  org: { slug: string };
  project: { id: string; slug: string; permissions: string[] };
  env: { id: string; slug: string };
}

const baseOf = (ctx: Ctx) => `/${ctx.org.slug}/${ctx.project.slug}/${ctx.env.slug}`;

// ---- AI conversations ----

interface Conversation {
  id: string;
  external_id?: string | null;
  turns: number;
  messages: number | null;
  usage?: { tokens?: number; cost_micros?: number };
  model_override?: string | null;
  first_seen_at: string;
  last_seen_at: string;
  ended_at?: string | null;
  /** false: rebuilt from the request log ("Store conversations" off) */
  stored?: boolean;
}

export function UserAiConversations({ ctx, userId }: { ctx: Ctx; userId: string }) {
  const q = useOpPages<{
    conversations: Conversation[];
    next?: string | null;
    source?: "stored" | "requests";
  }>(
    "ai_conversations.list",
    { env_id: ctx.env.id, user_id: userId, limit: 50 },
    { enabled: userId.startsWith("usr_") },
  );
  const rows = q.data?.pages.flatMap((p) => p.conversations);
  // "Store conversations" off: the list is rebuilt from the request log (owner item 3i)
  const derived = q.data?.pages[0]?.source === "requests";
  const columns: Column<Conversation>[] = [
    {
      id: "conversation",
      header: t("user.ai_conversation"),
      title: (c) => c.external_id ?? c.id,
      cell: (c) => (
        <span className="flex min-w-0 items-baseline gap-2">
          <CopyValue value={c.external_id || c.id} />
          {c.model_override && (
            <span className="truncate font-normal text-meta text-muted-foreground">
              {c.model_override}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "status",
      header: t("user.ai_status"),
      cell: (c) =>
        c.stored === false ? (
          <span className="text-muted-foreground">–</span>
        ) : c.ended_at ? (
          <StatusBadge tone="neutral" label={t("user.ai_ended")} />
        ) : (
          <StatusBadge tone="success" label={t("user.ai_open")} />
        ),
    },
    { id: "turns", header: t("user.ai_turns"), numeric: true, cell: (c) => formatNumber(c.turns) },
    {
      id: "tokens",
      header: t("user.ai_tokens"),
      numeric: true,
      cell: (c) => formatNumber(c.usage?.tokens ?? 0),
    },
    {
      id: "cost",
      header: t("user.ai_cost"),
      numeric: true,
      cell: (c) => fmtMicros(c.usage?.cost_micros ?? 0),
    },
    { id: "last", header: t("users.last_seen"), cell: (c) => <Ago iso={c.last_seen_at} /> },
  ];
  return (
    <Section>
      {derived && (
        <p className="text-meta text-muted-foreground">
          {t("user.ai_storage_off")}{" "}
          <Link
            to={`${baseOf(ctx)}/ai/settings` as "/"}
            className="text-foreground underline-offset-4 hover:underline"
          >
            {t("user.ai_storage_settings")}
          </Link>
        </p>
      )}
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="user-ai"
          controls={false}
          label={t("user.tab_ai")}
          columns={columns}
          rows={userId.startsWith("usr_") ? (q.isPending ? undefined : rows) : []}
          rowKey={(c) => c.id}
          loading={q.isPending}
          empty={<EmptyState title={t("user.ai_none")} description={t("user.ai_none_body")} />}
          paging={q}
        />
      )}
    </Section>
  );
}

// ---- crashes ----

interface Crash {
  id: string;
  ts: string;
  release: string;
  platform: string;
  level: string;
  handled: boolean;
  exception_type: string;
  message: string;
  issue_id: string | null;
}

const LEVEL: Record<string, Tone> = {
  fatal: "error",
  error: "error",
  warning: "warning",
  info: "info",
  debug: "neutral",
};

export function UserCrashes({ ctx, userId }: { ctx: Ctx; userId: string }) {
  const base = baseOf(ctx);
  const q = useOpPages<{ occurrences: Crash[]; next?: string | null }>(
    "crashes.list",
    { env_id: ctx.env.id, user_id: userId, limit: 50 },
    { enabled: userId.startsWith("usr_") },
  );
  const rows = q.data?.pages.flatMap((p) => p.occurrences);
  const columns: Column<Crash>[] = [
    {
      id: "exception",
      header: t("user.crash_exception"),
      title: (c) => `${c.exception_type}: ${c.message}`,
      cell: (c) => (
        <span className="flex min-w-0 items-baseline gap-2">
          <Link
            to={`${base}/crashes/${encodeURIComponent(c.id)}` as "/"}
            className="shrink-0 font-mono text-mono hover:underline"
          >
            {c.exception_type || t("user.crash_unknown")}
          </Link>
          <span className="truncate font-normal text-muted-foreground">{c.message}</span>
        </span>
      ),
    },
    {
      id: "level",
      header: t("user.crash_level"),
      cell: (c) => <StatusBadge tone={LEVEL[c.level] ?? "neutral"} label={c.level} />,
    },
    {
      id: "handled",
      header: t("user.crash_handled"),
      cell: (c) => (c.handled ? t("user.crash_handled_yes") : t("user.crash_handled_no")),
    },
    {
      id: "release",
      header: t("user.crash_release"),
      cell: (c) => <span className="font-mono text-mono">{c.release || "—"}</span>,
    },
    {
      id: "issue",
      header: t("user.crash_issue"),
      cell: (c) =>
        c.issue_id ? (
          <Link
            to={`${base}/issues/${encodeURIComponent(c.issue_id)}` as "/"}
            className="font-mono text-mono hover:underline"
          >
            {t("user.crash_open_issue")}
          </Link>
        ) : (
          "—"
        ),
    },
    { id: "ts", header: t("events.time"), cell: (c) => <Ago iso={c.ts} /> },
  ];
  return (
    <Section title={t("user.tab_crashes")}>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="user-crashes"
          controls={false}
          label={t("user.tab_crashes")}
          columns={columns}
          rows={userId.startsWith("usr_") ? (q.isPending ? undefined : rows) : []}
          rowKey={(c) => c.id}
          loading={q.isPending}
          empty={
            <EmptyState title={t("user.crashes_none")} description={t("user.crashes_none_body")} />
          }
          paging={q}
        />
      )}
    </Section>
  );
}

// ---- privacy: consent, data subject requests ----

interface ConsentRecord {
  id: string;
  ts: string;
  granted: string[];
  purposes?: Record<string, string>;
  policy_version?: string | null;
  source?: string | null;
  gpc?: boolean;
  region?: string | null;
}

interface Dsr {
  id: string;
  type: string;
  status: string;
  reference?: string | null;
  requested_at: string | null;
  deadline_at: string | null;
}

export function UserPrivacy({
  ctx,
  user,
  userId,
  label,
}: {
  ctx: Ctx;
  user: UserProfile | undefined;
  userId: string;
  label: string;
}) {
  const base = baseOf(ctx);
  const [erasing, setErasing] = useState(false);
  const consentOk = can(ctx.project, "compliance:read") && can(ctx.project, "pii:read");
  const appId = user?.app_user_id ?? null;
  const consent = useOpPages<{ records: ConsentRecord[]; next?: string | null }>(
    "consent_records.list",
    { env_id: ctx.env.id, user: appId ?? "", limit: 20 },
    { enabled: consentOk && !!appId },
  );
  const dsrs = useOpPages<{ requests: Dsr[]; next?: string | null }>(
    "dsr.list",
    {
      env_id: ctx.env.id,
      ...(userId.startsWith("usr_") ? { user_id: userId } : {}),
      // app_user_id filter needs pii:read (else an existence oracle); usr_ id alone without it
      ...(appId && can(ctx.project, "pii:read") ? { app_user_id: appId } : {}),
      limit: 50,
    },
    { enabled: can(ctx.project, "dsr:read") },
  );
  const create = useOpMutation<{ id: string }>("dsr.create", {
    onSuccess: (r, input) => {
      toast.success(
        t(input.type === "erase" ? "user.dsr_erase_filed" : "user.dsr_access_filed", { id: r.id }),
      );
      setErasing(false);
    },
    onError: (e) => toast.error(e),
  });
  const latest = consent.data?.pages[0]?.records[0];
  const requests = dsrs.data?.pages.flatMap((p) => p.requests);
  const columns: Column<Dsr>[] = [
    {
      id: "type",
      header: t("user.dsr_type"),
      cell: (r) => (
        <Link
          to={`${base}/compliance/requests/${encodeURIComponent(r.id)}` as "/"}
          className="hover:underline"
        >
          {t(`user.dsr_type_${r.type}` as MessageKey)}
        </Link>
      ),
    },
    { id: "status", header: t("user.dsr_status"), cell: (r) => <StatusBadge status={r.status} /> },
    {
      id: "reference",
      header: t("user.dsr_reference"),
      cell: (r) => <span className="font-mono text-mono">{r.reference ?? "—"}</span>,
    },
    { id: "requested", header: t("user.dsr_requested"), cell: (r) => <Ago iso={r.requested_at} /> },
    { id: "deadline", header: t("user.dsr_deadline"), cell: (r) => <Ago iso={r.deadline_at} /> },
  ];
  const write = can(ctx.project, "dsr:write") && userId.startsWith("usr_");
  const subject = { user_id: userId };

  return (
    <div className="flex flex-col gap-8">
      {consentOk && (
        <Section title={t("user.consent")}>
          {!appId ? (
            <EmptyState
              title={t("user.consent_no_id")}
              description={t("user.consent_no_id_body")}
            />
          ) : consent.isError ? (
            <QueryError error={consent.error} retry={() => consent.refetch()} className="" />
          ) : consent.isPending ? (
            <ListSkeleton rows={3} />
          ) : !latest ? (
            <EmptyState title={t("user.consent_none")} description={t("user.consent_none_body")} />
          ) : (
            <div className="grid items-start gap-4 lg:grid-cols-[minmax(0,1fr)_320px]">
              <ConsentHistory records={consent.data.pages.flatMap((p) => p.records)} />
              <SidePanel title={t("user.consent_current")}>
                <Facts
                  items={[
                    [t("user.consent_decided"), formatDateTime(latest.ts)],
                    [
                      t("user.consent_granted"),
                      latest.granted.length ? latest.granted.join(", ") : t("user.consent_nothing"),
                    ],
                    [t("user.consent_source"), latest.source],
                    [t("user.consent_policy"), latest.policy_version],
                    [t("user.consent_region"), latest.region],
                    [t("user.consent_gpc"), latest.gpc ? t("user.yes") : t("user.no")],
                  ]}
                />
              </SidePanel>
            </div>
          )}
        </Section>
      )}
      {can(ctx.project, "dsr:read") && (
        <Section
          title={t("user.dsr")}
          actions={
            write && (
              <>
                <Button
                  size="sm"
                  variant="outline"
                  loading={create.isPending && create.variables?.type === "access"}
                  onClick={() => create.mutate({ env_id: ctx.env.id, type: "access", subject })}
                >
                  <Download aria-hidden />
                  {t("user.dsr_export")}
                </Button>
                <Button size="sm" variant="destructive-outline" onClick={() => setErasing(true)}>
                  <Trash2 aria-hidden />
                  {t("user.dsr_erase")}
                </Button>
              </>
            )
          }
        >
          {dsrs.isError ? (
            <QueryError error={dsrs.error} retry={() => dsrs.refetch()} className="" />
          ) : (
            <DataGrid
              id="user-dsr"
              controls={false}
              label={t("user.dsr")}
              columns={columns}
              rows={dsrs.isPending ? undefined : requests}
              rowKey={(r) => r.id}
              loading={dsrs.isPending}
              empty={
                <EmptyState title={t("user.dsr_none")} description={t("user.dsr_none_body")} />
              }
            />
          )}
        </Section>
      )}
      <EraseDialog
        open={erasing}
        onOpenChange={setErasing}
        label={label}
        loading={create.isPending}
        onConfirm={() => create.mutate({ env_id: ctx.env.id, type: "erase", subject })}
      />
    </div>
  );
}

function ConsentHistory({ records }: { records: ConsentRecord[] }) {
  return (
    <ol aria-label={t("user.consent_history")} className="flex flex-col rounded-xl border bg-card">
      {records.map((r, i) => (
        <li
          key={r.id}
          className="flex min-w-0 items-center justify-between gap-4 border-b px-4 py-2.5 last:border-0"
        >
          <span className="flex min-w-0 items-center gap-2">
            <StatusBadge
              tone={r.granted.length ? "success" : "neutral"}
              label={r.granted.length ? t("user.consent_gave") : t("user.consent_refused")}
            />
            <span className="truncate text-body">
              {r.granted.length ? r.granted.join(", ") : t("user.consent_nothing")}
            </span>
            {i === 0 && (
              <span className="text-meta text-muted-foreground">{t("user.consent_latest")}</span>
            )}
          </span>
          <span className="shrink-0 text-meta text-muted-foreground">
            {r.source && `${r.source} · `}
            <Ago iso={r.ts} />
          </span>
        </li>
      ))}
    </ol>
  );
}

/** Erasure is irreversible: the member types the user's label (DESIGN.md "Destructive actions"). */
function EraseDialog({
  open,
  onOpenChange,
  label,
  loading,
  onConfirm,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  label: string;
  loading: boolean;
  onConfirm: () => void;
}) {
  const [typed, setTyped] = useState("");
  const submit = (e: FormEvent<HTMLFormElement>) => {
    e.preventDefault();
    if (typed === label) onConfirm();
  };
  return (
    <Dialog
      open={open}
      onOpenChange={(o) => {
        if (!o) setTyped("");
        onOpenChange(o);
      }}
    >
      <DialogPopup className="max-w-md">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("user.dsr_erase_title")}</DialogTitle>
            <DialogDescription>{t("user.dsr_erase_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <Field>
              <FieldLabel>{t("user.dsr_erase_type", { label })}</FieldLabel>
              <Input
                value={typed}
                onChange={(e) => setTyped(e.target.value)}
                autoComplete="off"
                spellCheck={false}
                className="font-mono"
              />
              <FieldDescription>{t("user.dsr_erase_help")}</FieldDescription>
            </Field>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button
              type="submit"
              variant="destructive"
              disabled={typed !== label}
              loading={loading}
            >
              {t("user.dsr_erase")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

// ---- experiments the user is in ----

interface Experiment {
  id: string;
  key: string;
  name: string;
  flag_key: string;
  control_variant: string;
  status: string;
}

interface Evaluated {
  variant?: string | null;
  reason?: string;
}

export function UserExperiments({ ctx, user }: { ctx: Ctx; user: UserProfile }) {
  const base = baseOf(ctx);
  const piiOk = can(ctx.project, "pii:read");
  const exps = useOpPages<{ experiments: Experiment[]; next?: string | null }>("experiments.list", {
    env_id: ctx.env.id,
    status: "running",
    limit: 100,
  });
  const running = exps.data?.pages.flatMap((p) => p.experiments) ?? [];
  // the user as an app server would send them: app user id when known, else their first anonymous id
  const unit = user.app_user_id
    ? { appId: user.app_user_id }
    : user.distinct_ids[0]
      ? { anonymousId: user.distinct_ids[0].distinct_id }
      : null;
  const evald = useOpQuery<{ flags: Record<string, Evaluated> }>(
    "flags.evaluate",
    {
      env_id: ctx.env.id,
      keys: [...new Set(running.map((e) => e.flag_key))],
      context: { user: { ...unit, props: user.properties } },
      hooks: false,
    },
    { enabled: piiOk && running.length > 0 && !!unit },
  );
  return (
    <SidePanel title={t("user.experiments")}>
      {!piiOk ? (
        // without pii:read users.get masks PII properties as "[pii]": rules on them would evaluate wrong
        <p className="text-meta text-muted-foreground">{t("user.experiments_needs_pii")}</p>
      ) : exps.isPending || (evald.isPending && running.length > 0 && !!unit) ? (
        <ListSkeleton rows={2} />
      ) : exps.isError ? (
        <QueryError error={exps.error} retry={() => exps.refetch()} className="" />
      ) : evald.isError ? (
        <QueryError error={evald.error} retry={() => evald.refetch()} className="" />
      ) : running.length === 0 || !unit ? (
        <p className="text-meta text-muted-foreground">
          {unit ? t("user.experiments_none") : t("user.experiments_no_unit")}
        </p>
      ) : (
        <ul aria-label={t("user.experiments")} className="flex flex-col gap-1">
          {running.map((e) => {
            const r = evald.data?.flags[e.flag_key];
            const v = r?.variant ?? null;
            return (
              <li key={e.id} className="flex min-w-0 items-center justify-between gap-2 py-0.5">
                <Link
                  to={`${base}/flags/${encodeURIComponent(e.flag_key)}` as "/"}
                  className="truncate font-medium hover:underline"
                  title={`${e.name} · ${e.flag_key}`}
                >
                  {e.name}
                </Link>
                {v ? (
                  <StatusBadge
                    tone={v === e.control_variant ? "neutral" : "brand"}
                    label={v}
                    title={r?.reason}
                  />
                ) : (
                  <span className="shrink-0 text-meta text-muted-foreground">
                    {t("user.experiments_out")}
                  </span>
                )}
              </li>
            );
          })}
        </ul>
      )}
      {piiOk && running.length > 0 && !!unit && evald.data && (
        <p className="pt-1 text-micro text-muted-foreground">{t("user.experiments_approx")}</p>
      )}
    </SidePanel>
  );
}

// ---- behavior: vectors and policy assignments ----

interface Vector {
  space_key: string;
  cluster: number;
  current: boolean;
  model_version: number;
  window_end: string;
  top: { dim: string; value: number }[];
}

interface Policy {
  id: string;
  key: string;
  name: string;
  status: string;
}

interface Explain {
  key: string;
  status: string;
  reason: string;
  arm: string | null;
  assignment: Record<string, string> | null;
  model_version: number | null;
  biased: boolean;
  badge: string | null;
  choice: Record<string, string> | null;
  served?: Record<string, { variant?: string; reason?: string }>;
  scores?: {
    key: string;
    assignment: Record<string, string>;
    margin: number;
    sigma: number;
    passes: boolean;
  }[];
}

const REASON: Record<string, Tone> = {
  policy: "success",
  explore: "info",
  holdout: "neutral",
  learning: "warning",
  excluded: "neutral",
  halted: "error",
  paused: "warning",
  draft: "neutral",
  not_served: "neutral",
};

const pairs = (a: Record<string, string> | null | undefined) =>
  a && Object.keys(a).length
    ? Object.entries(a)
        .map(([k, v]) => `${k}=${v}`)
        .join(", ")
    : null;

export function UserBehavior({
  ctx,
  user,
  userId,
}: {
  ctx: Ctx;
  user: UserProfile | undefined;
  userId: string;
}) {
  const q = useOpQuery<{ vectors: Vector[] }>("behavior.vector_get", {
    env_id: ctx.env.id,
    user_id: userId,
  });
  return (
    <div className="flex flex-col gap-8">
      <Section title={t("user.behavior_vectors")}>
        {q.isPending ? (
          <ListSkeleton rows={4} />
        ) : q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} className="" />
        ) : q.data.vectors.length === 0 ? (
          <EmptyState title={t("user.no_behavior")} description={t("user.no_behavior_body")} />
        ) : (
          <div className="grid gap-4 lg:grid-cols-2">
            {q.data.vectors.map((v) => (
              <VectorPanel key={v.space_key} v={v} />
            ))}
          </div>
        )}
      </Section>
      {can(ctx.project, "experiments:read") && (
        <PolicyAssignments ctx={ctx} userId={user?.user_id ?? userId} />
      )}
    </div>
  );
}

function VectorPanel({ v }: { v: Vector }) {
  const max = Math.max(...v.top.map((d) => Math.abs(d.value)), 1e-9);
  return (
    <SidePanel
      title={<span className="font-mono">{v.space_key}</span>}
      actions={!v.current && <StatusBadge tone="warning" label={t("user.behavior_stale")} />}
    >
      <p className="mb-3 text-meta text-muted-foreground">
        {t("user.behavior_meta", {
          cluster: v.cluster || "—",
          version: v.model_version,
          at: formatDateTime(v.window_end),
        })}
      </p>
      <table
        aria-label={t("user.behavior_top", { space: v.space_key })}
        className="w-full text-body"
      >
        <thead className="sr-only">
          <tr>
            <th scope="col">{t("user.dimension")}</th>
            <th scope="col">{t("user.value")}</th>
          </tr>
        </thead>
        <tbody>
          {v.top.map((d) => (
            <tr key={d.dim}>
              <td className="w-2/5 max-w-0 truncate py-1 pe-3 font-mono text-mono" title={d.dim}>
                {d.dim}
              </td>
              <td className="py-1">
                <span aria-hidden className="block h-1.5 rounded-full bg-muted">
                  <span
                    className="block h-full rounded-full bg-brand"
                    style={{ width: `${(Math.abs(d.value) / max) * 100}%` }}
                  />
                </span>
              </td>
              <td className="w-16 py-1 ps-3 text-end tabular-nums">{d.value.toFixed(2)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </SidePanel>
  );
}

function PolicyAssignments({ ctx, userId }: { ctx: Ctx; userId: string }) {
  const api = useApi();
  const [open, setOpen] = useState<Explain | null>(null);
  const list = useOpQuery<{ policies: Policy[] }>("policies.list", {
    env_id: ctx.env.id,
    limit: 50,
  });
  const policies = (list.data?.policies ?? []).filter((p) => p.status !== "draft");
  // shortcut: one policies.explain per non-draft policy (≤ 50); a batch "explain all for a user" Op if this grows
  const explains = useQueries({
    queries: policies.map((p) =>
      opQuery<Explain>(api, "policies.explain", { env_id: ctx.env.id, id: p.id, user_id: userId }),
    ),
  });
  const rows = policies.map((p, i) => ({ p, e: explains[i] }));
  type Row = (typeof rows)[number];
  const columns: Column<Row>[] = [
    {
      id: "policy",
      header: t("user.policy"),
      title: (r) => r.p.key,
      cell: (r) => (
        <span className="flex min-w-0 items-baseline gap-2">
          <span className="max-w-full shrink-0 truncate">{r.p.name}</span>
          <span className="truncate font-mono font-normal text-meta text-muted-foreground">
            {r.p.key}
          </span>
        </span>
      ),
    },
    {
      id: "status",
      header: t("user.policy_status"),
      cell: (r) => <StatusBadge status={r.p.status} />,
    },
    {
      id: "reason",
      header: t("user.policy_reason"),
      cell: (r) =>
        r.e?.data ? (
          <StatusBadge
            tone={REASON[r.e.data.reason] ?? "neutral"}
            label={t(`user.policy_reason_${r.e.data.reason}` as MessageKey)}
          />
        ) : r.e?.isError ? (
          <span className="text-destructive-foreground text-meta">{t("kpi.error")}</span>
        ) : (
          "…"
        ),
    },
    {
      id: "assignment",
      header: t("user.policy_assignment"),
      cell: (r) => (
        <span className="font-mono text-mono">
          {pairs(r.e?.data?.assignment) ?? t("user.policy_fallback")}
        </span>
      ),
    },
    {
      id: "model",
      header: t("user.policy_model"),
      cell: (r) =>
        r.e?.data?.model_version != null ? (
          <span className="flex items-center gap-2">
            <span className="tabular-nums">v{r.e.data.model_version}</span>
            {r.e.data.biased && <StatusBadge tone="warning" label={t("user.policy_biased")} />}
          </span>
        ) : (
          "—"
        ),
    },
  ];
  return (
    <Section title={t("user.policies")}>
      {list.isError ? (
        <QueryError error={list.error} retry={() => list.refetch()} className="" />
      ) : (
        <DataGrid
          id="user-policies"
          controls={false}
          label={t("user.policies")}
          columns={columns}
          rows={list.isPending ? undefined : rows}
          rowKey={(r) => r.p.id}
          loading={list.isPending}
          onOpen={(r) => setOpen(r.e?.data ?? null)}
          canOpen={(r) => !!r.e?.data}
          empty={
            <EmptyState
              title={t("user.policies_none")}
              description={t("user.policies_none_body")}
            />
          }
        />
      )}
      <ExplainSheet explain={open} onClose={() => setOpen(null)} />
    </Section>
  );
}

function ExplainSheet({ explain: e, onClose }: { explain: Explain | null; onClose: () => void }) {
  return (
    <Sheet open={!!e} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right">
        {e && (
          <>
            <SheetHeader>
              <SheetTitle className="font-mono">{e.key}</SheetTitle>
              <SheetDescription>
                {t(`user.policy_reason_${e.reason}` as MessageKey)}
              </SheetDescription>
            </SheetHeader>
            <SheetBody className="flex flex-col gap-6">
              <Facts
                label={t("user.policy_explain")}
                items={[
                  [t("user.policy_status"), <StatusBadge key="s" status={e.status} />],
                  [t("user.policy_arm"), e.arm],
                  [t("user.policy_assignment"), pairs(e.assignment) ?? t("user.policy_fallback")],
                  [t("user.policy_choice"), pairs(e.choice) ?? t("user.policy_control")],
                  [t("user.policy_model"), e.model_version != null ? `v${e.model_version}` : null],
                  [t("user.policy_badge"), e.badge],
                ]}
              />
              {e.served && Object.keys(e.served).length > 0 && (
                <section className="flex flex-col gap-2">
                  <h3 className="text-section">{t("user.policy_served")}</h3>
                  <Facts
                    items={Object.entries(e.served).map(([flag, s]) => [
                      <span key="f" className="font-mono text-mono">
                        {flag}
                      </span>,
                      <span key="v" className="font-mono text-mono">
                        {s.variant ?? "—"}
                        {s.reason && <span className="ms-2 text-muted-foreground">{s.reason}</span>}
                      </span>,
                    ])}
                  />
                </section>
              )}
              {e.scores && e.scores.length > 0 && (
                <section className="flex flex-col gap-2">
                  <h3 className="text-section">{t("user.policy_scores")}</h3>
                  <ul className="flex flex-col divide-y rounded-lg border">
                    {e.scores.map((s) => (
                      <li key={s.key} className="flex items-center justify-between gap-3 px-3 py-2">
                        <span className="min-w-0 truncate font-mono text-mono">
                          {pairs(s.assignment) ?? s.key}
                        </span>
                        <span
                          className={cn(
                            "shrink-0 text-body tabular-nums",
                            !s.passes && "text-muted-foreground",
                          )}
                        >
                          {s.margin >= 0 ? "+" : "−"}
                          {Math.abs(s.margin).toFixed(3)} ± {s.sigma.toFixed(3)}
                        </span>
                        <StatusBadge
                          tone={s.passes ? "success" : "neutral"}
                          label={s.passes ? t("user.policy_passes") : t("user.policy_fails")}
                        />
                      </li>
                    ))}
                  </ul>
                </section>
              )}
            </SheetBody>
          </>
        )}
      </SheetPopup>
    </Sheet>
  );
}
