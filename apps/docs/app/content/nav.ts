// Tabs and navigation from the folders' README link lists (30 §5.2 "Navigation and order"): `docs/README.md` lists
// the tabs (links to folder READMEs), each tab README lists its pages in order, and a link to another folder's
// README nests that folder. Pages a README does not list are appended to their folder's group (by `order`, then
// title), so every page is reachable; `hidden` pages stay out.
import { posix } from "node:path";
import remarkGfm from "remark-gfm";
import remarkParse from "remark-parse";
import { unified } from "unified";
import { type MNode, textOf } from "./markdown.ts";
import { pathOf, readmeDir } from "./tree.ts";
import type { NavItem, Tab } from "./types.ts";

export interface ReadmeLink {
  href: string;
  title: string;
  description: string;
  section?: string;
}

const firstLink = (n: MNode): MNode | null => {
  if (n.type === "link") return n;
  for (const c of n.children ?? []) {
    const f = firstLink(c);
    if (f) return f;
  }
  return null;
};

/** The links of a README's lists and tables in document order: the first link of each list item or table row, its
 * text, the text after it (list items) and the section (the heading or "Label:" line right before the list). */
export function readmeLinks(text: string): ReadmeLink[] {
  const tree = unified().use(remarkParse).use(remarkGfm).parse(text) as unknown as MNode;
  const out: ReadmeLink[] = [];
  let section: string | undefined;
  const links = (n: MNode): MNode[] =>
    n.type === "link"
      ? [n]
      : (n.children ?? []).flatMap((c) => (c.type === "list" ? [] : links(c)));
  const items = (list: MNode) => {
    for (const item of list.children ?? []) {
      const head = item.children?.[0];
      // every link of the item's first line is a page ("Hooks, [webhook events](…), [AI parameters](…)"); only the
      // first one's text is a curated title, the others show their page's title
      (head ? links(head) : []).forEach((link, i) => {
        if (!link.url) return;
        const after =
          i === 0 && head
            ? textOf(head).slice(textOf(head).indexOf(textOf(link)) + textOf(link).length)
            : "";
        out.push({
          href: link.url,
          title: i === 0 ? textOf(link).trim() : "",
          description: after
            .replace(/^[\s:—–-]+/, "")
            .replace(/\s+/g, " ")
            .trim(),
          section,
        });
      });
      for (const sub of item.children ?? []) if (sub.type === "list") items(sub);
    }
  };
  const blocks = tree.children ?? [];
  blocks.forEach((b, i) => {
    if (b.type === "heading" && (b.depth ?? 1) > 1) section = textOf(b).trim();
    else if (b.type === "paragraph") {
      const t = textOf(b).trim();
      const next = blocks[i + 1]?.type;
      if (t.endsWith(":") && t.length <= 60 && (next === "list" || next === "table"))
        section = t.slice(0, -1);
    } else if (b.type === "list") items(b);
    else if (b.type === "table")
      for (const row of (b.children ?? []).slice(1)) {
        const link = firstLink(row);
        if (link?.url)
          out.push({ href: link.url, title: textOf(link).trim(), description: "", section });
      }
  });
  return out;
}

export interface NavInput {
  files: string[];
  text: (file: string) => string;
  title: (file: string) => string;
  order: (file: string) => number | null;
  hidden: (file: string) => boolean;
  /** the page file a README link points at, or null (external, outside the site, broken) */
  resolve: (from: string, href: string) => string | null;
}

export interface NavOutput {
  tabs: Tab[];
  nav: Record<string, NavItem[]>;
  order: Record<string, string[]>;
  tabOf: Map<string, string | null>;
}

const MAX_DEPTH = 6;

export function buildNav(input: NavInput): NavOutput {
  const fileSet = new Set(input.files);
  const listed = new Set<string>();
  const expanded = new Set<string>();
  const dirOf = new Map<NavItem, string>();
  const titleFor = (file: string, linkText: string) =>
    !linkText || /\.md$/i.test(linkText) ? input.title(file) : linkText;

  const expand = (readme: string, depth: number): NavItem[] => {
    expanded.add(readme);
    const items: NavItem[] = [];
    const seen = new Set<string>();
    const links = readmeLinks(input.text(readme)).map((l) => ({
      ...l,
      target: input.resolve(readme, l.href),
    }));
    // a page inside a folder this README also lists shows once, in that folder's group
    const groups = links
      .flatMap((l) => (l.target && l.target !== readme ? [readmeDir(l.target)] : []))
      .filter((d) => d);
    for (const l of links) {
      const target = l.target;
      if (
        !target ||
        target === readme ||
        target === "README.md" ||
        seen.has(target) ||
        input.hidden(target)
      )
        continue;
      if (readmeDir(target) === null && groups.some((d) => target.startsWith(`${d}/`))) continue;
      seen.add(target);
      listed.add(target);
      const item: NavItem = { title: titleFor(target, l.title), path: pathOf(target) };
      if (l.section) item.section = l.section;
      const dir = readmeDir(target);
      if (dir !== null && !expanded.has(target) && depth < MAX_DEPTH) {
        dirOf.set(item, dir);
        item.children = expand(target, depth + 1);
      }
      items.push(item);
    }
    return items;
  };

  // the folder whose README a page belongs under: the nearest one up its path (a sub-folder README belongs to its
  // parent's), "" for the root
  const owner = (f: string): string => {
    const own = readmeDir(f);
    let d = posix.dirname(own === null ? f : own);
    while (d !== "." && !fileSet.has(`${d}/README.md`)) d = posix.dirname(d);
    return d === "." ? "" : d;
  };
  // pages under `dir`'s README that no README lists
  const unlisted = (dir: string, depth: number): NavItem[] => {
    const found = input.files.filter(
      (f) =>
        f !== "README.md" &&
        !listed.has(f) &&
        !input.hidden(f) &&
        owner(f) === dir &&
        f !== `${dir}/README.md`,
    );
    found.sort(
      (a, b) =>
        (input.order(a) ?? 1e9) - (input.order(b) ?? 1e9) ||
        input.title(a).localeCompare(input.title(b)),
    );
    return found.map((f) => {
      listed.add(f);
      const item: NavItem = { title: input.title(f), path: pathOf(f) };
      const sub = readmeDir(f);
      if (sub !== null && !expanded.has(f) && depth < MAX_DEPTH) {
        dirOf.set(item, sub);
        item.children = expand(f, depth + 1);
      }
      return item;
    });
  };
  const fill = (items: NavItem[], depth: number) => {
    for (const item of items) {
      const dir = dirOf.get(item);
      if (dir === undefined) continue;
      item.children = [...(item.children ?? []), ...unlisted(dir, depth + 1)];
      fill(item.children, depth + 1);
      if (!item.children.length) delete item.children;
    }
  };

  const tabs: Tab[] = [];
  const nav: Record<string, NavItem[]> = {};
  if (fileSet.has("README.md")) {
    for (const l of readmeLinks(input.text("README.md"))) {
      const target = input.resolve("README.md", l.href);
      const dir = target ? readmeDir(target) : null;
      if (!target || !dir || tabs.some((t) => t.path === dir)) continue;
      tabs.push({
        title: titleFor(target, l.title),
        path: pathOf(target),
        description: l.description,
      });
      listed.add(target);
    }
    for (const t of tabs) nav[t.path] = expand(`${t.path}/README.md`, 1);
    for (const t of tabs) {
      nav[t.path] = [...nav[t.path], ...unlisted(t.path, 1)];
      fill(nav[t.path], 1);
    }
  }

  const tabOf = new Map<string, string | null>();
  const order: Record<string, string[]> = {};
  const byPath = new Map(input.files.map((f) => [pathOf(f), f]));
  for (const t of tabs) {
    const seq = [t.path];
    const walk = (items: NavItem[]) => {
      for (const i of items) {
        if (!seq.includes(i.path)) seq.push(i.path);
        if (i.children) walk(i.children);
      }
    };
    walk(nav[t.path]);
    order[t.path] = seq;
  }
  // a page another tab's README also links ("see Alerts") stays in the tab of its own folder
  const own = (t: Tab, p: string) => p === t.path || p.startsWith(`${t.path}/`);
  for (const mine of [true, false])
    for (const t of tabs)
      for (const p of order[t.path]) {
        const f = byPath.get(p);
        if (f && !tabOf.has(f) && own(t, p) === mine) tabOf.set(f, t.path);
      }
  for (const f of input.files) {
    if (tabOf.has(f)) continue;
    const t = tabs.find((t) => f.startsWith(`${t.path}/`));
    tabOf.set(f, t ? t.path : null);
  }
  return { tabs, nav, order, tabOf };
}
