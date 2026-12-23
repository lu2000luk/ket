// A deploy request that is a pull request on the forge (14 §7.4, §8): its state, the reviews and which of them count
// in Ket, Ket's checks, and merge or close from here.

import { useQueryClient } from "@tanstack/react-query";
import {
  Check,
  CircleAlert,
  ExternalLink,
  GitMerge,
  GitPullRequest,
  TriangleAlert,
  X,
} from "lucide-react";
import { useState } from "react";
import { MemberAvatar } from "@/components/member-avatar";
import { useScope } from "@/components/scripts/parts";
import { Ago } from "@/components/settings/kit";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { ActionMenu, copyAction } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Disclosure } from "@/components/ui/disclosure";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { invalidateOp, useOpMutation, useOpQuery } from "@/lib/api";
import type { ForgePull } from "@/lib/forges";
import { type MessageKey, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

type Method = "merge" | "squash" | "rebase";

/** The pull request of deploy request `requestId`; most have none. */
export function useRequestPull(requestId: string) {
  const { project } = useScope();
  const q = useOpQuery<Out<"forge_pull_requests.list">>("forge_pull_requests.list", {
    project_id: project.id,
    deploy_request_id: requestId,
    limit: 1,
  });
  return { pull: q.data?.pull_requests?.[0], isPending: q.isPending };
}

const STATE: Record<string, Tone> = {
  open: "success",
  draft: "neutral",
  merged: "brand",
  closed: "error",
};

export function PullRequest({ pr }: { pr: ForgePull }) {
  const { org, project } = useScope();
  const qc = useQueryClient();
  const [asking, setAsking] = useState(false);
  // GitLab knows merge and squash; what the repository allows, the forge says when it refuses
  const [method, setMethod] = useState<Method | null>(null);
  const done = (message: string) => ({
    onSuccess: () => {
      setAsking(false);
      toast.success(message);
      void invalidateOp(qc, "deploy_requests.get");
    },
  });
  const merge = useOpMutation("forge_pull_requests.merge", done(t("pr.merged")));
  const close = useOpMutation("forge_pull_requests.close", {
    ...done(t("pr.closed")),
    onError: (e) => toast.error(e),
  });
  const input = { project_id: project.id, id: pr.id };
  const state = pr.state === "open" && pr.draft ? "draft" : (pr.state ?? "open");
  const writes = pr.state === "open" && can(project, "scripts:write");
  const number = pr.number ?? 0;
  const target = pr.target_branch ?? "";
  // what speaks against merging, said again where it is decided
  const checks = (pr.checks ?? []).filter((c) => c.state !== "success");
  const reviews = pr.approvals ?? [];
  const against = reviews.filter((a) => a.state === "changes_requested").map((a) => a.user);
  const concerns = [
    checks.length > 0 &&
      t("pr.merge_checks", {
        checks: checks
          .map((c) => `${t(`pr.check_${c.name}` as MessageKey)}${c.text ? ` (${c.text})` : ""}`)
          .join(", "),
      }),
    against.length > 0 && t("pr.merge_changes", { users: against.join(", ") }),
    !reviews.some((a) => a.state === "approved" && a.counts !== false) && t("pr.merge_unapproved"),
  ].filter((c): c is string => !!c);
  return (
    <Card>
      <CardHeader className="flex flex-row flex-wrap items-center gap-2">
        <CardTitle className="flex min-w-0 items-center gap-2">
          <GitPullRequest aria-hidden className="size-4 shrink-0 text-muted-foreground" />
          {t("pr.title")}
          <span className="text-muted-foreground tabular-nums">#{number}</span>
        </CardTitle>
        <StatusBadge tone={STATE[state]} label={t(`pr.state_${state}` as MessageKey)} />
        <span className="ms-auto flex items-center gap-2">
          {writes && !pr.draft && (
            <Button
              size="sm"
              variant={checks.length + against.length > 0 ? "outline" : "default"}
              onClick={() => setAsking(true)}
            >
              <GitMerge aria-hidden />
              {t("pr.merge")}
            </Button>
          )}
          <ActionMenu
            size="icon-sm"
            actions={[
              !!pr.url && {
                id: "open",
                label: t("pr.open"),
                icon: <ExternalLink aria-hidden />,
                href: pr.url,
                newTab: true,
              },
              !!pr.url && copyAction("copy-url", t("pr.copy"), pr.url),
              writes && {
                id: "close",
                label: t("pr.close"),
                icon: <X aria-hidden />,
                destructive: true,
                confirm: {
                  title: t("pr.close_title", { number }),
                  description: t("pr.close_body"),
                },
                onSelect: () => close.mutateAsync(input),
              },
            ]}
          />
        </span>
      </CardHeader>
      <CardPanel className="flex flex-col gap-4">
        <div className="flex min-w-0 flex-col gap-0.5">
          {pr.url ? (
            <a
              href={pr.url}
              target="_blank"
              rel="noreferrer"
              className="w-fit max-w-full truncate rounded-sm font-medium text-body underline-offset-4 outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
            >
              {pr.title}
            </a>
          ) : (
            <span className="font-medium text-body">{pr.title}</span>
          )}
          <span className="break-words text-meta text-muted-foreground">
            {pr.author && `${pr.author} · `}
            {t("pr.into", { source: pr.source_branch ?? "", target })}
          </span>
        </div>
        {pr.error && (
          <Alert variant="error">
            <CircleAlert aria-hidden />
            <AlertDescription className="text-foreground">{pr.error}</AlertDescription>
          </Alert>
        )}
        <div className="grid gap-x-8 gap-y-4 md:grid-cols-2">
          <section aria-label={t("pr.approvals")} className="flex min-w-0 flex-col gap-2">
            <h3 className="font-medium text-meta text-muted-foreground">{t("pr.approvals")}</h3>
            {(pr.approvals ?? []).length === 0 ? (
              <p className="text-body text-muted-foreground">{t("pr.no_approvals")}</p>
            ) : (
              <ul className="flex flex-col gap-2 text-body">
                {(pr.approvals ?? []).map((a) => (
                  <li
                    key={a.user}
                    className="grid min-w-0 grid-cols-[auto_minmax(0,1fr)] items-start gap-x-2"
                  >
                    {a.state === "approved" ? (
                      <Check aria-hidden className="mt-0.5 size-4 text-success-foreground" />
                    ) : (
                      <X aria-hidden className="mt-0.5 size-4 text-destructive-foreground" />
                    )}
                    <span className="flex min-w-0 items-center gap-2">
                      <span className="min-w-0 truncate">{a.user}</span>
                      {a.member_id && <MemberAvatar org={org} id={a.member_id} />}
                    </span>
                    <span className="col-start-2 text-meta text-muted-foreground">
                      {t(a.state === "approved" ? "pr.approved" : "pr.changes_requested")}
                      {a.at && (
                        <>
                          {" · "}
                          <Ago at={a.at} />
                        </>
                      )}
                      {!a.member_id && ` · ${t("pr.unknown_member")}`}
                    </span>
                    {a.counts === false && a.why && (
                      <span className="col-start-2 text-meta text-warning-foreground">
                        {t("pr.not_counted", { why: a.why })}
                      </span>
                    )}
                  </li>
                ))}
              </ul>
            )}
          </section>
          <section aria-label={t("pr.checks")} className="flex min-w-0 flex-col gap-2">
            <h3 className="font-medium text-meta text-muted-foreground">{t("pr.checks")}</h3>
            {(pr.checks ?? []).length === 0 ? (
              <p className="text-body text-muted-foreground">{t("pr.no_checks")}</p>
            ) : (
              <ul className="flex flex-col gap-2 text-body">
                {(pr.checks ?? []).map((c) => {
                  const head = (
                    <span className="flex min-w-0 items-center gap-2">
                      {c.state === "success" ? (
                        <Check aria-hidden className="size-4 shrink-0 text-success-foreground" />
                      ) : (
                        <X aria-hidden className="size-4 shrink-0 text-destructive-foreground" />
                      )}
                      <span className="text-foreground">
                        {t(`pr.check_${c.name}` as MessageKey)}
                      </span>
                      <span className="min-w-0 truncate font-normal text-muted-foreground">
                        {c.text}
                      </span>
                    </span>
                  );
                  return (
                    <li key={c.name}>
                      {(c.lines ?? []).length > 0 ? (
                        <Disclosure title={head}>
                          <pre className="overflow-auto whitespace-pre-wrap rounded-lg border bg-muted p-2 font-mono text-mono">
                            {(c.lines ?? []).join("\n")}
                          </pre>
                        </Disclosure>
                      ) : (
                        head
                      )}
                    </li>
                  );
                })}
              </ul>
            )}
          </section>
        </div>
      </CardPanel>
      <ConfirmDialog
        open={asking}
        onOpenChange={(o) => {
          setAsking(o);
          merge.reset();
        }}
        keepOpen
        destructive={false}
        title={t("pr.merge_title", { number })}
        description={t("pr.merge_body", { target })}
        confirmLabel={t("pr.merge")}
        pending={merge.isPending}
        error={merge.error}
        extra={
          <div className="flex flex-col gap-2 pb-3">
            {concerns.length > 0 && (
              <Alert variant="warning" className="mb-2">
                <TriangleAlert aria-hidden />
                <AlertDescription className="gap-1 text-foreground">
                  {concerns.map((c) => (
                    <span key={c}>{c}</span>
                  ))}
                </AlertDescription>
              </Alert>
            )}
            <span className="text-meta text-muted-foreground">{t("pr.how")}</span>
            <SegmentedControl role="group" aria-label={t("pr.how")} className="w-fit">
              {(["merge", "squash", "rebase"] as const).map((m) => (
                <SegmentedControlItem
                  key={m}
                  aria-pressed={method === m}
                  data-pressed={method === m ? "" : undefined}
                  onClick={() => setMethod(method === m ? null : m)}
                >
                  {t(`pr.method_${m}`)}
                </SegmentedControlItem>
              ))}
            </SegmentedControl>
          </div>
        }
        onConfirm={() => merge.mutate({ ...input, ...(method ? { method } : {}) })}
      />
    </Card>
  );
}
