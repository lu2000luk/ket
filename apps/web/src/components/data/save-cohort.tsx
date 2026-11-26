// "Save as cohort" (02 §10.6): from a users-list filter (cohorts.create, a dynamic cohort with those rules), from an
// id list (static) or from an insight selection (cohorts.create_from_insight: a trends bucket, a funnel step or
// drop-off, a retention cell). Insight pages reuse this with `source.kind = "insight"`.
import { useNavigate } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import { OptionalField, OptionalFields } from "@/components/optional-field";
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
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import type { Cohort, Rule } from "@/lib/data";
import { t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";

export type CohortSource =
  | { kind: "rules"; rules: Rule[]; match?: "all" | "any" }
  | { kind: "ids"; ids: string[]; idType: "app_user_id" | "distinct_id" }
  | { kind: "insight"; query: Record<string, unknown>; select: Record<string, unknown> };

export function SaveCohortDialog({
  open,
  onOpenChange,
  source,
  projectId,
  envId,
  base,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  source: CohortSource;
  projectId: string;
  envId: string;
  /** `/:org/:project/:env`, to open the new cohort */
  base: string;
}) {
  const navigate = useNavigate();
  const [error, setError] = useState<string | null>(null);
  const done = {
    onSuccess: (c: Cohort) => {
      toast.success(t("cohorts.created", { name: c.name }));
      onOpenChange(false);
      void navigate({ href: `${base}/cohorts/${encodeURIComponent(c.id)}` });
    },
    onError: (e: Error) => setError(errorMessage(e)),
  };
  const create = useOpMutation<Cohort>("cohorts.create", done);
  const fromInsight = useOpMutation<Cohort>("cohorts.create_from_insight", done);

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const name = String(f.get("name"));
    const description = String(f.get("description") || "") || undefined;
    setError(null);
    if (source.kind === "insight")
      fromInsight.mutate({
        env_id: envId,
        name,
        description,
        query: source.query,
        select: source.select,
      });
    else
      create.mutate({
        project_id: projectId,
        name,
        description,
        ...(source.kind === "rules"
          ? { kind: "dynamic", definition: { match: source.match ?? "all", rules: source.rules } }
          : { kind: "static", definition: { id_type: source.idType, ids: source.ids } }),
      });
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-lg">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("cohorts.save_as")}</DialogTitle>
            <DialogDescription>
              {source.kind === "rules"
                ? t("cohorts.save_rules_body", { n: source.rules.length })
                : source.kind === "ids"
                  ? t("cohorts.save_ids_body", { n: source.ids.length })
                  : t("cohorts.save_insight_body")}
            </DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("cohorts.name")}</FieldLabel>
              <Input name="name" required maxLength={200} />
            </Field>
            <OptionalFields>
              <OptionalField label={t("cohorts.description")}>
                <Field>
                  <FieldLabel>{t("cohorts.description")}</FieldLabel>
                  <Textarea name="description" rows={2} />
                </Field>
              </OptionalField>
            </OptionalFields>
            {error && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={create.isPending || fromInsight.isPending}>
              {t("cohorts.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
