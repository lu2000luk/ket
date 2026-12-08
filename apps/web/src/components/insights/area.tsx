// What the insights area shares: the Insights / Dashboards tabs under both list titles, the "New insight" menu
// (every kind plus an OpenTelemetry metric, ad spend and a SQL query), and where a saved insight opens (SQL insights in the SQL editor).
import { useNavigate } from "@tanstack/react-router";
import { ChevronDown, Plus } from "lucide-react";
import type { PageTab } from "@/components/page";
import { Button } from "@/components/ui/button";
import {
  Menu,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuPopup,
  MenuSeparator,
  MenuTrigger,
} from "@/components/ui/menu";
import { t } from "@/lib/i18n";
import { KINDS } from "@/lib/insights/ast";
import type { SavedInsight } from "@/lib/insights/types";
import { kindIcon, kindLabel } from "./kinds";

export const areaTabs = (base: string): PageTab[] => [
  { label: t("nav.insights"), href: `${base}/insights`, exact: true },
  { label: t("nav.dashboards"), href: `${base}/dashboards` },
  { label: t("nav.reports"), href: `${base}/reports` },
];

/** Where a saved insight opens: SQL insights in the SQL editor, the rest in the builder. */
export const insightHref = (base: string, i: Pick<SavedInsight, "id" | "query">) =>
  i.query.kind === "sql"
    ? `${base}/sql?insight=${encodeURIComponent(i.id)}`
    : `${base}/insights/${encodeURIComponent(i.id)}`;

export function NewInsightMenu({
  base,
  canSql,
  canMetric = false,
  canSpend = false,
  variant = "default",
}: {
  base: string;
  canSql: boolean;
  /** analytics:read: an OpenTelemetry metric insight (#237) */
  canMetric?: boolean;
  /** ad_spend:read: an ad spend insight (#423) */
  canSpend?: boolean;
  variant?: "default" | "outline";
}) {
  const navigate = useNavigate();
  const SqlIcon = kindIcon("sql");
  const MetricIcon = kindIcon("otel_metric");
  const SpendIcon = kindIcon("ad_spend");
  return (
    <Menu>
      <MenuTrigger render={<Button variant={variant} />}>
        <Plus aria-hidden />
        {t("insights.new")}
        <ChevronDown aria-hidden className="-me-1 opacity-70" />
      </MenuTrigger>
      <MenuPopup align="end" className="min-w-52">
        <MenuGroup>
          <MenuGroupLabel>{t("insights.new_builder")}</MenuGroupLabel>
          {KINDS.map((k) => {
            const Icon = kindIcon(k);
            return (
              <MenuItem
                key={k}
                onClick={() => void navigate({ to: `${base}/insights/new`, search: { kind: k } })}
              >
                <Icon aria-hidden />
                {kindLabel(k)}
              </MenuItem>
            );
          })}
        </MenuGroup>
        {(canSql || canMetric || canSpend) && <MenuSeparator />}
        {canMetric && (
          <MenuItem
            onClick={() =>
              void navigate({ to: `${base}/insights/new`, search: { kind: "otel_metric" } })
            }
          >
            <MetricIcon aria-hidden />
            {kindLabel("otel_metric")}
          </MenuItem>
        )}
        {canSpend && (
          <MenuItem
            onClick={() =>
              void navigate({ to: `${base}/insights/new`, search: { kind: "ad_spend" } })
            }
          >
            <SpendIcon aria-hidden />
            {kindLabel("ad_spend")}
          </MenuItem>
        )}
        {canSql && (
          <MenuItem onClick={() => void navigate({ to: `${base}/sql` })}>
            <SqlIcon aria-hidden />
            {t("insights.new_sql")}
          </MenuItem>
        )}
      </MenuPopup>
    </Menu>
  );
}
