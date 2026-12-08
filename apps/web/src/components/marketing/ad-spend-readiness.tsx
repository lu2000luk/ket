// The ad spend readiness checklist (22 §10.6, #544): "N of 6 ready" on top of /attribution/spend until every item
// passes, then a chip in the header. Failing items show their fixes; platforms with paid traffic and no source get a
// connect link.
import { CircleCheck, CircleDashed, Radar } from "lucide-react";
import { platformName } from "@/components/marketing/ad-spend";
import {
  type Diagnosis,
  type Fix,
  FixRow,
  type ReadinessItem,
  SafeBatch,
  useApplyFix,
} from "@/components/marketing/ad-spend-fixes";
import { useScope } from "@/components/marketing/shared";
import { Panel } from "@/components/page";
import { Badge } from "@/components/ui/badge";
import { useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export function useDiagnosis(days: number) {
  const { project, env } = useScope();
  return useOpQuery<Diagnosis>(
    "ad_spend.diagnose",
    { env_id: env.id, date_range: { from: `-${days}d`, timezone: project.timezone } },
    { enabled: can(project, "ad_spend:read") && can(project, "insights:read") },
  );
}

const pct = (v: unknown) => Math.round(Number(v ?? 0) * 100);

/** The second line of an item: what is missing, from its detail. */
function detail(i: ReadinessItem): string | null {
  const d = i.detail ?? {};
  switch (i.key) {
    case "spend_connected": {
      const stale = (d.stale as string[] | undefined) ?? [];
      if (!d.sources) return t("as.ready_no_source");
      return stale.length ? t("as.ready_stale", { names: stale.join(", ") }) : null;
    }
    case "coverage":
      return d.value == null
        ? t("as.ready_no_spend")
        : t("as.ready_coverage_detail", { value: pct(d.value), target: pct(d.target) });
    case "versions": {
      const due = (d.due as string[] | undefined) ?? [];
      return due.length ? t("as.ready_versions_detail", { names: due.join(", ") }) : null;
    }
    default:
      return null;
  }
}

/** The chip shown once every item passes. */
export function ReadyChip({ d }: { d: Diagnosis | undefined }) {
  if (!d || d.ready < d.total) return null;
  return (
    <Badge variant="success">
      <CircleCheck aria-hidden />
      {t("as.ready_n", { ready: d.ready, total: d.total })}
    </Badge>
  );
}

export function ReadinessPanel({ d }: { d: Diagnosis | undefined }) {
  const { project } = useScope();
  const write = can(project, "ad_spend:write");
  const applier = useApplyFix();
  if (!d || d.ready >= d.total) return null;
  const failing = d.readiness.filter((i) => !i.ok);
  const passing = d.readiness.filter((i) => i.ok);
  const connect = d.detected.map((x) => ({
    ...x,
    fix: d.fixes.find((f) => f.kind === "connect_source" && f.params?.platform === x.platform) as
      | Fix
      | undefined,
  }));
  return (
    <Panel className="flex flex-col gap-4 p-4" aria-labelledby="as-readiness">
      <div className="flex min-w-0 flex-wrap items-center justify-between gap-x-4 gap-y-2">
        <div className="flex min-w-0 items-center gap-3">
          <h2 id="as-readiness" className="text-section">
            {t("as.ready_n", { ready: d.ready, total: d.total })}
          </h2>
          <ol className="flex items-center gap-1" aria-hidden>
            {d.readiness.map((i) => (
              <li
                key={i.key}
                className={
                  i.ok ? "h-1.5 w-5 rounded-full bg-success" : "h-1.5 w-5 rounded-full bg-muted"
                }
              />
            ))}
          </ol>
        </div>
        <SafeBatch fixes={d.fixes} write={write} applier={applier} />
      </div>
      <ul className="flex flex-col divide-y">
        {failing.map((i) => {
          const line = detail(i);
          return (
            <li key={i.key} className="flex min-w-0 gap-3 py-3 first:pt-0">
              <CircleDashed aria-hidden className="mt-0.5 size-4 shrink-0 text-muted-foreground" />
              <div className="flex min-w-0 flex-1 flex-col gap-2">
                <div className="flex min-w-0 flex-col">
                  <span className="font-medium text-body">{t(`as.ready_${i.key}`)}</span>
                  {line && <span className="text-meta text-muted-foreground">{line}</span>}
                </div>
                {i.fixes.length > 0 && (
                  <div className="flex min-w-0 flex-col gap-2">
                    {i.fixes.map((f) => (
                      <FixRow key={f.id} fix={f} write={write} applier={applier} />
                    ))}
                  </div>
                )}
              </div>
            </li>
          );
        })}
        {connect.map((x) => (
          <li key={x.platform} className="flex min-w-0 gap-3 py-3 first:pt-0">
            <Radar aria-hidden className="mt-0.5 size-4 shrink-0 text-muted-foreground" />
            <div className="flex min-w-0 flex-1 flex-col gap-2">
              <span className="font-medium text-body">
                {t("as.detected", {
                  platform: platformName(x.platform),
                  n: formatNumber(x.sessions),
                })}
              </span>
              {x.fix && <FixRow fix={x.fix} write={write} applier={applier} />}
            </div>
          </li>
        ))}
      </ul>
      {passing.length > 0 && (
        <ul className="flex flex-wrap gap-x-4 gap-y-1 border-t pt-3 text-meta text-muted-foreground">
          {passing.map((i) => (
            <li key={i.key} className="inline-flex items-center gap-1.5">
              <CircleCheck aria-hidden className="size-3 shrink-0 text-success-foreground" />
              {t(`as.ready_${i.key}`)}
            </li>
          ))}
        </ul>
      )}
    </Panel>
  );
}
