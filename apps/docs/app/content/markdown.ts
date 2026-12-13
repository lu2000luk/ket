// Markdown → HTML for one page (30 §5.3): GitHub-flavored markdown only, plus GitHub alerts as callouts, tab
// groups from consecutive `tab="…"` fences, `tryit` fences, GitHub heading slugs, build-time highlighting and link
// rewriting. Raw HTML passes only for a small allowlist of tags (what GitHub keeps); anything else shows as text.
import { toHtml } from "hast-util-to-html";
import rehypeSlug from "rehype-slug";
import remarkGfm from "remark-gfm";
import remarkParse from "remark-parse";
import remarkRehype from "remark-rehype";
import { unified } from "unified";
import type { Highlighter } from "./highlight.ts";
import { lineMarks } from "./highlight.ts";
import { ICONS, TRYIT_OPEN } from "./icons.ts";
import { hrefOf, type LinkEnv, type Resolved, resolveLink } from "./links.ts";
import type { TocItem } from "./types.ts";

// Minimal unist shapes (the @types packages are not direct dependencies).
export interface MNode {
  type: string;
  value?: string;
  url?: string;
  depth?: number;
  lang?: string | null;
  meta?: string | null;
  children?: MNode[];
  data?: Record<string, unknown>;
}
type Props = Record<string, unknown>;
export type HNode =
  | { type: "text"; value: string }
  | { type: "raw"; value: string; trusted?: boolean }
  | { type: "comment"; value: string }
  | { type: "doctype" }
  | HElement
  | HRoot;
export interface HElement {
  type: "element";
  tagName: string;
  properties: Props;
  children: HNode[];
  data?: { meta?: string };
}
interface HRoot {
  type: "root";
  children: HNode[];
}

export interface RenderEnv extends LinkEnv {
  highlighter: Highlighter;
  /** whether an Op / a hook id exists (`tryit` fences); absent: not checked */
  validOp?: (id: string) => boolean;
  validHook?: (id: string) => boolean;
}

/** A link to another page (or this one) whose anchor is checked once every page is rendered. */
export interface PageLink {
  file: string;
  hash: string;
  raw: string;
}

export interface Rendered {
  title: string;
  description: string;
  html: string;
  toc: TocItem[];
  /** ids this page defines (heading slugs and raw `<a id|name>`) */
  anchors: Set<string>;
  links: PageLink[];
  /** repo-relative files to publish under `_files/` */
  assets: Set<string>;
  errors: string[];
}

const ALERTS: Record<string, string> = {
  note: "Note",
  tip: "Tip",
  important: "Important",
  warning: "Warning",
  caution: "Caution",
};

export const textOf = (n: MNode | HNode): string =>
  "value" in n && typeof n.value === "string" && n.type !== "comment" && n.type !== "raw"
    ? n.value
    : "children" in n && n.children
      ? (n.children as (MNode | HNode)[]).map(textOf).join("")
      : "";

/** GitHub alerts: a blockquote whose first line is `[!NOTE]` (TIP, IMPORTANT, WARNING, CAUTION). */
function remarkAlerts() {
  const visit = (node: MNode) => {
    for (const child of node.children ?? []) visit(child);
    if (node.type !== "blockquote") return;
    const para = node.children?.[0];
    const first = para?.type === "paragraph" ? para.children?.[0] : undefined;
    const m =
      first?.type === "text"
        ? /^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\][ \t]*(\r?\n|$)/i.exec(first.value ?? "")
        : null;
    if (!m || !para || !first) return;
    const kind = m[1].toLowerCase();
    first.value = (first.value ?? "").slice(m[0].length);
    if (!first.value) para.children?.shift();
    if (para.children?.[0]?.type === "break") para.children.shift();
    if (!para.children?.length) node.children?.shift();
    node.data = {
      hName: "div",
      hProperties: { className: ["callout", `callout-${kind}`], role: "note" },
    };
    node.children?.unshift({
      type: "paragraph",
      data: { hName: "p", hProperties: { className: ["callout-title"], dataIcon: kind } },
      children: [{ type: "text", value: ALERTS[kind] }],
    });
  };
  return (tree: MNode) => visit(tree);
}

const RAW_TAGS = new Set(
  "a abbr b br code del details div em hr i img ins kbd li ol p picture pre s samp small source span strong sub summary sup table tbody td th thead tr u ul var".split(
    " ",
  ),
);
const RAW_ATTRS = new Set(
  "align alt height width href src srcset id name title open media type colspan rowspan".split(" "),
);
const TAG =
  /<(\/?)([A-Za-z][\w-]*)((?:\s+[\w:.-]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'>]+))?)*)\s*(\/?)>/g;
const ATTR = /([\w:.-]+)(?:\s*=\s*("[^"]*"|'[^']*'|[^\s"'>]+))?/g;

/** Info string `tab="npm" title=x.ts op=flags.list {1,3}` → its key/value pairs. */
export function fenceMeta(meta: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const m of meta.matchAll(/([\w-]+)=("([^"]*)"|'([^']*)'|[^\s{}]+)/g))
    out[m[1]] = m[3] ?? m[4] ?? m[2];
  return out;
}

const el = (tagName: string, properties: Props, children: HNode[] = []): HElement => ({
  type: "element",
  tagName,
  properties,
  children,
});
const trusted = (value: string): HNode => ({ type: "raw", value, trusted: true });
const isWs = (n: HNode) => n.type === "text" && !n.value.trim();
const cls = (n: HNode): string[] => {
  if (n.type !== "element") return [];
  const c = n.properties.className ?? n.properties.class;
  return Array.isArray(c) ? (c as string[]) : typeof c === "string" ? c.split(" ") : [];
};

/** Renders `text` (the markdown of `docs/<file>`). Never throws for content problems: they land in `errors`. */
export async function renderMarkdown(
  file: string,
  text: string,
  env: RenderEnv,
): Promise<Rendered> {
  const out: Rendered = {
    title: "",
    description: "",
    html: "",
    toc: [],
    anchors: new Set(),
    links: [],
    assets: new Set(),
    errors: [],
  };
  const mdast = unified().use(remarkParse).use(remarkGfm).parse(text) as unknown as MNode;
  // a generated page's "Generated by `cmd`… Do not edit by hand" note is for contributors (the edit link names it)
  const blocks = (mdast.children ?? []).filter(
    (n) => !(n.type === "paragraph" && /^Generated by\b[\s\S]*do not edit/i.test(textOf(n))),
  );
  mdast.children = blocks;
  const h1 = blocks.find((n) => n.type === "heading" && n.depth === 1);
  out.title = h1 ? textOf(h1).trim() : file.replace(/\.md$/, "");
  const firstPara = blocks.find((n) => n.type === "paragraph");
  out.description = firstPara ? textOf(firstPara).replace(/\s+/g, " ").trim().slice(0, 300) : "";

  const processor = unified()
    .use(remarkAlerts)
    .use(remarkRehype, { allowDangerousHtml: true })
    .use(rehypeSlug);
  const hast = (await processor.run(mdast as never)) as unknown as HRoot;

  let tabGroup = 0;
  const err = (msg: string) => out.errors.push(`${file}: ${msg}`);

  const link = (href: string): { href: string | null; r: Resolved } => {
    const r = resolveLink(file, href, env);
    if (r.kind === "broken") err(`link ${href}: ${r.reason}`);
    if (r.kind === "page") out.links.push({ file: r.file, hash: r.hash, raw: href });
    if (r.kind === "anchor" && r.hash) out.links.push({ file, hash: r.hash, raw: href });
    if (r.kind === "asset") out.assets.add(r.repoRel);
    return { href: hrefOf(r, env), r };
  };

  // an image is always published, wherever in the repo it lives
  const image = (src: string): string => {
    const r = resolveLink(file, src, env);
    if (r.kind === "external") return src;
    if (r.kind === "broken") {
      err(`image ${src}: ${r.reason}`);
      return src;
    }
    const repoRel = r.kind === "page" ? `docs/${r.file}` : "repoRel" in r ? r.repoRel : "";
    out.assets.add(repoRel);
    return hrefOf({ kind: "asset", repoRel, hash: "" }, env) ?? src;
  };

  const sanitizeRaw = (value: string): HNode[] => {
    const v = value.replace(/<!--[\s\S]*?-->/g, "");
    if (!v.trim()) return [];
    const tag = (close: string, name: string, attrs: string, selfClose: string): string | null => {
      const t = name.toLowerCase();
      if (!RAW_TAGS.has(t)) return null;
      const kept: string[] = [];
      for (const a of attrs.matchAll(ATTR)) {
        const key = a[1].toLowerCase();
        const raw = a[2];
        const val = raw?.replace(/^["']|["']$/g, "");
        if (
          !RAW_ATTRS.has(key) ||
          (val !== undefined && /^\s*(javascript|vbscript|data):/i.test(val))
        )
          return null;
        if ((key === "id" || key === "name") && val) out.anchors.add(val.toLowerCase());
        const url =
          val === undefined
            ? undefined
            : key === "src" && t === "img"
              ? image(val)
              : key === "href"
                ? (link(val).href ?? "#")
                : undefined;
        if (url !== undefined) kept.push(`${key}="${url.replace(/"/g, "&quot;")}"`);
        else kept.push(raw === undefined ? key : `${key}=${raw}`);
      }
      return `<${close}${t}${kept.length ? ` ${kept.join(" ")}` : ""}${selfClose ? " /" : ""}>`;
    };
    // Scan every `<`: each one that could open markup must be a whole allowlisted tag right there, or the block
    // shows as text (no leftovers like `<img/src=x onerror=…>` or an unterminated tag reach the page).
    const STICKY = new RegExp(TAG.source, "y");
    let rewritten = "";
    let i = 0;
    for (let lt = v.indexOf("<"); lt >= 0; lt = v.indexOf("<", i)) {
      rewritten += v.slice(i, lt);
      STICKY.lastIndex = lt;
      const m = STICKY.exec(v);
      const r = m
        ? tag(m[1], m[2], m[3], m[4])
        : /[A-Za-z/!?]/.test(v[lt + 1] ?? "")
          ? null
          : "&lt;";
      if (r === null) return [{ type: "text", value: v }];
      rewritten += r;
      i = m ? STICKY.lastIndex : lt + 1;
    }
    rewritten += v.slice(i);
    return [{ type: "raw", value: rewritten, trusted: true }];
  };

  const codeBlock = (pre: HElement): HNode => {
    const code = pre.children.find((c) => c.type === "element" && c.tagName === "code") as
      | HElement
      | undefined;
    if (!code) return pre;
    const langCls = cls(code).find((c) => c.startsWith("language-"));
    const lang = langCls ? langCls.slice("language-".length).toLowerCase() : "";
    const metaStr = code.data?.meta ?? "";
    const meta = fenceMeta(metaStr);
    const source = textOf(code);
    let shown = lang;
    let tryit: Props | null = null;
    if (lang === "tryit") {
      if (meta.op) {
        if (env.validOp && !env.validOp(meta.op)) err(`tryit fence: no such Op ${meta.op}`);
        tryit = { dataTryitOp: meta.op, dataTryit: "" };
        shown = "json";
      } else if (meta.hook) {
        if (env.validHook && !env.validHook(meta.hook))
          err(`tryit fence: no such hook ${meta.hook}`);
        tryit = { dataTryitHook: meta.hook, dataTryit: "" };
        shown = "ts";
      } else err("tryit fence without op= or hook=");
    }
    const hl = env.highlighter.pre(source, shown, lineMarks(metaStr)) as HElement;
    const label = tryit ? String(meta.op ?? meta.hook) : (meta.title ?? lang);
    const caption = el("figcaption", {}, [
      el("span", { className: ["code-label"] }, label ? [{ type: "text", value: label }] : []),
      ...(tryit ? [trusted(TRYIT_OPEN)] : []),
      el(
        "button",
        { type: "button", className: ["code-copy"], ariaLabel: "Copy code", dataCopy: "" },
        [trusted(ICONS.copy), trusted(ICONS.check)],
      ),
    ]);
    return el(
      "figure",
      { className: ["code"], dataLang: lang || undefined, dataTab: meta.tab, ...(tryit ?? {}) },
      [caption, hl],
    );
  };

  // consecutive `tab="…"` code figures become one tab group (GitHub shows them as a row of blocks)
  const groupTabs = (children: HNode[]): HNode[] => {
    const res: HNode[] = [];
    let run: HElement[] = [];
    const flush = () => {
      if (run.length < 2) res.push(...run);
      else {
        const g = ++tabGroup;
        const tabs = run.map((fig, i) =>
          el(
            "button",
            {
              type: "button",
              role: "tab",
              id: `tab-${g}-${i}`,
              ariaSelected: i === 0 ? "true" : "false",
              ariaControls: `tabpanel-${g}-${i}`,
              tabIndex: i === 0 ? 0 : -1,
            },
            [{ type: "text", value: String(fig.properties.dataTab) }],
          ),
        );
        const panels = run.map((fig, i) =>
          el(
            "div",
            {
              role: "tabpanel",
              id: `tabpanel-${g}-${i}`,
              ariaLabelledBy: `tab-${g}-${i}`,
              hidden: i !== 0,
            },
            fig.children.slice(1),
          ),
        );
        const copy = (run[0].children[0] as HElement).children[1];
        res.push(
          el("figure", { className: ["code", "code-tabs"], dataTabs: "" }, [
            el("figcaption", {}, [
              el("div", { role: "tablist", className: ["code-tablist"] }, tabs),
              copy,
            ]),
            ...panels,
          ]),
        );
      }
      run = [];
    };
    for (const c of children) {
      if (c.type === "element" && c.tagName === "figure" && c.properties.dataTab) run.push(c);
      else if (!(run.length && isWs(c))) {
        flush();
        res.push(c);
      }
    }
    flush();
    return res;
  };

  // an index page's `- [Page](page.md): what it covers` list shows as a grid of cards
  const index = file === "README.md" || file.endsWith("/README.md");
  const cards = (ul: HElement): HElement | null => {
    const items: HNode[] = [];
    // applied only once the whole list qualifies: a mixed list stays a plain list, untouched
    const sentences: (() => void)[] = [];
    for (const li of ul.children) {
      if (li.type === "text" && !li.value.trim()) continue;
      if (li.type !== "element" || li.tagName !== "li") return null;
      const [a, ...rest] = li.children.filter((c) => !(c.type === "text" && !c.value.trim()));
      if (a?.type !== "element" || a.tagName !== "a" || typeof a.properties.href !== "string")
        return null;
      if (rest.some((c) => c.type === "element" && /^(a|ul|ol|p|pre)$/.test(c.tagName)))
        return null;
      const first = rest[0];
      // the README text stays lowercase ("self-host Ket…"); a card reads as a sentence
      if (first?.type === "text")
        sentences.push(() => {
          first.value = first.value
            .replace(/^\s*:\s*/, "")
            .replace(/^\p{Ll}/u, (c) => c.toUpperCase());
        });
      const desc =
        first?.type === "text" && !first.value.replace(/^\s*:\s*/, "") ? rest.slice(1) : rest;
      items.push(
        el("li", {}, [
          el("a", { href: a.properties.href, className: ["card"] }, [
            el("span", { className: ["card-title"] }, a.children),
            ...(desc.length ? [el("span", { className: ["card-desc"] }, desc)] : []),
          ]),
        ]),
      );
    }
    if (!items.length) return null;
    for (const f of sentences) f();
    return el("ul", { className: ["cards"] }, items);
  };

  const rewrite = (node: HNode): HNode[] => {
    if (node.type === "comment" || node.type === "doctype") return [];
    if (node.type === "raw") return node.trusted ? [node] : sanitizeRaw(node.value);
    if (node.type === "text" || node.type === "root") return [node];
    if (node.tagName === "pre") return [codeBlock(node)];
    node.children = groupTabs(node.children.flatMap(rewrite));
    const p = node.properties;
    if (typeof p.id === "string") out.anchors.add(p.id.toLowerCase());
    switch (node.tagName) {
      case "a": {
        if (typeof p.href !== "string") return [node];
        const { href, r } = link(p.href);
        if (href === null) return node.children;
        p.href = href;
        if (r.kind === "external" || r.kind === "repo") p.rel = "noopener";
        return [node];
      }
      case "img":
        if (typeof p.src === "string") p.src = image(p.src);
        p.loading = "lazy";
        return [node];
      case "table":
        return [el("div", { className: ["table-wrap"] }, [node])];
      case "ul":
        return [index ? (cards(node) ?? node) : node];
      case "p":
        if (cls(node).includes("callout-title")) {
          const kind = String(p.dataIcon);
          delete p.dataIcon;
          node.children.unshift(trusted(ICONS[kind as keyof typeof ICONS]));
        }
        return [node];
      case "h2":
      case "h3":
      case "h4": {
        if (typeof p.id !== "string") return [node];
        if (node.tagName !== "h4")
          out.toc.push({
            id: p.id,
            title: textOf(node).trim(),
            depth: node.tagName === "h2" ? 2 : 3,
          });
        // a heading's own links lose their link: the whole heading links to itself
        const unlink = (ns: HNode[]): HNode[] =>
          ns.flatMap((n) =>
            n.type === "element" && n.tagName === "a"
              ? unlink(n.children)
              : n.type === "element"
                ? [{ ...n, children: unlink(n.children) }]
                : [n],
          );
        node.children = [
          el("a", { href: `#${p.id}`, className: ["heading-link"] }, unlink(node.children)),
        ];
        return [node];
      }
      default:
        return [node];
    }
  };

  hast.children = groupTabs(hast.children.flatMap(rewrite));
  // an index page's "Concepts:" line above a card grid reads as the group's heading
  if (index) {
    const kids = hast.children;
    for (let i = 0; i < kids.length; i++) {
      const p = kids[i];
      const next = kids.slice(i + 1).find((c) => !isWs(c));
      const label =
        p.type === "element" && p.tagName === "p" ? textOf(p).match(/^([^:\n]{1,40}):$/) : null;
      if (label && next?.type === "element" && cls(next).includes("cards"))
        kids[i] = el("h2", { className: ["cards-label"] }, [{ type: "text", value: label[1] }]);
    }
  }
  out.html = toHtml(hast as never, { allowDangerousHtml: true });
  return out;
}
