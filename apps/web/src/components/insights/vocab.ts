// Suggestions for the builders: the project's event and property definitions, cohorts and the env's group types.
// Each list is fetched only with the permission that reads it; a failed list just leaves the input free text.
import type { Schemas } from "@ket/api";
import { type IconSpec, iconOf } from "@/components/icons/entity-icon";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can, type MeEnv, type MeProject } from "@/lib/session";

export interface Vocab {
  events: string[];
  /** the events' icons (owner item 3n) */
  eventIcons: ReadonlyMap<string, IconSpec>;
  props: string[];
  cohorts: { id: string; name: string }[];
  groupTypes: string[];
}

/** One analytics source a query can count (`insights.sources`). */
export type AnalyticsSource = NonNullable<Schemas["InsightsSourcesOutput"]["sources"]>[number];

/** The analytics sources of `env`: Ket's SDK, everything, each import kind and each import. */
export function useAnalyticsSources(project: MeProject, env: MeEnv): AnalyticsSource[] {
  const q = useOpQuery<Schemas["InsightsSourcesOutput"]>(
    "insights.sources",
    { env_id: env.id },
    { enabled: can(project, "insights:read") },
  );
  return q.data?.sources ?? [];
}

/**
 * What a source picker offers: `sdk`, `all`, the import kinds, and single imports where a kind has several. Empty
 * without an import, so the pickers hide. `value` stays an option when its import is gone.
 */
export function sourceOptions(
  sources: AnalyticsSource[],
  value?: string | null,
): { value: string; label: string }[] {
  if (!sources.some((s) => s.kind) && !value) return [];
  const several = (kind: string | null | undefined) =>
    sources.filter((s) => s.kind === kind && s.source?.startsWith("int_")).length > 1;
  const options = sources
    .filter((s) => !s.source?.startsWith("int_") || several(s.kind))
    .map((s) => ({
      value: s.source ?? "",
      label: s.aggregate_only
        ? t("source.aggregates", { name: s.name ?? "" })
        : (s.name ?? s.source ?? ""),
    }));
  if (value && !options.some((o) => o.value === value)) {
    const s = sources.find((x) => x.source === value);
    options.push({ value, label: s?.name ?? value });
  }
  return options;
}

/** The aggregate-only source a query counts (its own `source`, else the env's primary one), if it is one. */
export function aggregateSource(
  sources: AnalyticsSource[],
  source?: string | null,
): AnalyticsSource | undefined {
  const s = source ? sources.find((x) => x.source === source) : sources.find((x) => x.primary);
  return s?.aggregate_only ? s : undefined;
}

export function useVocab(project: MeProject, env: MeEnv): Vocab {
  const events = can(project, "events:read");
  const defs = useOpQuery<{ definitions: { name?: string; icon?: unknown }[] }>(
    "events.list_definitions",
    { project_id: project.id, limit: 500 },
    { enabled: events },
  );
  const props = useOpQuery<{ properties: { key?: string }[] }>(
    "events.list_properties",
    { project_id: project.id, limit: 500 },
    { enabled: events },
  );
  const cohorts = useOpQuery<{ cohorts?: { id: string; name: string }[] }>(
    "cohorts.list",
    { project_id: project.id, limit: 200 },
    { enabled: can(project, "cohorts:read") },
  );
  const groups = useOpQuery<{ group_types?: { name?: string }[] }>(
    "groups.list_types",
    { env_id: env.id },
    { enabled: can(project, "users:read") },
  );
  return {
    events: (defs.data?.definitions ?? []).flatMap((d) => (d.name ? [d.name] : [])),
    eventIcons: new Map(
      (defs.data?.definitions ?? []).flatMap((d) => {
        const icon = iconOf(d.icon);
        return d.name && icon ? [[d.name, icon] as const] : [];
      }),
    ),
    props: (props.data?.properties ?? []).flatMap((p) => (p.key ? [p.key] : [])),
    cohorts: cohorts.data?.cohorts ?? [],
    groupTypes: (groups.data?.group_types ?? []).flatMap((g) => (g.name ? [g.name] : [])),
  };
}
