// "Run an Op": any registry Op by name with a JSON input, scope ids prefilled from the current org/project/env
// (R-3: everything the dashboard can do is an Op). The server authorizes, audits and validates the input.
import { useEffect, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import {
  Autocomplete,
  AutocompleteEmpty,
  AutocompleteInput,
  AutocompleteItem,
  AutocompleteList,
  AutocompletePopup,
} from "@/components/ui/autocomplete";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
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
import { JsonInspector } from "@/components/ui/json-inspector";
import { Textarea } from "@/components/ui/textarea";
import { isOpName, type OpInput, type OpName, opPathParams, useOpMutation } from "@/lib/api";
import { OPS, RISKY } from "@/lib/api/ops.gen";
import { t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";
import type { Scope } from "./app-shell";

const NAMES = Object.keys(OPS) as OpName[];

/** The input skeleton for `name`: its path params, filled from the scope where known. */
export function opSkeleton(name: OpName, scope: Scope): Record<string, unknown> {
  const ids: Record<string, string | undefined> = {
    org_id: scope.org?.id,
    project_id: scope.project?.id,
    env_id: scope.env?.id,
  };
  return Object.fromEntries(opPathParams(name).map((p) => [p, ids[p] ?? ""]));
}

export function OpRunner({
  open,
  onOpenChange,
  initialOp,
  scope,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  initialOp?: string;
  scope: Scope;
}) {
  const [name, setName] = useState("");
  const [input, setInput] = useState("{}");
  const [parseError, setParseError] = useState<string | null>(null);
  /** the input of a deleting Op, waiting for the confirmation */
  const [asking, setAsking] = useState<OpInput | null>(null);
  const valid = isOpName(name);
  const run = useOpMutation(valid ? name : "flags.list");

  // biome-ignore lint/correctness/useExhaustiveDependencies: reset only when the dialog opens
  useEffect(() => {
    if (!open) return;
    const n = initialOp && isOpName(initialOp) ? initialOp : "";
    setName(n);
    setInput(JSON.stringify(n ? opSkeleton(n, scope) : {}, null, 2));
    setParseError(null);
    run.reset();
  }, [open, initialOp]);

  function pick(n: string) {
    setName(n);
    if (isOpName(n)) setInput(JSON.stringify(opSkeleton(n, scope), null, 2));
  }

  function submit() {
    let parsed: unknown;
    try {
      parsed = JSON.parse(input);
    } catch (e) {
      setParseError(errorMessage(e));
      return;
    }
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      setParseError(t("op.object_required"));
      return;
    }
    setParseError(null);
    if (RISKY[name]) setAsking(parsed as OpInput);
    else run.mutate(parsed as OpInput);
  }

  // widened: indexing the literal OPS with a name unions every entry, too complex for tsc past ~1000 Ops
  const ops: Record<string, readonly [string, string, string]> = OPS;
  const [method, path, summary] = valid ? (ops[name] ?? []) : [];

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <ConfirmDialog
        open={!!asking}
        onOpenChange={(o) => !o && setAsking(null)}
        title={t("op.confirm_title", { op: name })}
        description={summary}
        confirmLabel={t("op.run")}
        typed={RISKY[name] === "irreversible" ? name : undefined}
        onConfirm={() => asking && run.mutate(asking)}
      />
      <DialogPopup className="max-w-2xl">
        <DialogHeader>
          <DialogTitle>{t("palette.run_op")}</DialogTitle>
          <DialogDescription>{t("op.description")}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <Field>
            <FieldLabel>{t("op.name")}</FieldLabel>
            <Autocomplete items={NAMES} value={name} onValueChange={pick}>
              <AutocompleteInput aria-label={t("op.name")} placeholder="flags.toggle" showClear />
              <AutocompletePopup>
                <AutocompleteEmpty>{t("palette.empty")}</AutocompleteEmpty>
                <AutocompleteList>
                  {(n: OpName) => (
                    <AutocompleteItem key={n} value={n}>
                      {n}
                    </AutocompleteItem>
                  )}
                </AutocompleteList>
              </AutocompletePopup>
            </Autocomplete>
            {valid && (
              <FieldDescription>
                <code>
                  {method} /api/v1{path}
                </code>{" "}
                {summary}
              </FieldDescription>
            )}
          </Field>
          <Field>
            <FieldLabel>{t("op.input")}</FieldLabel>
            <Textarea
              className="font-mono"
              rows={8}
              value={input}
              onChange={(e) => setInput(e.target.value)}
              spellCheck={false}
            />
            {parseError && <p className="text-destructive-foreground text-sm">{parseError}</p>}
          </Field>
          {run.isError && <ErrorFix error={run.error} className="text-sm" />}
          {run.isSuccess && (
            <Field>
              <FieldLabel>{t("op.result")}</FieldLabel>
              {run.data === undefined ? (
                <p className="text-body text-muted-foreground">{t("op.no_content")}</p>
              ) : (
                <JsonInspector value={run.data} label={t("op.result")} maxHeight="16rem" />
              )}
            </Field>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="outline" />}>{t("common.close")}</DialogClose>
          <Button onClick={submit} disabled={!valid} loading={run.isPending}>
            {t("op.run")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
