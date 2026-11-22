// "Open in scratchpad" (08 §13) on entity pages: the scratchpad with the entity as the run's `context` and its
// loader line prefilled. Hidden without the scratch permission (the server still enforces).
import { Link, useRouteContext } from "@tanstack/react-router";
import { SquareTerminal } from "lucide-react";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";
import { type ContextKind, SCRATCH_PERMISSION } from "@/lib/scratchpad";
import { can } from "@/lib/session";

export function OpenInScratchpad({
  kind,
  id,
  size = "sm",
  label,
}: {
  kind: ContextKind;
  id: string;
  size?: "sm" | "xs";
  /** when a page has several (crash and its session) */
  label?: string;
}) {
  const { org, project, env } = useRouteContext({ from: "/$org/$project/$env" });
  if (!can(project, SCRATCH_PERMISSION) || !id) return null;
  return (
    <Button
      variant="outline"
      size={size}
      render={
        <Link
          to={`/${org.slug}/${project.slug}/${env.slug}/scratchpad` as "/"}
          search={{ kind, id } as never}
        />
      }
    >
      <SquareTerminal aria-hidden />
      {label ?? t("scratch.open_in")}
    </Button>
  );
}
