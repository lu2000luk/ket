// "Add models to provider" (04 §6.1 import): pick a provider models.dev lists and the Ket provider to declare its
// models on; the preview is the server's dry run of ai_catalog.import (the ids as they will be, conflicts with the
// catalog marked), redone when the prefix or conflict choice changes; Add runs it for real.
import { useEffect, useState } from "react";
import { SaveError, useEnvScope, useProviders } from "@/components/ai/parts";
import { Choice } from "@/components/flags/choice";
import { ListSkeleton } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Label } from "@/components/ui/label";
import { Picker } from "@/components/ui/picker";
import { type CatalogModel, perMtok, shortTokens } from "@/lib/ai";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { type MessageKey, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

interface Source {
  id: string;
  name: string;
  api: string | null;
  models: number;
}

type Status = "add" | "overwrite" | "skip" | "duplicate" | "invalid";

export interface ImportPlan {
  added: number;
  overwritten: number;
  skipped: number;
  models: {
    upstream_model: string;
    source_model: string;
    status: Status;
    existing: string | null;
    data: CatalogModel["data"];
  }[];
}

/** The vendor prefix the ids share (`tencent/`), `vendor/` when they differ; null when no id has one. */
export function vendorPrefix(ids: string[]): string | null {
  const prefixes = new Set(
    ids.filter((x) => x.indexOf("/") > 0).map((x) => x.slice(0, x.indexOf("/") + 1)),
  );
  return prefixes.size === 0 ? null : prefixes.size === 1 ? [...prefixes][0] : "vendor/";
}

export function CatalogImport({ onClose }: { onClose: () => void }) {
  const { org, project } = useEnvScope();
  const providers = useProviders();
  const sources = useOpPages<{ providers: Source[]; next: string | null }>(
    "ai_catalog.import_sources",
    { org_id: org.id, limit: 200 },
  );
  // the picker filters on the client: load every page (a few hundred providers)
  useEffect(() => {
    if (sources.hasNextPage && !sources.isFetchingNextPage) void sources.fetchNextPage();
  }, [sources.hasNextPage, sources.isFetchingNextPage, sources.fetchNextPage]);
  const [source, setSource] = useState<string | null>(null);
  const [target, setTarget] = useState<string | null>(null);
  const [keepPrefix, setKeepPrefix] = useState(true);
  const [overwrite, setOverwrite] = useState(false);
  const input = {
    project_id: project.id,
    provider_id: target ?? "",
    source: source ?? "",
    keep_prefix: keepPrefix,
    on_conflict: overwrite ? "overwrite" : "skip",
  };
  const plan = useOpQuery<ImportPlan>(
    "ai_catalog.import",
    { ...input, dry_run: true },
    // the plan stays as shown while the dialog is open (no refetch on refocus or after the import, see COMPUTE)
    // and is dropped when it closes, so the next dialog plans afresh
    { enabled: !!source && !!target, retry: false, staleTime: Infinity, gcTime: 0 },
  );
  const slug = providers.data?.providers.find((p) => p.id === target)?.slug ?? "";
  const run = useOpMutation<ImportPlan>("ai_catalog.import", {
    onSuccess: (r) => {
      toast.success(t("ai.import_done", { n: r.added + r.overwritten, provider: slug }));
      onClose();
    },
  });
  const rows = plan.data?.models ?? [];
  const prefix = vendorPrefix(rows.map((m) => m.source_model));
  const conflicts = rows.filter((m) => m.existing && m.status !== "duplicate").length;
  const n = plan.data ? plan.data.added + plan.data.overwritten : 0;

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="lg">
        <DialogHeader>
          <DialogTitle>{t("ai.import")}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <div className="grid gap-4 sm:grid-cols-2">
            <Field>
              <FieldLabel>{t("ai.import_source")}</FieldLabel>
              <Picker
                label={t("ai.import_source")}
                className="w-full"
                placeholder={t("ai.import_pick_source")}
                options={(sources.data?.pages ?? []).flatMap((p) =>
                  p.providers.map((s) => ({
                    value: s.id,
                    label: s.name,
                    hint: t("ai.import_models_n", { n: s.models }),
                  })),
                )}
                value={source}
                onChange={setSource}
              />
            </Field>
            <Field>
              <FieldLabel>{t("ai.import_target")}</FieldLabel>
              <Choice
                label={t("ai.import_target")}
                className="w-full"
                placeholder={t("ai.pick_provider")}
                value={target}
                options={(providers.data?.providers ?? []).map((p): [string, string] => [
                  p.id,
                  p.slug,
                ])}
                onChange={setTarget}
              />
            </Field>
          </div>
          <SaveError error={sources.error ?? plan.error} />
          {(prefix || conflicts > 0 || overwrite) && (
            <div className="flex flex-col gap-2">
              {prefix && (
                <Label className="flex items-center gap-2 font-normal">
                  <Checkbox
                    checked={keepPrefix}
                    onCheckedChange={(v) => setKeepPrefix(v === true)}
                  />
                  {t("ai.import_keep_prefix", { prefix })}
                </Label>
              )}
              {(conflicts > 0 || overwrite) && (
                <Label className="flex items-center gap-2 font-normal">
                  <Checkbox checked={overwrite} onCheckedChange={(v) => setOverwrite(v === true)} />
                  {t("ai.import_overwrite", { n: conflicts })}
                </Label>
              )}
            </div>
          )}
          {source &&
            target &&
            (plan.isPending ? <ListSkeleton rows={6} /> : <Preview plan={plan.data} />)}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          <Button
            disabled={!plan.data || n === 0 || plan.isFetching}
            loading={run.isPending}
            onClick={() => run.mutate({ ...input, dry_run: false })}
          >
            {n === 0 ? t("ai.import_add") : t("ai.import_add_n", { n })}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

const TONE: Record<Status, "warning" | "secondary" | "error"> = {
  add: "secondary",
  overwrite: "warning",
  skip: "secondary",
  duplicate: "secondary",
  invalid: "error",
};

function Preview({ plan }: { plan: ImportPlan | undefined }) {
  if (!plan) return null;
  return (
    <div className="flex flex-col gap-2">
      <p className="text-meta text-muted-foreground tabular-nums">
        {t("ai.import_summary", { add: plan.added + plan.overwritten, skip: plan.skipped })}
      </p>
      <ul
        aria-label={t("ai.import")}
        className="max-h-80 overflow-y-auto overscroll-contain rounded-lg border"
      >
        {plan.models.map((m) => (
          <li
            key={m.source_model}
            className="flex h-9 items-center gap-3 border-b px-3 text-sm last:border-b-0"
          >
            <span
              className={`min-w-0 flex-1 truncate font-mono text-xs ${m.status === "add" || m.status === "overwrite" ? "" : "text-muted-foreground line-through"}`}
              title={m.source_model}
            >
              {m.upstream_model}
            </span>
            <span className="shrink-0 text-muted-foreground text-xs tabular-nums max-sm:hidden">
              {m.data.context_window != null && `${shortTokens(m.data.context_window)} · `}
              {perMtok(m.data.price_input)} / {perMtok(m.data.price_output)}
            </span>
            {m.status !== "add" && (
              <Badge variant={TONE[m.status]} className="shrink-0">
                {t(`ai.import_status_${m.status}` as MessageKey)}
              </Badge>
            )}
          </li>
        ))}
      </ul>
    </div>
  );
}
