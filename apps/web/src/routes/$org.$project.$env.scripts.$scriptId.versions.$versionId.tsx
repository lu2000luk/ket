// /scripts/$scriptId/versions/$versionId (08 §2.5): one version (build facts, manifest, pinned deps,
// diagnostics) and its diff against another (`?against=`, default the previous version): files, hooks,
// capabilities that need scripts:grant, deps.
import { createFileRoute } from "@tanstack/react-router";
import type { ReactNode } from "react";
import { AllCapsBadge, capDiff, Json, StatusBadge, When } from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { type Out, type ScriptVersion, shortSha } from "@/lib/scripts";

export const Route = createFileRoute("/$org/$project/$env/scripts/$scriptId/versions/$versionId")({
  validateSearch: (s: Record<string, unknown>): { against?: string } =>
    typeof s.against === "string" && s.against ? { against: s.against } : {},
  component: VersionPage,
});

function VersionPage() {
  const { project } = Route.useRouteContext();
  const { versionId, scriptId } = Route.useParams();
  const { against } = Route.useSearch();
  const v = useOpQuery<ScriptVersion>("script_versions.get", {
    project_id: project.id,
    id: versionId,
  });
  const list = useOpQuery<Out<"script_versions.list">>("script_versions.list", {
    project_id: project.id,
    script_id: scriptId,
    limit: 100,
  });
  const previous =
    against ?? list.data?.versions?.find((x) => (x.number ?? 0) === (v.data?.number ?? 0) - 1)?.id;

  if (v.isError) return <QueryError error={v.error} retry={() => v.refetch()} />;
  if (!v.data) return <Skeleton className="m-6 h-40" />;
  const ver = v.data;
  const manifest = (ver.manifest ?? {}) as {
    capabilities?: unknown;
    schedules?: { name?: string; cron?: string; tz?: string }[];
  };

  return (
    <div className="flex flex-col gap-4 p-6">
      <h2 className="flex items-center gap-3 font-semibold text-lg">
        v{ver.number} <StatusBadge status={ver.status} />
        <code className="text-muted-foreground text-xs">{ver.id}</code>
      </h2>
      <dl className="grid grid-cols-2 sm:grid-cols-4 gap-3 text-sm">
        <Fact label={t("versions.created")}>
          <When at={ver.created_at} />
        </Fact>
        <Fact label={t("versions.commit")}>
          <code>{shortSha(ver.git_sha) || "—"}</code>
        </Fact>
        <Fact label={t("versions.api_version")}>{ver.api_version}</Fact>
        <Fact label={t("versions.bundle")}>
          {ver.bundle_bytes ? `${formatNumber(ver.bundle_bytes)} B` : "—"} · {ver.build_ms ?? "—"}{" "}
          ms
        </Fact>
      </dl>
      {ver.message && <p className="text-sm">{ver.message}</p>}
      {(ver.diagnostics ?? []).length > 0 && (
        <Card>
          <CardHeader>
            <CardTitle>{t("editor.diagnostics")}</CardTitle>
          </CardHeader>
          <CardPanel>
            <Json value={ver.diagnostics} />
          </CardPanel>
        </Card>
      )}
      <div className="grid grid-cols-1 lg:grid-cols-2 gap-4">
        <Card>
          <CardHeader>
            <CardTitle>{t("versions.hooks")}</CardTitle>
          </CardHeader>
          <CardPanel>
            <Json value={ver.hooks ?? (ver.manifest as { hooks?: unknown })?.hooks ?? []} />
          </CardPanel>
        </Card>
        <Card>
          <CardHeader>
            <CardTitle>{t("versions.capabilities")}</CardTitle>
          </CardHeader>
          <CardPanel className="flex flex-col items-start gap-3">
            <AllCapsBadge caps={manifest.capabilities} />
            <Json value={manifest.capabilities ?? {}} className="w-full" />
            {(manifest.schedules ?? []).length > 0 && (
              <ul className="text-sm">
                {(manifest.schedules ?? []).map((s) => (
                  <li key={s.name}>
                    <code>{s.name}</code> {s.cron} {s.tz}
                  </li>
                ))}
              </ul>
            )}
          </CardPanel>
        </Card>
      </div>
      {ver.deps && Object.keys(ver.deps).length > 0 && (
        <Card>
          <CardHeader>
            <CardTitle>{t("versions.deps")}</CardTitle>
          </CardHeader>
          <CardPanel>
            <ul className="flex flex-wrap gap-2 text-sm">
              {Object.entries(ver.deps).map(([pkg, d]) => (
                <li key={pkg}>
                  <Badge variant="outline">
                    {pkg}@{String((d as { version?: string })?.version ?? "?")}
                  </Badge>
                </li>
              ))}
            </ul>
          </CardPanel>
        </Card>
      )}
      {previous && previous !== versionId && <Diff from={previous} to={versionId} />}
    </div>
  );
}

function Fact({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="rounded-md border p-3">
      <dt className="text-muted-foreground text-xs">{label}</dt>
      <dd>{children}</dd>
    </div>
  );
}

/** `script_versions.diff`: unified patches per file, hooks and capability changes. */
function Diff({ from, to }: { from: string; to: string }) {
  const { project } = Route.useRouteContext();
  const d = useOpQuery<Out<"script_versions.diff">>("script_versions.diff", {
    project_id: project.id,
    from,
    to,
  });
  if (d.isError) return <QueryError error={d.error} />;
  if (!d.data) return <Skeleton className="h-32" />;
  const diff = d.data;
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("versions.diff_title", { from, to })}</CardTitle>
      </CardHeader>
      <CardPanel className="flex flex-col gap-4">
        {(diff.capabilities?.escalation ?? []).length > 0 && (
          <p className="text-warning-foreground text-sm" role="note">
            {t("versions.escalation")}: {capDiff(diff.capabilities?.escalation)}
          </p>
        )}
        {(diff.capabilities?.removed ?? []).length > 0 && (
          <p className="text-sm">
            {t("versions.caps_removed")}: {capDiff(diff.capabilities?.removed, "-")}
          </p>
        )}
        {((diff.hooks?.added ?? []).length > 0 || (diff.hooks?.removed ?? []).length > 0) && (
          <p className="text-sm">
            {t("versions.hooks_added")}: {(diff.hooks?.added ?? []).join(", ") || "—"} ·{" "}
            {t("versions.hooks_removed")}: {(diff.hooks?.removed ?? []).join(", ") || "—"}
          </p>
        )}
        {(diff.deps ?? []).length > 0 && (
          <ul className="text-sm">
            {(diff.deps ?? []).map((x) => (
              <li key={x.package}>
                <code>{x.package}</code> {x.from ?? "∅"} → {x.to ?? "∅"}
              </li>
            ))}
          </ul>
        )}
        {(diff.files ?? []).length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("versions.no_file_changes")}</p>
        ) : (
          (diff.files ?? []).map((f) => (
            <section key={f.path} aria-label={f.path}>
              <h3 className="mb-1 flex items-center gap-2 font-mono text-sm">
                {f.path} <StatusBadge status={f.status} />
              </h3>
              <pre className="max-h-96 overflow-auto rounded-md border bg-muted p-2 font-mono text-xs">
                {(f.patch ?? "").split("\n").map((line, i) => (
                  <div
                    // biome-ignore lint/suspicious/noArrayIndexKey: patch lines have no id
                    key={i}
                    className={
                      line.startsWith("+")
                        ? "bg-success/10 text-success-foreground"
                        : line.startsWith("-")
                          ? "bg-destructive/10 text-destructive-foreground"
                          : undefined
                    }
                  >
                    {line || " "}
                  </div>
                ))}
              </pre>
            </section>
          ))
        )}
      </CardPanel>
    </Card>
  );
}
