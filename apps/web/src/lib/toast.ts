import { createElement } from "react";
import { FixSteps } from "@/components/error-fix";
import { toastManager } from "@/components/ui/toast";
import { ApiError } from "./api";
import { errorMessage, explainError } from "./errors";
import { t } from "./i18n";

export { errorMessage };

export const toast = {
  success: (title: string, description?: string) =>
    toastManager.add({ type: "success", title, description }),
  /** Done, but something is left for the user: what, 10 s. */
  warning: (title: string, description: string) =>
    toastManager.add({ type: "warning", title, description, timeout: 10_000 }),
  /**
   * A failed action: what happened, why and how to fix it, 10 s (a page change does not close it). When Ket cannot be
   * reached, the lasting toast of lib/reachability.ts explains it once, so only a caller's own title shows here.
   * Without a caller's title, what happened is the title.
   */
  error: (err: unknown, title?: string) => {
    const e = explainError(err);
    if (err instanceof ApiError && err.unreachable)
      return toastManager.add({ type: "error", title: title ?? e.message });
    return toastManager.add({
      type: "error",
      title: title ?? e.message,
      description: createElement(
        "span",
        { className: "flex flex-col gap-1" },
        title === undefined ? null : e.message,
        createElement(FixSteps, { explained: e }),
      ),
      timeout: e.fix ? 10_000 : undefined,
    });
  },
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
