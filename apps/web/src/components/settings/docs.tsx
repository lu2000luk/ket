// `/admin/docs` (30 §14.6): where the agent reads the docs (KET_DOCS_MCP as a segmented choice, Test, live status),
// the docs bundles of this release line (Refresh now, Activate, Delete), auto refresh and the docs site's health.
// Choices whose target is unset are hidden, not disabled.
import type { Schemas } from "@ket/api";
import { useQueryClient } from "@tanstack/react-query";
import { Ellipsis, ExternalLink, Power, RefreshCw, Trash2 } from "lucide-react";
import { type ReactNode, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { StatusBadge as Status } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { invalidateOp, useOpQuery } from "@/lib/api";
import { formatBytes } from "@/lib/crashes";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { settingField } from "./admin";
import { Ago, ConfirmDialog, Facts, Loaded, Section, SettingsForm, useSave } from "./kit";

type DocsStatus = Schemas["DocsStatusOutput"];
type Bundle = Schemas["DocsBundle"];
type Setting = NonNullable<Schemas["InstanceSettingsOutput"]["settings"]>[number];
type McpTest = Schemas["DocsMcpTestOutput"];

export type DocsChoice = "bundled" | "instance" | "public" | "custom";

/** The agent source choices this instance can use: the docs container and the public site only when set. */
export function docsChoices(site: DocsStatus["site"]): DocsChoice[] {
  return [
    "bundled",
    ...(site?.upstream ? (["instance"] as const) : []),
    ...(site?.public_url ? (["public"] as const) : []),
    "custom",
  ];
}

/** The choice a KET_DOCS_MCP value stands for. */
export function choiceOf(setting: unknown): DocsChoice {
  if (setting === "instance" || setting === "public") return setting;
  return typeof setting === "string" && setting.trim() ? "custom" : "bundled";
}

/** The KET_DOCS_MCP value of a choice: null (cleared) for bundled, the URL for custom. */
export function settingOf(choice: DocsChoice, url: string): string | null {
  if (choice === "bundled") return null;
  return choice === "custom" ? url.trim() : choice;
}

const mono = (v: ReactNode) => (
  <span className="font-mono text-mono [overflow-wrap:anywhere]">{v}</span>
);

function RemoteState({ remote }: { remote: NonNullable<DocsStatus["remote"]> }) {
  if (remote.breaker === "open")
    return (
      <Status status="failed" label={t("docs.remote_paused")} title={remote.error ?? undefined} />
    );
  if (remote.error) return <Status status="failed" label={remote.error} />;
  if (remote.last_check_at) return <Status status="ok" label={t("docs.remote_ok")} />;
  return <Status tone="neutral" label={t("docs.remote_unchecked")} />;
}

function TestResult({ r, hideUrl }: { r: McpTest; hideUrl?: boolean }) {
  return (
    <Facts
      items={[
        [
          t("docs.test"),
          r.ok ? (
            <Status key="ok" status="ok" label={t("docs.test_ok")} />
          ) : (
            <Status key="ok" status="failed" label={r.error ?? t("docs.test_failed")} />
          ),
        ],
        ...(hideUrl ? [] : ([[t("docs.url"), mono(r.url)]] as [string, ReactNode][])),
        ...(r.ok
          ? ([
              [t("docs.server"), [r.server, r.version].filter(Boolean).join(" ") || "—"],
              [t("docs.protocol"), r.protocol_version ?? "—", true],
              [t("docs.tools"), mono((r.tools ?? []).join(", ") || "—")],
              [t("docs.latency"), t("docs.ms", { n: formatNumber(r.latency_ms ?? 0) })],
            ] as [string, ReactNode, boolean?][])
          : []),
      ]}
    />
  );
}

function Source({
  orgId,
  status,
  setting,
}: {
  orgId: string;
  status: DocsStatus;
  setting: Setting | undefined;
}) {
  const qc = useQueryClient();
  const current = setting?.value;
  const [choice, setChoice] = useState<DocsChoice>(choiceOf(current));
  const [url, setUrl] = useState(choiceOf(current) === "custom" ? String(current) : "");
  const [result, setResult] = useState<McpTest | null>(null);
  const test = useSave<McpTest>("docs.mcp_test", setResult, null);
  const save = useSave("instance_settings.update", () => invalidateOp(qc, "docs.status"));
  const locked = setting?.source === "env";
  const choices = docsChoices(status.site);
  // a saved value outside the visible choices (its target was unset since) still shows as selected
  const shown = choices.includes(choice) ? choices : [...choices, choice];
  const next = settingOf(choice, url);
  const dirty = (next ?? "") !== (typeof current === "string" ? current : "");
  const validUrl = choice !== "custom" || /^https?:\/\/\S+$/i.test(url.trim());
  const remote = status.remote;
  return (
    <Section title={t("docs.source")} wide>
      <div className="flex flex-col gap-4">
        <SegmentedControl
          role="group"
          size="lg"
          aria-label={t("docs.source")}
          className="max-w-full flex-wrap"
        >
          {shown.map((c) => (
            <SegmentedControlItem
              key={c}
              aria-pressed={choice === c}
              data-pressed={choice === c ? "" : undefined}
              disabled={locked}
              onClick={() => {
                setChoice(c);
                setResult(null);
              }}
            >
              {t(`docs.choice.${c}`)}
            </SegmentedControlItem>
          ))}
        </SegmentedControl>
        {locked && (
          <p className="text-meta text-muted-foreground">
            {t("admin.source_env", { var: setting?.env_var ?? "KET_DOCS_MCP" })}
          </p>
        )}
        {choice === "custom" && (
          <Input
            aria-label={t("docs.custom_url")}
            placeholder="https://docs.example.com/mcp"
            className="max-w-lg font-mono"
            value={url}
            disabled={locked}
            onChange={(e) => {
              setUrl(e.target.value);
              setResult(null);
            }}
          />
        )}
        {!dirty && remote?.configured && (
          <Facts
            items={[
              [t("settings.status"), <RemoteState key="state" remote={remote} />],
              ...(choice === "custom" && remote.url === url.trim()
                ? []
                : ([[t("docs.url"), mono(remote.url ?? "—")]] as [string, ReactNode][])),
              [t("docs.version"), remote.version ?? "—"],
              [
                t("docs.latency"),
                remote.latency_ms == null
                  ? "—"
                  : t("docs.ms", { n: formatNumber(remote.latency_ms) }),
              ],
              [t("docs.last_check"), <Ago key="check" at={remote.last_check_at} />],
              ...(remote.breaker === "open" && remote.error
                ? ([
                    [
                      t("docs.last_error"),
                      <span key="error" className="[overflow-wrap:anywhere]">
                        {remote.error}
                      </span>,
                    ],
                  ] as [string, ReactNode][])
                : []),
            ]}
          />
        )}
        {result && (
          // the status above already names the URL when it is the one tested
          <TestResult
            r={result}
            hideUrl={!dirty && !!remote?.configured && remote.url === result.url}
          />
        )}
        {!locked && (choice !== "bundled" || dirty) && (
          <div className="flex flex-wrap gap-2">
            {choice !== "bundled" && (
              <Button
                size="sm"
                variant="outline"
                loading={test.isPending}
                disabled={!validUrl || (choice === "custom" && !url.trim())}
                onClick={() => test.mutate({ org_id: orgId, url: next ?? undefined })}
              >
                {t("docs.test")}
              </Button>
            )}
            {dirty && (
              <Button
                size="sm"
                loading={save.isPending}
                disabled={!validUrl}
                onClick={() => save.mutate({ org_id: orgId, docs_mcp: next })}
              >
                {t("common.save")}
              </Button>
            )}
          </div>
        )}
      </div>
    </Section>
  );
}

/** One row of the bundles table: the image's own docs first, then the downloaded bundles. */
type Row = { kind: "bundled"; active: boolean; version?: string } | { kind: "bundle"; b: Bundle };

const rowKey = (r: Row) => (r.kind === "bundled" ? "bundled" : (r.b.id ?? ""));

function BundleState({ b }: { b: Bundle }) {
  switch (b.status) {
    case "active":
      return <Status status="active" label={t("docs.active")} />;
    case "downloading":
      return <Status tone="info" label={t("docs.downloading")} />;
    case "failed":
      return <Status status="failed" label={t("docs.failed")} title={b.error ?? undefined} />;
    case "missing":
      return <Status status="missing" label={t("docs.missing")} />;
    default:
      return <Status tone="neutral" label={t("docs.ready")} />;
  }
}

function Bundles({ orgId, status }: { orgId: string; status: DocsStatus }) {
  const q = useOpQuery<Schemas["DocsBundlesListOutput"]>(
    "docs.bundles_list",
    { org_id: orgId, limit: 20 },
    // a refresh downloads in the background: poll while one is in flight
    {
      refetchInterval: (query) =>
        query.state.data?.bundles?.some((b) => b.status === "downloading") ? 3000 : false,
    },
  );
  const refresh = useSave<Schemas["DocsRefreshOutput"]>("docs.refresh", undefined, null);
  const activate = useSave("docs.activate", undefined, t("docs.activated"));
  const remove = useSave("docs.bundles_delete", undefined, t("docs.deleted"));
  const [deleting, setDeleting] = useState<Bundle | null>(null);
  const local = status.local;
  const rows: Row[] = [
    { kind: "bundled", active: local?.source !== "bundle", version: local?.version },
    ...(q.data?.bundles ?? []).map((b): Row => ({ kind: "bundle", b })),
  ];
  const auto = status.auto_refresh;
  const nodeErrors = (local?.nodes ?? []).filter((n) => n.error);
  const failed = (q.data?.bundles ?? []).filter((b) => b.status === "failed" && b.error);
  // with no bundle source a refresh can only fail: hide it
  const canRefresh = !!auto?.source_url;
  const columns: Column<Row>[] = [
    {
      id: "version",
      header: t("docs.version"),
      // versions are short: the grid's 12rem name column would push Status under the pinned actions at 768
      className: "min-w-28",
      cell: (r) =>
        r.kind === "bundled" ? (
          <span className="flex min-w-0 items-baseline gap-2">
            <span>{t("docs.bundled")}</span>
            {r.version && <span className="text-muted-foreground tabular-nums">{r.version}</span>}
          </span>
        ) : (
          <span className="tabular-nums">{r.b.version}</span>
        ),
    },
    {
      id: "commit",
      header: t("docs.commit"),
      cell: (r) =>
        r.kind === "bundle" ? (
          <span className="font-mono text-mono">{(r.b.commit ?? "").slice(0, 12)}</span>
        ) : (
          "—"
        ),
    },
    {
      id: "built",
      header: t("docs.built"),
      cell: (r) => (r.kind === "bundle" ? <Ago at={r.b.built_at} /> : "—"),
    },
    {
      id: "size",
      header: t("docs.size"),
      numeric: true,
      cell: (r) => (r.kind === "bundle" && r.b.bytes != null ? formatBytes(r.b.bytes) : "—"),
    },
    {
      id: "files",
      header: t("docs.files"),
      numeric: true,
      cell: (r) =>
        r.kind === "bundle"
          ? formatNumber(r.b.file_count ?? 0)
          : local?.source !== "bundle"
            ? formatNumber(local?.files ?? 0)
            : "—",
    },
    {
      id: "status",
      header: t("settings.status"),
      cell: (r) =>
        r.kind === "bundle" ? (
          <BundleState b={r.b} />
        ) : r.active ? (
          <Status status="active" label={t("docs.active")} />
        ) : (
          <Status tone="neutral" label={t("docs.ready")} />
        ),
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("docs.row_actions")}</span>,
      label: t("docs.row_actions"),
      hideable: false,
      sticky: true,
      cell: (r) => {
        const active = r.kind === "bundled" ? r.active : r.b.status === "active";
        const canActivate = !active && (r.kind === "bundled" || r.b.status === "ready");
        const canDelete = r.kind === "bundle" && !active && r.b.status !== "downloading";
        if (!canActivate && !canDelete) return null;
        const name = r.kind === "bundled" ? t("docs.bundled") : (r.b.commit ?? "").slice(0, 12);
        return (
          <span className="flex justify-end">
            <Menu>
              <MenuTrigger
                render={
                  <Button
                    variant="ghost"
                    size="icon-sm"
                    aria-label={t("docs.actions_for", { name })}
                  />
                }
              >
                <Ellipsis aria-hidden />
              </MenuTrigger>
              <MenuPopup align="end">
                {canActivate && (
                  <MenuItem
                    onClick={() =>
                      activate.mutate({
                        org_id: orgId,
                        bundle_id: r.kind === "bundled" ? "bundled" : r.b.id,
                      })
                    }
                  >
                    <Power aria-hidden />
                    {t("docs.activate")}
                  </MenuItem>
                )}
                {canActivate && canDelete && <MenuSeparator />}
                {canDelete && r.kind === "bundle" && (
                  <MenuItem variant="destructive" onClick={() => setDeleting(r.b)}>
                    <Trash2 aria-hidden />
                    {t("docs.delete")}
                  </MenuItem>
                )}
              </MenuPopup>
            </Menu>
          </span>
        );
      },
    },
  ];
  const lastRefresh = refresh.data;
  return (
    <Section
      title={t("docs.bundles")}
      variant="bare"
      description={
        canRefresh && auto?.mode && auto.mode !== "off" ? (
          <span className="tabular-nums">
            {t(auto.mode === "daily" ? "docs.auto_daily" : "docs.auto_weekly")}
            {auto.next_run_at && (
              <>
                {" · "}
                {t("docs.next_run")} <Ago at={auto.next_run_at} />
              </>
            )}
          </span>
        ) : undefined
      }
      actions={
        canRefresh && (
          <Button
            size="sm"
            variant="outline"
            loading={refresh.isPending}
            onClick={() => refresh.mutate({ org_id: orgId })}
          >
            <RefreshCw aria-hidden />
            {t("docs.refresh")}
          </Button>
        )
      }
    >
      <div className="flex flex-col gap-3">
        {lastRefresh?.skipped && (
          <p role="status" className="text-meta text-muted-foreground">
            {t("docs.up_to_date")}
          </p>
        )}
        {nodeErrors.map((n) => (
          <p key={n.node} role="status" className="flex flex-wrap items-center gap-2 text-meta">
            <Status status="failed" label={n.node ?? ""} />
            <span className="text-muted-foreground [overflow-wrap:anywhere]">{n.error}</span>
          </p>
        ))}
        {failed.map((b) => (
          <p key={b.id} role="status" className="flex flex-wrap items-center gap-2 text-meta">
            <Status status="failed" label={(b.commit ?? "").slice(0, 12)} />
            <span className="text-muted-foreground [overflow-wrap:anywhere]">{b.error}</span>
          </p>
        ))}
        <DataGrid
          id="admin-docs-bundles"
          label={t("docs.bundles")}
          columns={columns}
          rows={q.isPending ? undefined : rows}
          loading={q.isPending}
          rowKey={rowKey}
          controls={false}
        />
      </div>
      <ConfirmDialog
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("docs.delete_title", { commit: (deleting?.commit ?? "").slice(0, 12) })}
        description={t("docs.delete_body")}
        confirmLabel={t("docs.delete")}
        pending={remove.isPending}
        onConfirm={() => deleting && remove.mutate({ org_id: orgId, bundle_id: deleting.id })}
      />
    </Section>
  );
}

function Site({ site }: { site: NonNullable<DocsStatus["site"]> }) {
  return (
    <Section
      title={t("docs.site")}
      actions={
        site.url && (
          <Button
            size="sm"
            variant="outline"
            render={<a href={site.url} target="_blank" rel="noreferrer" />}
          >
            <ExternalLink aria-hidden />
            {t("docs.open")}
          </Button>
        )
      }
    >
      {site.upstream && (
        <Facts
          items={[
            [
              t("docs.container"),
              site.upstream_healthy ? (
                <Status key="h" status="ok" label={t("docs.healthy")} />
              ) : (
                <Status
                  key="h"
                  status="failed"
                  label={site.upstream_error ?? t("docs.unreachable")}
                />
              ),
            ],
            [t("docs.upstream"), mono(site.upstream)],
            [
              t("docs.latency"),
              site.upstream_latency_ms == null
                ? "—"
                : t("docs.ms", { n: formatNumber(site.upstream_latency_ms) }),
            ],
          ]}
        />
      )}
    </Section>
  );
}

/** A settings field on this page: labelled refresh modes, and a hint only when it changes what the user can do. */
export function docsField(s: Setting) {
  const f = settingField(s);
  return {
    ...f,
    wide: s.type !== "enum",
    options: f.options?.map((o) => ({ ...o, label: t(`docs.auto.${o.value}` as MessageKey) })),
    help: s.source === "env" || s.restart ? f.help : undefined,
  };
}

const PAGE_SETTINGS = ["docs_auto_refresh", "docs_public_url", "docs_bundle_url"];

function DocsSettings({ orgId, settings }: { orgId: string; settings: Setting[] }) {
  const qc = useQueryClient();
  const save = useSave("instance_settings.update", () => invalidateOp(qc, "docs.status"));
  const shown = PAGE_SETTINGS.flatMap((k) => settings.filter((s) => s.key === k));
  if (!shown.length) return null;
  return (
    <Section title={t("docs.settings")} variant="flush">
      <SettingsForm
        key={JSON.stringify(shown)}
        fields={shown.map((s) => docsField(s))}
        value={Object.fromEntries(shown.map((s) => [s.key, s.value]))}
        pending={save.isPending}
        onSave={(changes) => save.mutate({ org_id: orgId, ...changes })}
      />
    </Section>
  );
}

export function DocsAdmin({ orgId }: { orgId: string }) {
  // the remote MCP and the docs container are probed on every read: a live view
  const status = useOpQuery<DocsStatus>(
    "docs.status",
    { org_id: orgId },
    { staleTime: 0, refetchInterval: 15_000 },
  );
  const settings = useOpQuery<Schemas["InstanceSettingsOutput"]>("instance_settings.get", {
    org_id: orgId,
  });
  return (
    <Loaded q={status}>
      {(s) => (
        <Loaded q={settings}>
          {(v) => {
            const all = v.settings ?? [];
            const site = s.site;
            return (
              <>
                <Source
                  // a saved setting resets the choice
                  key={JSON.stringify(all.find((x) => x.key === "docs_mcp")?.value ?? null)}
                  orgId={orgId}
                  status={s}
                  setting={all.find((x) => x.key === "docs_mcp")}
                />
                <Bundles orgId={orgId} status={s} />
                {site?.upstream && <Site site={site} />}
                <DocsSettings orgId={orgId} settings={all} />
              </>
            );
          }}
        </Loaded>
      )}
    </Loaded>
  );
}
