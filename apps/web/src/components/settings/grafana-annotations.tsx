// The annotation sync of a `grafana` install (22 §21): which way it runs, what it takes and what the last pull did.
// The settings themselves are the install's form.
import type { Schemas } from "@ket/api";
import type { OpInput } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { Ago, Facts, Section } from "./kit";

const CHANGES = ["created", "updated", "deleted", "hidden"];

export function GrafanaAnnotations({
  config,
  input,
}: {
  config: Record<string, unknown>;
  /** the install and where it is seen from */
  input: OpInput;
}) {
  // the page the run list below reads too
  const runs = useOpPages<Schemas["IntegrationRunsListOutput"]>("integration_runs.list", {
    ...input,
    limit: 50,
  });
  const way = String(config.annotations ?? "push");
  const list = (key: string) => (Array.isArray(config[key]) ? (config[key] as string[]) : []);
  const last = runs.data?.pages
    .flatMap((p) => p.runs ?? [])
    .find((r) => r.kind === "sync" && r.finished_at);
  const changes = CHANGES.filter((k) => Number(last?.stats?.[k] ?? 0) > 0).map(
    (k) => `${t(`integrations.stat.${k}` as MessageKey)} ${formatNumber(Number(last?.stats?.[k]))}`,
  );
  return (
    <Section title={t("ann.sync")}>
      <Facts
        items={[
          [
            t("ann.sync.direction"),
            ["push", "pull", "both"].includes(way) ? t(`ann.sync.${way}` as MessageKey) : way,
          ],
          ...(way === "pull"
            ? []
            : ([
                [
                  t("ann.sync.kinds"),
                  list("annotation_kinds")
                    .map((k) => t(`ann.kind.${k}` as MessageKey))
                    .join(", ") || t("ann.sync.kinds_default"),
                ],
              ] as [string, string][])),
          ...(way === "push"
            ? []
            : ([
                [t("ann.sync.tags"), list("annotation_tags").join(", ") || t("ann.sync.tags_any")],
                [
                  t("ann.sync.every"),
                  t("ann.sync.seconds", { n: formatNumber(Number(config.poll_interval_s ?? 60)) }),
                ],
                [
                  t("ann.sync.last"),
                  last ? (
                    <span key="last" className="flex flex-col">
                      <Ago at={last.finished_at} />
                      {last.error && (
                        <span className="text-destructive-foreground">{last.error}</span>
                      )}
                    </span>
                  ) : (
                    t("ann.sync.never")
                  ),
                ],
                [t("ann.sync.changes"), changes.join(", ") || t("ann.sync.no_changes")],
              ] as [string, React.ReactNode][])),
        ]}
      />
    </Section>
  );
}
