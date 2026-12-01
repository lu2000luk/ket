// Change requests of this flag on a protected env (01 §4.5, 05 §18): saves of a member, key, script or agent stored
// for a second member to approve. Each one's Op, requester, age and the call it holds; approve (optionally forcing
// it over a newer flag state) or reject with a reason.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { DiffView } from "@/components/flags/diff-view";
import { useFlag } from "@/components/flags/use-flag";
import { Panel, Section } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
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
import { Field, FieldLabel } from "@/components/ui/field";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { invalidateOp, useOpMutation } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey/approvals")({
  component: Approvals,
});

export interface ApprovalRequest {
  id: string;
  op: string;
  subject: string | null;
  params: Record<string, unknown>;
  status: "pending" | "applied" | "rejected" | "failed" | "expired";
  comment: string | null;
  requested_by: string;
  requested_kind: string;
  decided_by: string | null;
  decided_at: string | null;
  reason: string | null;
  error: { code?: string; message?: string } | null;
  expires_at: string;
  created_at: string;
}

const TONE = {
  pending: "warning",
  applied: "success",
  rejected: "error",
  failed: "error",
  expired: "neutral",
} as const;

// the call's own fields, without its address
const callFields = (p: Record<string, unknown>) =>
  Object.fromEntries(
    Object.entries(p).filter(
      ([k]) => !["env_id", "key", "project_id", "expected_version"].includes(k),
    ),
  );

function Approvals() {
  const { project, env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const [view, setView] = useState<"pending" | "all">("pending");
  const [open, setOpen] = useState<ApprovalRequest | null>(null);
  const q = useOpPages<{ approval_requests: ApprovalRequest[]; next?: string | null }>(
    "approval_requests.list",
    {
      env_id: env.id,
      subject: flagKey,
      limit: 100,
      ...(view === "pending" ? { status: "pending" } : {}),
    },
  );
  const rows = q.data?.pages.flatMap((p) => p.approval_requests ?? []) ?? [];

  const columns: Column<ApprovalRequest>[] = [
    {
      id: "change",
      header: t("flags.approval_change"),
      title: (r) => r.op,
      cell: (r) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{t("flags.approval_op", { op: r.op })}</span>
          {r.comment && (
            <span className="truncate text-meta text-muted-foreground" title={r.comment}>
              {r.comment}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "status",
      header: t("flags.status"),
      cell: (r) => (
        <StatusBadge tone={TONE[r.status]} label={t(`flags.approval_${r.status}` as MessageKey)} />
      ),
    },
    {
      id: "by",
      header: t("flags.approval_by"),
      title: (r) => r.requested_by,
      cell: (r) => (
        <span className="truncate text-mono text-muted-foreground">
          {r.requested_kind}:{r.requested_by}
        </span>
      ),
    },
    {
      id: "age",
      header: t("flags.approval_requested"),
      cell: (r) => (
        <time dateTime={r.created_at} title={formatDateTime(r.created_at)}>
          {formatAgo(r.created_at)}
        </time>
      ),
    },
    {
      id: "expires",
      header: t("flags.approval_expires"),
      defaultHidden: view === "all",
      cell: (r) =>
        r.status === "pending" ? (
          <time dateTime={r.expires_at} title={formatDateTime(r.expires_at)}>
            {formatAgo(r.expires_at)}
          </time>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
  ];

  return (
    <Section
      title={t("flags.approvals_title")}
      description={t("flags.approvals_help", { env: env.name })}
    >
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="flag-approvals"
          label={t("flags.approvals_title")}
          columns={columns}
          rows={q.isPending ? undefined : rows}
          paging={q}
          rowKey={(r) => r.id}
          loading={q.isPending}
          onOpen={setOpen}
          toolbar={
            <Tabs value={view} onValueChange={(v) => setView(v as "pending" | "all")}>
              <TabsList aria-label={t("flags.approvals_view")}>
                <TabsTab value="pending">{t("flags.approvals_pending")}</TabsTab>
                <TabsTab value="all">{t("flags.approvals_all")}</TabsTab>
              </TabsList>
            </Tabs>
          }
          empty={
            <EmptyState
              title={view === "pending" ? t("flags.approvals_none") : t("flags.approvals_none_all")}
              description={t("flags.approvals_none_body")}
            />
          }
        />
      )}
      {open && (
        <Decide
          request={open}
          canDecide={can(project, "flags:write")}
          onOpenChange={(o) => !o && setOpen(null)}
        />
      )}
    </Section>
  );
}

function Decide({
  request: r,
  canDecide,
  onOpenChange,
}: {
  request: ApprovalRequest;
  canDecide: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const { env, me } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  // the live flag state is the "now" side of the diff
  const flag = useFlag(env.id, flagKey);
  const qc = useQueryClient();
  const [reason, setReason] = useState("");
  const [force, setForce] = useState(false);
  const done = (msg: MessageKey) => () => {
    // the approved call changed the flag: its own queries refetch too
    void invalidateOp(qc, "flags.get", { env_id: env.id });
    toast.success(t(msg));
    onOpenChange(false);
  };
  const approve = useOpMutation("approval_requests.approve", {
    onSuccess: done("flags.approval_approved"),
  });
  const reject = useOpMutation("approval_requests.reject", {
    onSuccess: done("flags.approval_rejected_done"),
  });
  const pending = r.status === "pending";
  // the server refuses self-approval; the requester may only withdraw
  const own = r.requested_by === me.member.id;
  const now = (flag.data ?? {}) as Record<string, unknown>;
  const fields = callFields(r.params);
  const ref = {
    env_id: env.id,
    id: r.id,
    ...(reason.trim() ? { reason: reason.trim() } : {}),
  };

  return (
    <Dialog open onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-xl">
        <DialogHeader>
          <DialogTitle>{t("flags.approval_op", { op: r.op })}</DialogTitle>
          <DialogDescription>
            {t("flags.approval_from", {
              who: `${r.requested_kind}:${r.requested_by}`,
              when: formatDateTime(r.created_at),
            })}
          </DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <div className="flex flex-wrap items-center gap-2">
            <StatusBadge
              tone={TONE[r.status]}
              label={t(`flags.approval_${r.status}` as MessageKey)}
            />
            {r.decided_by && (
              <span className="text-meta text-muted-foreground">
                {t("flags.approval_decided", {
                  who: r.decided_by,
                  when: r.decided_at ? formatDateTime(r.decided_at) : "—",
                })}
              </span>
            )}
          </div>
          {r.comment && <p className="text-body">{r.comment}</p>}
          <Panel>
            <DiffView
              changes={Object.fromEntries(
                Object.entries(fields).map(([k, v]) => [k, [now[k] ?? null, v]]),
              )}
              label={t("flags.approval_call")}
              fromLabel={t("flags.approval_now")}
              toLabel={t("flags.approval_requested_value")}
            />
          </Panel>
          {r.reason && (
            <p className="text-meta text-muted-foreground">
              {t("flags.approval_reason", { reason: r.reason })}
            </p>
          )}
          {r.error?.message && (
            <p className="text-destructive-foreground text-meta">{r.error.message}</p>
          )}
          {pending && own && (
            <p className="text-meta text-muted-foreground">{t("flags.approval_own")}</p>
          )}
          {pending && (canDecide || own) && (
            <Field>
              <FieldLabel>
                {t("flags.approval_reason_label")}{" "}
                <span className="text-muted-foreground">{t("flags.optional")}</span>
              </FieldLabel>
              <Textarea rows={2} value={reason} onChange={(e) => setReason(e.target.value)} />
            </Field>
          )}
          {pending && canDecide && !own && (
            <Label className="flex items-start gap-3">
              <Switch checked={force} onCheckedChange={setForce} />
              <span className="flex flex-col">
                <span>{t("flags.approval_force")}</span>
                <span className="font-normal text-meta text-muted-foreground">
                  {t("flags.approval_force_help")}
                </span>
              </span>
            </Label>
          )}
          {(approve.isError || reject.isError) && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {errorMessage(approve.error ?? reject.error)}
            </p>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.close")}</DialogClose>
          {pending && (canDecide || own) && (
            <Button
              variant="destructive-outline"
              loading={reject.isPending}
              onClick={() => reject.mutate(ref)}
            >
              {own ? t("requests.withdraw") : t("flags.approval_reject")}
            </Button>
          )}
          {pending && canDecide && !own && (
            <Button
              loading={approve.isPending}
              onClick={() => approve.mutate({ ...ref, ...(force ? { force: true } : {}) })}
            >
              {t("flags.approval_approve")}
            </Button>
          )}
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
