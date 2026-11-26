// The flag of the current `/flags/$flagKey` route, from the query cache its loader filled (08 §2.6).
import { useQueryClient } from "@tanstack/react-query";
import { ApiError, useOpMutation, useOpQuery } from "@/lib/api";
import type { EnvFlag } from "@/lib/flags";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

export const flagInput = (envId: string, key: string) => ({ env_id: envId, key });

export function useFlag(envId: string, key: string) {
  return useOpQuery<EnvFlag>("flags.get", flagInput(envId, key));
}

/** `flags.toggle` with an optimistic switch and rollback on error (08 §2.6). */
export function useToggle(envId: string) {
  const qc = useQueryClient();
  const sent = useApprovalSent();
  return useOpMutation<EnvFlag, { env_id: string; key: string; enabled: boolean }>("flags.toggle", {
    onMutate: async ({ key, enabled }) => {
      const qk = ["flags.get", flagInput(envId, key)];
      await qc.cancelQueries({ queryKey: qk });
      const prev = qc.getQueryData<EnvFlag>(qk);
      if (prev) qc.setQueryData(qk, { ...prev, enabled });
      return { qk, prev };
    },
    onError: (err, _input, ctx) => {
      const c = ctx as { qk: unknown[]; prev?: EnvFlag } | undefined;
      if (c?.prev) qc.setQueryData(c.qk, c.prev);
      if (!sent(err)) toast.error(err, t("flags.toggle_failed"));
    },
  });
}

/** A protected env stored the call as an approval request instead of running it (409 `approval_required`). */
export const isApprovalRequired = (e: unknown) =>
  e instanceof ApiError && e.code === "approval_required";

/**
 * The shared `onError` half for approval-gated writes: on `approval_required` the request IS stored, so say so,
 * refresh the request list and run `done` (close the dialog); true when handled. Retrying would add another.
 */
export function useApprovalSent() {
  const qc = useQueryClient();
  return (e: unknown, done?: () => void) => {
    if (!isApprovalRequired(e)) return false;
    void qc.invalidateQueries({ queryKey: ["approval_requests.list"] });
    toast.success(t("flags.approval_sent"), t("flags.approval_sent_body"));
    done?.();
    return true;
  };
}
