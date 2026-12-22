import { toastManager } from "@/components/ui/toast";
import { ApiError } from "./api";
import { t } from "./i18n";

export const toast = {
  success: (title: string, description?: string) =>
    toastManager.add({ type: "success", title, description }),
  error: (err: unknown, title = t("error.title")) =>
    toastManager.add({ type: "error", title, description: errorMessage(err) }),
  /** A change done, with one button that goes on from it (open what was just made). */
  action: (title: string, label: string, onClick: () => unknown) => {
    const id = toastManager.add({
      type: "success",
      title,
      timeout: 8000,
      actionProps: {
        children: label,
        onClick: () => {
          toastManager.close(id);
          void onClick();
        },
      },
    });
    return id;
  },
  /**
   * A write that a forge-primary project's forge took as a pull request (`forge.pull_request` of its Op): nothing
   * changed in Ket, so callers must not also say it was done. False when `forge` holds no pull request.
   */
  pullRequest: (
    forge?: {
      pull_request?: { number?: number; url?: string | null; target_branch?: string } | null;
    } | null,
  ): boolean => {
    const pr = forge?.pull_request;
    if (!pr) return false;
    const title = t("repo.pr_opened", { branch: pr.target_branch ?? "", number: pr.number ?? "" });
    const url = pr.url;
    if (url) toast.action(title, t("repo.pr_open"), () => window.open(url, "_blank", "noopener"));
    else toast.success(title);
    return true;
  },
  /**
   * A reversible change done (DESIGN.md "Destructive actions": Undo toast if reversible): an Undo button that
   * runs `onUndo` and closes the toast. Shown 8 s, longer than the default, so there is time to reach the button.
   */
  undo: (title: string, onUndo: () => unknown, description?: string) => {
    const id = toastManager.add({
      title,
      description,
      timeout: 8000,
      actionProps: {
        children: t("toast.undo"),
        onClick: () => {
          toastManager.close(id);
          void onUndo();
        },
      },
    });
    return id;
  },
};

export function errorMessage(err: unknown): string {
  if (err instanceof ApiError) return err.message;
  if (err instanceof Error) return err.message;
  return t("error.unknown");
}
