// Attribution pages (08 `/attribution`, `/attribution/campaigns`, `/attribution/landing-pages`, 02 §7.12): the shared
// controls (date range, goal event, model, grouping) kept in the URL, and the tabs between the three reports.
import { useNavigate } from "@tanstack/react-router";
import { Choice } from "@/components/data/parts";
import { SuggestField } from "@/components/insights/fields";
import { useVocab } from "@/components/insights/vocab";
import { label, useScope } from "@/components/marketing/shared";
import type { PageTab } from "@/components/page";
import { t } from "@/lib/i18n";

export const RANGES = ["7d", "30d", "90d"] as const;
export const MODELS = [
  "last_non_direct",
  "first_touch",
  "last_touch",
  "linear",
  "time_decay",
  "position_based",
] as const;
export const GROUPS = [
  "channel",
  "campaign",
  "source",
  "source_medium",
  "channel_campaign",
] as const;
export type Model = (typeof MODELS)[number];

export interface AttrSearch {
  range?: (typeof RANGES)[number];
  goal?: string;
  model?: Model;
  by?: (typeof GROUPS)[number];
}

export function parseAttrSearch(s: Record<string, unknown>): AttrSearch {
  const out: AttrSearch = {};
  if (RANGES.includes(s.range as never)) out.range = s.range as AttrSearch["range"];
  if (typeof s.goal === "string" && s.goal.length > 0 && s.goal.length <= 200) out.goal = s.goal;
  if (MODELS.includes(s.model as never)) out.model = s.model as Model;
  if (GROUPS.includes(s.by as never)) out.by = s.by as AttrSearch["by"];
  return out;
}

/** The report input every attribution Op shares. */
export function reportInput(s: AttrSearch, timezone: string) {
  const days = Number.parseInt(s.range ?? "30d", 10);
  return {
    date_range: { from: `-${days}d`, timezone },
    goals: s.goal ? [{ name: s.goal, event: s.goal }] : [],
  };
}

/** `spend`: the viewer reads ad spend (the Ad spend tab, 22 §10). */
export function attributionTabs(base: string, spend = false): PageTab[] {
  return [
    { label: t("mk.attribution"), href: `${base}/attribution`, exact: true },
    { label: t("mk.campaigns"), href: `${base}/attribution/campaigns` },
    { label: t("mk.landing_pages"), href: `${base}/attribution/landing-pages` },
    { label: t("mk.explorer"), href: `${base}/attribution/explorer` },
    ...(spend ? [{ label: t("mk.ad_spend"), href: `${base}/attribution/spend` }] : []),
  ];
}

export function AttrControls({
  search,
  model = "single",
  groupBy,
}: {
  search: AttrSearch;
  /** "none": landing pages have no model */
  model?: "single" | "none";
  groupBy?: boolean;
}) {
  const { project, env } = useScope();
  const vocab = useVocab(project, env);
  const navigate = useNavigate();
  const set = (patch: Partial<AttrSearch>) =>
    navigate({
      to: ".",
      search: ((s: AttrSearch) => ({ ...s, ...patch })) as never,
      replace: true,
    });
  return (
    <div className="flex flex-wrap items-end gap-2">
      <Choice
        label={t("mk.range")}
        size="sm"
        value={search.range ?? "30d"}
        onChange={(v) => set({ range: v as AttrSearch["range"] })}
        options={RANGES.map((r) => ({ value: r, label: label("range", r) }))}
      />
      <SuggestField
        label={t("mk.goal")}
        hideLabel
        className="w-56"
        placeholder={t("mk.goal_placeholder")}
        value={search.goal ?? ""}
        items={vocab.events}
        icons={vocab.eventIcons}
        onChange={(v) => set({ goal: v || undefined })}
      />
      {model === "single" && (
        <Choice
          label={t("mk.model")}
          size="sm"
          value={search.model ?? "last_non_direct"}
          onChange={(v) => set({ model: v as Model })}
          options={MODELS.map((m) => ({ value: m, label: label("model", m) }))}
        />
      )}
      {groupBy && (
        <Choice
          label={t("mk.group_by")}
          size="sm"
          value={search.by ?? "channel"}
          onChange={(v) => set({ by: v as AttrSearch["by"] })}
          options={GROUPS.map((g) => ({ value: g, label: label("by", g) }))}
        />
      )}
    </div>
  );
}
