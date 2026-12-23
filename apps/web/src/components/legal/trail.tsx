// The trail of an envelope (22 §14.4) as a timeline, newest last, with "Verify chain": the server recomputes every hash
// and says whether a step was changed, removed or cut off, and the step it names is marked.
import {
  Ban,
  Bell,
  CircleCheck,
  CircleX,
  Clock,
  Download,
  Eye,
  FilePlus2,
  KeyRound,
  Mail,
  PenLine,
  Send,
  ShieldAlert,
  ShieldCheck,
} from "lucide-react";
import type { ComponentType } from "react";
import { LoadMore } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { MemberName, useLegal } from "@/components/legal/parts";
import { Loaded } from "@/components/settings/kit";
import { ContextMenu, copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { useOpMutation } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatDateTime, t } from "@/lib/i18n";
import { type Envelope, lg, type TrailEvent, type Verification } from "@/lib/legal";
import { cn, popIn } from "@/lib/utils";

const ICONS: Record<string, ComponentType<{ className?: string }>> = {
  created: FilePlus2,
  sent: Send,
  notified: Mail,
  opened: Eye,
  viewed_page: Eye,
  downloaded: Download,
  code_sent: KeyRound,
  signed: PenLine,
  consented: CircleCheck,
  declined: CircleX,
  reminded: Bell,
  voided: Ban,
  expired: Clock,
  completed: CircleCheck,
  delivered: Send,
  failed: ShieldAlert,
};
const iconOf = (kind: string) =>
  ICONS[kind] ??
  (kind.endsWith("_verified") ? ShieldCheck : kind.endsWith("_failed") ? ShieldAlert : Clock);

export function Trail({ envelope: e }: { envelope: Envelope }) {
  const { pid } = useLegal();
  const q = useOpPages<{ events: TrailEvent[]; next: string | null }>("legal_envelopes.trail", {
    project_id: pid,
    id: e.id,
    limit: 100,
  });
  const verify = useOpMutation<Verification>("legal_envelopes.verify");
  const v = verify.data;
  const events = q.data?.pages.flatMap((p) => p.events) ?? [];
  const who = (x: TrailEvent) => {
    const s = e.signers.find((y) => y.id === (x.signer_id ?? x.actor));
    if (s?.name) return s.name;
    if (x.actor === "system") return "Ket";
    return <MemberName id={x.actor} />;
  };
  return (
    <section aria-label={t("lge.trail")} className="flex min-w-0 flex-col gap-3">
      <div className="flex min-h-8 flex-wrap items-center justify-between gap-2">
        <h2 className="text-section">{t("lge.trail")}</h2>
        <div className="flex items-center gap-3">
          {/* the answer sits beside the button: the timeline under it stays where it is */}
          <span role="status" aria-live="polite" className="text-body">
            {v && !verify.isPending && (
              <span
                key={String(v.ok)}
                className={cn(
                  popIn,
                  "flex items-center gap-1.5",
                  v.ok ? "text-success-foreground" : "text-destructive-foreground",
                )}
              >
                {v.ok ? (
                  <ShieldCheck aria-hidden className="size-4" />
                ) : (
                  <ShieldAlert aria-hidden className="size-4" />
                )}
                {v.ok
                  ? t("lge.chain_ok", { n: v.events })
                  : v.broken_at
                    ? t("lge.chain_broken", { n: v.broken_at })
                    : t("lge.chain_bad")}
              </span>
            )}
          </span>
          <Button
            size="sm"
            variant="outline"
            loading={verify.isPending}
            onClick={() => verify.mutate({ project_id: pid, id: e.id })}
          >
            {t("lge.verify")}
          </Button>
        </div>
      </div>
      {v && !v.ok && (
        <p role="alert" className="text-body text-destructive-foreground">
          {lg("broken", v.reason)}
        </p>
      )}
      <ErrorFix error={verify.error} />
      <Loaded q={q as never} rows={5}>
        {() => (
          <ol className="relative flex flex-col">
            {events.map((x, i) => {
              const Icon = iconOf(x.kind);
              const broken = !!v && !v.ok && v.broken_at === x.seq;
              const from = [x.browser, x.country, x.ip].filter(Boolean).join(" · ");
              return (
                <ContextMenu
                  key={x.seq}
                  render={<li />}
                  actions={[
                    copyAction("hash", t("lge.copy_step_hash"), x.hash),
                    !!x.ip && copyAction("ip", t("lge.copy_ip"), x.ip),
                  ]}
                  className="group relative grid grid-cols-[1.75rem_minmax(0,1fr)_auto] gap-x-3 pb-4 last:pb-0"
                >
                  {i < events.length - 1 && (
                    <span
                      aria-hidden
                      className="absolute top-7 bottom-0 left-3.5 w-px -translate-x-1/2 bg-border"
                    />
                  )}
                  <span
                    className={cn(
                      "z-1 flex size-7 items-center justify-center rounded-full border bg-background text-muted-foreground",
                      x.kind === "signed" || x.kind === "completed"
                        ? "text-success-foreground"
                        : (x.kind === "declined" || x.kind.endsWith("failed")) &&
                            "text-destructive-foreground",
                      broken && "border-destructive bg-destructive/8 text-destructive-foreground",
                    )}
                  >
                    <Icon aria-hidden className="size-3.5" />
                  </span>
                  <span className="flex min-w-0 flex-col pt-1">
                    <span className="min-w-0 break-words text-body">
                      <span className="font-medium">{lg("ev", x.kind)}</span>{" "}
                      <span className="text-muted-foreground">{who(x)}</span>
                    </span>
                    {from && (
                      <span
                        title={x.user_agent ?? undefined}
                        className="truncate text-meta text-muted-foreground"
                      >
                        {from}
                      </span>
                    )}
                  </span>
                  <span className="flex flex-col items-end pt-1 text-meta text-muted-foreground tabular-nums">
                    <time dateTime={x.at}>{formatDateTime(x.at)}</time>
                    <span title={x.hash} className="font-mono">
                      {x.hash.slice(0, 8)}
                    </span>
                  </span>
                </ContextMenu>
              );
            })}
          </ol>
        )}
      </Loaded>
      {q.hasNextPage && <LoadMore q={q} />}
    </section>
  );
}
