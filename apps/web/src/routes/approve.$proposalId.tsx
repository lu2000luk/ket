// `/approve/$proposalId?org=` (07 §4.7 path B/C, #109): an MCP client's confirmation-gated call waits here for a
// human. The link carries no credential: the member's session decides (`proposals.approve` / `proposals.reject`).
// Policy url/form: only the member it was made for approves; second_member: only someone else.
import { createFileRoute } from "@tanstack/react-router";
import { CircleAlert, CircleCheck, Info } from "lucide-react";
import { useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { JsonView, StatusBadge } from "@/components/settings/kit";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import {
  Card,
  CardDescription,
  CardFooter,
  CardHeader,
  CardPanel,
  CardTitle,
} from "@/components/ui/card";
import { Field, FieldLabel } from "@/components/ui/field";
import { Skeleton } from "@/components/ui/skeleton";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { requireMe } from "@/lib/guards";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import type { Proposal } from "@/lib/mcp";

export const Route = createFileRoute("/approve/$proposalId")({
  validateSearch: (s: Record<string, unknown>): { org?: string } =>
    typeof s.org === "string" ? { org: s.org } : {},
  beforeLoad: async ({ context, location }) => ({ me: await requireMe(context, location.href) }),
  head: () => ({ meta: [{ title: `${t("approve.page_title")} · Ket` }] }),
  component: ApprovePage,
});

function ApprovePage() {
  const { org } = Route.useSearch();
  return (
    <main className="flex min-h-screen items-start justify-center bg-muted/40 p-4 sm:items-center sm:p-6">
      <Card className="w-full max-w-lg">
        {org ? (
          <ProposalCard orgId={org} />
        ) : (
          <CardPanel>
            <Alert variant="error">
              <CircleAlert aria-hidden />
              <AlertDescription>{t("approve.missing_org")}</AlertDescription>
            </Alert>
          </CardPanel>
        )}
      </Card>
    </main>
  );
}

function ProposalCard({ orgId }: { orgId: string }) {
  const { proposalId } = Route.useParams();
  const { me } = Route.useRouteContext();
  const input = { org_id: orgId, id: proposalId };
  const q = useOpQuery<Proposal>("proposals.get", input, { retry: false });
  const [note, setNote] = useState("");
  const approve = useOpMutation<Proposal>("proposals.approve");
  const reject = useOpMutation<Proposal>("proposals.reject");
  const decided = approve.data ?? reject.data;
  const p = decided ?? q.data;

  if (q.isError)
    return (
      <CardPanel>
        <Alert variant="error">
          <CircleAlert aria-hidden />
          <AlertDescription>
            <ErrorFix error={q.error} className="text-sm" />
          </AlertDescription>
        </Alert>
      </CardPanel>
    );
  if (!p)
    return (
      <CardPanel
        className="flex flex-col gap-3"
        role="status"
        aria-busy="true"
        aria-label={t("state.loading")}
      >
        <Skeleton className="h-8 w-1/2" />
        <Skeleton className="h-40 w-full" />
      </CardPanel>
    );

  const mine = p.requested_for === me.member.id;
  const blocked =
    p.policy === "second_member"
      ? mine
        ? t("approve.second_member")
        : null
      : p.requested_for && !mine
        ? t("approve.not_yours")
        : null;
  const error = approve.error ?? reject.error;
  const env = me.orgs
    .flatMap((o) => o.projects)
    .flatMap((pr) => pr.environments.map((e) => ({ ...e, project: pr.name })))
    .find((e) => e.id === p.env_id);

  return (
    <>
      <CardHeader>
        <CardTitle>
          <h1>{t("approve.title")}</h1>
        </CardTitle>
        <CardDescription>{t("approve.lead")}</CardDescription>
      </CardHeader>
      <CardPanel className="flex flex-col gap-6">
        <dl className="grid grid-cols-[auto_1fr] gap-x-6 gap-y-2 text-sm">
          <dt className="text-muted-foreground">{t("approve.op")}</dt>
          <dd className="min-w-0 break-all font-mono text-xs leading-5">{p.op}</dd>
          <dt className="text-muted-foreground">{t("approve.where")}</dt>
          <dd className="min-w-0 break-words">
            {env
              ? `${env.project} · ${env.name} (${env.kind})`
              : (p.env_id ?? t("approve.org_wide"))}
          </dd>
          <dt className="text-muted-foreground">{t("approve.status")}</dt>
          <dd className="flex flex-wrap items-center gap-2">
            <StatusBadge status={p.status} />
            <span className="text-muted-foreground text-xs">
              {t(`approve.policy.${p.policy}` as MessageKey)}
            </span>
          </dd>
          {p.status === "pending" && (
            <>
              <dt className="text-muted-foreground">{t("approve.expires")}</dt>
              <dd>
                <time
                  dateTime={p.expires_at}
                  title={formatDateTime(p.expires_at)}
                  className="tabular-nums"
                >
                  {formatAgo(p.expires_at)}
                </time>
              </dd>
            </>
          )}
        </dl>
        <Labeled label={t("approve.input")} value={p.input} />
        {p.dry_run && Object.keys(p.dry_run).length > 0 && (
          <Labeled label={t("approve.dry_run")} value={p.dry_run} />
        )}

        {decided?.status === "approved" && (
          <Alert variant="success">
            <CircleCheck aria-hidden />
            <AlertDescription>{t("approve.approved")}</AlertDescription>
          </Alert>
        )}
        {decided?.status === "rejected" && (
          <Alert variant="info">
            <Info aria-hidden />
            <AlertDescription>{t("approve.rejected")}</AlertDescription>
          </Alert>
        )}
        {!decided && p.status !== "pending" && (
          <Alert variant="info">
            <Info aria-hidden />
            <AlertDescription>{t("approve.decided", { status: p.status })}</AlertDescription>
          </Alert>
        )}
        {error && (
          <Alert variant="error">
            <CircleAlert aria-hidden />
            <AlertDescription>
              <ErrorFix error={error} className="text-sm" />
            </AlertDescription>
          </Alert>
        )}
        {p.status === "pending" && blocked && (
          <Alert variant="info">
            <Info aria-hidden />
            <AlertDescription>{blocked}</AlertDescription>
          </Alert>
        )}
        {p.status === "pending" && (
          <Field>
            <FieldLabel>{t("approve.note")}</FieldLabel>
            <Textarea
              value={note}
              maxLength={500}
              rows={2}
              onChange={(e) => setNote(e.target.value)}
            />
          </Field>
        )}
      </CardPanel>
      {p.status === "pending" && (
        <CardFooter className="flex flex-wrap justify-end gap-2">
          <Button
            variant="outline"
            loading={reject.isPending}
            disabled={approve.isPending}
            onClick={() => reject.mutate({ ...input, ...(note ? { note } : {}) })}
          >
            {t("approve.reject")}
          </Button>
          <Button
            loading={approve.isPending}
            disabled={reject.isPending || !!blocked}
            title={blocked ?? undefined}
            onClick={() => approve.mutate({ ...input, ...(note ? { note } : {}) })}
          >
            {t("approve.approve")}
          </Button>
        </CardFooter>
      )}
    </>
  );
}

function Labeled({ label, value }: { label: string; value: unknown }) {
  return (
    <div className="flex flex-col gap-1.5">
      <p className="font-medium text-muted-foreground text-xs">{label}</p>
      <JsonView label={label} value={value} />
    </div>
  );
}
