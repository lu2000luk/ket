// Review before a state change (flags.update / copy_state / restore_revision): the `flags.dry_run` of the change —
// field diff plus sample users and contexts before and after — then the confirm. Production gets the red style.
import { useState } from "react";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { QueryError } from "@/components/states";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpQuery } from "@/lib/api";
import { parseIds } from "@/lib/flags";
import { t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";
import { DiffView } from "./diff-view";
import { JsonInput } from "./value-input";

interface Result {
  value?: unknown;
  variant?: string | null;
  reason?: string;
}
interface DryRun {
  changes?: Record<string, unknown>;
  changed?: number;
  samples?: {
    app_user_id?: string;
    context?: unknown;
    before?: Result;
    after?: Result;
    changed?: boolean;
  }[];
}

export type Preview =
  | { changes: Record<string, unknown> }
  | { from_env_id: string }
  | { revision: number };

const showResult = (r: Result | undefined) =>
  r ? `${r.variant ?? "—"} (${r.reason ?? ""}) ${JSON.stringify(r.value ?? null)}` : "—";

export function ReviewDialog({
  open,
  onOpenChange,
  title,
  envId,
  envName,
  production,
  flagKey,
  preview,
  confirmLabel,
  onConfirm,
  pending,
  error,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  envId: string;
  envName: string;
  production: boolean;
  flagKey: string;
  preview: Preview;
  confirmLabel: string;
  onConfirm: () => void;
  pending: boolean;
  error: unknown;
}) {
  const [usersText, setUsersText] = useState("");
  const [contexts, setContexts] = useState<unknown>([]);
  const [contextsOk, setContextsOk] = useState(true);
  const [samples, setSamples] = useState<{ app_user_ids: string[]; contexts: unknown[] }>({
    app_user_ids: [],
    contexts: [],
  });
  const q = useOpQuery<DryRun>(
    "flags.dry_run",
    { env_id: envId, key: flagKey, ...preview, ...samples },
    { enabled: open, staleTime: 0 },
  );

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-3xl">
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>{t("flags.review_body", { env: envName })}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          {production && (
            <Alert variant="error">
              <AlertTitle>{t("flags.review_production")}</AlertTitle>
              <AlertDescription>{t("flags.review_production_body")}</AlertDescription>
            </Alert>
          )}
          {q.isPending ? (
            <Skeleton className="h-24 w-full" />
          ) : q.isError ? (
            <QueryError error={q.error} retry={() => q.refetch()} />
          ) : (
            <DiffView changes={q.data.changes} label={t("flags.review_changes")} />
          )}
          <OptionalFields>
            <OptionalField label={t("flags.sample_users")}>
              <div className="grid gap-4 sm:grid-cols-2">
                <Field>
                  <FieldLabel>{t("flags.sample_users")}</FieldLabel>
                  <Input
                    value={usersText}
                    onChange={(e) => setUsersText(e.target.value)}
                    placeholder="u_1, u_2"
                  />
                  <FieldDescription>{t("flags.sample_users_help")}</FieldDescription>
                </Field>
                <Field>
                  <FieldLabel>{t("flags.sample_contexts")}</FieldLabel>
                  <JsonInput
                    label={t("flags.sample_contexts")}
                    value={contexts}
                    onChange={setContexts}
                    onValidity={setContextsOk}
                    rows={3}
                  />
                </Field>
              </div>
              <div>
                <Button
                  variant="outline"
                  size="sm"
                  disabled={!contextsOk || !Array.isArray(contexts)}
                  onClick={() =>
                    setSamples({
                      app_user_ids: parseIds(usersText),
                      contexts: Array.isArray(contexts) ? contexts : [],
                    })
                  }
                >
                  {t("flags.sample_run")}
                </Button>
              </div>
            </OptionalField>
          </OptionalFields>
          {q.data?.samples && q.data.samples.length > 0 && (
            <>
              <p className="text-sm">{t("flags.sample_changed", { n: q.data.changed ?? 0 })}</p>
              <Table aria-label={t("flags.sample_results")}>
                <TableHeader>
                  <TableRow>
                    <TableHead>{t("flags.sample")}</TableHead>
                    <TableHead>{t("flags.before")}</TableHead>
                    <TableHead>{t("flags.after")}</TableHead>
                    <TableHead />
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {q.data.samples.map((s, i) => (
                    <TableRow key={s.app_user_id ?? `ctx-${i}`}>
                      <TableCell className="break-all font-mono text-xs">
                        {s.app_user_id ?? JSON.stringify(s.context)}
                      </TableCell>
                      <TableCell className="break-all font-mono text-xs">
                        {showResult(s.before)}
                      </TableCell>
                      <TableCell className="break-all font-mono text-xs">
                        {showResult(s.after)}
                      </TableCell>
                      <TableCell>
                        {s.changed && <Badge variant="warning">{t("flags.changes")}</Badge>}
                      </TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            </>
          )}
          {error !== null && error !== undefined && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {errorMessage(error)}
            </p>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
          <Button
            variant={production ? "destructive" : "default"}
            onClick={onConfirm}
            loading={pending}
            // the dry run must be shown (and current) before the change is confirmed
            disabled={q.isPending || q.isFetching || q.isError}
          >
            {confirmLabel}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
