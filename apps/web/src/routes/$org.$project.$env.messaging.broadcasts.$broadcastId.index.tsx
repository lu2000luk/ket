// One broadcast's composer (22 §27, #421): Audience, Content, A/B test and Schedule beside the summary rail. Save
// writes the draft block (`broadcasts.update`, with the draft revision so a newer save is a conflict); "Review and
// send" saves, then confirms the numbers before `broadcasts.schedule`. Runs are the second tab.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { CircleX, CopyPlus } from "lucide-react";
import { useState } from "react";
import {
  broadcastTabs,
  Composer,
  localInput,
  ReviewDialog,
  repeatOf,
  useEstimate,
  type When,
} from "@/components/marketing/broadcast-composer";
import { label, useScope } from "@/components/marketing/shared";
import { Page, PageHeader } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { useOpQuery } from "@/lib/api";
import { type Block, blockIssues, blockOf, stableJson } from "@/lib/broadcasts";
import { t } from "@/lib/i18n";
import { type Broadcast, STATUS_TONE } from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/broadcasts/$broadcastId/")({
  head: () => ({ meta: [{ title: `${t("mk.broadcasts")} · Ket` }] }),
  component: BroadcastPage,
});

function BroadcastPage() {
  const { project, env } = useScope();
  const { broadcastId: id } = Route.useParams();
  const q = useOpQuery<Broadcast>("broadcasts.get", { env_id: env.id, id });
  if (!can(project, "messaging:read")) return <NoAccess />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data) return <PageSkeleton />;
  return <Editor key={q.data.id} broadcast={q.data} />;
}

function Editor({ broadcast: b }: { broadcast: Broadcast }) {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const write = can(project, "messaging:write");
  const send = can(project, "messaging:send");
  const saved = blockOf(b);
  const [block, setBlock] = useState<Block>(saved);
  const [when, setWhen] = useState<When>({
    now: !b.at || new Date(b.at).getTime() < Date.now(),
    at: localInput(b.at && new Date(b.at).getTime() > Date.now() ? b.at : null),
    repeat: repeatOf(b.recurrence),
  });
  const [review, setReview] = useState(false);
  const [cancelling, setCancelling] = useState(false);
  // the revision the local edits build on: a save by someone else since then is a conflict, not an overwrite
  const [rev, setRev] = useState(b.draft_rev);
  const dirty = stableJson(block) !== stableJson(saved);
  const est = useEstimate(block);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const save = useSave<Broadcast>("broadcasts.update", (x) => setRev(x.draft_rev), t("mk.saved"));
  const saveAnd = useSave<Broadcast>(
    "broadcasts.update",
    (x) => {
      setRev(x.draft_rev);
      setReview(true);
    },
    null,
  );
  const duplicate = useSave<Broadcast>(
    "broadcasts.duplicate",
    (copy) =>
      navigate({
        to: "/$org/$project/$env/messaging/broadcasts/$broadcastId",
        params: { org: org.slug, project: project.slug, env: env.slug, broadcastId: copy.key },
      }),
    t("bc.duplicated"),
  );
  const cancel = useSave(
    "broadcasts.cancel",
    () => setCancelling(false),
    t("mk.broadcast_cancelled"),
  );
  const update = (then?: "review") =>
    (then ? saveAnd : save).mutate({
      env_id: env.id,
      id: b.id,
      broadcast: block,
      expected_rev: rev,
    });
  const blocked = blockIssues(block).length > 0;

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("mk.broadcasts"), href: `${base}/messaging/broadcasts` },
          { label: b.name },
        ]}
        title={b.name}
        meta={
          <>
            <StatusBadge tone={STATUS_TONE[b.status]} label={label("status", b.status)} />
            <span className="font-mono">{b.key}</span>
            {dirty && <span>{t("bc.unsaved")}</span>}
          </>
        }
        tabs={broadcastTabs(base, b.key, b.runs)}
        actions={
          <>
            {write && (
              <Button
                variant="outline"
                disabled={!dirty}
                loading={save.isPending}
                onClick={() => update()}
              >
                {t("mk.save")}
              </Button>
            )}
            {send && (
              <Button
                disabled={blocked || b.status === "archived"}
                title={blocked ? t("bc.fix_first") : undefined}
                loading={saveAnd.isPending}
                onClick={() => (dirty ? update("review") : setReview(true))}
              >
                {t("bc.review_and_send")}
              </Button>
            )}
          </>
        }
        overflow={
          write
            ? [
                {
                  id: "duplicate",
                  label: t("bc.duplicate"),
                  icon: <CopyPlus aria-hidden />,
                  onSelect: () =>
                    duplicate.mutate({
                      env_id: env.id,
                      id: b.id,
                      key: `${b.key.slice(0, 58)}-copy`,
                    }),
                },
                !!b.next_run_at && {
                  id: "cancel",
                  label: t("mk.cancel_broadcast"),
                  icon: <CircleX aria-hidden />,
                  destructive: true,
                  confirm: "dialog",
                  onSelect: () => setCancelling(true),
                },
              ]
            : undefined
        }
      />
      <Composer
        broadcast={b}
        block={block}
        setBlock={setBlock}
        when={when}
        setWhen={setWhen}
        dirty={dirty}
        write={write}
      />
      {review && (
        <ReviewDialog
          broadcast={b}
          block={block}
          when={when}
          estimate={est.data}
          onClose={() => setReview(false)}
        />
      )}
      <ConfirmDialog
        open={cancelling}
        onOpenChange={setCancelling}
        destructive
        title={t("mk.cancel_broadcast_title", { name: b.name })}
        description={t("mk.cancel_broadcast_body")}
        confirmLabel={t("mk.cancel_broadcast")}
        pending={cancel.isPending}
        onConfirm={() => cancel.mutate({ env_id: env.id, id: b.id })}
      />
    </Page>
  );
}
