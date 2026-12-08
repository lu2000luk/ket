// Shared parts of the UI Kit pages (19 §13): segmented choices, the size meter, the problems list, the file tree,
// the compile query and the preview of an item at a revision (thumbnails, history and variants).
import { useQuery } from "@tanstack/react-query";
import {
  ChevronRight,
  CircleAlert,
  File,
  FileCode2,
  FileJson,
  Folder,
  Image as ImageIcon,
  Languages,
  TriangleAlert,
} from "lucide-react";
import { useEffect, useMemo, useState } from "react";
import type { PageTab } from "@/components/page";
import { useScope } from "@/components/scripts/parts";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { useApi, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import {
  BUDGET_KB,
  type CompileBuild,
  deepMerge,
  type Files,
  fixturesOf,
  type Kind,
  kb,
  manifestOf,
  SAMPLE_PROPS,
  SHOWN,
  stringsFor,
  type TreeNode,
  type UiItem,
} from "@/lib/ui-kit";
import { cn } from "@/lib/utils";
import { type Device, PreviewFrame } from "./preview-frame";

export function Segmented<T extends string>({
  label,
  value,
  options,
  onChange,
  className,
}: {
  label: string;
  value: T;
  options: [T, string][];
  onChange: (v: T) => void;
  className?: string;
}) {
  return (
    <SegmentedControl role="group" aria-label={label} className={className}>
      {options.map(([v, l]) => (
        <SegmentedControlItem
          key={v}
          aria-pressed={value === v}
          data-pressed={value === v ? "" : undefined}
          onClick={() => onChange(v)}
        >
          {l}
        </SegmentedControlItem>
      ))}
    </SegmentedControl>
  );
}

export interface Diag {
  file?: string;
  line?: number;
  col?: number;
  severity?: string;
  code?: string;
  message?: string;
}
export interface CompileOut {
  path: string;
  kind: string;
  commit?: string | null;
  status: "ready" | "failed";
  diagnostics: Diag[];
  build?: CompileBuild | null;
}

/** The gzipped size of the item against its budget (19 §6.6): a bar, the numbers and the runtime aside. */
export function SizeMeter({
  build,
  budgetKb,
}: {
  build?: CompileBuild | null;
  budgetKb?: number | null;
}) {
  const s = build?.sizes;
  const total = s?.total_gz ?? 0;
  const budget = (s?.budget_kb ?? budgetKb ?? 0) * 1024;
  const pct = budget ? Math.min(100, (total / budget) * 100) : 0;
  const over = overBudget(build, budgetKb);
  return (
    <div className="flex min-w-0 flex-col gap-1.5" data-testid="size-meter">
      <div className="flex items-baseline justify-between gap-2 text-meta">
        <span
          className={cn(
            "whitespace-nowrap tabular-nums",
            over ? "text-destructive-foreground" : "text-foreground",
          )}
        >
          {kb(total)}
          {budget > 0 && <span className="text-muted-foreground"> / {kb(budget)}</span>}
        </span>
        <span className="whitespace-nowrap text-muted-foreground tabular-nums">
          {t("uikit.runtime_size", { size: kb(s?.runtime_gz ?? 0) })}
        </span>
      </div>
      {/* biome-ignore lint/a11y/useSemanticElements: <meter> cannot be styled as this bar across browsers */}
      <div
        className="h-1.5 overflow-hidden rounded-full bg-muted"
        role="meter"
        aria-label={t("uikit.size")}
        aria-valuemin={0}
        aria-valuemax={budget || total}
        aria-valuenow={total}
      >
        <div
          className={cn("h-full rounded-full", over ? "bg-destructive" : "bg-foreground/70")}
          style={{ width: `${budget ? pct : 0}%` }}
        />
      </div>
    </div>
  );
}

export function overBudget(build?: CompileBuild | null, budgetKb?: number | null): boolean {
  const budget = (build?.sizes?.budget_kb ?? budgetKb ?? 0) * 1024;
  return budget > 0 && (build?.sizes?.total_gz ?? 0) > budget;
}

/** The module breakdown of a build: biggest first. */
export function ModuleList({ build }: { build?: CompileBuild | null }) {
  const mods = [...(build?.modules ?? [])].sort((a, b) => b.bytes - a.bytes).slice(0, 12);
  const max = mods[0]?.bytes ?? 1;
  if (!mods.length) return null;
  return (
    <ul className="flex flex-col gap-1">
      {mods.map((m) => (
        <li
          key={m.path}
          className="grid grid-cols-[minmax(0,1fr)_4rem] items-center gap-2 text-meta"
        >
          <span className="relative min-w-0 truncate">
            <span
              aria-hidden
              className="absolute inset-y-0 left-0 -z-0 rounded-sm bg-muted"
              style={{ width: `${(m.bytes / max) * 100}%` }}
            />
            <span className="relative px-1 font-mono">{m.path}</span>
          </span>
          <span className="text-end text-muted-foreground tabular-nums">{kb(m.bytes)}</span>
        </li>
      ))}
    </ul>
  );
}

/** Compile diagnostics and accessibility findings; a click jumps to the file and line. */
export function ProblemList({
  items,
  onOpen,
  empty,
}: {
  items: { severity?: string; message: string; where?: string; file?: string; line?: number }[];
  onOpen?: (file: string, line?: number) => void;
  empty: string;
}) {
  if (!items.length) return <p className="px-3 py-2 text-meta text-muted-foreground">{empty}</p>;
  return (
    <ul className="flex flex-col" data-slot="list">
      {items.map((d, i) => {
        const Icon = d.severity === "error" ? CircleAlert : TriangleAlert;
        const body = (
          <>
            <Icon
              aria-hidden
              className={cn(
                "mt-0.5 size-3.5 shrink-0",
                d.severity === "error" ? "text-destructive-foreground" : "text-warning-foreground",
              )}
            />
            <span className="min-w-0 flex-1 break-words">{d.message}</span>
            {d.where && <span className="shrink-0 font-mono text-muted-foreground">{d.where}</span>}
          </>
        );
        const cls = "flex w-full items-start gap-2 px-3 py-1.5 text-start text-meta";
        return (
          // biome-ignore lint/suspicious/noArrayIndexKey: diagnostics have no id and may repeat
          <li key={i}>
            {d.file && onOpen ? (
              <button
                type="button"
                className={cn(cls, "hover:bg-muted")}
                onClick={() => onOpen(d.file as string, d.line)}
              >
                {body}
              </button>
            ) : (
              <div className={cls}>{body}</div>
            )}
          </li>
        );
      })}
    </ul>
  );
}

const fileIcon = (path: string) =>
  /\.(png|jpe?g|gif|webp|avif|svg|ico)$/i.test(path)
    ? ImageIcon
    : /^strings\//.test(path)
      ? Languages
      : /\.json$/.test(path)
        ? FileJson
        : /\.(tsx?|jsx?|html|css)$/.test(path)
          ? FileCode2
          : File;

/** The item's files as a tree; the open file is selected, changed files carry a dot. */
export function FileTree({
  nodes,
  open,
  changed,
  onOpen,
  depth = 0,
}: {
  nodes: TreeNode[];
  open: string;
  changed: Set<string>;
  onOpen: (path: string) => void;
  depth?: number;
}) {
  return (
    <ul className="flex flex-col" aria-label={depth ? undefined : t("uikit.files")}>
      {nodes.map((n) => (
        <TreeRow
          key={n.path}
          node={n}
          open={open}
          changed={changed}
          onOpen={onOpen}
          depth={depth}
        />
      ))}
    </ul>
  );
}

function TreeRow({
  node,
  open,
  changed,
  onOpen,
  depth,
}: {
  node: TreeNode;
  open: string;
  changed: Set<string>;
  onOpen: (path: string) => void;
  depth: number;
}) {
  const [expanded, setExpanded] = useState(true);
  const pad = { paddingInlineStart: 8 + depth * 12 };
  if (node.children)
    return (
      <li>
        <button
          type="button"
          aria-expanded={expanded}
          style={pad}
          className="flex h-7 w-full items-center gap-1.5 rounded-lg pe-2 text-body text-muted-foreground hover:bg-muted hover:text-foreground"
          onClick={() => setExpanded((x) => !x)}
        >
          <ChevronRight aria-hidden className={cn("size-3 shrink-0", expanded && "rotate-90")} />
          <Folder aria-hidden className="size-4 shrink-0" />
          <span className="truncate">{node.name}</span>
        </button>
        {expanded && (
          <FileTree
            nodes={node.children}
            open={open}
            changed={changed}
            onOpen={onOpen}
            depth={depth + 1}
          />
        )}
      </li>
    );
  const Icon = fileIcon(node.path);
  const current = node.path === open;
  return (
    <li>
      <button
        type="button"
        aria-current={current || undefined}
        style={{ paddingInlineStart: 8 + depth * 12 + 18 }}
        className={cn(
          "flex h-7 w-full items-center gap-1.5 rounded-lg pe-2 text-body",
          current
            ? "bg-muted text-foreground"
            : "text-muted-foreground hover:bg-muted hover:text-foreground",
        )}
        onClick={() => onOpen(node.path)}
      >
        <Icon aria-hidden className="size-4 shrink-0" />
        <span className="min-w-0 flex-1 truncate text-start">{node.name}</span>
        {changed.has(node.path) && (
          <>
            <span aria-hidden className="size-1.5 shrink-0 rounded-full bg-brand" />
            <span className="sr-only">{t("uikit.changed")}</span>
          </>
        )}
      </button>
    </li>
  );
}

/** Text files of `ui_kit.files` (binary assets are left on the server). */
export function textFiles(
  files: { path?: string; encoding?: string; content?: string | null }[] | undefined,
): {
  text: Files;
  binary: string[];
} {
  const text: Files = {};
  const binary: string[] = [];
  for (const f of files ?? []) {
    if (!f.path) continue;
    if (f.encoding === "base64" || f.content == null) binary.push(f.path);
    else text[f.path] = f.content;
  }
  return { text, binary };
}

/** `ui_kit.compile` with inline files for a preview; `changes` over the files at `rev` (or the env's deployed). */
export function useCompile(
  input: {
    item: string;
    ref?: string;
    env_id?: string;
    files?: { path: string; content?: string; delete?: boolean }[];
  },
  opts: { enabled?: boolean; delay?: number } = {},
) {
  const { project } = useScope();
  const api = useApi();
  const key = JSON.stringify(input);
  const [debounced, setDebounced] = useState(key);
  useEffect(() => {
    if (!opts.delay) return setDebounced(key);
    const id = setTimeout(() => setDebounced(key), opts.delay);
    return () => clearTimeout(id);
  }, [key, opts.delay]);
  return useQuery({
    queryKey: ["ui_kit.compile", project.id, debounced],
    queryFn: ({ signal }) =>
      api.op<CompileOut>(
        "ui_kit.compile",
        { project_id: project.id, inline: true, ...JSON.parse(debounced) },
        { signal },
      ),
    enabled: opts.enabled !== false,
    staleTime: Number.POSITIVE_INFINITY,
    placeholderData: (prev) => prev,
    retry: false,
  });
}

/** The preview props of `kind` with a fixture (the first one when `name` is not given). */
export function previewProps(kind: Kind, files: Files, name?: string): Record<string, unknown> {
  const fx = fixturesOf(files);
  const pick = name && name in fx ? fx[name] : fx[Object.keys(fx).sort()[0]];
  return deepMerge(SAMPLE_PROPS[kind] ?? {}, pick ?? {}) as Record<string, unknown>;
}

// half a laptop screen (same 16:10 as the card): the item stays legible at card size
const THUMB: Device = { id: "desktop", w: 640, h: 400 };

export const readScheme = (): "light" | "dark" =>
  document.documentElement.classList.contains("dark") ? "dark" : "light";

/** The dashboard's resolved scheme (the `dark` class on the root), live. */
export function useAppScheme(): "light" | "dark" {
  const [scheme, setScheme] = useState<"light" | "dark">(readScheme);
  useEffect(() => {
    const mo = new MutationObserver(() => setScheme(readScheme()));
    mo.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] });
    return () => mo.disconnect();
  }, []);
  return scheme;
}

/** The gallery's tabs. */
export const uiKitTabs = (base: string): PageTab[] => [
  { label: t("uikit.tab_items"), href: `${base}/ui-kit`, exact: true },
  { label: t("uikit.tab_starters"), href: `${base}/ui-kit/starters` },
  { label: t("uikit.tab_bindings"), href: `${base}/ui-kit/bindings` },
];

type CompileInput = Parameters<typeof useCompile>[0];

/**
 * A live thumbnail: `input` compiled (once it scrolls into view) and shown with the first fixture of `files`, as a
 * still desktop frame; `meter` adds the size meter of the build under it when it is over budget.
 */
export function Thumb({
  kind,
  label,
  input,
  files,
  scheme,
  meter,
  className,
}: {
  kind: Kind;
  label: string;
  input: CompileInput;
  files: Files | undefined;
  scheme: "light" | "dark";
  meter?: boolean;
  className?: string;
}) {
  const [seen, setSeen] = useState(false);
  const [el, setEl] = useState<HTMLDivElement | null>(null);
  useEffect(() => {
    if (!el) return;
    // no observer (tests, old webviews): compile right away
    if (typeof IntersectionObserver === "undefined") return setSeen(true);
    const io = new IntersectionObserver(([e]) => e.isIntersecting && setSeen(true), {
      rootMargin: "200px",
    });
    io.observe(el);
    return () => io.disconnect();
  }, [el]);
  const shown = SHOWN.includes(kind);
  const c = useCompile(input, { enabled: seen && shown });
  const text = files ?? {};
  const props = useMemo(() => previewProps(kind, text), [kind, text]);
  const strings = useMemo(() => stringsFor(text, "en"), [text]);
  const manifest = manifestOf(text);
  const build = c.data?.build;
  return (
    <div ref={setEl} className={cn("flex flex-col", className)}>
      <div className="relative aspect-[16/10] overflow-hidden bg-muted">
        {shown && seen && build && files && (
          <PreviewFrame
            still
            label={label}
            build={build}
            kind={kind}
            props={props}
            strings={strings}
            scheme={scheme}
            device={THUMB}
            motion={manifest.motion as never}
            className="absolute inset-0"
          />
        )}
        {c.data?.status === "failed" && (
          <span className="absolute inset-0 grid place-items-center text-meta text-destructive-foreground">
            {t("uikit.preview_failed")}
          </span>
        )}
      </div>
      {/* the budget only earns a place on the card once it is blown */}
      {meter && overBudget(build, BUDGET_KB[kind]) && (
        <div className="border-t px-3 py-2">
          <SizeMeter build={build} budgetKb={BUDGET_KB[kind]} />
        </div>
      )}
    </div>
  );
}

/** A live thumbnail of an item: at the env's deployed commit when it runs there, else at HEAD. */
export function ItemThumb({
  item,
  envId,
  scheme,
  meter,
  className,
}: {
  item: Pick<UiItem, "path" | "kind" | "title" | "envs">;
  envId: string;
  scheme: "light" | "dark";
  meter?: boolean;
  className?: string;
}) {
  const { project } = useScope();
  const deployed = item.envs?.some((e) => e.env_id === envId);
  const at = deployed ? { env_id: envId } : { ref: "HEAD" };
  const files = useOpQuery<{
    files?: { path?: string; encoding?: string; content?: string | null }[];
  }>(
    "ui_kit.files",
    { project_id: project.id, item: item.path ?? "", ...at },
    { enabled: SHOWN.includes(item.kind as Kind) },
  );
  const text = useMemo(
    () => (files.data ? textFiles(files.data.files).text : undefined),
    [files.data],
  );
  return (
    <Thumb
      kind={item.kind as Kind}
      label={t("uikit.thumbnail", { title: item.title ?? item.path ?? "" })}
      input={{ item: item.path ?? "", ...at }}
      files={text}
      scheme={scheme}
      meter={meter}
      className={className}
    />
  );
}
