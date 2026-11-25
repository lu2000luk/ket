import { toastManager } from "@/components/ui/toast";
import { ApiError } from "./api";
import { t } from "./i18n";

export const toast = {
  success: (title: string, description?: string) =>
    toastManager.add({ type: "success", title, description }),
  error: (err: unknown, title = t("error.title")) =>
    toastManager.add({ type: "error", title, description: errorMessage(err) }),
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
