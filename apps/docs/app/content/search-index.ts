// The documents of the search index (30 §9), from the built pages and the reference data: one per heading section
// (≤ 400 words) of a prose page, one per reference entry (Op, util, hook, webhook event, env var, bill key) and
// one per generated list page (API tags, MCP toolsets). Anchors are the ids the rendered page carries.
import { type RefData, refKind } from "./reference.ts";
import type { SearchDoc, SearchKind } from "./search-kinds.ts";
import type { PageData } from "./types.ts";

type Obj = Record<string, unknown>;
const obj = (v: unknown): Obj =>
  typeof v === "object" && v !== null && !Array.isArray(v) ? (v as Obj) : {};
const arr = (v: unknown): unknown[] => (Array.isArray(v) ? v : []);
const str = (v: unknown): string => (typeof v === "string" ? v : "");

const WORDS = 400;
const SNIPPET = 160;

const ENTITIES: Record<string, string> = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: '"',
  apos: "'",
  nbsp: " ",
};

/** Visible text of rendered HTML: code captions, copy buttons and icons dropped, entities decoded. */
export function textOf(html: string): string {
  return (
    html
      .replace(/<(figcaption|button|svg|script|style)\b[\s\S]*?<\/\1>/gi, " ")
      // block tags separate words, inline ones (code highlighting spans, links) do not
      .replace(
        /<\/?(?:p|div|li|ul|ol|tr|td|th|table|h\d|pre|br|hr|figure|section|blockquote|dd|dt|dl)\b[^>]*>/gi,
        " ",
      )
      .replace(/<[^>]+>/g, "")
      .replace(/&(#x[\da-f]+|#\d+|\w+);/gi, (m, e: string) =>
        e[0] === "#"
          ? String.fromCodePoint(
              e[1] === "x" || e[1] === "X" ? Number.parseInt(e.slice(2), 16) : Number(e.slice(1)),
            )
          : (ENTITIES[e.toLowerCase()] ?? m),
      )
      .replace(/\s+/g, " ")
      .trim()
  );
}

const words = (s: string, n = WORDS) => {
  const w = s.split(" ");
  return w.length > n ? w.slice(0, n).join(" ") : s;
};
/** A doc comment's first sentence, the snippet of a script global (never its declaration: noise in a result row). */
const firstSentence = (s: string) => s.match(/^[\s\S]*?[.!?](?=\s|$)/)?.[0] ?? s;
const snippet = (s: string) => (s.length > SNIPPET ? `${s.slice(0, SNIPPET - 1).trimEnd()}…` : s);

/** The page's sections: the part before the first h2/h3 (anchor "") and one per h2/h3 with its id. */
export function sections(
  html: string,
): { anchor: string; title: string; parent: string; text: string; prose: string }[] {
  const body = html.replace(/<h1\b[\s\S]*?<\/h1>/i, "");
  const out: { anchor: string; title: string; parent: string; text: string; prose: string }[] = [];
  // the snippet skips code blocks: a declaration reads as noise in a result row (the body still indexes it)
  const part = (h: string) => ({
    text: textOf(h),
    prose: textOf(h.replace(/<pre\b[\s\S]*?<\/pre>/gi, " ")),
  });
  const head = /<(h[23])\b[^>]*\bid="([^"]+)"[^>]*>([\s\S]*?)<\/\1>/gi;
  let last = 0;
  let cur = { anchor: "", title: "", parent: "" };
  let h2 = "";
  for (const m of body.matchAll(head)) {
    out.push({ ...cur, ...part(body.slice(last, m.index)) });
    const title = textOf(m[3]);
    if (m[1].toLowerCase() === "h2") h2 = title;
    cur = { anchor: m[2], title, parent: m[1].toLowerCase() === "h3" ? h2 : "" };
    last = (m.index ?? 0) + m[0].length;
  }
  out.push({ ...cur, ...part(body.slice(last)) });
  return out; // the first (the page top) even when empty: the page title is searchable on its own
}

const ids = (html: string) => new Set([...html.matchAll(/ id="([^"]+)"/g)].map((m) => m[1]));

export function searchDocs(pages: PageData[], ref: RefData): SearchDoc[] {
  const out: SearchDoc[] = [];
  const seen = new Set<string>();
  const byFile = new Map(pages.map((p) => [p.file, p]));
  const add = (
    p: PageData,
    kind: SearchKind,
    d: Omit<SearchDoc, "id" | "kind" | "tab" | "path" | "page" | "snippet"> & { snippet?: string },
  ) => {
    let id = `${p.path}#${d.anchor}`;
    for (let i = 2; seen.has(id); i++) id = `${p.path}#${d.anchor}~${i}`;
    seen.add(id);
    out.push({
      id,
      kind,
      tab: p.tab ?? "",
      path: p.path,
      page: p.title,
      ...d,
      body: words(d.body),
      snippet: snippet(d.snippet ?? d.body),
    });
  };
  // an entry's anchor only when the page renders it, else the page top
  const anchorIn = (have: Set<string>, a: string) => (have.has(a) ? a : "");

  for (const p of pages) {
    if (p.hidden) continue;
    const kind = refKind(p.file);
    if (kind === "op") {
      const id = p.file.replace(/^.*\//, "").replace(/\.md$/, "");
      const e = ref.ops.get(id);
      if (e) {
        const tool = ref.toolOf.get(id);
        const params = arr(e.op.parameters).map((x) => str(obj(x).name));
        const body = obj(obj(obj(obj(e.op.requestBody).content)["application/json"]).schema);
        const ref$ = str(body.$ref).replace("#/components/schemas/", "");
        const props = Object.keys(obj((ref$ ? obj(ref.schemas[ref$]) : body).properties));
        const summary = str(e.op.summary);
        add(p, "op", {
          title: id,
          headings: [e.method, e.path, e.tag, str(tool?.name)].filter(Boolean).join(" "),
          body: [summary, ...params, ...props].join(" "),
          anchor: "",
          snippet: summary || `${e.method} ${e.path}`,
        });
        continue;
      }
    }
    const summaryOnly =
      kind === "toolset" ||
      kind === "hooks" ||
      kind === "webhooks" ||
      kind === "scripts" ||
      p.file === "reference/env-vars.md" ||
      (p.generated && /^reference\/(api|mcp)\//.test(p.file));
    if (summaryOnly) {
      const lists = kind === "toolset" || /^reference\/api\//.test(p.file);
      add(p, kind === "toolset" ? "toolset" : "page", {
        title: p.title,
        // a tag or toolset page lists its Ops; the hook, event, util and env pages have their own entries
        headings: lists ? p.toc.map((t) => t.title).join(" ") : "",
        body: p.description,
        anchor: "",
      });
      continue;
    }
    for (const s of sections(p.html))
      add(p, "page", {
        title: s.title || p.title,
        headings: s.anchor ? [p.title, s.parent].filter(Boolean).join(" ") : "",
        body: s.text,
        anchor: s.anchor,
        snippet: s.prose,
      });
  }

  const hooksPage = byFile.get("reference/hooks.md");
  if (hooksPage && !hooksPage.hidden) {
    const have = ids(hooksPage.html);
    for (const f of ref.hooks) {
      const id = str(f.id);
      add(hooksPage, "hook", {
        title: id,
        headings: [str(f.api), str(f.ctx_schema)].join(" "),
        body: f.fires ? `Fires ${str(f.fires)}.` : "",
        anchor: anchorIn(have, id),
        snippet: str(f.api),
      });
    }
  }

  const globalsPage = byFile.get("reference/scripts/globals.md");
  if (globalsPage && !globalsPage.hidden) {
    const have = ids(globalsPage.html);
    for (const g of arr(ref.script.globals).map(obj)) {
      const name = str(g.name);
      add(globalsPage, "util", {
        title: name,
        headings: str(g.signature),
        body: str(g.doc),
        anchor: anchorIn(have, name),
        snippet: firstSentence(str(g.doc)),
      });
      for (const m of arr(g.members).map(obj)) {
        const id = `${name}.${str(m.name)}`;
        add(globalsPage, "util", {
          title: id,
          headings: str(m.signature),
          body: str(m.doc),
          anchor: anchorIn(have, id),
          snippet: firstSentence(str(m.doc)),
        });
      }
    }
  }

  const eventsPage = byFile.get("reference/webhook-events.md");
  if (eventsPage && !eventsPage.hidden) {
    const have = ids(eventsPage.html);
    for (const e of arr(ref.webhooks?.events).map(obj)) {
      const type = str(e.type);
      add(eventsPage, "event", {
        title: type,
        headings: str(e.scope),
        body: str(e.description),
        anchor: anchorIn(have, type),
      });
    }
  }

  const envPage = byFile.get("reference/env-vars.md");
  if (envPage && !envPage.hidden) {
    const have = ids(envPage.html);
    for (const v of arr(ref.config?.vars).map(obj)) {
      const name = str(v.name);
      add(envPage, "env", {
        title: name,
        headings: [str(v.group), str(v.type)].join(" "),
        body: str(v.meaning),
        anchor: anchorIn(have, name.toLowerCase()),
      });
    }
  }

  const billPage = byFile.get("reference/bill-toml.md");
  if (billPage && !billPage.hidden) {
    const have = ids(billPage.html);
    for (const k of arr(ref.bill?.keys).map(obj)) {
      const table = str(k.table);
      const key = str(k.key);
      add(billPage, "bill", {
        title: table ? `${table}.${key}` : key,
        headings: `[${table}] ${str(k.type)}`,
        body: str(k.text),
        // the anchors gen-bill-doc writes
        anchor: anchorIn(have, `${table || "top"}-${key.replace(/\W/g, "").toLowerCase()}`),
      });
    }
  }
  return out;
}
