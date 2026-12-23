// Asks before a legal form with unsaved changes is left: for another page, another tab of this one, or for good.
import { useBlocker } from "@tanstack/react-router";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { t } from "@/lib/i18n";

export function LeaveGuard({ dirty }: { dirty: boolean }) {
  const blocker = useBlocker({
    // the tabs of a page are its search: leaving one drops what was typed there
    shouldBlockFn: ({ current, next }) =>
      dirty &&
      (current.pathname !== next.pathname ||
        JSON.stringify(current.search) !== JSON.stringify(next.search)),
    enableBeforeUnload: () => dirty,
    withResolver: true,
  });
  return (
    <ConfirmDialog
      open={blocker.status === "blocked"}
      onOpenChange={(o) => !o && blocker.reset?.()}
      title={t("dsrf.leave_title")}
      description={t("lgb.leave_body")}
      confirmLabel={t("dsrf.leave")}
      onConfirm={() => blocker.proceed?.()}
    />
  );
}
