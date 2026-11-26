// "Changed by the agent" (07 §5.13, quality pass: agents' changes are visible): one compact line on an object's
// page when the dashboard agent made its latest change, from `agent.changes_get` (the audit log; the summary names
// the changed fields, else the Op's summary, never a new model call). "Show changes" reveals the before/after table, the
// run link opens the conversation, the dismiss button hides it for this member. A later edit by anyone else hides
// it on the server.
import { Link, useRouteContext } from "@tanstack/react-router";
import { ChevronDown, Sparkles, X } from "lucide-react";
import { useId, useState } from "react";
import { Button } from "@/components/ui/button";
import { Tooltip, TooltipPopup, TooltipTrigger } from "@/components/ui/tooltip";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { useDismissed } from "@/lib/sidebar";
import { cn } from "@/lib/utils";
import { Ago, ChangeTable } from "./parts";

export interface AgentChange {
  id: string;
  run_id: string;
  run_title: string | null;
  summary: string;
  ops: string[];
  proposal_ids: string[];
  changes: { field: string; before: unknown; after: unknown }[];
  first_at: string;
  at: string;
}

/**
 * The agent's latest change to one object: `type` is the Op name's first segment (`flags`), `id` the object's id;
 * a settings singleton passes `op` (`crash_settings.*`) instead of `id`.
 */
export function AgentChangeLine({
  type,
  id,
  op,
  className,
}: {
  type: string;
  id?: string;
  op?: string;
  className?: string;
}) {
  const { me, org, project, env } = useRouteContext({ from: "/$org/$project/$env" });
  const allowed = can(project, "agent:read");
  const q = useOpQuery<{ change: AgentChange | null }>(
    "agent.changes_get",
    {
      env_id: env.id,
      resource_type: type,
      ...(id ? { resource_id: id } : {}),
      ...(op ? { op } : {}),
    },
    // an object page passes its id once loaded; never the whole project's entries of `type`
    { enabled: allowed && Boolean(id || op) },
  );
  const [isDismissed, dismiss] = useDismissed(me.member.id);
  const [open, setOpen] = useState(false);
  const panel = useId();

  const c = q.data?.change;
  if (!c || isDismissed(c.id)) return null;
  const run = `/${org.slug}/${project.slug}/${env.slug}/agent/${c.run_id}`;

  return (
    <section
      aria-label={t("agent.change_label")}
      data-testid="agent-change"
      className={cn("flex min-w-0 flex-col rounded-xl border bg-gray-100", className)}
    >
      <div className="flex min-h-9 min-w-0 items-center gap-2 py-1 ps-3 pe-1">
        <Sparkles aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
        <p className="min-w-0 flex-1 text-body break-words">
          <span className="text-muted-foreground">
            {t("agent.change_by")} <Ago iso={c.at} /> —{" "}
          </span>
          {c.summary}
        </p>
        {c.changes.length > 0 && (
          <Button
            variant="ghost"
            size="xs"
            aria-expanded={open}
            aria-controls={open ? panel : undefined}
            onClick={() => setOpen((v) => !v)}
          >
            {open ? t("agent.change_hide") : t("agent.change_show")}
            <ChevronDown
              aria-hidden
              className={cn(
                "size-3 transition-transform duration-(--duration-fast) ease-out motion-reduce:transition-none",
                open && "rotate-180",
              )}
            />
          </Button>
        )}
        {/* null: the caller cannot see the run, the link would land on "not shared" */}
        {c.run_title !== null && (
          <Button variant="ghost" size="xs" title={c.run_title} render={<Link to={run as "/"} />}>
            {t("agent.change_run")}
          </Button>
        )}
        <Tooltip>
          <TooltipTrigger
            render={
              <Button
                variant="ghost"
                size="icon-xs"
                className="text-muted-foreground hover:text-foreground"
                aria-label={t("agent.change_dismiss")}
                onClick={() => {
                  // the line unmounts with the focused button: keep keyboard focus in the content
                  document.getElementById("main")?.focus({ preventScroll: true });
                  dismiss(c.id);
                }}
              >
                <X aria-hidden />
              </Button>
            }
          />
          <TooltipPopup>{t("agent.change_dismiss")}</TooltipPopup>
        </Tooltip>
      </div>
      {open && (
        <div
          id={panel}
          className="border-t bg-background p-3 [border-end-end-radius:inherit] [border-end-start-radius:inherit]"
        >
          <ChangeTable changes={c.changes} />
        </div>
      )}
    </section>
  );
}
