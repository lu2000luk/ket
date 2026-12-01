// Insert targets (owner item 16, "Create with agent"): a page with a code editor registers it here while mounted
// (an id, its language, a label, read/write of its text, and the context the agent gets). The agent conversation
// sends the active target's context with every message, and code blocks in the agent's replies whose language
// matches get "Insert into editor" / "Replace editor", applied as one undoable edit with a diff and an Undo.
// TODO(R-33 #294 `sql.assist`, #295 `workspace_propose`): when those rows land, a SQL target becomes the `sql`
// workspace of #295 (diff cards with "Accept into editor") and the editor's Fix/Explain actions call #294; keep the
// registration here and swap only how a target receives text.
import { useEffect, useRef, useSyncExternalStore } from "react";
import type { SqlSchema } from "@/lib/sql";

export interface InsertTarget {
  id: string;
  /** the code-block language it takes ("sql") */
  language: string;
  /** the composer chip and the applied line: "Ad-hoc export SQL" */
  label: string;
  get(): string;
  /** replaces the whole text as one undoable edit */
  set(text: string): void;
  /** what the agent reads about the editor (see `editorContext`) */
  context?(): Record<string, unknown>;
}

let targets: InsertTarget[] = [];
const listeners = new Set<() => void>();
const emit = () => {
  for (const l of listeners) l();
};
const subscribe = (l: () => void) => {
  listeners.add(l);
  return () => {
    listeners.delete(l);
  };
};

/** Adds `t` as the active target; the returned function removes it. */
export function registerInsertTarget(t: InsertTarget): () => void {
  targets = [...targets.filter((x) => x.id !== t.id), t];
  emit();
  return () => {
    targets = targets.filter((x) => x !== t);
    emit();
  };
}

/** Makes `id` the active target (its "Create with agent" button was used). */
export function activateInsertTarget(id: string) {
  const t = targets.find((x) => x.id === id);
  if (!t || targets.at(-1) === t) return;
  targets = [...targets.filter((x) => x !== t), t];
  emit();
}

const ALIASES: Record<string, string> = {
  sql: "sql",
  ketql: "sql",
  clickhouse: "sql",
  postgres: "sql",
  postgresql: "sql",
  psql: "sql",
  pgsql: "sql",
  mysql: "sql",
  sqlite: "sql",
  duckdb: "sql",
};

/** The target language of a fence tag (`postgresql` → `sql`), or the tag itself. */
export const fenceLanguage = (tag: string) => {
  const k = tag.trim().toLowerCase().split(/\s/)[0] ?? "";
  return ALIASES[k] ?? k;
};

/** The active target for code in fence `tag`, if one is registered. */
export const targetFor = (list: readonly InsertTarget[], tag: string) => {
  const lang = fenceLanguage(tag);
  return lang ? [...list].reverse().find((t) => t.language === lang) : undefined;
};

/** Every registered target, the active one last. */
export const useInsertTargets = () =>
  useSyncExternalStore(
    subscribe,
    () => targets,
    () => targets,
  );

/** The target the conversation attaches (the active one), if any. */
export const useActiveInsertTarget = () => useInsertTargets().at(-1);

/** `ctx` with the active target's editor context as `selection` (07 §5.6 keeps that key). */
export function withInsertTarget<C extends object>(
  ctx: C | null,
): C | Record<string, unknown> | null {
  const sel = targets.at(-1)?.context?.();
  if (!sel) return ctx;
  return { ...(ctx ?? {}), selection: sel };
}

/** Registers `t` while the calling component is mounted; its functions are read live, so they may change. */
export function useInsertTarget(t: InsertTarget | null) {
  const live = useRef(t);
  live.current = t;
  const id = t?.id;
  const language = t?.language;
  useEffect(() => {
    if (!id || !language) return;
    return registerInsertTarget({
      id,
      language,
      get label() {
        return live.current?.label ?? "";
      },
      get: () => live.current?.get() ?? "",
      set: (s) => live.current?.set(s),
      context: () => live.current?.context?.() ?? {},
    });
  }, [id, language]);
}

const bytes = (s: string) => new TextEncoder().encode(s).length;
// the server drops a page context over 4 000 bytes whole: the editor part stays well under it
const MAX = 3_200;
const MAX_TEXT = 1_500;

/** One line per view: `events(event, timestamp, …)`. */
export const schemaLines = (s?: SqlSchema | null) =>
  (s?.views ?? []).map((v) => {
    const line = `${v.name}(${v.columns.map((c) => c.name).join(", ")})`;
    return line.length > 300 ? `${line.slice(0, 299)}…)` : line;
  });

/**
 * What the agent reads about an editor: its purpose, dialect, the views it can query and its current text, cut so
 * the whole page context stays under the server's limit (the agent has the full schema through its SQL tools).
 */
export function editorContext(c: {
  purpose: string;
  dialect: string;
  language: string;
  text: string;
  schema?: string[];
}): Record<string, unknown> {
  let text = c.text;
  while (bytes(text) > MAX_TEXT) text = text.slice(0, Math.floor(text.length * 0.8));
  if (text !== c.text) text += "…(cut)";
  const out = {
    kind: "editor",
    purpose: c.purpose,
    dialect: c.dialect,
    language: c.language,
    text,
    schema: [] as string[],
    reply: `Answer with one fenced ${c.language} code block; the member inserts it into the editor.`,
  };
  let size = bytes(JSON.stringify(out));
  for (const line of c.schema ?? []) {
    const n = bytes(JSON.stringify(line)) + 1;
    if (size + n > MAX) break;
    out.schema.push(line);
    size += n;
  }
  return out;
}

export type Segment =
  | { kind: "md"; text: string }
  | { kind: "code"; tag: string; code: string; raw: string };

const FENCE = /^(`{3,}|~{3,})([^\n`]*)\n([\s\S]*?)\n?^\1[ \t]*$/gm;

/** `text` split at its fenced code blocks that `take(tag)` accepts; other blocks stay in the markdown. */
export function splitCode(text: string, take: (tag: string) => boolean): Segment[] {
  const out: Segment[] = [];
  let at = 0;
  for (const m of text.matchAll(FENCE)) {
    if (!take(m[2])) continue;
    const before = text.slice(at, m.index);
    if (before.trim()) out.push({ kind: "md", text: before });
    out.push({ kind: "code", tag: m[2].trim(), code: m[3], raw: m[0] });
    at = (m.index ?? 0) + m[0].length;
  }
  const rest = text.slice(at);
  if (rest.trim()) out.push({ kind: "md", text: rest });
  return out;
}
