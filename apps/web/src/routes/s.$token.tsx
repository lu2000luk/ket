// `/s/$token` (08 §2.14, OD-15): a shared dashboard or insight for people without a Ket account, and the page an
// embed frames. A stripped read-only shell: no navigation, agent or command palette. The token is the only
// credential (`shares.view`); viewers pick a range the share allows and refresh, nothing else. Signed embed URLs
// carry `exp`, `filters` and `sig`, passed through as they came; `?theme=light|dark` pins the theme for embeds.
// A link created with downloads on offers an Export menu (`shares.export`, 15 §6.9): CSV/XLSX files from the
// server, PNG drawn here from the server's SVG chart (both masked, rate limited and audited server side).

import { useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Check, ChevronDown, Download, Lock, RefreshCw } from "lucide-react";
import { type CSSProperties, type ReactNode, useEffect, useState } from "react";
import {
  AstResult,
  GAP_PX,
  HEADER_PX,
  Markdown,
  ROW_PX,
  StatValue,
  tilePx,
} from "@/components/dashboards/tile";
import { isRange, type Range } from "@/components/filter-bar";
import { EntityIcon } from "@/components/icons/entity-icon";
import { KindLabel } from "@/components/insights/kinds";
import type { Viz } from "@/components/insights/result-view";
import { Panel } from "@/components/page";
import { ChartSkeleton, EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Menu, MenuGroup, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Skeleton } from "@/components/ui/skeleton";
import { ApiError, useApi, useOpQuery } from "@/lib/api";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import type { InsightResult } from "@/lib/insights/types";
import {
  base64Blob,
  EXPORT_FORMATS,
  limiter,
  type SharedTile,
  type SharedView,
  type ShareExportFile,
  type ShareExportFormat,
  type SignedParams,
  saveBlob,
  svgToPng,
} from "@/lib/shares";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

interface Search extends SignedParams {
  range?: Range;
  theme?: "light" | "dark";
}

export const Route = createFileRoute("/s/$token")({
  validateSearch: (s: Record<string, unknown>): Search => ({
    ...(isRange(s.range) ? { range: s.range } : {}),
    ...(s.theme === "light" || s.theme === "dark" ? { theme: s.theme } : {}),
    ...(s.exp != null && Number.isInteger(Number(s.exp)) ? { exp: Number(s.exp) } : {}),
    ...(typeof s.filters === "string" ? { filters: s.filters } : {}),
    ...(typeof s.sig === "string" ? { sig: s.sig } : {}),
  }),
  head: () => ({ meta: [{ title: "Shared · Ket" }, { name: "robots", content: "noindex" }] }),
  component: SharedPage,
});

// a missing or dead link answers 404 (no oracle): never retried; overload (429) and outages are
const retry = (n: number, e: unknown) =>
  n < 2 && !(e instanceof ApiError && e.status < 500 && e.status !== 429);
// a 429 says when to come back
const retryDelay = (n: number, e: unknown) =>
  e instanceof ApiError && e.retryAfter ? e.retryAfter * 1000 : Math.min(1000 * 2 ** n, 30_000);
// tiles run 3 at a time: the server runs at most 4 queries of one share at once (`Shares.slot`)
const tileRuns = limiter(3);

function SharedPage() {
  const { token } = Route.useParams();
  const search = Route.useSearch();
  const navigate = useNavigate();
  const qc = useQueryClient();
  const signed = {
    ...(search.exp != null ? { exp: search.exp } : {}),
    ...(search.filters ? { filters: search.filters } : {}),
    ...(search.sig ? { sig: search.sig } : {}),
  };
  const input = { token, ...signed, ...(search.range ? { range: search.range } : {}) };
  const view = useOpQuery<SharedView>("shares.view", input, {
    retry,
    retryDelay,
    refetchOnWindowFocus: false,
  });
  const [refreshedAt, setRefreshedAt] = useState(() => Date.now());

  useEffect(() => {
    if (!search.theme) return;
    document.documentElement.classList.toggle("dark", search.theme === "dark");
  }, [search.theme]);

  if (view.isError) {
    const gone = view.error instanceof ApiError && [401, 404].includes(view.error.status);
    return (
      <Frame>
        <div className="flex flex-1 items-center justify-center p-6">
          {gone ? (
            <EmptyState
              variant="error"
              icon={<Lock aria-hidden />}
              level={1}
              title={t("share.gone")}
              description={t("share.gone_body")}
            />
          ) : (
            <QueryError error={view.error} retry={() => void view.refetch()} className="" />
          )}
        </div>
      </Frame>
    );
  }
  if (!view.data) return <SharedSkeleton />;

  const v = view.data;
  const embed = v.share.mode === "embed";
  const formats = EXPORT_FORMATS.filter((f) => v.share.export_formats?.includes(f));
  const tileInput = { token, ...signed, range: v.range };
  const setRange = (r: Range) =>
    void navigate({
      to: ".",
      replace: true,
      search: ((prev: Search) => ({ ...prev, range: r })) as never,
    });
  const refresh = () => {
    setRefreshedAt(Date.now());
    void qc.invalidateQueries({ queryKey: ["shares.view"] });
  };

  return (
    <Frame>
      <header
        className={cn(
          "flex min-w-0 flex-wrap items-start justify-between gap-x-4 gap-y-3 px-4 lg:px-6",
          embed ? "pt-4" : "border-b pt-6 pb-4",
        )}
      >
        <div className="flex min-w-0 flex-1 flex-col gap-1">
          <h1
            className={cn(
              "flex min-w-0 items-center gap-2 break-words",
              embed ? "text-section" : "text-title",
            )}
          >
            {v.target.icon && <EntityIcon icon={v.target.icon} size={embed ? 16 : 24} />}
            <span className="min-w-0">{v.target.name}</span>
          </h1>
          {v.target.description && !embed && (
            <p className="max-w-prose text-body text-muted-foreground">{v.target.description}</p>
          )}
          <p className="text-meta text-muted-foreground">
            <time dateTime={new Date(refreshedAt).toISOString()}>
              {t("share.updated", { ago: formatAgo(new Date(refreshedAt).toISOString()) })}
            </time>
            {" · "}
            {t("share.timezone", { tz: v.share.timezone })}
          </p>
        </div>
        <div className="flex shrink-0 items-center gap-2">
          <RangeMenu range={v.range} ranges={v.ranges} onPick={setRange} />
          {v.target.type === "insight" && formats.length > 0 && v.target.tiles[0]?.available && (
            <ExportMenu input={tileInput} tileId="insight" formats={formats} />
          )}
          <Button
            variant="outline"
            size="icon-sm"
            aria-label={t("share.refresh")}
            title={t("share.refresh")}
            onClick={refresh}
          >
            <RefreshCw aria-hidden />
          </Button>
        </div>
      </header>

      <main className="flex-1 p-4 lg:p-6">
        {v.target.tiles.length === 0 ? (
          <div className="rounded-xl border border-dashed">
            <EmptyState title={t("share.no_tiles")} description={t("share.no_tiles_body")} />
          </div>
        ) : (
          <section
            aria-label={v.target.name}
            className="grid grid-cols-12 lg:auto-rows-(--row)"
            style={{ "--row": `${ROW_PX}px`, gap: `${GAP_PX}px` } as CSSProperties}
          >
            {v.target.tiles.map((tile) => (
              <SharedTileView
                key={tile.id}
                tile={tile}
                input={tileInput}
                timeZone={v.share.timezone}
                bare={v.target.type === "insight"}
                formats={formats}
              />
            ))}
          </section>
        )}
      </main>

      <footer className="flex flex-wrap items-center justify-between gap-2 px-4 pb-4 text-meta text-muted-foreground lg:px-6">
        <span className="inline-flex items-center gap-1.5">
          <Lock aria-hidden className="size-3.5" />
          {t("share.read_only")}
        </span>
        <span>
          {t("share.expires_on", { date: formatDateTime(v.share.expires_at) })}
          {!embed && (
            <>
              {" · "}
              <span className="font-medium text-foreground">Ket</span>
            </>
          )}
        </span>
      </footer>
    </Frame>
  );
}

function Frame({ children }: { children: ReactNode }) {
  return <div className="flex min-h-dvh flex-col bg-background text-foreground">{children}</div>;
}

function RangeMenu({
  range,
  ranges,
  onPick,
}: {
  range: Range;
  ranges: Range[];
  onPick: (r: Range) => void;
}) {
  return (
    <Menu>
      <MenuTrigger
        render={<Button variant="outline" size="sm" aria-label={t("share.range_label")} />}
      >
        {t(`range.${range}` as MessageKey)}
        <ChevronDown aria-hidden />
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuGroup>
          {ranges.map((r) => (
            <MenuItem key={r} onClick={() => onPick(r)}>
              <Check aria-hidden className={cn("size-4", r !== range && "invisible")} />
              {t(`range.${r}` as MessageKey)}
            </MenuItem>
          ))}
        </MenuGroup>
      </MenuPopup>
    </Menu>
  );
}

/** The Export menu of the shared insight (page header) or of one dashboard tile (its header). */
function ExportMenu({
  input,
  tileId,
  formats,
  label,
}: {
  input: Record<string, unknown>;
  tileId: string;
  formats: ShareExportFormat[];
  /** a tile's title: the menu is then an icon button named after it */
  label?: string;
}) {
  const api = useApi();
  const [busy, setBusy] = useState(false);
  const download = async (format: ShareExportFormat) => {
    setBusy(true);
    try {
      const timezone = Intl.DateTimeFormat().resolvedOptions().timeZone;
      const theme = document.documentElement.classList.contains("dark") ? "dark" : "light";
      const base = { ...input, tile_id: tileId, inline: true, ...(timezone ? { timezone } : {}) };
      if (format === "png") {
        const f = await api.op<ShareExportFile>("shares.export", {
          ...base,
          format: "svg",
          theme,
          width: 960,
          height: 540,
        });
        if (!f.content_base64) throw new Error(t("share.export_failed"));
        const png = await svgToPng(base64Blob(f.content_base64, "image/svg+xml"), 960, 540);
        saveBlob(png, f.name.replace(/\.svg$/, ".png"));
      } else {
        const f = await api.op<ShareExportFile>("shares.export", { ...base, format });
        if (f.content_base64) saveBlob(base64Blob(f.content_base64, f.content_type), f.name);
        else window.location.assign(f.url);
      }
    } catch (e) {
      toast.error(e, t("share.export_failed"));
    } finally {
      setBusy(false);
    }
  };
  return (
    <Menu>
      <MenuTrigger
        render={
          label ? (
            <Button
              variant="ghost"
              size="icon-sm"
              loading={busy}
              aria-label={t("share.export_named", { name: label })}
              title={t("share.export")}
            />
          ) : (
            <Button variant="outline" size="sm" loading={busy} />
          )
        }
      >
        <Download aria-hidden />
        {!label && t("share.export")}
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuGroup>
          {formats.map((f) => (
            <MenuItem key={f} onClick={() => void download(f)}>
              {t(`share.download_${f}` as MessageKey)}
            </MenuItem>
          ))}
        </MenuGroup>
      </MenuPopup>
    </Menu>
  );
}

function span(tile: SharedTile) {
  return cn(
    tile.type === "stat" ? "col-span-6" : "col-span-12",
    "lg:[grid-column:span_var(--w)/span_var(--w)] lg:[grid-row:span_var(--h)/span_var(--h)]",
  );
}

/** One tile of a shared view: its own query (`shares.view` with `tile_id`), loading and failing on its own. */
function SharedTileView({
  tile,
  input,
  timeZone,
  bare,
  formats,
}: {
  tile: SharedTile;
  input: Record<string, unknown>;
  timeZone: string;
  /** a shared insight: its one tile carries no title (the page's is the insight's) */
  bare?: boolean;
  /** what the link lets viewers download (the menu of a dashboard tile) */
  formats: ShareExportFormat[];
}) {
  const style = { "--w": tile.w, "--h": tile.h } as CSSProperties;
  const title = bare ? "" : tile.title || tile.insight?.name || "";
  const bodyPx = tilePx(tile.h) - HEADER_PX - GAP_PX;

  if (tile.type === "stat")
    return (
      <Panel className={cn("flex flex-col overflow-hidden", span(tile))} style={style} data-stat>
        {tile.available ? (
          <RunTile tile={tile} input={input} timeZone={timeZone} height={bodyPx} label={title} />
        ) : (
          <div className="flex h-full min-h-24 flex-col gap-1 p-4">
            <span className="truncate text-meta text-muted-foreground">{title}</span>
            <span className="mt-auto inline-flex items-center gap-1.5 text-meta text-muted-foreground">
              <Lock aria-hidden className="size-3.5 shrink-0" />
              {t("share.tile_unavailable")}
            </span>
          </div>
        )}
      </Panel>
    );

  return (
    <Panel
      className={cn("flex min-w-0 flex-col overflow-hidden", span(tile))}
      style={style}
      data-tile={tile.id}
    >
      {title && (
        <header className="flex h-11 shrink-0 items-center gap-2 px-4">
          <h2 className="min-w-0 truncate text-section" title={title}>
            {title}
          </h2>
          {tile.insight && tile.w >= 4 && (
            <KindLabel kind={tile.insight.kind} className="shrink-0 text-meta" />
          )}
          {tile.available && tile.type !== "text" && formats.length > 0 && (
            <div className="ml-auto shrink-0">
              <ExportMenu input={input} tileId={tile.id} formats={formats} label={title} />
            </div>
          )}
        </header>
      )}
      <div className={cn("min-h-0 flex-1 overflow-auto px-4 pb-4", !title && "pt-4")}>
        <TileBody tile={tile} input={input} timeZone={timeZone} height={bodyPx} label={title} />
      </div>
    </Panel>
  );
}

function TileBody({
  tile,
  input,
  timeZone,
  height,
  label,
}: {
  tile: SharedTile;
  input: Record<string, unknown>;
  timeZone: string;
  height: number;
  label: string;
}) {
  if (tile.type === "text") return <Markdown text={tile.text ?? ""} />;
  if (!tile.available)
    return (
      <div className="flex h-full min-h-20 flex-col items-center justify-center gap-1 text-center">
        <Lock aria-hidden className="size-4 text-muted-foreground" />
        <p className="text-meta text-muted-foreground">{t("share.tile_unavailable")}</p>
      </div>
    );
  return <RunTile tile={tile} input={input} timeZone={timeZone} height={height} label={label} />;
}

function RunTile({
  tile,
  input,
  timeZone,
  height,
  label,
}: {
  tile: SharedTile;
  input: Record<string, unknown>;
  timeZone: string;
  height: number;
  label: string;
}) {
  const stat = tile.type === "stat";
  const api = useApi();
  const tileInput = { ...input, tile_id: tile.id };
  const q = useQuery({
    queryKey: ["shares.view", tileInput],
    queryFn: ({ signal }) =>
      tileRuns(() => api.op<SharedView>("shares.view", tileInput, { signal })),
    staleTime: 30_000,
    retry,
    retryDelay,
    refetchOnWindowFocus: false,
    placeholderData: (prev) => prev,
  });
  if (q.isError)
    return (
      <QueryError error={q.error} retry={() => void q.refetch()} className={stat ? "m-4" : ""} />
    );
  const result = q.data?.result as InsightResult | undefined;
  if (!result)
    return stat ? (
      <StatValue label={label} loading />
    ) : (
      <ChartSkeleton height={Math.max(height - 8, 40)} />
    );
  return (
    <AstResult
      result={result}
      viz={{ ...(tile.insight?.viz ?? {}), ...((tile.viz as Viz | null) ?? {}) }}
      stat={stat}
      label={label}
      height={height}
      timeZone={timeZone}
      fetching={q.isFetching}
    />
  );
}

function SharedSkeleton() {
  return (
    <Frame>
      <div aria-busy="true" className="flex flex-col gap-6 p-4 lg:p-6">
        <div className="flex flex-col gap-2">
          <Skeleton className="h-7 w-64" />
          <Skeleton className="h-4 w-40" />
        </div>
        <div className="grid grid-cols-12 gap-4">
          {[6, 6, 12].map((w, i) => (
            <Skeleton
              // biome-ignore lint/suspicious/noArrayIndexKey: placeholder blocks
              key={i}
              className={cn(
                "h-64 rounded-xl",
                w === 12 ? "col-span-12" : "col-span-12 lg:col-span-6",
              )}
            />
          ))}
        </div>
      </div>
    </Frame>
  );
}
