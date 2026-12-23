// The API token's part of the Cloudflare dialog (28 §8.3, #588): the permissions to give it, what `cloudflare.token_check`
// found (each feature with the permission to add when it is missing), and replacing the token of a connection.
import { Check, CircleAlert, Minus } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { CopyValue } from "@/components/ui/copy-value";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { useOpMutation } from "@/lib/api";
import { CAN, canState, PERMISSIONS, type TokenCheck } from "@/lib/cloudflare";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { toast } from "@/lib/toast";
import { OutLink } from "./parts";

const featureLabel = (f: string) => t(`cf.can_${f}` as MessageKey);

export function PermissionList({ tokenUrl }: { tokenUrl: string | undefined }) {
  return (
    <section
      aria-labelledby="cf-permissions"
      className="flex flex-col gap-3 rounded-xl border bg-muted/50 p-3"
    >
      <div className="flex min-h-7 flex-wrap items-center justify-between gap-2">
        <h3 id="cf-permissions" className="font-medium text-body">
          {t("cf.permissions")}
        </h3>
        <OutLink href={tokenUrl} size="sm">
          {t("cf.create_token")}
        </OutLink>
      </div>
      <dl className="grid gap-x-6 gap-y-1.5 text-body sm:grid-cols-[max-content_minmax(0,1fr)]">
        {PERMISSIONS.map((p) => (
          <div key={p.feature} className="contents" data-copy-row>
            <dt className="text-muted-foreground max-sm:mt-1">{featureLabel(p.feature)}</dt>
            <dd className="min-w-0">
              <CopyValue
                value={p.permission.split(" · ")[1]}
                label={p.permission}
                textClassName="text-body"
              >
                {p.permission}
              </CopyValue>
            </dd>
          </div>
        ))}
      </dl>
      <p className="text-meta text-muted-foreground">{t("cf.permissions_hint")}</p>
    </section>
  );
}

/** What the token reaches and may do; with several accounts, which of them Ket uses. */
export function CheckResult({
  r,
  using,
  onUsing,
}: {
  r: TokenCheck;
  using?: string[];
  onUsing?: (ids: string[]) => void;
}) {
  const accounts = r.accounts ?? [];
  const missing = r.missing ?? [];
  const facts = [
    t(r.kind === "account" ? "cf.token_account" : "cf.token_user"),
    accounts.length === 1
      ? accounts[0].name || t("cf.accounts_1")
      : t("cf.accounts_n", { n: formatNumber(accounts.length) }),
    (r.zones?.length ?? 0) === 1
      ? t("cf.zones_1")
      : t("cf.zones_n", {
          n: `${formatNumber(r.zones?.length ?? 0)}${r.truncated ? "+" : ""}`,
        }),
    r.expires_at && t("cf.expires", { at: formatDateTime(r.expires_at) }),
  ].filter(Boolean);
  return (
    <div className="flex flex-col gap-3">
      <Alert variant={missing.length ? "warning" : "success"} aria-live="polite">
        {missing.length ? <CircleAlert aria-hidden /> : <Check aria-hidden />}
        <AlertTitle className="[overflow-wrap:anywhere]">{facts.join(" · ")}</AlertTitle>
        <AlertDescription>
          <ul className="grid gap-x-6 gap-y-1.5 sm:grid-cols-2" aria-label={t("cf.check_token")}>
            {CAN.map((row) => {
              const [feature, read, write] = row;
              const state = canState(r.can, row);
              const add = missing.filter((m) => m.feature === read || m.feature === write);
              const why = r.not_checked?.find((n) => n.feature === read)?.reason;
              return (
                <li key={feature} className="flex min-w-0 items-start gap-2 text-foreground">
                  <span className="flex h-lh items-center">
                    {state === "yes" ? (
                      <Check className="size-3.5 text-success-foreground" aria-hidden />
                    ) : (
                      <Minus className="size-3.5 text-muted-foreground" aria-hidden />
                    )}
                  </span>
                  <span className="flex min-w-0 flex-col">
                    <span className={state === "yes" ? undefined : "text-muted-foreground"}>
                      {featureLabel(feature)}
                      <span className="sr-only">{t(`cf.can_state_${state}`)}</span>
                    </span>
                    {state === "no" ? (
                      <span className="text-meta">
                        {t("cf.add_permission", { permission: add.at(-1)?.permission ?? "" })}
                      </span>
                    ) : (
                      state === "unknown" && (
                        <span className="text-meta text-muted-foreground">
                          {why ?? t("cf.not_checked")}
                        </span>
                      )
                    )}
                  </span>
                </li>
              );
            })}
          </ul>
        </AlertDescription>
      </Alert>
      {onUsing && using && accounts.length > 1 && (
        <fieldset className="flex flex-col gap-2">
          <legend className="mb-2 font-medium text-body text-muted-foreground">
            {t("cf.accounts")}
          </legend>
          {accounts.map((a) => {
            const id = a.id ?? "";
            return (
              // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control
              <label key={id} className="flex min-w-0 items-center gap-2 text-body">
                <Checkbox
                  checked={using.includes(id)}
                  onCheckedChange={(on) =>
                    onUsing(on ? [...using, id] : using.filter((x) => x !== id))
                  }
                />
                <span className="truncate" title={id}>
                  {a.name || id}
                </span>
              </label>
            );
          })}
        </fieldset>
      )}
    </div>
  );
}

/** A new token for an existing connection: checked and stored in one go (`cloudflare.connect` with `id`). */
export function ReplaceToken({
  orgId,
  connection,
  open,
  onOpenChange,
}: {
  orgId: string;
  connection: string;
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup>
        {open && (
          <ReplaceForm orgId={orgId} connection={connection} onDone={() => onOpenChange(false)} />
        )}
      </DialogPopup>
    </Dialog>
  );
}

function ReplaceForm({
  orgId,
  connection,
  onDone,
}: {
  orgId: string;
  connection: string;
  onDone: () => void;
}) {
  const [token, setToken] = useState("");
  const save = useOpMutation<Out<"cloudflare.connect">>("cloudflare.connect", {
    onSuccess: (r) => {
      const missing = r.check?.missing ?? [];
      toast.success(
        t("cf.token_replaced"),
        missing.length
          ? t("cf.token_lacks", { permissions: missing.map((m) => m.permission).join(", ") })
          : undefined,
      );
      onDone();
    },
  });
  return (
    <form
      onSubmit={(e: FormEvent) => {
        e.preventDefault();
        save.mutate({ org_id: orgId, id: connection, token: token.trim() });
      }}
    >
      <DialogHeader>
        <DialogTitle>{t("cf.replace_token")}</DialogTitle>
      </DialogHeader>
      <DialogPanel>
        <Field invalid={!!save.error}>
          <FieldLabel>{t("cf.token")}</FieldLabel>
          <Input
            type="password"
            autoComplete="off"
            spellCheck={false}
            value={token}
            onChange={(e) => setToken(e.target.value)}
            className="font-mono"
          />
          {save.error ? (
            <ErrorFix error={save.error} />
          ) : (
            <FieldDescription>{t("cf.replace_hint")}</FieldDescription>
          )}
        </Field>
      </DialogPanel>
      <DialogFooter>
        <Button type="button" variant="outline" onClick={onDone}>
          {t("common.cancel")}
        </Button>
        <Button type="submit" loading={save.isPending} disabled={token.trim().length < 8}>
          {t("cf.replace")}
        </Button>
      </DialogFooter>
    </form>
  );
}
