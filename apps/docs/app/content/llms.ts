// `llms.txt` and the `llms-full.txt` files of one version (30 §10.2, llmstxt.org), built at step 2 from the pages'
// markdown twins. `llms.txt` lists the prose pages per tab and, under `## Optional`, the generated references and
// one `llms-full.txt` per API tag; `llms-full.txt` holds all prose, `<tab>/llms-full.txt` one tab's prose and
// `reference/api/<tag>/llms-full.txt` the Op pages of one tag (Op pages are in no other file).
import { sitePath } from "../base.ts";
import { twinPath } from "./links.ts";
import type { PageData, Site } from "./types.ts";

const OP_PAGE = /^reference\/api\/([^/]+)\/[^/]+$/;

/** The API tag of a generated Op page, else null. */
export const opTag = (p: Pick<PageData, "path" | "generated">) =>
  p.generated ? (OP_PAGE.exec(p.path)?.[1] ?? null) : null;

const line = (title: string, url: string, description: string) =>
  `- [${title.replace(/[[\]]/g, "")}](${url})${description ? `: ${description.replace(/\s+/g, " ")}` : ""}`;

/** Every llms file of the build: site-relative file path → text. */
export function buildLlms(
  site: Site,
  pages: PageData[],
  publicUrl: string,
): Record<string, string> {
  const origin = publicUrl.replace(/\/$/, "");
  const md = (path: string) => origin + twinPath(site.base, path);
  const file = (path: string) => origin + sitePath(site.base, path);
  const byPath = new Map(pages.map((p) => [p.path, p]));
  const listed = pages.filter((p) => !p.hidden);
  const prose = (p: PageData) => !p.generated;
  const home = byPath.get("");
  // a tab's README may have no H1 of its own: the tab's title then
  const tabTitle = new Map(site.tabs.map((t) => [t.path, t.title]));
  const titleOf = (p: PageData) =>
    tabTitle.has(p.path) ? (tabTitle.get(p.path) as string) : p.title;

  // reading order: each tab's order, then what no tab holds
  const ordered: PageData[] = [];
  const seen = new Set<string>();
  for (const t of site.tabs)
    for (const path of [t.path, ...(site.order[t.path] ?? [])]) {
      const p = byPath.get(path);
      if (p && !seen.has(path)) {
        seen.add(path);
        ordered.push(p);
      }
    }
  for (const p of listed) if (!seen.has(p.path)) ordered.push(p);

  const tags = new Map<string, PageData[]>();
  for (const p of ordered) {
    const tag = opTag(p);
    if (tag) tags.set(tag, [...(tags.get(tag) ?? []), p]);
  }

  const out: Record<string, string> = {};
  const full = (ps: PageData[]) =>
    ps.map((p) => `<!-- source: ${md(p.path)} -->\n\n${p.md.trim()}\n`).join("\n---\n\n");

  const index = [
    `# ${home?.title || "Ket docs"}`,
    "",
    `> ${(home?.description || "Ket: self-hosted product analytics, feature flags, scripts and an AI proxy.").replace(/\s+/g, " ")}`,
    "",
    `The whole prose in one file: ${file("llms-full.txt")}. Every page also answers as markdown at its URL plus \`.md\`.`,
  ];
  for (const t of site.tabs) {
    const ps = ordered.filter((p) => p.tab === t.path && prose(p) && !p.hidden);
    if (!ps.length) continue;
    index.push(
      "",
      `## ${t.title}`,
      "",
      ...ps.map((p) => line(titleOf(p), md(p.path), p.description)),
    );
    out[`${t.path}/llms-full.txt`] = full(ps);
  }
  const rest = ordered.filter((p) => p.path && !p.tab && prose(p) && !p.hidden);
  if (rest.length)
    index.push("", "## More", "", ...rest.map((p) => line(titleOf(p), md(p.path), p.description)));
  const optional = [
    ...ordered
      .filter((p) => p.generated && !opTag(p) && !p.hidden)
      .map((p) => line(titleOf(p), md(p.path), p.description)),
    ...[...tags].map(([tag, ps]) =>
      line(
        `API: ${tag}`,
        file(`reference/api/${tag}/llms-full.txt`),
        `the ${ps.length} ${ps.length === 1 ? "Op" : "Ops"} of ${tag}, REST and MCP`,
      ),
    ),
  ];
  if (optional.length) index.push("", "## Optional", "", ...optional);
  out["llms.txt"] = `${index.join("\n")}\n`;
  out["llms-full.txt"] = full(ordered.filter((p) => prose(p) && !p.hidden));
  for (const [tag, ps] of tags) out[`reference/api/${tag}/llms-full.txt`] = full(ps);
  return out;
}
