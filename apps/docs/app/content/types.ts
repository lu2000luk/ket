// Shapes of the content pipeline's output (`.data/<version>/`), read by the server routes.

export interface NavItem {
  title: string;
  /** site path ("" = home) */
  path: string;
  /** a heading or "Label:" line that precedes this item's list in its README */
  section?: string;
  children?: NavItem[];
  /** children left out of this page's copy of the nav (a large group off the current branch) */
  more?: boolean;
}

export interface Tab {
  title: string;
  path: string;
  description: string;
}

export interface TocItem {
  id: string;
  title: string;
  depth: 2 | 3;
}

export interface PageMeta {
  path: string;
  /** the markdown file, relative to `docs/` */
  file: string;
  title: string;
  description: string;
  /** the tab's path, or null for pages outside every tab (home, contributing) */
  tab: string | null;
  generated: boolean;
  hidden: boolean;
  /** date of the newest commit touching the page's file (ISO), absent on shallow builds */
  updated?: string;
}

export interface PageData extends PageMeta {
  html: string;
  /** the HTML a document carries when the page is too large for one (content/sections.ts) */
  short?: string;
  toc: TocItem[];
  /** what the edit link opens: the markdown, or a generated page's source and its command */
  source: { path: string; command?: string };
  /** the markdown twin: the source with relative links made absolute */
  md: string;
}

export interface Site {
  /** the `.data/<key>/` directory: `latest`, `x.y` or `next` */
  version: string;
  /** the release line shown in the version select (`1.4`, `next`), "" for a checkout without release lines */
  label: string;
  /** the URL prefix below `DOCS_BASE`: "", `v/x.y` or `next` */
  prefix: string;
  /** the branch or tag the content comes from (edit links) */
  ref: string;
  /** `DOCS_BASE` plus the prefix: links inside the content point here */
  base: string;
  tabs: Tab[];
  /** per tab path */
  nav: Record<string, NavItem[]>;
  /** per tab path: page paths in reading order (prev/next) */
  order: Record<string, string[]>;
  pages: Record<string, PageMeta>;
  /** old path → current path */
  aliases: Record<string, string>;
  /** the llms files of this version, site-relative (`llms.txt`, `guides/llms-full.txt`, …) */
  llms?: string[];
}
