// The context menu of a chart's points (DESIGN.md "Context menus"): a bucket, a bar, a funnel step, a retention cell.
// It is headed by the point, offers what a click on it does, copies its values, and then the menu of the tile it is in.
import { ChartSpline } from "lucide-react";
import { type ComponentProps, useContext } from "react";
import {
  type ActionList,
  type At,
  CardActions,
  ContextMenu,
  copyAction,
} from "@/components/ui/action-menu";
import { t } from "@/lib/i18n";

export interface ChartPoint {
  title: string;
  /** what the point shows, already formatted */
  values: { label: string; text: string }[];
  /** what a click on the point does (insights: save its users as a cohort) */
  onSelect?: () => void;
}

export function pointActions(p: ChartPoint): ActionList {
  const [one, ...more] = p.values;
  return [
    { heading: p.title },
    !!p.onSelect && {
      id: "select",
      label: t("cohort.title"),
      icon: <ChartSpline aria-hidden />,
      onSelect: p.onSelect,
    },
    !!one &&
      copyAction(
        "copy-value",
        t(more.length ? "chart.copy_values" : "json.copy_value"),
        more.length ? p.values.map((v) => `${v.label}\t${v.text}`).join("\n") : one.text,
      ),
    copyAction("copy-point", t("chart.copy_label"), p.title),
  ];
}

/** Wraps a chart's plot; `point` finds what was clicked, or null between points (the tile's menu alone). */
export function PointMenu({
  point,
  extra,
  ...props
}: Omit<ComponentProps<typeof ContextMenu>, "actions"> & {
  point: (at: At) => ChartPoint | null;
  /** the chart's own actions at the pointer; the tile's with the same id give way */
  extra?: (at: At) => ActionList;
}) {
  const tile = useContext(CardActions);
  return (
    <ContextMenu
      {...props}
      actions={(at) => {
        const p = point(at);
        const own = extra?.(at) ?? [];
        const ids = new Set(
          own.flatMap((a) => (a && typeof a === "object" && "id" in a ? a.id : [])),
        );
        const rest = tile.filter(
          (a) => !(a && typeof a === "object" && "id" in a && ids.has(a.id)),
        );
        return p
          ? [...pointActions(p), "separator", ...own, "separator", ...rest]
          : [...own, "separator", ...rest];
      }}
    />
  );
}

/** The index in the nearest `data-point` of what was clicked. */
export const pointIndex = ({ target }: At): number | null => {
  const i = target.closest("[data-point]")?.getAttribute("data-point");
  return i == null ? null : Number(i);
};
