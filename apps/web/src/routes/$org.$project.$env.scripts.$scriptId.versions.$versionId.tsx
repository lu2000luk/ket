// /scripts/$scriptId/versions/$versionId (08 §2.5): one version (main column: what changed against another version,
// side by side from `script_versions.files` or as unified patches, build diagnostics, registered hooks; 320 px
// sidebar of facts: build, commit, pinned imports, capabilities, schedules). `?against=` picks the other version
// (default the previous one), `?view=unified` the patch view.
import { useQuery } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { CircleAlert, ShieldAlert, TriangleAlert } from "lucide-react";
import { useState } from "react";
import { Panel, Section } from "@/components/page";
import { DeployDialog } from "@/components/scripts/deploy-dialog";
import { DiffEditor } from "@/components/scripts/editor-loader";
import {
  AllCapsBadge,
  allCaps,
  capDiff,
  Fact,
  Facts,
  Mono,
  When,
} from "@/components/scripts/parts";
import { useScript } from "@/components/scripts/use-script";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { useApi, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { type Out, type ScriptVersion, shortSha } from "@/lib/scripts";
import { can } from "@/lib/session";
import { cn } from "@/lib/utils";

type View = "split" | "unified";

export const Route = createFileRoute("/$org/$project/$env/scripts/$scriptId/versions/$versionId")({
  validateSearch: (s: Record<string, unknown>): { against?: string; view?: View } => ({
    ...(typeof s.against === "string" && s.against ? { against: s.against } : {}),
    ...(s.view === "unified" ? { view: "unified" as const } : {}),
  }),
  component: VersionPage,
});

interface Hook {
  hook_id?: string;
  durable?: boolean;
  timeout_ms?: number;
  priority?: number;
}

function VersionPage() {
  const { project } = Route.useRouteContext();
  const { versionId, scriptId } = Route.useParams();
  const search = Route.useSearch();
  const navigate = useNavigate();
  const script = useScript();
  const [deploying, setDeploying] = useState(false);
  const v = useOpQuery<ScriptVersion>("script_versions.get", {
    project_id: project.id,
    id: versionId,
  });
  const list = useOpQuery<Out<"script_versions.list">>("script_versions.list", {
    project_id: project.id,
    script_id: scriptId,
    limit: 100,
  });
  const others = (list.data?.versions ?? []).filter((x) => x.id !== versionId);
  const previous =
    search.against ??
    list.data?.versions?.find((x) => (x.number ?? 0) === (v.data?.number ?? 0) - 1)?.id;

  if (v.isError) return <QueryError error={v.error} retry={() => v.refetch()} className="" />;
  // the list decides whether there is a diff and what it is against
  if (!v.data || list.isPending)
    return (
      <div className="grid gap-6 lg:grid-cols-[minmax(0,1fr)_320px]" aria-busy="true">
        <Skeleton className="h-72 w-full" />
        <Skeleton className="h-72 w-full" />
      </div>
    );
  const ver = v.data;
  const manifest = (ver.manifest ?? {}) as {
    capabilities?: Record<string, unknown>;
    schedules?: { name?: string; cron?: string; tz?: string }[];
  };
  const hooks = ((ver as { hooks?: Hook[] }).hooks ?? []) as Hook[];
  const caps = Object.entries(manifest.capabilities ?? {});
  const deps = Object.entries(ver.deps ?? {});
  const diagnostics = (ver.diagnostics ?? []) as {
    severity?: string;
    message?: string;
    file?: string;
    line?: number;
    source?: string;
  }[];
  const against = others.find((x) => x.id === previous);

  return (
    <div className="flex flex-col gap-6">
      <div className="flex min-w-0 flex-wrap items-start justify-between gap-3">
        <div className="flex min-w-0 flex-col gap-1">
          <h2 className="flex flex-wrap items-center gap-2 text-section">
            <span className="tabular-nums">v{ver.number}</span>
            <StatusBadge status={ver.status} />
            <Mono className="font-normal text-muted-foreground">{ver.id}</Mono>
          </h2>
          {ver.message && <p className="break-words text-body">{ver.message}</p>}
        </div>
        <div className="flex flex-wrap items-center gap-2">
          {others.length > 0 && (
            <Select
              items={others.map((x) => ({ value: x.id ?? "", label: `v${x.number}` }))}
              value={previous ?? ""}
              onValueChange={(id) =>
                id && void navigate({ to: ".", search: { ...search, against: String(id) } })
              }
            >
              <SelectTrigger size="sm" aria-label={t("versions.compare_with")} className="w-auto">
                <span className="text-muted-foreground">{t("versions.compare_with")}</span>
                <SelectValue placeholder="—" />
              </SelectTrigger>
              <SelectPopup>
                {others.map((x) => (
                  <SelectItem key={x.id} value={x.id ?? ""}>
                    v{x.number}
                  </SelectItem>
                ))}
              </SelectPopup>
            </Select>
          )}
          {script.data && can(project, "scripts:deploy") && ver.status === "ready" && (
            <Button size="sm" onClick={() => setDeploying(true)}>
              {t("versions.deploy")}
            </Button>
          )}
        </div>
      </div>
      <div className="grid min-w-0 items-start gap-6 lg:grid-cols-[minmax(0,1fr)_320px]">
        <div className="shows-in-order flex min-w-0 flex-col gap-8">
          {diagnostics.length > 0 && (
            <Section title={t("editor.diagnostics")}>
              <Panel>
                <ul className="divide-y">
                  {diagnostics.map((d, i) => (
                    <li
                      // biome-ignore lint/suspicious/noArrayIndexKey: diagnostics have no id
                      key={i}
                      className="flex min-w-0 items-start gap-2 px-4 py-2 font-mono text-mono"
                    >
                      {d.severity === "warning" ? (
                        <TriangleAlert
                          aria-label={t("editor.warning")}
                          className="mt-0.5 size-3.5 shrink-0 text-warning-foreground"
                        />
                      ) : (
                        <CircleAlert
                          aria-label={t("editor.error")}
                          className="mt-0.5 size-3.5 shrink-0 text-destructive-foreground"
                        />
                      )}
                      <span className="min-w-0 break-all">
                        <span className="text-muted-foreground">
                          {d.file}
                          {d.line ? `:${d.line}` : ""} [{d.source}]
                        </span>{" "}
                        {d.message}
                      </span>
                    </li>
                  ))}
                </ul>
              </Panel>
            </Section>
          )}
          {previous && previous !== versionId ? (
            <Diff
              from={previous}
              to={versionId}
              fromLabel={against ? `v${against.number}` : previous}
            />
          ) : (
            <Section title={t("versions.changes")}>
              <EmptyState title={t("versions.first")} description={t("versions.first_body")} />
            </Section>
          )}
          <Section title={t("versions.hooks")}>
            {hooks.length === 0 ? (
              <p className="text-body text-muted-foreground">{t("versions.no_hooks")}</p>
            ) : (
              <Panel className="overflow-x-auto">
                <table
                  className="w-full border-collapse text-body"
                  aria-label={t("versions.hooks")}
                >
                  <thead>
                    <tr className="bg-muted text-micro text-muted-foreground">
                      <th className="h-8 px-3 text-start font-medium">{t("invocations.hook")}</th>
                      <th className="h-8 px-3 text-start font-medium">{t("versions.durable")}</th>
                      <th className="h-8 px-3 text-end font-medium">
                        {t("versions.timeout")} <span className="font-normal">(ms)</span>
                      </th>
                      <th className="h-8 px-3 text-end font-medium">{t("versions.priority")}</th>
                    </tr>
                  </thead>
                  <tbody>
                    {hooks.map((h) => (
                      <tr key={h.hook_id} className="border-t">
                        <td className="h-9 px-3 font-mono text-mono">{h.hook_id}</td>
                        <td className="h-9 px-3 text-muted-foreground">
                          {h.durable ? t("versions.yes") : t("versions.no")}
                        </td>
                        <td className="h-9 px-3 text-end tabular-nums">
                          {h.timeout_ms !== undefined ? formatNumber(h.timeout_ms) : "—"}
                        </td>
                        <td className="h-9 px-3 text-end tabular-nums">{h.priority ?? "—"}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </Panel>
            )}
          </Section>
        </div>
        <Panel className="lg:sticky lg:top-4">
          <Facts>
            <Fact label={t("versions.status")}>
              <StatusBadge status={ver.status} />
            </Fact>
            <Fact label={t("versions.created")}>
              <When at={ver.created_at} />
            </Fact>
            <Fact label={t("versions.commit")}>
              <Mono copy={ver.git_sha ?? false}>{shortSha(ver.git_sha)}</Mono>
            </Fact>
            <Fact label={t("versions.api_version")}>{ver.api_version ?? "—"}</Fact>
            <Fact label={t("versions.bundle")}>
              <span className="tabular-nums">
                {ver.bundle_bytes ? `${formatNumber(ver.bundle_bytes)} B` : "—"} ·{" "}
                {ver.build_ms !== undefined && ver.build_ms !== null
                  ? `${formatNumber(ver.build_ms)} ms`
                  : "—"}
              </span>
            </Fact>
            <Fact label={t("versions.capabilities")}>
              {allCaps(manifest.capabilities) ? (
                <AllCapsBadge caps={manifest.capabilities} />
              ) : caps.length === 0 ? (
                <span className="text-muted-foreground">{t("versions.none")}</span>
              ) : (
                <ul className="flex flex-wrap gap-1.5">
                  {caps.map(([k, val]) => (
                    <li key={k}>
                      <Badge variant="outline" className="font-mono">
                        {k}: {Array.isArray(val) ? val.join(", ") : String(val)}
                      </Badge>
                    </li>
                  ))}
                </ul>
              )}
            </Fact>
            {(manifest.schedules ?? []).length > 0 && (
              <Fact label={t("versions.schedules")}>
                <ul className="flex flex-col gap-1">
                  {(manifest.schedules ?? []).map((s) => (
                    <li key={s.name} className="flex flex-col">
                      <span className="font-mono text-mono">{s.name}</span>
                      <span className="text-meta text-muted-foreground">
                        {s.cron} {s.tz}
                      </span>
                    </li>
                  ))}
                </ul>
              </Fact>
            )}
            <Fact label={t("versions.deps")}>
              {deps.length === 0 ? (
                <span className="text-muted-foreground">{t("versions.none")}</span>
              ) : (
                <ul className="flex flex-col gap-1">
                  {deps.map(([pkg, d]) => (
                    <li key={pkg} className="flex justify-between gap-2 font-mono text-mono">
                      <span className="truncate">{pkg}</span>
                      <span className="text-muted-foreground">
                        {String((d as { version?: string })?.version ?? "?")}
                      </span>
                    </li>
                  ))}
                </ul>
              )}
            </Fact>
          </Facts>
        </Panel>
      </div>
      {script.data && deploying && (
        <DeployDialog
          open
          onOpenChange={(o) => !o && setDeploying(false)}
          script={script.data}
          version={() => Promise.resolve(ver)}
        />
      )}
    </div>
  );
}

/** Lines of a file, for sizing its diff editor. */
const lineCount = (s?: string) => (s ? s.split("\n").length : 0);

/** `script_versions.diff` summary, then each changed file side by side (`script_versions.files`) or unified. */
function Diff({ from, to, fromLabel }: { from: string; to: string; fromLabel: string }) {
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  const navigate = useNavigate();
  const api = useApi();
  const view: View = search.view ?? "split";
  const d = useOpQuery<Out<"script_versions.diff">>("script_versions.diff", {
    project_id: project.id,
    from,
    to,
  });
  const sources = useQuery({
    queryKey: ["script-version-sources", project.id, from, to],
    queryFn: async () => {
      const [a, b] = await Promise.all(
        [from, to].map((id) =>
          api.op<Out<"script_versions.files">>("script_versions.files", {
            project_id: project.id,
            id,
          }),
        ),
      );
      return { from: a.files ?? {}, to: b.files ?? {} };
    },
    enabled: view === "split",
    staleTime: Number.POSITIVE_INFINITY,
  });

  if (d.isError) return <QueryError error={d.error} retry={() => d.refetch()} className="" />;
  const diff = d.data;
  const files = diff?.files ?? [];
  const added = files.filter((f) => f.status === "added").length;
  const removed = files.filter((f) => f.status === "removed").length;
  const escalation = diff?.capabilities?.escalation ?? [];

  return (
    <Section
      title={t("versions.changes_since", { from: fromLabel })}
      actions={
        <Tabs
          value={view}
          onValueChange={(v) =>
            void navigate({
              to: ".",
              replace: true,
              search: { ...search, view: v === "unified" ? "unified" : undefined },
            })
          }
        >
          <TabsList aria-label={t("versions.view")}>
            <TabsTab value="split">{t("versions.split")}</TabsTab>
            <TabsTab value="unified">{t("versions.unified")}</TabsTab>
          </TabsList>
        </Tabs>
      }
    >
      {!diff ? (
        <Skeleton className="h-48 w-full" />
      ) : (
        <div className="flex min-w-0 flex-col gap-4">
          {escalation.length > 0 && (
            <Alert variant="warning" role="note">
              <ShieldAlert aria-hidden />
              <AlertTitle>{t("versions.escalation")}</AlertTitle>
              <AlertDescription className="font-mono">{capDiff(escalation)}</AlertDescription>
            </Alert>
          )}
          <p className="text-meta text-muted-foreground">
            {t("versions.changes_summary", {
              files: formatNumber(files.length),
              added: formatNumber(added),
              removed: formatNumber(removed),
            })}
          </p>
          <ChangeChips diff={diff} />
          {/* sources gone (purged) or failing: one error, and each file falls back to its patch */}
          {view === "split" && sources.isError && (
            <QueryError error={sources.error} retry={() => sources.refetch()} className="" />
          )}
          {files.length === 0 ? (
            <p className="text-body text-muted-foreground">{t("versions.no_file_changes")}</p>
          ) : (
            files.map((f) => (
              <Panel key={f.path} className="overflow-hidden" aria-label={f.path}>
                <div className="flex h-9 items-center gap-2 border-b bg-muted px-3">
                  <span className="min-w-0 truncate font-mono text-mono" title={f.path}>
                    {f.path}
                  </span>
                  <StatusBadge
                    status={f.status}
                    tone={
                      f.status === "added" ? "success" : f.status === "removed" ? "error" : "info"
                    }
                  />
                </div>
                {view === "split" && !sources.isError ? (
                  !sources.data ? (
                    <Skeleton className="h-40 w-full rounded-none" />
                  ) : (
                    <div
                      style={{
                        height: `${Math.min(
                          480,
                          Math.max(
                            120,
                            18 *
                              Math.max(
                                lineCount(sources.data.from[f.path ?? ""]),
                                lineCount(sources.data.to[f.path ?? ""]),
                              ) +
                              24,
                          ),
                        )}px`,
                      }}
                    >
                      <DiffEditor
                        path={f.path ?? ""}
                        original={sources.data.from[f.path ?? ""] ?? ""}
                        modified={sources.data.to[f.path ?? ""] ?? ""}
                        label={t("versions.diff_of", { path: f.path ?? "" })}
                      />
                    </div>
                  )
                ) : (
                  <Patch patch={f.patch ?? ""} />
                )}
              </Panel>
            ))
          )}
        </div>
      )}
    </Section>
  );
}

function ChangeChips({ diff }: { diff: Out<"script_versions.diff"> }) {
  const chips: { label: string; tone: string }[] = [
    ...(diff.hooks?.added ?? []).map((h) => ({
      label: `+ ${h}`,
      tone: "text-success-foreground",
    })),
    ...(diff.hooks?.removed ?? []).map((h) => ({
      label: `− ${h}`,
      tone: "text-destructive-foreground",
    })),
    ...(diff.capabilities?.removed ?? []).map((c) => ({
      label: `${t("versions.caps_removed")}: ${capDiff([c], "-")}`,
      tone: "text-muted-foreground",
    })),
    ...(diff.deps ?? []).map((x) => ({
      label: `${x.package} ${x.from ?? "∅"} → ${x.to ?? "∅"}`,
      tone: "text-muted-foreground",
    })),
    ...(diff.package_json_changed
      ? [{ label: t("versions.package_json_changed"), tone: "text-muted-foreground" }]
      : []),
  ];
  if (chips.length === 0) return null;
  return (
    <ul className="flex flex-wrap gap-1.5" aria-label={t("versions.other_changes")}>
      {chips.map((c) => (
        <li
          key={c.label}
          className={cn(
            "inline-flex h-6 items-center rounded-sm border px-2 font-mono text-mono",
            c.tone,
          )}
        >
          {c.label}
        </li>
      ))}
    </ul>
  );
}

/** A unified patch with line colors from the semantic tokens (and a +/− sign, never color alone). */
function Patch({ patch }: { patch: string }) {
  return (
    <pre className="max-h-[480px] overflow-auto py-1 font-mono text-mono">
      {patch.split("\n").map((line, i) => (
        <div
          // biome-ignore lint/suspicious/noArrayIndexKey: patch lines have no id
          key={i}
          className={cn(
            "px-3",
            line.startsWith("+")
              ? "bg-success/10 text-success-foreground"
              : line.startsWith("-")
                ? "bg-destructive/10 text-destructive-foreground"
                : line.startsWith("...")
                  ? "bg-info/10 text-muted-foreground"
                  : undefined,
          )}
        >
          {line || " "}
        </div>
      ))}
    </pre>
  );
}
