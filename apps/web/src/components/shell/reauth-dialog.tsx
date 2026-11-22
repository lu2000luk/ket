// Sudo mode (08 §2.8): a sensitive Op answered `403 reauth_required` opens this; after the password the call retries.
import { useQueryClient } from "@tanstack/react-query";
import { type FormEvent, useEffect, useState } from "react";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { ApiError, useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import { onReauth, settleReauth } from "@/lib/reauth";
import { reauth } from "@/lib/session";
import { errorMessage } from "@/lib/toast";

export function ReauthDialog() {
  const api = useApi();
  const qc = useQueryClient();
  const [open, setOpen] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  useEffect(
    () =>
      onReauth((o) => {
        // a cancelled attempt's error must not greet the next sudo request
        if (o) setError(null);
        setOpen(o);
      }),
    [],
  );

  async function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      await reauth(api, qc, String(new FormData(e.currentTarget).get("password")));
      settleReauth(true);
    } catch (err) {
      setError(
        err instanceof ApiError && err.code === "invalid_credentials"
          ? t("login.invalid")
          : errorMessage(err),
      );
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog open={open} onOpenChange={(o) => !o && settleReauth(false)}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("reauth.title")}</DialogTitle>
            <DialogDescription>{t("reauth.body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <Field>
              <FieldLabel>{t("login.password")}</FieldLabel>
              <Input
                name="password"
                type="password"
                autoComplete="current-password"
                required
                autoFocus
              />
            </Field>
            {error && (
              <p role="alert" className="mt-2 text-destructive-foreground text-sm">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <Button variant="outline" onClick={() => settleReauth(false)}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" loading={busy}>
              {t("reauth.submit")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
