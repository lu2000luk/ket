import { toastManager } from "@/components/ui/toast";
import { ApiError } from "./api";
import { t } from "./i18n";

export const toast = {
  success: (title: string, description?: string) =>
    toastManager.add({ type: "success", title, description }),
  error: (err: unknown, title = t("error.title")) =>
    toastManager.add({ type: "error", title, description: errorMessage(err) }),
};

export function errorMessage(err: unknown): string {
  if (err instanceof ApiError) return err.message;
  if (err instanceof Error) return err.message;
  return t("error.unknown");
}
