// Reasoning effort pickers (04 §5.3): the chosen model's levels as ai_catalog.list serves them (`effort_levels` /
// `default_effort`: the catalog row's, else the param matrix's), "Default" first and the model's default marked.
// With no model, or a model whose levels are not known, every level is offered with a hint.
import { useQueries } from "@tanstack/react-query";
import {
  Ban,
  Gauge,
  type LucideIcon,
  Signal,
  SignalHigh,
  SignalLow,
  SignalMedium,
  SignalZero,
  Zap,
} from "lucide-react";
import { catalogQuery } from "@/components/ai/model-combobox";
import { useEnvScope, useProviders } from "@/components/ai/parts";
import { Choice, type Option } from "@/components/data/parts";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { type CatalogModel, EFFORTS } from "@/lib/ai";
import { opQuery, useApi } from "@/lib/api";
import { t } from "@/lib/i18n";

const ICON: Record<string, LucideIcon> = {
  none: Ban,
  minimal: SignalZero,
  low: SignalLow,
  medium: SignalMedium,
  high: SignalHigh,
  xhigh: Signal,
  max: Zap,
};

/** A catalog row's efforts: its levels (null when not known: any level is sent) and its default. */
export function modelEfforts(
  row: Pick<CatalogModel, "effort_levels" | "default_effort"> | null | undefined,
): { levels: string[] | null; def: string | null } {
  return {
    levels: row?.effort_levels?.length ? row.effort_levels : null,
    def: row?.default_effort ?? null,
  };
}

/**
 * The options of an effort select: Default (value "") first, then `levels` (every level when null), the model's
 * default marked; a `current` value no level lists stays visible rather than silently replaced.
 */
export function effortOptions(
  levels: readonly string[] | null,
  def: string | null,
  current: string,
): Option[] {
  const list: string[] = [...(levels ?? EFFORTS)];
  if (current && !list.includes(current)) list.push(current);
  return [
    { value: "", label: t("aio.effort_default"), icon: <Gauge aria-hidden /> },
    ...list.map((e) => {
      const I = ICON[e] ?? Gauge;
      return {
        value: e,
        label: e === def ? t("aio.effort_is_default", { level: e }) : e,
        icon: <I aria-hidden />,
      };
    }),
  ];
}

/** The catalog rows of direct names `<slug>/<model>` (aliases and unknown names map to null). */
export function useCatalogRows(names: string[]): Map<string, CatalogModel | null> {
  const { env } = useEnvScope();
  const api = useApi();
  const list = useProviders().data?.providers ?? [];
  const results = useQueries({
    queries: names.map((n) => {
      const filter = catalogQuery(n, undefined, list);
      return {
        ...opQuery<{ models: CatalogModel[] }>(api, "ai_catalog.list", {
          env_id: env.id,
          limit: 50,
          ...filter,
        }),
        // only a `<slug>/<model>` of a known provider can be a catalog row
        enabled: !!filter.provider_id,
        retry: false,
        staleTime: 60_000,
      };
    }),
  });
  return new Map(
    names.map((n, i) => [n, results[i]?.data?.models.find((m) => m.model === n) ?? null]),
  );
}

/** An effort select that follows `model` (a direct name; an alias or a free name gets every level). */
export function EffortField({
  label,
  model,
  value,
  onChange,
}: {
  label: string;
  model: string;
  value: string;
  onChange: (v: string) => void;
}) {
  const { levels, def } = modelEfforts(useCatalogRows(model ? [model] : []).get(model));
  return (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Choice
        label={label}
        className="w-full"
        value={value}
        options={effortOptions(levels, def, value)}
        onChange={onChange}
      />
      {levels ? null : <FieldDescription>{t("aio.effort_levels_unknown")}</FieldDescription>}
    </Field>
  );
}
