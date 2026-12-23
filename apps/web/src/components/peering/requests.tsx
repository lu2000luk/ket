// The peering inbox (21 §8.3, §16): other Ket instances that ask for data. Each request shows its code large, the end
// masked, and what it wants; approving opens the scope as a diff, where every asked-for part can be struck out (an
// approval only narrows), and asks for the end of the code, which only the other admin can read out. The instance takes requests only while opened.
import { Link } from "@tanstack/react-router";
import { Check, Inbox, X } from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { ErrorFix } from "@/components/error-fix";
import { Ago, Section, SettingsPage } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { type ActionList, ActionMenu, ContextMenu, copyAction } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import {
  Sheet,
  SheetBody,
  SheetClose,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatDateTime, formatUnit, t } from "@/lib/i18n";
import { can, type MeOrg } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { lastGroup, PairingCode, typedEnd } from "./code";
import { sharingBase, sharingTabs } from "./shares";
import { envOptions, kindName, type PeeringRequest, scopeNames, type WantedScope } from "./types";

type Settings = {
  requests: "off" | "window" | "on";
  window_until: string | null;
  window_s: number;
};

const DAY = 86_400;

/** "30 days", "12 hours" or "No end". */
export const durationText = (s: number | null) =>
  s === null
    ? t("ks.never")
    : s >= DAY
      ? formatUnit(Math.round(s / DAY), "day")
      : formatUnit(Math.max(1, Math.round(s / 3600)), "hour");

/** What a scope asks for as label and items, the parts it leaves out left out. */
export function wanted(s: WantedScope): { key: string; label: string; items: string[] }[] {
  const listed = (v: "*" | string[] | null | undefined, all: string) =>
    v == null || v === "*" ? [all] : v;
  return [
    { key: "projects", label: t("ks.projects"), items: listed(s.projects, t("ks.all_projects")) },
    { key: "envs", label: t("ks.envs"), items: listed(s.envs, t("ks.all_envs")) },
    { key: "data_kinds", label: t("ks.data"), items: (s.data_kinds ?? []).map(kindName) },
    { key: "mode", label: t("ks.mode"), items: [t(`ks.mode.${s.mode ?? "read"}`)] },
    { key: "ops", label: t("ks.ops"), items: s.ops ?? [t("ks.ops_auto")] },
    { key: "push", label: t("ks.push"), items: (s.push ?? []).map(kindName) },
    { key: "duration", label: t("kp.lasts"), items: [durationText(s.duration_s ?? null)] },
  ].filter((x) => x.items.length > 0);
}

export function RequestsPage({ org }: { org: MeOrg }) {
  const owner = can(org, "instance:admin");
  const input = { org_id: org.id };
  const settings = useOpQuery<Settings>("peering_settings.get", input, {
    enabled: owner,
    // an open window closes by itself
    refetchInterval: (q) => (q.state.data?.requests === "window" ? 15_000 : false),
  });
  const pending = useOpPages<{ requests: PeeringRequest[]; next: string | null }>(
    "peering_requests.list",
    { ...input, status: "pending", limit: 100 },
    { refetchInterval: 5000 },
  );
  const all = useOpPages<{ requests: PeeringRequest[]; next: string | null }>(
    "peering_requests.list",
    { ...input, limit: 50 },
  );
  const [approving, setApproving] = useState<PeeringRequest | null>(null);
  const [rejecting, setRejecting] = useState<PeeringRequest | null>(null);
  const [reason, setReason] = useState("");
  const open = useOpMutation<Settings>("peering_settings.update", {
    onError: (e) => toast.error(e),
  });
  const reject = useOpMutation<PeeringRequest>("peering_requests.reject", {
    onSuccess: () => {
      setRejecting(null);
      toast.success(t("kp.rejected"));
    },
  });
  const waiting = pending.data?.pages.flatMap((p) => p.requests) ?? [];
  const past =
    all.data?.pages.flatMap((p) => p.requests).filter((r) => r.status !== "pending") ?? [];
  const askReject = (r: PeeringRequest) => {
    reject.reset();
    setReason("");
    setRejecting(r);
  };
  const actionsOf = (r: PeeringRequest): ActionList => [
    {
      id: "approve",
      label: t("kp.review"),
      icon: <Check aria-hidden />,
      onSelect: () => setApproving(r),
    },
    copyAction("url", t("kp.copy_url"), r.requester.url),
    {
      id: "reject",
      label: t("kp.reject"),
      icon: <X aria-hidden />,
      destructive: true,
      confirm: "dialog",
      onSelect: () => askReject(r),
    },
  ];
  const s = settings.data;
  const columns: Column<PeeringRequest>[] = [
    {
      id: "from",
      header: t("kp.from"),
      className: "min-w-44",
      title: (r) => r.requester.url,
      cell: (r) => <span className="truncate font-medium">{r.requester.name}</span>,
    },
    {
      id: "status",
      header: t("ks.status"),
      cell: (r) => (
        <StatusBadge
          status={r.status}
          tone={r.status === "claimed" ? "success" : r.status === "expired" ? "neutral" : undefined}
          label={t(`kp.status.${r.status}`)}
        />
      ),
    },
    {
      id: "reason",
      header: t("kp.reason"),
      className: "max-w-64 max-lg:hidden",
      title: (r) => r.reason ?? undefined,
      cell: (r) => <span className="truncate text-muted-foreground">{r.reason ?? "—"}</span>,
    },
    {
      id: "share",
      header: t("ks.share"),
      cell: (r) =>
        r.share_id ? (
          <Link
            to={`${sharingBase(org)}/${r.share_id}` as "/"}
            className="rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
          >
            {t("kp.open_share")}
          </Link>
        ) : (
          "—"
        ),
    },
    { id: "at", header: t("kp.decided"), cell: (r) => <Ago at={r.decided_at ?? r.expires_at} /> },
  ];
  return (
    <SettingsPage
      title={t("nav.ket_shares")}
      tabs={sharingTabs(org, waiting.length)}
      actions={
        s ? (
          <span className="flex items-center gap-2">
            <span className="text-meta text-muted-foreground tabular-nums">
              {s.requests === "window" && s.window_until
                ? t("kp.open_until", { at: formatDateTime(s.window_until) })
                : t("kp.accept")}
            </span>
            <Choice
              label={t("kp.accept")}
              value={open.isPending ? String(open.variables?.requests) : s.requests}
              options={[
                { value: "off", label: t("kp.accept.off") },
                {
                  value: "window",
                  label: t("kp.accept.window", { n: Math.round(s.window_s / 60) }),
                },
                { value: "on", label: t("kp.accept.on") },
              ]}
              onChange={(requests) => open.mutate({ ...input, requests })}
            />
          </span>
        ) : (
          owner && settings.isPending && <Skeleton className="h-8 w-72" />
        )
      }
    >
      {pending.isError && !pending.data ? (
        <QueryError error={pending.error} retry={() => pending.refetch()} className="" />
      ) : pending.isPending ? (
        <Skeleton className="h-40 w-full rounded-xl" />
      ) : waiting.length === 0 ? (
        <EmptyState
          level={2}
          icon={<Inbox aria-hidden />}
          title={t("kp.none")}
          description={s?.requests === "off" ? t("kp.none_off") : t("kp.none_open")}
        />
      ) : (
        <ul className="grid gap-4 xl:grid-cols-2">
          {waiting.map((r) => (
            <ContextMenu
              key={r.id}
              render={<li />}
              actions={actionsOf(r)}
              className="flex min-w-0 flex-col gap-4 rounded-xl border bg-card p-4"
            >
              <div className="flex min-w-0 items-start justify-between gap-3">
                <div className="flex min-w-0 flex-col gap-0.5">
                  <h2 className="truncate text-section">{r.requester.name}</h2>
                  <p className="truncate text-meta text-muted-foreground" title={r.requester.url}>
                    {r.requester.url}
                    {r.requester.ip && ` · ${r.requester.ip}`} · <Ago at={r.created_at} />
                  </p>
                </div>
                <ActionMenu
                  label={t("ks.actions_named", { name: r.requester.name })}
                  actions={actionsOf(r)}
                />
              </div>
              <PairingCode code={r.code} hideEnd />
              <Wanted scope={r.requested} />
              <div className="mt-auto flex justify-end gap-2">
                <Button size="sm" variant="outline" onClick={() => askReject(r)}>
                  {t("kp.reject")}
                </Button>
                <Button size="sm" variant="outline" onClick={() => setApproving(r)}>
                  {t("kp.review")}
                </Button>
              </div>
            </ContextMenu>
          ))}
        </ul>
      )}
      {past.length > 0 && (
        <Section title={t("kp.past")} variant="bare">
          <DataGrid
            id="peering-requests"
            label={t("kp.past")}
            columns={columns}
            rows={past}
            paging={all}
            controls={false}
            rowKey={(r) => r.id}
          />
        </Section>
      )}
      <Sheet open={approving !== null} onOpenChange={(o) => !o && setApproving(null)}>
        <SheetPopup className="[--sheet-w:42rem]">
          {approving && (
            <ApproveForm org={org} request={approving} onDone={() => setApproving(null)} />
          )}
        </SheetPopup>
      </Sheet>
      <ConfirmDialog
        open={rejecting !== null}
        onOpenChange={(o) => !o && setRejecting(null)}
        title={t("kp.reject_title", { name: rejecting?.requester.name ?? "" })}
        description={t("kp.reject_body")}
        confirmLabel={t("kp.reject")}
        keepOpen
        pending={reject.isPending}
        error={reject.error}
        extra={
          <Input
            aria-label={t("kp.reason")}
            placeholder={t("kp.reason_hint")}
            maxLength={200}
            value={reason}
            onChange={(e) => setReason(e.target.value)}
          />
        }
        onConfirm={() =>
          rejecting &&
          reject.mutate({
            ...input,
            request_id: rejecting.id,
            ...(reason.trim() ? { reason: reason.trim() } : {}),
          })
        }
      />
    </SettingsPage>
  );
}

export function Wanted({ scope }: { scope: WantedScope }) {
  return (
    <dl className="grid grid-cols-[minmax(6rem,max-content)_minmax(0,1fr)] gap-x-6 gap-y-1.5 text-body">
      {wanted(scope).map((w) => (
        <div key={w.key} className="contents">
          <dt className="text-muted-foreground">{w.label}</dt>
          <dd className="min-w-0 break-words">{w.items.join(", ")}</dd>
        </div>
      ))}
    </dl>
  );
}

/** One asked-for list: each item is granted until it is pressed, then struck out. */
function Narrow({
  label,
  items,
  value,
  onChange,
}: {
  label: string;
  items: { value: string; label: string; disabled?: boolean }[];
  value: string[];
  onChange: (v: string[]) => void;
}) {
  return (
    <DiffRow label={label}>
      <div className="flex flex-wrap gap-1.5">
        {items.map((i) => {
          const on = value.includes(i.value);
          return (
            <button
              key={i.value}
              type="button"
              aria-pressed={on}
              disabled={i.disabled}
              onClick={() =>
                onChange(on ? value.filter((v) => v !== i.value) : [...value, i.value])
              }
              className={cn(
                "press inline-flex h-7 max-w-full items-center gap-1 rounded-full border ps-2 pe-3 font-medium text-meta outline-none transition-colors focus-visible:ring-2 focus-visible:ring-ring disabled:opacity-50",
                on
                  ? "border-success/40 bg-success/8 text-success-foreground"
                  : "text-muted-foreground line-through",
              )}
            >
              {on ? (
                <Check aria-hidden className="size-3.5 shrink-0" />
              ) : (
                <X aria-hidden className="size-3.5 shrink-0" />
              )}
              <span className="truncate">{i.label}</span>
            </button>
          );
        })}
      </div>
    </DiffRow>
  );
}

function DiffRow({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="grid gap-x-4 gap-y-1.5 py-3 first:pt-0 last:pb-0 sm:grid-cols-[8rem_minmax(0,1fr)]">
      <span className="pt-1 text-body text-muted-foreground">{label}</span>
      <div className="flex min-w-0 flex-col gap-2">{children}</div>
    </div>
  );
}

function ApproveForm({
  org,
  request: r,
  onDone,
}: {
  org: MeOrg;
  request: PeeringRequest;
  onDone: () => void;
}) {
  const q = useOpQuery<{
    request: PeeringRequest;
    in_org: { projects: string[]; envs: string[]; unknown: string[] };
  }>("peering_requests.get", { org_id: org.id, request_id: r.id });
  const here = q.data?.in_org;
  const want = r.requested;
  const everyProject = want.projects == null || want.projects === "*";
  const everyEnv = want.envs == null || want.envs === "*";
  const [code, setCode] = useState("");
  const [projects, setProjects] = useState<string[] | null>(null);
  const [pickedEnvs, setEnvs] = useState<string[] | null>(null);
  const [kinds, setKinds] = useState(want.data_kinds ?? []);
  const [mode, setMode] = useState(want.mode ?? "read");
  const [ops, setOps] = useState(want.ops);
  const [push, setPush] = useState<Record<string, string>>({});
  const [days, setDays] = useState("asked");
  const approve = useOpMutation<unknown>("peering_requests.approve", {
    onSuccess: () => {
      onDone();
      toast.success(t("kp.approved", { name: r.requester.name }));
    },
  });
  const options = envOptions(org);
  const matches = typedEnd(code) === lastGroup(r.code);
  // the environments of a struck-out project go with it, and come back with it
  const reachable = envOptions(org, projects ?? "*").map((o) => o.value);
  const wantedEnvs = pickedEnvs ?? (everyEnv ? null : (here?.envs ?? null));
  const leftEnvs = wantedEnvs?.filter((e) => reachable.includes(e)) ?? null;
  const envs = everyEnv && leftEnvs?.length === 0 ? null : leftEnvs;
  const narrowed = envs !== null && (pickedEnvs !== null || envs.length < (here?.envs.length ?? 0));
  const submit = (e: FormEvent) => {
    e.preventDefault();
    approve.mutate({
      org_id: org.id,
      request_id: r.id,
      code: typedEnd(code),
      ...(projects ? { projects } : {}),
      ...(narrowed ? { envs } : {}),
      data_kinds: kinds,
      mode,
      ...(ops && ops !== want.ops ? { ops } : {}),
      push: Object.fromEntries(
        Object.entries(push)
          .filter(([, v]) => v)
          .map(([k, env_id]) => [k, { env_id }]),
      ),
      ...(days !== "asked"
        ? { expires_at: new Date(Date.now() + Number(days) * DAY * 1000).toISOString() }
        : {}),
    });
  };
  const lasts = want.duration_s ? want.duration_s / DAY : Number.POSITIVE_INFINITY;
  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <SheetHeader>
        <SheetTitle>{t("kp.review_title", { name: r.requester.name })}</SheetTitle>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-6">
        <div className="flex flex-col gap-3 rounded-xl border bg-muted/40 p-4">
          <PairingCode code={r.code} hideEnd />
          <Field>
            <FieldLabel>{t("kp.type_code")}</FieldLabel>
            <Input
              required
              autoComplete="off"
              autoCapitalize="characters"
              spellCheck={false}
              maxLength={24}
              className="w-40 font-mono uppercase"
              value={code}
              aria-invalid={code.trim().length >= 4 && !matches ? true : undefined}
              onChange={(e) => setCode(e.target.value)}
            />
            <FieldDescription
              className={cn(
                "min-h-4",
                code.trim().length >= 4 && !matches && "text-destructive-foreground",
              )}
            >
              {code.trim().length >= 4 && !matches ? t("kp.code_wrong") : t("kp.type_code_help")}
            </FieldDescription>
          </Field>
        </div>
        {(here?.unknown.length ?? 0) > 0 && (
          <Alert variant="warning">
            <AlertDescription>
              {t("kp.unknown", { names: here?.unknown.join(", ") ?? "" })}
            </AlertDescription>
          </Alert>
        )}
        {q.isError && <QueryError error={q.error} retry={() => q.refetch()} className="" />}
        <section aria-label={t("kp.grant")} className="flex flex-col">
          <h3 className="mb-3 text-section">{t("kp.grant")}</h3>
          <div className="flex flex-col divide-y">
            {everyProject ? (
              <DiffRow label={t("ks.projects")}>
                <Picker
                  multiple
                  chips
                  label={t("ks.projects")}
                  placeholder={t("ks.all_projects")}
                  value={projects ?? []}
                  options={org.projects.map((p) => ({ value: p.id, label: p.name }))}
                  onChange={(v) => setProjects(v.length ? v : null)}
                />
              </DiffRow>
            ) : (
              <Narrow
                label={t("ks.projects")}
                items={(here?.projects ?? []).map((id) => ({
                  value: id,
                  label: scopeNames(org, "projects", [id]),
                }))}
                value={projects ?? here?.projects ?? []}
                onChange={setProjects}
              />
            )}
            {everyEnv ? (
              <DiffRow label={t("ks.envs")}>
                <Picker
                  multiple
                  chips
                  label={t("ks.envs")}
                  placeholder={t("ks.all_envs")}
                  value={envs ?? []}
                  options={envOptions(org, projects ?? here?.projects ?? "*")}
                  onChange={(v) => setEnvs(v.length ? v : null)}
                />
              </DiffRow>
            ) : (
              <Narrow
                label={t("ks.envs")}
                items={(here?.envs ?? []).map((id) => ({
                  value: id,
                  label: scopeNames(org, "envs", [id]),
                  disabled: !reachable.includes(id),
                }))}
                value={envs ?? []}
                onChange={setEnvs}
              />
            )}
            <Narrow
              label={t("ks.data")}
              items={(want.data_kinds ?? []).map((k) => ({ value: k, label: kindName(k) }))}
              value={kinds}
              onChange={setKinds}
            />
            {want.mode === "read_write" ? (
              <Narrow
                label={t("ks.mode")}
                items={[
                  { value: "read", label: t("ks.mode.read") },
                  { value: "read_write", label: t("kp.writes") },
                ]}
                value={mode === "read_write" ? ["read", "read_write"] : ["read"]}
                // reading is what a share is: only the writing can be struck out
                onChange={(v) => setMode(v.includes("read_write") ? "read_write" : "read")}
              />
            ) : (
              <DiffRow label={t("ks.mode")}>
                <span className="pt-1 text-body">{t("ks.mode.read")}</span>
              </DiffRow>
            )}
            {want.ops && (
              <Narrow
                label={t("ks.ops")}
                items={want.ops.map((o) => ({ value: o, label: o }))}
                value={ops ?? []}
                onChange={setOps}
              />
            )}
            {(want.push ?? []).length > 0 && (
              <DiffRow label={t("ks.push")}>
                {(want.push ?? []).map((k) => (
                  <div key={k} className="grid grid-cols-[6rem_minmax(0,1fr)] items-center gap-2">
                    <span
                      className={cn("text-body", !push[k] && "text-muted-foreground line-through")}
                    >
                      {kindName(k)}
                    </span>
                    <Choice
                      label={t("ks.push_into", { kind: kindName(k) })}
                      className="w-full"
                      value={push[k] ?? ""}
                      options={[
                        { value: "", label: t("kp.push_no") },
                        ...options.map((o) => ({
                          value: o.value,
                          label: `${o.group} / ${o.label}`,
                        })),
                      ]}
                      onChange={(v) => setPush({ ...push, [k]: v })}
                    />
                  </div>
                ))}
              </DiffRow>
            )}
            <DiffRow label={t("kp.lasts")}>
              <Choice
                label={t("kp.lasts")}
                className="w-full sm:w-56"
                value={days}
                options={[
                  { value: "asked", label: durationText(want.duration_s ?? null) },
                  ...[7, 30, 90, 365]
                    .filter((n) => n < lasts)
                    .map((n) => ({ value: String(n), label: formatUnit(n, "day") })),
                ]}
                onChange={setDays}
              />
            </DiffRow>
            <DiffRow label={t("ks.pii")}>
              <span className="pt-1 text-body">{t("ks.pii.masked")}</span>
            </DiffRow>
          </div>
        </section>
      </SheetBody>
      <SheetFooter>
        {!!approve.error && <ErrorFix error={approve.error} className="me-auto" />}
        <SheetClose render={<Button type="button" variant="outline" />}>
          {t("common.cancel")}
        </SheetClose>
        <Button
          type="submit"
          loading={approve.isPending}
          disabled={
            !matches ||
            !here ||
            ops?.length === 0 ||
            projects?.length === 0 ||
            (!everyEnv && envs?.length === 0)
          }
        >
          {t("kp.approve")}
        </Button>
      </SheetFooter>
    </form>
  );
}
