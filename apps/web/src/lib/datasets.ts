// Eval dataset tools (04 §15.3, owner item 3g): the Hugging Face column mapping, the preprocess dry-run diff, the
// dataset job, JSONL upload chunks and the external preprocess examples of the dataset page.

/** A dataset entry in Ket's import format (what `dataset.preprocess` and the JSONL export use). */
export interface DatasetEntry {
  id?: string;
  input?: string;
  messages?: { role: string; content: unknown }[];
  variables?: Record<string, unknown>;
  expected?: string | null;
  metadata?: Record<string, unknown>;
}

export interface DatasetJob {
  kind: "hf_import" | "preprocess";
  status: "queued" | "running" | "done" | "failed";
  total?: number | null;
  done?: number;
  added?: number;
  skipped?: number;
  error?: string | null;
  source?: string;
  script?: string;
  finished_at?: string | null;
}

export interface DatasetOrigin {
  kind: "huggingface" | "preprocess";
  dataset?: string;
  config?: string;
  split?: string;
  public?: boolean;
  url?: string;
  from?: string;
  from_slug?: string;
  script?: string;
}

export interface HfMapping {
  input: string | null;
  messages: string | null;
  expected: string | null;
  variables: string[];
  metadata: string[];
}

export interface HfPreview {
  hf_dataset: string;
  splits: { config: string; split: string }[];
  config: string;
  split: string;
  features: { name: string; type: string }[];
  rows: Record<string, unknown>[];
  num_rows: number | null;
  mapping: HfMapping;
  public: boolean;
}

/** What a Hugging Face column becomes in an item. */
export const USES = ["input", "messages", "expected", "variable", "metadata", "ignore"] as const;
export type Use = (typeof USES)[number];

/** The per-column uses of a mapping (columns it does not name are ignored). */
export function usesOf(columns: string[], m: HfMapping): Record<string, Use> {
  const use = (c: string): Use =>
    c === m.input
      ? "input"
      : c === m.messages
        ? "messages"
        : c === m.expected
          ? "expected"
          : m.variables.includes(c)
            ? "variable"
            : m.metadata.includes(c)
              ? "metadata"
              : "ignore";
  return Object.fromEntries(columns.map((c) => [c, use(c)]));
}

/**
 * Sets column `col` to `use`; input, messages and expected take one column, so another column holding that use is
 * ignored from then on, and input and messages exclude each other.
 */
export function setUse(uses: Record<string, Use>, col: string, use: Use): Record<string, Use> {
  const single = use === "input" || use === "messages" || use === "expected";
  const clash = (u: Use) =>
    single &&
    (u === use || (use === "input" && u === "messages") || (use === "messages" && u === "input"));
  return Object.fromEntries(
    Object.entries(uses).map(([c, u]) => [c, c === col ? use : clash(u) ? "ignore" : u]),
  );
}

export function mappingOf(uses: Record<string, Use>): HfMapping {
  const one = (u: Use) => Object.keys(uses).find((c) => uses[c] === u) ?? null;
  const all = (u: Use) => Object.keys(uses).filter((c) => uses[c] === u);
  return {
    input: one("input"),
    messages: one("messages"),
    expected: one("expected"),
    variables: all("variable"),
    metadata: all("metadata"),
  };
}

/** An item needs an input, messages or at least one variable. */
export const mappingOk = (m: HfMapping) => !!(m.input || m.messages || m.variables.length);

/** A cell as one short line. */
export function cellText(v: unknown, max = 120): string {
  const s = v == null ? "" : typeof v === "string" ? v : JSON.stringify(v);
  const one = s.replace(/\s+/g, " ").trim();
  return one.length > max ? `${one.slice(0, max - 1)}…` : one;
}

/** The entry's input as one line: the text, the last user message, else the variables. */
export function entryInput(e: DatasetEntry): string {
  if (typeof e.input === "string") return e.input;
  const ms = e.messages ?? [];
  const user = [...ms].reverse().find((m) => m.role === "user") ?? ms.at(-1);
  if (user) return typeof user.content === "string" ? user.content : JSON.stringify(user.content);
  return e.variables ? JSON.stringify(e.variables) : "";
}

export type DiffKind = "same" | "changed" | "removed" | "split" | "added";
export interface DiffRow {
  kind: DiffKind;
  before?: DatasetEntry;
  after: DatasetEntry[];
}

const comparable = (e: DatasetEntry) => {
  const { id: _id, ...rest } = e;
  return JSON.stringify(rest, Object.keys(rest).sort());
};

/**
 * The dry run as rows: each sampled entry with what became of it (matched by the `id` a handler keeps), then the
 * returned entries no sampled id names (added). Without ids see pairByContent.
 */
export function diffRows(before: DatasetEntry[], after: DatasetEntry[]): DiffRow[] {
  const keepsIds = after.some((a) => a.id && before.some((b) => b.id === a.id));
  if (!keepsIds) return pairByContent(before, after);
  const by = new Map<string, DatasetEntry[]>();
  for (const a of after) if (a.id) by.set(a.id, [...(by.get(a.id) ?? []), a]);
  const known = new Set(before.map((b) => b.id));
  return [
    ...before.map((b) => row(b, (b.id && by.get(b.id)) || [])),
    ...after.filter((a) => !a.id || !known.has(a.id)).map((a) => row(undefined, [a])),
  ];
}

/**
 * Without ids: an entry whose input (or messages) is unchanged pairs with its source; the rest pair by position only
 * when as many are left on both sides (a map), else they show as removed and added (a filter or split that changed them).
 */
function pairByContent(before: DatasetEntry[], after: DatasetEntry[]): DiffRow[] {
  const key = (e: DatasetEntry) => JSON.stringify(e.input ?? e.messages ?? null);
  const used = new Set<number>();
  const match = before.map((b) => {
    const i = after.findIndex((a, j) => !used.has(j) && key(a) === key(b));
    if (i >= 0) used.add(i);
    return i;
  });
  const restAfter = after.map((_, j) => j).filter((j) => !used.has(j));
  const restBefore = match.flatMap((i, k) => (i < 0 ? [k] : []));
  if (restAfter.length === restBefore.length)
    for (const [n, k] of restBefore.entries()) match[k] = restAfter[n];
  const paired = new Set(match);
  return [
    ...before.map((b, k) => row(b, match[k] >= 0 ? [after[match[k]]] : [])),
    ...after.filter((_, j) => !paired.has(j)).map((a) => row(undefined, [a])),
  ];
}

function row(before: DatasetEntry | undefined, after: DatasetEntry[]): DiffRow {
  if (!before) return { kind: "added", after };
  if (after.length === 0) return { kind: "removed", before, after };
  if (after.length > 1) return { kind: "split", before, after };
  return {
    kind: comparable(before) === comparable(after[0]) ? "same" : "changed",
    before,
    after,
  };
}

/** Counts per diff kind. */
export function diffCounts(rows: DiffRow[]): Record<DiffKind, number> {
  const out = { same: 0, changed: 0, removed: 0, split: 0, added: 0 };
  for (const r of rows) out[r.kind]++;
  return out;
}

export const jobActive = (job?: DatasetJob | null) =>
  !!job && (job.status === "queued" || job.status === "running");

/** The job's progress in 0..100, null while the total is unknown. */
export function jobPercent(job: DatasetJob): number | null {
  if (!job.total) return null;
  return Math.min(100, Math.round(((job.done ?? 0) / job.total) * 100));
}

/** JSONL text in imports of at most `n` lines each (the import takes 1000 items a call). */
export function jsonlChunks(text: string, n = 1000): string[] {
  const lines = text.split(/\r?\n/).filter((l) => l.trim());
  const out: string[] = [];
  for (let i = 0; i < lines.length; i += n) out.push(`${lines.slice(i, i + n).join("\n")}\n`);
  return out;
}

/** `a` split into [the start it shares with `b`, the part that differs, the shared end]. */
export function changedSpan(a: string, b: string): [string, string, string] {
  let i = 0;
  while (i < a.length && i < b.length && a[i] === b[i]) i++;
  let j = 0;
  while (j < a.length - i && j < b.length - i && a[a.length - 1 - j] === b[b.length - 1 - j]) j++;
  return [a.slice(0, i), a.slice(i, a.length - j), a.slice(a.length - j)];
}

/** The first line (1-based) of JSONL text that is not a JSON object, or null when every line is one. */
export function badJsonlLine(text: string): number | null {
  const lines = text.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    if (!lines[i].trim()) continue;
    try {
      const v: unknown = JSON.parse(lines[i]);
      if (!v || typeof v !== "object" || Array.isArray(v)) return i + 1;
    } catch {
      return i + 1;
    }
  }
  return null;
}

/** The import's byte limit per call (a CSV is sent whole). */
export const MAX_IMPORT_BYTES = 8 * 1024 * 1024;

/** The slug a copy of `slug` gets: `<slug>-v2`, or one more than its own `-vN`. */
export function nextSlug(slug: string, taken: string[] = []): string {
  const m = /^(.*)-v(\d+)$/.exec(slug);
  const base = (m ? m[1] : slug).slice(0, 60);
  for (let n = m ? Number(m[2]) + 1 : 2; n < 100; n++) {
    const s = `${base}-v${n}`;
    if (!taken.includes(s)) return s;
  }
  return `${base}-copy`;
}

export const EXAMPLE_LANGS = ["python", "typescript", "go", "rust"] as const;
export type ExampleLang = (typeof EXAMPLE_LANGS)[number];

/** Code that reads the exported JSONL, transforms each entry and writes Ket's import format. */
export function example(lang: ExampleLang, slug: string): string {
  const src = `${slug}.jsonl`;
  const out = `${slug}.out.jsonl`;
  switch (lang) {
    case "python":
      return `import json

def transform(item):
    # item: {"input" | "messages", "variables"?, "expected"?, "metadata"?}
    # return a dict, a list of dicts (split) or None (drop)
    if not item.get("expected"):
        return None
    item["expected"] = item["expected"].strip()
    return item

with open("${src}") as src, open("${out}", "w") as out:
    for line in src:
        result = transform(json.loads(line))
        for item in result if isinstance(result, list) else [result] if result else []:
            out.write(json.dumps(item, ensure_ascii=False) + "\\n")
`;
    case "typescript":
      return `import { createReadStream, createWriteStream } from "node:fs";
import { createInterface } from "node:readline";

type Item = { input?: string; messages?: unknown[]; variables?: object; expected?: string | null; metadata?: object };

// return an item, a list of items (split) or null (drop)
function transform(item: Item): Item | Item[] | null {
  if (!item.expected) return null;
  return { ...item, expected: item.expected.trim() };
}

const out = createWriteStream("${out}");
for await (const line of createInterface({ input: createReadStream("${src}") })) {
  if (!line.trim()) continue;
  const result = transform(JSON.parse(line));
  for (const item of Array.isArray(result) ? result : result ? [result] : []) out.write(\`\${JSON.stringify(item)}\\n\`);
}
out.end();
`;
    case "go":
      return `package main

import (
	"bufio"
	"encoding/json"
	"os"
	"strings"
)

// transform returns the items to write: none (drop), one, or several (split)
func transform(item map[string]any) []map[string]any {
	expected, _ := item["expected"].(string)
	if expected == "" {
		return nil
	}
	item["expected"] = strings.TrimSpace(expected)
	return []map[string]any{item}
}

func main() {
	src, _ := os.Open("${src}")
	defer src.Close()
	out, _ := os.Create("${out}")
	defer out.Close()
	enc := json.NewEncoder(out)
	scan := bufio.NewScanner(src)
	scan.Buffer(make([]byte, 1<<20), 1<<26)
	for scan.Scan() {
		var item map[string]any
		if json.Unmarshal(scan.Bytes(), &item) != nil {
			continue
		}
		for _, o := range transform(item) {
			enc.Encode(o)
		}
	}
}
`;
    case "rust":
      return `// Cargo.toml: serde_json = "1"
use serde_json::Value;
use std::fs::File;
use std::io::{BufRead, BufReader, BufWriter, Write};

// the items to write: none (drop), one, or several (split)
fn transform(mut item: Value) -> Vec<Value> {
    let expected = item["expected"].as_str().map(|s| s.trim().to_string());
    match expected {
        Some(e) if !e.is_empty() => {
            item["expected"] = Value::String(e);
            vec![item]
        }
        _ => vec![],
    }
}

fn main() -> std::io::Result<()> {
    let src = BufReader::new(File::open("${src}")?);
    let mut out = BufWriter::new(File::create("${out}")?);
    for line in src.lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let item: Value = serde_json::from_str(&line).expect("a JSON object per line");
        for o in transform(item) {
            writeln!(out, "{}", o)?;
        }
    }
    Ok(())
}
`;
  }
}
