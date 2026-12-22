// "Import Grafana dashboard" (26 §19.2): a file (chosen, dropped or pasted), a URL (a grafana.com dashboard page) or
// pasted JSON, then what `dashboards.import_grafana_preview` makes of it: the data sources to map and every panel
// with its status and a checkbox, grouped by Grafana's rows. `dashboards.import_grafana` creates the dashboard.
import { FileJson, Minus, Plus, Upload } from "lucide-react";
import { type ReactNode, useMemo, useRef, useState } from "react";
import { Choice } from "@/components/data/parts";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { type ActionList, ActionMenu, ContextMenu, copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import type { Dashboard, Tile } from "@/lib/dashboards";
import { type MessageKey, t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { count, Switcher } from "./grafana-export";

type Mapping = "prometheus" | "loki" | "tempo" | "ket" | "skip";
const MAPPINGS: Mapping[] = ["prometheus", "loki", "tempo", "ket", "skip"];

export interface PreviewTile {
  key: string;
  section: string | null;
  panel_type: string;
  title: string | null;
  status: "ok" | "approximate" | "unsupported" | "text";
  notes: string[];
  construct: string | null;
  tile: Partial<Tile>;
}
export interface GrafanaPreview {
  name: string;
  datasources: {
    key: string;
    name: string;
    type: string | null;
    panels: number;
    mapping: Mapping;
  }[];
  tiles: PreviewTile[];
  variables: Record<string, unknown>;
  warnings: string[];
  max_tiles: number;
}

type Source = { json: Record<string, unknown>; label: string } | { url: string; label: string };
const sent = (s: Source) => ("url" in s ? { url: s.url } : { json: s.json });

/** Dashboard JSON as an object; null when it is not one. */
export function parseDashboard(text: string): Record<string, unknown> | null {
  try {
    const v: unknown = JSON.parse(text);
    return v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

/** The preview's tiles by Grafana row: a row's own tile (its heading) starts a group. */
export function rowGroups(tiles: PreviewTile[]) {
  const groups: { head: PreviewTile | null; tiles: PreviewTile[] }[] = [];
  for (const x of tiles) {
    if (x.panel_type === "row") groups.push({ head: x, tiles: [] });
    else {
      if (groups.length === 0) groups.push({ head: null, tiles: [] });
      groups[groups.length - 1].tiles.push(x);
    }
  }
  return groups;
}

export function GrafanaImportDialog({
  open,
  projectId,
  envId,
  onClose,
  onImported,
}: {
  open: boolean;
  projectId: string;
  envId: string;
  onClose: () => void;
  onImported: (d: Dashboard) => void;
}) {
  return (
    <Dialog open={open} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-3xl">
        {open && <ImportForm projectId={projectId} envId={envId} onImported={onImported} />}
      </DialogPopup>
    </Dialog>
  );
}

function ImportForm({
  projectId,
  envId,
  onImported,
}: {
  projectId: string;
  envId: string;
  onImported: (d: Dashboard) => void;
}) {
  const [source, setSource] = useState<Source | null>(null);
  const [preview, setPreview] = useState<GrafanaPreview | null>(null);
  const [mapping, setMapping] = useState<Record<string, Mapping>>({});
  const [skip, setSkip] = useState<ReadonlySet<string>>(new Set());
  const [name, setName] = useState("");
  const read = useOpMutation<GrafanaPreview>("dashboards.import_grafana_preview");
  const create = useOpMutation<Dashboard>("dashboards.import_grafana", {
    onSuccess: (d) => {
      toast.success(t("gjson.imported", { name: d.name }));
      onImported(d);
    },
    onError: (e) => toast.error(e),
  });

  const ids = { project_id: projectId, env_id: envId };
  // callbacks of mutate() run for the latest call only: a slow older preview never replaces a newer one
  const load = (s: Source) => {
    setSource(s);
    read.mutate(
      { ...ids, ...sent(s) },
      {
        onSuccess: (p) => {
          setPreview(p);
          setMapping({});
          setSkip(new Set());
          setName(p.name);
        },
      },
    );
  };
  const remap = (key: string, to: Mapping) => {
    if (!source) return;
    const next = { ...mapping, [key]: to };
    setMapping(next);
    read.mutate(
      { ...ids, ...sent(source), datasources: next },
      { onSuccess: setPreview, onError: (e) => toast.error(e) },
    );
  };
  const kept = preview ? preview.tiles.filter((x) => !skip.has(x.key)).length : 0;
  const over = preview ? kept - preview.max_tiles : 0;

  if (!preview || !source)
    return (
      <SourceForm
        busy={read.isPending}
        error={read.isError ? errorMessage(read.error) : null}
        onRead={load}
        onChange={() => read.isError && read.reset()}
      />
    );
  return (
    <form
      onSubmit={(e) => {
        e.preventDefault();
        create.mutate({
          ...ids,
          ...sent(source),
          ...(Object.keys(mapping).length ? { datasources: mapping } : {}),
          skip: preview.tiles.filter((x) => skip.has(x.key)).map((x) => x.key),
          ...(name.trim() ? { name: name.trim() } : {}),
        });
      }}
    >
      <DialogHeader>
        <DialogTitle>{t("gjson.import_title")}</DialogTitle>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-5 transition-opacity spring-gentle starting:opacity-0 sm:min-h-[26rem]">
        <div className="flex items-end gap-3">
          <Field className="min-w-0 flex-1">
            <FieldLabel>{t("gjson.name")}</FieldLabel>
            <Input
              value={name}
              onChange={(e) => setName(e.target.value)}
              placeholder={preview.name}
              maxLength={200}
            />
          </Field>
          <Button
            type="button"
            variant="outline"
            title={source.label}
            onClick={() => setPreview(null)}
          >
            <FileJson aria-hidden />
            {t("gjson.change")}
          </Button>
        </div>
        {preview.datasources.length > 0 && (
          <section aria-label={t("gjson.datasources")} className="flex flex-col gap-2">
            <h3 className="text-section">{t("gjson.datasources")}</h3>
            <ul className="flex flex-col gap-2">
              {preview.datasources.map((ds) => (
                <li key={ds.key} className="flex min-w-0 items-center gap-3">
                  <span className="min-w-0 flex-1 truncate text-sm" title={ds.type ?? undefined}>
                    {ds.name}
                    <span className="ms-2 text-meta text-muted-foreground tabular-nums">
                      {count("gjson.panels", ds.panels)}
                    </span>
                  </span>
                  <Choice
                    label={ds.name}
                    size="sm"
                    className="w-40"
                    value={mapping[ds.key] ?? ds.mapping}
                    options={MAPPINGS.map((m) => ({
                      value: m,
                      label: t(`gjson.map_${m}` as MessageKey),
                    }))}
                    onChange={(v) => remap(ds.key, v as Mapping)}
                  />
                </li>
              ))}
            </ul>
          </section>
        )}
        <TilePicker preview={preview} skip={skip} onSkip={setSkip} busy={read.isPending} />
        {preview.warnings.length > 0 && (
          <Disclosure title={count("gjson.warnings", preview.warnings.length)}>
            <ul className="flex flex-col gap-1.5 text-meta text-muted-foreground">
              {preview.warnings.map((w) => (
                <li key={w}>{w}</li>
              ))}
            </ul>
          </Disclosure>
        )}
      </DialogPanel>
      <DialogFooter className="sm:items-center">
        <p
          role="status"
          className={cn(
            "me-auto text-meta tabular-nums transition-colors",
            over > 0 ? "text-destructive-foreground" : "text-muted-foreground",
          )}
        >
          {over > 0
            ? t("gjson.too_many", { n: kept, max: preview.max_tiles, over })
            : kept === 0
              ? t("gjson.nothing")
              : t("gjson.count", { n: kept, max: preview.max_tiles })}
        </p>
        <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
        <Button
          type="submit"
          loading={create.isPending}
          disabled={kept === 0 || over > 0 || read.isPending}
        >
          {count("gjson.import_n", kept)}
        </Button>
      </DialogFooter>
    </form>
  );
}

const STATUS: Record<PreviewTile["status"], Tone> = {
  ok: "success",
  approximate: "warning",
  unsupported: "error",
  text: "neutral",
};

function TilePicker({
  preview,
  skip,
  onSkip,
  busy,
}: {
  preview: GrafanaPreview;
  skip: ReadonlySet<string>;
  onSkip: (s: ReadonlySet<string>) => void;
  busy: boolean;
}) {
  const groups = useMemo(() => rowGroups(preview.tiles), [preview.tiles]);
  const set = (keys: string[], keep: boolean) => {
    const next = new Set(skip);
    for (const k of keys) keep ? next.delete(k) : next.add(k);
    onSkip(next);
  };
  const keysOf = (g: (typeof groups)[number]) => [
    ...(g.head ? [g.head.key] : []),
    ...g.tiles.map((x) => x.key),
  ];
  const all = preview.tiles.map((x) => x.key);
  const unsupported = preview.tiles.filter((x) => x.status === "unsupported").map((x) => x.key);
  const boxOf = (keys: string[]) => {
    const n = keys.filter((k) => !skip.has(k)).length;
    return { checked: n > 0 && n === keys.length, indeterminate: n > 0 && n < keys.length };
  };
  return (
    <section aria-label={t("gjson.tiles")} className="flex min-w-0 flex-col gap-2">
      <div className="flex min-h-7 flex-wrap items-center gap-2">
        <Checkbox
          aria-label={t("gjson.keep_all")}
          className="ms-3"
          {...boxOf(all)}
          onCheckedChange={(on) => set(all, !!on)}
        />
        <h3 className="me-auto text-section">{t("gjson.tiles")}</h3>
        {unsupported.length > 0 && (
          <Button
            type="button"
            variant="ghost"
            size="sm"
            disabled={unsupported.every((k) => skip.has(k))}
            onClick={() => set(unsupported, false)}
          >
            {t("gjson.leave_out_unsupported")}
          </Button>
        )}
        {all.length > preview.max_tiles && (
          <Button
            type="button"
            variant="ghost"
            size="sm"
            onClick={() => onSkip(new Set(all.slice(preview.max_tiles)))}
          >
            {t("gjson.keep_first", { n: preview.max_tiles })}
          </Button>
        )}
      </div>
      <div
        className={cn(
          "flex flex-col overflow-hidden rounded-lg border transition-opacity spring-gentle",
          busy && "opacity-50",
        )}
        aria-busy={busy}
      >
        {groups.map((g, i) => (
          <ul
            key={g.head?.key ?? `top${i}`}
            aria-label={g.head?.title ?? undefined}
            className="flex flex-col border-t first:border-t-0"
          >
            {g.head && (
              <li className="flex h-8 items-center gap-3 bg-muted/50 px-3">
                <Checkbox
                  aria-label={t("gjson.keep_section", { name: g.head.title ?? "" })}
                  {...boxOf(keysOf(g))}
                  onCheckedChange={(on) => set(keysOf(g), !!on)}
                />
                <span className="min-w-0 truncate font-medium text-meta">
                  {g.head.title || t("gjson.no_title")}
                </span>
              </li>
            )}
            {g.tiles.map((x) => (
              <TileRow
                key={x.key}
                tile={x}
                keep={!skip.has(x.key)}
                onKeep={(on) => set([x.key], on)}
                section={g.head ? () => set(keysOf(g), false) : undefined}
              />
            ))}
          </ul>
        ))}
      </div>
    </section>
  );
}

const queryOf = (x: PreviewTile) => {
  const c = (x.tile.config ?? {}) as Record<string, unknown>;
  const many = Array.isArray(c.queries) ? (c.queries as { query: string }[]) : [];
  const one = c.promql ?? c.logql ?? c.traceql ?? c.query;
  return many.length > 0 ? many.map((q) => q.query).join("\n") : typeof one === "string" ? one : "";
};

function TileRow({
  tile: x,
  keep,
  onKeep,
  section,
}: {
  tile: PreviewTile;
  keep: boolean;
  onKeep: (on: boolean) => void;
  section?: () => void;
}) {
  const name = x.title || t("gjson.no_title");
  const query = queryOf(x);
  const actions: ActionList = [
    {
      id: "keep",
      label: t(keep ? "gjson.leave_out" : "gjson.keep_tile"),
      icon: keep ? <Minus aria-hidden /> : <Plus aria-hidden />,
      onSelect: () => onKeep(!keep),
    },
    !!section && {
      id: "section",
      label: t("gjson.leave_out_section"),
      icon: <Minus aria-hidden />,
      onSelect: section,
    },
    !!query && copyAction("copy", t("gjson.copy_query"), query),
  ];
  return (
    <ContextMenu
      actions={actions}
      render={<li />}
      className="flex items-start border-t transition-colors first:border-t-0 hover:bg-accent/50"
    >
      {/* biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox inside is the control */}
      <label className="flex min-h-9 min-w-0 flex-1 cursor-pointer items-start gap-3 py-2 ps-3">
        <Checkbox
          aria-label={t("gjson.keep", { name })}
          className="mt-0.5"
          checked={keep}
          onCheckedChange={(on) => onKeep(!!on)}
        />
        <span
          className={cn(
            "flex min-w-0 flex-1 flex-col gap-0.5 transition-opacity spring-gentle",
            !keep && "opacity-50",
          )}
        >
          <span className="flex min-w-0 items-baseline gap-2 text-sm">
            <span className="truncate" title={query || name}>
              {name}
            </span>
            <span className="shrink-0 text-meta text-muted-foreground">{x.panel_type}</span>
          </span>
          {x.notes.length > 0 && (
            <span
              className="line-clamp-2 break-words text-meta text-muted-foreground"
              title={x.notes.join("\n")}
            >
              {x.notes.join("; ")}
            </span>
          )}
        </span>
        <StatusBadge
          plain
          tone={STATUS[x.status]}
          label={t(`gjson.status_${x.status}` as MessageKey)}
          className="mt-0.5 w-24 shrink-0 text-meta"
        />
      </label>
      <ActionMenu
        actions={actions}
        size="icon-xs"
        label={t("insights.actions_for", { name })}
        className="mx-1.5 my-1.5"
      />
    </ContextMenu>
  );
}

const FROM = ["file", "url", "text"] as const;
type From = (typeof FROM)[number];

function SourceForm({
  busy,
  error,
  onRead,
  onChange,
}: {
  busy: boolean;
  /** why the server could not read it */
  error: string | null;
  onRead: (s: Source) => void;
  onChange: () => void;
}) {
  const [from, setFrom] = useState<From>("file");
  const [url, setUrl] = useState("");
  const [text, setText] = useState("");
  const [bad, setBad] = useState<string | null>(null);
  const take = async (file: File | undefined | null) => {
    if (!file) return;
    onChange();
    read(await file.text(), file.name);
  };
  const read = (s: string, label: string) => {
    const json = parseDashboard(s);
    setBad(json ? null : t("gjson.not_json", { name: label }));
    if (json) onRead({ json, label });
  };
  const problem = bad ?? error;
  const alert: ReactNode = (
    <p role="alert" className="min-h-10 text-destructive-foreground text-meta">
      {problem}
    </p>
  );
  return (
    <form
      // a file pasted anywhere in the dialog
      onPaste={(e) => {
        const f = e.clipboardData.files[0];
        if (f) void take(f);
      }}
      onSubmit={(e) => {
        e.preventDefault();
        onChange();
        if (from === "url") {
          setBad(null);
          onRead({ url: url.trim(), label: url.trim() });
        } else if (from === "text") read(text, t("gjson.pasted"));
      }}
    >
      <DialogHeader>
        <DialogTitle>{t("gjson.import_title")}</DialogTitle>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-4 sm:min-h-[26rem]">
        <Switcher
          label={t("gjson.from")}
          value={from}
          onChange={(v) => {
            setFrom(v as From);
            setBad(null);
            onChange();
          }}
          options={FROM.map((f) => [f, t(`gjson.from_${f}` as MessageKey)])}
        />
        {from === "file" ? (
          <DropZone busy={busy} onFile={(f) => void take(f)}>
            {alert}
          </DropZone>
        ) : from === "url" ? (
          <Field>
            <FieldLabel>{t("gjson.url")}</FieldLabel>
            <Input
              type="url"
              required
              autoFocus
              value={url}
              onChange={(e) => setUrl(e.target.value)}
              maxLength={2000}
              placeholder="https://grafana.com/grafana/dashboards/1860-node-exporter-full/"
            />
          </Field>
        ) : (
          <Field>
            <FieldLabel>{t("gjson.text")}</FieldLabel>
            <Textarea
              required
              autoFocus
              rows={10}
              spellCheck={false}
              value={text}
              onChange={(e) => setText(e.target.value)}
              className="max-h-64 font-mono"
              placeholder='{ "title": "…", "panels": [] }'
            />
          </Field>
        )}
        {from !== "file" && alert}
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
        {from !== "file" && (
          <Button type="submit" loading={busy}>
            {t("gjson.read")}
          </Button>
        )}
      </DialogFooter>
    </form>
  );
}

function DropZone({
  busy,
  onFile,
  children,
}: {
  busy: boolean;
  onFile: (f: File | undefined) => void;
  /** the line under the hint */
  children: ReactNode;
}) {
  const input = useRef<HTMLInputElement>(null);
  const [over, setOver] = useState(false);
  return (
    // biome-ignore lint/a11y/noStaticElementInteractions: a drop zone around the button
    <div
      onDragOver={(e) => {
        e.preventDefault();
        setOver(true);
      }}
      onDragLeave={() => setOver(false)}
      onDrop={(e) => {
        e.preventDefault();
        setOver(false);
        onFile(e.dataTransfer.files[0]);
      }}
      className={cn(
        "flex min-h-52 flex-1 flex-col items-center justify-center gap-3 rounded-xl border border-muted-foreground/50 border-dashed p-6 pt-12 text-center transition-colors",
        over && "border-ring bg-brand-subtle",
      )}
    >
      <Upload
        aria-hidden
        className={cn(
          "size-5 text-muted-foreground transition-[translate] spring-bouncy",
          over && "-translate-y-1",
        )}
      />
      <Button
        type="button"
        variant="outline"
        autoFocus
        loading={busy}
        onClick={() => input.current?.click()}
      >
        {t("gjson.choose")}
      </Button>
      <p className="text-meta text-muted-foreground">{t("gjson.drop")}</p>
      {children}
      <input
        ref={input}
        type="file"
        hidden
        data-testid="grafana-file"
        accept=".json,application/json"
        onChange={(e) => {
          onFile(e.target.files?.[0]);
          e.target.value = "";
        }}
      />
    </div>
  );
}
